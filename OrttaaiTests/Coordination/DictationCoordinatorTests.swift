// DictationCoordinatorTests.swift
// OrttaaiTests

import XCTest
import GRDB
import CoreAudio
@testable import Orttaai

// MARK: - Mock Services

final class MockAudioCaptureService: AudioCapturing {
    var audioLevel: Float = 0
    var activeInputDeviceID: AudioDeviceID?
    var activeInputDeviceName: String? = "Test Mic"
    var activeInputTransport: AudioInputTransport? = .builtIn
    var captureRestartCount = 0
    var shouldFail = false
    var startCaptureError: Error = OrttaaiError.microphoneAccessDenied
    /// When set, every startCapture call from this (1-based) call number on
    /// throws, so a health-monitor recovery attempt can be made to fail.
    var failStartCaptureFromCall: Int?
    private var startCaptureCallCount = 0
    var mockSamples: [Float] = Array(repeating: 0.1, count: 16000) // 1 second
    var lastStartCaptureDeviceID: AudioDeviceID?
    private(set) var requestedSnapshotLimits: [Int?] = []
    private(set) var requestedSnapshotStarts: [Int] = []

    func startCapture(deviceID: AudioDeviceID? = nil) throws {
        lastStartCaptureDeviceID = deviceID
        startCaptureCallCount += 1
        if shouldFail || failStartCaptureFromCall.map({ startCaptureCallCount >= $0 }) == true {
            throw startCaptureError
        }
    }

    /// How often a polling loop asked how much was recorded: one count per
    /// background-decode poll, and at least one per silence-monitor poll.
    private(set) var pollCount = 0
    var capturedSampleCount: Int {
        pollCount += 1
        return mockSamples.count
    }

    func currentSamplesSnapshot(from startIndex: Int) -> [Float] {
        requestedSnapshotStarts.append(startIndex)
        guard startIndex >= 0, startIndex < mockSamples.count else { return [] }
        return Array(mockSamples[startIndex...])
    }

    func stopCapture() -> [Float] {
        return mockSamples
    }

    func currentSamplesSnapshot(maxSamples: Int? = nil) -> [Float] {
        requestedSnapshotLimits.append(maxSamples)
        guard let maxSamples else { return mockSamples }
        return Array(mockSamples.suffix(max(0, maxSamples)))
    }
}

/// Hears speech for the first `speechSamples` of each recording, then none.
actor MockVoiceDetector: VoiceActivityDetecting {
    nonisolated let chunkSampleCount = 4_096
    private let speechSamples: Int
    private let fails: Bool
    private var consumed = 0
    private(set) var calls = 0

    init(speechSamples: Int, fails: Bool = false) {
        self.speechSamples = speechSamples
        self.fails = fails
    }

    func reset() {
        consumed = 0
    }

    func speech(in samples: [Float]) throws -> [Bool] {
        calls += 1
        if fails { throw OrttaaiError.noAudioInput }
        var verdicts: [Bool] = []
        var start = 0
        while start + chunkSampleCount <= samples.count {
            verdicts.append(consumed < speechSamples)
            consumed += chunkSampleCount
            start += chunkSampleCount
        }
        return verdicts
    }
}

actor MockTranscriptionService: Transcribing {
    var isLoaded: Bool = true
    var mockResult: String = "Hello world"
    var shouldFail = false
    /// Artificial transcription latency so tests can observe the coordinator
    /// while it is genuinely in the processing state.
    var transcribeDelayNs: UInt64 = 0
    var shouldFailModelLoad = false
    var mockLoadedModelID: String? = "test-model"
    var loadedModelNames: [String] = []
    var transcribeCallCount = 0
    var beginLiveSessionCallCount = 0
    var processedLiveSampleCounts: [Int] = []
    /// What `liveAudioSnapshotStart` answers; 0 is the whole recording.
    var liveSnapshotStart: Int? = 0
    var processedLiveAudioStarts: [Int] = []
    var finalizeLiveTranscriptionCallCount = 0
    var cancelLiveSessionCallCount = 0
    var liveTranscriptEventHandler: (@Sendable (LiveTranscriptEvent) -> Void)?
    var vocabularyBiasTermsHistory: [[String]] = []

    func loadedModelID() -> String? {
        mockLoadedModelID
    }

    func loadModel(named modelName: String) async throws {
        loadedModelNames.append(modelName)
        if shouldFailModelLoad {
            throw OrttaaiError.modelNotLoaded
        }
        isLoaded = true
        mockLoadedModelID = modelName
    }

    func transcribe(audioSamples: [Float]) async throws -> String {
        transcribeCallCount += 1
        if transcribeDelayNs > 0 {
            try? await Task.sleep(nanoseconds: transcribeDelayNs)
        }
        if shouldFail {
            throw OrttaaiError.transcriptionFailed(underlying: NSError(
                domain: "test",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Mock failure"]
            ))
        }
        return mockResult
    }

    func beginLiveTranscriptionSession() {
        beginLiveSessionCallCount += 1
    }

    func processLiveAudioSnapshot(_ audioSamples: [Float]) {
        processedLiveSampleCounts.append(audioSamples.count)
    }

    func liveAudioSnapshotStart(capturedSampleCount: Int) -> Int? {
        liveSnapshotStart
    }

    func processLiveAudio(_ audio: [Float], startingAt start: Int) {
        processedLiveAudioStarts.append(start)
        if start == 0 {
            processLiveAudioSnapshot(audio)
        }
    }

    func setLiveSnapshotStart(_ start: Int?) {
        liveSnapshotStart = start
    }

    func finalizeLiveTranscription(audioSamples: [Float]) async throws -> String {
        finalizeLiveTranscriptionCallCount += 1
        return try await transcribe(audioSamples: audioSamples)
    }

    func cancelLiveTranscriptionSession() {
        cancelLiveSessionCallCount += 1
    }

    func setLiveTranscriptEventHandler(_ handler: (@Sendable (LiveTranscriptEvent) -> Void)?) {
        liveTranscriptEventHandler = handler
    }

    func setVocabularyBias(terms: [String]) {
        vocabularyBiasTermsHistory.append(terms)
    }

    func emitLiveTranscriptEventForTest(_ event: LiveTranscriptEvent) {
        liveTranscriptEventHandler?(event)
    }

    func hasLiveTranscriptEventHandler() -> Bool {
        liveTranscriptEventHandler != nil
    }

    func updateSettings(
        language: String,
        computeMode: String,
        decodingPreferences: DecodingPreferences
    ) {
        // No-op for tests
    }
}

final class MockTextProcessor: TextProcessor, VocabularyBiasProviding {
    var mockVocabularyBiasTerms: [String] = []
    /// Stands in for dictionary, polish and formatting.
    var rewrite: (String) -> String = { $0 }
    /// Thrown by `process`, standing in for a dictionary that can't be read.
    var error: Error?
    /// Runs while `process` is under way, standing in for the polish model.
    var duringPolish: (() async -> Void)?
    private(set) var inputs: [TextProcessorInput] = []

    func process(_ input: TextProcessorInput) async throws -> TextProcessorOutput {
        inputs.append(input)
        await duringPolish?()
        if let error { throw error }
        return TextProcessorOutput(text: rewrite(input.rawTranscript), changes: [])
    }

    func isAvailable() -> Bool { true }

    func vocabularyBiasTerms() -> [String] {
        mockVocabularyBiasTerms
    }
}

final class MockInjectionService: TextInjecting {
    var mockResult: InjectionResult = .success(method: .paste)
    var onInject: ((String) -> Void)?
    var onFlushPendingRestore: (() async -> Void)?
    private(set) var flushCallCount = 0
    private(set) var injectedTexts: [String] = []

    func flushPendingClipboardRestore() async {
        flushCallCount += 1
        await onFlushPendingRestore?()
    }

    func inject(text: String, targetApp: NSRunningApplication? = nil) async -> InjectionResult {
        onInject?(text)
        injectedTexts.append(text)
        return mockResult
    }

    /// When set, the target app is away when the paste starts: this runs
    /// while it's away, and then the app comes back.
    var whileAppIsAway: (() -> Void)?

    func inject(
        text: String,
        targetApp: NSRunningApplication?,
        confirmAfterWaiting: (() async -> Bool)?
    ) async -> InjectionResult {
        if let whileAppIsAway {
            whileAppIsAway()
            if let confirmAfterWaiting, await !confirmAfterWaiting() {
                return .notConfirmed
            }
        }
        return await inject(text: text, targetApp: targetApp)
    }
}

/// History store whose writes always fail, for exercising the bounded-retry
/// failure path end to end.
final class FailingHistoryStore: TranscriptionHistoryStoring {
    struct WriteError: Error {}

    private let lock = NSLock()
    private var _saveAttempts = 0

    var saveAttempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return _saveAttempts
    }

    func saveUnfinishedDictation(
        transcript: String,
        appName: String?,
        bundleID: String?,
        recordingMs: Int,
        modelId: String,
        audioDevice: String?,
        createdAt: Date
    ) throws -> Int64 {
        throw WriteError()
    }

    func discardUnfinishedDictation(id: Int64) throws {
        throw WriteError()
    }

    func saveTranscriptionEntry(
        text: String,
        appName: String?,
        bundleID: String?,
        recordingMs: Int,
        processingMs: Int,
        modelId: String,
        audioDevice: String?,
        rawText: String?,
        latency: DictationLatencyTelemetry,
        injectionMethod: String?,
        finishing unfinishedID: Int64?
    ) throws -> Int64 {
        lock.lock()
        _saveAttempts += 1
        lock.unlock()
        throw WriteError()
    }

    func completeTranscriptionEntry(
        id: Int64,
        processingMs: Int,
        latency: DictationLatencyTelemetry,
        injectionMethod: String?
    ) throws {
        throw WriteError()
    }

    func saveEditCommandEntry(
        text: String,
        instruction: String,
        appName: String?,
        bundleID: String?,
        recordingMs: Int,
        processingMs: Int,
        modelId: String,
        latency: DictationLatencyTelemetry,
        injectionMethod: String
    ) throws {
        lock.lock()
        _saveAttempts += 1
        lock.unlock()
        throw WriteError()
    }

    func logSkippedRecording(duration: TimeInterval) {}
}

/// Scripted selection capture so edit-command orchestration is deterministic.
final class MockSelectionCapture: SelectionCapturing {
    var result: CapturedSelection?
    /// When set, wins over `result` — scripts non-captured outcomes
    /// (e.g. .blockedSecureField) without churning existing call sites.
    var scriptedResult: SelectionCaptureResult?
    /// Extra delay before returning, to exercise the capture-in-flight window.
    var delayNs: UInt64 = 0
    private(set) var captureCallCount = 0

    func captureSelection(processIdentifier: pid_t?) async -> SelectionCaptureResult {
        captureCallCount += 1
        if delayNs > 0 {
            try? await Task.sleep(nanoseconds: delayNs)
        }
        if let scriptedResult { return scriptedResult }
        return result.map { .captured($0) } ?? .noSelection
    }

    /// What the dictation shortcut finds selected when recording starts.
    var peekResult: SelectionCaptureResult = .noSelection
    private(set) var peekCallCount = 0

    var peekDelayNs: UInt64 = 0

    func peekSelection(processIdentifier: pid_t?) async -> SelectionCaptureResult {
        peekCallCount += 1
        if peekDelayNs > 0 {
            try? await Task.sleep(nanoseconds: peekDelayNs)
        }
        return peekResult
    }

    /// When true, the last dictation is found in the field and selected.
    var lastDictationIsSelectable = false
    private(set) var selectInsertedTexts: [String] = []

    func selectInsertedText(_ text: String, processIdentifier: pid_t?) async -> SelectionCaptureResult {
        selectInsertedTexts.append(text)
        return lastDictationIsSelectable
            ? .captured(CapturedSelection(text: text, method: .lastInsertion))
            : .noSelection
    }

    private(set) var deselectedTexts: [String] = []
    /// Whether the selection is still there when the edit is pasted.
    var selectionStillThere = true

    func isStillSelected(_ text: String, processIdentifier: pid_t?) async -> Bool {
        selectionStillThere
    }

    func deselectInsertedText(_ text: String, processIdentifier: pid_t?) async {
        deselectedTexts.append(text)
    }
}

