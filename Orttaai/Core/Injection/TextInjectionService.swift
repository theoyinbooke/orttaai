// TextInjectionService.swift
// Orttaai

import Cocoa
import os

/// How the transcript actually landed in the target app. Persisted with each
/// history entry so telemetry stays honest about the delivery mechanism.
enum InjectionMethod: String, Equatable, Sendable {
    case paste
    case unverifiedPaste = "unverified_paste"
    case axInsert = "ax"
    case typed
    case failed
}

enum InjectionResult: Equatable {
    case success(method: InjectionMethod)
    case blockedSecureField
    /// Paste, retry, AX insertion, and typed keystrokes all verifiably failed.
    /// The transcript is left on the clipboard so the user can Cmd+V it.
    case failedAllMethods
    /// The paste had to wait for its app to come back to the front, and the
    /// caller then said not to paste. Nothing was pasted and the clipboard
    /// is as it was.
    case notConfirmed
}

/// Outcome of the secure-field guard. The policy is: an AX API failure keeps
/// the historical fail-open behavior, but a successfully inspected element
/// that looks like a password field blocks injection.
enum SecureFieldAssessment: Equatable, Sendable {
    case blocked
    case allowedInspectedNormal
    case allowedAXError
}

/// Outcome of post-paste verification.
enum PasteVerificationOutcome: Equatable, Sendable {
    /// The focused element's text observably received the transcript
    /// (contains it, or changed relative to the pre-paste snapshot).
    case confirmed
    /// The focused element's text was readable both before and after, did not
    /// change, and does not contain the transcript — the paste did not land.
    case failed
    /// AX could not read enough to judge (no permission, no value attribute).
    /// Treated as success so apps that hide their text from AX never trigger
    /// duplicate-inserting fallbacks.
    case inconclusive
}

enum UnverifiedPastePolicy: Equatable, Sendable {
    case assumeDeliveredAndRestoreClipboard
    case guardedRestoreAfterUnverifiedSuccess
}

struct InjectionTelemetry: Sendable {
    let appActivationMs: Int
    let clipboardRestoreDelayMs: Int
    let totalInjectionMs: Int
    let targetBundleID: String?
    let method: InjectionMethod
    /// Number of synthetic paste attempts made (0 when paste was skipped).
    let pasteAttempts: Int
    /// Confirmed post-paste field snapshot, when available, so EditLearningWatcher
    /// can start watching without issuing redundant AX reads.
    let confirmedFieldRead: FocusedFieldRead?

    init(
        appActivationMs: Int,
        clipboardRestoreDelayMs: Int,
        totalInjectionMs: Int,
        targetBundleID: String?,
        method: InjectionMethod = .paste,
        pasteAttempts: Int = 1,
        confirmedFieldRead: FocusedFieldRead? = nil
    ) {
        self.appActivationMs = appActivationMs
        self.clipboardRestoreDelayMs = clipboardRestoreDelayMs
        self.totalInjectionMs = totalInjectionMs
        self.targetBundleID = targetBundleID
        self.method = method
        self.pasteAttempts = pasteAttempts
        self.confirmedFieldRead = confirmedFieldRead
    }
}

protocol TextInjecting: AnyObject {
    var lastInjectionTelemetry: InjectionTelemetry? { get }
    /// Pre-snapshots the current pasteboard while recording so paste time
    /// doesn't wait on slow or Universal Clipboard reads.
    func prepareClipboardSnapshot()
    /// Awaits any deferred clipboard restore from an earlier paste before
    /// another subsystem (such as Voice Edit selection capture) touches the
    /// system pasteboard.
    func flushPendingClipboardRestore() async
    func inject(text: String, targetApp: NSRunningApplication?) async -> InjectionResult
    /// The same, for text that replaces a selection. When the paste had to
    /// wait for the app to come back to the front, `confirmAfterWaiting` is
    /// asked once it's back whether to still paste; false ends in
    /// `.notConfirmed`.
    func inject(
        text: String,
        targetApp: NSRunningApplication?,
        confirmAfterWaiting: (() async -> Bool)?
    ) async -> InjectionResult
}

extension TextInjecting {
    var lastInjectionTelemetry: InjectionTelemetry? { nil }
    func prepareClipboardSnapshot() {}
    func flushPendingClipboardRestore() async {}

    func inject(
        text: String,
        targetApp: NSRunningApplication?,
        confirmAfterWaiting: (() async -> Bool)?
    ) async -> InjectionResult {
        await inject(text: text, targetApp: targetApp)
    }

    func inject(text: String) async -> InjectionResult {
        await inject(text: text, targetApp: nil)
    }
}

final class TextInjectionService: TextInjecting {
    private let clipboard: any ClipboardManaging
    private let inspector: any AccessibilityInspecting
    private let keyPoster: any KeyEventPosting
    private let unverifiedPastePolicyProvider: (String?) -> UnverifiedPastePolicy
    /// Whether an app is the one in front, and asking it to come forward;
    /// seams for tests, which can't move real apps.
    private let isInFront: (NSRunningApplication) -> Bool
    private let requestFront: (NSRunningApplication) -> Void
    private let returnTimeoutMs: Int
    private let deferInconclusiveRestore: Bool
    private(set) var lastInjectionTelemetry: InjectionTelemetry?
    private var adaptiveTimingByApp: [String: AdaptiveInjectionTiming] = [:]
    private var pendingClipboardRestore: Task<Void, Never>?
    private var pendingClipboardRestoreID: UUID?
    private var pendingSnapshotPrep: Task<Void, Never>?

