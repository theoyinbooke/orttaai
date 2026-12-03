// TextInjectionServiceTests.swift
// OrttaaiTests

import XCTest
@testable import Orttaai

// MARK: - Mocks

/// Scripted AX inspector so tests drive TextInjectionService's real
/// secure-field and verification decision logic without live AX calls.
final class MockAccessibilityInspector: AccessibilityInspecting {
    var detailsResult: AXInspection<FocusedElementDetails> = .axError

    /// Simulated focused-element text; snapshot reads reflect this.
    var simulatedFieldValue: String?
    var simulatedSelectedText: String?
    /// Simulated kAXSelectedTextRangeAttribute (caret when length == 0).
    var simulatedSelectedRange: FocusedTextRange?
    /// When true, snapshot reads report an AX API failure (what a timed-out
    /// read on a hung target maps to).
    var snapshotErrors = false
    /// When true, snapshot reads succeed until the paste chord is posted, then
    /// fail (the target hangs after the paste lands).
    var snapshotErrorsAfterPaste = false
    var pasteChordPosted = false
    /// When true, the element exposes no value/selectedText attributes.
    var fieldExposesNoText = false

    var insertResult = false
    /// Runs when insertTextAtFocus is called (simulate the insert landing).
    var onInsert: ((String) -> Void)?

    private(set) var insertedTexts: [String] = []
    private(set) var snapshotReadCount = 0

    func focusedElementDetails(processIdentifier: pid_t?) -> AXInspection<FocusedElementDetails> {
        detailsResult
    }

    func focusedElementTextSnapshot(processIdentifier: pid_t?) -> AXInspection<FocusedTextSnapshot> {
        snapshotReadCount += 1
        if snapshotErrors || (snapshotErrorsAfterPaste && pasteChordPosted) {
            return .axError
        }
        if fieldExposesNoText {
            return .value(FocusedTextSnapshot(value: nil, selectedText: nil))
        }
        return .value(FocusedTextSnapshot(
            value: simulatedFieldValue,
            selectedText: simulatedSelectedText,
            selectedRange: simulatedSelectedRange
        ))
    }

    func insertTextAtFocus(_ text: String, processIdentifier: pid_t?) -> Bool {
        insertedTexts.append(text)
        if insertResult {
            onInsert?(text)
        }
        return insertResult
    }

    /// Whether the app accepts a new selection, and whether it then shows it.
    var selectRangeResult = true
    var selectionTakesEffect = true
    private(set) var selectedRanges: [FocusedTextRange] = []

    func selectTextRange(_ range: FocusedTextRange, processIdentifier: pid_t?) -> Bool {
        selectedRanges.append(range)
        guard selectRangeResult else { return false }
        if selectionTakesEffect, let value = simulatedFieldValue {
            simulatedSelectedRange = range
            simulatedSelectedText = (value as NSString).substring(
                with: NSRange(location: range.location, length: range.length)
            )
        }
        return true
    }
}

final class MockKeyEventPoster: KeyEventPosting {
    private(set) var pasteChordCount = 0
    private(set) var copyChordCount = 0
    private(set) var typedTexts: [String] = []
    private(set) var backspaceCounts: [Int] = []
    var onBackspaces: ((Int) -> Void)?
    /// Runs on each paste chord with the 1-based attempt number.
    var onPasteChord: ((Int) -> Void)?
    /// Runs on each copy chord with the 1-based attempt number.
    var onCopyChord: ((Int) -> Void)?
    var onTypedText: ((String) -> Void)?

    func postPasteChord() {
        pasteChordCount += 1
        onPasteChord?(pasteChordCount)
    }

    func postCopyChord() {
        copyChordCount += 1
        onCopyChord?(copyChordCount)
    }

    func postTypedText(_ text: String) {
        typedTexts.append(text)
        onTypedText?(text)
    }

    func postBackspaces(count: Int) {
        backspaceCounts.append(count)
        onBackspaces?(count)
    }
}

final class MockClipboard: ClipboardManaging {
    var savedItemsToReturn: [ClipboardManager.SavedItem] = []
    private(set) var saveCount = 0
    private(set) var restoreCount = 0
    private(set) var setStrings: [String] = []
    /// Simulated plain-string contents and change counter (bumped by
    /// setString and by tests simulating an app's Cmd+C landing).
    var stringToReturn: String?
    var restoredStringToReturn: String?
    var changeCount: Int = 0
    /// Simulates a code editor's whole-line copy with nothing selected.
    var copyIsFromEmptySelection = false

    func copiedFromEmptySelection() -> Bool { copyIsFromEmptySelection }
    /// Saving gives up, as when the clipboard holds an item copied on an
    /// iPhone that doesn't answer.
    var saveGivesUp = false

    func save(giveUpAfterMs: Int) async -> [ClipboardManager.SavedItem]? {
        saveCount += 1
        return saveGivesUp ? nil : savedItemsToReturn
    }

    func restore(_ savedItems: [ClipboardManager.SavedItem]) {
        restoreCount += 1
        stringToReturn = restoredStringToReturn
        changeCount += 1
    }

    func setString(_ string: String) {
        setStrings.append(string)
        stringToReturn = string
        changeCount += 1
    }

    func getString() -> String? {
        stringToReturn
    }
}

// MARK: - Fixtures

private func normalDetails() -> AXInspection<FocusedElementDetails> {
    .value(FocusedElementDetails(role: "AXTextField", subrole: nil, roleDescription: "text field"))
}

private func secureDetails() -> AXInspection<FocusedElementDetails> {
    .value(FocusedElementDetails(role: "AXTextField", subrole: "AXSecureTextField", roleDescription: "secure text field"))
}

// MARK: - Tests

final class TextInjectionServiceTests: XCTestCase {
    private var inspector: MockAccessibilityInspector!
    private var keyPoster: MockKeyEventPoster!
    private var clipboard: MockClipboard!
    private var service: TextInjectionService!