/// Scripted edit processor so the coordinator's edit pipeline is exercised
/// without a live LLM.
final class MockEditProcessor: EditCommandProcessing {
    var outcome: EditCommandOutcome = .edited(text: "EDITED")
    /// Runs while the edit is under way, standing in for the edit model.
    var duringEdit: (() -> Void)?
    private(set) var receivedSelections: [String] = []
    private(set) var receivedInstructions: [String] = []

    func performEdit(selection: String, instruction: String) async -> EditCommandOutcome {
        receivedSelections.append(selection)
        receivedInstructions.append(instruction)
        duringEdit?()
        return outcome
    }

    private(set) var warmCount = 0

    func warmIfIdle() {
        warmCount += 1
    }
}

// MARK: - Tests

final class DictationCoordinatorTests: XCTestCase {
    var audioService: MockAudioCaptureService!
    var transcriptionService: MockTranscriptionService!
    var textProcessor: MockTextProcessor!
    var injectionService: MockInjectionService!
    var databaseManager: DatabaseManager!
    var settings: AppSettings!
    var selectionCapture: MockSelectionCapture!
    var editProcessor: MockEditProcessor!
    var coordinator: DictationCoordinator!
    private var savedDefaults: [String: Any] = [:]
    private let isolatedDefaultKeys = [
        "selectedAudioDeviceID",
        "selectedAudioDeviceUID",
        "selectedModelId",
        "activeModelId",
        "dictationLanguage",
        "handsFreeModeEnabled",
        "handsFreeSilenceStopEnabled",
        "handsFreeSilenceStopSeconds",
        "handsFreeMaxRecordingDuration",
        "editCommandsEnabled",
        "editWithDictationKeyEnabled",
        "vocabularyBiasEnabled",
        // The test host shares defaults with the Debug app, where Express
        // may be on; these tests drive the Whisper path.
        "expressEngineEnabled",
        "expressWordBoostEnabled",
        "learnFromEditsEnabled"
    ]
    /// Deterministic gesture clock, for tap/hold disambiguation.
    var gestureNow = Date()
    /// Deterministic recording clock: a recording is exactly as long as
    /// `record(for:)` says, however busy the machine is.
    var recordingNow = Date()
    /// Every recording-end trace the coordinator emitted, oldest first.
    var recordedEnds: [RecordingEndTrace] = []
    let editLearner = RecordingEditLearner()

    @MainActor
    override func setUpWithError() throws {
        SharedDefaultsLock.acquire()
        savedDefaults = isolatedDefaultKeys.reduce(into: [:]) { snapshot, key in
            if let value = UserDefaults.standard.object(forKey: key) {
                snapshot[key] = value
            }
        }
        // AppSettings uses the app's standard defaults domain. Clear every
        // preference this suite mutates before constructing it so tests are
        // deterministic and never depend on the developer's live choices.
        for key in isolatedDefaultKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        audioService = MockAudioCaptureService()
        transcriptionService = MockTranscriptionService()
        textProcessor = MockTextProcessor()
        injectionService = MockInjectionService()
        selectionCapture = MockSelectionCapture()
        editProcessor = MockEditProcessor()

        let dbQueue = try DatabaseQueue(path: ":memory:")
        databaseManager = try DatabaseManager(dbQueue: dbQueue)
        settings = AppSettings()

        gestureNow = Date()
        recordingNow = Date()
        coordinator = DictationCoordinator(
            audioService: audioService,
            transcriptionService: transcriptionService,
            textProcessor: textProcessor,
            injectionService: injectionService,
            databaseManager: databaseManager,
            settings: settings,
            selectionCapture: selectionCapture,
            editProcessor: editProcessor,
            editLearner: editLearner,
            now: { [weak self] in self?.gestureNow ?? Date() }
        )
        coordinator.timing = quickTiming()
        recordedEnds = []
        coordinator.recordingEndSink = { [weak self] in self?.recordedEnds.append($0) }
    }

    @MainActor
    override func tearDownWithError() throws {
        // A recording left running would keep polling until the process ends.
        // Winding the clock back makes it too short to be transcribed.
        recordingNow = .distantPast
        coordinator.stopRecording()

        // These settings write through @AppStorage to the Debug app's real
        // defaults domain. Restore the pre-test values so a test microphone
        // ID or hands-free toggle can never alter the app launched afterward.
        let defaults = UserDefaults.standard
        for key in isolatedDefaultKeys {
            if let value = savedDefaults[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        SharedDefaultsLock.release()
    }

    @MainActor
    func testIdleToRecording() {
        XCTAssertEqual(coordinator.state, .idle)
        coordinator.startRecording()
        if case .recording = coordinator.state {
            // OK
        } else {
            XCTFail("Expected recording state, got \(coordinator.state)")
        }
    }

    @MainActor
    func testStartRecordingWhenNotIdle() {
        coordinator.startRecording()
        // Try to start again — should be ignored
        coordinator.startRecording()
        if case .recording = coordinator.state {
            // OK — still recording, not double-started
        } else {
            XCTFail("Expected recording state")
        }
    }

    @MainActor
    func testStartRecordingUsesSelectedAudioDeviceWhenConfigured() {
        settings.selectedAudioDeviceID = "1234"

        coordinator.startRecording()

        XCTAssertEqual(audioService.lastStartCaptureDeviceID, AudioDeviceID(1234))
    }

    @MainActor
    func testStartRecordingFallsBackToSystemDefaultWhenSelectionIsEmpty() {
        settings.selectedAudioDeviceID = ""

        coordinator.startRecording()

        XCTAssertNil(audioService.lastStartCaptureDeviceID)
    }

    @MainActor
    func testStartRecordingFallsBackToSystemDefaultWhenSelectionIsInvalid() {
        settings.selectedAudioDeviceID = "not-a-device"

        coordinator.startRecording()

        XCTAssertNil(audioService.lastStartCaptureDeviceID)
    }

    @MainActor
    func testMicrophoneFailure() {
        audioService.shouldFail = true
        coordinator.startRecording()
        if case .error(let message) = coordinator.state {
            XCTAssertEqual(message, "Microphone access needed")
        } else {
            XCTFail("Expected error state")
        }
    }

    @MainActor
    func testStopRecordingWhenNotRecording() {
        coordinator.stopRecording()
        XCTAssertEqual(coordinator.state, .idle)
    }

    @MainActor
    func testShortRecordingSkipped() async {
        audioService.mockSamples = [Float](repeating: 0, count: 4800) // 0.3s at 16kHz
        coordinator.startRecording()

        // Simulate very quick stop (< 0.5s)
        // The duration check uses Date, so we can't control it perfectly in unit tests.
        // The mock samples returning quickly simulates a short recording.
        coordinator.stopRecording()

        // Give time for async processing
        try? await Task.sleep(nanoseconds: 100_000_000)

        // State should return to idle (either from short skip or processing)
        // This test mainly verifies no crash
    }

    @MainActor
    func testEstimateProcessingTime() {
        let estimate = coordinator.estimateProcessingTime(10.0)
        XCTAssertGreaterThanOrEqual(estimate, 1.0)
    }

    @MainActor
    func testInsertedDictationIsWatchedForEdits() async {
        coordinator.startRecording()
        XCTAssertEqual(editLearner.finishCount, 1, "starting a dictation ends the previous watch")
        XCTAssertEqual(editLearner.preparedCount, 1, "the target app is readied while recording")
        await record(for: 0.7)
        coordinator.stopRecording()
        _ = await waitUntil { self.coordinator.state == .idle }

        XCTAssertEqual(editLearner.watchedTexts, ["Hello world"])
    }

    @MainActor
    func testBlockedDictationIsNotWatched() async {
        injectionService.mockResult = .blockedSecureField
        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()
        await waitForProcessing()

        XCTAssertEqual(editLearner.watchedTexts, [])
    }

    @MainActor
    func testSecureFieldBlock() async {
        injectionService.mockResult = .blockedSecureField
        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        await waitForProcessing()
        XCTAssertEqual(coordinator.state, .error(message: "Can't dictate into password fields"))
    }

    @MainActor
    func testErrorAutoDismiss() async {
        audioService.shouldFail = true
        coordinator.timing.errorDismissNs = 100_000_000
        coordinator.startRecording()

        guard case .error = coordinator.state else {
            return XCTFail("Expected error state, got \(coordinator.state)")
        }
        let dismissed = await waitUntil { self.coordinator.state == .idle }
        XCTAssertTrue(dismissed, "Error should auto-dismiss to idle")
    }

    /// The tests shorten these waits, so the app's own values are pinned here.
    @MainActor
    func testTheAppsOwnTimingIsUnchanged() {
        let timing = DictationCoordinator.Timing()
        XCTAssertEqual(timing.backgroundDecodePollNs, 250_000_000)
        XCTAssertEqual(timing.silenceMonitorPollNs, 250_000_000)
        XCTAssertEqual(timing.countdownTickNs, 1_000_000_000)
        XCTAssertEqual(timing.audioHealthCheckNs, 800_000_000)
        XCTAssertEqual(timing.audioRecoveryNs, 500_000_000)
        XCTAssertEqual(timing.errorDismissNs, 2_000_000_000)
        XCTAssertEqual(timing.historySaveRetryNs, 250_000_000)
        XCTAssertEqual(timing.recordingNow().timeIntervalSinceNow, 0, accuracy: 1)
    }

    @MainActor
    func testLivePollingCopiesOnlyFromTheSampleTheSessionAsksFor() async {
        audioService.mockSamples = speech(seconds: 2.0)
        await transcriptionService.setLiveSnapshotStart(16_000)

        coordinator.startRecording()
        await record(for: 0.35)
        coordinator.stopRecording()

        let starts = await transcriptionService.processedLiveAudioStarts
        let wholeSnapshots = await transcriptionService.processedLiveSampleCounts
        XCTAssertFalse(starts.isEmpty)
        XCTAssertEqual(Set(starts), [16_000])
        XCTAssertEqual(wholeSnapshots, [], "the whole recording is never copied while polling")
        XCTAssertTrue(audioService.requestedSnapshotStarts.contains(16_000))
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testLivePollingCopiesNothingWhenTheSessionNeedsNoAudio() async {
        audioService.mockSamples = speech(seconds: 2.0)
        await transcriptionService.setLiveSnapshotStart(nil)

        coordinator.startRecording()
        await record(for: 0.35)
        coordinator.stopRecording()

        let starts = await transcriptionService.processedLiveAudioStarts
        XCTAssertEqual(starts, [])
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testStartRecordingDecodesSilentlyWithoutPartialInsertion() async {
        coordinator.startRecording()
        await record(for: 0.35)

        let beginCallCount = await transcriptionService.beginLiveSessionCallCount
        let transcribeCount = await transcriptionService.transcribeCallCount
        let processedSampleCounts = await transcriptionService.processedLiveSampleCounts
        let hasEventHandler = await transcriptionService.hasLiveTranscriptEventHandler()
        XCTAssertEqual(beginCallCount, 1)
        XCTAssertEqual(transcribeCount, 0)
        XCTAssertFalse(processedSampleCounts.isEmpty)
        XCTAssertFalse(hasEventHandler)
        XCTAssertTrue(injectionService.injectedTexts.isEmpty)

        coordinator.stopRecording()
    }

    @MainActor
    func testFinalDecodeSnapshotsVocabularyBiasTerms() async {
        textProcessor.mockVocabularyBiasTerms = ["Olanrewaju", "WhisperKit"]
        settings.vocabularyBiasEnabled = true

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()
        _ = await waitUntil { self.coordinator.state == .idle }

        let history = await transcriptionService.vocabularyBiasTermsHistory
        XCTAssertFalse(history.isEmpty)
        XCTAssertTrue(history.allSatisfy { $0 == ["Olanrewaju", "WhisperKit"] })
    }

    @MainActor
    func testFinalDecodeSendsEmptyBiasSnapshotWhenToggleIsOff() async {
        textProcessor.mockVocabularyBiasTerms = ["Olanrewaju", "WhisperKit"]
        settings.vocabularyBiasEnabled = false

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()
        _ = await waitUntil { self.coordinator.state == .idle }

        let history = await transcriptionService.vocabularyBiasTermsHistory
        XCTAssertFalse(history.isEmpty)
        XCTAssertTrue(history.allSatisfy(\.isEmpty), "toggle off must clear every snapshot")
    }

    @MainActor
    func testStopRecordingFinalizesSilentBackgroundSessionOnce() async {
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)
        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        _ = await waitUntil { self.coordinator.state == .idle }
        let transcribeCount = await transcriptionService.transcribeCallCount
        let finalizeCount = await transcriptionService.finalizeLiveTranscriptionCallCount
        let liveSampleCounts = await transcriptionService.processedLiveSampleCounts
        XCTAssertEqual(transcribeCount, 1)
        XCTAssertEqual(finalizeCount, 1)
        XCTAssertFalse(liveSampleCounts.isEmpty)
        XCTAssertEqual(injectionService.injectedTexts, ["Hello world"])
    }

    @MainActor
    func testTextProcessingFailureStillInsertsTheTranscript() async {
        textProcessor.error = NSError(domain: "dictionary", code: 1)
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)
        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        _ = await waitUntil { self.coordinator.state == .idle }
        XCTAssertEqual(injectionService.injectedTexts, ["Hello world"], "a failed refinement must not lose the dictation")
    }

    @MainActor
    func testStopRecordingLoadsModelOnDemandWhenWarmupDidNotFinish() async {
        let selectedModelId = settings.effectiveSelectedModelId
        let previousActiveModelId = settings.activeModelId
        defer { settings.activeModelId = previousActiveModelId }

        await transcriptionService.resetLoadedModelsForTest(isLoaded: false)
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        await waitForProcessing()

        let loadedModelNames = await transcriptionService.loadedModelNames
        XCTAssertEqual(loadedModelNames, [selectedModelId])
        let transcribeCallCount = await transcriptionService.transcribeCallCount
        let finalizeCount = await transcriptionService.finalizeLiveTranscriptionCallCount
        XCTAssertEqual(transcribeCallCount, 1)
        XCTAssertEqual(finalizeCount, 1)
        XCTAssertEqual(injectionService.injectedTexts, ["Hello world"])
        XCTAssertEqual(settings.activeModelId, selectedModelId)
    }

    @MainActor
    func testTheModelLoadsAtKeyDownNotAtRelease() async {
        let selectedModelId = settings.effectiveSelectedModelId
        let previousActiveModelId = settings.activeModelId
        defer { settings.activeModelId = previousActiveModelId }
        await transcriptionService.resetLoadedModelsForTest(isLoaded: false)
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.startRecording()
        await record(for: 0.3)
        let loadedWhileRecording = await transcriptionService.loadedModelNames
        XCTAssertEqual(loadedWhileRecording, [selectedModelId], "loaded while the key is still held")

        // Long enough to count as a dictation.
        await record(for: 0.4)
        coordinator.stopRecording()
        _ = await waitUntil { self.coordinator.state == .idle }
        let loadedModelNames = await transcriptionService.loadedModelNames
        XCTAssertEqual(loadedModelNames, [selectedModelId], "release doesn't load it again")
        XCTAssertEqual(injectionService.injectedTexts, ["Hello world"])
    }

    @MainActor
    func testAKeyPressWhileAMessageShowsStartsANewDictation() async {
        coordinator.timing.errorDismissNs = 1_000_000_000
        injectionService.mockResult = .failedAllMethods
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)
        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()
        let showedMessage = await waitUntil {
            if case .error = self.coordinator.state { return true }
            return false
        }
        XCTAssertTrue(showedMessage)

        coordinator.handleHotkeyDown()

        guard case .recording = coordinator.state else {
            return XCTFail("the press must start recording, not be ignored (state: \(coordinator.state))")
        }
        // The old message's timer must not end the new recording.
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        guard case .recording = coordinator.state else {
            return XCTFail("still recording after the old message's timer (state: \(coordinator.state))")
        }
        coordinator.stopRecording()
        _ = await waitUntil {
            if case .recording = self.coordinator.state { return false }
            if case .processing = self.coordinator.state { return false }
            return true
        }
    }

    @MainActor
    func testStopRecordingReloadsExactSelectedModelWhenAnotherModelIsLoaded() async {
        let selectedModelId = settings.effectiveSelectedModelId
        await transcriptionService.setLoadedModelForTest("openai_whisper-tiny")
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        _ = await waitUntil { self.coordinator.state == .idle }
        let loadedModelNames = await transcriptionService.loadedModelNames
        let loadedModelID = await transcriptionService.loadedModelID()
        XCTAssertEqual(loadedModelNames, [selectedModelId])
        XCTAssertEqual(loadedModelID, selectedModelId)
    }

    @MainActor
    func testIncompleteCaptureIsRejectedBeforeTranscription() async {
        audioService.mockSamples = Array(repeating: 0.1, count: 1_600)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        guard case .error(let message) = coordinator.state else {
            return XCTFail("Incomplete capture must surface an error")
        }
        let transcribeCallCount = await transcriptionService.transcribeCallCount
        let finalizeCount = await transcriptionService.finalizeLiveTranscriptionCallCount
        let cancelCount = await transcriptionService.cancelLiveSessionCallCount
        XCTAssertEqual(message, "Audio was dropped. Please dictate again.")
        XCTAssertEqual(transcribeCallCount, 0)
        XCTAssertEqual(finalizeCount, 0)
        XCTAssertGreaterThanOrEqual(cancelCount, 1)
        XCTAssertTrue(injectionService.injectedTexts.isEmpty)
    }

    func testCaptureCoverageUsesSixteenKilohertzClock() {
        XCTAssertEqual(
            DictationCoordinator.captureCoverage(sampleCount: 16_000, recordingDurationMs: 1_000),
            1,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            DictationCoordinator.captureCoverage(sampleCount: 4_800, recordingDurationMs: 1_000),
            0.3,
            accuracy: 0.0001
        )
    }

    // MARK: - Injection outcome handling

    @MainActor
    func testSuccessfulDictationPersistsInjectionMethod() async throws {
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)
        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        let saved = try await waitForTranscription()
        XCTAssertEqual(saved.injectionMethod, "paste")
        XCTAssertEqual(saved.text, "Hello world")
    }

