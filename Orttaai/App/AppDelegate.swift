// AppDelegate.swift
// Orttaai

import Cocoa
import KeyboardShortcuts
import os

class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var statusBarController: StatusBarController?
    private var statusBarMenu: StatusBarMenu?
    private var windowManager: WindowManager?
    private var appState: AppState?
    private var floatingPanel: FloatingPanelController?
    private let appUpdates = AppUpdateService.shared

    // Core services
    private var audioService: AudioCaptureService?
    private var transcriptionService: TranscriptionService?
    private var injectionService: TextInjectionService?
    private var databaseManager: DatabaseManager?
    private var modelManager: ModelManager?
    private var coordinator: DictationCoordinator?
    private let milestoneToast = MilestoneToastController()

    private var waveformUpdateTask: Task<Void, Never>?
    private let recordingLevelMeter = RecordingLevelMeter()
    private var lastRecordingCountdown: Int?
    private var lastRecordingElapsedSeconds: Int?
    private var lastRecordingTargetAppName: String?
    private var lastRecordingIsHandsFree: Bool?
    private var runtimeServicesStarted = false
    private var shortcutObserver: NSObjectProtocol?
    private var audioResetObserver: NSObjectProtocol?
    private var updateCheckObserver: NSObjectProtocol?
    private var polishSettingObserver: NSObjectProtocol?
    private var historySaveFailureObserver: NSObjectProtocol?
    private var isResettingAudioPipeline = false
    private let shortcutChangeNotification = Notification.Name("KeyboardShortcuts_shortcutByNameDidChange")
    private let hasCompletedSetupKey = "hasCompletedSetup"
    private var isPushToTalkPressed = false
    private var isEditCommandPressed = false
    private let modifierTapMonitor = ModifierTapMonitor()
    private let voiceDetectorLoader = SileroVoiceDetectorLoader()
    private var voiceDetectorRequested = false
    private var rightOptionRetryTask: Task<Void, Never>?
    private let recordingStartCue = NSSound.Name("Glass")
    private let recordingStopCue = NSSound.Name("Pop")
    private let errorCue = NSSound.Name("Funk")
    private let handsFreeCue = NSSound.Name("Tink")
    private let soundCuePlayer = SoundCuePlayer()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A macOS unit-test bundle runs inside an Orttaai app host. Starting
        // the real menu-bar runtime here would register global hotkeys, open
        // windows, capture the microphone, warm models, and potentially inject
        // text while a developer (or another Orttaai process) is working.
        // Tests construct the services they exercise directly; keep their host
        // inert. UI-test app launches do not carry this XCTest host variable.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            Logger.ui.info("Unit-test host detected; application runtime startup disabled")
            return
        }

        AppResetService.handleLaunchArguments()
        AppAppearance.apply()

        // Create status bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        if let button = statusItem.button {
            button.image = MenuBarIconRenderer.renderIcon(for: .idle)
        }

        // Initialize app state
        let state = AppState()
        appState = state
        // Before anything reads the AI provider: an install left on a removed
        // cloud provider moves to a local one.
        LocalAIMigration.migrateProviderIfNeeded(settings: state.settings)

        // Set up UI
        statusBarController = StatusBarController(statusItem: statusItem)
        statusBarMenu = StatusBarMenu()
        windowManager = WindowManager()
        floatingPanel = FloatingPanelController()
        floatingPanel?.onStartRecording = { [weak self] in
            // No key is held when starting from the mic button, so the
            // session is hands-free from the outset (when enabled).
            self?.coordinator?.startHandsFreeRecording()
        }
        floatingPanel?.onStopRecording = { [weak self] in
            self?.coordinator?.stopRecording()
        }
        configureUpdater()

        windowManager?.onSetupCompleted = { [weak self] in
            guard let self = self else { return }
            UserDefaults.standard.set(true, forKey: self.hasCompletedSetupKey)
            self.appState?.settings.hasCompletedSetup = true
            self.activateRuntimeServicesIfNeeded()
        }
        windowManager?.onSetupReadyForTesting = { [weak self] in
            self?.activateRuntimeServicesIfNeeded()
        }
        windowManager?.onHomeRunSetup = { [weak self] in
            self?.startSetupFlow()
        }

        statusBarMenu?.onHomeAction = { [weak self] in
            self?.openHomeWorkspace(section: .overview)
        }
        statusBarMenu?.onHistoryAction = { [weak self] in
            self?.openHomeWorkspace(section: .analytics)
        }
        statusBarMenu?.onSetupAction = { [weak self] in
            self?.startSetupFlow()
        }
        statusBarMenu?.onSettingsAction = { [weak self] in
            self?.openHomeWorkspace(section: .settings)
        }
        statusBarMenu?.onCheckForUpdatesAction = { [weak self] in
            self?.checkForUpdates()
        }
        statusBarMenu?.onQuitAction = {
            NSApplication.shared.terminate(nil)
        }
        statusBarMenu?.onPolishModeToggle = { [weak self] in
            guard let settings = self?.appState?.settings else { return }
            settings.localLLMPolishEnabled.toggle()
            self?.statusBarMenu?.updatePolishMode(isOn: settings.localLLMPolishEnabled)
        }
        statusBarMenu?.updatePolishMode(isOn: state.settings.localLLMPolishEnabled)
        // Keep the menu checkmark honest when the setting changes elsewhere
        // (Settings window toggle, iCloud profile sync).
        polishSettingObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, let settings = self.appState?.settings else { return }
            self.statusBarMenu?.updatePolishMode(isOn: settings.localLLMPolishEnabled)
            // Polish turned on with S1-mini from anywhere (Settings, the menu,
            // iCloud): warm it now. Turned off or switched away: free it.
            S1MiniPolishController.shared.sync(with: settings)
            self.floatingPanel?.handsFreeHintEnabled = settings.handsFreeModeEnabled
            self.updateModifierTapListener()
            self.loadVoiceDetectorIfNeeded()
        }
        floatingPanel?.handsFreeHintEnabled = state.settings.handsFreeModeEnabled

        statusItem.menu = statusBarMenu?.menu

        // Initialize core services
        setupCoreServices(settings: state.settings)
        CloudProfileChangeTracker.shared.start()
        startCloudSyncIfEnabled()
        observeSystemWake()
        ensureDefaultShortcuts()

        // Check if setup is needed
        let hasCompletedSetup = UserDefaults.standard.bool(forKey: hasCompletedSetupKey)
        WhatsNewCenter.shared.evaluate(currentVersion: Bundle.main.shortVersion, isExistingUser: hasCompletedSetup)
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "OrttaaiWhatsNewPreview") {
            WhatsNewCenter.shared.preview()
        }
        #endif
        presentInitialWindow(hasCompletedSetup: hasCompletedSetup)

        Logger.ui.info(
            "App launched, setup complete: \(hasCompletedSetup)"
        )
        observeShortcutChanges()
        observeAudioPipelineResetRequests()
        observeHistorySaveFailures()
        updateCheckObserver = NotificationCenter.default.addObserver(
            forName: .checkForUpdatesRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.checkForUpdates()
        }
    }

    /// S1-mini has to leave the GPU before the process exits, or llama.cpp
    /// aborts during exit and macOS reports a crash. Orttaai Link also closes
    /// its listener, Bonjour registration, and UDP discovery socket cleanly so
    /// a relaunch reclaims the default port right away.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let polish = S1MiniPolishController.shared
        let link = LinkController.shared
        let needsPolishUnload = polish.holdsModel
        let needsLinkStop = link.isRunning
        guard needsPolishUnload || needsLinkStop else { return .terminateNow }
        var replied = false
        let reply = {
            guard !replied else { return }
            replied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        Task {
            if needsLinkStop {
                await link.stop()
            }
            if needsPolishUnload {
                await polish.unloadBeforeQuit()
            }
            reply()
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            if !replied { Logger.ai.error("Shutdown cleanup still busy at quit; quitting anyway") }
            reply()
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        ForgeServiceManager.shared.stop()
        KeyboardShortcuts.removeHandler(for: .pushToTalk)
        KeyboardShortcuts.removeHandler(for: .editCommand)
        rightOptionRetryTask?.cancel()
        modifierTapMonitor.stop()
        stopWaveformUpdates()
        if let shortcutObserver {
            NotificationCenter.default.removeObserver(shortcutObserver)
        }
        if let audioResetObserver {
            NotificationCenter.default.removeObserver(audioResetObserver)
        }
        if let updateCheckObserver {
            NotificationCenter.default.removeObserver(updateCheckObserver)
        }
        if let historySaveFailureObserver {
            NotificationCenter.default.removeObserver(historySaveFailureObserver)
        }
        CloudProfileChangeTracker.shared.stop()
        CloudSyncScheduler.stop()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        let hasCompletedSetup = UserDefaults.standard.bool(forKey: hasCompletedSetupKey)
        guard !hasCompletedSetup else { return }
        guard windowManager?.isSetupWindowVisible() == false else { return }
        windowManager?.showSetupWindow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        if !UserDefaults.standard.bool(forKey: hasCompletedSetupKey) {
            windowManager?.showSetupWindow()
            return true
        }

        // Dock icon click should surface Home without resetting the current workspace section.
        windowManager?.showHomeWindow()
        return true
    }

    // MARK: - Setup

    private func startSetupFlow() {
        // "Run Setup" from menu/home is a maintenance path for an already-complete user.
        // Do not reset completion state unless we are in first-run onboarding.
        if !UserDefaults.standard.bool(forKey: hasCompletedSetupKey) {
            appState?.settings.hasCompletedSetup = false
        }
        windowManager?.showSetupWindow()
    }

    private func openHomeWorkspace(section: HomeSection) {
        windowManager?.showHomeWindow(section: section)
    }

    /// Badges follow the history from launch. A badge a dictation has just
    /// earned gets the corner toast, unless the Orttaai window is in front,
    /// where the celebration shows it instead.
    private func startMilestones(database: DatabaseManager, settings: AppSettings) {
        let center = MilestoneCenter.shared
        milestoneToast.onReviewSuggestions = { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.windowManager?.showMemorySuggestions()
        }
        milestoneToast.onShare = { [weak self] badge in
            center.markCelebrated([badge])
            NSApp.activate(ignoringOtherApps: true)
            self?.windowManager?.showMilestoneShare(badge)
        }
        center.onFreshUnlocks = { [weak self] badges in
            guard let self, settings.celebrateMilestones, let badge = badges.first else { return }
            guard self.windowManager?.isHomeWindowInFront != true else { return }
            self.milestoneToast.show(
                badge,
                alsoEarned: badges.count - 1,
                line: MilestoneCopy.celebrationLine(for: badge, stats: center.stats)
            )
        }
        center.start(database: database)
        CoachCenter.shared.start(database: database)
    }

    private func configureUpdater() {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "OrttaaiUpdatePreview") {
            appUpdates.startPreview()
        }
        #else
        appUpdates.start()
        // Sparkle's own schedule waits for its interval; a check over an
        // hour old is redone shortly after launch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            self?.appUpdates.checkIfStale()
        }
        #endif
    }

    /// The answer shows at the bottom of the sidebar, so the window opens.
    private func checkForUpdates() {
        windowManager?.showHomeWindow()
        appUpdates.checkForUpdates()
    }

    private func setupCoreServices(settings: AppSettings) {
        let audio = AudioCaptureService()
        let transcription = TranscriptionService()
        let traceLog = FinalizeTraceLog.makeDefault()
        if let traceLog {
            Task { await transcription.setFinalizeTraceSink { traceLog.record($0) } }
        }
        let injection = TextInjectionService()

        // The database must never fail silently at launch: retry transient
        // failures, sideline a corrupt store (kept on disk) and start fresh,
        // and if all of that fails, tell the user instead of leaving the
        // coordinator nil with a healthy-looking menu bar icon.
        let outcome = DatabaseBootstrap.bootstrap(
            create: { try DatabaseManager() },
            sidelineStore: { error in
                Logger.database.error(
                    "Database init failed twice (\(error.localizedDescription, privacy: .public)); attempting store recovery"
                )
                return DatabaseBootstrap.sidelineDefaultDatabase()
            }
        )

        switch outcome {
        case .ready(let db, let recoveryApplied):
            if let recoveryApplied {
                Logger.database.warning("Database recovered at launch via \(recoveryApplied.rawValue, privacy: .public)")
            }
            // Before the coordinator exists, so no dictation is in progress.
            do {
                let recovered = try db.recoverUnfinishedDictations()
                if recovered > 0 {
                    Logger.database.notice("Moved \(recovered, privacy: .public) unfinished dictation(s) from the last run into History")
                }
            } catch {
                // They stay where they are, for the next launch.
                Logger.database.error("Couldn't recover unfinished dictations: \(error.localizedDescription, privacy: .public)")
            }

            let baseTextProcessor = RuleBasedTextProcessor(databaseManager: db, settings: settings)
            let localLLMProcessor = LocalLLMTextProcessor(
                baseProcessor: baseTextProcessor,
                settings: settings
            )
            let s1MiniProcessor = S1MiniPolishProcessor(
                baseProcessor: localLLMProcessor,
                settings: settings
            )
            let textProcessor = AppleIntelligencePolishProcessor(
                baseProcessor: s1MiniProcessor,
                settings: settings
            )
            // Use the same ranked vocabulary for the first warm-up and dictation.
            S1MiniPolishController.shared.vocabulary = baseTextProcessor
            S1MiniPolishController.shared.sync(with: settings)
            databaseManager = db
            startMilestones(database: db, settings: settings)

            let editLearner = EditLearningWatcher(
                reader: SystemAccessibilityInspector(),
                settings: settings,
                save: { [weak self, weak db] drafts in
                    do {
                        guard let saved = try db?.saveLearningSuggestions(drafts), saved > 0,
                              let first = drafts.first else { return 0 }
                        let prefix = "Corrected after dictating into "
                        let appName = first.evidence.flatMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil }
                        self?.milestoneToast.showLearnedWord(
                            heard: first.candidateSource,
                            corrected: first.candidateTarget,
                            appName: appName,
                            alsoLearned: saved - 1
                        )
                        return saved
                    } catch {
                        Logger.memory.error("Failed to save edit suggestions: \(error.localizedDescription)")
                        return 0
                    }
                },
                report: { [weak db] outcome, appName, learned in
                    do {
                        try db?.insertEditCheck(outcome: outcome, appName: appName, learnedCount: learned)
                    } catch {
                        Logger.memory.error("Failed to record an edit check: \(error.localizedDescription)")
                    }
                },
                review: { inserted, before, caret, after, corrections in
                    SoundAnchorLearning.shared.review(inserted: inserted, before: before, caret: caret, after: after, suggestions: corrections)
                }
            )
            // Fixes teach how your words sound (sound anchors), learned with
            // the transcriber against your dictionary's words.
            SoundAnchorLearning.shared.transcription = transcription
            SoundAnchorLearning.shared.dictionaryTargets = { [weak db] in
                Set(((try? db?.fetchDictionaryEntries()) ?? []).filter(\.isActive).map { $0.target.lowercased() })
            }

            let coord = DictationCoordinator(
                audioService: audio,
                transcriptionService: transcription,
                textProcessor: textProcessor,
                injectionService: injection,
                databaseManager: db,
                settings: settings,
                editLearner: editLearner
            )

            audioService = audio
            transcriptionService = transcription
            injectionService = injection
            coordinator = coord
            CoachPracticeSession.recorder = coord
            if let traceLog {
                coord.recordingEndSink = { traceLog.record($0) }
            }
            let mm = ModelManager(transcriptionService: transcription, settings: settings)
            mm.express.wordBoostVocabulary = { [weak baseTextProcessor] in
                baseTextProcessor?.wordBoostTerms() ?? []
            }
            modelManager = mm
            ModelManager.shared = mm

            observeCoordinatorState()

            Logger.ui.info("Core services initialized")

        case .failed(let message):
            Logger.ui.error("Failed to initialize core services: \(message, privacy: .public)")
            presentCoreServicesFailure(message: message)
        }
    }

    /// Visible, actionable startup failure: menu-bar error state plus an
    /// alert explaining what failed and what to try.
    private func presentCoreServicesFailure(message: String) {
        statusBarController?.updateIcon(state: .error)
        statusBarMenu?.updateStatusLine("Startup failed. Dictation unavailable")

        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Orttaai couldn't start its local database"
            alert.informativeText = """
            Dictation is unavailable because the transcription database failed to open, \
            even after automatic recovery.

            \(message)

            Try restarting Orttaai. If this keeps happening, free up disk space or \
            reinstall the app. Your previous database was preserved next to the original file.
            """
            alert.addButton(withTitle: "Quit Orttaai")
            alert.addButton(withTitle: "Continue Anyway")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private func startCloudSyncIfEnabled() {
        CloudSyncScheduler.startIfEnabled()
        // Orttaai Link: serve the PCs and Android phones linked to this Mac.
        Task { @MainActor in await LinkController.shared.startIfNeeded() }
    }

    private func presentInitialWindow(hasCompletedSetup: Bool) {
        // Wait one runloop so app activation is ready before opening a custom NSWindow.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if !hasCompletedSetup {
                self.windowManager?.showSetupWindow()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self = self else { return }
                    guard self.windowManager?.isSetupWindowVisible() == false else { return }
                    Logger.ui.warning("Setup window was not visible after launch, retrying presentation")
                    self.windowManager?.showSetupWindow()
                }
            } else {
                self.activateRuntimeServicesIfNeeded()
                // Launching from the Dock should surface Home immediately.
                self.openHomeWorkspace(section: .overview)
            }
        }
    }

    private func startHotkeyService() -> Bool {
        guard KeyboardShortcuts.getShortcut(for: .pushToTalk) != nil else {
            Logger.hotkey.error("No push-to-talk shortcut configured")
            return false
        }

        isPushToTalkPressed = false
        KeyboardShortcuts.removeHandler(for: .pushToTalk)

        // Recording starts on key-down immediately. The coordinator's gesture
        // interpreter classifies the matching key-up: quick tap = hands-free
        // toggle, hold = classic push-to-talk release.
        KeyboardShortcuts.onKeyDown(for: .pushToTalk) { [weak self] in
            guard let self = self, !self.isPushToTalkPressed else { return }
            self.isPushToTalkPressed = true
            Logger.hotkey.info("Push-to-talk key down")
            self.coordinator?.handleHotkeyDown()
        }

        KeyboardShortcuts.onKeyUp(for: .pushToTalk) { [weak self] in
            guard let self = self, self.isPushToTalkPressed else { return }
            self.isPushToTalkPressed = false
            Logger.hotkey.info("Push-to-talk key up")
            self.coordinator?.handleHotkeyUp()
        }

        Logger.hotkey.info("Hotkey handlers registered")
        return true
    }

    /// Wires the recordable "Edit Selection with Voice" shortcut. Same
    /// tap/hold gesture semantics as push-to-talk; the coordinator captures
    /// the selection, records the spoken instruction, and replaces the
    /// selection through the verified injection path. The enabled-setting
    /// check lives in the coordinator so toggling it needs no re-wiring.
    private func startEditCommandShortcut() {
        isEditCommandPressed = false
        KeyboardShortcuts.removeHandler(for: .editCommand)

        KeyboardShortcuts.onKeyDown(for: .editCommand) { [weak self] in
            guard let self = self, !self.isEditCommandPressed else { return }
            self.isEditCommandPressed = true
            Logger.hotkey.info("Edit-command key down")
            self.coordinator?.handleEditHotkeyDown()
        }

        KeyboardShortcuts.onKeyUp(for: .editCommand) { [weak self] in
            guard let self = self, self.isEditCommandPressed else { return }
            self.isEditCommandPressed = false
            Logger.hotkey.info("Edit-command key up")
            self.coordinator?.handleEditHotkeyUp()
        }
    }

    /// Gives hands-free auto-stop the Silero voice detector, downloading it
    /// (about 1 MB) the first time. Once per launch: if it can't be had,
    /// auto-stop keeps using loudness until the next launch.
    private func loadVoiceDetectorIfNeeded() {
        guard runtimeServicesStarted, !voiceDetectorRequested, let settings = appState?.settings,
              settings.handsFreeModeEnabled, settings.handsFreeSilenceStopEnabled else { return }
        voiceDetectorRequested = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let detector = await self.voiceDetectorLoader.readyDetector()
            self.coordinator?.voiceDetector = detector
        }
    }

    /// Starts or stops the Right Option / Right Command listener to match
    /// the settings. When macOS refuses it for lack of Input Monitoring,
    /// keeps retrying quietly so it starts the moment the permission is
    /// granted.
    private func updateModifierTapListener() {
        let settings = appState?.settings
        let rightOptionWanted = settings?.rightOptionDictationEnabled ?? false
        let rightCommandWanted = (settings?.rightCommandEditEnabled ?? false) && (settings?.editCommandsEnabled ?? false)
        let wanted = runtimeServicesStarted && (rightOptionWanted || rightCommandWanted)
        guard wanted else {
            rightOptionRetryTask?.cancel()
            rightOptionRetryTask = nil
            modifierTapMonitor.stop()
            return
        }
        // Each tap checks its own setting, so one listener serves both keys.
        modifierTapMonitor.onRightOptionTap = { [weak self] in
            guard self?.appState?.settings.rightOptionDictationEnabled == true else { return }
            self?.coordinator?.handleRightOptionTap()
        }
        modifierTapMonitor.onRightCommandTap = { [weak self] in
            guard self?.appState?.settings.rightCommandEditEnabled == true else { return }
            self?.coordinator?.handleRightCommandTap()
        }
        guard !modifierTapMonitor.isRunning, rightOptionRetryTask == nil else { return }
        if modifierTapMonitor.start() { return }

        rightOptionRetryTask = Task { @MainActor [weak self] in
            var delaySeconds = 2
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(delaySeconds))
                guard let self, !Task.isCancelled else { return }
                if self.modifierTapMonitor.start() {
                    self.rightOptionRetryTask = nil
                    return
                }
                delaySeconds = min(30, delaySeconds * 2)
            }
        }
    }

    private func observeSystemWake() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Logger.audio.info("System wake detected; marking audio subsystem for revalidation")
            self?.audioService?.markAudioSystemStale()
            CloudSyncScheduler.requestSync(reason: .systemWake, debounce: 1)
            // After the network is back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                self?.appUpdates.checkIfStale()
            }
        }
    }

    private func ensureDefaultShortcuts() {
        let defaultShortcut = KeyboardShortcuts.Shortcut(.space, modifiers: [.control, .shift])
        let oldCtrlOnly = KeyboardShortcuts.Shortcut(.space, modifiers: [.control])

        if let current = KeyboardShortcuts.getShortcut(for: .pushToTalk), current == oldCtrlOnly {
            // Migrate away from Ctrl+Space (conflicts with macOS input source switching)
            KeyboardShortcuts.setShortcut(defaultShortcut, for: .pushToTalk)
        } else if KeyboardShortcuts.getShortcut(for: .pushToTalk) == nil {
            KeyboardShortcuts.setShortcut(defaultShortcut, for: .pushToTalk)
        }

        // Ctrl+Shift+E: same modifier family as push-to-talk (Ctrl+Shift+
        // Space) without colliding with common system shortcuts.
        if KeyboardShortcuts.getShortcut(for: .editCommand) == nil {
            KeyboardShortcuts.setShortcut(
                KeyboardShortcuts.Shortcut(.e, modifiers: [.control, .shift]),
                for: .editCommand
            )
        }

        floatingPanel?.shortcutHintLabel = currentPushToTalkLabel()
    }

    private func warmUpModel() {
        guard let transcription = transcriptionService,
              let settings = appState?.settings else { return }

        statusBarController?.updateIcon(state: .processing)
        statusBarMenu?.updateStatusLine("Loading model...")

        Task {
            let outcome = await ModelWarmUp.perform(
                settings: settings,
                transcription: transcription,
                warmUp: { await transcription.warmUp() }
            )
            switch outcome {
            case .ready:
                statusBarController?.updateIcon(state: .idle)
                statusBarMenu?.updateStatusLine("Ready")
                Logger.model.info("Model warm-up complete")
            case .readyWithoutExpress(_, let statusLine):
                statusBarController?.updateIcon(state: .idle)
                statusBarMenu?.updateStatusLine(statusLine)
            case .failed(let statusLine):
                statusBarController?.updateIcon(state: .error)
                statusBarMenu?.updateStatusLine(statusLine)
            }
        }
    }

    private func prewarmLocalLLMModelsIfNeeded() {
        guard let settings = appState?.settings else { return }

        // Warm each enabled feature's model on the local provider.
        var warmTargets: [(model: String, provider: LocalLLMProviderKind, endpoint: String)] = []
        // With S1-mini as the polish engine, polish runs in-process (warmed
        // separately), so the provider's polish model would load for nothing.
        if settings.localLLMPolishEnabled, settings.usesLocalLLMPolish {
            warmTargets.append((
                settings.normalizedLocalLLMPolishModel,
                settings.polishLLMProvider,
                settings.polishLLMEndpoint
            ))
        }
        if settings.localLLMInsightsEnabled {
            warmTargets.append((
                settings.normalizedLocalLLMInsightsModel,
                settings.localLLMProvider,
                settings.activeLocalLLMEndpoint
            ))
        }

        var seen = Set<String>()
        let uniqueTargets = warmTargets.filter { seen.insert("\($0.provider.rawValue)|\($0.model)").inserted }
        guard !uniqueTargets.isEmpty else { return }
        let aiLogger = Logger(subsystem: "com.orttaai.app", category: "ai")

        Task.detached(priority: .utility) {
            for target in uniqueTargets {
                let client = LocalLLM.client(for: target.provider)
                do {
                    let elapsedMs = try await client.warmModel(
                        baseURLString: target.endpoint,
                        model: target.model,
                        timeoutMs: 40_000,
                        keepAlive: LocalLLMTextProcessor.polishKeepAlive
                    )
                    aiLogger.info("Prewarmed local LLM model [model=\(target.model), elapsedMs=\(elapsedMs)]")
                } catch {
                    aiLogger.debug("Local LLM prewarm skipped for \(target.model): \(error.localizedDescription)")
                }
            }
        }
    }

    private func activateRuntimeServicesIfNeeded() {
        guard !runtimeServicesStarted else { return }

        // Core services failing to start is already surfaced by an alert;
        // keep the menu bar honest instead of proceeding to a "Ready" state.
        guard coordinator != nil else {
            statusBarController?.updateIcon(state: .error)
            statusBarMenu?.updateStatusLine("Startup failed. Dictation unavailable")
            return
        }

        let hotkeyStarted = startHotkeyService()
        guard hotkeyStarted else {
            statusBarController?.updateIcon(state: .error)
            statusBarMenu?.updateStatusLine("Permission needed")
            windowManager?.showSetupWindow()
            return
        }

        startEditCommandShortcut()
        runtimeServicesStarted = true
        updateModifierTapListener()
        loadVoiceDetectorIfNeeded()
        floatingPanel?.show()
        warmUpModel()
        Task { @MainActor [weak self] in
            if let settings = self?.appState?.settings {
                await LocalAIMigration.finishMigrationIfNeeded(settings: settings)
                // Clears a Forge left behind by a crash, and starts Orttaai's
                // Forge when it is the AI provider, before the prewarm needs it.
                await ForgeServiceManager.shared.prepareAtLaunch(
                    forgeIsProvider: settings.localLLMProvider == .forge,
                    endpoint: settings.forgeEndpoint
                )
            }
            self?.prewarmLocalLLMModelsIfNeeded()
        }
    }

    private func observeShortcutChanges() {
        shortcutObserver = NotificationCenter.default.addObserver(
            forName: shortcutChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let self = self,
                self.runtimeServicesStarted,
                let changedName = notification.userInfo?["name"] as? KeyboardShortcuts.Name,
                changedName.rawValue == KeyboardShortcuts.Name.pushToTalk.rawValue
            else {
                return
            }

            Logger.hotkey.info("Push-to-talk shortcut changed, restarting hotkey listener")
            self.isPushToTalkPressed = false
            self.floatingPanel?.shortcutHintLabel = self.currentPushToTalkLabel()
            let started = self.startHotkeyService()
            if !started {
                self.statusBarController?.updateIcon(state: .error)
                self.statusBarMenu?.updateStatusLine("Permission needed")
                Task { @MainActor [weak self] in
                    self?.windowManager?.showSetupWindow()
                }
            }
        }
    }

    /// User-visible breadcrumb when a history write is lost after retries.
    /// The transcript itself was already delivered, so this only marks the
    /// menu bar rather than interrupting the user.
    private func observeHistorySaveFailures() {
        historySaveFailureObserver = NotificationCenter.default.addObserver(
            forName: .transcriptionHistorySaveDidFail,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.statusBarMenu?.updateStatusLine("Text delivered. History save failed")
        }
    }

    private func observeAudioPipelineResetRequests() {
        audioResetObserver = NotificationCenter.default.addObserver(
            forName: .audioPipelineResetRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.resetAudioPipeline()
        }
    }

    private func resetAudioPipeline() {
        guard !isResettingAudioPipeline else {
            return
        }

        if let coordinator, case .idle = coordinator.state {
            // Expected state for safe reset.
        } else if coordinator != nil {
            postAudioPipelineResetCompletion(
                success: false,
                message: "Stop dictation before resetting audio."
            )
            return
        }

        guard let audioService else {
            postAudioPipelineResetCompletion(
                success: false,
                message: "Audio service is unavailable."
            )
            return
        }

        isResettingAudioPipeline = true
        Logger.audio.info("Audio pipeline reset requested by user")

        stopWaveformUpdates()
        _ = audioService.stopCapture()
        audioService.markAudioSystemStale()

        postAudioPipelineResetCompletion(
            success: true,
            message: "Audio pipeline reset. Try the microphone level meter again."
        )
        isResettingAudioPipeline = false
    }

    private func postAudioPipelineResetCompletion(success: Bool, message: String) {
        NotificationCenter.default.post(
            name: .audioPipelineResetDidComplete,
            object: nil,
            userInfo: [
                AudioPipelineResetNotificationKey.success: success,
                AudioPipelineResetNotificationKey.message: message
            ]
        )
    }

    // MARK: - State Observation

    private func observeCoordinatorState() {
        guard let coordinator = coordinator else { return }
        coordinator.onStateChange = { [weak self] state, previousState in
            self?.handleStateChange(state, previousState: previousState)
        }
        coordinator.onTapPromotedToHandsFree = { [weak self] in
            self?.playHandsFreeCue()
        }
        handleStateChange(coordinator.state, previousState: nil)
    }

    // The pill never renders transcript text. It remains the compact
    // waveform/elapsed/countdown/stop layout while recording; finalized text
    // is inserted once after the recording ends.

    private func handleStateChange(_ state: DictationCoordinator.State, previousState: DictationCoordinator.State?) {
        playDictationCueIfNeeded(state, previousState: previousState)

        switch state {
        case .idle:
            stopWaveformUpdates()
            statusBarController?.updateIcon(state: .idle)
            statusBarMenu?.updateStatusLine("Ready")
            floatingPanel?.transitionToHandle()
            postDictationSignal(.idle, message: "Ready")

        case .recording:
            let isHandsFree = coordinator?.isHandsFreeRecording ?? false
            let isEditSession = coordinator?.isEditSession ?? false
            recordingLevelMeter.level = coordinator?.audioLevel ?? 0
            startWaveformUpdates()
            statusBarController?.updateIcon(state: .recording)
            statusBarMenu?.updateStatusLine(
                isEditSession
                    ? "Recording edit instruction..."
                    : (isHandsFree ? "Recording (hands-free)..." : "Recording...")
            )
            floatingPanel?.transitionToRecording(
                content: WaveformView(
                    audioLevel: coordinator?.audioLevel ?? 0,
                    elapsedSeconds: coordinator?.recordingElapsedSeconds ?? 0,
                    countdownSeconds: coordinator?.countdownSeconds,
                    isHandsFree: isHandsFree,
                    isEditMode: isEditSession,
                    meter: recordingLevelMeter,
                    onStop: { [weak self] in
                        self?.coordinator?.stopRecording()
                    }
                )
            )
            let targetAppName = coordinator?.targetAppName
            let countdownSeconds = coordinator?.countdownSeconds
            let elapsedSeconds = coordinator?.recordingElapsedSeconds
            lastRecordingTargetAppName = targetAppName
            lastRecordingCountdown = countdownSeconds
            lastRecordingElapsedSeconds = elapsedSeconds
            lastRecordingIsHandsFree = isHandsFree
            postDictationSignal(
                .recording,
                message: "Listening... Speak now.",
                targetAppName: targetAppName,
                countdownSeconds: countdownSeconds,
                elapsedRecordingSeconds: elapsedSeconds,
                isHandsFree: isHandsFree
            )

        case .processing(let estimate):
            stopWaveformUpdates()
            statusBarController?.updateIcon(state: .processing)
            statusBarMenu?.updateStatusLine("Processing...")
            let estimateText = estimate.map { "~\(Int($0))s to process" }
            floatingPanel?.transitionToProcessing(
                content: ProcessingIndicatorView(estimateText: estimateText, errorMessage: nil)
            )
            postDictationSignal(.processing, message: "Transcribing...")

        case .injecting:
            stopWaveformUpdates()
            statusBarController?.updateIcon(state: .processing)
            statusBarMenu?.updateStatusLine("Processing...")
            floatingPanel?.transitionToHandle()
            postDictationSignal(.injecting, message: "Pasting text...")

        case .error(let message):
            stopWaveformUpdates()
            statusBarController?.updateIcon(state: .error)
            statusBarMenu?.updateStatusLine("Error")
            floatingPanel?.transitionToError(
                content: ProcessingIndicatorView(estimateText: nil, errorMessage: message)
            )
            postDictationSignal(.error, message: message)
        }
    }

    private func startWaveformUpdates() {
        stopWaveformUpdates()
        lastRecordingCountdown = coordinator?.countdownSeconds
        lastRecordingElapsedSeconds = coordinator?.recordingElapsedSeconds
        lastRecordingTargetAppName = coordinator?.targetAppName
        lastRecordingIsHandsFree = coordinator?.isHandsFreeRecording
        waveformUpdateTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self = self, let coordinator = self.coordinator else { break }
                guard case .recording = coordinator.state else { break }

                let level = max(0, min(coordinator.audioLevel, 1))
                let elapsedSeconds = coordinator.recordingElapsedSeconds ?? 0
                let countdownSeconds = coordinator.countdownSeconds
                let targetAppName = coordinator.targetAppName
                let isHandsFree = coordinator.isHandsFreeRecording
                // The pill's canvas reads the level as it draws; only the
                // clock, countdown and mode rebuild the pill.
                self.recordingLevelMeter.level = level
                let didElapsedChange = elapsedSeconds != self.lastRecordingElapsedSeconds
                let didCountdownChange = countdownSeconds != self.lastRecordingCountdown
                let didModeChange = isHandsFree != self.lastRecordingIsHandsFree
                let didSignalChange = didCountdownChange ||
                    targetAppName != self.lastRecordingTargetAppName ||
                    didElapsedChange ||
                    didModeChange

                if didModeChange {
                    // Tap promotion happens mid-recording without a state
                    // transition; keep the menu bar honest here.
                    self.lastRecordingIsHandsFree = isHandsFree
                    self.statusBarMenu?.updateStatusLine(
                        isHandsFree ? "Recording (hands-free)..." : "Recording..."
                    )
                }

                if didElapsedChange || didCountdownChange || didModeChange {
                    self.floatingPanel?.updateContent(
                        WaveformView(
                            audioLevel: level,
                            elapsedSeconds: elapsedSeconds,
                            countdownSeconds: countdownSeconds,
                            isHandsFree: isHandsFree,
                            isEditMode: coordinator.isEditSession,
                            meter: self.recordingLevelMeter,
                            onStop: { [weak self] in
                                self?.coordinator?.stopRecording()
                            }
                        )
                    )
                }

                if didSignalChange {
                    self.lastRecordingCountdown = countdownSeconds
                    self.lastRecordingTargetAppName = targetAppName
                    self.postDictationSignal(
                        .recording,
                        message: "Listening... Speak now.",
                        targetAppName: targetAppName,
                        countdownSeconds: countdownSeconds,
                        elapsedRecordingSeconds: elapsedSeconds,
                        audioLevel: level,
                        isHandsFree: isHandsFree
                    )
                }

                self.lastRecordingElapsedSeconds = elapsedSeconds

                try? await Task.sleep(nanoseconds: 33_000_000) // ~30fps while recording only
            }
        }
    }

    private func stopWaveformUpdates() {
        waveformUpdateTask?.cancel()
        waveformUpdateTask = nil
        lastRecordingCountdown = nil
        lastRecordingElapsedSeconds = nil
        lastRecordingTargetAppName = nil
        lastRecordingIsHandsFree = nil
    }

    private func postDictationSignal(
        _ state: DictationStateSignal,
        message: String,
        targetAppName: String? = nil,
        countdownSeconds: Int? = nil,
        elapsedRecordingSeconds: Int? = nil,
        audioLevel: Float? = nil,
        isHandsFree: Bool? = nil
    ) {
        var userInfo: [String: Any] = [
            DictationNotificationKey.state: state.rawValue,
            DictationNotificationKey.message: message
        ]
        if let isHandsFree {
            userInfo[DictationNotificationKey.isHandsFree] = isHandsFree
        }
        if let targetAppName, !targetAppName.isEmpty {
            userInfo[DictationNotificationKey.targetAppName] = targetAppName
        }
        if let countdownSeconds {
            userInfo[DictationNotificationKey.countdownSeconds] = countdownSeconds
        }
        if let elapsedRecordingSeconds {
            userInfo[DictationNotificationKey.elapsedRecordingSeconds] = elapsedRecordingSeconds
        }
        if let audioLevel {
            userInfo[DictationNotificationKey.audioLevel] = audioLevel
        }

        NotificationCenter.default.post(
            name: .dictationStateDidChange,
            object: nil,
            userInfo: userInfo
        )
    }

    private func playDictationCueIfNeeded(_ state: DictationCoordinator.State, previousState: DictationCoordinator.State?) {
        switch state {
        case .recording:
            playSoundCue(named: recordingStartCue, volume: 0.6)
        case .processing:
            if case .recording = previousState {
                playSoundCue(named: recordingStopCue, volume: 0.45)
            }
        case .error:
            playSoundCue(named: errorCue, volume: 0.5)
        default:
            break
        }
    }

    /// Says a tap took: the keys can be let go. Plays alongside the start
    /// cue rather than cutting it off.
    private func playHandsFreeCue() {
        soundCuePlayer.play(named: handsFreeCue, volume: 0.35, concurrentChannel: true)
    }

    private func playSoundCue(named cue: NSSound.Name, volume: Float) {
        soundCuePlayer.play(named: cue, volume: volume, concurrentChannel: false)
    }

    private func currentPushToTalkLabel() -> String {
        guard let shortcut = KeyboardShortcuts.getShortcut(for: .pushToTalk) else {
            return "Ctrl + Shift + Space"
        }
        return formatShortcut(shortcut)
    }

    private func formatShortcut(_ shortcut: KeyboardShortcuts.Shortcut) -> String {
        var parts: [String] = []
        if shortcut.modifiers.contains(.control) {
            parts.append("Ctrl")
        }
        if shortcut.modifiers.contains(.shift) {
            parts.append("Shift")
        }
        if shortcut.modifiers.contains(.option) {
            parts.append("Option")
        }
        if shortcut.modifiers.contains(.command) {
            parts.append("Cmd")
        }

        parts.append(displayName(for: shortcut.key))
        return parts.joined(separator: " + ")
    }

    private func displayName(for key: KeyboardShortcuts.Key?) -> String {
        guard let key else {
            return "Space"
        }

        let bareShortcut = KeyboardShortcuts.Shortcut(key, modifiers: [])
        if let keyEquivalent = bareShortcut.nsMenuItemKeyEquivalent {
            switch keyEquivalent {
            case " ":
                return "Space"
            case "\t":
                return "Tab"
            case "\r":
                return "Return"
            default:
                return keyEquivalent.uppercased()
            }
        }

        return "Key \(key.rawValue)"
    }
}

/// Plays short dictation audio cues off the main thread using cached `NSSound`
/// instances so opening CoreAudio output never stalls key-down or key-up.
private final class SoundCuePlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.orttaai.sound-cues", qos: .userInteractive)
    private var cached: [NSSound.Name: NSSound] = [:]
    private var primary: NSSound?
    private var secondary: NSSound?

    func play(named name: NSSound.Name, volume: Float, concurrentChannel: Bool) {
        queue.async { [self] in
            let template: NSSound
            if let existing = cached[name] {
                template = existing
            } else if let loaded = NSSound(named: name) {
                cached[name] = loaded
                template = loaded
            } else {
                return
            }
            guard let instance = template.copy() as? NSSound else { return }
            if concurrentChannel {
                secondary?.stop()
                secondary = instance
            } else {
                primary?.stop()
                primary = instance
            }
            instance.volume = volume
            instance.play()
        }
    }
}