    /// Extra verification polls after the first read reports a failed paste,
    /// covering apps that commit the pasted text a beat late.
    static let verificationRetryPolls = 3
    static let verificationPollIntervalNs: UInt64 = 40_000_000 // 40ms
    /// While waiting for a paste to land, AXObserver wakes immediately on
    /// value/selection changes; when no notification arrives, the fallback
    /// checks this soon after Cmd+V, then every `pasteDeliveryPollMs`.
    static let pasteDeliveryFirstCheckMs = 5
    static let pasteDeliveryPollMs = 5
    /// Grace window for elements reporting `value == ""` (either an empty
    /// Electron/native input waiting to render the paste, or a terminal like
    /// Ghostty/cmux that always reports `""`). Gives AXObserver time to catch
    /// real empty-box pastes without stalling terminals for the full budget.
    static let emptyFieldObservationBudgetMs = 45
    static let codexEmptyFieldObservationBudgetMs = 60
    /// Saved clipboards larger than this (e.g. screenshots) are restored on a
    /// background task off MainActor instead of blocking paste return.
    static let asyncClipboardRestoreByteThreshold = 64_000
    static let codexBundleID = "com.openai.codex"
    /// How long the transcript stays on Codex's clipboard after the paste
    /// when the field doesn't show it sooner. Measured in October 2026,
    /// Codex read the clipboard within 115 ms of the paste, about 40 ms
    /// typically.
    static let codexPasteBudgetMs = 150
    /// How long a paste waits for its app to come back to the front after
    /// something else took it while the dictation was processed. Since
    /// macOS 14 an app that isn't in front itself (Orttaai lives in the menu
    /// bar) can't bring another one forward: in 60 days to October 2026, none
    /// of the 26 apps Orttaai asked to come forward did, and each paste
    /// failed. In the latest, a system alert held the front and ChatGPT came
    /// back 3 s after the paste gave up.
    static let targetReturnTimeoutMs = 8_000
    static let targetReturnPollMs = 50

    init(
        clipboard: any ClipboardManaging = ClipboardManager(),
        inspector: any AccessibilityInspecting = SystemAccessibilityInspector(),
        keyPoster: any KeyEventPosting = CGKeyEventPoster(),
        unverifiedPastePolicy: @escaping (String?) -> UnverifiedPastePolicy = {
            TextInjectionService.unverifiedPastePolicy(targetBundleID: $0)
        },
        isInFront: @escaping (NSRunningApplication) -> Bool = { $0.isActive },
        requestFront: @escaping (NSRunningApplication) -> Void = { _ = $0.activate() },
        returnTimeoutMs: Int = TextInjectionService.targetReturnTimeoutMs,
        deferInconclusiveRestore: Bool = true
    ) {
        self.clipboard = clipboard
        self.inspector = inspector
        self.keyPoster = keyPoster
        self.unverifiedPastePolicyProvider = unverifiedPastePolicy
        self.isInFront = isInFront
        self.requestFront = requestFront
        self.returnTimeoutMs = returnTimeoutMs
        self.deferInconclusiveRestore = deferInconclusiveRestore
    }

    // MARK: - Secure-field policy (pure decision logic)

    /// Decides whether the focused element is a secure/password field.
    /// - AX API errored (permission, timeout, no focused element): fail open.
    /// - Successfully inspected element with a secure subrole, or a role
    ///   description that identifies it as a password/secure input (how
    ///   Safari and Chromium describe web password fields): block.
    static func assessSecureField(_ inspection: AXInspection<FocusedElementDetails>) -> SecureFieldAssessment {
        switch inspection {
        case .axError:
            return .allowedAXError
        case .value(let details):
            if details.subrole == (kAXSecureTextFieldSubrole as String) {
                return .blocked
            }
            if let description = details.roleDescription?.lowercased() {
                if description.contains("password") || description.contains("secure") {
                    return .blocked
                }
            }
            return .allowedInspectedNormal
        }
    }

    // MARK: - Paste verification (pure decision logic)

    /// Judges whether an injection attempt landed, comparing the focused
    /// element's text before and after the attempt.
    static func evaluatePasteVerification(
        pre: AXInspection<FocusedTextSnapshot>,
        post: AXInspection<FocusedTextSnapshot>,
        expectedText: String
    ) -> PasteVerificationOutcome {
        guard case .value(let postSnapshot) = post else {
            return .inconclusive
        }
        let postExposesText = (postSnapshot.value?.isEmpty == false)
            || (postSnapshot.selectedText?.isEmpty == false)
        guard postExposesText else {
            // Element exposes no text to AX — nil attributes (canvas editors)
            // or empty strings (terminals like Ghostty/cmux report "" for the
            // screen even after a paste lands in the running TUI). We cannot
            // judge, so we must not trigger fallbacks: a false `.failed` here
            // double-pastes and fires an AX insert that selects the whole
            // terminal screen.
            return .inconclusive
        }

        let expected = Self.normalizedForComparison(expectedText)
        guard !expected.isEmpty else { return .inconclusive }
        let markers = Self.verificationMarkers(for: expected)

        let postTexts = [postSnapshot.value, postSnapshot.selectedText]
            .compactMap { $0 }
            .map(Self.normalizedForComparison)
        if postTexts.contains(where: { text in markers.contains(where: { text.contains($0) }) }) {
            return .confirmed
        }

        guard case .value(let preSnapshot) = pre, let preValue = preSnapshot.value else {
            // Cannot compare against a baseline — fail open rather than risk
            // a duplicate insert from a false negative.
            return .inconclusive
        }

        if let postValue = postSnapshot.value, postValue != preValue {
            // The field changed even though the marker is absent (the app may
            // transform pasted text). Treat as landed to avoid duplicates.
            return .confirmed
        }

        return .failed
    }