    @MainActor
    func testUnverifiedCodexPasteCompletesWithoutFailurePill() async throws {
        injectionService.mockResult = .success(method: .unverifiedPaste)
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        let becameIdle = await waitUntil { self.coordinator.state == .idle }
        XCTAssertTrue(becameIdle, "An unreadable Codex editor is not an insertion failure")
        let saved = try await waitForTranscription()
        XCTAssertEqual(saved.injectionMethod, "unverified_paste")
    }

    @MainActor
    func testHistoryKeepsTheMicAndWhatTheModelHeard() async throws {
        audioService.activeInputDeviceName = "AirPods Pro"
        textProcessor.rewrite = { $0 + "." }
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        let saved = try await waitForTranscription()
        XCTAssertEqual(saved.text, "Hello world.")
        XCTAssertEqual(saved.rawText, "Hello world")
        XCTAssertEqual(saved.audioDevice, "AirPods Pro")
    }

    @MainActor
    func testFinalTranscriptIsInHistoryBeforeDestinationInjection() async throws {
        var historyWasVisibleAtInjection = false
        injectionService.onInject = { [weak self] text in
            guard let self else { return }
            historyWasVisibleAtInjection = (try? self.databaseManager.fetchRecent(limit: 1).first?.text) == text
        }
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        _ = try await waitForTranscription()
        XCTAssertTrue(
            historyWasVisibleAtInjection,
            "A completed transcript must survive even if the destination app fails during delivery"
        )
    }

    // MARK: - Interrupted during Polish