    override func setUp() {
        super.setUp()
        inspector = MockAccessibilityInspector()
        keyPoster = MockKeyEventPoster()
        clipboard = MockClipboard()
        service = TextInjectionService(
            clipboard: clipboard,
            inspector: inspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .assumeDeliveredAndRestoreClipboard }
        )
    }

    // MARK: Secure-field policy matrix (real decision logic)

    func testSecurePolicyAXErrorFailsOpen() {
        XCTAssertEqual(TextInjectionService.assessSecureField(.axError), .allowedAXError)
    }

    func testSecurePolicySecureSubroleBlocks() {
        let details = FocusedElementDetails(role: "AXTextField", subrole: "AXSecureTextField", roleDescription: nil)
        XCTAssertEqual(TextInjectionService.assessSecureField(.value(details)), .blocked)
    }

    func testSecurePolicySecureSubroleBlocksRegardlessOfRole() {
        // Chromium can expose non-AXTextField roles for web password inputs.
        let details = FocusedElementDetails(role: "AXGroup", subrole: "AXSecureTextField", roleDescription: nil)
        XCTAssertEqual(TextInjectionService.assessSecureField(.value(details)), .blocked)
    }

    func testSecurePolicyPasswordRoleDescriptionBlocks() {
        let details = FocusedElementDetails(role: "AXTextField", subrole: nil, roleDescription: "Password field")
        XCTAssertEqual(TextInjectionService.assessSecureField(.value(details)), .blocked)
    }

    func testSecurePolicySecureRoleDescriptionBlocks() {
        let details = FocusedElementDetails(role: "AXTextField", subrole: nil, roleDescription: "secure text field")
        XCTAssertEqual(TextInjectionService.assessSecureField(.value(details)), .blocked)
    }

    func testSecurePolicyNormalFieldAllows() {
        let details = FocusedElementDetails(role: "AXTextField", subrole: nil, roleDescription: "text field")
        XCTAssertEqual(TextInjectionService.assessSecureField(.value(details)), .allowedInspectedNormal)
    }

    func testSecurePolicyNormalTextAreaAllows() {
        let details = FocusedElementDetails(role: "AXTextArea", subrole: nil, roleDescription: "text entry area")
        XCTAssertEqual(TextInjectionService.assessSecureField(.value(details)), .allowedInspectedNormal)
    }

    func testInjectBlockedOnInspectedSecureField() async {
        inspector.detailsResult = secureDetails()

        let result = await service.inject(text: "hunter2")

        XCTAssertEqual(result, .blockedSecureField)
        XCTAssertTrue(clipboard.setStrings.isEmpty, "Blocked injection must not touch the clipboard")
        XCTAssertEqual(keyPoster.pasteChordCount, 0)
    }

    func testInjectProceedsWhenAXErrorsOnSecureCheck() async {
        // AX API failure => fail open, matching historical behavior.
        inspector.detailsResult = .axError
        inspector.snapshotErrors = true // verification inconclusive => assume success

        let result = await service.inject(text: "Hello world")

        XCTAssertEqual(result, .success(method: .paste))
    }

    // MARK: Paste verification matrix (real decision logic)

    func testVerificationPostAXErrorIsInconclusive() {
        let outcome = TextInjectionService.evaluatePasteVerification(
            pre: .value(FocusedTextSnapshot(value: "", selectedText: nil)),
            post: .axError,
            expectedText: "hello"
        )
        XCTAssertEqual(outcome, .inconclusive)
    }

    func testVerificationNoTextAttributesIsInconclusive() {
        let outcome = TextInjectionService.evaluatePasteVerification(
            pre: .value(FocusedTextSnapshot(value: nil, selectedText: nil)),
            post: .value(FocusedTextSnapshot(value: nil, selectedText: nil)),
            expectedText: "hello"
        )
        XCTAssertEqual(outcome, .inconclusive)
    }

    func testVerificationValueContainingTextConfirms() {
        let outcome = TextInjectionService.evaluatePasteVerification(
            pre: .value(FocusedTextSnapshot(value: "note: ", selectedText: nil)),
            post: .value(FocusedTextSnapshot(value: "note: hello world", selectedText: nil)),
            expectedText: "hello world"
        )
        XCTAssertEqual(outcome, .confirmed)
    }

    func testVerificationEmptyStringExposureIsInconclusive() {
        // Regression (cmux/Ghostty): the terminal's AX element reports "" for
        // value even after the paste lands inside the running TUI. Treating
        // "" as judgeable evidence double-pasted and fired an AX insert that
        // selected the entire terminal screen.
        let outcome = TextInjectionService.evaluatePasteVerification(
            pre: .value(FocusedTextSnapshot(value: "", selectedText: nil)),
            post: .value(FocusedTextSnapshot(value: "", selectedText: "")),
            expectedText: "hello world"
        )
        XCTAssertEqual(outcome, .inconclusive)
    }

    func testVerificationUnchangedValueWithoutTextFails() {
        let outcome = TextInjectionService.evaluatePasteVerification(
            pre: .value(FocusedTextSnapshot(value: "unchanged", selectedText: nil)),
            post: .value(FocusedTextSnapshot(value: "unchanged", selectedText: nil)),
            expectedText: "hello world"
        )
        XCTAssertEqual(outcome, .failed)
    }

    func testVerificationChangedValueWithoutMarkerConfirms() {
        // Apps may transform pasted text; a changed field must not trigger
        // duplicate-inserting fallbacks.
        let outcome = TextInjectionService.evaluatePasteVerification(
            pre: .value(FocusedTextSnapshot(value: "a", selectedText: nil)),
            post: .value(FocusedTextSnapshot(value: "a HELLO WORLD", selectedText: nil)),
            expectedText: "hello world"
        )
        XCTAssertEqual(outcome, .confirmed)
    }

    func testVerificationWithoutPreBaselineIsInconclusive() {
        let outcome = TextInjectionService.evaluatePasteVerification(
            pre: .axError,
            post: .value(FocusedTextSnapshot(value: "something else", selectedText: nil)),
            expectedText: "hello world"
        )
        XCTAssertEqual(outcome, .inconclusive)
    }

    func testVerificationNormalizesLineEndings() {
        let outcome = TextInjectionService.evaluatePasteVerification(
            pre: .value(FocusedTextSnapshot(value: "", selectedText: nil)),
            post: .value(FocusedTextSnapshot(value: "line one\r\nline two", selectedText: nil)),
            expectedText: "line one\nline two"
        )
        XCTAssertEqual(outcome, .confirmed)
    }

    func testVerificationAcceptsTailMarkerForLongTranscripts() {
        let longText = String(repeating: "alpha beta gamma ", count: 20) + "the distinctive ending."
        // Field head-truncated the long paste; only the tail survives.
        let outcome = TextInjectionService.evaluatePasteVerification(
            pre: .value(FocusedTextSnapshot(value: "", selectedText: nil)),
            post: .value(FocusedTextSnapshot(value: "…gamma the distinctive ending.", selectedText: nil)),
            expectedText: longText
        )
        XCTAssertEqual(outcome, .confirmed)
    }

    func testVerificationPreAXErrorWithMarkerAbsentIsInconclusive() {
        // A timed-out baseline read must never be read as "unchanged".
        let outcome = TextInjectionService.evaluatePasteVerification(
            pre: .axError,
            post: .value(FocusedTextSnapshot(value: "draft: ", selectedText: nil)),
            expectedText: "hello world"
        )
        XCTAssertEqual(outcome, .inconclusive)
    }

    func testCodexUnverifiedPasteUsesGuardedRestoreWithoutFailureState() {
        XCTAssertEqual(
            TextInjectionService.unverifiedPastePolicy(targetBundleID: "com.openai.codex"),
            .guardedRestoreAfterUnverifiedSuccess
        )
        XCTAssertEqual(
            TextInjectionService.unverifiedPastePolicy(targetBundleID: "com.apple.TextEdit"),
            .assumeDeliveredAndRestoreClipboard
        )
    }

    func testCodexUnverifiedPasteRestoresClipboardAfterDeliveryWindow() async {
        inspector.detailsResult = normalDetails()
        inspector.fieldExposesNoText = true
        clipboard.restoredStringToReturn = "Previous clipboard"
        let durableService = TextInjectionService(
            clipboard: clipboard,
            inspector: inspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .guardedRestoreAfterUnverifiedSuccess }
        )

        let started = ContinuousClock.now
        let result = await durableService.inject(text: "Hello Codex")
        let elapsed = started.duration(to: .now)

        XCTAssertEqual(result, .success(method: .unverifiedPaste))
        XCTAssertLessThan(elapsed, .milliseconds(100), "Inconclusive Codex paste must return promptly while clipboard restore finishes in background")
        await durableService.flushPendingClipboardRestore()
        XCTAssertEqual(keyPoster.pasteChordCount, 1)
        XCTAssertEqual(clipboard.restoreCount, 1)
        XCTAssertEqual(clipboard.setStrings, ["Hello Codex"])
        XCTAssertEqual(clipboard.stringToReturn, "Previous clipboard")
        XCTAssertEqual(durableService.lastInjectionTelemetry?.method, .unverifiedPaste)
    }

    func testCodexUnverifiedPasteDoesNotOverwriteNewerClipboardContents() async {
        inspector.detailsResult = normalDetails()
        inspector.fieldExposesNoText = true
        keyPoster.onPasteChord = { [clipboard] _ in
            clipboard?.stringToReturn = "Copied on iPhone"
            clipboard?.changeCount += 1
        }
        let durableService = TextInjectionService(
            clipboard: clipboard,
            inspector: inspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .guardedRestoreAfterUnverifiedSuccess }
        )

        let result = await durableService.inject(text: "Hello Codex")
        await durableService.flushPendingClipboardRestore()

        XCTAssertEqual(result, .success(method: .unverifiedPaste))
        XCTAssertEqual(keyPoster.pasteChordCount, 1)
        XCTAssertEqual(clipboard.restoreCount, 0)
        XCTAssertEqual(clipboard.stringToReturn, "Copied on iPhone")
        XCTAssertEqual(clipboard.setStrings, ["Hello Codex"])
    }

    func testCodexClipboardIsRestoredAsSoonAsThePasteShowsUp() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = ""
        keyPoster.onPasteChord = { [inspector] _ in
            inspector?.simulatedFieldValue = "Hello Codex"
        }
        let codexService = TextInjectionService(
            clipboard: clipboard,
            inspector: inspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .guardedRestoreAfterUnverifiedSuccess }
        )

        let result = await codexService.inject(text: "Hello Codex")

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(keyPoster.pasteChordCount, 1)
        XCTAssertEqual(inspector.snapshotReadCount, 2, "baseline, then one read that finds the text")
        XCTAssertEqual(clipboard.restoreCount, 1)
        let waited = codexService.lastInjectionTelemetry?.clipboardRestoreDelayMs ?? .max
        XCTAssertLessThan(waited, TextInjectionService.codexPasteBudgetMs, "restored without waiting out the budget")
    }

    func testCodexPasteNotSeenWithinItsBudgetIsNeverRepeated() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = "draft: " // readable, never shows the paste
        inspector.insertResult = true
        let codexService = TextInjectionService(
            clipboard: clipboard,
            inspector: inspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .guardedRestoreAfterUnverifiedSuccess }
        )

        let result = await codexService.inject(text: "Hello Codex")

        XCTAssertEqual(result, .success(method: .unverifiedPaste))
        XCTAssertEqual(keyPoster.pasteChordCount, 1, "Codex can commit a paste late, so it is never pasted twice")
        XCTAssertTrue(inspector.insertedTexts.isEmpty, "no AX insert on top of a paste that may still land")
        XCTAssertTrue(keyPoster.typedTexts.isEmpty, "no typed copy on top of a paste that may still land")
        XCTAssertEqual(clipboard.restoreCount, 1)
        let waited = codexService.lastInjectionTelemetry?.clipboardRestoreDelayMs ?? 0
        XCTAssertGreaterThanOrEqual(waited, TextInjectionService.codexPasteBudgetMs)
        XCTAssertLessThan(waited, 400, "Codex's budget, not the old fixed 400 ms")
    }

    // MARK: Happy path

    func testInjectSuccessOnFirstPaste() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = ""
        keyPoster.onPasteChord = { [inspector] _ in
            inspector?.simulatedFieldValue = "Hello world"
        }

        let result = await service.inject(text: "Hello world")

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(keyPoster.pasteChordCount, 1, "Verified first paste must not retry")
        XCTAssertTrue(inspector.insertedTexts.isEmpty, "No AX fallback on verified paste")
        XCTAssertTrue(keyPoster.typedTexts.isEmpty, "No typed fallback on verified paste")
        XCTAssertEqual(clipboard.setStrings, ["Hello world"])
        XCTAssertEqual(clipboard.restoreCount, 1, "Clipboard must be restored after success")
        XCTAssertEqual(service.lastInjectionTelemetry?.method, .paste)
        XCTAssertEqual(service.lastInjectionTelemetry?.pasteAttempts, 1)
    }

    func testClipboardIsRestoredAsSoonAsThePasteShowsUpInTheField() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = ""
        keyPoster.onPasteChord = { [inspector] _ in
            inspector?.simulatedFieldValue = "Hello world"
        }

        let result = await service.inject(text: "Hello world")

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(inspector.snapshotReadCount, 2, "baseline, then one read that finds the text")
        XCTAssertEqual(clipboard.restoreCount, 1)
        let waited = service.lastInjectionTelemetry?.clipboardRestoreDelayMs ?? .max
        XCTAssertLessThan(waited, 80, "restored without waiting out the whole budget")
    }

    func testPasteGoesAheadWhenSavingTheClipboardTakesTooLong() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = ""
        clipboard.saveGivesUp = true
        keyPoster.onPasteChord = { [inspector] _ in
            inspector?.simulatedFieldValue = "Hello world"
        }

        let result = await service.inject(text: "Hello world")

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(keyPoster.pasteChordCount, 1)
        XCTAssertEqual(clipboard.restoreCount, 0, "nothing was saved to restore")
        XCTAssertEqual(clipboard.stringToReturn, "Hello world", "the transcript stays on the clipboard")
    }

    func testVerifiedPasteDoesNotOverwriteNewerClipboardContents() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = ""
        keyPoster.onPasteChord = { [inspector, clipboard] _ in
            inspector?.simulatedFieldValue = "Hello world"
            clipboard?.stringToReturn = "Copied on iPhone"
            clipboard?.changeCount += 1
        }

        let result = await service.inject(text: "Hello world")

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(clipboard.restoreCount, 0)
        XCTAssertEqual(clipboard.stringToReturn, "Copied on iPhone")
        XCTAssertEqual(clipboard.setStrings, ["Hello world"])
    }

    func testInjectInconclusiveVerificationCountsAsSuccessWithoutFallbacks() async {
        // Element hides its text from AX (terminals, canvas editors):
        // behave exactly like today's unverified paste, returning immediately
        // while the prior clipboard restores cleanly after the delivery window.
        inspector.detailsResult = normalDetails()
        inspector.fieldExposesNoText = true

        let started = ContinuousClock.now
        let result = await service.inject(text: "Hello world")
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(60), "Inconclusive paste should not block on clipboard restore sleep")
        await service.flushPendingClipboardRestore()

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(keyPoster.pasteChordCount, 1)
        XCTAssertTrue(inspector.insertedTexts.isEmpty)
        XCTAssertTrue(keyPoster.typedTexts.isEmpty)
        XCTAssertEqual(clipboard.restoreCount, 1)
    }

    func testInjectIntoTerminalStyleEmptyValueElementPastesOnceWithoutFallbacks() async {
        // Regression (cmux/Ghostty): element exposes value == "" before and
        // after the paste. Must behave like an unverifiable element: one
        // paste, assumed success, no retry, no AX insert (screen-wide
        // selection side effect), no typed duplicate.
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = ""

        let result = await service.inject(text: "Hello world")
        await service.flushPendingClipboardRestore()

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(keyPoster.pasteChordCount, 1, "Terminal-style elements must not double-paste")
        XCTAssertTrue(inspector.insertedTexts.isEmpty, "AX insert must never fire on unverifiable elements")
        XCTAssertTrue(keyPoster.typedTexts.isEmpty)
        XCTAssertEqual(clipboard.restoreCount, 1)
    }

    // MARK: Hung target (AX reads time out)

    func testInjectPastesOnceWhenEveryVerificationReadTimesOut() async {
        // Unresponsive Electron target: pre and post snapshots both time out.
        // Verification is inconclusive, so one paste, no fallbacks, and the
        // prior clipboard is restored.
        inspector.detailsResult = normalDetails()
        inspector.snapshotErrors = true

        let result = await service.inject(text: "Hello world")
        await service.flushPendingClipboardRestore()

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(keyPoster.pasteChordCount, 1, "A hung target must not trigger a retry paste")
        XCTAssertTrue(inspector.insertedTexts.isEmpty, "A hung target must not trigger an AX insert")
        XCTAssertTrue(keyPoster.typedTexts.isEmpty, "A hung target must not trigger typed keystrokes")
        XCTAssertEqual(inspector.snapshotReadCount, 2, "One bounded read for the baseline, one for verification")
        XCTAssertEqual(clipboard.restoreCount, 1)
        XCTAssertEqual(service.lastInjectionTelemetry?.method, .paste)
    }

    func testInjectDoesNotFallBackWhenTargetHangsAfterPaste() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = "draft: "
        inspector.snapshotErrorsAfterPaste = true
        keyPoster.onPasteChord = { [inspector] _ in
            inspector?.pasteChordPosted = true
        }

        let result = await service.inject(text: "Hello world")
        await service.flushPendingClipboardRestore()

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(keyPoster.pasteChordCount, 1)
        XCTAssertTrue(inspector.insertedTexts.isEmpty)
        XCTAssertTrue(keyPoster.typedTexts.isEmpty)
        XCTAssertEqual(inspector.snapshotReadCount, 2, "The timed-out verification read must not be polled again")
        XCTAssertEqual(clipboard.restoreCount, 1)
    }

    func testInjectStillBlocksSecureFieldWhenSnapshotsWouldTimeOut() async {
        // The secure check is independent of the verification budget.
        inspector.detailsResult = secureDetails()
        inspector.snapshotErrors = true

        let result = await service.inject(text: "hunter2")

        XCTAssertEqual(result, .blockedSecureField)
        XCTAssertEqual(inspector.snapshotReadCount, 0)
        XCTAssertTrue(clipboard.setStrings.isEmpty)
    }

    // MARK: Fallback chain

    func testInjectRetriesPasteOnceWhenFirstPasteDidNotLand() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = "draft: "
        keyPoster.onPasteChord = { [inspector] attempt in
            if attempt == 2 {
                inspector?.simulatedFieldValue = "Hello world"
            }
        }

        let result = await service.inject(text: "Hello world")

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(keyPoster.pasteChordCount, 2)
        XCTAssertTrue(inspector.insertedTexts.isEmpty)
        XCTAssertEqual(service.lastInjectionTelemetry?.pasteAttempts, 2)
        XCTAssertEqual(clipboard.restoreCount, 1)
    }

    func testInjectFallsBackToAXInsertAfterPasteRetryFails() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = "draft: "
        inspector.insertResult = true
        inspector.onInsert = { [inspector] text in
            inspector?.simulatedFieldValue = text
        }

        let result = await service.inject(text: "Hello world")

        XCTAssertEqual(result, .success(method: .axInsert))
        XCTAssertEqual(keyPoster.pasteChordCount, 2, "AX fallback only after paste + retry both fail")
        XCTAssertEqual(inspector.insertedTexts, ["Hello world"])
        XCTAssertTrue(keyPoster.typedTexts.isEmpty, "Typed fallback not reached when AX insert lands")
        XCTAssertEqual(service.lastInjectionTelemetry?.method, .axInsert)
        XCTAssertEqual(clipboard.restoreCount, 1)
    }

    func testInjectFallsBackToTypedKeystrokesAfterAXInsertFails() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = "draft: "
        inspector.insertResult = false
        keyPoster.onTypedText = { [inspector] text in
            inspector?.simulatedFieldValue = text
        }

        let result = await service.inject(text: "Hello world")

        XCTAssertEqual(result, .success(method: .typed))
        XCTAssertEqual(keyPoster.pasteChordCount, 2)
        XCTAssertEqual(inspector.insertedTexts, ["Hello world"], "AX insert attempted before typing")
        XCTAssertEqual(keyPoster.typedTexts, ["Hello world"])
        XCTAssertEqual(service.lastInjectionTelemetry?.method, .typed)
        XCTAssertEqual(clipboard.restoreCount, 1)
    }

    func testInjectReportsHonestFailureWhenAllMethodsFail() async {
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = "stuck" // never changes
        inspector.insertResult = false

        let result = await service.inject(text: "Hello world")

        XCTAssertEqual(result, .failedAllMethods)
        XCTAssertEqual(keyPoster.pasteChordCount, 2)
        XCTAssertEqual(inspector.insertedTexts, ["Hello world"])
        XCTAssertEqual(keyPoster.typedTexts, ["Hello world"])
        XCTAssertEqual(service.lastInjectionTelemetry?.method, .failed)
        XCTAssertEqual(clipboard.restoreCount, 0, "Failure must leave the transcript on the clipboard")
        XCTAssertEqual(clipboard.setStrings.last, "Hello world")
    }

    // MARK: An app that isn't in front

    /// A running app to stand for the target. Whether it's in front is
    /// scripted, so nothing on screen moves.
    private func standInApp() throws -> NSRunningApplication {
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            throw XCTSkip("Needs Finder running")
        }
        return finder
    }

    private func makeService(inFront: @escaping () -> Bool, returnTimeoutMs: Int = 2_000) -> TextInjectionService {
        let service = TextInjectionService(
            clipboard: clipboard,
            inspector: inspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .assumeDeliveredAndRestoreClipboard },
            isInFront: { _ in inFront() },
            requestFront: { _ in },
            returnTimeoutMs: returnTimeoutMs
        )
        return service
    }

    func testPasteWaitsForItsAppToComeBackToTheFront() async throws {
        let app = try standInApp()
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = ""
        keyPoster.onPasteChord = { [inspector] _ in
            inspector?.simulatedFieldValue = "Hello world"
        }
        let back = Date().addingTimeInterval(0.3)
        let service = makeService(inFront: { Date() >= back })

        let result = await service.inject(text: "Hello world", targetApp: app)

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(keyPoster.pasteChordCount, 1)
        XCTAssertGreaterThanOrEqual(service.lastInjectionTelemetry?.appActivationMs ?? 0, 250)
    }

    func testPasteNeverGoesToTheAppInFrontWhenItsAppStaysAway() async throws {
        let app = try standInApp()
        inspector.detailsResult = normalDetails()
        let service = makeService(inFront: { false }, returnTimeoutMs: 200)

        let result = await service.inject(text: "Hello world", targetApp: app)

        XCTAssertEqual(result, .failedAllMethods)
        XCTAssertEqual(keyPoster.pasteChordCount, 0)
        XCTAssertEqual(clipboard.stringToReturn, "Hello world", "Left on the clipboard to paste by hand")
        XCTAssertEqual(service.lastInjectionTelemetry?.method, .failed)
    }

    func testSomethingCopiedWhileWaitingGoesBackAfterThePaste() async throws {
        final class Copy { var made = false }
        let app = try standInApp()
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = ""
        var pasted: String?
        keyPoster.onPasteChord = { [inspector, clipboard] _ in
            pasted = clipboard?.stringToReturn
            inspector?.simulatedFieldValue = "Hello world"
        }
        clipboard.restoredStringToReturn = "Copied while waiting"
        let copy = Copy()
        let back = Date().addingTimeInterval(0.3)
        let service = makeService(inFront: { [clipboard] in
            // Copied once, while the app is away.
            if !copy.made {
                copy.made = true
                clipboard?.stringToReturn = "Copied while waiting"
                clipboard?.changeCount += 1
            }
            return Date() >= back
        })

        let result = await service.inject(text: "Hello world", targetApp: app)

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(pasted, "Hello world", "The transcript, not the newer copy, is pasted")
        XCTAssertEqual(clipboard.saveCount, 2, "The newer copy is saved too")
        XCTAssertEqual(clipboard.stringToReturn, "Copied while waiting", "and put back after the paste")
    }

    func testReplacementIsNotPastedWhenItsSelectionChangedWhileWaiting() async throws {
        let app = try standInApp()
        inspector.detailsResult = normalDetails()
        clipboard.restoredStringToReturn = "Previous clipboard"
        let back = Date().addingTimeInterval(0.3)
        let service = makeService(inFront: { Date() >= back })

        let result = await service.inject(text: "the original", targetApp: app, confirmAfterWaiting: { false })

        XCTAssertEqual(result, .notConfirmed)
        XCTAssertEqual(keyPoster.pasteChordCount, 0, "Pasting would add the edit beside the text it was for")
        XCTAssertEqual(clipboard.stringToReturn, "Previous clipboard", "The clipboard is put back")
    }

    func testReplacementIsPastedWhenItsSelectionIsStillThereAfterWaiting() async throws {
        let app = try standInApp()
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = ""
        keyPoster.onPasteChord = { [inspector] _ in
            inspector?.simulatedFieldValue = "the original"
        }
        let back = Date().addingTimeInterval(0.3)
        let service = makeService(inFront: { Date() >= back })
        var asked = 0

        let result = await service.inject(text: "the original", targetApp: app, confirmAfterWaiting: {
            asked += 1
            return true
        })

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(keyPoster.pasteChordCount, 1)
    }

    func testNothingIsAskedWhenTheAppNeverLeftTheFront() async throws {
        let app = try standInApp()
        inspector.detailsResult = normalDetails()
        inspector.simulatedFieldValue = ""
        keyPoster.onPasteChord = { [inspector] _ in
            inspector?.simulatedFieldValue = "the original"
        }
        let service = makeService(inFront: { true })
        var asked = 0

        let result = await service.inject(text: "the original", targetApp: app, confirmAfterWaiting: {
            asked += 1
            return false
        })

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(asked, 0, "The caller checked just before; only a wait makes that stale")
    }

    func testFieldThatTurnedSecureWhileWaitingIsNotTypedInto() async throws {
        let app = try standInApp()
        inspector.detailsResult = normalDetails()
        clipboard.restoredStringToReturn = "Previous clipboard"
        let back = Date().addingTimeInterval(0.3)
        let service = makeService(inFront: { [inspector] in
            let isBack = Date() >= back
            // Coming back, the person is in a password field.
            if isBack { inspector?.detailsResult = secureDetails() }
            return isBack
        })

        let result = await service.inject(text: "Hello world", targetApp: app)

        XCTAssertEqual(result, .blockedSecureField)
        XCTAssertEqual(keyPoster.pasteChordCount, 0)
        XCTAssertEqual(clipboard.stringToReturn, "Previous clipboard", "The clipboard is put back")
    }

    // MARK: Event-driven AXObserver & single-session optimization

    func testEventDrivenSessionConfirmsImmediatelyAndPopulatesConfirmedFieldRead() async {
        final class MockObservation: CancellableObservation {
            var invalidated = false
            func invalidate() { invalidated = true }
        }
        final class MockSession: FocusedElementSession {
            let details: AXInspection<FocusedElementDetails> = normalDetails()
            let elementID: Int? = 42
            var value: String = "before: "
            var range: FocusedTextRange = FocusedTextRange(location: 8, length: 0)
            var readCount = 0
            var observation: MockObservation?
            var onChangeCallback: (() -> Void)?

            func readTextSnapshot() -> AXInspection<FocusedTextSnapshot> {
                readCount += 1
                return .value(FocusedTextSnapshot(value: value, selectedText: nil, selectedRange: range))
            }

            func observeChanges(_ onChange: @escaping () -> Void) -> (any CancellableObservation)? {
                let token = MockObservation()
                observation = token
                onChangeCallback = onChange
                return token
            }

            func insertText(_ text: String) -> Bool { false }
        }
        final class SessionInspector: AccessibilityInspecting {
            let session = MockSession()
            var detailsCallCount = 0
            var snapshotCallCount = 0
            func beginFocusedElementSession(processIdentifier: pid_t?) -> FocusedElementSessionStart { .session(session) }
            func focusedElementDetails(processIdentifier: pid_t?) -> AXInspection<FocusedElementDetails> {
                detailsCallCount += 1
                return session.details
            }
            func focusedElementTextSnapshot(processIdentifier: pid_t?) -> AXInspection<FocusedTextSnapshot> {
                snapshotCallCount += 1
                return session.readTextSnapshot()
            }
            func insertTextAtFocus(_ text: String, processIdentifier: pid_t?) -> Bool { false }
        }

        let sessionInspector = SessionInspector()
        let sessionService = TextInjectionService(
            clipboard: clipboard,
            inspector: sessionInspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .assumeDeliveredAndRestoreClipboard }
        )
        keyPoster.onPasteChord = { _ in
            sessionInspector.session.value = "before: Instant paste"
            sessionInspector.session.range = FocusedTextRange(location: 21, length: 0)
            sessionInspector.session.onChangeCallback?()
        }

        let started = ContinuousClock.now
        let result = await sessionService.inject(text: "Instant paste")

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(25), "AXObserver signal must confirm without waiting on a polling interval")
        XCTAssertEqual(sessionInspector.detailsCallCount, 0, "Session must avoid redundant focusedElementDetails lookups")
        XCTAssertEqual(sessionInspector.snapshotCallCount, 0, "Session must read snapshots directly on the cached element")
        XCTAssertEqual(sessionInspector.session.readCount, 2, "Baseline + single immediate confirmation read")
        XCTAssertTrue(sessionInspector.session.observation?.invalidated == true, "Observer must be invalidated immediately on completion")
        XCTAssertEqual(sessionService.lastInjectionTelemetry?.confirmedFieldRead?.elementID, 42)
        XCTAssertEqual(sessionService.lastInjectionTelemetry?.confirmedFieldRead?.text, "before: Instant paste")
        XCTAssertEqual(sessionService.lastInjectionTelemetry?.confirmedFieldRead?.caretUTF16, 21)
    }

    func testBackToBackPrepareSnapshotWaitsForDeferredRestoreBeforePrefetching() async {
        final class TrackingClipboard: ClipboardManaging {
            var changeCount = 0
            var events: [String] = []
            var stringToReturn: String?
            func prepareSnapshot() { events.append("prepare") }
            func save(giveUpAfterMs: Int) async -> [ClipboardManager.SavedItem]? {
                events.append("save")
                return [ClipboardManager.SavedItem(types: [.string], dataByType: [.string: Data("orig".utf8)])]
            }
            func restore(_ savedItems: [ClipboardManager.SavedItem]) {
                events.append("restore")
                stringToReturn = "orig"
                changeCount += 1
            }
            func setString(_ string: String) {
                events.append("set:\(string)")
                stringToReturn = string
                changeCount += 1
            }
            func getString() -> String? { stringToReturn }
        }

        let trackingClipboard = TrackingClipboard()
        inspector.detailsResult = normalDetails()
        inspector.fieldExposesNoText = true
        let fastService = TextInjectionService(
            clipboard: trackingClipboard,
            inspector: inspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .assumeDeliveredAndRestoreClipboard }
        )

        let first = await fastService.inject(text: "First")
        XCTAssertEqual(first, .success(method: .paste))
        // User immediately starts a second recording while deferred restore is pending.
        fastService.prepareClipboardSnapshot()
        // Wait for the deferred restore window + chained prepareSnapshot to finish.
        try? await Task.sleep(for: .milliseconds(160))

        let restoreIndex = trackingClipboard.events.firstIndex(of: "restore")
        let prepareIndex = trackingClipboard.events.firstIndex(of: "prepare")
        XCTAssertNotNil(restoreIndex)
        XCTAssertNotNil(prepareIndex)
        if let r = restoreIndex, let p = prepareIndex {
            XCTAssertLessThan(r, p, "Next dictation's prepareSnapshot must run AFTER the previous deferred restore completes")
        }
    }

    func testEmptyTextFieldWaitsForDelayedPasteConfirmationAndPopulatesBaseline() async {
        final class MockObservation: CancellableObservation {
            var invalidated = false
            func invalidate() { invalidated = true }
        }
        final class EmptyFieldSession: FocusedElementSession {
            let details: AXInspection<FocusedElementDetails> = normalDetails()
            let elementID: Int? = 99
            var value: String = ""
            var onChangeCallback: (() -> Void)?
            func readTextSnapshot() -> AXInspection<FocusedTextSnapshot> {
                .value(FocusedTextSnapshot(value: value, selectedText: nil, selectedRange: FocusedTextRange(location: value.utf16.count, length: 0)))
            }
            func observeChanges(_ onChange: @escaping () -> Void) -> (any CancellableObservation)? {
                onChangeCallback = onChange
                return MockObservation()
            }
            func insertText(_ text: String) -> Bool { false }
        }
        final class EmptyFieldInspector: AccessibilityInspecting {
            let session = EmptyFieldSession()
            func beginFocusedElementSession(processIdentifier: pid_t?) -> FocusedElementSessionStart { .session(session) }
            func focusedElementDetails(processIdentifier: pid_t?) -> AXInspection<FocusedElementDetails> { session.details }
            func focusedElementTextSnapshot(processIdentifier: pid_t?) -> AXInspection<FocusedTextSnapshot> { session.readTextSnapshot() }
            func insertTextAtFocus(_ text: String, processIdentifier: pid_t?) -> Bool { false }
        }

        let emptyInspector = EmptyFieldInspector()
        let codexService = TextInjectionService(
            clipboard: clipboard,
            inspector: emptyInspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .guardedRestoreAfterUnverifiedSuccess }
        )
        keyPoster.onPasteChord = { _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(18))
                emptyInspector.session.value = "Delayed empty box paste"
                emptyInspector.session.onChangeCallback?()
            }
        }

        let result = await codexService.inject(text: "Delayed empty box paste")

        XCTAssertEqual(result, .success(method: .paste), "Empty box paste landing at 18 ms must confirm as .paste, not prematurely bail as .unverifiedPaste")
        XCTAssertEqual(codexService.lastInjectionTelemetry?.confirmedFieldRead?.elementID, 99)
        XCTAssertEqual(codexService.lastInjectionTelemetry?.confirmedFieldRead?.text, "Delayed empty box paste")
    }

    func testDelayedPasteDoesNotSpinBusyPollLoopWhenAXReadIsFast() async {
        final class MockObservation: CancellableObservation {
            func invalidate() {}
        }
        final class FastReadSession: FocusedElementSession {
            let details: AXInspection<FocusedElementDetails> = normalDetails()
            let elementID: Int? = 7
            var value: String = "before: "
            var readCount = 0
            var onChangeCallback: (() -> Void)?
            func readTextSnapshot() -> AXInspection<FocusedTextSnapshot> {
                readCount += 1
                return .value(FocusedTextSnapshot(value: value, selectedText: nil))
            }
            func observeChanges(_ onChange: @escaping () -> Void) -> (any CancellableObservation)? {
                onChangeCallback = onChange
                return MockObservation()
            }
            func insertText(_ text: String) -> Bool { false }
        }
        final class FastReadInspector: AccessibilityInspecting {
            let session = FastReadSession()
            func beginFocusedElementSession(processIdentifier: pid_t?) -> FocusedElementSessionStart { .session(session) }
            func focusedElementDetails(processIdentifier: pid_t?) -> AXInspection<FocusedElementDetails> { session.details }
            func focusedElementTextSnapshot(processIdentifier: pid_t?) -> AXInspection<FocusedTextSnapshot> { session.readTextSnapshot() }
            func insertTextAtFocus(_ text: String, processIdentifier: pid_t?) -> Bool { false }
        }

        let fastInspector = FastReadInspector()
        let sessionService = TextInjectionService(
            clipboard: clipboard,
            inspector: fastInspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .assumeDeliveredAndRestoreClipboard }
        )
        keyPoster.onPasteChord = { _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(25))
                fastInspector.session.value = "before: Delayed"
                fastInspector.session.onChangeCallback?()
            }
        }

        let result = await sessionService.inject(text: "Delayed")

        XCTAssertEqual(result, .success(method: .paste))
        // 1 baseline + ~4-5 5ms poll checks + 1 AXObserver-triggered confirmation (NOT 12+ from a 2ms busy-spin)
        XCTAssertLessThanOrEqual(fastInspector.session.readCount, 9, "awaitPasteDelivery must wait on changeSignal/5ms interval, not spin 2ms sleeps")
    }

    func testUnavailableSessionDoesNotRetryFocusedElementDetails() async {
        final class UnavailableSessionInspector: AccessibilityInspecting {
            var sessionCalls = 0
            var detailsCalls = 0
            func beginFocusedElementSession(processIdentifier: pid_t?) -> FocusedElementSessionStart {
                sessionCalls += 1
                return .unavailable
            }
            func focusedElementDetails(processIdentifier: pid_t?) -> AXInspection<FocusedElementDetails> {
                detailsCalls += 1
                return .axError
            }
            func focusedElementTextSnapshot(processIdentifier: pid_t?) -> AXInspection<FocusedTextSnapshot> {
                .axError
            }
            func insertTextAtFocus(_ text: String, processIdentifier: pid_t?) -> Bool { false }
        }

        let unavailableInspector = UnavailableSessionInspector()
        let sessionService = TextInjectionService(
            clipboard: clipboard,
            inspector: unavailableInspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .assumeDeliveredAndRestoreClipboard }
        )

        let result = await sessionService.inject(text: "No double timeout")
        await sessionService.flushPendingClipboardRestore()

        XCTAssertEqual(result, .success(method: .paste))
        XCTAssertEqual(unavailableInspector.sessionCalls, 1)
        XCTAssertEqual(unavailableInspector.detailsCalls, 0, "Unavailable session must not fall back to focusedElementDetails and double the 3s timeout")
    }

    func testActivationFromBackgroundRefreshesFocusSession() async {
        final class RefreshSession: FocusedElementSession {
            let details: AXInspection<FocusedElementDetails> = normalDetails()
            let elementID: Int?
            var value: String = "old"
            init(id: Int) { self.elementID = id }
            func readTextSnapshot() -> AXInspection<FocusedTextSnapshot> {
                .value(FocusedTextSnapshot(value: value, selectedText: nil))
            }
            func observeChanges(_ onChange: @escaping () -> Void) -> (any CancellableObservation)? { nil }
            func insertText(_ text: String) -> Bool { false }
        }
        final class RefreshInspector: AccessibilityInspecting {
            var sessions: [RefreshSession] = []
            func beginFocusedElementSession(processIdentifier: pid_t?) -> FocusedElementSessionStart {
                let s = RefreshSession(id: sessions.count + 1)
                sessions.append(s)
                return .session(s)
            }
            func focusedElementDetails(processIdentifier: pid_t?) -> AXInspection<FocusedElementDetails> { normalDetails() }
            func focusedElementTextSnapshot(processIdentifier: pid_t?) -> AXInspection<FocusedTextSnapshot> { .axError }
            func insertTextAtFocus(_ text: String, processIdentifier: pid_t?) -> Bool { false }
        }

        let refreshInspector = RefreshInspector()
        var front = false
        let app = NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier != Bundle.main.bundleIdentifier && $0.activationPolicy == .regular
        } ?? NSRunningApplication.current
        let activationService = TextInjectionService(
            clipboard: clipboard,
            inspector: refreshInspector,
            keyPoster: keyPoster,
            unverifiedPastePolicy: { _ in .assumeDeliveredAndRestoreClipboard },
            isInFront: { _ in front },
            requestFront: { _ in front = true }
        )
        keyPoster.onPasteChord = { _ in
            refreshInspector.sessions.last?.value = "oldFresh paste"
        }

        // Only runs the activation branch when targetApp != Bundle.main
        if app.bundleIdentifier != Bundle.main.bundleIdentifier {
            let result = await activationService.inject(text: "Fresh paste", targetApp: app)
            XCTAssertEqual(result, .success(method: .paste))
            XCTAssertEqual(refreshInspector.sessions.count, 2, "Must re-acquire focus session after bringing a background app to front")
            XCTAssertEqual(activationService.lastInjectionTelemetry?.confirmedFieldRead?.elementID, 2)
        }
    }
}

