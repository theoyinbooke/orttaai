// AudioCaptureService.swift
// Orttaai

import Accelerate
import AVFoundation
import CoreAudio
import CoreMedia
import os

protocol AudioCapturing: AnyObject {
    var audioLevel: Float { get }
    var activeInputDeviceID: AudioDeviceID? { get }
    /// Name of the device being recorded from, nil when not recording.
    var activeInputDeviceName: String? { get }
    /// How the device being recorded from is connected, nil when not recording.
    var activeInputTransport: AudioInputTransport? { get }
    /// Times the active recording's capture stopped and was brought back.
    var captureRestartCount: Int { get }
    func startCapture(deviceID: AudioDeviceID?) throws
    func stopCapture() -> [Float]
    func currentSamplesSnapshot(maxSamples: Int?) -> [Float]
    /// Samples captured so far in the active recording.
    var capturedSampleCount: Int { get }
    /// The recording from `startIndex` onward, empty when nothing has been
    /// captured past it. Copies only the requested suffix.
    func currentSamplesSnapshot(from startIndex: Int) -> [Float]
}

extension AudioCapturing {
    var activeInputTransport: AudioInputTransport? { nil }
    var captureRestartCount: Int { 0 }

    func startCapture() throws {
        try startCapture(deviceID: nil)
    }

    func currentSamplesSnapshot() -> [Float] {
        currentSamplesSnapshot(maxSamples: nil)
    }
}

struct AudioCaptureBackendPreferences {
    private static let preferredCaptureSessionDeviceUIDsKey =
        "preferredCaptureSessionAudioDeviceUIDs"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func prefersCaptureSession(forDeviceUID deviceUID: String?) -> Bool {
        guard let deviceUID = normalized(deviceUID) else { return false }
        return preferredDeviceUIDs.contains(deviceUID)
    }

    func rememberCaptureSession(forDeviceUID deviceUID: String?) {
        guard let deviceUID = normalized(deviceUID) else { return }
        var values = preferredDeviceUIDs
        values.insert(deviceUID)
        defaults.set(Array(values).sorted(), forKey: Self.preferredCaptureSessionDeviceUIDsKey)
    }

    func forgetCaptureSession(forDeviceUID deviceUID: String?) {
        guard let deviceUID = normalized(deviceUID) else { return }
        var values = preferredDeviceUIDs
        values.remove(deviceUID)
        defaults.set(Array(values).sorted(), forKey: Self.preferredCaptureSessionDeviceUIDsKey)
    }

    private var preferredDeviceUIDs: Set<String> {
        Set(defaults.stringArray(forKey: Self.preferredCaptureSessionDeviceUIDsKey) ?? [])
    }

    private func normalized(_ deviceUID: String?) -> String? {
        guard let value = deviceUID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}

@Observable
final class AudioCaptureService: AudioCapturing {
    private enum CaptureBackend {
        case idle
        case audioEngine
        case captureSession
    }

    private final class CaptureSessionOutputDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
        weak var owner: AudioCaptureService?
        let sessionID: UUID

        init(owner: AudioCaptureService, sessionID: UUID) {
            self.owner = owner
            self.sessionID = sessionID
        }

        func captureOutput(
            _ output: AVCaptureOutput,
            didOutput sampleBuffer: CMSampleBuffer,
            from connection: AVCaptureConnection
        ) {
            owner?.handleCaptureSessionSampleBuffer(sampleBuffer, sessionID: sessionID)
        }
    }

    private static let targetSampleRate = 16_000
    /// Initial capacity reservation for the sample buffer. Recordings are NOT
    /// truncated at this length: hands-free sessions routinely exceed it and
    /// the array grows beyond the reservation with amortized O(1) appends,
    /// bounded by the hands-free duration cap (the live transcription session
    /// commits 15s clips as it goes, so finalize never re-decodes the whole
    /// buffer regardless of length).
    private static let preallocatedRecordingDurationSeconds = 120
    private static let startupRetryDelays: [TimeInterval] = [0.0, 0.2, 0.5]
    private static let postWakeStartupRetryDelays: [TimeInterval] = [0.0, 0.25, 0.6, 1.0]
    private static let callbackHandshakeTimeout: TimeInterval = 0.55
    /// How long a running capture may go without a single frame before it is
    /// restarted. A Bluetooth headset switching to its call profile can leave
    /// the engine "running" but silent.
    private static let stallRestartInterval: TimeInterval = 1.5
    /// Pauses between attempts to bring capture back mid-recording. A
    /// Bluetooth headset can take a couple of seconds to settle.
    private static let recoveryRetryDelays: [TimeInterval] = [0.0, 0.3, 0.6, 1.0, 1.5, 2.0]

