// DictationCoordinator.swift
// Orttaai

import Foundation
import AppKit
import CoreAudio
import os

@Observable
final class DictationCoordinator {
    enum State: Equatable {
        case idle
        case recording(startTime: Date)
        case processing(estimatedDuration: TimeInterval?)
        case injecting
        case error(message: String)

        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.injecting, .injecting):
                return true
            case (.recording(let a), .recording(let b)):
                return a == b
            case (.processing(let a), .processing(let b)):
                return a == b
            case (.error(let a), .error(let b)):
                return a == b
            default:
                return false
            }
        }
    }

    /// How the active recording is being driven. Push-to-talk is the classic
    /// hold-the-hotkey mode; hands-free keeps recording after the key is
    /// released (started by a tap) and stops on tap, stop button, sustained
    /// silence, or its own duration cap.
    enum RecordingMode: Equatable {
        case pushToTalk
        case handsFree
    }

    /// How an edit instruction ended, for the dictation-key path that must
    /// keep the spoken words when the edit didn't land.
    enum EditInstructionResult: Equatable {
        case applied
        case notApplied
        /// The edit couldn't be pasted and is in History, left on the
        /// clipboard to paste by hand.
        case savedNotInserted
        /// No local model answered; the caller may dictate the words instead.
        case modelUnavailable
    }

    /// What the active session is for. A dictation session injects the
    /// transcript; an edit session treats the transcript as an instruction to
    /// apply to the selection captured when the session started.
    enum SessionKind: Equatable {
        case dictation
        case edit
    }

    var onStateChange: ((State, State?) -> Void)?


    private(set) var state: State = .idle {
        didSet {
            guard state != oldValue else { return }
            onStateChange?(state, oldValue)
        }
    }
    /// Called when a quick tap of a shortcut turns the recording hands-free,
    /// so the app can confirm it with a sound.
    var onTapPromotedToHandsFree: (() -> Void)?
    private(set) var countdownSeconds: Int?
    /// Mode of the recording in progress. Only meaningful while `state` is
    /// `.recording`; reset to `.pushToTalk` whenever a new recording starts.
    private(set) var recordingMode: RecordingMode = .pushToTalk
    /// Kind of the session in progress. Only meaningful while a session is
    /// active (recording/processing/injecting); reset to `.dictation` when the
    /// session ends.
    private(set) var sessionKind: SessionKind = .dictation
    /// Selection captured at edit-session start; the edit result replaces it.
    private var editSelection: CapturedSelection?
    /// True while the edit shortcut's selection capture is in flight (before
    /// recording starts) so no other session can slip in underneath it.
    private(set) var isCapturingEditSelection = false
    /// What was selected when a dictation started, looked up while the
    /// recording runs. If the words turn out to be an instruction, the
    /// dictation becomes an edit of that selection.
    private var selectionPeekTask: Task<CapturedSelection?, Never>?
    /// The text Orttaai last put into an app, so the edit shortcut can work
    /// on it when nothing is selected.
    private var lastInsertion: LastInsertion?
    private struct LastInsertion {
        let text: String
        let processIdentifier: pid_t
        let at: Date
    }
    /// How long after a dictation the edit shortcut still reaches for it.
    static let lastInsertionEditWindow: TimeInterval = 600
    /// True while Coach records a practice rep on the dictation microphone;
    /// dictation waits until it's done.
    private(set) var isPracticeRecording = false
    private var practiceStartedAt: Date?

    private let audioService: any AudioCapturing
    private let transcriptionService: any Transcribing
    private let textProcessor: TextProcessor
    private let injectionService: any TextInjecting
    private let historyStore: any TranscriptionHistoryStoring
    private let settings: AppSettings
    /// Injectable clock for the tap/hold gesture logic so disambiguation is
    /// deterministic under test. Recording timing uses `timing.recordingNow`.
    private let now: () -> Date
    private var hotkeyGesture = HotkeyGestureInterpreter()
    /// Which message's auto-dismiss timer may still clear the error state.
    private var errorDismissGeneration = 0
    /// Set when Express failed to load during the current dictation, so the
    /// load isn't tried (and its fallback notice shown) twice in one session.
    private var expressFailedThisSession = false
    /// Separate interpreter for the edit-command shortcut so its tap/hold
    /// state never crosses with the push-to-talk key's.
    private var editHotkeyGesture = HotkeyGestureInterpreter()
    /// Edit-key release that arrived while selection capture was still in
    /// flight; applied as soon as the edit recording starts.
    private var pendingEditGestureAction: HotkeyGestureInterpreter.ReleaseAction?
    private let selectionCapture: any SelectionCapturing
    private let editProcessor: any EditCommandProcessing

    /// Push-to-talk is bounded by the user-set max duration; hands-free gets
    /// its own, much more generous cap. Both are clamped to the supported
    /// ranges, so a corrupt stored value cannot end a recording early.
    private var maxDuration: TimeInterval {
        switch recordingMode {
        case .pushToTalk:
            return settings.effectiveMaxRecordingDuration
        case .handsFree:
            return handsFreeMaxDurationOverride ?? settings.effectiveHandsFreeMaxRecordingDuration
        }
    }
    /// Tests only: a hands-free cap below the supported range, injected here
    /// instead of written to the shared defaults domain the app reads.
    var handsFreeMaxDurationOverride: TimeInterval?
    /// The countdown (and its red warning treatment in the UI) covers the final
    /// 20 seconds of the recording window.
    static let countdownWarningWindowSeconds: TimeInterval = 20
    private var countdownStart: TimeInterval {
        max(0, maxDuration - Self.countdownWarningWindowSeconds)
    }
    private let minDuration: TimeInterval = 0.5

    /// The clock and waits of a recording session. The app always uses these
    /// defaults; tests replace them so they don't sit through real recordings.
    struct Timing {
        /// What a recording's length is measured with.
        var recordingNow: () -> Date = Date.init
        /// Silent ASR polling only. It prepares committed clips and a
        /// speculative tail while recording, but never routes text to the
        /// destination app.
        var backgroundDecodePollNs: UInt64 = 250_000_000
        var silenceMonitorPollNs: UInt64 = 250_000_000
        var countdownTickNs: UInt64 = 1_000_000_000
        /// How long the audio engine gets to start producing samples.
        var audioHealthCheckNs: UInt64 = 800_000_000
        /// A pause for Core Audio to stabilize before capture restarts.
        var audioRecoveryNs: UInt64 = 500_000_000
        var errorDismissNs: UInt64 = 2_000_000_000
        var historySaveRetryNs: UInt64 = 250_000_000
    }
    @ObservationIgnored var timing = Timing()

    nonisolated private static let captureSampleRate = 16_000
    nonisolated private static let minimumCaptureCoverage = 0.90

    private var capTimerTask: Task<Void, Never>?
    private var backgroundDecodeTask: Task<Void, Never>?
    private var silenceMonitorTask: Task<Void, Never>?
    private var processingTask: Task<Void, Never>?
    private var audioHealthTask: Task<Void, Never>?
    private var targetApp: NSRunningApplication?
    /// The microphone the current recording came from, kept with its history
    /// row (capture forgets the device when it stops).
    private var recordingInputDeviceName: String?
    private var recordingInputTransport: AudioInputTransport?
    /// Part of this recording's audio never arrived; the rest was kept.
    private var sessionLostAudio = false
    /// Watches each inserted dictation for the user's fixes.
    private let editLearner: (any InsertedTextWatching)?
    /// Per-session speech accounting behind the hands-free silence auto-stop
    /// and the recording-end diagnostics. Reset when the session ends.
    private var autoStopPolicy = HandsFreeAutoStopPolicy()
    /// Silero VAD once it's loaded; hands-free auto-stop uses loudness until
    /// then, or if it fails.
    var voiceDetector: VoiceActivityDetecting?
    /// Changes whenever the silence monitor starts, so a verdict that
    /// arrives after its recording ended is dropped.
    private var voiceListeningSession = UUID()
    private var practiceVoiceTask: Task<Void, Never>?
    private var practiceSpeechActive: Bool?
    /// Snapshot of transcription settings + vocabulary terms already synced to
    /// `transcriptionService` for the active recording, so stop-time finalization
    /// skips redundant actor hops when nothing changed mid-recording.
    private struct SessionSyncSnapshot: Equatable {
        let language: String
        let computeMode: String
        let decodingPreferences: DecodingPreferences
        let expressLiveSegments: Bool
        let isExpressActive: Bool
        let selectedModelID: String
        let vocabularyBiasTerms: [String]
        let wordBoostTerms: [WordBoostTerm]
        let soundAnchorRevision: UInt64
    }

    private var sessionSyncedSnapshot: SessionSyncSnapshot?

    /// Receives one numbers-and-enums trace per recording end. Nil (inert)
    /// unless the app installs the diagnostics log.
    var recordingEndSink: ((RecordingEndTrace) -> Void)?

    /// History persistence policy: bounded retries, then a loud failure.
    static let historySaveAttempts = 3

    init(
        audioService: any AudioCapturing,
        transcriptionService: any Transcribing,
        textProcessor: TextProcessor,
        injectionService: any TextInjecting,
        databaseManager: any TranscriptionHistoryStoring,
        settings: AppSettings,
        selectionCapture: (any SelectionCapturing)? = nil,
        editProcessor: (any EditCommandProcessing)? = nil,
        editLearner: (any InsertedTextWatching)? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.editLearner = editLearner
        self.audioService = audioService
        self.transcriptionService = transcriptionService
        self.textProcessor = textProcessor
        self.injectionService = injectionService
        self.historyStore = databaseManager
        self.settings = settings
        self.selectionCapture = selectionCapture ?? SelectionCaptureService()
        self.editProcessor = editProcessor ?? EditCommandProcessor(
            settings: settings,
            wordHintsProvider: { (textProcessor as? WordBoostVocabularyProviding)?.wordBoostTerms().map(\.text) ?? [] }
        )
        self.now = now
    }

    var audioLevel: Float {
        audioService.audioLevel
    }

    var targetAppName: String? {
        guard let targetApp else { return nil }
        let name = targetApp.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    var recordingElapsedSeconds: Int? {
        guard case .recording(let startTime) = state else { return nil }
        return max(0, Int(timing.recordingNow().timeIntervalSince(startTime)))
    }

    /// True only while a hands-free recording is in progress.
    var isHandsFreeRecording: Bool {
        guard case .recording = state else { return false }
        return recordingMode == .handsFree
    }

    /// True while the active session is a voice edit command (recording the
    /// instruction, processing it, or injecting the result).
    var isEditSession: Bool {
        sessionKind == .edit
    }

    // MARK: - Hotkey gestures (tap vs hold)

    /// A message from the last session ("Some audio was lost…", "Couldn't
    /// insert text…") is only shown, never waited on: by the time it appears
    /// that session has ended, so a key press clears it and starts afresh
    /// instead of being ignored for the two seconds it stays up.
    private func dismissMessageForNewPress() {
        guard case .error = state else { return }
        errorDismissGeneration &+= 1
        state = .idle
        Logger.dictation.info("Message dismissed by a new key press")
    }

    /// Key-down on the push-to-talk hotkey. Recording starts immediately on
    /// key-down in idle — tap/hold disambiguation never delays capture. While
    /// a hands-free recording is active, a key-down stops it (second tap).
    /// A message on screen is dismissed and the press starts a recording; in
    /// processing/injecting the event is ignored.
    func handleHotkeyDown() {
        dismissMessageForNewPress()
        switch state {
        case .idle:
            hotkeyGesture.recordPress(at: now().timeIntervalSinceReferenceDate)
            startRecording()
            if case .recording = state {
                // Press armed; the matching key-up classifies tap vs hold.
            } else {
                // Recording failed to start — nothing for key-up to classify.
                hotkeyGesture.reset()
            }

        case .recording:
            if recordingMode == .handsFree, sessionKind == .dictation {
                // Second tap ends the hands-free session. The key-up that
                // follows finds no recorded press and is ignored.
                hotkeyGesture.reset()
                Logger.dictation.info("Hands-free recording stopped by hotkey tap")
                stopRecording(reason: .hotkeyTapStop)
            }
            // Push-to-talk key repeats are filtered by the caller; a stray
            // key-down while already recording push-to-talk is a no-op, and
            // the dictation key never disturbs an active edit session.

        case .processing, .injecting, .error:
            hotkeyGesture.reset()
            Logger.dictation.info("Ignoring hotkey down; busy (state: \(String(describing: self.state)))")
        }
    }

    /// Key-up on the push-to-talk hotkey. A quick release (tap) promotes the
    /// already-running recording to hands-free; a hold release stops it.
    func handleHotkeyUp() {
        let action = hotkeyGesture.evaluateRelease(
            at: now().timeIntervalSinceReferenceDate,
            handsFreeEnabled: settings.handsFreeModeEnabled
        )

        guard case .recording = state, recordingMode == .pushToTalk, sessionKind == .dictation else {
            // Recording already ended (error, cap, stop button), the key-up
            // belongs to a hands-free stop tap, or an edit session owns the
            // recording — nothing to do.
            return
        }

        applyGestureAction(action)
    }

    /// A tap of the Right Option key: the first starts a hands-free
    /// recording, the next stops it and inserts the text. There's no hold on
    /// this key, so it toggles whatever the hands-free setting says. Ignored
    /// while an edit is recording or anything is still being processed.
    func handleRightOptionTap() {
        dismissMessageForNewPress()
        switch state {
        case .idle:
            startRecording()
            promoteToHandsFree()

        case .recording:
            guard sessionKind == .dictation else { return }
            hotkeyGesture.reset()
            Logger.dictation.info("Recording stopped by Right Option tap")
            stopRecording(reason: .hotkeyTapStop)

        case .processing, .injecting, .error:
            Logger.dictation.info("Ignoring Right Option tap; busy (state: \(String(describing: self.state)))")
        }
    }

    /// A tap of the Right Command key: the first records an edit
    /// instruction, hands-free, for the selected text or, when nothing is
    /// selected, the last dictation; the next tap stops it and applies the
    /// edit. Ignored while a dictation is recording or anything is still
    /// being processed.
    func handleRightCommandTap() {
        guard settings.editCommandsEnabled else { return }
        dismissMessageForNewPress()
        switch state {
        case .idle:
            guard !isCapturingEditSelection else { return }
            pendingEditGestureAction = nil
            editHotkeyGesture.reset()
            startEditCommand(handsFree: true)

        case .recording:
            guard sessionKind == .edit, recordingMode == .handsFree else { return }
            Logger.dictation.info("Edit recording stopped by Right Command tap")
            stopRecording(reason: .hotkeyTapStop)

        case .processing, .injecting, .error:
            Logger.dictation.info("Ignoring Right Command tap; busy (state: \(String(describing: self.state)))")
        }
    }

    private func applyGestureAction(_ action: HotkeyGestureInterpreter.ReleaseAction) {
        switch action {
        case .promoteToHandsFree:
            promoteToHandsFree()
            if isHandsFreeRecording { onTapPromotedToHandsFree?() }
        case .stopRecording:
            stopRecording(reason: .holdRelease)
        case .ignore:
            break
        }
    }

    // MARK: - Edit-command hotkey (tap vs hold, mirrors push-to-talk)

    /// Key-down on the edit-command shortcut. In idle it captures the current
    /// selection and starts recording the spoken instruction; while a
    /// hands-free edit recording is active it stops it (second tap). Dictation
    /// sessions are never disturbed, and edit sessions never start while a
    /// dictation is recording or processing.
    func handleEditHotkeyDown() {
        guard settings.editCommandsEnabled else { return }
        dismissMessageForNewPress()

        switch state {
        case .idle:
            guard !isCapturingEditSelection else { return }
            editHotkeyGesture.recordPress(at: now().timeIntervalSinceReferenceDate)
            pendingEditGestureAction = nil
            startEditCommand()

        case .recording:
            if sessionKind == .edit, recordingMode == .handsFree {
                editHotkeyGesture.reset()
                Logger.dictation.info("Hands-free edit recording stopped by hotkey tap")
                stopRecording(reason: .hotkeyTapStop)
            }
            // A dictation recording owns the pipeline — the edit key is inert.

        case .processing, .injecting, .error:
            editHotkeyGesture.reset()
            Logger.dictation.info("Ignoring edit hotkey down; busy (state: \(String(describing: self.state)))")
        }
    }

    /// Key-up on the edit-command shortcut. Same tap/hold semantics as
    /// push-to-talk: tap promotes the instruction recording to hands-free,
    /// hold release stops it. A release that lands while selection capture is
    /// still in flight is deferred and applied once recording starts.
    func handleEditHotkeyUp() {
        let action = editHotkeyGesture.evaluateRelease(
            at: now().timeIntervalSinceReferenceDate,
            handsFreeEnabled: settings.handsFreeModeEnabled
        )

        if isCapturingEditSelection {
            pendingEditGestureAction = action
            return
        }

        guard case .recording = state, sessionKind == .edit, recordingMode == .pushToTalk else {
            return
        }

        applyGestureAction(action)
    }

    /// Captures the current selection in the frontmost app (or, with nothing
    /// selected, the last dictation) and, when there is one, starts recording
    /// the spoken edit instruction; `handsFree` keeps it recording until the
    /// next tap. Nothing to edit means a clear pill error and no recording.
    func startEditCommand(handsFree: Bool = false) {
        guard settings.editCommandsEnabled else {
            Logger.dictation.info("Ignoring startEditCommand; edit commands disabled")
            return
        }
        guard case .idle = state, !isCapturingEditSelection else {
            Logger.dictation.info("Ignoring startEditCommand; busy (state: \(String(describing: self.state)))")
            return
        }

        isCapturingEditSelection = true
        // Capture the target app NOW, matching how dictation targets the app
        // that was focused when the user acted.
        let frontmostApp = NSWorkspace.shared.frontmostApplication

        Task { @MainActor [weak self] in
            guard let self else { return }
            // Ensure any deferred clipboard restore from an immediately prior
            // dictation finishes before SelectionCaptureService touches Cmd+C
            // or reads NSPasteboard.general.
            await self.injectionService.flushPendingClipboardRestore()
            let captureResult = await self.captureEditTarget(processIdentifier: frontmostApp?.processIdentifier)
            self.isCapturingEditSelection = false

            guard case .idle = self.state else {
                self.pendingEditGestureAction = nil
                if case .captured(let selection) = captureResult, selection.method == .lastInsertion {
                    await self.selectionCapture.deselectInsertedText(
                        selection.text,
                        processIdentifier: frontmostApp?.processIdentifier
                    )
                }
                return
            }

            if case .blockedSecureField = captureResult {
                self.pendingEditGestureAction = nil
                self.editHotkeyGesture.reset()
                self.state = .error(message: "Can't edit password fields")
                self.autoDismissError()
                Logger.dictation.info("Edit command aborted; focused element is a secure field")
                return
            }

            guard case .captured(let selection) = captureResult,
                  !selection.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.pendingEditGestureAction = nil
                self.editHotkeyGesture.reset()
                self.state = .error(message: "Select text first")
                self.autoDismissError()
                Logger.dictation.info("Edit command aborted; no selection found")
                return
            }

            guard selection.text.count <= AppSettings.editCommandMaxChars else {
                self.pendingEditGestureAction = nil
                self.editHotkeyGesture.reset()
                self.state = .error(message: "Selection too long to edit")
                self.autoDismissError()
                Logger.dictation.info("Edit command aborted; selection too long (\(selection.text.count) chars)")
                return
            }

            self.beginSession(kind: .edit, selection: selection, targetApp: frontmostApp)
            guard case .recording = self.state else {
                // The recording didn't start (a Coach practice rep holds the
                // mic): don't leave the last dictation selected.
                if selection.method == .lastInsertion {
                    await self.selectionCapture.deselectInsertedText(
                        selection.text,
                        processIdentifier: frontmostApp?.processIdentifier
                    )
                }
                self.pendingEditGestureAction = nil
                return
            }
            if handsFree {
                self.promoteToHandsFree()
            }

            if let pending = self.pendingEditGestureAction {
                // The edit key was already released while capture ran.
                self.pendingEditGestureAction = nil
                if case .recording = self.state, self.recordingMode == .pushToTalk {
                    self.applyGestureAction(pending)
                }
            }
        }
    }

    /// The selection, or when nothing is selected, the dictation just
    /// inserted in the same app (selected so the edit can replace it).
    private func captureEditTarget(processIdentifier: pid_t?) async -> SelectionCaptureResult {
        let captured = await selectionCapture.captureSelection(processIdentifier: processIdentifier)
        guard case .noSelection = captured,
              !Self.isCommandLineApp(targetAppForEdit(processIdentifier)),
              let last = lastInsertion,
              last.processIdentifier == processIdentifier,
              now().timeIntervalSince(last.at) <= Self.lastInsertionEditWindow else {
            return captured
        }
        guard last.text.count <= AppSettings.editCommandMaxChars else {
            // Too long to edit: say so without selecting it in the field.
            return .captured(CapturedSelection(text: last.text, method: .lastInsertion))
        }
        return await selectionCapture.selectInsertedText(last.text, processIdentifier: last.processIdentifier)
    }

    /// Terminals show selected text that pasting doesn't replace: the
    /// result would land at the prompt with the original still on screen.
    nonisolated static func isCommandLineApp(_ app: NSRunningApplication?) -> Bool {
        guard let name = app?.localizedName else { return false }
        return !AutoParagraphFormatter.appliesTo(targetApp: name)
    }

    private func targetAppForEdit(_ processIdentifier: pid_t?) -> NSRunningApplication? {
        guard let processIdentifier else { return nil }
        return NSRunningApplication(processIdentifier: processIdentifier)
    }

    // MARK: - Public API

    func startRecording() {
        guard !isCapturingEditSelection else {
            Logger.dictation.info("Ignoring startRecording; edit selection capture in flight")
            return
        }
        beginSession(kind: .dictation, selection: nil, targetApp: NSWorkspace.shared.frontmostApplication)
    }

    /// Shared session start for dictation and edit commands. The caller has
    /// already resolved the target app (and, for edits, the selection).
    private func beginSession(
        kind: SessionKind,
        selection: CapturedSelection?,
        targetApp frontmostApp: NSRunningApplication?
    ) {
        guard case .idle = state else {
            Logger.dictation.info("Ignoring startRecording; not idle (state: \(String(describing: self.state)))")
            return
        }
        guard !isPracticeRecording else {
            Logger.dictation.info("Ignoring startRecording; a Coach practice rep is recording")
            return
        }

        recordingMode = .pushToTalk
        sessionKind = kind
        editSelection = selection
        sessionSyncedSnapshot = nil
        editLearner?.prepare(targetApp: frontmostApp)
        selectionPeekTask?.cancel()
        selectionPeekTask = nil
        if kind == .dictation {
            // A new dictation: the edit shortcut must never reach past it to
            // an older one, even if this one doesn't get inserted.
            lastInsertion = nil
        }
        if kind == .dictation,
           settings.editCommandsEnabled,
           settings.editWithDictationKeyEnabled,
           settings.effectiveDictationLanguage == "en",
           !Self.isCommandLineApp(frontmostApp) {
            let selectionCapture = self.selectionCapture
            let processIdentifier = frontmostApp?.processIdentifier
            selectionPeekTask = Task { @MainActor in
                guard case .captured(let selection) = await selectionCapture.peekSelection(
                    processIdentifier: processIdentifier
                ) else { return nil }
                return selection
            }
        }

        do {
            // Capture the target app NOW, before the floating panel appears
            targetApp = frontmostApp
            let selectedDeviceID = settings.selectedInputDeviceID
            try audioService.startCapture(deviceID: selectedDeviceID)
            // Finish any previous edit watch once the mic is open so a slow
            // previous app's AX read never delays capture start.
            editLearner?.finishCurrentWatch()
            // Snapshot the pasteboard in the background while speaking so slow
            // or Universal Clipboard items don't stall paste at key-up.
            injectionService.prepareClipboardSnapshot()
            recordingInputDeviceName = audioService.activeInputDeviceName
            recordingInputTransport = audioService.activeInputTransport
            state = .recording(startTime: timing.recordingNow())
            startCapTimer()
            startBackgroundDecodeLoop()
            // A polish model that went idle loads while the user talks.
            (textProcessor as? PolishWarming)?.warmPolishIfIdle()
            // So does the edit model, while the instruction is spoken.
            if kind == .edit { editProcessor.warmIfIdle() }
            startAudioHealthMonitor()
            if let selectedDeviceID {
                if let activeDeviceID = audioService.activeInputDeviceID, activeDeviceID != selectedDeviceID {
                    Logger.dictation.warning(
                        "Recording requested preferred input \(selectedDeviceID), but active input is \(activeDeviceID)"
                    )
                } else {
                    Logger.dictation.info("Recording started using preferred input device \(selectedDeviceID)")
                }
            } else if let activeDeviceID = audioService.activeInputDeviceID {
                Logger.dictation.info("Recording started using input device \(activeDeviceID)")
            } else {
                Logger.dictation.info("Recording started using system default input device")
            }
        } catch {
            state = .error(message: Self.startFailureMessage(for: error))
            recordRecordingEnd(.captureFailed, duration: 0)
            endSessionContext()
            autoDismissError()
            Logger.dictation.error("Failed to start recording: \(error.localizedDescription)")
        }
    }

    /// The pill message for a capture start failure. Only a real permission
    /// denial says "Microphone access needed"; a missing device or dead input
    /// and any other engine failure each get an accurate message.
    nonisolated static func startFailureMessage(for error: Error) -> String {
        switch error as? OrttaaiError {
        case .microphoneAccessDenied:
            return "Microphone access needed"
        case .noAudioInput:
            return "No microphone signal"
        default:
            return "Can't start recording"
        }
    }

    /// Starts a recording that is hands-free from the outset (no key is held
    /// to release later). Used by the floating panel's mic button. Falls back
    /// to a plain recording when hands-free is disabled in settings.
    func startHandsFreeRecording() {
        startRecording()
        guard settings.handsFreeModeEnabled else { return }
        promoteToHandsFree()
    }

    /// Switches an in-progress push-to-talk recording to hands-free (tap
    /// gesture). Audio capture continues untouched; only the stop conditions
    /// change: the cap timer restarts against the hands-free budget and the
    /// silence auto-stop begins evaluating.
    private func promoteToHandsFree() {
        guard case .recording(let startTime) = state, recordingMode == .pushToTalk else { return }
        recordingMode = .handsFree
        capTimerTask?.cancel()
        countdownSeconds = nil
        startCapTimer(alreadyElapsed: timing.recordingNow().timeIntervalSince(startTime))
        // Seed the accounting once from the recording so far; the polling loop
        // then scans only what was recorded since the previous poll.
        advanceAutoStopAccounting()
        startHandsFreeSilenceMonitor()
        Logger.dictation.info("Hands-free mode engaged")
    }

    func stopRecording(reason: RecordingEndReason = .pillStop) {
        guard case .recording(let startTime) = state else {
            Logger.dictation.info("Ignoring stopRecording; not recording")
            return
        }

        // Cancel cap timer
        capTimerTask?.cancel()
        capTimerTask = nil
        countdownSeconds = nil
        stopBackgroundDecodePolling()
        silenceMonitorTask?.cancel()
        silenceMonitorTask = nil
        audioHealthTask?.cancel()
        audioHealthTask = nil

        // Stop capture
        let samples = audioService.stopCapture()
        let duration = timing.recordingNow().timeIntervalSince(startTime)
        // Account for whatever the polling loop had not yet scanned (all of
        // it for push-to-talk) so the end trace reflects the whole recording.
        autoStopPolicy.advance(
            totalSampleCount: samples.count,
            samplesFrom: { Array(samples.dropFirst($0)) }
        )

        // Check minimum duration
        guard duration >= minDuration else {
            recordRecordingEnd(.tooShort, duration: duration)
            discardBackgroundDecodeSession()
            state = .idle
            endSessionContext()
            historyStore.logSkippedRecording(duration: duration)
            Logger.dictation.info("Recording too short (\(duration, format: .fixed(precision: 2))s), skipping")
            return
        }

        let coverage = Self.captureCoverage(
            sampleCount: samples.count,
            recordingDurationMs: Int(duration * 1000)
        )
        switch Self.captureCompleteness(sampleCount: samples.count, coverage: coverage) {
        case .complete:
            break
        case .partial:
            // Some audio never arrived (typically a Bluetooth mic resetting
            // mid-recording). Most of it did: keep what was said rather
            // than throw away a long dictation, and say so afterwards.
            sessionLostAudio = true
            Logger.dictation.warning(
                "Keeping incomplete recording: \(samples.count) samples over \(duration, format: .fixed(precision: 2))s (\(coverage * 100, format: .fixed(precision: 1))% coverage)"
            )
        case .dropped:
            recordRecordingEnd(.audioDropped, duration: duration, coverage: coverage)
            discardBackgroundDecodeSession()
            state = .error(message: "Audio was dropped. Please dictate again.")
            endSessionContext()
            autoDismissError()
            Logger.dictation.error(
                "Rejecting incomplete recording: \(samples.count) samples over \(duration, format: .fixed(precision: 2))s (\(coverage * 100, format: .fixed(precision: 1))% coverage)"
            )
            return
        }

        recordRecordingEnd(reason, duration: duration, coverage: coverage)
        let estimatedProcessing = estimateProcessingTime(duration)
        state = .processing(estimatedDuration: settings.showProcessingEstimate ? estimatedProcessing : nil)

        Logger.dictation.info("Recording stopped, duration: \(duration, format: .fixed(precision: 2))s, processing...")

        processingTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            await self.processRecording(samples: samples, recordingDurationMs: Int(duration * 1000))
        }
    }

    // MARK: - Private

    @MainActor
    private func processRecording(
        samples: [Float],
        recordingDurationMs: Int
    ) async {
        let appName = self.targetApp?.localizedName ?? NSWorkspace.shared.frontmostAppName
        let appBundleID = self.targetApp?.bundleIdentifier ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let processingStart = CFAbsoluteTimeGetCurrent()
        var settingsSyncMs: Int?
        var transcriptionMs: Int?
        var textProcessingMs: Int?
        var injectionMs: Int?
        var injectionTelemetry: InjectionTelemetry?

        do {
            // Sync transcription settings before transcribing — skip redundant
            // cross-actor hops when startBackgroundDecodeLoop already synced
            // this exact snapshot for the recording.
            let settingsSyncStart = CFAbsoluteTimeGetCurrent()
            let currentSync = currentSessionSyncSnapshot()
            let alreadySynced = (sessionSyncedSnapshot == currentSync)
            if !alreadySynced {
                await syncTranscriptionSettings()
            }
            settingsSyncMs = Int((CFAbsoluteTimeGetCurrent() - settingsSyncStart) * 1000)

            let loadedModelID = try await ensureTranscriptionModelLoaded()
            if !alreadySynced {
                await transcriptionService.setVocabularyBias(terms: currentSync.vocabularyBiasTerms)
                await transcriptionService.setWordBoostVocabulary(currentSync.wordBoostTerms)
                sessionSyncedSnapshot = currentSync
            }

            // Finalize the silent background session. The transcription
            // service reuses committed 15-second/pause-bounded clips and a
            // sufficiently complete speculative tail, then falls back to one
            // whole-recording decode whenever the background result is absent
            // or fails its integrity checks. No provisional text is inserted.
            let transcriptionStart = CFAbsoluteTimeGetCurrent()
            let transcript = try await transcriptionService.finalizeLiveTranscription(audioSamples: samples)
            transcriptionMs = Int((CFAbsoluteTimeGetCurrent() - transcriptionStart) * 1000)

            let resolvedModelID: String = {
                if !loadedModelID.isEmpty {
                    return loadedModelID
                }
                let activeModelID = settings.activeModelId.trimmingCharacters(in: .whitespacesAndNewlines)
                if !activeModelID.isEmpty {
                    return activeModelID
                }
                return settings.selectedModelId
            }()

            // From here on a model rewrites the words, inside this process or
            // on a local server. Whatever happens to it, or to the app, they
            // are already kept, and come back to History at the next launch.
            let keepTranscript = {
                self.keepUnfinishedDictation(
                    transcript,
                    appName: appName,
                    bundleID: appBundleID,
                    recordingMs: recordingDurationMs,
                    modelId: resolvedModelID
                )
            }
            var unfinishedID: Int64?

            // Text was selected when this dictation started and the words
            // are an instruction for it: edit the selection instead of
            // typing the instruction over it. The words are checked first,
            // so an ordinary dictation never waits on the selection lookup.
            var editFromDictationKey = false
            if sessionKind == .dictation,
               settings.effectiveDictationLanguage == "en",
               EditInstructionClassifier.isInstruction(transcript),
               let selected = await selectionPeekTask?.value {
                guard selected.text.count <= AppSettings.editCommandMaxChars else {
                    await saveUnappliedInstruction(transcript, appName: appName, bundleID: appBundleID, recordingMs: recordingDurationMs, processingStart: processingStart)
                    state = .error(message: "Selection too long to edit")
                    endSessionContext()
                    autoDismissError()
                    return
                }
                sessionKind = .edit
                editSelection = selected
                editFromDictationKey = true
                unfinishedID = keepTranscript()
                Logger.dictation.info("Dictation treated as an edit of the selection (\(selected.text.count) chars)")
            }

            // Edit sessions treat the transcript as the spoken instruction:
            // the polish/injection pipeline below is dictation-only.
            if sessionKind == .edit, let editSelection {
                let result = await processEditInstruction(
                    rawInstruction: transcript,
                    selection: editSelection,
                    appName: appName,
                    appBundleID: appBundleID,
                    recordingDurationMs: recordingDurationMs,
                    settingsSyncMs: settingsSyncMs,
                    transcriptionMs: transcriptionMs,
                    processingStart: processingStart,
                    dictateWhenModelUnavailable: editFromDictationKey
                )
                switch result {
                case .applied, .savedNotInserted:
                    // The words are kept with the edit they made.
                    if let unfinishedID { discardUnfinishedDictation(unfinishedID) }
                    return
                case .notApplied:
                    if editFromDictationKey {
                        // The words were spoken on the dictation key: keep
                        // them in History like any other dictation.
                        await saveUnappliedInstruction(transcript, appName: appName, bundleID: appBundleID, recordingMs: recordingDurationMs, processingStart: processingStart, finishing: unfinishedID)
                    }
                    return
                case .modelUnavailable:
                    break
                }
                // No local model to edit with (most people without Ollama or
                // LM Studio): the dictation shortcut does what it always
                // did and types the words over the selection.
                sessionKind = .dictation
                self.editSelection = nil
                Logger.dictation.info("Edit model unavailable; inserting the dictation as typed")
            }

            if unfinishedID == nil { unfinishedID = keepTranscript() }
            let textProcessStart = CFAbsoluteTimeGetCurrent()
            let input = TextProcessorInput(
                rawTranscript: transcript,
                targetApp: appName,
                mode: .raw,
                // Words that couldn't be kept aren't risked on a model.
                deferPolish: unfinishedID == nil
            )
            let output = await processedText(input)
            textProcessingMs = Int((CFAbsoluteTimeGetCurrent() - textProcessStart) * 1000)

            // Persist the final transcript before interacting with another
            // application. A destination crash or failed paste must never make
            // a completed dictation disappear from History. With WAL enabled on
            // the shared queue, this commit stays sub-millisecond.
            let preDeliveryProcessingMs = Int((CFAbsoluteTimeGetCurrent() - processingStart) * 1000)
            let historyEntryID = await persistTranscription(
                text: output.text,
                rawText: transcript,
                appName: appName,
                bundleID: appBundleID,
                recordingMs: recordingDurationMs,
                processingMs: preDeliveryProcessingMs,
                modelId: resolvedModelID,
                latency: DictationLatencyTelemetry(
                    settingsSyncMs: settingsSyncMs,
                    transcriptionMs: transcriptionMs,
                    textProcessingMs: textProcessingMs,
                    injectionMs: nil,
                    appActivationMs: nil,
                    clipboardRestoreDelayMs: nil
                ),
                injectionMethod: nil,
                finishing: unfinishedID
            )

            // Deliver the saved final text once to the app that was focused
            // when recording began.
            state = .injecting
            let injectionStart = CFAbsoluteTimeGetCurrent()
            let result = await injectionService.inject(text: output.text, targetApp: self.targetApp)
            injectionTelemetry = injectionService.lastInjectionTelemetry
            injectionMs = Int((CFAbsoluteTimeGetCurrent() - injectionStart) * 1000)

            let processingMs = Int((CFAbsoluteTimeGetCurrent() - processingStart) * 1000)

            let latency = DictationLatencyTelemetry(
                settingsSyncMs: settingsSyncMs,
                transcriptionMs: transcriptionMs,
                textProcessingMs: textProcessingMs,
                injectionMs: injectionMs,
                appActivationMs: injectionTelemetry?.appActivationMs,
                clipboardRestoreDelayMs: injectionTelemetry?.clipboardRestoreDelayMs
            )

            let completedMethod: InjectionMethod? = {
                switch result {
                case .success(let method):
                    return method
                case .failedAllMethods:
                    return .failed
                case .blockedSecureField, .notConfirmed:
                    return nil
                }
            }()
            if let historyEntryID {
                await completePersistedTranscription(
                    id: historyEntryID,
                    processingMs: processingMs,
                    latency: latency,
                    injectionMethod: completedMethod
                )
            }

            switch result {
            case .success(let method):
                let watchedApp = targetApp
                let confirmedBaseline = injectionTelemetry?.confirmedFieldRead
                // Capture sound-anchor decisions synchronously before transitioning
                // to idle/watching so an immediate follow-up dictation or chat send
                // never races `SoundAnchorLearning.shared.remember`.
                SoundAnchorLearning.shared.remember(
                    samples: samples, inserted: output.text,
                    decisions: await transcriptionService.lastSoundDecisions()
                )
                rememberInsertion(output.text)
                if sessionLostAudio {
                    state = .error(message: "Some audio was lost. The rest was inserted.")
                    autoDismissError()
                } else {
                    state = .idle
                }
                endSessionContext()
                editLearner?.watch(
                    insertedText: output.text,
                    targetApp: watchedApp,
                    confirmedBaseline: confirmedBaseline
                )
                Logger.dictation.info(
                    "Latency telemetry (ms): settings=\(settingsSyncMs ?? -1), transcribe=\(transcriptionMs ?? -1), process=\(textProcessingMs ?? -1), inject=\(injectionMs ?? -1), activate=\(injectionTelemetry?.appActivationMs ?? -1), restoreDelay=\(injectionTelemetry?.clipboardRestoreDelayMs ?? -1), pipeline=\(processingMs), method=\(method.rawValue)"
                )
                Logger.dictation.info("Dictation complete: \(output.text.prefix(50))... (\(processingMs)ms)")

            case .failedAllMethods:
                // The transcript was saved before delivery and remains on the
                // clipboard for manual recovery.
                state = .error(message: "Couldn't insert text. Press Cmd+V to paste it.")
                endSessionContext()
                autoDismissError()

            case .blockedSecureField:
                state = .error(message: "Can't dictate into password fields")
                endSessionContext()
                autoDismissError()

            case .notConfirmed:
                // Only an edit asks for confirmation; a dictation never does.
                state = .idle
                endSessionContext()
            }

        } catch {
            await transcriptionService.cancelLiveTranscriptionSession()
            Logger.dictation.error("Processing failed: \(error.localizedDescription)")
            // A model that cannot be loaded is a different problem from a
            // failed transcription, and the fix is not "try again".
            state = .error(message: (error as? ModelLoadError)?.pillMessage ?? "Couldn't transcribe. Try again.")
            endSessionContext()
            autoDismissError()
        }
    }

    /// Keeps what was just inserted, and where, for the edit shortcut. Call
    /// before `endSessionContext` clears the target app.
    private func rememberInsertion(_ text: String) {
        guard let processIdentifier = targetApp?.processIdentifier else {
            lastInsertion = nil
            return
        }
        lastInsertion = LastInsertion(text: text, processIdentifier: processIdentifier, at: now())
    }

    /// Clears per-session context once a session (dictation or edit) is over.
    private func endSessionContext() {
        selectionPeekTask?.cancel()
        selectionPeekTask = nil
        // An edit of the last dictation selected it in the field. If the edit
        // didn't land, put the caret back after it, so the next key typed
        // doesn't replace it.
        if let editSelection, editSelection.method == .lastInsertion, let targetApp {
            let processIdentifier = targetApp.processIdentifier
            let selectionCapture = self.selectionCapture
            Task { @MainActor in
                await selectionCapture.deselectInsertedText(editSelection.text, processIdentifier: processIdentifier)
            }
        }
        targetApp = nil
        recordingInputDeviceName = nil
        recordingInputTransport = nil
        sessionLostAudio = false
        editSelection = nil
        sessionKind = .dictation
        autoStopPolicy = HandsFreeAutoStopPolicy()
    }

    /// Hands one numbers-and-enums trace for the recording that just ended to
    /// the diagnostics sink. Call before `endSessionContext` resets the
    /// session's speech accounting.
    private func recordRecordingEnd(_ reason: RecordingEndReason, duration: TimeInterval, coverage: Double? = nil) {
        let isHandsFree = recordingMode == .handsFree
        recordingEndSink?(RecordingEndTrace(
            reason: reason,
            recordingDurationMs: Int(duration * 1000),
            isHandsFree: isHandsFree,
            silenceStopSeconds: isHandsFree ? settings.effectiveHandsFreeSilenceStopSeconds : nil,
            speechFrameCount: autoStopPolicy.speechFrameCount,
            peakFrameRMS: autoStopPolicy.peakFrameRMS,
            trailingSilenceMs: autoStopPolicy.trailingSilenceMs,
            handsFreeArmed: isHandsFree && autoStopPolicy.isArmed,
            speechThresholdRMS: autoStopPolicy.speechThreshold,
            captureCoverage: coverage,
            inputTransport: recordingInputTransport,
            captureRestarts: audioService.captureRestartCount,
            voiceDetected: autoStopPolicy.usesVoiceDetector
                ? autoStopPolicy.voiceSpeechSampleCount * 1_000 / HandsFreeAutoStopPolicy.sampleRate
                : nil
        ))
    }

    /// Applies the spoken instruction to the captured selection through the
    /// edit LLM and replaces the selection via the verified injection path.
    /// Every failure leaves the selection untouched and shows an honest pill
    /// error — a refusal or garbage response is never injected.
    @MainActor
    private func processEditInstruction(
        rawInstruction: String,
        selection: CapturedSelection,
        appName: String?,
        appBundleID: String?,
        recordingDurationMs: Int,
        settingsSyncMs: Int?,
        transcriptionMs: Int?,
        processingStart: CFAbsoluteTime,
        dictateWhenModelUnavailable: Bool = false
    ) async -> EditInstructionResult {
        let instruction = rawInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty else {
            state = .error(message: "Didn't catch the instruction. Try again.")
            endSessionContext()
            autoDismissError()
            return .notApplied
        }

        let editStart = CFAbsoluteTimeGetCurrent()
        let outcome = await editProcessor.performEdit(selection: selection.text, instruction: instruction)
        let editMs = Int((CFAbsoluteTimeGetCurrent() - editStart) * 1000)
        var outcomeApplied = false
        var savedNotInserted = false

        switch outcome {
        case .edited(let editedText):
            // The result is pasted over whatever is selected now. If the
            // selection Orttaai read is gone (a click while the instruction
            // was being spoken), pasting would add the result next to the
            // original, so nothing is pasted.
            if selection.method != .clipboardCopy,
               await !selectionCapture.isStillSelected(selection.text, processIdentifier: targetApp?.processIdentifier) {
                state = .error(message: "The selection changed, so nothing was replaced")
                editSelection = nil
                endSessionContext()
                autoDismissError()
                return .notApplied
            }
            state = .injecting
            let injectionStart = CFAbsoluteTimeGetCurrent()
            // The paste waits when another app has come to the front. By the
            // time this one is back, a click may have moved the selection:
            // it's checked again then.
            var stillSelected: (() async -> Bool)?
            if selection.method != .clipboardCopy {
                let selectionCapture = self.selectionCapture
                let processIdentifier = targetApp?.processIdentifier
                stillSelected = {
                    await selectionCapture.isStillSelected(selection.text, processIdentifier: processIdentifier)
                }
            }
            let result = await injectionService.inject(
                text: editedText,
                targetApp: targetApp,
                confirmAfterWaiting: stillSelected
            )
            let injectionMs = Int((CFAbsoluteTimeGetCurrent() - injectionStart) * 1000)
            let injectionTelemetry = injectionService.lastInjectionTelemetry
            let processingMs = Int((CFAbsoluteTimeGetCurrent() - processingStart) * 1000)

            let latency = DictationLatencyTelemetry(
                settingsSyncMs: settingsSyncMs,
                transcriptionMs: transcriptionMs,
                textProcessingMs: editMs,
                injectionMs: injectionMs,
                appActivationMs: injectionTelemetry?.appActivationMs,
                clipboardRestoreDelayMs: injectionTelemetry?.clipboardRestoreDelayMs
            )
            let modelId = settings.activeModelId.isEmpty ? settings.selectedModelId : settings.activeModelId

            switch result {
            case .success(let method):
                persistEditCommand(
                    text: editedText,
                    instruction: instruction,
                    appName: appName,
                    bundleID: appBundleID,
                    recordingMs: recordingDurationMs,
                    processingMs: processingMs,
                    modelId: modelId,
                    latency: latency,
                    injectionMethod: method
                )
                // A second edit with nothing selected works on this result.
                rememberInsertion(editedText)
                // The selection was replaced; there's nothing left to tidy.
                editSelection = nil
                outcomeApplied = true
                state = .idle
                Logger.dictation.info(
                    "Edit command complete via \(method.rawValue) [selection=\(selection.method.rawValue), editMs=\(editMs), pipelineMs=\(processingMs)]"
                )
            case .failedAllMethods:
                persistEditCommand(
                    text: editedText,
                    instruction: instruction,
                    appName: appName,
                    bundleID: appBundleID,
                    recordingMs: recordingDurationMs,
                    processingMs: processingMs,
                    modelId: modelId,
                    latency: latency,
                    injectionMethod: .failed
                )
                // Leave the selection in place so Cmd+V replaces it.
                editSelection = nil
                savedNotInserted = true
                state = .error(message: "Couldn't insert the edit. Press Cmd+V to paste it.")
                autoDismissError()
            case .blockedSecureField:
                state = .error(message: "Can't edit password fields")
                autoDismissError()
            case .notConfirmed:
                editSelection = nil
                state = .error(message: "The selection changed, so nothing was replaced")
                autoDismissError()
            }
            endSessionContext()

        case .unchanged:
            state = .error(message: "No changes needed")
            endSessionContext()
            autoDismissError()

        case .failed(let reason):
            // Honest failure: the selection in the target app is untouched.
            state = .error(message: reason)
            endSessionContext()
            autoDismissError()

        case .unavailable(let reason):
            if dictateWhenModelUnavailable { return .modelUnavailable }
            state = .error(message: reason)
            endSessionContext()
            autoDismissError()
        }
        if savedNotInserted { return .savedNotInserted }
        return outcomeApplied ? .applied : .notApplied
    }

    /// Saves words spoken on the dictation key whose edit didn't land, so a
    /// completed dictation always reaches History. Not inserted anywhere.
    private func saveUnappliedInstruction(
        _ transcript: String,
        appName: String?,
        bundleID: String?,
        recordingMs: Int,
        processingStart: CFAbsoluteTime,
        finishing unfinishedID: Int64? = nil
    ) async {
        _ = await persistTranscription(
            text: transcript,
            rawText: transcript,
            appName: appName,
            bundleID: bundleID,
            recordingMs: recordingMs,
            processingMs: Int((CFAbsoluteTimeGetCurrent() - processingStart) * 1000),
            modelId: settings.activeModelId.isEmpty ? settings.selectedModelId : settings.activeModelId,
            latency: DictationLatencyTelemetry(
                settingsSyncMs: nil,
                transcriptionMs: nil,
                textProcessingMs: nil,
                injectionMs: nil,
                appActivationMs: nil,
                clipboardRestoreDelayMs: nil
            ),
            injectionMethod: nil,
            finishing: unfinishedID
        )
    }

    /// Keeps what was heard until the dictation is in History. One attempt:
    /// the person is waiting for their text. Nil when it couldn't be kept.
    private func keepUnfinishedDictation(
        _ transcript: String,
        appName: String?,
        bundleID: String?,
        recordingMs: Int,
        modelId: String
    ) -> Int64? {
        do {
            return try historyStore.saveUnfinishedDictation(
                transcript: transcript,
                appName: appName,
                bundleID: bundleID,
                recordingMs: recordingMs,
                modelId: modelId,
                audioDevice: recordingInputDeviceName,
                createdAt: Date()
            )
        } catch {
            Logger.dictation.error(
                "Couldn't keep the transcript before Polish, so it isn't polished: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    private func discardUnfinishedDictation(_ id: Int64) {
        do {
            try historyStore.discardUnfinishedDictation(id: id)
        } catch {
            Logger.dictation.error("Couldn't discard a kept transcript: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Persists an edit-command history entry with the same bounded-retry
    /// policy as dictation entries.
    private func persistEditCommand(
        text: String,
        instruction: String,
        appName: String?,
        bundleID: String?,
        recordingMs: Int,
        processingMs: Int,
        modelId: String,
        latency: DictationLatencyTelemetry,
        injectionMethod: InjectionMethod
    ) {
        let historyStore = self.historyStore
        let retryNs = timing.historySaveRetryNs
        Task.detached(priority: .utility) {
            let failure = await BoundedRetry.run(
                attempts: Self.historySaveAttempts,
                delayNs: retryNs
            ) {
                try historyStore.saveEditCommandEntry(
                    text: text,
                    instruction: instruction,
                    appName: appName,
                    bundleID: bundleID,
                    recordingMs: recordingMs,
                    processingMs: processingMs,
                    modelId: modelId,
                    latency: latency,
                    injectionMethod: injectionMethod.rawValue
                )
            }
            guard let failure else { return }
            Logger.dictation.error(
                "Edit history save failed after \(failure.attempts) attempts: \(failure.lastError.localizedDescription, privacy: .public)"
            )
            await MainActor.run {
                NotificationCenter.default.post(name: .transcriptionHistorySaveDidFail, object: nil)
            }
        }
    }

    /// Persists the finalized text before delivery. Returns the row ID so the
    /// delivery telemetry can be completed afterward without inserting a
    /// second history row.
    private func persistTranscription(
        text: String,
        rawText: String,
        appName: String?,
        bundleID: String?,
        recordingMs: Int,
        processingMs: Int,
        modelId: String,
        latency: DictationLatencyTelemetry,
        injectionMethod: InjectionMethod?,
        finishing unfinishedID: Int64?
    ) async -> Int64? {
        var lastError: Error?
        for attempt in 1...Self.historySaveAttempts {
            do {
                return try historyStore.saveTranscriptionEntry(
                    text: text,
                    appName: appName,
                    bundleID: bundleID,
                    recordingMs: recordingMs,
                    processingMs: processingMs,
                    modelId: modelId,
                    audioDevice: recordingInputDeviceName,
                    rawText: rawText,
                    latency: latency,
                    injectionMethod: injectionMethod?.rawValue,
                    finishing: unfinishedID
                )
            } catch {
                lastError = error
                if attempt < Self.historySaveAttempts {
                    try? await Task.sleep(nanoseconds: timing.historySaveRetryNs)
                }
            }
        }
        Logger.dictation.error(
            "History save failed after \(Self.historySaveAttempts) attempts: \(lastError?.localizedDescription ?? "unknown error", privacy: .public)"
        )
        NotificationCenter.default.post(name: .transcriptionHistorySaveDidFail, object: nil)
        return nil
    }

    /// Completes delivery metadata on the already-saved row.
    private func completePersistedTranscription(
        id: Int64,
        processingMs: Int,
        latency: DictationLatencyTelemetry,
        injectionMethod: InjectionMethod?
    ) async {
        var lastError: Error?
        for attempt in 1...Self.historySaveAttempts {
            do {
                try historyStore.completeTranscriptionEntry(
                    id: id,
                    processingMs: processingMs,
                    latency: latency,
                    injectionMethod: injectionMethod?.rawValue
                )
                return
            } catch {
                lastError = error
                if attempt < Self.historySaveAttempts {
                    try? await Task.sleep(nanoseconds: timing.historySaveRetryNs)
                }
            }
        }
        Logger.dictation.error(
            "History delivery metadata update failed after \(Self.historySaveAttempts) attempts: \(lastError?.localizedDescription ?? "unknown error", privacy: .public)"
        )
    }

    @discardableResult
    @MainActor
    private func ensureTranscriptionModelLoaded() async throws -> String {
        let whisperModelID = settings.applyLanguageOptimizedSmallModelSelection()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !whisperModelID.isEmpty else {
            throw OrttaaiError.modelNotLoaded
        }

        if settings.isExpressEngineActive, !expressFailedThisSession {
            do {
                let expressID = settings.expressModel.modelID
                try await ensureModelLoaded(expressID)
                return expressID
            } catch {
                // A dictation never fails because of Express: use Whisper and say so.
                Logger.model.error(
                    "Express could not load (\(error.localizedDescription, privacy: .public)); dictating with \(whisperModelID)"
                )
                if !expressFailedThisSession {
                    expressFailedThisSession = true
                    NotificationCenter.default.post(name: .expressEngineDidFallBack, object: error.localizedDescription)
                }
            }
        }
        try await ensureModelLoaded(whisperModelID)
        return whisperModelID
    }

    @MainActor
    private func ensureModelLoaded(_ selectedModelID: String) async throws {
        let isLoaded = await transcriptionService.isLoaded
        let loadedModelID = await transcriptionService.loadedModelID()?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if isLoaded, loadedModelID == selectedModelID {
            settings.recordLoadedModel(selectedModelID)
            return
        }

        if isLoaded {
            Logger.model.warning(
                "Loaded transcription model \(loadedModelID ?? "unknown") does not match selected \(selectedModelID); reloading exact selection"
            )
        } else {
            Logger.model.warning(
                "Transcription model was not loaded; loading \(selectedModelID)"
            )
        }
        // Never downloads: a model that is not on disk is reported through
        // `ModelLoadError`, not fetched in the middle of a dictation.
        try await transcriptionService.loadModel(named: selectedModelID)
        let runtimeModelID = await transcriptionService.loadedModelID()?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard runtimeModelID == selectedModelID else {
            Logger.model.error(
                "Requested \(selectedModelID) but runtime reported \(runtimeModelID ?? "unknown")"
            )
            throw OrttaaiError.modelNotLoaded
        }
        settings.recordLoadedModel(selectedModelID)
        Logger.model.info("Exact transcription model load complete: \(selectedModelID)")
    }

    /// Bounds the recording at the mode-appropriate max duration, surfacing
    /// the countdown for the final warning window. `alreadyElapsed` accounts
    /// for recording time spent before a mode switch (tap promotion restarts
    /// the timer against the hands-free budget mid-recording).
    private func startCapTimer(alreadyElapsed: TimeInterval = 0) {
        capTimerTask = Task { @MainActor [weak self] in
            guard let self = self else { return }

            // Wait until the warning window begins
            let warningDelay = max(0, self.countdownStart - alreadyElapsed)
            try? await Task.sleep(nanoseconds: UInt64(warningDelay * 1_000_000_000))

            guard !Task.isCancelled else { return }

            let countdownFrom = max(self.countdownStart, alreadyElapsed)
            let remainingSeconds = Int((self.maxDuration - countdownFrom).rounded())
            for i in stride(from: remainingSeconds, through: 1, by: -1) {
                guard !Task.isCancelled else { return }
                self.countdownSeconds = i
                try? await Task.sleep(nanoseconds: self.timing.countdownTickNs)
            }

            guard !Task.isCancelled else { return }

            // Time's up — stop recording
            Logger.dictation.info("Cap timer fired at \(self.maxDuration)s; stopping recording")
            self.stopRecording(reason: .capTimer)
        }
    }

    /// Starts the proven v1.5 background-ASR lifecycle without restoring
    /// in-field streaming. Live transcript events remain disconnected; the
    /// only destination interaction is the one final injection after History
    /// persistence.
    private func startBackgroundDecodeLoop() {
        stopBackgroundDecodePolling()
        expressFailedThisSession = false
        backgroundDecodeTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }

            let syncSnapshot = self.currentSessionSyncSnapshot()
            await self.syncTranscriptionSettings()
            // Load the model dictation needs while the speaker is still
            // talking, so a model that was unloaded (a language change, say) or
            // never warmed is ready by key release instead of loading then.
            // Release awaits the same load if it's still running.
            var modelLoaded = false
            do {
                try await self.ensureTranscriptionModelLoaded()
                modelLoaded = true
            } catch {
                Logger.model.error("Loading the model at key-down failed: \(error.localizedDescription, privacy: .public)")
            }
            guard !Task.isCancelled else { return }
            await self.transcriptionService.setVocabularyBias(terms: syncSnapshot.vocabularyBiasTerms)
            await self.transcriptionService.setWordBoostVocabulary(syncSnapshot.wordBoostTerms)
            guard !Task.isCancelled else { return }
            if modelLoaded {
                self.sessionSyncedSnapshot = syncSnapshot
            }

            // A stale handler from an earlier session must never receive
            // provisional text. Background decoding is deliberately headless.
            guard !Task.isCancelled else { return }
            await self.transcriptionService.setLiveTranscriptEventHandler(nil)
            guard !Task.isCancelled else { return }
            await self.transcriptionService.beginLiveTranscriptionSession()

            while !Task.isCancelled {
                // Copies only the audio the live session will read: the
                // uncommitted Whisper clip, or what Express hasn't received.
                let captured = self.audioService.capturedSampleCount
                if let start = await self.transcriptionService.liveAudioSnapshotStart(capturedSampleCount: captured) {
                    let audio = start == 0
                        ? self.audioService.currentSamplesSnapshot()
                        : self.audioService.currentSamplesSnapshot(from: start)
                    await self.transcriptionService.processLiveAudio(audio, startingAt: start)
                }
                try? await Task.sleep(nanoseconds: self.timing.backgroundDecodePollNs)
            }
        }
    }

    /// Stops only the snapshot polling. In-flight clip/tail work remains owned
    /// by TranscriptionService so finalization can await or safely reuse it.
    private func stopBackgroundDecodePolling() {
        backgroundDecodeTask?.cancel()
        backgroundDecodeTask = nil
    }

    /// Abandons a session that will not be finalized (too short, incomplete,
    /// or failed capture) so no background decode survives into the next one.
    private func discardBackgroundDecodeSession() {
        stopBackgroundDecodePolling()
        Task { [transcriptionService] in
            await transcriptionService.cancelLiveTranscriptionSession()
        }
    }

    /// Hands-free silence detection only. This never transcribes or inserts
    /// partial text; the complete recording remains the sole ASR input. The
    /// loop inherits the main actor, so each poll only scans the samples
    /// recorded since the last one.
    private func startHandsFreeSilenceMonitor() {
        silenceMonitorTask?.cancel()
        let session = UUID()
        voiceListeningSession = session
        let detector = voiceDetector
        silenceMonitorTask = Task(priority: .userInitiated) { [weak self] in
            await detector?.reset()
            guard let self = self else { return }

            while !Task.isCancelled {
                if let detector {
                    await self.listenForVoice(with: detector, session: session)
                }
                self.evaluateHandsFreeAutoStopIfNeeded()
                try? await Task.sleep(nanoseconds: self.timing.silenceMonitorPollNs)
            }
        }
    }

    /// Passes the whole voice-detector chunks recorded since the last poll to
    /// the detector and its verdicts to `autoStopPolicy`. A detector failure
    /// hands the rest of the recording back to loudness.
    private func listenForVoice(with detector: VoiceActivityDetecting, session: UUID) async {
        guard case .recording = state, recordingMode == .handsFree, !autoStopPolicy.voiceDetectorFailed else { return }
        let start = autoStopPolicy.voiceScannedSampleCount
        let chunk = detector.chunkSampleCount
        let available = audioService.capturedSampleCount - start
        guard available >= chunk else { return }
        let audio = Array(audioService.currentSamplesSnapshot(from: start).prefix(available / chunk * chunk))
        do {
            let verdicts = try await detector.speech(in: audio)
            guard voiceListeningSession == session, autoStopPolicy.voiceScannedSampleCount == start else { return }
            autoStopPolicy.heardVoice(verdicts, chunkSampleCount: chunk)
        } catch {
            guard voiceListeningSession == session else { return }
            Logger.dictation.error("Voice detector failed mid-recording; using loudness: \(error.localizedDescription)")
            autoStopPolicy.abandonVoiceDetector()
        }
    }

    /// Scans the audio recorded since the last call into `autoStopPolicy`.
    private func advanceAutoStopAccounting() {
        autoStopPolicy.advance(
            totalSampleCount: audioService.capturedSampleCount,
            samplesFrom: { audioService.currentSamplesSnapshot(from: $0) }
        )
    }

    /// Stops a hands-free recording once sustained speech has been followed by
    /// the user's configured silence window. Push-to-talk recordings are never
    /// affected.
    @MainActor
    private func evaluateHandsFreeAutoStopIfNeeded() {
        guard case .recording(let startTime) = state, recordingMode == .handsFree else { return }
        guard let silenceStop = settings.effectiveHandsFreeSilenceStopSeconds else { return }
        advanceAutoStopAccounting()

        let duration = timing.recordingNow().timeIntervalSince(startTime)
        guard autoStopPolicy.shouldStop(
            silenceWindow: silenceStop,
            recordingDuration: duration,
            minimumDuration: minDuration
        ) else { return }

        Logger.dictation.info(
            "Hands-free auto-stop (\(self.autoStopPolicy.usesVoiceDetector ? "voice" : "loudness")): window=\(silenceStop, format: .fixed(precision: 1))s trailingSilence=\(self.autoStopPolicy.trailingSilenceMs)ms speechFrames=\(self.autoStopPolicy.speechFrameCount) peakRMS=\(self.autoStopPolicy.peakFrameRMS, format: .fixed(precision: 3)) threshold=\(self.autoStopPolicy.speechThreshold, format: .fixed(precision: 3)) duration=\(duration, format: .fixed(precision: 1))s"
        )
        stopRecording(reason: .silenceAutoStop)
    }

    /// Checks that the audio tap is actually producing samples shortly after
    /// recording starts. If not (common after macOS sleep/wake when Core Audio
    /// silently goes stale), tears down the capture and retries once.
    private func startAudioHealthMonitor() {
        audioHealthTask?.cancel()
        audioHealthTask = Task { @MainActor [weak self, healthCheckNs = timing.audioHealthCheckNs] in
            try? await Task.sleep(nanoseconds: healthCheckNs)

            guard let self, case .recording(let startTime) = self.state else { return }

            let snapshot = self.audioService.currentSamplesSnapshot(maxSamples: 1)
            if snapshot.isEmpty {
                Logger.dictation.warning("Audio health check failed; no samples after \(healthCheckNs / 1_000_000)ms, attempting recovery")

                // Tear down the stale capture session.
                _ = self.audioService.stopCapture()

                try? await Task.sleep(nanoseconds: self.timing.audioRecoveryNs)

                // User may have stopped recording in the meantime.
                guard case .recording = self.state else { return }

                do {
                    try self.audioService.startCapture(deviceID: self.settings.selectedInputDeviceID)
                    self.recordingInputDeviceName = self.audioService.activeInputDeviceName
                    self.recordingInputTransport = self.audioService.activeInputTransport
                    Logger.dictation.info("Audio capture recovered after health check")
                } catch {
                    Logger.dictation.error("Audio recovery failed: \(error.localizedDescription)")
                    self.recordRecordingEnd(.captureFailed, duration: self.timing.recordingNow().timeIntervalSince(startTime))
                    self.capTimerTask?.cancel()
                    self.capTimerTask = nil
                    self.countdownSeconds = nil
                    self.discardBackgroundDecodeSession()
                    self.silenceMonitorTask?.cancel()
                    self.silenceMonitorTask = nil
                    self.state = .error(message: "Microphone unavailable. Try again.")
                    self.endSessionContext()
                    self.autoDismissError()
                }
            }
        }
    }

    private func syncTranscriptionSettings() async {
        await settings.syncTranscriptionSettings(to: transcriptionService)
    }

    private func currentSessionSyncSnapshot() -> SessionSyncSnapshot {
        SessionSyncSnapshot(
            language: settings.effectiveDictationLanguage,
            computeMode: settings.computeMode,
            decodingPreferences: settings.decodingPreferences,
            expressLiveSegments: settings.expressLiveSegmentsEnabled,
            isExpressActive: settings.isExpressEngineActive,
            selectedModelID: settings.isExpressEngineActive
                ? settings.expressModel.modelID
                : settings.applyLanguageOptimizedSmallModelSelection(),
            vocabularyBiasTerms: sessionVocabularyBiasTerms(),
            wordBoostTerms: sessionWordBoostTerms(),
            soundAnchorRevision: SoundAnchorStore.shared.currentRevision
        )
    }

    /// Whether a finished recording has enough of its audio to transcribe.
    nonisolated enum CaptureCompleteness: Equatable {
        /// All, or nearly all, of the audio arrived.
        case complete
        /// A gap, but most of a real recording arrived: keep it.
        case partial
        /// Too little arrived to be worth transcribing.
        case dropped
    }

    /// At least half the audio and at least three seconds of it make a gap
    /// worth keeping; less would insert fragments.
    nonisolated private static let minimumPartialCoverage = 0.5
    nonisolated private static let minimumPartialSampleCount = captureSampleRate * 3

    nonisolated static func captureCompleteness(sampleCount: Int, coverage: Double) -> CaptureCompleteness {
        if coverage >= minimumCaptureCoverage { return .complete }
        if coverage >= minimumPartialCoverage, sampleCount >= minimumPartialSampleCount { return .partial }
        return .dropped
    }

    nonisolated static func captureCoverage(
        sampleCount: Int,
        recordingDurationMs: Int
    ) -> Double {
        guard recordingDurationMs > 0 else { return sampleCount > 0 ? 1 : 0 }
        let expectedSamples = Double(recordingDurationMs) * Double(captureSampleRate) / 1_000
        guard expectedSamples > 0 else { return 0 }
        return min(1, Double(max(0, sampleCount)) / expectedSamples)
    }

    /// The vocabulary-bias snapshot for the session that is starting: active
    /// dictionary targets and snippet triggers, or nothing when the user has
    /// turned recognizer biasing off.
    private func sessionVocabularyBiasTerms() -> [String] {
        guard settings.vocabularyBiasEnabled else { return [] }
        guard let provider = textProcessor as? VocabularyBiasProviding else { return [] }
        return provider.vocabularyBiasTerms()
    }

    /// The transcript after the dictionary, snippets and polish. Text
    /// processing only refines a finished transcript, so when it fails (a
    /// dictionary that can't be read, say) the dictation still goes in as
    /// transcribed rather than being lost.
    private func processedText(_ input: TextProcessorInput) async -> TextProcessorOutput {
        do {
            return try await textProcessor.process(input)
        } catch {
            Logger.dictation.error(
                "Text processing failed (\(error.localizedDescription, privacy: .public)); inserting the transcript as transcribed"
            )
            return TextProcessorOutput(
                text: input.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines),
                changes: []
            )
        }
    }

    /// Express's Word Boost snapshot for the session that is starting: the
    /// Personal Memory dictionary, or nothing when Express or Word Boost is
    /// off. Taken here, like the bias terms, never on the audio hot path.
    private func sessionWordBoostTerms() -> [WordBoostTerm] {
        guard settings.isExpressWordBoostActive else { return [] }
        guard let provider = textProcessor as? WordBoostVocabularyProviding else { return [] }
        return provider.wordBoostTerms()
    }

    func estimateProcessingTime(_ recordingDuration: TimeInterval) -> TimeInterval {
        // Rough estimate: ~0.3x recording duration on M4, ~0.5x on M1
        let factor = 0.3
        return max(1.0, recordingDuration * factor)
    }

    private func autoDismissError() {
        errorDismissGeneration &+= 1
        let generation = errorDismissGeneration
        Task { @MainActor [weak self, dismissNs = timing.errorDismissNs] in
            try? await Task.sleep(nanoseconds: dismissNs)
            // Only this message's own timer clears it: a press may have
            // dismissed it and a newer session shown another.
            guard let self = self, case .error = self.state,
                  self.errorDismissGeneration == generation else { return }
            self.state = .idle
        }
    }
}

// MARK: - Coach practice

/// What Coach heard in a practice rep: the transcript before and after
/// Polish, and how long it took to say.
struct CoachHeard: Sendable, Equatable {
    var raw: String
    var polished: String
    var durationMs: Int
}

extension DictationCoordinator {
    var canStartPractice: Bool {
        guard case .idle = state else { return false }
        return !isPracticeRecording && !isCapturingEditSelection
    }

    /// Records a rep on the dictation microphone, running the same incremental
    /// background ASR loop as Dictation so decoding overlaps with speaking and
    /// trailing pauses. Pass `monitorVoice: true` in hands-free Coach scenes
    /// to stream Silero VAD verdicts off the main thread. Nothing is pasted
    /// and nothing goes to History.
    func startPracticeRecording(monitorVoice: Bool = false) throws {
        guard canStartPractice else { throw OrttaaiError.transcriptionFailed(underlying: CoachPracticeError.busy) }
        try audioService.startCapture(deviceID: settings.selectedInputDeviceID)
        isPracticeRecording = true
        practiceStartedAt = Date()
        if monitorVoice {
            startPracticeVoiceMonitor()
        }
        startBackgroundDecodeLoop()
    }

    /// Lock-free mic loudness (0 to 1) computed via vDSP_rmsqv on the audio tap,
    /// avoiding `sampleQueue.sync` contention and per-tick `[Float]` copies.
    func practiceLevel() -> Float {
        guard isPracticeRecording else { return 0 }
        return min(1, audioService.audioLevel * 1.6)
    }

    /// Latest Silero VAD speech verdict for the active practice recording, or
    /// `nil` if Silero isn't loaded yet (callers fall back to RMS level).
    func practiceSpeechDetected() -> Bool? {
        guard isPracticeRecording else { return nil }
        return practiceSpeechActive
    }

    private func startPracticeVoiceMonitor() {
        stopPracticeVoiceMonitor()
        guard let detector = voiceDetector else { return }
        let session = UUID()
        voiceListeningSession = session
        let audio = audioService
        practiceVoiceTask = Task.detached(priority: .userInitiated) { [weak self] in
            await detector.reset()
            var scannedSamples = 0
            let chunk = detector.chunkSampleCount
            while !Task.isCancelled {
                let available = audio.capturedSampleCount - scannedSamples
                if available >= chunk {
                    let count = (available / chunk) * chunk
                    let snapshot = audio.currentSamplesSnapshot(from: scannedSamples)
                    let slice = snapshot.count == count ? snapshot : Array(snapshot.prefix(count))
                    do {
                        let verdicts = try await detector.speech(in: slice)
                        scannedSamples += count
                        // If multiple 256ms chunks arrived together, preserve any
                        // speech hit so a brief utterance isn't dropped by a trailing false.
                        let latest: Bool? = verdicts.contains(true) ? true : verdicts.last
                        await MainActor.run { [weak self] in
                            guard let self, self.isPracticeRecording, self.voiceListeningSession == session else { return }
                            if let latest {
                                self.practiceSpeechActive = latest
                            }
                        }
                    } catch {
                        await MainActor.run { [weak self] in
                            guard let self, self.voiceListeningSession == session else { return }
                            self.practiceSpeechActive = nil
                        }
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(64))
            }
        }
    }

    private func stopPracticeVoiceMonitor() {
        voiceListeningSession = UUID()
        practiceVoiceTask?.cancel()
        practiceVoiceTask = nil
        practiceSpeechActive = nil
    }

    /// Loads the speech model (and optionally Polish) ahead of the first turn,
    /// syncing settings + vocabulary once so stop-time finalization is instant.
    func preparePractice(warmPolish: Bool = false) async {
        let syncSnapshot = currentSessionSyncSnapshot()
        await syncTranscriptionSettings()
        expressFailedThisSession = false
        var modelLoaded = false
        do {
            try await ensureTranscriptionModelLoaded()
            modelLoaded = true
        } catch {
            Logger.model.info("Coach couldn't load the speech model ahead: \(error.localizedDescription, privacy: .public)")
        }
        await transcriptionService.setVocabularyBias(terms: syncSnapshot.vocabularyBiasTerms)
        await transcriptionService.setWordBoostVocabulary(syncSnapshot.wordBoostTerms)
        if modelLoaded {
            sessionSyncedSnapshot = syncSnapshot
        }
        if warmPolish {
            (textProcessor as? PolishWarming)?.warmPolishIfIdle()
        }
    }

    /// Stops the rep and transcribes it using incremental background decode
    /// reuse (`finalizeLiveTranscription`), plus Polish unless `polish` is false.
    /// `skippingFirst` seconds of pre-speech silence are excluded from spoken
    /// duration without invalidating the live background ASR audio buffer.
    func finishPracticeRecording(polish: Bool = true, skippingFirst skip: TimeInterval = 0) async throws -> CoachHeard {
        guard isPracticeRecording else { throw OrttaaiError.transcriptionFailed(underlying: CoachPracticeError.notRecording) }
        // Keep `isPracticeRecording == true` until transcription completes so
        // a global dictation hotkey cannot hijack or cancel the live session.
        defer {
            isPracticeRecording = false
            practiceStartedAt = nil
        }
        stopPracticeVoiceMonitor()
        stopBackgroundDecodePolling()
        let samples = audioService.stopCapture()

        let skipped = min(samples.count, Int(max(0, skip) * 16_000))
        let spokenSampleCount = samples.count - skipped
        let durationMs = Int(Double(spokenSampleCount) / 16.0)
        guard spokenSampleCount >= 8_000 else {
            discardBackgroundDecodeSession()
            throw OrttaaiError.transcriptionFailed(underlying: CoachPracticeError.tooShort)
        }

        let currentSync = currentSessionSyncSnapshot()
        let alreadySynced = (sessionSyncedSnapshot == currentSync)
        do {
            if !alreadySynced {
                await syncTranscriptionSettings()
            }
            try await ensureTranscriptionModelLoaded()
            if !alreadySynced {
                await transcriptionService.setVocabularyBias(terms: currentSync.vocabularyBiasTerms)
                await transcriptionService.setWordBoostVocabulary(currentSync.wordBoostTerms)
                sessionSyncedSnapshot = currentSync
            }
        } catch {
            discardBackgroundDecodeSession()
            throw error
        }

        let raw: String
        do {
            if skipped > 0 {
                // Trim leading pre-speech silence / headphone partner bleed so
                // ASR never hallucinates on it.
                discardBackgroundDecodeSession()
                raw = try await transcriptionService.transcribe(audioSamples: Array(samples[skipped...]))
            } else {
                // Reuse incremental Express early-decode and WhisperKit
                // committed clips computed while speaking.
                raw = try await transcriptionService.finalizeLiveTranscription(audioSamples: samples)
            }
        } catch {
            // A sound with no words in it: nothing was said, not a failure.
            if let nsError = error.orttaaiUnderlying, nsError.domain == "com.orttaai", nsError.code == -1 {
                throw OrttaaiError.transcriptionFailed(underlying: CoachPracticeError.nothingHeard)
            }
            throw error
        }
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OrttaaiError.transcriptionFailed(underlying: CoachPracticeError.nothingHeard)
        }
        let output = try await textProcessor.process(
            TextProcessorInput(rawTranscript: raw, targetApp: "Orttaai Coach", mode: .raw, deferPolish: !polish)
        )
        return CoachHeard(raw: raw, polished: output.text, durationMs: durationMs)
    }

    func cancelPracticeRecording() {
        guard isPracticeRecording else { return }
        stopPracticeVoiceMonitor()
        discardBackgroundDecodeSession()
        _ = audioService.stopCapture()
        isPracticeRecording = false
        practiceStartedAt = nil
    }
}

enum CoachPracticeError: LocalizedError {
    case busy
    case notRecording
    case tooShort
    case nothingHeard

    var errorDescription: String? {
        switch self {
        case .busy: return "Dictation is busy. Try again in a moment."
        case .notRecording: return "Nothing was recording."
        case .tooShort: return "That was too short to hear. Try again."
        case .nothingHeard: return "No words came through. Try again."
        }
    }
}

private extension Error {
    /// The error inside an `OrttaaiError.transcriptionFailed`.
    var orttaaiUnderlying: NSError? {
        guard let error = self as? OrttaaiError, case .transcriptionFailed(let underlying) = error else { return nil }
        return underlying as NSError
    }
}