// MARK: - AX timeout policy

final class AXTimeoutPolicyTests: XCTestCase {
    /// Records every element that received a messaging timeout.
    private final class TimeoutRecorder {
        private(set) var applied: [(element: AXUIElement, seconds: Float)] = []
        func record(_ element: AXUIElement, _ seconds: Float) {
            applied.append((element, seconds))
        }
    }

    /// Inspector with no live AX: timeouts are recorded, and the focused
    /// element read returns a locally created element (or nil).
    private func makeInspector(
        recorder: TimeoutRecorder,
        focused: AXUIElement?
    ) -> SystemAccessibilityInspector {
        SystemAccessibilityInspector(
            applyTimeout: { recorder.record($0, $1) },
            copyFocusedElement: { _ in focused }
        )
    }

    func testPolicyBudgetsAreNamedConstants() {
        XCTAssertEqual(AXTimeoutPolicy.secureFieldCheckSeconds, 3.0)
        XCTAssertEqual(AXTimeoutPolicy.verificationSeconds, 0.4)
        XCTAssertEqual(AXTimeoutPolicy.secureFieldCheck.seconds, AXTimeoutPolicy.secureFieldCheckSeconds)
        XCTAssertEqual(AXTimeoutPolicy.verification.seconds, AXTimeoutPolicy.verificationSeconds)
    }