    private(set) var audioLevel: Float = 0
    private(set) var activeInputDeviceID: AudioDeviceID?
    var activeInputDeviceName: String? {
        activeInputDeviceID.map(Self.deviceName(for:))
    }
    var activeInputTransport: AudioInputTransport? {
        activeInputDeviceID.map(AudioInputTransport.of)
    }
    private(set) var captureRestartCount = 0

    private var engine = AVAudioEngine()
    private struct ConverterState {
        var converter: AVAudioConverter?
        var sourceSampleRate: Double = 0
        var sourceChannelCount: AVAudioChannelCount = 0

        nonisolated mutating func converter(for sourceFormat: AVAudioFormat) -> AVAudioConverter? {
            let needsRefresh =
                converter == nil ||
                sourceSampleRate != sourceFormat.sampleRate ||
                sourceChannelCount != sourceFormat.channelCount

            if needsRefresh {
                converter = AVAudioConverter(from: sourceFormat, to: AudioCaptureService.whisperFormat)
                sourceSampleRate = sourceFormat.sampleRate
                sourceChannelCount = sourceFormat.channelCount
            }

            return converter
        }

        nonisolated mutating func reset() {
            converter = nil
            sourceSampleRate = 0
            sourceChannelCount = 0
        }
    }

    private let converterState = OSAllocatedUnfairLock(initialState: ConverterState())
    private let sampleQueue = DispatchQueue(label: "com.orttaai.samples")
    private var _samples: [Float] = []
    private let _currentLevel = OSAllocatedUnfairLock(initialState: Float(0))
    private let tapCallbackCount = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let tapOutputFrameCount = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let firstFrameSignal = OSAllocatedUnfairLock<DispatchSemaphore?>(initialState: nil)
    private let captureSessionID = OSAllocatedUnfairLock(initialState: UUID())
    private var levelTimer: DispatchSourceTimer?
    private let captureBufferSize: AVAudioFrameCount = 1024
    private let reservedSampleCapacity = AudioCaptureService.targetSampleRate * AudioCaptureService.preallocatedRecordingDurationSeconds
    private var audioSystemMayBeStale = false
    private var tapInstalled = false
    private var captureBackend: CaptureBackend = .idle
    private var captureSession: AVCaptureSession?
    private var captureSessionDelegate: CaptureSessionOutputDelegate?
    private let captureOutputQueue = DispatchQueue(label: "com.orttaai.capture-session-output")
    private let backendPreferences: AudioCaptureBackendPreferences
    /// The device the active recording asked for (nil = system default), so a
    /// mid-recording restart reopens the same input.
    private var recordingRequestedDeviceID: AudioDeviceID?
    private var engineConfigurationObserver: NSObjectProtocol?
    /// Bumped whenever a recording starts or stops, so a recovery still in
    /// flight never touches a newer (or finished) recording.
    private var recordingGeneration = 0
    private var isRecoveringCapture = false
    private var lastFrameProgress: (count: UInt64, at: Date) = (0, .distantPast)

    init(defaults: UserDefaults = .standard) {
        backendPreferences = AudioCaptureBackendPreferences(defaults: defaults)
    }