    static func unverifiedPastePolicy(targetBundleID: String?) -> UnverifiedPastePolicy {
        guard targetBundleID?.caseInsensitiveCompare(codexBundleID) == .orderedSame else {
            return .assumeDeliveredAndRestoreClipboard
        }
        return .guardedRestoreAfterUnverifiedSuccess
    }

    private static func normalizedForComparison(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Long transcripts may be head-truncated by bounded fields; accept a
    /// distinctive tail as evidence the paste landed.
    private static func verificationMarkers(for normalizedExpected: String) -> [String] {
        var markers = [normalizedExpected]
        if normalizedExpected.count > 160 {
            markers.append(String(normalizedExpected.suffix(64)))
        }
        return markers
    }

    // MARK: - Injection

    func isFocusedElementSecure(in targetApp: NSRunningApplication? = nil) -> Bool {
        let app = targetApp ?? NSWorkspace.shared.frontmostApplication
        let inspection = inspector.focusedElementDetails(processIdentifier: app?.processIdentifier)
        return Self.assessSecureField(inspection) == .blocked
    }

    func prepareClipboardSnapshot() {
        pendingSnapshotPrep?.cancel()
        pendingSnapshotPrep = nil
        if let pendingRestore = pendingClipboardRestore {
            // Wait for the previous paste's deferred restore to finish so we
            // snapshot the user's restored clipboard, not the prior transcript.
            pendingSnapshotPrep = Task { [weak self] in
                await pendingRestore.value
                guard !Task.isCancelled, let self else { return }
                self.clipboard.prepareSnapshot()
            }
            return
        }
        clipboard.prepareSnapshot()
    }

    /// Awaits any deferred background clipboard restore from an earlier paste.
    func flushPendingClipboardRestore() async {
        pendingSnapshotPrep?.cancel()
        pendingSnapshotPrep = nil
        if let pendingRestore = pendingClipboardRestore {
            await pendingRestore.value
            if pendingClipboardRestore == pendingRestore {
                pendingClipboardRestore = nil
            }
        }
    }

    func inject(text: String, targetApp: NSRunningApplication? = nil) async -> InjectionResult {
        await inject(text: text, targetApp: targetApp, confirmAfterWaiting: nil)
    }

    func inject(
        text: String,
        targetApp: NSRunningApplication?,
        confirmAfterWaiting: (() async -> Bool)?
    ) async -> InjectionResult {
        await flushPendingClipboardRestore()

        let injectionStart = CFAbsoluteTimeGetCurrent()
        lastInjectionTelemetry = nil
        // Each step's time, for the timing line logged at the end.
        var stepStart = injectionStart
        func stepMs() -> Int {
            let now = CFAbsoluteTimeGetCurrent()
            defer { stepStart = now }
            return Int((now - stepStart) * 1000)
        }

        // Step 1: Check for a secure field before touching the clipboard.
        // Reuse a single FocusedElementSession when available so we don't
        // traverse kAXFocusedUIElementAttribute repeatedly or double a 3.0 s timeout.
        let appToActivate = targetApp ?? NSWorkspace.shared.frontmostApplication
        let targetPid = appToActivate?.processIdentifier
        var (focusSession, detailsInspection) = acquireFocusSession(processIdentifier: targetPid)
        var secureAssessment = Self.assessSecureField(detailsInspection)
        if secureAssessment == .blocked {
            Logger.injection.info("Blocked: focused element is a secure text field")
            return .blockedSecureField
        }
        let secureCheckMs = stepMs()

        // Step 2: Save current pasteboard, then stage the transcript on it.
        var saved = await clipboard.save(giveUpAfterMs: ClipboardManager.saveLimitMs)
        if saved == nil {
            Logger.injection.warning(
                "Clipboard was skipped (remote Universal Clipboard or >\(ClipboardManager.saveLimitMs) ms); pasting without restore"
            )
        }
        clipboard.setString(text)
        var stagedClipboardChangeCount = clipboard.changeCount
        let clipboardSaveMs = stepMs()

        // Step 4: Activate the target app so the paste goes to it, not Orttaai.
        let appKey = adaptiveKey(for: appToActivate)
        let targetBundleID = appToActivate?.bundleIdentifier
        let unverifiedPolicy = unverifiedPastePolicyProvider(targetBundleID)
        let timingProfile = adaptiveTiming(for: appKey, textLength: text.count)
        let wasInFront = appToActivate.map(isInFront) ?? true
        var activationMs = await activateTargetAppIfNeeded(
            appToActivate,
            timeoutMs: timingProfile.activationTimeoutMs
        )
        var returnWaitMs = 0

        if let app = appToActivate, app.bundleIdentifier != Bundle.main.bundleIdentifier {
            let inFront = isInFront(app)
            Logger.injection.info("Target app active: \(inFront), bundle: \(app.bundleIdentifier ?? "?")")
            if !inFront {
                // Something else took the front while this dictation was
                // processed, and the app can't be brought back: wait for it.
                returnWaitMs = await waitForReturn(of: app)
                if isInFront(app) {
                    // Meanwhile another field may have been focused, or
                    // something else copied: re-acquire focus session, check
                    // the field again, and re-stage if clipboard changed.
                    let refreshed = acquireFocusSession(processIdentifier: targetPid)
                    focusSession = refreshed.session
                    secureAssessment = Self.assessSecureField(refreshed.details)
                    if secureAssessment == .blocked {
                        restoreClipboardIfUnchanged(saved, expectedChangeCount: stagedClipboardChangeCount)
                        Logger.injection.info("Blocked: focused element is a secure text field")
                        return .blockedSecureField
                    }
                    if let confirmAfterWaiting, await !confirmAfterWaiting() {
                        restoreClipboardIfUnchanged(saved, expectedChangeCount: stagedClipboardChangeCount)
                        Logger.injection.info("Not pasted: what it was to replace changed while the app was away")
                        return .notConfirmed
                    }
                    if clipboard.changeCount != stagedClipboardChangeCount {
                        saved = await clipboard.save(giveUpAfterMs: ClipboardManager.saveLimitMs)
                        clipboard.setString(text)
                        stagedClipboardChangeCount = clipboard.changeCount
                    }
                }
            } else if !wasInFront {
                // Activation just brought the app forward: an inactive app can
                // report a window container instead of the real input element,
                // so refresh the focus session and re-check the secure guard.
                let refreshed = acquireFocusSession(processIdentifier: targetPid)
                focusSession = refreshed.session
                secureAssessment = Self.assessSecureField(refreshed.details)
                if secureAssessment == .blocked {
                    restoreClipboardIfUnchanged(saved, expectedChangeCount: stagedClipboardChangeCount)
                    Logger.injection.info("Blocked: focused element is a secure text field")
                    return .blockedSecureField
                }
            }
            guard isInFront(app) else {
                let injectionMs = Int((CFAbsoluteTimeGetCurrent() - injectionStart) * 1000)
                clipboard.setString(text)
                lastInjectionTelemetry = InjectionTelemetry(
                    appActivationMs: activationMs + returnWaitMs,
                    clipboardRestoreDelayMs: 0,
                    totalInjectionMs: injectionMs,
                    targetBundleID: targetBundleID,
                    method: .failed,
                    pasteAttempts: 0
                )
                Logger.injection.error(
                    "Target app did not become active. Transcript left on clipboard"
                )
                return .failedAllMethods
            }
        }

        // Step 5: Snapshot the focused element's text so verification can
        // detect "nothing changed" after the synthetic paste.
        let activationStepMs = stepMs()
        let readSnapshot: () -> AXInspection<FocusedTextSnapshot> = { [inspector] in
            focusSession?.readTextSnapshot() ?? inspector.focusedElementTextSnapshot(processIdentifier: targetPid)
        }
        let preSnapshot = readSnapshot()
        let snapshotMs = stepMs()

        // Step 6: Paste + event-driven AXObserver verification, with one
        // activation+paste retry.
        var restoreDelayMs = 0
        var pasteWaitMs = 0
        var deferredRestoreDelayMs = 0
        var verdict: PasteVerificationOutcome = .failed
        var confirmedSnapshot: FocusedTextSnapshot?
        var pasteAttempts = 0
        var method: InjectionMethod = .paste
        var settleMs = 0

        for attempt in 1...2 {
            if attempt == 2 {
                // Retry: re-activate in case the first paste raced focus transfer.
                Logger.injection.warning("Paste verification failed; retrying activation + paste")
                activationMs += await activateTargetAppIfNeeded(
                    appToActivate,
                    timeoutMs: timingProfile.activationTimeoutMs
                )
                let refreshed = acquireFocusSession(processIdentifier: targetPid)
                focusSession = refreshed.session
                secureAssessment = Self.assessSecureField(refreshed.details)
                if secureAssessment == .blocked {
                    restoreClipboardIfUnchanged(saved, expectedChangeCount: stagedClipboardChangeCount)
                    Logger.injection.info("Blocked: focused element is a secure text field")
                    return .blockedSecureField
                }
            }

            // Brief stabilization delay after activation so the window server
            // finishes transferring keyboard focus before the CGEvent arrives.
            // Skip when the target app was already in front on attempt 1 (no
            // focus transfer occurred).
            if unverifiedPolicy == .guardedRestoreAfterUnverifiedSuccess {
                if !wasInFront || attempt == 2 {
                    try? await Task.sleep(nanoseconds: 120_000_000) // 120ms
                }
            } else if !wasInFront || attempt == 2 {
                // Only when focus moved. Activating an app already in front
                // often takes 1-4 ms, which added this pause to about half of
                // all pastes, with no focus to transfer.
                try? await Task.sleep(nanoseconds: 30_000_000) // 30ms
            }
            if attempt == 1 { settleMs = stepMs() }

            // Attach AXObserver BEFORE Cmd+V so the instant the target app
            // mutates its text field or selection we wake without waiting on a
            // polling interval. Skip when AX couldn't read any text attribute
            // (`.axError` or both value/selectedText nil) to avoid wasted IPCs.
            let changeSignal = PasteChangeSignal()
            let canObserveField: Bool = {
                if case .value(let snap) = preSnapshot {
                    return snap.value != nil || snap.selectedText != nil
                }
                return false
            }()
            let observation = canObserveField ? focusSession?.observeChanges {
                changeSignal.signal()
            } : nil
            defer { observation?.invalidate() }

            await keyPoster.postPasteChordAsync()
            pasteAttempts += 1

            let canDeferRestore = deferInconclusiveRestore && saved != nil
            if unverifiedPolicy == .guardedRestoreAfterUnverifiedSuccess {
                // The clipboard goes back as soon as the text shows up in the
                // field, or after Codex's budget. Codex is never pasted twice:
                // it can commit a paste later than Accessibility shows it, so
                // one that hasn't shown up yet still counts as sent.
                restoreDelayMs += Self.codexPasteBudgetMs
                let delivery = await awaitPasteDelivery(
                    expectedText: text,
                    pre: preSnapshot,
                    readSnapshot: readSnapshot,
                    changeSignal: changeSignal,
                    budgetMs: Self.codexPasteBudgetMs,
                    emptyObservationBudgetMs: Self.codexEmptyFieldObservationBudgetMs,
                    verifiesAfterBudget: false,
                    hasSavedClipboard: saved != nil,
                    canDeferInconclusiveRestore: canDeferRestore
                )
                pasteWaitMs += delivery.waitedMs
                deferredRestoreDelayMs = delivery.deferredRestoreDelayMs
                confirmedSnapshot = delivery.confirmedSnapshot
                verdict = delivery.outcome == .confirmed ? .confirmed : .inconclusive
                break
            }

            // Wait for the paste to be delivered before verifying/restoring.
            let delay = resolvedRestoreDelayMs(
                for: timingProfile,
                activationMs: activationMs,
                activationSucceeded: appToActivate.map(isInFront) ?? true
            )
            restoreDelayMs += delay
            let delivery = await awaitPasteDelivery(
                expectedText: text,
                pre: preSnapshot,
                readSnapshot: readSnapshot,
                changeSignal: changeSignal,
                budgetMs: delay,
                emptyObservationBudgetMs: Self.emptyFieldObservationBudgetMs,
                hasSavedClipboard: saved != nil,
                canDeferInconclusiveRestore: canDeferRestore
            )
            pasteWaitMs += delivery.waitedMs
            deferredRestoreDelayMs = delivery.deferredRestoreDelayMs
            confirmedSnapshot = delivery.confirmedSnapshot
            verdict = delivery.outcome
            if verdict != .failed { break }
        }

        // Step 7: Fallbacks — AX insertion, then typed unicode keystrokes.
        if verdict == .failed {
            Logger.injection.warning("Paste retry failed verification; attempting AX insertion")
            let inserted = focusSession?.insertText(text) ?? inspector.insertTextAtFocus(text, processIdentifier: targetPid)
            if inserted {
                let verification = await verifyInjection(expectedText: text, pre: preSnapshot, readSnapshot: readSnapshot)
                verdict = verification.outcome
                confirmedSnapshot = verification.confirmedSnapshot
                if verdict != .failed {
                    method = .axInsert
                }
            }
        }

        if verdict == .failed {
            Logger.injection.warning("AX insertion failed; attempting typed keystrokes")
            keyPoster.postTypedText(text)
            try? await Task.sleep(nanoseconds: 60_000_000) // 60ms for events to land
            let verification = await verifyInjection(expectedText: text, pre: preSnapshot, readSnapshot: readSnapshot)
            verdict = verification.outcome
            confirmedSnapshot = verification.confirmedSnapshot
            if verdict != .failed {
                method = .typed
            }
        }

        let activationSucceeded = appToActivate.map(isInFront) ?? true
        updateAdaptiveTiming(
            for: appKey,
            activationMs: activationMs,
            restoreDelayMs: max(restoreDelayMs, 30),
            activationSucceeded: activationSucceeded
        )

        let confirmedFieldRead: FocusedFieldRead? = {
            guard verdict == .confirmed,
                  secureAssessment == .allowedInspectedNormal,
                  let elementID = focusSession?.elementID,
                  let snapshot = confirmedSnapshot,
                  let fieldText = snapshot.value else { return nil }
            return FocusedFieldRead(
                elementID: elementID,
                isSecure: false,
                text: fieldText,
                caretUTF16: snapshot.selectedRange.map { $0.location + $0.length }
            )
        }()

        let injectionMs = Int((CFAbsoluteTimeGetCurrent() - injectionStart) * 1000)
        // Numbers only, kept by the system log (notice level), for measuring
        // where a paste's time goes: `log show --predicate 'subsystem ==
        // "com.orttaai.app" AND category == "injection"'`.
        Logger.injection.notice(
            "Paste into \(targetBundleID ?? "?", privacy: .public): password check \(secureCheckMs) ms, clipboard save \(clipboardSaveMs) ms, activation \(activationStepMs) ms (\(wasInFront ? "already in front" : "brought to front", privacy: .public)), snapshot \(snapshotMs) ms, settle \(settleMs) ms, paste to confirmation \(pasteWaitMs) ms (\(String(describing: verdict), privacy: .public)), deferred restore \(deferredRestoreDelayMs) ms, total \(injectionMs) ms"
        )

        if verdict == .failed {
            // Honest failure: keep the transcript on the clipboard (do NOT
            // restore the old pasteboard) so the user can paste manually.
            clipboard.setString(text)
            lastInjectionTelemetry = InjectionTelemetry(
                appActivationMs: activationMs + returnWaitMs,
                clipboardRestoreDelayMs: pasteWaitMs,
                totalInjectionMs: injectionMs,
                targetBundleID: appToActivate?.bundleIdentifier,
                method: .failed,
                pasteAttempts: pasteAttempts
            )
            Logger.injection.error(
                "All injection methods failed for \(appToActivate?.bundleIdentifier ?? "?", privacy: .public). Transcript left on clipboard"
            )
            return .failedAllMethods
        }

        if verdict == .inconclusive, unverifiedPolicy == .guardedRestoreAfterUnverifiedSuccess {
            // The text didn't show up in Codex's field within its budget, but
            // Codex has read the clipboard by then, so the single paste counts
            // as sent. Restore the prior clipboard only if no app or nearby
            // device replaced it in the meantime.
            let savedBytes = saved?.reduce(0) { $0 + $1.totalByteCount } ?? 0
            let isLargeClipboard = savedBytes > Self.asyncClipboardRestoreByteThreshold
            if deferredRestoreDelayMs > 0 || isLargeClipboard {
                scheduleClipboardRestore(
                    saved,
                    expectedChangeCount: stagedClipboardChangeCount,
                    delayMs: deferredRestoreDelayMs,
                    offloadLargeWrite: isLargeClipboard
                )
            } else {
                let clipboardRestored = restoreClipboardIfUnchanged(
                    saved,
                    expectedChangeCount: stagedClipboardChangeCount
                )
                if clipboardRestored {
                    Logger.injection.info(
                        "Codex paste sent but not seen in the field within \(Self.codexPasteBudgetMs) ms. Prior clipboard restored"
                    )
                }
            }
            lastInjectionTelemetry = InjectionTelemetry(
                appActivationMs: activationMs + returnWaitMs,
                clipboardRestoreDelayMs: pasteWaitMs,
                totalInjectionMs: injectionMs,
                targetBundleID: targetBundleID,
                method: .unverifiedPaste,
                pasteAttempts: pasteAttempts
            )
            return .success(method: .unverifiedPaste)
        }

        // Step 8: Restore pasteboard after a verified/assumed-good injection.
        let savedBytes = saved?.reduce(0) { $0 + $1.totalByteCount } ?? 0
        let isLargeClipboard = savedBytes > Self.asyncClipboardRestoreByteThreshold
        if deferredRestoreDelayMs > 0 || isLargeClipboard {
            scheduleClipboardRestore(
                saved,
                expectedChangeCount: stagedClipboardChangeCount,
                delayMs: deferredRestoreDelayMs,
                offloadLargeWrite: isLargeClipboard
            )
        } else {
            restoreClipboardIfUnchanged(
                saved,
                expectedChangeCount: stagedClipboardChangeCount
            )
        }

        lastInjectionTelemetry = InjectionTelemetry(
            appActivationMs: activationMs + returnWaitMs,
            clipboardRestoreDelayMs: pasteWaitMs,
            totalInjectionMs: injectionMs,
            targetBundleID: targetBundleID,
            method: method,
            pasteAttempts: pasteAttempts,
            confirmedFieldRead: confirmedFieldRead
        )

        Logger.injection.info(
            "Text injected via \(method.rawValue, privacy: .public): \(text.prefix(50))... [activation=\(activationMs)ms, restoreDelay=\(restoreDelayMs)ms, total=\(injectionMs)ms, verification=\(String(describing: verdict), privacy: .public)]"
        )
        return .success(method: method)
    }

    private func acquireFocusSession(
        processIdentifier: pid_t?
    ) -> (session: (any FocusedElementSession)?, details: AXInspection<FocusedElementDetails>) {
        switch inspector.beginFocusedElementSession(processIdentifier: processIdentifier) {
        case .session(let session):
            return (session, session.details)
        case .unavailable:
            return (nil, .axError)
        case .unsupported:
            return (nil, inspector.focusedElementDetails(processIdentifier: processIdentifier))
        }
    }

    private func scheduleClipboardRestore(
        _ saved: [ClipboardManager.SavedItem]?,
        expectedChangeCount: Int,
        delayMs: Int,
        offloadLargeWrite: Bool = false
    ) {
        guard let saved else { return }
        let restoreID = UUID()
        pendingClipboardRestoreID = restoreID
        pendingClipboardRestore = Task { @MainActor [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            guard let self else { return }
            if offloadLargeWrite {
                let restored = await self.clipboard.restoreInBackgroundIfUnchanged(
                    saved,
                    expectedChangeCount: expectedChangeCount
                )
                if !restored {
                    Logger.injection.info(
                        "Clipboard changed after transcript staging; preserving newer contents"
                    )
                }
            } else {
                self.restoreClipboardIfUnchanged(saved, expectedChangeCount: expectedChangeCount)
            }
            if self.pendingClipboardRestoreID == restoreID {
                self.pendingClipboardRestore = nil
            }
        }
    }

    /// Restores the clipboard only while the transcript staged by this
    /// injection is still the newest pasteboard write. This prevents a copy
    /// from another Mac app or Universal Clipboard from being overwritten by
    /// a delayed restore. With nothing saved, the transcript stays.
    @discardableResult
    private func restoreClipboardIfUnchanged(
        _ saved: [ClipboardManager.SavedItem]?,
        expectedChangeCount: Int
    ) -> Bool {
        guard let saved else { return false }
        guard clipboard.changeCount == expectedChangeCount else {
            Logger.injection.info(
                "Clipboard changed after transcript staging; preserving newer contents"
            )
            return false
        }
        clipboard.restore(saved)
        return true
    }

    // MARK: - Verification

    private struct PasteDeliveryResult {
        let outcome: PasteVerificationOutcome
        let waitedMs: Int
        let confirmedSnapshot: FocusedTextSnapshot?
        let deferredRestoreDelayMs: Int
    }

    /// Waits up to `budgetMs` for the paste to land, waking immediately when
    /// `changeSignal` fires from AXObserver instead of waiting out a poll tick.
    /// When the element can't be verified (`.inconclusive`) and deferred
    /// restore is enabled, returns immediately so the caller hands control back
    /// while clipboard restore finishes cleanly after `remaining` ms.
    private func awaitPasteDelivery(
        expectedText: String,
        pre: AXInspection<FocusedTextSnapshot>,
        readSnapshot: () -> AXInspection<FocusedTextSnapshot>,
        changeSignal: PasteChangeSignal,
        budgetMs: Int,
        emptyObservationBudgetMs: Int = TextInjectionService.emptyFieldObservationBudgetMs,
        verifiesAfterBudget: Bool = true,
        hasSavedClipboard: Bool = true,
        canDeferInconclusiveRestore: Bool = false
    ) async -> PasteDeliveryResult {
        let start = CFAbsoluteTimeGetCurrent()
        func elapsedMs() -> Int { Int((CFAbsoluteTimeGetCurrent() - start) * 1000) }
        func sleep(_ ms: Int) async {
            guard ms > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
        }

        await changeSignal.wait(upToMs: min(budgetMs, Self.pasteDeliveryFirstCheckMs))
        var previousReadStartedAt: CFAbsoluteTime = 0
        let emptyGraceCapMs = min(budgetMs, emptyObservationBudgetMs)

        while true {
            let readStartedAt = CFAbsoluteTimeGetCurrent()
            let post = readSnapshot()
            let outcome = Self.evaluatePasteVerification(pre: pre, post: post, expectedText: expectedText)
            let elapsed = elapsedMs()
            let remaining = budgetMs - elapsed

            let sincePreviousRead = readStartedAt - previousReadStartedAt
            previousReadStartedAt = readStartedAt

            switch outcome {
            case .confirmed:
                let snapshot: FocusedTextSnapshot? = if case .value(let value) = post { value } else { nil }
                return PasteDeliveryResult(
                    outcome: .confirmed,
                    waitedMs: elapsed,
                    confirmedSnapshot: snapshot,
                    deferredRestoreDelayMs: 0
                )
            case .inconclusive:
                // An empty string (`value == ""`) may be an empty Electron/native
                // text field whose paste hasn't rendered yet, OR a terminal
                // (Ghostty/cmux) that always reports `""`. Give AXObserver up to
                // `emptyGraceCapMs` to catch real pastes before concluding it's
                // inconclusive (never retrying so terminals never double-paste).
                let isEmptyStringValue: Bool = {
                    if case .value(let snap) = post, snap.value == "" {
                        return true
                    }
                    return false
                }()
                let emptyGraceRemaining = emptyGraceCapMs - elapsed
                if isEmptyStringValue, emptyGraceRemaining > 0 {
                    if sincePreviousRead < 0.0015 {
                        await sleep(min(emptyGraceRemaining, 2))
                    } else {
                        await changeSignal.wait(upToMs: min(emptyGraceRemaining, Self.pasteDeliveryPollMs))
                    }
                    continue
                }

                if !hasSavedClipboard {
                    // Nothing to restore, so waiting out the remaining budget does nothing.
                    return PasteDeliveryResult(
                        outcome: .inconclusive,
                        waitedMs: elapsed,
                        confirmedSnapshot: nil,
                        deferredRestoreDelayMs: 0
                    )
                }
                if canDeferInconclusiveRestore {
                    return PasteDeliveryResult(
                        outcome: .inconclusive,
                        waitedMs: elapsed,
                        confirmedSnapshot: nil,
                        deferredRestoreDelayMs: max(0, remaining)
                    )
                }
                await sleep(remaining)
                return PasteDeliveryResult(
                    outcome: .inconclusive,
                    waitedMs: elapsedMs(),
                    confirmedSnapshot: nil,
                    deferredRestoreDelayMs: 0
                )
            case .failed:
                guard remaining > 0 else {
                    guard verifiesAfterBudget else {
                        return PasteDeliveryResult(
                            outcome: .failed,
                            waitedMs: elapsed,
                            confirmedSnapshot: nil,
                            deferredRestoreDelayMs: 0
                        )
                    }
                    let finalCheck = await verifyInjection(
                        expectedText: expectedText,
                        pre: pre,
                        readSnapshot: readSnapshot
                    )
                    return PasteDeliveryResult(
                        outcome: finalCheck.outcome,
                        waitedMs: elapsedMs(),
                        confirmedSnapshot: finalCheck.confirmedSnapshot,
                        deferredRestoreDelayMs: 0
                    )
                }
                if sincePreviousRead < 0.0015 {
                    // Guard against chatty AX notification bursts spinning IPC.
                    await sleep(min(remaining, 2))
                } else {
                    await changeSignal.wait(upToMs: min(remaining, Self.pasteDeliveryPollMs))
                }
            }
        }
    }

    /// One cheap AX read on the happy path; a few short polls only when the
    /// first read says the text has not landed yet.
    private func verifyInjection(
        expectedText: String,
        pre: AXInspection<FocusedTextSnapshot>,
        readSnapshot: () -> AXInspection<FocusedTextSnapshot>
    ) async -> (outcome: PasteVerificationOutcome, confirmedSnapshot: FocusedTextSnapshot?) {
        var polls = 0
        while true {
            let post = readSnapshot()
            let outcome = Self.evaluatePasteVerification(pre: pre, post: post, expectedText: expectedText)
            if outcome != .failed || polls >= Self.verificationRetryPolls {
                let snapshot: FocusedTextSnapshot? = if outcome == .confirmed, case .value(let value) = post { value } else { nil }
                return (outcome, snapshot)
            }
            polls += 1
            try? await Task.sleep(nanoseconds: Self.verificationPollIntervalNs)
        }
    }

    // MARK: - Activation & adaptive timing

    private func activateTargetAppIfNeeded(
        _ app: NSRunningApplication?,
        timeoutMs: Int
    ) async -> Int {
        guard let app, app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return 0
        }
        if isInFront(app) {
            return 0
        }

        let start = CFAbsoluteTimeGetCurrent()
        requestFront(app)
        if isInFront(app) {
            return Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        }

        let pollIntervalNs: UInt64 = 10_000_000 // 10ms
        let timeoutNs = UInt64(max(0, timeoutMs)) * 1_000_000
        var elapsedNs: UInt64 = 0

        while elapsedNs < timeoutNs, !isInFront(app) {
            try? await Task.sleep(nanoseconds: pollIntervalNs)
            elapsedNs += pollIntervalNs
        }

        return Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
    }

    /// Waits up to `returnTimeoutMs` for `app` to come back to the front,
    /// and returns how long it waited.
    private func waitForReturn(of app: NSRunningApplication) async -> Int {
        let start = CFAbsoluteTimeGetCurrent()
        func waitedMs() -> Int { Int((CFAbsoluteTimeGetCurrent() - start) * 1000) }
        let bundleID = app.bundleIdentifier ?? "?"
        Logger.injection.notice("\(bundleID, privacy: .public) isn't in front; waiting for it to come back")
        while !isInFront(app), !app.isTerminated, waitedMs() < returnTimeoutMs {
            try? await Task.sleep(nanoseconds: UInt64(Self.targetReturnPollMs) * 1_000_000)
        }
        let waited = waitedMs()
        let cameBack = isInFront(app)
        Logger.injection.notice(
            "\(bundleID, privacy: .public) \(cameBack ? "came back" : "didn't come back", privacy: .public) after \(waited) ms"
        )
        return waited
    }

    private func adaptiveKey(for app: NSRunningApplication?) -> String {
        guard let bundleID = app?.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else {
            return "std:__default__"
        }
        return "std:\(bundleID)"
    }

    private func adaptiveTiming(for appKey: String, textLength: Int) -> AdaptiveInjectionTiming {
        let baseline = AdaptiveInjectionTiming.default
        let current = adaptiveTimingByApp[appKey] ?? baseline
        let textComplexityBoost = min(35, Int(Double(max(textLength, 1)).squareRoot() * 2.3))
        let timeout = clamp(
            current.activationTimeoutMs + textComplexityBoost / 3,
            min: 55,
            max: 450
        )
        let restore = clamp(
            current.restoreDelayMs + textComplexityBoost,
            min: 30,
            max: 240
        )
        return AdaptiveInjectionTiming(activationTimeoutMs: timeout, restoreDelayMs: restore)
    }

    private func resolvedRestoreDelayMs(
        for timing: AdaptiveInjectionTiming,
        activationMs: Int,
        activationSucceeded: Bool
    ) -> Int {
        var delay = timing.restoreDelayMs
        if activationMs > 140 {
            delay += 18
        }
        if !activationSucceeded {
            delay = max(delay, 130)
        }
        return clamp(delay, min: 30, max: 260)
    }

    private func updateAdaptiveTiming(
        for appKey: String,
        activationMs: Int,
        restoreDelayMs: Int,
        activationSucceeded: Bool
    ) {
        let baseline = AdaptiveInjectionTiming.default
        let current = adaptiveTimingByApp[appKey] ?? baseline
        let activationTarget = clamp(
            activationMs + (activationSucceeded ? 28 : 110),
            min: 60,
            max: 460
        )
        let restoreTarget = clamp(
            activationSucceeded ? max(30, restoreDelayMs - 10) : restoreDelayMs + 22,
            min: 30,
            max: 260
        )

        let updated = AdaptiveInjectionTiming(
            activationTimeoutMs: ewma(current.activationTimeoutMs, activationTarget, alpha: 0.25),
            restoreDelayMs: ewma(current.restoreDelayMs, restoreTarget, alpha: 0.22)
        )
        adaptiveTimingByApp[appKey] = updated
    }

    private func ewma(_ current: Int, _ target: Int, alpha: Double) -> Int {
        Int((Double(current) * (1 - alpha) + Double(target) * alpha).rounded())
    }

    private func clamp(_ value: Int, min minValue: Int, max maxValue: Int) -> Int {
        Swift.max(minValue, Swift.min(maxValue, value))
    }
}

private struct AdaptiveInjectionTiming {
    var activationTimeoutMs: Int
    var restoreDelayMs: Int