    /// The database a killed app leaves behind: the files as they are on
    /// disk at that moment, without closing or checkpointing anything.
    private func filesLeftByAKilledApp(_ store: URL) throws -> URL {
        let copy = store.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).db")
        for suffix in ["", "-wal"] {
            try FileManager.default.copyItem(atPath: store.path + suffix, toPath: copy.path + suffix)
        }
        return copy
    }

    /// Points the coordinator at a database on disk, as in the app.
    @MainActor
    private func useDatabaseOnDisk() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("interrupted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let store = folder.appendingPathComponent("orttaai.db")
        databaseManager = try DatabaseManager(dbQueue: DatabasePool(path: store.path))
        coordinator = DictationCoordinator(
            audioService: audioService,
            transcriptionService: transcriptionService,
            textProcessor: textProcessor,
            injectionService: injectionService,
            databaseManager: databaseManager,
            settings: settings,
            selectionCapture: selectionCapture,
            editProcessor: editProcessor,
            editLearner: editLearner,
            now: { [weak self] in self?.gestureNow ?? Date() }
        )
        coordinator.timing = quickTiming()
        return store
    }

    @MainActor
    func testDictationInterruptedDuringPolishIsInHistoryAfterRelaunch() async throws {
        let store = try useDatabaseOnDisk()
        audioService.activeInputDeviceName = "AirPods Pro"
        textProcessor.rewrite = { _ in "Hello, world." }
        var leftBehind: URL?
        textProcessor.duringPolish = { leftBehind = try? self.filesLeftByAKilledApp(store) }
        let saidAt = Date()

        await dictate("Hello world")

        // The app died here: relaunch on what was on disk at that moment.
        let relaunched = try DatabaseManager(dbQueue: DatabasePool(path: XCTUnwrap(leftBehind).path))
        XCTAssertEqual(try relaunched.fetchRecent().count, 0, "Polish was still running")
        XCTAssertEqual(try relaunched.recoverUnfinishedDictations(), 1)
        let rows = try relaunched.fetchRecent()
        XCTAssertEqual(rows.map(\.text), ["Hello world"], "The words as they were heard")
        XCTAssertEqual(rows.first?.audioDevice, "AirPods Pro")
        XCTAssertEqual(rows.first?.recordingDurationMs, 700)
        XCTAssertEqual(try XCTUnwrap(rows.first).createdAt.timeIntervalSince(saidAt), 0, accuracy: 10, "Dated when it was said")

        // The launch after that finds nothing more to recover.
        XCTAssertEqual(try relaunched.recoverUnfinishedDictations(), 0)
        XCTAssertEqual(try relaunched.fetchRecent().count, 1)

        // The same dictation without a crash: once in history, polished.
        XCTAssertEqual(try databaseManager.recoverUnfinishedDictations(), 0)
        let finished = try databaseManager.fetchRecent()
        XCTAssertEqual(finished.map(\.text), ["Hello, world."])
        XCTAssertEqual(finished.map(\.rawText), ["Hello world"])
        XCTAssertEqual(injectionService.injectedTexts, ["Hello, world."])
    }

    @MainActor
    func testDictationIsInHistoryOnceWhenPolishFails() async throws {
        textProcessor.error = NSError(domain: "polish", code: 1)

        await dictate("Hello world")

        XCTAssertEqual(try databaseManager.fetchRecent().map(\.text), ["Hello world"])
        XCTAssertEqual(try databaseManager.recoverUnfinishedDictations(), 0)
        XCTAssertEqual(injectionService.injectedTexts, ["Hello world"])
    }

    @MainActor
    func testDictationThatCouldNotBeKeptIsNotRiskedOnPolish() async throws {
        try await databaseManager.dbQueue.write { try $0.execute(sql: "DROP TABLE unfinished_dictation") }

        await dictate("Hello world")

        XCTAssertEqual(textProcessor.inputs.map(\.deferPolish), [true])
        XCTAssertEqual(injectionService.injectedTexts, ["Hello world"])
    }

    @MainActor
    func testInstructionInterruptedDuringTheEditIsInHistoryAfterRelaunch() async throws {
        let store = try useDatabaseOnDisk()
        selectionCapture.peekResult = .captured(CapturedSelection(text: "old sentence", method: .axRead))
        editProcessor.outcome = .edited(text: "Old.")
        var leftBehind: URL?
        editProcessor.duringEdit = { leftBehind = try? self.filesLeftByAKilledApp(store) }

        await dictate("Make this shorter.")

        let relaunched = try DatabaseManager(dbQueue: DatabasePool(path: XCTUnwrap(leftBehind).path))
        XCTAssertEqual(try relaunched.recoverUnfinishedDictations(), 1)
        XCTAssertEqual(try relaunched.fetchRecent().map(\.text), ["Make this shorter."])

        // Without a crash there's only the edit.
        _ = try await waitForTranscription()
        XCTAssertEqual(try databaseManager.recoverUnfinishedDictations(), 0)
        XCTAssertEqual(try databaseManager.fetchRecent().map(\.entryKind), ["edit"])
    }

    @MainActor
    func testFailedInjectionShowsErrorAndMarksHistoryEntryFailed() async throws {
        injectionService.mockResult = .failedAllMethods
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)
        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        // Wait for processing to finish and the error state to land.
        var sawClipboardError = false
        for _ in 0..<800 {
            if case .error(let message) = coordinator.state {
                XCTAssertEqual(message, "Couldn't insert text. Press Cmd+V to paste it.")
                sawClipboardError = true
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(sawClipboardError, "Total injection failure must surface an error, never a silent success")

        let saved = try await waitForTranscription()
        XCTAssertEqual(saved.injectionMethod, "failed", "Failed injection keeps its history entry, marked failed")
    }

    // MARK: - Tap vs hold (hands-free toggle)

    @MainActor
    func testHotkeyDownStartsRecordingImmediately() {
        settings.handsFreeModeEnabled = true
        coordinator.handleHotkeyDown()

        guard case .recording = coordinator.state else {
            return XCTFail("Recording must start on key-down, never waiting for tap/hold disambiguation")
        }
        XCTAssertFalse(coordinator.isHandsFreeRecording, "A press always begins as push-to-talk")

        gestureNow.addTimeInterval(1.0)
        coordinator.handleHotkeyUp()
    }

    @MainActor
    func testTapPromotesToHandsFree() {
        settings.handsFreeModeEnabled = true
        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()

        guard case .recording = coordinator.state else {
            return XCTFail("A tap must keep the recording running")
        }
        XCTAssertTrue(coordinator.isHandsFreeRecording)

        coordinator.stopRecording()
    }

    @MainActor
    func testHoldReleaseStopsRecording() {
        settings.handsFreeModeEnabled = true
        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.5)
        coordinator.handleHotkeyUp()

        if case .recording = coordinator.state {
            XCTFail("Releasing a hold must stop recording — push-to-talk semantics unchanged")
        }
        XCTAssertFalse(coordinator.isHandsFreeRecording)
    }

    @MainActor
    func testReleaseAtTapThresholdBoundaryIsHold() {
        settings.handsFreeModeEnabled = true
        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(HotkeyGestureInterpreter.tapMaxDuration)
        coordinator.handleHotkeyUp()

        if case .recording = coordinator.state {
            XCTFail("A release exactly at the threshold classifies as a hold and must stop")
        }
    }

    @MainActor
    func testReleaseJustUnderTapThresholdPromotes() {
        settings.handsFreeModeEnabled = true
        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(HotkeyGestureInterpreter.tapMaxDuration - 0.01)
        coordinator.handleHotkeyUp()

        XCTAssertTrue(
            coordinator.isHandsFreeRecording,
            "A hold shorter than the threshold is a tap by definition and goes hands-free"
        )
        coordinator.stopRecording()
    }

    @MainActor
    func testSecondTapStopsHandsFreeRecording() async {
        settings.handsFreeModeEnabled = true
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        XCTAssertTrue(coordinator.isHandsFreeRecording)

        // The recording must pass the 0.5s minimum so the stop finalizes.
        await record(for: 0.7)

        gestureNow.addTimeInterval(2.0)
        coordinator.handleHotkeyDown()
        if case .recording = coordinator.state {
            XCTFail("Second tap must stop the hands-free recording")
        }

        // The key-up that follows the stopping tap must not start anything.
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        if case .recording = coordinator.state {
            XCTFail("The release after a stopping tap must be inert")
        }

        let becameIdle = await waitUntil { self.coordinator.state == .idle }
        XCTAssertTrue(becameIdle, "The stopped hands-free recording must finalize back to idle")
        let transcribeCount = await transcriptionService.transcribeCallCount
        XCTAssertEqual(transcribeCount, 1)
    }

    @MainActor
    func testHotkeyEventsIgnoredWhileProcessing() async {
        settings.handsFreeModeEnabled = true
        await transcriptionService.setTranscribeDelayNsForTest(100_000_000)
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()
        guard case .processing = coordinator.state else {
            return XCTFail("Expected processing state, got \(coordinator.state)")
        }

        // A tap while processing must neither start a recording nor disturb
        // the in-flight pipeline.
        coordinator.handleHotkeyDown()
        guard case .processing = coordinator.state else {
            return XCTFail("Key-down while processing must be ignored, got \(coordinator.state)")
        }
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        guard case .processing = coordinator.state else {
            return XCTFail("Key-up while processing must be ignored, got \(coordinator.state)")
        }

        let becameIdle = await waitUntil(timeoutSeconds: 5) { self.coordinator.state == .idle }
        XCTAssertTrue(becameIdle)
    }

    @MainActor
    func testHotkeyEventsInErrorStateAreHandled() {
        audioService.shouldFail = true
        coordinator.handleHotkeyDown()
        guard case .error = coordinator.state else {
            return XCTFail("Mic failure should land in error state")
        }

        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        guard case .error = coordinator.state else {
            return XCTFail("Key-up in error state must be inert")
        }

        coordinator.handleHotkeyDown()
        guard case .error = coordinator.state else {
            return XCTFail("Key-down in error state must be inert")
        }
    }

    @MainActor
    func testTapStopsRecordingWhenHandsFreeDisabled() {
        settings.handsFreeModeEnabled = false
        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()

        if case .recording = coordinator.state {
            XCTFail("With hands-free disabled, every release stops — pure push-to-talk")
        }
        XCTAssertFalse(coordinator.isHandsFreeRecording)
    }

    @MainActor
    func testStartHandsFreeRecordingFromPanelButton() {
        settings.handsFreeModeEnabled = true
        coordinator.startHandsFreeRecording()
        XCTAssertTrue(coordinator.isHandsFreeRecording, "Mic-button sessions hold no key and are hands-free")
        coordinator.stopRecording()

        settings.handsFreeModeEnabled = false
        coordinator.startHandsFreeRecording()
        if case .recording = coordinator.state {
            XCTAssertFalse(coordinator.isHandsFreeRecording, "Disabled setting reverts to a plain recording")
        }
        coordinator.stopRecording()
    }

    @MainActor
    func testTapPlaysHandsFreeCueButHoldDoesNot() {
        settings.handsFreeModeEnabled = true
        var cues = 0
        coordinator.onTapPromotedToHandsFree = { cues += 1 }

        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.6)
        coordinator.handleHotkeyUp()
        XCTAssertEqual(cues, 0, "Releasing a hold doesn't switch to hands-free")

        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        XCTAssertEqual(cues, 1, "A tap confirms the switch once")
        coordinator.stopRecording()

        coordinator.startHandsFreeRecording()
        XCTAssertEqual(cues, 1, "The mic button starts hands-free; there's nothing to confirm")
        coordinator.stopRecording()
    }

    // MARK: - Right Option tap

    @MainActor
    func testRightOptionTapStartsHandsFree() {
        settings.handsFreeModeEnabled = true
        coordinator.handleRightOptionTap()

        guard case .recording = coordinator.state else {
            return XCTFail("A Right Option tap must start recording")
        }
        XCTAssertTrue(coordinator.isHandsFreeRecording)
        coordinator.stopRecording()
    }

    @MainActor
    func testRightOptionTogglesEvenWithHandsFreeSettingOff() {
        settings.handsFreeModeEnabled = false
        coordinator.handleRightOptionTap()
        XCTAssertTrue(
            coordinator.isHandsFreeRecording,
            "The key has no hold, so it always toggles"
        )
        coordinator.handleRightOptionTap()
        if case .recording = coordinator.state {
            XCTFail("The second tap must stop the recording")
        }
    }

    @MainActor
    func testSecondRightOptionTapStopsAndTranscribes() async {
        settings.handsFreeModeEnabled = true
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.handleRightOptionTap()
        await record(for: 0.7)
        coordinator.handleRightOptionTap()

        let becameIdle = await waitUntil { self.coordinator.state == .idle }
        XCTAssertTrue(becameIdle)
        let transcribeCount = await transcriptionService.transcribeCallCount
        XCTAssertEqual(transcribeCount, 1)
    }

    // MARK: - Right Command tap edits

    /// Taps Right Command, speaks `instruction`, and taps again to apply.
    @MainActor
    private func rightCommandEdit(_ instruction: String) async {
        // A message from the step before (under load, a slow recording can
        // end with one) must clear first: keys are ignored while it shows.
        _ = await waitUntil(timeoutSeconds: 4) { self.coordinator.state == .idle }
        await transcriptionService.setMockResultForTest(instruction)
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)
        coordinator.handleRightCommandTap()
        _ = await waitUntil {
            if case .recording = self.coordinator.state { return true }
            return false
        }
        XCTAssertTrue(coordinator.isEditSession)
        XCTAssertTrue(coordinator.isHandsFreeRecording, "A tap records until the next tap")
        await record(for: 0.7)
        coordinator.handleRightCommandTap()
        await waitForProcessing()
    }

    @MainActor
    func testRightCommandTapEditsTheSelection() async {
        selectionCapture.result = CapturedSelection(text: "teh original selektion", method: .axRead)
        editProcessor.outcome = .edited(text: "the original selection")

        await rightCommandEdit("fix the spelling")

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(editProcessor.receivedSelections, ["teh original selektion"])
        XCTAssertEqual(editProcessor.receivedInstructions, ["fix the spelling"])
        XCTAssertEqual(injectionService.injectedTexts, ["the original selection"])
    }

    @MainActor
    func testRightCommandTapWithNothingSelectedEditsTheLastDictation() async {
        await dictate("See you on Monday.")
        selectionCapture.result = nil
        selectionCapture.lastDictationIsSelectable = true
        editProcessor.outcome = .edited(text: "I look forward to seeing you on Monday.")

        await rightCommandEdit("make that more formal")

        XCTAssertEqual(editProcessor.receivedSelections, ["See you on Monday."])
        XCTAssertEqual(
            injectionService.injectedTexts,
            ["See you on Monday.", "I look forward to seeing you on Monday."]
        )
    }

    @MainActor
    func testRightCommandTapWithNothingToEditNeverRecords() async {
        selectionCapture.result = nil

        coordinator.handleRightCommandTap()
        let errored = await waitUntil { self.coordinator.state == .error(message: "Select text first") }

        XCTAssertTrue(errored)
        let beginCallCount = await transcriptionService.beginLiveSessionCallCount
        XCTAssertEqual(beginCallCount, 0)
    }

    @MainActor
    func testRightCommandTapIgnoredWithEditingOff() async {
        settings.editCommandsEnabled = false
        selectionCapture.result = CapturedSelection(text: "some text", method: .axRead)

        coordinator.handleRightCommandTap()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(selectionCapture.captureCallCount, 0)
    }

    @MainActor
    func testRightCommandTapNeverDisturbsADictation() async {
        coordinator.handleRightOptionTap()
        coordinator.handleRightCommandTap()
        try? await Task.sleep(nanoseconds: 200_000_000)

        guard case .recording = coordinator.state else {
            return XCTFail("The dictation keeps recording")
        }
        XCTAssertFalse(coordinator.isEditSession)
        XCTAssertEqual(selectionCapture.captureCallCount, 0)
        coordinator.stopRecording()
    }

    @MainActor
    func testRightOptionTapStopsAPushToTalkRecording() {
        settings.handsFreeModeEnabled = true
        coordinator.handleHotkeyDown()
        guard case .recording = coordinator.state else {
            return XCTFail("Expected the shortcut to start recording")
        }

        coordinator.handleRightOptionTap()
        if case .recording = coordinator.state {
            XCTFail("Either key stops the dictation in progress")
        }

        gestureNow.addTimeInterval(1.0)
        coordinator.handleHotkeyUp()
        if case .recording = coordinator.state {
            XCTFail("Letting go of the shortcut afterwards must not start anything")
        }
    }

    @MainActor
    func testRightOptionTapIgnoredWhileProcessing() async {
        await transcriptionService.setTranscribeDelayNsForTest(100_000_000)
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()
        guard case .processing = coordinator.state else {
            return XCTFail("Expected processing state, got \(coordinator.state)")
        }

        coordinator.handleRightOptionTap()
        guard case .processing = coordinator.state else {
            return XCTFail("A tap while processing must be ignored, got \(coordinator.state)")
        }

        let becameIdle = await waitUntil(timeoutSeconds: 5) { self.coordinator.state == .idle }
        XCTAssertTrue(becameIdle)
    }

    @MainActor
    func testRightOptionTapFailsCleanlyWhenTheMicFails() {
        audioService.shouldFail = true
        coordinator.handleRightOptionTap()
        guard case .error = coordinator.state else {
            return XCTFail("Mic failure should land in error state")
        }
        XCTAssertFalse(coordinator.isHandsFreeRecording)
    }

    // MARK: - Hands-free silence auto-stop

    @MainActor
    func testHandsFreeSilenceAutoStops() async {
        settings.handsFreeModeEnabled = true
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        // 1s of speech followed by 1.25s of dead silence.
        audioService.mockSamples =
            Array(repeating: 0.1, count: 16_000) + Array(repeating: 0, count: 20_000)

        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        XCTAssertTrue(coordinator.isHandsFreeRecording)

        recordingNow.addTimeInterval(1)
        let stopped = await waitUntil(timeoutSeconds: 4) {
            if case .recording = self.coordinator.state { return false }
            return true
        }
        XCTAssertTrue(stopped, "Sustained trailing silence must auto-stop a hands-free recording")

        // Let processing complete so the whole-recording decode has landed.
        let becameIdle = await waitUntil(timeoutSeconds: 4) { self.coordinator.state == .idle }
        XCTAssertTrue(becameIdle)
        let transcribeCount = await transcriptionService.transcribeCallCount
        XCTAssertEqual(transcribeCount, 1, "Auto-stop must decode, not skip, the recording")
    }

    @MainActor
    func testHandsFreeSilenceDoesNotStopWhenSpeechResumes() async {
        settings.handsFreeModeEnabled = true
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        // Speech, a 1.2s pause, then speech again at the tail: the trailing
        // silence window never fills.
        audioService.mockSamples =
            Array(repeating: 0.1, count: 16_000)
            + Array(repeating: 0, count: 19_200)
            + Array(repeating: 0.1, count: 3_200)

        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        XCTAssertTrue(coordinator.isHandsFreeRecording)

        await record(for: 1.5, polls: 20)
        guard case .recording = coordinator.state else {
            return XCTFail("Speech resuming before the silence threshold must keep recording")
        }
        coordinator.stopRecording()
    }

    @MainActor
    func testHandsFreeSilenceStopDisabledKeepsRecording() async {
        settings.handsFreeModeEnabled = true
        settings.handsFreeSilenceStopEnabled = false
        audioService.mockSamples =
            Array(repeating: 0.1, count: 16_000) + Array(repeating: 0, count: 32_000)

        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        XCTAssertTrue(coordinator.isHandsFreeRecording)

        await record(for: 1.5, polls: 20)
        guard case .recording = coordinator.state else {
            return XCTFail("With silence auto-stop off, only tap/stop/cap end a hands-free recording")
        }
        coordinator.stopRecording()
    }

    @MainActor
    func testPushToTalkIsNeverSilenceAutoStopped() async {
        settings.handsFreeModeEnabled = true
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        audioService.mockSamples =
            Array(repeating: 0.1, count: 16_000) + Array(repeating: 0, count: 32_000)

        coordinator.startRecording() // hold, never promoted
        await record(for: 1.5, polls: 20)

        guard case .recording = coordinator.state else {
            return XCTFail("Silence auto-stop must never apply to push-to-talk")
        }
        XCTAssertFalse(coordinator.isHandsFreeRecording)
        coordinator.stopRecording()
    }

    private func speech(seconds: Double) -> [Float] {
        [Float](repeating: 0.1, count: Int(seconds * 16_000))
    }

    private func silence(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    @MainActor
    private func isStillRecording() -> Bool {
        if case .recording = coordinator.state { return true }
        return false
    }

    @MainActor
    func testSingleTransientFrameNeverArmsOrStopsThePillSession() async {
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        // One 100ms burst (a click or bump), then dead silence.
        audioService.mockSamples = speech(seconds: 0.1) + silence(seconds: 6)

        coordinator.startHandsFreeRecording()
        XCTAssertTrue(coordinator.isHandsFreeRecording)

        await record(for: 1.5, polls: 20)
        XCTAssertTrue(isStillRecording(), "A single loud frame must not arm the silence auto-stop")

        coordinator.stopRecording()
        let end = recordedEnds.last
        XCTAssertEqual(end?.reason, .pillStop)
        XCTAssertEqual(end?.speechFrameCount, 1)
        XCTAssertEqual(end?.handsFreeArmed, false)
    }

    @MainActor
    func testSustainedSpeechThenSilenceAutoStopsPillSession() async {
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        audioService.mockSamples = speech(seconds: 1.0) + silence(seconds: 1.5)

        coordinator.startHandsFreeRecording()
        XCTAssertTrue(coordinator.isHandsFreeRecording)

        recordingNow.addTimeInterval(1)
        let stopped = await waitUntil(timeoutSeconds: 4) { !self.isStillRecording() }
        XCTAssertTrue(stopped, "Sustained speech followed by the silence window must auto-stop")

        let end = recordedEnds.first
        XCTAssertEqual(end?.reason, .silenceAutoStop)
        XCTAssertEqual(end?.handsFreeArmed, true)
        XCTAssertEqual(end?.silenceStopSeconds, 1.0)
        XCTAssertEqual(end?.speechFrameCount, 10)
        XCTAssertGreaterThanOrEqual(end?.trailingSilenceMs ?? 0, 1_000)
        XCTAssertEqual(end?.isHandsFree, true)
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    // MARK: - Hands-free auto-stop with the voice detector

    @MainActor
    func testVoiceDetectorStopsOverLoudNoise() async {
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        // Loud throughout (a fan as loud as speech); the voice is only the first second.
        audioService.mockSamples = speech(seconds: 3.0)
        coordinator.voiceDetector = MockVoiceDetector(speechSamples: 16_000)

        coordinator.startHandsFreeRecording()
        recordingNow.addTimeInterval(1)
        let stopped = await waitUntil(timeoutSeconds: 4) { !self.isStillRecording() }
        XCTAssertTrue(stopped, "Silence after the voice must stop it, however loud the room")

        let end = recordedEnds.first
        XCTAssertEqual(end?.reason, .silenceAutoStop)
        XCTAssertEqual(end?.voiceDetected, 4 * 4_096 * 1_000 / 16_000)
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testVoiceDetectorKeepsSoftSpeechRecording() async {
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        // Loudness would stop this after a second; the voice detector hears talking throughout.
        audioService.mockSamples = speech(seconds: 1.0) + silence(seconds: 2.5)
        coordinator.voiceDetector = MockVoiceDetector(speechSamples: .max)

        coordinator.startHandsFreeRecording()
        await record(for: 1.5, polls: 20)
        XCTAssertTrue(isStillRecording(), "A voice the detector hears keeps the recording open")

        coordinator.stopRecording()
        XCTAssertNotEqual(recordedEnds.last?.reason, .silenceAutoStop)
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testFailingVoiceDetectorFallsBackToLoudness() async {
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        audioService.mockSamples = speech(seconds: 1.0) + silence(seconds: 1.5)
        let detector = MockVoiceDetector(speechSamples: .max, fails: true)
        coordinator.voiceDetector = detector

        coordinator.startHandsFreeRecording()
        recordingNow.addTimeInterval(1)
        let stopped = await waitUntil(timeoutSeconds: 4) { !self.isStillRecording() }
        XCTAssertTrue(stopped, "Loudness takes over when the detector fails")
        XCTAssertEqual(recordedEnds.first?.reason, .silenceAutoStop)
        XCTAssertNil(recordedEnds.first?.voiceDetected)
        let calls = await detector.calls
        XCTAssertEqual(calls, 1, "A failed detector isn't asked again in the same recording")
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testSilenceOnlyPillSessionNeverAutoStops() async {
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        audioService.mockSamples = silence(seconds: 8)

        coordinator.startHandsFreeRecording()
        await record(for: 1.5, polls: 20)

        XCTAssertTrue(isStillRecording(), "Never stop before any speech has been heard")
        coordinator.stopRecording()
    }

    @MainActor
    func testSpeechResumingInsideWindowKeepsPillSessionRecording() async {
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        audioService.mockSamples = speech(seconds: 1.0) + silence(seconds: 0.8) + speech(seconds: 0.4)

        coordinator.startHandsFreeRecording()
        await record(for: 1.5, polls: 20)

        XCTAssertTrue(isStillRecording())
        coordinator.stopRecording()
    }

    @MainActor
    func testDefaultSilenceWindowIsFourSecondsAndToleratesLongPauses() async {
        XCTAssertEqual(settings.handsFreeSilenceStopSeconds, 4.0)
        XCTAssertEqual(settings.effectiveHandsFreeSilenceStopSeconds, 4.0)
        // A 3s thinking pause is well inside the default window.
        audioService.mockSamples = speech(seconds: 1.0) + silence(seconds: 3.0)

        coordinator.startHandsFreeRecording()
        await record(for: 1.5, polls: 20)
        XCTAssertTrue(isStillRecording())
        coordinator.stopRecording()
        _ = await waitUntil { self.coordinator.state == .idle }

        // A pause past the window ends the session.
        audioService.mockSamples = speech(seconds: 1.0) + silence(seconds: 4.5)
        coordinator.startHandsFreeRecording()
        recordingNow.addTimeInterval(1)
        let stopped = await waitUntil(timeoutSeconds: 4) { !self.isStillRecording() }
        XCTAssertTrue(stopped)
        XCTAssertEqual(recordedEnds.last?.reason, .silenceAutoStop)
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testSilenceWindowClampsToOneToTenSeconds() {
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 0.2
        XCTAssertEqual(settings.effectiveHandsFreeSilenceStopSeconds, 1.0)
        settings.handsFreeSilenceStopSeconds = 7.5
        XCTAssertEqual(settings.effectiveHandsFreeSilenceStopSeconds, 7.5)
        settings.handsFreeSilenceStopSeconds = 10
        XCTAssertEqual(settings.effectiveHandsFreeSilenceStopSeconds, 10)
        settings.handsFreeSilenceStopSeconds = 25
        XCTAssertEqual(settings.effectiveHandsFreeSilenceStopSeconds, 10)
        settings.handsFreeSilenceStopEnabled = false
        XCTAssertNil(settings.effectiveHandsFreeSilenceStopSeconds)
    }

    @MainActor
    func testPollingScansOnlyTheUnscannedSuffix() async {
        settings.handsFreeSilenceStopEnabled = true
        settings.handsFreeSilenceStopSeconds = 10
        audioService.mockSamples = speech(seconds: 1.0) + silence(seconds: 2.0)

        coordinator.startHandsFreeRecording()
        await record(for: 1.2, polls: 20)
        coordinator.stopRecording()

        // Seeded once from the start, then never re-copied from the front.
        XCTAssertEqual(audioService.requestedSnapshotStarts.first, 0)
        XCTAssertLessThanOrEqual(audioService.requestedSnapshotStarts.filter { $0 == 0 }.count, 1)
    }

    // MARK: - Recording end reasons

    @MainActor
    func testHoldReleaseIsRecordedAsPushToTalk() async {
        settings.handsFreeModeEnabled = true
        audioService.mockSamples = speech(seconds: 2.5)

        coordinator.handleHotkeyDown()
        await record(for: 0.7)
        gestureNow.addTimeInterval(1.0)
        coordinator.handleHotkeyUp()

        let end = recordedEnds.last
        XCTAssertEqual(end?.reason, .holdRelease)
        XCTAssertEqual(end?.isHandsFree, false)
        XCTAssertNil(end?.silenceStopSeconds)
        XCTAssertEqual(end?.handsFreeArmed, false)
        XCTAssertEqual(end?.speechFrameCount, 25, "Push-to-talk stats come from the finished recording")
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testHoldToTalkIsNeverAutoStoppedWhateverTheSilence() async {
        settings.handsFreeModeEnabled = true
        settings.handsFreeSilenceStopSeconds = 1.0
        audioService.mockSamples = speech(seconds: 1.0) + silence(seconds: 6)

        coordinator.handleHotkeyDown()
        await record(for: 1.5, polls: 20)

        XCTAssertTrue(isStillRecording())
        XCTAssertTrue(recordedEnds.isEmpty)
        gestureNow.addTimeInterval(1.0)
        coordinator.handleHotkeyUp()
        XCTAssertEqual(recordedEnds.last?.reason, .holdRelease)
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testHotkeyTapStopIsRecorded() async {
        settings.handsFreeModeEnabled = true
        settings.handsFreeSilenceStopEnabled = false
        audioService.mockSamples = speech(seconds: 2.5)

        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        XCTAssertTrue(coordinator.isHandsFreeRecording)
        await record(for: 0.7)
        coordinator.handleHotkeyDown()

        XCTAssertEqual(recordedEnds.last?.reason, .hotkeyTapStop)
        XCTAssertEqual(recordedEnds.last?.isHandsFree, true)
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testPillStopIsRecorded() async {
        settings.handsFreeSilenceStopEnabled = false
        audioService.mockSamples = speech(seconds: 2.5)

        coordinator.startHandsFreeRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        XCTAssertEqual(recordedEnds.last?.reason, .pillStop)
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testCapTimerStopIsRecorded() async {
        settings.handsFreeSilenceStopEnabled = false
        coordinator.handsFreeMaxDurationOverride = 2
        coordinator.timing.countdownTickNs = 50_000_000
        audioService.mockSamples = speech(seconds: 3)

        coordinator.startHandsFreeRecording()
        recordingNow.addTimeInterval(2)
        let stopped = await waitUntil(timeoutSeconds: 5) { !self.isStillRecording() }

        XCTAssertTrue(stopped)
        XCTAssertEqual(recordedEnds.last?.reason, .capTimer)
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    func testCaptureCompletenessKeepsMostlyCompleteRecordings() {
        typealias Coordinator = DictationCoordinator
        XCTAssertEqual(Coordinator.captureCompleteness(sampleCount: 1_600_000, coverage: 0.95), .complete)
        XCTAssertEqual(Coordinator.captureCompleteness(sampleCount: 1_600_000, coverage: 0.90), .complete)
        XCTAssertEqual(
            Coordinator.captureCompleteness(sampleCount: 1_000_000, coverage: 0.72), .partial,
            "An 80-second dictation that lost a fifth of its audio is still worth keeping"
        )
        XCTAssertEqual(Coordinator.captureCompleteness(sampleCount: 48_000, coverage: 0.5), .partial)
        XCTAssertEqual(Coordinator.captureCompleteness(sampleCount: 1_000_000, coverage: 0.49), .dropped)
        XCTAssertEqual(
            Coordinator.captureCompleteness(sampleCount: 47_999, coverage: 0.8), .dropped,
            "Under three seconds of audio is fragments, not a dictation"
        )
    }

    @MainActor
    func testPartlyDroppedRecordingIsInsertedWithANotice() async {
        // 3 s of audio over a 4 s recording: 75% arrived.
        audioService.mockSamples = Array(repeating: 0.1, count: 48_000)
        audioService.activeInputTransport = .bluetooth
        audioService.captureRestartCount = 1

        coordinator.startRecording()
        await record(for: 4)
        coordinator.stopRecording()

        let noticeShown = await waitUntil {
            if case .error(let message) = self.coordinator.state {
                return message == "Some audio was lost. The rest was inserted."
            }
            return false
        }
        XCTAssertTrue(noticeShown, "Keeping a partial recording must say so")
        XCTAssertEqual(injectionService.injectedTexts.count, 1, "What was heard is inserted, not thrown away")
        let end = try? XCTUnwrap(recordedEnds.last)
        XCTAssertEqual(end?.reason, .pillStop)
        XCTAssertEqual(end?.captureCoverage ?? 0, 0.75, accuracy: 0.05)
        XCTAssertEqual(end?.inputTransport, .bluetooth)
        XCTAssertEqual(end?.captureRestarts, 1)
    }

    @MainActor
    func testTooShortRecordingIsRecorded() {
        coordinator.startRecording()
        coordinator.stopRecording()

        XCTAssertEqual(recordedEnds.last?.reason, .tooShort)
        XCTAssertEqual(coordinator.state, .idle)
    }

    @MainActor
    func testDroppedAudioIsRecorded() async {
        coordinator.timing.errorDismissNs = 100_000_000
        audioService.mockSamples = speech(seconds: 0.1)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        XCTAssertEqual(recordedEnds.last?.reason, .audioDropped)
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    @MainActor
    func testCaptureStartFailureIsRecorded() {
        audioService.shouldFail = true
        coordinator.startRecording()

        XCTAssertEqual(recordedEnds.last?.reason, .captureFailed)
        XCTAssertEqual(recordedEnds.last?.recordingDurationMs, 0)
    }

    @MainActor
    func testFailedHealthRecoveryIsRecorded() async {
        // No samples ever arrive and the recovery restart fails.
        audioService.mockSamples = []
        audioService.failStartCaptureFromCall = 2
        coordinator.timing.audioHealthCheckNs = 50_000_000
        coordinator.timing.audioRecoveryNs = 20_000_000

        coordinator.startRecording()
        let failed = await waitUntil(timeoutSeconds: 4) {
            if case .error = self.coordinator.state { return true }
            return false
        }

        XCTAssertTrue(failed)
        XCTAssertEqual(recordedEnds.last?.reason, .captureFailed)
    }

    // MARK: - Capture start failure messages

    @MainActor
    func testStartFailureMessagesAreHonest() {
        XCTAssertEqual(
            DictationCoordinator.startFailureMessage(for: OrttaaiError.microphoneAccessDenied),
            "Microphone access needed"
        )
        XCTAssertEqual(
            DictationCoordinator.startFailureMessage(for: OrttaaiError.noAudioInput),
            "No microphone signal"
        )
        XCTAssertEqual(
            DictationCoordinator.startFailureMessage(for: NSError(domain: "com.apple.coreaudio.avfaudio", code: -10868)),
            "Can't start recording"
        )
    }

    @MainActor
    func testNoInputDeviceShowsMicSignalMessageNotPermissionMessage() {
        audioService.shouldFail = true
        audioService.startCaptureError = OrttaaiError.noAudioInput
        coordinator.startRecording()

        XCTAssertEqual(coordinator.state, .error(message: "No microphone signal"))
    }

    // MARK: - Hands-free duration cap

    @MainActor
    func testHandsFreeCapCountsDownAndStops() async {
        settings.handsFreeModeEnabled = true
        settings.handsFreeSilenceStopEnabled = false
        coordinator.handsFreeMaxDurationOverride = 3
        coordinator.timing.countdownTickNs = 100_000_000
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.handleHotkeyDown()
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        XCTAssertTrue(coordinator.isHandsFreeRecording)

        let sawCountdown = await waitUntil(timeoutSeconds: 2) {
            self.coordinator.countdownSeconds != nil
        }
        XCTAssertTrue(sawCountdown, "The hands-free cap reuses the countdown warning UX")
        recordingNow.addTimeInterval(3)

        let stopped = await waitUntil(timeoutSeconds: 6) {
            if case .recording = self.coordinator.state { return false }
            return true
        }
        XCTAssertTrue(stopped, "The hands-free cap must stop the recording — not the push-to-talk cap")
    }

    func testStoredRecordingCapsAreClampedToSupportedRanges() {
        settings.handsFreeMaxRecordingDuration = 3
        XCTAssertEqual(settings.effectiveHandsFreeMaxRecordingDuration, 120)
        settings.handsFreeMaxRecordingDuration = 100_000
        XCTAssertEqual(settings.effectiveHandsFreeMaxRecordingDuration, 1800)
        settings.handsFreeMaxRecordingDuration = 600
        XCTAssertEqual(settings.effectiveHandsFreeMaxRecordingDuration, 600)

        let pushToTalk = settings.maxRecordingDuration
        defer { settings.maxRecordingDuration = pushToTalk }
        settings.maxRecordingDuration = 300
        XCTAssertEqual(settings.effectiveMaxRecordingDuration, 300, "5 min is a supported push-to-talk limit")
        settings.maxRecordingDuration = 100_000
        XCTAssertEqual(settings.effectiveMaxRecordingDuration, 300)
    }

    /// Regression: a leaked 3s hands-free cap made the pill's mic button
    /// count down and cut the recording off after ~3 seconds.
    @MainActor
    func testPillStartedRecordingIgnoresTinyStoredCap() async {
        settings.handsFreeModeEnabled = true
        settings.handsFreeSilenceStopEnabled = false
        settings.handsFreeMaxRecordingDuration = 3
        coordinator.timing.countdownTickNs = 10_000_000
        audioService.mockSamples = speech(seconds: 5)

        coordinator.startHandsFreeRecording()
        XCTAssertTrue(coordinator.isHandsFreeRecording)
        await record(for: 3.5, polls: 20)

        XCTAssertTrue(coordinator.isHandsFreeRecording, "A tiny stored cap must not end the recording")
        XCTAssertNil(coordinator.countdownSeconds, "No countdown until the final 20s of the clamped cap")
        coordinator.stopRecording()
        XCTAssertEqual(recordedEnds.last?.reason, .pillStop)
        _ = await waitUntil { self.coordinator.state == .idle }
    }

    // MARK: - History persistence failure

    @MainActor
    func testHistorySaveFailurePostsBreadcrumbNotification() async {
        let failingStore = FailingHistoryStore()
        coordinator = DictationCoordinator(
            audioService: audioService,
            transcriptionService: transcriptionService,
            textProcessor: textProcessor,
            injectionService: injectionService,
            databaseManager: failingStore,
            settings: settings,
            now: { [weak self] in self?.gestureNow ?? Date() }
        )
        coordinator.timing = quickTiming()
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        let notified = XCTNSNotificationExpectation(name: .transcriptionHistorySaveDidFail)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()

        await fulfillment(of: [notified], timeout: 5)
        XCTAssertEqual(
            failingStore.saveAttempts,
            DictationCoordinator.historySaveAttempts,
            "The store must be retried the full bounded-retry budget before failing loudly"
        )
    }

    // MARK: - Voice edit commands

    @MainActor
    func testEditCommandWithNoSelectionShowsErrorAndNeverRecords() async {
        settings.editCommandsEnabled = true
        selectionCapture.result = nil

        coordinator.handleEditHotkeyDown()
        let errored = await waitUntil {
            if case .error = self.coordinator.state { return true }
            return false
        }

        XCTAssertTrue(errored, "No selection must surface a pill error")
        if case .error(let message) = coordinator.state {
            XCTAssertEqual(message, "Select text first")
        }
        XCTAssertEqual(selectionCapture.captureCallCount, 1)
        XCTAssertTrue(selectionCapture.selectInsertedTexts.isEmpty, "Nothing was dictated to fall back on")
        let beginCallCount = await transcriptionService.beginLiveSessionCallCount
        XCTAssertEqual(beginCallCount, 0, "No recording may start without a selection")
    }

    @MainActor
    func testEditCommandOnSecureFieldShowsHonestErrorAndNeverRecords() async {
        settings.editCommandsEnabled = true
        selectionCapture.scriptedResult = .blockedSecureField

        coordinator.handleEditHotkeyDown()
        let errored = await waitUntil {
            if case .error = self.coordinator.state { return true }
            return false
        }

        XCTAssertTrue(errored, "A secure focused field must surface a pill error")
        if case .error(let message) = coordinator.state {
            XCTAssertEqual(message, "Can't edit password fields")
        }
        let beginCallCount = await transcriptionService.beginLiveSessionCallCount
        XCTAssertEqual(beginCallCount, 0, "No recording may start on a secure field")
    }

    @MainActor
    func testEditCommandDisabledIgnoresTheShortcut() async {
        settings.editCommandsEnabled = false
        selectionCapture.result = CapturedSelection(text: "some text", method: .axRead)

        coordinator.handleEditHotkeyDown()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(selectionCapture.captureCallCount, 0)
    }

    @MainActor
    func testEditCommandRecordsInstructionAndReplacesSelection() async throws {
        settings.editCommandsEnabled = true
        settings.handsFreeModeEnabled = true
        selectionCapture.result = CapturedSelection(text: "teh original selektion", method: .axRead)
        editProcessor.outcome = .edited(text: "the original selection")
        await transcriptionService.setMockResultForTest("fix the spelling")
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.handleEditHotkeyDown()
        let recording = await waitUntil {
            if case .recording = self.coordinator.state { return true }
            return false
        }
        XCTAssertTrue(recording, "Edit recording must start once the selection is captured")
        XCTAssertTrue(coordinator.isEditSession)

        // Tap release promotes to hands-free just like dictation.
        gestureNow.addTimeInterval(0.1)
        coordinator.handleEditHotkeyUp()
        XCTAssertTrue(coordinator.isHandsFreeRecording)

        await record(for: 0.7)
        coordinator.stopRecording()

        let becameIdle = await waitUntil(timeoutSeconds: 5) { self.coordinator.state == .idle }
        XCTAssertTrue(becameIdle)

        XCTAssertEqual(editProcessor.receivedSelections, ["teh original selektion"])
        XCTAssertEqual(editProcessor.receivedInstructions, ["fix the spelling"])
        XCTAssertEqual(injectionService.injectedTexts, ["the original selection"], "The edit result replaces the selection via verified injection")

        let saved = try await waitForTranscription()
        XCTAssertEqual(saved.entryKind, "edit")
        XCTAssertEqual(saved.editInstruction, "fix the spelling")
        XCTAssertEqual(saved.text, "the original selection")
        XCTAssertEqual(saved.injectionMethod, "paste")
        XCTAssertFalse(coordinator.isEditSession, "Session context resets after completion")
    }

    @MainActor
    func testEditFailureLeavesSelectionUntouchedWithHonestError() async {
        settings.editCommandsEnabled = true
        selectionCapture.result = CapturedSelection(text: "original words", method: .clipboardCopy)
        editProcessor.outcome = .failed(reason: "Couldn't apply the edit")
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.handleEditHotkeyDown()
        _ = await waitUntil {
            if case .recording = self.coordinator.state { return true }
            return false
        }
        await record(for: 0.7)
        coordinator.stopRecording()

        let errored = await waitUntil(timeoutSeconds: 5) {
            if case .error(let message) = self.coordinator.state {
                return message == "Couldn't apply the edit"
            }
            return false
        }
        XCTAssertTrue(errored, "A failed edit must show an honest pill error")
        XCTAssertTrue(injectionService.injectedTexts.isEmpty, "Nothing may be injected when the edit fails")
    }

    // MARK: - Editing from the dictation shortcut

    /// One push-to-talk dictation from key-down to the end of processing.
    @MainActor
    private func dictate(_ words: String) async {
        await transcriptionService.setMockResultForTest(words)
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)
        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()
        await waitForProcessing()
    }

    @MainActor
    func testInstructionOnDictationKeyEditsTheSelection() async throws {
        selectionCapture.peekResult = .captured(CapturedSelection(text: "teh original selektion", method: .axRead))
        editProcessor.outcome = .edited(text: "the original selection")

        await dictate("Fix the spelling.")

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(editProcessor.receivedSelections, ["teh original selektion"])
        XCTAssertEqual(editProcessor.receivedInstructions, ["Fix the spelling."])
        XCTAssertEqual(injectionService.injectedTexts, ["the original selection"])
        XCTAssertEqual(selectionCapture.captureCallCount, 0, "The dictation shortcut never presses Cmd+C")
        let saved = try await waitForTranscription()
        XCTAssertEqual(saved.entryKind, "edit")
        XCTAssertFalse(coordinator.isEditSession)
    }

    @MainActor
    func testOrdinaryWordsOnDictationKeyReplaceTheSelection() async {
        selectionCapture.peekResult = .captured(CapturedSelection(text: "old sentence", method: .axRead))

        await dictate("Thanks, see you on Monday.")

        XCTAssertTrue(editProcessor.receivedInstructions.isEmpty, "Dictation over a selection is not an edit")
        XCTAssertEqual(injectionService.injectedTexts, ["Thanks, see you on Monday."])
    }

    @MainActor
    func testInstructionWithNothingSelectedIsDictatedAsText() async {
        selectionCapture.peekResult = .noSelection

        await dictate("Fix the spelling.")

        XCTAssertTrue(editProcessor.receivedInstructions.isEmpty)
        XCTAssertEqual(injectionService.injectedTexts, ["Fix the spelling."])
    }

    @MainActor
    func testDictationKeyEditingCanBeTurnedOff() async {
        settings.editWithDictationKeyEnabled = false
        selectionCapture.peekResult = .captured(CapturedSelection(text: "old sentence", method: .axRead))

        await dictate("Fix the spelling.")

        XCTAssertEqual(selectionCapture.peekCallCount, 0)
        XCTAssertTrue(editProcessor.receivedInstructions.isEmpty)
        XCTAssertEqual(injectionService.injectedTexts, ["Fix the spelling."])
    }

    @MainActor
    func testInstructionForTooLongSelectionIsNotTypedOverIt() async {
        selectionCapture.peekResult = .captured(CapturedSelection(
            text: String(repeating: "a", count: AppSettings.editCommandMaxChars + 1),
            method: .axRead
        ))

        await dictate("Make this shorter.")

        XCTAssertEqual(coordinator.state, .error(message: "Selection too long to edit"))
        XCTAssertTrue(injectionService.injectedTexts.isEmpty, "The instruction must not replace the selection")
        XCTAssertTrue(editProcessor.receivedInstructions.isEmpty)
    }

    @MainActor
    func testDictationKeyTypesTheWordsWhenNoEditModelIsRunning() async {
        selectionCapture.peekResult = .captured(CapturedSelection(text: "old sentence", method: .axRead))
        editProcessor.outcome = .unavailable(reason: "Couldn't reach the edit model")

        await dictate("Make this shorter.")

        XCTAssertEqual(coordinator.state, .idle, "Without a local model the shortcut works as it always did")
        XCTAssertEqual(injectionService.injectedTexts, ["Make this shorter."])
    }

    @MainActor
    func testDictationKeyShowsTheErrorWhenTheModelFails() async throws {
        selectionCapture.peekResult = .captured(CapturedSelection(text: "old sentence", method: .axRead))
        editProcessor.outcome = .failed(reason: "Couldn't apply the edit")

        await dictate("Make this shorter.")

        XCTAssertEqual(coordinator.state, .error(message: "Couldn't apply the edit"))
        XCTAssertTrue(injectionService.injectedTexts.isEmpty, "The selection is left as it was")
        let saved = try await waitForTranscription()
        XCTAssertEqual(saved.text, "Make this shorter.", "The spoken words still reach History")
        XCTAssertNotEqual(saved.entryKind, "edit")
    }

    @MainActor
    func testEditThatCouldNotBePastedIsInHistoryOnce() async throws {
        selectionCapture.peekResult = .captured(CapturedSelection(text: "old sentence", method: .axRead))
        editProcessor.outcome = .edited(text: "Old.")
        injectionService.mockResult = .failedAllMethods

        await dictate("Make this shorter.")

        XCTAssertEqual(coordinator.state, .error(message: "Couldn't insert the edit. Press Cmd+V to paste it."))
        _ = try await waitForTranscription()
        try? await Task.sleep(nanoseconds: 300_000_000)
        let rows = try databaseManager.fetchRecent(limit: 10)
        XCTAssertEqual(rows.map(\.entryKind), ["edit"], "The edit is saved; the instruction isn't saved again as a dictation")
    }

    @MainActor
    func testEditIsNotPastedWhenTheSelectionMovedAway() async {
        selectionCapture.result = CapturedSelection(text: "teh original", method: .axRead)
        selectionCapture.selectionStillThere = false
        editProcessor.outcome = .edited(text: "the original")

        await rightCommandEdit("fix the spelling")

        XCTAssertEqual(coordinator.state, .error(message: "The selection changed, so nothing was replaced"))
        XCTAssertTrue(injectionService.injectedTexts.isEmpty, "Pasting would add the result beside the original")
    }

    @MainActor
    func testEditIsNotPastedWhenTheSelectionChangedWhileItsAppWasAway() async {
        // Another app came to the front while the model worked. The paste
        // waits for this one to come back, and by then a click has moved
        // the selection.
        selectionCapture.result = CapturedSelection(text: "teh original", method: .axRead)
        editProcessor.outcome = .edited(text: "the original")
        injectionService.whileAppIsAway = { [selectionCapture] in
            selectionCapture?.selectionStillThere = false
        }

        await rightCommandEdit("fix the spelling")

        XCTAssertEqual(coordinator.state, .error(message: "The selection changed, so nothing was replaced"))
        XCTAssertTrue(injectionService.injectedTexts.isEmpty, "Pasting would add the result beside the original")
    }

    @MainActor
    func testEditStillPastesWhenItsAppComesBackWithTheSelection() async {
        selectionCapture.result = CapturedSelection(text: "teh original", method: .axRead)
        editProcessor.outcome = .edited(text: "the original")
        injectionService.whileAppIsAway = {}

        await rightCommandEdit("fix the spelling")

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(injectionService.injectedTexts, ["the original"])
    }

    @MainActor
    func testEditKeyLoadsTheEditModelWhileTheInstructionIsSpoken() async {
        await dictate("Thanks, see you on Monday.")
        XCTAssertEqual(editProcessor.warmCount, 0, "A dictation doesn't load the edit model")

        selectionCapture.result = CapturedSelection(text: "teh original", method: .axRead)
        editProcessor.outcome = .edited(text: "the original")
        await rightCommandEdit("fix the spelling")

        XCTAssertEqual(editProcessor.warmCount, 1)
    }

    @MainActor
    func testClipboardCaptureSkipsTheSelectionRecheck() async {
        // Apps that hide their selection from Accessibility can't be re-read.
        selectionCapture.result = CapturedSelection(text: "teh original", method: .clipboardCopy)
        selectionCapture.selectionStillThere = false
        editProcessor.outcome = .edited(text: "the original")

        await rightCommandEdit("fix the spelling")

        XCTAssertEqual(injectionService.injectedTexts, ["the original"])
    }

    @MainActor
    func testEditShortcutStillReportsAnUnavailableModel() async {
        selectionCapture.result = CapturedSelection(text: "some text", method: .axRead)
        editProcessor.outcome = .unavailable(reason: "Couldn't reach the edit model")

        await rightCommandEdit("make this shorter")

        XCTAssertEqual(coordinator.state, .error(message: "Couldn't reach the edit model"))
        XCTAssertTrue(injectionService.injectedTexts.isEmpty)
    }

    @MainActor
    func testOrdinaryDictationNeverWaitsForTheSelectionLookup() async {
        selectionCapture.peekResult = .captured(CapturedSelection(text: "old sentence", method: .axRead))
        selectionCapture.peekDelayNs = 5_000_000_000

        let started = Date()
        await dictate("Thanks, see you on Monday.")

        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "Only instruction-like words wait for it")
        XCTAssertEqual(injectionService.injectedTexts, ["Thanks, see you on Monday."])
    }

    @MainActor
    func testDictationKeyEditingIsEnglishOnly() async {
        settings.dictationLanguage = "fr"
        selectionCapture.peekResult = .captured(CapturedSelection(text: "old sentence", method: .axRead))

        await dictate("Make this shorter.")

        XCTAssertEqual(selectionCapture.peekCallCount, 0)
        XCTAssertTrue(editProcessor.receivedInstructions.isEmpty)
    }

    // MARK: - Editing the last dictation with nothing selected

    @MainActor
    func testFailedEditOfTheLastDictationPutsTheCaretBack() async {
        await dictate("See you on Monday.")
        selectionCapture.result = nil
        selectionCapture.lastDictationIsSelectable = true
        editProcessor.outcome = .failed(reason: "Couldn't apply the edit")

        await rightCommandEdit("make that more formal")

        XCTAssertEqual(coordinator.state, .error(message: "Couldn't apply the edit"))
        _ = await waitUntil { !self.selectionCapture.deselectedTexts.isEmpty }
        XCTAssertEqual(
            selectionCapture.deselectedTexts,
            ["See you on Monday."],
            "The next key typed must not replace the dictation"
        )
    }

    @MainActor
    func testSuccessfulEditOfTheLastDictationLeavesTheCaretAlone() async {
        await dictate("See you on Monday.")
        selectionCapture.result = nil
        selectionCapture.lastDictationIsSelectable = true
        editProcessor.outcome = .edited(text: "See you Monday.")

        await rightCommandEdit("make that shorter")

        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(selectionCapture.deselectedTexts.isEmpty)
    }

    @MainActor
    func testANewDictationReplacesTheLastOneEvenIfItFailsToInsert() async {
        coordinator.timing.errorDismissNs = 100_000_000
        await dictate("See you on Monday.")
        injectionService.mockResult = .failedAllMethods
        await dictate("Second message.")
        // Its error clears by itself; keys are ignored until then.
        _ = await waitUntil(timeoutSeconds: 4) { self.coordinator.state == .idle }
        injectionService.mockResult = .success(method: .paste)
        selectionCapture.result = nil
        selectionCapture.lastDictationIsSelectable = true

        coordinator.handleRightCommandTap()
        let errored = await waitUntil { self.coordinator.state == .error(message: "Select text first") }

        XCTAssertTrue(errored, "The edit never reaches past the newest dictation to an older one")
        XCTAssertTrue(selectionCapture.selectInsertedTexts.isEmpty)
    }

    @MainActor
    func testTooLongLastDictationIsNeverSelected() async {
        let long = String(repeating: "word ", count: 400)
        await dictate(long)
        selectionCapture.result = nil
        selectionCapture.lastDictationIsSelectable = true

        coordinator.handleRightCommandTap()
        let errored = await waitUntil { self.coordinator.state == .error(message: "Selection too long to edit") }

        XCTAssertTrue(errored)
        XCTAssertTrue(selectionCapture.selectInsertedTexts.isEmpty, "Nothing is selected in the field")
    }

    @MainActor
    func testEditShortcutWithNothingSelectedWorksOnTheLastDictation() async {
        settings.handsFreeModeEnabled = true
        await dictate("See you on Monday.")
        XCTAssertEqual(injectionService.injectedTexts, ["See you on Monday."])

        selectionCapture.result = nil
        selectionCapture.lastDictationIsSelectable = true
        editProcessor.outcome = .edited(text: "I look forward to seeing you on Monday.")
        await transcriptionService.setMockResultForTest("make that more formal")

        coordinator.handleEditHotkeyDown()
        let recording = await waitUntil {
            if case .recording = self.coordinator.state { return true }
            return false
        }
        XCTAssertTrue(recording, "The edit records once the last dictation is selected")
        XCTAssertTrue(coordinator.isEditSession)
        XCTAssertEqual(selectionCapture.selectInsertedTexts, ["See you on Monday."])

        await record(for: 0.7)
        coordinator.stopRecording()
        _ = await waitUntil(timeoutSeconds: 5) { self.coordinator.state == .idle }

        XCTAssertEqual(editProcessor.receivedSelections, ["See you on Monday."])
        XCTAssertEqual(
            injectionService.injectedTexts,
            ["See you on Monday.", "I look forward to seeing you on Monday."]
        )
    }

    @MainActor
    func testEditShortcutSaysSelectTextWhenTheLastDictationIsGone() async {
        await dictate("See you on Monday.")
        selectionCapture.result = nil
        selectionCapture.lastDictationIsSelectable = false

        coordinator.handleEditHotkeyDown()
        let errored = await waitUntil { self.coordinator.state == .error(message: "Select text first") }

        XCTAssertTrue(errored)
        XCTAssertEqual(selectionCapture.selectInsertedTexts, ["See you on Monday."])
    }

    @MainActor
    func testEditShortcutForgetsAnOldDictation() async {
        await dictate("See you on Monday.")
        selectionCapture.result = nil
        selectionCapture.lastDictationIsSelectable = true
        gestureNow.addTimeInterval(DictationCoordinator.lastInsertionEditWindow + 1)

        coordinator.handleEditHotkeyDown()
        let errored = await waitUntil { self.coordinator.state == .error(message: "Select text first") }

        XCTAssertTrue(errored)
        XCTAssertTrue(selectionCapture.selectInsertedTexts.isEmpty)
    }

    // MARK: - Mode collision matrix

    @MainActor
    func testEditShortcutIgnoredWhileDictationIsRecording() async {
        settings.editCommandsEnabled = true
        selectionCapture.result = CapturedSelection(text: "some text", method: .axRead)

        coordinator.startRecording()
        guard case .recording = coordinator.state else { return XCTFail("Expected dictation recording") }
        XCTAssertFalse(coordinator.isEditSession)

        coordinator.handleEditHotkeyDown()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(selectionCapture.captureCallCount, 0, "Edit capture must not start during a dictation")
        guard case .recording = coordinator.state else { return XCTFail("Dictation must keep recording") }
        XCTAssertFalse(coordinator.isEditSession)
        coordinator.stopRecording()
    }

    @MainActor
    func testEditShortcutIgnoredWhileProcessing() async {
        settings.editCommandsEnabled = true
        selectionCapture.result = CapturedSelection(text: "some text", method: .axRead)
        await transcriptionService.setTranscribeDelayNsForTest(100_000_000)
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.startRecording()
        await record(for: 0.7)
        coordinator.stopRecording()
        guard case .processing = coordinator.state else {
            return XCTFail("Expected processing state, got \(coordinator.state)")
        }

        coordinator.handleEditHotkeyDown()
        XCTAssertEqual(selectionCapture.captureCallCount, 0)
        guard case .processing = coordinator.state else {
            return XCTFail("Edit key while processing must be inert")
        }

        let becameIdle = await waitUntil(timeoutSeconds: 5) { self.coordinator.state == .idle }
        XCTAssertTrue(becameIdle)
    }

    @MainActor
    func testDictationKeyDoesNotStopHandsFreeEditRecording() async {
        settings.editCommandsEnabled = true
        settings.handsFreeModeEnabled = true
        selectionCapture.result = CapturedSelection(text: "some text", method: .axRead)
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.handleEditHotkeyDown()
        _ = await waitUntil {
            if case .recording = self.coordinator.state { return true }
            return false
        }
        gestureNow.addTimeInterval(0.1)
        coordinator.handleEditHotkeyUp()
        XCTAssertTrue(coordinator.isHandsFreeRecording)
        XCTAssertTrue(coordinator.isEditSession)

        // The push-to-talk key must not hijack or stop the edit session.
        gestureNow.addTimeInterval(1.0)
        coordinator.handleHotkeyDown()
        guard case .recording = coordinator.state else {
            return XCTFail("Dictation key-down must not stop an edit recording")
        }
        XCTAssertTrue(coordinator.isEditSession)
        gestureNow.addTimeInterval(0.1)
        coordinator.handleHotkeyUp()
        guard case .recording = coordinator.state else {
            return XCTFail("Dictation key-up must not stop an edit recording")
        }

        coordinator.stopRecording()
    }

    @MainActor
    func testSecondEditTapStopsHandsFreeEditRecording() async {
        settings.editCommandsEnabled = true
        settings.handsFreeModeEnabled = true
        selectionCapture.result = CapturedSelection(text: "some text", method: .axRead)
        editProcessor.outcome = .edited(text: "edited text")
        audioService.mockSamples = Array(repeating: 0.1, count: 40_000)

        coordinator.handleEditHotkeyDown()
        _ = await waitUntil {
            if case .recording = self.coordinator.state { return true }
            return false
        }
        gestureNow.addTimeInterval(0.1)
        coordinator.handleEditHotkeyUp()
        XCTAssertTrue(coordinator.isHandsFreeRecording)

        await record(for: 0.7)
        gestureNow.addTimeInterval(2.0)
        coordinator.handleEditHotkeyDown()
        if case .recording = coordinator.state {
            XCTFail("Second edit tap must stop the hands-free edit recording")
        }

        let becameIdle = await waitUntil(timeoutSeconds: 5) { self.coordinator.state == .idle }
        XCTAssertTrue(becameIdle)
    }

    @MainActor
    func testDictationCannotStartWhileEditCaptureIsInFlight() async {
        settings.editCommandsEnabled = true
        selectionCapture.result = CapturedSelection(text: "some text", method: .axRead)
        selectionCapture.delayNs = 400_000_000

        coordinator.handleEditHotkeyDown()
        XCTAssertTrue(coordinator.isCapturingEditSelection)

        coordinator.startRecording()
        XCTAssertEqual(coordinator.state, .idle, "Dictation must not start under an in-flight edit capture")

        let recording = await waitUntil {
            if case .recording = self.coordinator.state { return true }
            return false
        }
        XCTAssertTrue(recording, "The edit session still starts once capture completes")
        XCTAssertTrue(coordinator.isEditSession)
        coordinator.stopRecording()
    }

    @MainActor
    func testEditKeyReleasedDuringCaptureStillPromotesToHandsFree() async {
        settings.editCommandsEnabled = true
        settings.handsFreeModeEnabled = true
        selectionCapture.result = CapturedSelection(text: "some text", method: .axRead)
        selectionCapture.delayNs = 300_000_000

        coordinator.handleEditHotkeyDown()
        gestureNow.addTimeInterval(0.1)
        coordinator.handleEditHotkeyUp() // released before capture finished

        let recording = await waitUntil {
            if case .recording = self.coordinator.state { return true }
            return false
        }
        XCTAssertTrue(recording)
        XCTAssertTrue(coordinator.isHandsFreeRecording, "The deferred tap must promote the edit recording to hands-free")
        coordinator.stopRecording()
    }

    @MainActor
    func testEditCommandFlushesPendingClipboardRestoreBeforeCapturingSelection() async {
        settings.editCommandsEnabled = true
        selectionCapture.result = CapturedSelection(text: "selected text", method: .axRead)

        var captureSawFlushed = false
        injectionService.onFlushPendingRestore = { [weak self] in
            guard let self else { return }
            // Must run BEFORE SelectionCaptureService touches Cmd+C/pasteboard.
            captureSawFlushed = (self.selectionCapture.captureCallCount == 0)
        }

        coordinator.handleEditHotkeyDown()
        let recording = await waitUntil {
            if case .recording = self.coordinator.state { return true }
            return false
        }
        XCTAssertTrue(recording)
        XCTAssertEqual(injectionService.flushCallCount, 1)
        XCTAssertTrue(captureSawFlushed, "flushPendingClipboardRestore must complete before captureSelection runs")
        coordinator.stopRecording()
    }

    // MARK: - Helpers

    /// The app's timing with a clock the test moves and quicker polling.
    @MainActor
    private func quickTiming() -> DictationCoordinator.Timing {
        var timing = DictationCoordinator.Timing()
        timing.recordingNow = { [weak self] in self?.recordingNow ?? Date() }
        timing.backgroundDecodePollNs = 10_000_000
        timing.silenceMonitorPollNs = 10_000_000
        timing.historySaveRetryNs = 10_000_000
        return timing
    }

    /// Makes the recording `seconds` longer, then waits until its polling
    /// loops have looked at the audio `polls` more times. Counting polls
    /// instead of sleeping means a busy machine can't cut the wait short.
    @MainActor
    private func record(for seconds: TimeInterval, polls: Int = 4) async {
        recordingNow.addTimeInterval(seconds)
        let target = audioService.pollCount + polls
        let polled = await waitUntil(timeoutSeconds: 10) { self.audioService.pollCount >= target }
        XCTAssertTrue(polled, "The recording's polling loops stopped")
    }

    /// Waits until a stopped recording was handled: inserted, or a message.
    @MainActor
    private func waitForProcessing() async {
        let finished = await waitUntil(timeoutSeconds: 5) {
            switch self.coordinator.state {
            case .idle, .error: return true
            default: return false
            }
        }
        XCTAssertTrue(finished, "Still processing")
    }

    /// Polls `condition` on the main actor until it holds or the timeout passes.
    @MainActor
    private func waitUntil(
        timeoutSeconds: Double = 3,
        _ condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    private struct PersistenceTimeout: Error {}

    /// Polls the database for the transcription written by the detached
    /// persistence task.
    private func waitForTranscription(timeoutSeconds: Double = 5) async throws -> Transcription {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let record = try databaseManager.fetchRecent(limit: 1).first {
                return record
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Transcription was not persisted within \(timeoutSeconds)s")
        throw PersistenceTimeout()
    }
}

private extension MockTranscriptionService {
    func resetLoadedModelsForTest(isLoaded: Bool) {
        self.isLoaded = isLoaded
        loadedModelNames = []
        mockLoadedModelID = nil
    }

    func setTranscribeDelayNsForTest(_ delayNs: UInt64) {
        transcribeDelayNs = delayNs
    }

    func setMockResultForTest(_ result: String) {
        mockResult = result
    }

    func setLoadedModelForTest(_ modelID: String) {
        isLoaded = true
        loadedModelNames = []
        mockLoadedModelID = modelID
    }
}

final class RecordingEditLearner: InsertedTextWatching {
    private(set) var watchedTexts: [String] = []
    private(set) var finishCount = 0
    private(set) var preparedCount = 0

    func prepare(targetApp: NSRunningApplication?) {
        preparedCount += 1
    }

    func watch(insertedText: String, targetApp: NSRunningApplication?) {
        watchedTexts.append(insertedText)
    }

    func finishCurrentWatch() {
        finishCount += 1
    }
}