    /// Target format for WhisperKit: 16kHz mono Float32
    nonisolated private static let whisperFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(targetSampleRate),
        channels: 1,
        interleaved: false
    )!

    /// Called by AppDelegate when the system wakes from sleep so the next
    /// capture attempt knows Core Audio may need extra time to re-initialize.
    func markAudioSystemStale() {
        audioSystemMayBeStale = true
        Logger.audio.info("Audio subsystem marked for revalidation (system wake)")
    }

    func startCapture(deviceID: AudioDeviceID? = nil) throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted:
            throw OrttaaiError.microphoneAccessDenied
        default:
            break
        }

        let isPostWake = audioSystemMayBeStale
        audioSystemMayBeStale = false
        recordingGeneration += 1
        isRecoveringCapture = false
        recordingRequestedDeviceID = deviceID
        captureRestartCount = 0

        let retryDelays = isPostWake ? Self.postWakeStartupRetryDelays : Self.startupRetryDelays
        var lastError: Error = OrttaaiError.noAudioInput
        var attemptDeviceID = deviceID

        for (attemptIndex, delay) in retryDelays.enumerated() {
            if delay > 0 {
                Thread.sleep(forTimeInterval: delay)
            }

            do {
                try configureAndStartCapture(deviceID: attemptDeviceID)
                if attemptIndex > 0 {
                    Logger.audio.info("Audio capture recovered on retry attempt \(attemptIndex + 1)")
                }
                return
            } catch {
                lastError = error
                let mode = isPostWake ? "post-wake" : "normal"
                Logger.audio.warning(
                    "Audio start attempt \(attemptIndex + 1) (\(mode)) failed: \(error.localizedDescription)"
                )
                // The chosen mic may have disconnected or come back under a
                // new ID; record from System Default rather than fail.
                if attemptDeviceID != nil {
                    Logger.audio.warning("Preferred input failed to start; retrying with system default")
                    attemptDeviceID = nil
                }
            }
        }

        throw lastError
    }

    private func configureAndStartCapture(deviceID: AudioDeviceID? = nil) throws {
        if let requestedDeviceID = deviceID, requestedDeviceID != 0 {
            guard Self.isInputDeviceAvailable(requestedDeviceID) else {
                Logger.audio.warning("Preferred input device \(requestedDeviceID) is unavailable")
                throw OrttaaiError.noAudioInput
            }

            let deviceUID = Self.deviceUID(for: requestedDeviceID)
            if backendPreferences.prefersCaptureSession(forDeviceUID: deviceUID) {
                do {
                    Logger.audio.info(
                        "Using remembered AVCaptureSession path for selected input \(requestedDeviceID)"
                    )
                    try configureAndStartCaptureSession(deviceID: requestedDeviceID)
                    return
                } catch {
                    // Hardware, drivers, and macOS routing can change. Do not
                    // pin a device permanently to a backend that stopped
                    // working; retry the engine and relearn from the result.
                    backendPreferences.forgetCaptureSession(forDeviceUID: deviceUID)
                    Logger.audio.warning(
                        "Remembered capture-session path failed for device \(requestedDeviceID): \(error.localizedDescription). Retrying AVAudioEngine."
                    )
                }
            }

            do {
                // AVAudioEngine's input tap keeps up with the hardware clock.
                // The AVCaptureAudioDataOutput path can overflow its bounded
                // CMBufferQueue while converting long external-mic sessions,
                // silently dropping most of the recording before ASR.
                try configureAndStartAudioEngine(deviceID: requestedDeviceID)
                return
            } catch {
                Logger.audio.warning(
                    "Audio-engine path failed for device \(requestedDeviceID): \(error.localizedDescription). Falling back to AVCaptureSession."
                )
                try configureAndStartCaptureSession(deviceID: requestedDeviceID)
                backendPreferences.rememberCaptureSession(forDeviceUID: deviceUID)
                return
            }
        }

        try configureAndStartAudioEngine(deviceID: nil)
    }

    private func configureAndStartAudioEngine(deviceID: AudioDeviceID? = nil, keepSamples: Bool = false) throws {
        teardownEngineState(clearSamples: !keepSamples)
        engine = AVAudioEngine()
        captureBackend = .audioEngine

        let requestedDeviceID = deviceID ?? 0
        let defaultDeviceID = Self.defaultInputDeviceID()
        var activeDeviceID = defaultDeviceID

        if requestedDeviceID != 0 {
            guard Self.isInputDeviceAvailable(requestedDeviceID) else {
                Logger.audio.warning("Preferred input device \(requestedDeviceID) is unavailable")
                throw OrttaaiError.noAudioInput
            }
            guard bindInputDevice(requestedDeviceID) else {
                Logger.audio.warning("Could not activate preferred input device \(requestedDeviceID)")
                throw OrttaaiError.noAudioInput
            }
            activeDeviceID = requestedDeviceID
        }

        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)

        guard Self.isValidHardwareFormat(hwFormat) else {
            Logger.audio.error(
                "Invalid hardware format for input device \(activeDeviceID): \(hwFormat.channelCount) ch @ \(hwFormat.sampleRate) Hz"
            )
            throw OrttaaiError.noAudioInput
        }

        let activeDeviceName = Self.deviceName(for: activeDeviceID)
        activeInputDeviceID = activeDeviceID == 0 ? nil : activeDeviceID
        Logger.audio.info(
            "Hardware format: \(hwFormat.channelCount) ch, \(hwFormat.sampleRate) Hz, device: \(activeDeviceName)"
        )

        converterState.withLock { state in
            state.reset()
        }

        let sessionID = UUID()
        captureSessionID.withLock { current in
            current = sessionID
        }
        let initialCallbackCount = tapCallbackCount.withLock { $0 }
        let initialOutputFrameCount = tapOutputFrameCount.withLock { $0 }

        // Install tap using current hardware stream format.
        inputNode.installTap(onBus: 0, bufferSize: captureBufferSize, format: nil) { [weak self] buffer, _ in
            guard let self = self else { return }
            self.consumeCapturedBuffer(buffer, sessionID: sessionID)
        }
        tapInstalled = true

        do {
            engine.prepare()
            try engine.start()
        } catch {
            teardownEngineState(clearSamples: !keepSamples)
            throw error
        }

        guard waitForInitialTapFrames(
            after: initialOutputFrameCount,
            timeout: Self.callbackHandshakeTimeout
        ) else {
            let callbackDelta = tapCallbackCount.withLock { current in
                current >= initialCallbackCount ? current - initialCallbackCount : 0
            }
            Logger.audio.warning(
                "Audio engine started but produced no converted frames (tap callbacks: \(callbackDelta))"
            )
            teardownEngineState(clearSamples: !keepSamples)
            throw OrttaaiError.noAudioInput
        }

        // macOS stops the engine, without telling the tap, whenever the
        // input's format changes: a Bluetooth headset switching to its call
        // profile, a mic unplugged, the default input changing. Bring the
        // recording back rather than silently losing the rest of it.
        engineConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recoverCapture(reason: "the input's audio format changed")
            }
        }

        startLevelTimer()

        Logger.audio.info("Audio capture started at hardware rate \(hwFormat.sampleRate) Hz, converting to 16 kHz")
    }

    private func configureAndStartCaptureSession(deviceID: AudioDeviceID, keepSamples: Bool = false) throws {
        teardownEngineState(clearSamples: !keepSamples)
        captureBackend = .captureSession

        let deviceName = Self.deviceName(for: deviceID)
        guard let inputDevice = Self.captureDevice(for: deviceID) else {
            Logger.audio.error("No AVCaptureDevice matched selected input \(deviceID) (\(deviceName))")
            throw OrttaaiError.noAudioInput
        }

        let session = AVCaptureSession()
        session.beginConfiguration()

        let input = try AVCaptureDeviceInput(device: inputDevice)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            Logger.audio.error("Cannot add AVCapture input for device \(inputDevice.localizedName)")
            throw OrttaaiError.noAudioInput
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            Logger.audio.error("Cannot add AVCapture audio output for device \(inputDevice.localizedName)")
            throw OrttaaiError.noAudioInput
        }
        session.addOutput(output)

        let sessionID = UUID()
        captureSessionID.withLock { current in
            current = sessionID
        }
        tapCallbackCount.withLock { $0 = 0 }
        tapOutputFrameCount.withLock { $0 = 0 }
        converterState.withLock { state in
            state.reset()
        }

        let delegate = CaptureSessionOutputDelegate(owner: self, sessionID: sessionID)
        output.setSampleBufferDelegate(delegate, queue: captureOutputQueue)

        session.commitConfiguration()

        captureSessionDelegate = delegate
        captureSession = session
        activeInputDeviceID = deviceID

        let initialOutputFrameCount = tapOutputFrameCount.withLock { $0 }
        session.startRunning()
        guard session.isRunning else {
            teardownEngineState(clearSamples: !keepSamples)
            throw OrttaaiError.noAudioInput
        }

        guard waitForInitialTapFrames(
            after: initialOutputFrameCount,
            timeout: Self.callbackHandshakeTimeout
        ) else {
            Logger.audio.warning(
                "Capture session started for \(inputDevice.localizedName) but produced no converted frames"
            )
            teardownEngineState(clearSamples: !keepSamples)
            throw OrttaaiError.noAudioInput
        }

        startLevelTimer()
        Logger.audio.info("Audio capture started via AVCaptureSession using device \(inputDevice.localizedName)")
    }

    func stopCapture() -> [Float] {
        recordingGeneration += 1
        isRecoveringCapture = false
        teardownEngineState(clearSamples: false)

        let capturedSamples = sampleQueue.sync {
            let samples = _samples
            _samples.removeAll(keepingCapacity: true)
            return samples
        }

        _currentLevel.withLock { $0 = 0 }
        audioLevel = 0
        activeInputDeviceID = nil

        Logger.audio.info("Audio capture stopped, \(capturedSamples.count) samples collected")
        return capturedSamples
    }

    func currentSamplesSnapshot(maxSamples: Int? = nil) -> [Float] {
        sampleQueue.sync {
            guard let maxSamples else { return _samples }
            guard maxSamples > 0 else { return [] }
            return Array(_samples.suffix(maxSamples))
        }
    }

    var capturedSampleCount: Int {
        sampleQueue.sync { _samples.count }
    }

    func currentSamplesSnapshot(from startIndex: Int) -> [Float] {
        sampleQueue.sync {
            guard startIndex >= 0, startIndex < _samples.count else { return [] }
            return Array(_samples[startIndex...])
        }
    }

    private static func defaultInputDeviceID() -> AudioDeviceID {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = 0
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        return status == noErr ? deviceID : 0
    }

    private func bindInputDevice(_ deviceID: AudioDeviceID) -> Bool {
        guard let audioUnit = engine.inputNode.audioUnit else { return false }

        func setCurrentDevice(_ id: AudioDeviceID) -> OSStatus {
            var mutableID = id
            return AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &mutableID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }

        func readCurrentDeviceID() -> AudioDeviceID? {
            var currentID: AudioDeviceID = 0
            var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
            let status = AudioUnitGetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &currentID,
                &dataSize
            )
            return status == noErr ? currentID : nil
        }

        let status = setCurrentDevice(deviceID)
        guard status == noErr else {
            Logger.audio.error("Failed to bind input device \(deviceID): \(status)")
            return false
        }

        if readCurrentDeviceID() == deviceID {
            return true
        }

        // When Core Audio gets into a stale state, bouncing through the system
        // default device can force a clean rebind without app/system restart.
        let fallbackDeviceID = Self.defaultInputDeviceID()
        if fallbackDeviceID != 0, fallbackDeviceID != deviceID {
            _ = setCurrentDevice(fallbackDeviceID)
            _ = setCurrentDevice(deviceID)
        }

        if readCurrentDeviceID() != deviceID {
            let activeDevice = readCurrentDeviceID() ?? 0
            Logger.audio.error(
                "Failed to verify requested input device \(deviceID); active device is \(activeDevice)"
            )
            return false
        }

        return true
    }

    private func teardownEngineState(clearSamples: Bool) {
        if let engineConfigurationObserver {
            NotificationCenter.default.removeObserver(engineConfigurationObserver)
            self.engineConfigurationObserver = nil
        }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        if let captureSession {
            captureSession.stopRunning()
            self.captureSession = nil
        }
        captureSessionDelegate = nil
        captureBackend = .idle

        converterState.withLock { state in
            state.reset()
        }
        captureSessionID.withLock { current in
            current = UUID()
        }
        tapCallbackCount.withLock { $0 = 0 }
        tapOutputFrameCount.withLock { $0 = 0 }

        levelTimer?.cancel()
        levelTimer = nil

        _currentLevel.withLock { $0 = 0 }
        audioLevel = 0
        activeInputDeviceID = nil

        if clearSamples {
            sampleQueue.sync {
                _samples.removeAll(keepingCapacity: true)
                _samples.reserveCapacity(reservedSampleCapacity)
            }
        }
    }

    /// Restarts a capture that has stopped delivering audio mid-recording.
    private func restartIfStalled() {
        guard captureBackend != .idle, !isRecoveringCapture else { return }
        let frames = tapOutputFrameCount.withLock { $0 }
        let now = Date()
        if frames != lastFrameProgress.count {
            lastFrameProgress = (frames, now)
            return
        }
        guard frames > 0, now.timeIntervalSince(lastFrameProgress.at) >= Self.stallRestartInterval else { return }
        recoverCapture(reason: "no audio arrived for \(Self.stallRestartInterval) s")
    }

    /// Reopens the recording's input after it stopped mid-recording, keeping
    /// every sample already captured. Retries for a few seconds while the
    /// device settles; gives up quietly if the recording ends meanwhile.
    private func recoverCapture(reason: String) {
        guard !isRecoveringCapture, captureBackend != .idle || tapInstalled else { return }
        isRecoveringCapture = true
        let generation = recordingGeneration
        let capturedSoFar = capturedSampleCount
        Logger.audio.warning(
            "Capture interrupted mid-recording (\(reason)) after \(capturedSoFar) samples; restarting"
        )
        teardownEngineState(clearSamples: false)

        Task { @MainActor [weak self] in
            var deviceID = self?.recordingRequestedDeviceID
            for (attempt, delay) in Self.recoveryRetryDelays.enumerated() {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard let self, self.recordingGeneration == generation else { return }
                do {
                    try self.restartCapture(deviceID: deviceID)
                    self.isRecoveringCapture = false
                    self.captureRestartCount += 1
                    Logger.audio.info("Capture recovered on attempt \(attempt + 1); recording continues")
                    return
                } catch {
                    Logger.audio.warning(
                        "Capture recovery attempt \(attempt + 1) failed: \(error.localizedDescription)"
                    )
                    // The chosen mic may be gone; carry on from the system default.
                    deviceID = nil
                }
            }
            guard let self, self.recordingGeneration == generation else { return }
            self.isRecoveringCapture = false
            Logger.audio.error("Capture could not be recovered; the recording keeps what it had")
        }
    }

    private func restartCapture(deviceID: AudioDeviceID?) throws {
        do {
            try configureAndStartAudioEngine(deviceID: deviceID, keepSamples: true)
        } catch {
            guard let deviceID else { throw error }
            try configureAndStartCaptureSession(deviceID: deviceID, keepSamples: true)
        }
    }

    private func waitForInitialTapFrames(after count: UInt64, timeout: TimeInterval) -> Bool {
        if tapOutputFrameCount.withLock({ $0 > count }) {
            return true
        }
        let semaphore = DispatchSemaphore(value: 0)
        firstFrameSignal.withLock { $0 = semaphore }
        defer { firstFrameSignal.withLock { $0 = nil } }

        // Re-check after arming so a frame arriving right before arming cannot be missed.
        if tapOutputFrameCount.withLock({ $0 > count }) {
            return true
        }
        _ = semaphore.wait(timeout: .now() + timeout)
        return tapOutputFrameCount.withLock { $0 > count }
    }

    private func startLevelTimer() {
        lastFrameProgress = (tapOutputFrameCount.withLock { $0 }, Date())
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1.0 / 30.0)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.audioLevel = self._currentLevel.withLock { $0 }
            self.restartIfStalled()
        }
        timer.resume()
        levelTimer = timer
    }

    private static func isValidHardwareFormat(_ format: AVAudioFormat) -> Bool {
        format.sampleRate > 0 && format.channelCount > 0
    }

    private func handleCaptureSessionSampleBuffer(_ sampleBuffer: CMSampleBuffer, sessionID: UUID) {
        guard captureSessionID.withLock({ current in current == sessionID }) else { return }
        guard let sourceBuffer = Self.pcmBuffer(from: sampleBuffer) else { return }
        consumeCapturedBuffer(sourceBuffer, sessionID: sessionID)
    }

    private func consumeCapturedBuffer(_ buffer: AVAudioPCMBuffer, sessionID: UUID) {
        guard captureSessionID.withLock({ current in current == sessionID }) else { return }
        guard Self.isValidHardwareFormat(buffer.format) else { return }

        tapCallbackCount.withLock { count in
            count += 1
        }
        guard let converter = converterState.withLock({ state in
            state.converter(for: buffer.format)
        }) else { return }

        // Calculate output frame count with +1 margin for resampler rounding.
        let ratio = Self.whisperFormat.sampleRate / buffer.format.sampleRate
        let outputFrameCount = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: Self.whisperFormat,
            frameCapacity: outputFrameCount
        ) else { return }

        // Convert source audio -> 16kHz mono Float32.
        var error: NSError?
        var hasData = true
        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if hasData {
                hasData = false
                outStatus.pointee = .haveData
                return buffer
            }
            outStatus.pointee = .noDataNow
            return nil
        }

        guard status != .error, error == nil,
              let channelData = outputBuffer.floatChannelData?[0]
        else { return }

        let frameLength = Int(outputBuffer.frameLength)
        if frameLength > 0 {
            tapOutputFrameCount.withLock { count in
                count += UInt64(frameLength)
            }
            let waiting = firstFrameSignal.withLock { signal -> DispatchSemaphore? in
                let current = signal
                signal = nil
                return current
            }
            waiting?.signal()
        }
        let samples = Array(UnsafeBufferPointer(start: channelData, count: frameLength))
        sampleQueue.async {
            self._samples.append(contentsOf: samples)
        }

        // Calculate RMS level from converted mono signal.
        var rms: Float = 0
        if frameLength > 0 {
            vDSP_rmsqv(channelData, 1, &rms, vDSP_Length(frameLength))
        }
        let normalizedLevel = min(rms * 5.0, 1.0)
        _currentLevel.withLock { $0 = normalizedLevel }
    }

    private static func isInputDeviceAvailable(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != 0 else { return false }

        var streamAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamDataSize: UInt32 = 0
        let streamStatus = AudioObjectGetPropertyDataSize(
            deviceID,
            &streamAddress,
            0,
            nil,
            &streamDataSize
        )
        guard streamStatus == noErr, streamDataSize > 0 else { return false }

        var aliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var alive: UInt32 = 1
        var aliveDataSize = UInt32(MemoryLayout<UInt32>.size)
        let aliveStatus = AudioObjectGetPropertyData(
            deviceID,
            &aliveAddress,
            0,
            nil,
            &aliveDataSize,
            &alive
        )
        guard aliveStatus == noErr else { return true }
        return alive != 0
    }

    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let sourceASBDPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)
        else {
            return nil
        }

        var sourceASBD = sourceASBDPointer.pointee
        guard let sourceFormat = AVAudioFormat(streamDescription: &sourceASBD) else {
            return nil
        }

        let frameCount = AVAudioFrameCount(max(0, CMSampleBufferGetNumSamples(sampleBuffer)))
        guard frameCount > 0,
              let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount)
        else {
            return nil
        }
        sourceBuffer.frameLength = frameCount

        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: sourceBuffer.mutableAudioBufferList
        )
        guard copyStatus == noErr else { return nil }

        return sourceBuffer
    }

    private static func captureDevice(for deviceID: AudioDeviceID) -> AVCaptureDevice? {
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let devices = discoverySession.devices
        guard !devices.isEmpty else { return nil }

        if let preferredUID = deviceUID(for: deviceID),
           let uidMatch = devices.first(where: { $0.uniqueID == preferredUID }) {
            return uidMatch
        }

        let preferredName = deviceName(for: deviceID).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preferredName.isEmpty else { return nil }

        if let exact = devices.first(where: {
            $0.localizedName.caseInsensitiveCompare(preferredName) == .orderedSame
        }) {
            return exact
        }

        let lowerName = preferredName.lowercased()
        return devices.first(where: { device in
            let candidate = device.localizedName.lowercased()
            return candidate.contains(lowerName) || lowerName.contains(candidate)
        })
    }

    private static func deviceName(for deviceID: AudioDeviceID) -> String {
        guard deviceID != 0 else { return "Unknown" }

        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedName: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &unmanagedName
        )
        guard status == noErr else { return "Unknown" }
        return unmanagedName?.takeRetainedValue() as String? ?? "Unknown"
    }

    private static func deviceUID(for deviceID: AudioDeviceID) -> String? {
        guard deviceID != 0 else { return nil }

        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedUID: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &unmanagedUID
        )
        guard status == noErr else { return nil }
        return unmanagedUID?.takeRetainedValue() as String?
    }
}