    func testSecureFieldBudgetIsLongerThanVerificationBudget() {
        XCTAssertGreaterThan(AXTimeoutPolicy.secureFieldCheck.seconds, AXTimeoutPolicy.verification.seconds)
        XCTAssertGreaterThan(AXTimeoutPolicy.verification.seconds, 0, "0 would mean the system default timeout")
    }

    func testTimeoutAndUnsupportedErrorsIndicateUnresponsiveTarget() {
        XCTAssertTrue(AXTimeoutPolicy.indicatesUnresponsiveTarget(.cannotComplete))
        XCTAssertTrue(AXTimeoutPolicy.indicatesUnresponsiveTarget(.notImplemented))
    }

    func testAbsentAttributeErrorsDoNotIndicateUnresponsiveTarget() {
        XCTAssertFalse(AXTimeoutPolicy.indicatesUnresponsiveTarget(.success))
        XCTAssertFalse(AXTimeoutPolicy.indicatesUnresponsiveTarget(.noValue))
        XCTAssertFalse(AXTimeoutPolicy.indicatesUnresponsiveTarget(.attributeUnsupported))
        XCTAssertFalse(AXTimeoutPolicy.indicatesUnresponsiveTarget(.invalidUIElement))
    }

    func testApplicationElementGetsPolicyTimeout() {
        let recorder = TimeoutRecorder()
        let inspector = makeInspector(recorder: recorder, focused: nil)

        _ = inspector.boundedApplicationElement(processIdentifier: 1, policy: .verification)

        XCTAssertEqual(recorder.applied.map(\.seconds), [AXTimeoutPolicy.verificationSeconds])
    }