    static let `default` = AdaptiveInjectionTiming(
        activationTimeoutMs: 140,
        restoreDelayMs: 90
    )
}

/// Thread-safe one-shot signal bridging an AXObserver callback to async/await
/// with a bounded fallback timeout so paste confirmation wakes immediately when
/// the target app mutates its field.
private final class PasteChangeSignal: @unchecked Sendable {
    private struct State {
        var pending = false
        var nextWaitID: UInt64 = 0
        var waiterID: UInt64 = 0
        var waiter: CheckedContinuation<Void, Never>?
        var timerTask: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let (waiter, timer): (CheckedContinuation<Void, Never>?, Task<Void, Never>?) = state.withLock { s in
            if let existing = s.waiter {
                let t = s.timerTask
                s.waiter = nil
                s.timerTask = nil
                s.pending = false
                return (existing, t)
            }
            s.pending = true
            return (nil, nil)
        }
        timer?.cancel()
        waiter?.resume()
    }

    func wait(upToMs timeoutMs: Int) async {
        guard timeoutMs > 0 else { return }
        let alreadySignaled = state.withLock { s -> Bool in
            if s.pending {
                s.pending = false
                return true
            }
            return false
        }
        if alreadySignaled { return }

        await withCheckedContinuation { continuation in
            let installedID: UInt64? = state.withLock { s in
                if s.pending {
                    s.pending = false
                    return nil
                }
                s.nextWaitID &+= 1
                let id = s.nextWaitID
                s.waiterID = id
                s.waiter = continuation
                return id
            }
            guard let waitID = installedID else {
                continuation.resume()
                return
            }
            let timer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
                guard !Task.isCancelled, let self else { return }
                let timedOutWaiter: CheckedContinuation<Void, Never>? = self.state.withLock { s in
                    guard s.waiterID == waitID, let existing = s.waiter else { return nil }
                    s.waiter = nil
                    s.timerTask = nil
                    return existing
                }
                timedOutWaiter?.resume()
            }
            let shouldCancel = state.withLock { s -> Bool in
                guard s.waiterID == waitID, s.waiter != nil else { return true }
                s.timerTask = timer
                return false
            }
            if shouldCancel {
                timer.cancel()
            }
        }
    }
}