    func testFocusedElementAndApplicationElementBothGetPolicyTimeout() {
        let recorder = TimeoutRecorder()
        let focused = AXUIElementCreateApplication(2)
        let inspector = makeInspector(recorder: recorder, focused: focused)

        let element = inspector.focusedElement(processIdentifier: 1, policy: .secureFieldCheck)

        XCTAssertNotNil(element)
        XCTAssertEqual(
            recorder.applied.map(\.seconds),
            [AXTimeoutPolicy.secureFieldCheckSeconds, AXTimeoutPolicy.secureFieldCheckSeconds]
        )
        XCTAssertTrue(CFEqual(recorder.applied[1].element, focused), "The returned element must be bounded too")
    }

    func testMissingFocusedElementYieldsNilAfterBoundingApplicationElement() {
        let recorder = TimeoutRecorder()
        let inspector = makeInspector(recorder: recorder, focused: nil)

        XCTAssertNil(inspector.focusedElement(processIdentifier: 1, policy: .verification))
        XCTAssertEqual(recorder.applied.count, 1)
    }

    func testNoProcessIdentifierTouchesNoElement() {
        let recorder = TimeoutRecorder()
        let inspector = makeInspector(recorder: recorder, focused: nil)

        XCTAssertNil(inspector.focusedElement(processIdentifier: nil, policy: .verification))
        XCTAssertTrue(recorder.applied.isEmpty)
    }

    func testSecureFieldCheckUsesLongBudgetAndSnapshotsUseShortBudget() {
        let recorder = TimeoutRecorder()
        let inspector = makeInspector(recorder: recorder, focused: nil)

        // The focused element read yields nil, so no attribute is ever read:
        // only the application element is created and bounded.
        XCTAssertEqual(inspector.focusedElementDetails(processIdentifier: 1), .axError)
        XCTAssertEqual(recorder.applied.map(\.seconds), [AXTimeoutPolicy.secureFieldCheckSeconds])

        XCTAssertEqual(inspector.focusedElementTextSnapshot(processIdentifier: 1), .axError)
        XCTAssertEqual(
            recorder.applied.map(\.seconds),
            [AXTimeoutPolicy.secureFieldCheckSeconds, AXTimeoutPolicy.verificationSeconds]
        )

        XCTAssertFalse(inspector.insertTextAtFocus("x", processIdentifier: 1))
        XCTAssertEqual(recorder.applied.last?.seconds, AXTimeoutPolicy.verificationSeconds)
    }
}
