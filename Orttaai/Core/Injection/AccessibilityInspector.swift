// AccessibilityInspector.swift
// Orttaai

import Cocoa
import ApplicationServices
import os

/// Attributes of the focused UI element that drive the secure-field decision.
nonisolated struct FocusedElementDetails: Equatable, Sendable {
    var role: String?
    var subrole: String?
    var roleDescription: String?
}

/// Selection range of the focused element in UTF-16 units, as AX reports it.
/// A zero-length range is the caret position.
nonisolated struct FocusedTextRange: Equatable, Sendable {
    var location: Int
    var length: Int
}

/// Text content of the focused UI element, read for paste verification.
nonisolated struct FocusedTextSnapshot: Equatable, Sendable {
    /// kAXValueAttribute as a string, nil when the element exposes no value.
    var value: String?
    /// kAXSelectedTextAttribute, nil when unsupported.
    var selectedText: String?
    /// kAXSelectedTextRangeAttribute, nil when unsupported.
    var selectedRange: FocusedTextRange?

    init(value: String? = nil, selectedText: String? = nil, selectedRange: FocusedTextRange? = nil) {
        self.value = value
        self.selectedText = selectedText
        self.selectedRange = selectedRange
    }
}

/// One read of the focused text field, for learning from the user's edits.
nonisolated struct FocusedFieldRead: Equatable, Sendable {
    /// Identifies the element, so a later read can tell the user moved on to
    /// a different field.
    var elementID: Int
    /// Password and other secure fields are never read.
    var isSecure: Bool
    var text: String?
    /// End of the selection (the caret) in UTF-16 units.
    var caretUTF16: Int?
}

protocol FocusedFieldReading: AnyObject {
    /// Asks the app to expose its text fields, ahead of the reads. Called when
    /// recording starts, so the app has the whole recording to get ready.
    func prepareToRead(_ app: NSRunningApplication)
    /// The focused element of the app, or nil when Accessibility can't read it.
    func readFocusedField(processIdentifier: pid_t) -> FocusedFieldRead?
    /// Calls `onChange` with the field's new text each time the app's focused
    /// field changes its value (nil when that read fails or the field goes
    /// away), for as long as the returned token is kept. Nil when the field
    /// can't be observed; callers then rely on their own reads.
    func observeFocusedField(processIdentifier: pid_t, onChange: @escaping (String?) -> Void) -> AnyObject?
}

extension FocusedFieldReading {
    func prepareToRead(_ app: NSRunningApplication) {}

    func observeFocusedField(processIdentifier: pid_t, onChange: @escaping (String?) -> Void) -> AnyObject? {
        nil
    }
}

/// Chromium keeps a page out of Accessibility until an assistive app asks for
/// it, so the text boxes of Electron apps (Claude, Slack, T3 Code) and of
/// Chrome-based apps (Chrome, ChatGPT) read as nothing: no focused element,
/// no text. Electron apps take `AXManualAccessibility`; Chrome-based apps
/// only `AXEnhancedUserInterface`, the switch VoiceOver uses. Native apps
/// need neither and are left alone. The switch is set again before every
/// dictation, since Chromium can turn an idle tree back off, and is never
/// turned off: VoiceOver or another assistive app may rely on it.
nonisolated enum ChromiumAccessibility {
    nonisolated enum Engine: Equatable, Sendable {
        case electron
        case chromium
        case other
    }

    static let manualAttribute = "AXManualAccessibility"
    static let enhancedAttribute = "AXEnhancedUserInterface"

    /// Code editors that change how they behave when Accessibility comes on
    /// (VS Code switches to screen reader mode), so they are never switched.
    static let excludedBundleIDs: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.vscodium",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.exafunction.windsurf"
    ]

    /// Which web engine the app bundle ships, judged from its frameworks:
    /// Electron's framework, or any framework with Chromium's crash handler.
    static func engine(ofBundleAt bundleURL: URL, fileManager: FileManager = .default) -> Engine {
        let frameworks = bundleURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        guard let names = try? fileManager.contentsOfDirectory(atPath: frameworks.path) else { return .other }
        if names.contains("Electron Framework.framework") { return .electron }
        for name in names where name.hasSuffix(".framework") {
            let helpers = frameworks.appendingPathComponent("\(name)/Versions/Current/Helpers", isDirectory: true)
            if let helperNames = try? fileManager.contentsOfDirectory(atPath: helpers.path),
               helperNames.contains(where: { $0.hasSuffix("crashpad_handler") }) {
                return .chromium
            }
        }
        return .other
    }

    /// The switches to try, in order, for an app.
    static func attributes(for engine: Engine, bundleID: String?) -> [String] {
        if let bundleID, excludedBundleIDs.contains(bundleID) { return [] }
        switch engine {
        case .electron: return [manualAttribute]
        case .chromium: return [manualAttribute, enhancedAttribute]
        case .other: return []
        }
    }
}

/// Result of an accessibility read. `.axError` means the AX API itself failed
/// (no permission, timeout, no focused element) — callers fail open on it,
/// matching the app's long-standing behavior. A successful read with missing
/// optional attributes is still `.value`.
nonisolated enum AXInspection<Value: Equatable & Sendable>: Equatable, Sendable {
    case value(Value)
    case axError
}

/// How long a single AX call may wait on the target app before giving up.
/// AX calls are synchronous, and an unresponsive target (typically an Electron
/// app) otherwise blocks the caller for the system default of several seconds.
/// The timeout applies per element, so it is set on the application element
/// and on every element read from it.
nonisolated struct AXTimeoutPolicy: Equatable, Sendable {
    /// Budget for the secure-field guard. Generous, so a slow-but-alive
    /// password field is still inspected rather than failing open.
    static let secureFieldCheckSeconds: Float = 3.0
    /// Budget for verification snapshots and post-paste writes. Short, because
    /// an unanswered read only makes verification inconclusive.
    static let verificationSeconds: Float = 0.4

    let seconds: Float

    static let secureFieldCheck = AXTimeoutPolicy(seconds: secureFieldCheckSeconds)
    static let verification = AXTimeoutPolicy(seconds: verificationSeconds)

    /// True when an attribute read failed because the target did not answer
    /// (timeout) or does not speak AX, as opposed to the attribute simply
    /// being absent. Verification treats such a read as unreadable.
    static func indicatesUnresponsiveTarget(_ error: AXError) -> Bool {
        error == .cannotComplete || error == .notImplemented
    }
}

/// What a quick look at the focused field's selection found.
nonisolated enum SelectionPeek: Equatable, Sendable {
    /// `isSingleLine`: a one-line field (an address bar, a search box),
    /// which usually selects all its text when clicked.
    case selected(String, isSingleLine: Bool)
    case nothingSelected
    /// A password field: its text was not read.
    case secureField
}

/// Opaque token returned by an AX observation; calling `invalidate()` tears
/// down the run-loop observer immediately instead of waiting for deallocation.
protocol CancellableObservation: AnyObject {
    func invalidate()
}

/// Reusable handle to one focused UI element during a single injection so the
/// secure-field check, pre-paste snapshot, event-driven AXObserver, and
/// verification reads all target the same element without repeating
/// `kAXFocusedUIElementAttribute` lookups.
protocol FocusedElementSession: AnyObject {
    var details: AXInspection<FocusedElementDetails> { get }
    var elementID: Int? { get }
    func readTextSnapshot() -> AXInspection<FocusedTextSnapshot>
    func observeChanges(_ onChange: @escaping () -> Void) -> (any CancellableObservation)?
    func insertText(_ text: String) -> Bool
}

/// Outcome of acquiring a reusable `FocusedElementSession`.
/// Distinguishing `.unavailable` from `.unsupported` ensures callers never
/// retry `focusedElementDetails` (which would double the 3.0 s AX timeout)
/// after a real lookup already failed or timed out.
enum FocusedElementSessionStart {
    case session(any FocusedElementSession)
    case unavailable
    case unsupported
}

/// Testable seam over the Accessibility API so unit tests can drive the real
/// secure-field and paste-verification decision logic without live AX calls.
protocol AccessibilityInspecting: AnyObject {
    func focusedElementDetails(processIdentifier: pid_t?) -> AXInspection<FocusedElementDetails>
    func focusedElementTextSnapshot(processIdentifier: pid_t?) -> AXInspection<FocusedTextSnapshot>
    /// Captures the currently focused element and its secure-field details in
    /// one lookup so subsequent snapshot/observer/insert calls reuse the handle.
    func beginFocusedElementSession(processIdentifier: pid_t?) -> FocusedElementSessionStart
    /// Inserts text at the caret via kAXSelectedTextAttribute.
    /// Returns true when the AX API accepted the write.
    func insertTextAtFocus(_ text: String, processIdentifier: pid_t?) -> Bool
    /// The focused field's selected text, read without holding up the
    /// caller: it runs while a dictation is already recording. A field that
    /// can't be read counts as nothing selected.
    func peekSelectedText(processIdentifier: pid_t?) async -> SelectionPeek
    /// Selects `range` (UTF-16 units) in the focused field. Returns true
    /// when the AX API accepted the write.
    func selectTextRange(_ range: FocusedTextRange, processIdentifier: pid_t?) -> Bool
}

extension AccessibilityInspecting {
    func beginFocusedElementSession(processIdentifier: pid_t?) -> FocusedElementSessionStart { .unsupported }

    func peekSelectedText(processIdentifier: pid_t?) async -> SelectionPeek {
        let details = focusedElementDetails(processIdentifier: processIdentifier)
        if TextInjectionService.assessSecureField(details) == .blocked {
            return .secureField
        }
        guard case .value(let snapshot) = focusedElementTextSnapshot(processIdentifier: processIdentifier),
              let selected = snapshot.selectedText, !selected.isEmpty else {
            return .nothingSelected
        }
        if case .value(let found) = details {
            return .selected(selected, isSingleLine: SelectionPeek.isSingleLine(found))
        }
        return .selected(selected, isSingleLine: false)
    }

    func selectTextRange(_ range: FocusedTextRange, processIdentifier: pid_t?) -> Bool { false }
}

extension SelectionPeek {
    static func isSingleLine(_ details: FocusedElementDetails) -> Bool {
        details.role == (kAXTextFieldRole as String)
            || details.role == (kAXComboBoxRole as String)
            || details.subrole == "AXSearchField"
    }
}

/// Real implementation backed by the AX API.
final class SystemAccessibilityInspector: AccessibilityInspecting, FocusedFieldReading {
    private let applyTimeout: (AXUIElement, Float) -> Void
    private let copyFocusedElement: (AXUIElement) -> AXUIElement?

    /// The closures are the seams for the two AX calls that decide which
    /// elements get a messaging timeout, so the policy can be tested without
    /// live AX.
    init(
        applyTimeout: @escaping (AXUIElement, Float) -> Void = { element, seconds in
            _ = AXUIElementSetMessagingTimeout(element, seconds)
        },
        copyFocusedElement: @escaping (AXUIElement) -> AXUIElement? = SystemAccessibilityInspector.copySystemFocusedElement
    ) {
        self.applyTimeout = applyTimeout
        self.copyFocusedElement = copyFocusedElement
    }

    func beginFocusedElementSession(processIdentifier: pid_t?) -> FocusedElementSessionStart {
        guard let pid = processIdentifier,
              let element = focusedElement(processIdentifier: pid, policy: .secureFieldCheck) else {
            return .unavailable
        }
        let details = Self.readDetails(from: element)
        return .session(SystemFocusedElementSession(
            inspector: self,
            processIdentifier: pid,
            element: element,
            details: details
        ))
    }

    func focusedElementDetails(processIdentifier: pid_t?) -> AXInspection<FocusedElementDetails> {
        guard let element = focusedElement(processIdentifier: processIdentifier, policy: .secureFieldCheck) else {
            return .axError
        }
        return Self.readDetails(from: element)
    }

    nonisolated fileprivate static func readDetails(from element: AXUIElement) -> AXInspection<FocusedElementDetails> {
        guard let values = readMultipleAttributes(
            element,
            [kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute]
        ) else {
            return .axError
        }
        guard let role = values[0] as? String else {
            // Role is mandatory for every AX element; failing to read it means
            // the API call itself failed, not that the attribute is absent.
            return .axError
        }
        return .value(FocusedElementDetails(
            role: role,
            subrole: values[1] as? String,
            roleDescription: values[2] as? String
        ))
    }

    func focusedElementTextSnapshot(processIdentifier: pid_t?) -> AXInspection<FocusedTextSnapshot> {
        guard let element = focusedElement(processIdentifier: processIdentifier, policy: .verification) else {
            return .axError
        }
        return Self.readTextSnapshot(from: element)
    }

    fileprivate enum DirectSnapshotResult {
        case value(FocusedTextSnapshot)
        case staleElement
        case axError
    }

    nonisolated fileprivate static func readDirectTextSnapshot(from element: AXUIElement) -> DirectSnapshotResult {
        var valuesRef: CFArray?
        let attributes = [kAXValueAttribute, kAXSelectedTextAttribute, kAXSelectedTextRangeAttribute]
        let result = AXUIElementCopyMultipleAttributeValues(
            element,
            attributes as CFArray,
            [],
            &valuesRef
        )
        if result == .invalidUIElement {
            return .staleElement
        }
        if AXTimeoutPolicy.indicatesUnresponsiveTarget(result) {
            return .axError
        }
        guard result == .success, let array = valuesRef as? [AnyObject], array.count == attributes.count else {
            return .axError
        }
        var output: [AnyObject?] = []
        output.reserveCapacity(attributes.count)
        for item in array {
            if CFGetTypeID(item) == AXValueGetTypeID() {
                // swiftlint:disable:next force_cast
                let axVal = item as! AXValue
                if AXValueGetType(axVal) == .axError {
                    var attrError = AXError.success
                    if AXValueGetValue(axVal, .axError, &attrError) {
                        if attrError == .invalidUIElement { return .staleElement }
                        if AXTimeoutPolicy.indicatesUnresponsiveTarget(attrError) { return .axError }
                    }
                    output.append(nil)
                    continue
                }
            }
            output.append(item)
        }
        return .value(FocusedTextSnapshot(
            value: output[0] as? String,
            selectedText: output[1] as? String,
            selectedRange: textRange(from: output[2])
        ))
    }

    nonisolated fileprivate static func readTextSnapshot(from element: AXUIElement) -> AXInspection<FocusedTextSnapshot> {
        switch readDirectTextSnapshot(from: element) {
        case .value(let snapshot): return .value(snapshot)
        case .staleElement, .axError: return .axError
        }
    }

    fileprivate func applyVerificationTimeout(to element: AXUIElement) {
        applyTimeout(element, AXTimeoutPolicy.verification.seconds)
    }

    fileprivate enum DirectInsertResult {
        case inserted
        case staleElement
        case rejected
    }

    fileprivate func insertText(_ text: String, into element: AXUIElement) -> DirectInsertResult {
        var settable = DarwinBoolean(false)
        let settableResult = AXUIElementIsAttributeSettable(
            element,
            kAXSelectedTextAttribute as CFString,
            &settable
        )
        if settableResult == .invalidUIElement {
            return .staleElement
        }
        guard settableResult == .success, settable.boolValue else {
            return .rejected
        }
        let setResult = AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            text as CFString
        )
        if setResult == .invalidUIElement {
            return .staleElement
        }
        return setResult == .success ? .inserted : .rejected
    }

    /// Reads the field's text only after checking it is not a secure field.
    func readFocusedField(processIdentifier: pid_t) -> FocusedFieldRead? {
        guard let element = focusedElement(processIdentifier: processIdentifier, policy: .verification),
              let detailValues = Self.readMultipleAttributes(
                  element,
                  [kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute]
              ),
              let role = detailValues[0] as? String else { return nil }
        let details = FocusedElementDetails(
            role: role,
            subrole: detailValues[1] as? String,
            roleDescription: detailValues[2] as? String
        )
        var read = FocusedFieldRead(elementID: Int(bitPattern: CFHash(element)), isSecure: true)
        guard TextInjectionService.assessSecureField(.value(details)) != .blocked else { return read }
        read.isSecure = false
        guard let textValues = Self.readMultipleAttributes(
            element,
            [kAXValueAttribute, kAXSelectedTextRangeAttribute]
        ) else { return nil }
        read.text = textValues[0] as? String
        read.caretUTF16 = Self.textRange(from: textValues[1]).map { $0.location + $0.length }
        return read
    }

    /// Engines found per app bundle; looked up once per app.
    private var engines: [URL: ChromiumAccessibility.Engine] = [:]
    private let switchQueue = DispatchQueue(label: "com.orttaai.accessibility-switch", qos: .userInitiated)

    func prepareToRead(_ app: NSRunningApplication) {
        guard let bundleURL = app.bundleURL else { return }
        let engine = engines[bundleURL] ?? ChromiumAccessibility.engine(ofBundleAt: bundleURL)
        engines[bundleURL] = engine
        let attributes = ChromiumAccessibility.attributes(for: engine, bundleID: app.bundleIdentifier)
        guard !attributes.isEmpty else { return }
        let processIdentifier = app.processIdentifier
        // Off the main thread: a busy app must not delay the recording start.
        switchQueue.async {
            let appElement = AXUIElementCreateApplication(processIdentifier)
            _ = AXUIElementSetMessagingTimeout(appElement, AXTimeoutPolicy.verificationSeconds)
            for attribute in attributes
            where AXUIElementSetAttributeValue(appElement, attribute as CFString, kCFBooleanTrue) == .success {
                return
            }
            Logger.injection.info("Couldn't turn on Accessibility for pid \(processIdentifier)")
        }
    }

    func observeFocusedField(processIdentifier: pid_t, onChange: @escaping (String?) -> Void) -> AnyObject? {
        guard let element = focusedElement(processIdentifier: processIdentifier, policy: .verification) else { return nil }
        return AXValueChangeObservation(processIdentifier: processIdentifier, element: element) { [weak self] destroyed in
            // Only the value of the field already being watched: one call,
            // instead of finding the focused field and its role again.
            guard !destroyed, let self, case .value(let value) = self.readAttribute(element, kAXValueAttribute) else {
                onChange(nil)
                return
            }
            onChange(value as? String)
        }
    }

    func insertTextAtFocus(_ text: String, processIdentifier: pid_t?) -> Bool {
        guard let element = focusedElement(processIdentifier: processIdentifier, policy: .verification) else {
            return false
        }
        return insertText(text, into: element) == .inserted
    }

    /// Reads on a background queue with the short timeout, so an app that
    /// is slow to answer never holds up the recording that just started.
    /// The role is read and judged first; a password field's text is never
    /// asked for.
    func peekSelectedText(processIdentifier: pid_t?) async -> SelectionPeek {
        guard let processIdentifier else { return .nothingSelected }
        return await withCheckedContinuation { continuation in
            switchQueue.async {
                guard let element = Self.backgroundFocusedElement(of: processIdentifier),
                      let detailValues = Self.readMultipleAttributes(
                          element,
                          [kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute]
                      ),
                      let role = detailValues[0] as? String else {
                    continuation.resume(returning: .nothingSelected)
                    return
                }
                let details = FocusedElementDetails(
                    role: role,
                    subrole: detailValues[1] as? String,
                    roleDescription: detailValues[2] as? String
                )
                guard TextInjectionService.assessSecureField(.value(details)) != .blocked else {
                    continuation.resume(returning: .secureField)
                    return
                }
                guard let selected = Self.backgroundString(element, kAXSelectedTextAttribute),
                      !selected.isEmpty else {
                    continuation.resume(returning: .nothingSelected)
                    return
                }
                continuation.resume(returning: .selected(selected, isSingleLine: SelectionPeek.isSingleLine(details)))
            }
        }
    }

    nonisolated private static func backgroundFocusedElement(of processIdentifier: pid_t) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(processIdentifier)
        _ = AXUIElementSetMessagingTimeout(appElement, AXTimeoutPolicy.verificationSeconds)
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        let element = focused as! AXUIElement
        _ = AXUIElementSetMessagingTimeout(element, AXTimeoutPolicy.verificationSeconds)
        return element
    }

    nonisolated private static func backgroundString(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    func selectTextRange(_ range: FocusedTextRange, processIdentifier: pid_t?) -> Bool {
        guard let element = focusedElement(processIdentifier: processIdentifier, policy: .verification) else {
            return false
        }
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &cfRange) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    // MARK: - Bounded element access

    /// Application element with the policy's messaging timeout applied.
    func boundedApplicationElement(processIdentifier: pid_t, policy: AXTimeoutPolicy) -> AXUIElement {
        let appElement = AXUIElementCreateApplication(processIdentifier)
        applyTimeout(appElement, policy.seconds)
        return appElement
    }

    /// Focused element of the target app. Both the application element and the
    /// returned element get the policy's timeout, since it is per object.
    func focusedElement(processIdentifier: pid_t?, policy: AXTimeoutPolicy) -> AXUIElement? {
        guard let pid = processIdentifier else { return nil }
        let appElement = boundedApplicationElement(processIdentifier: pid, policy: policy)
        guard let element = copyFocusedElement(appElement) else { return nil }
        applyTimeout(element, policy.seconds)
        return element
    }

    // MARK: - Private

    private static func copySystemFocusedElement(of appElement: AXUIElement) -> AXUIElement? {
        var focused: AnyObject?
        let result = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedUIElementAttribute as CFString,
            &focused
        )
        guard result == .success, let element = focused else {
            return nil
        }
        // swiftlint:disable:next force_cast
        return (element as! AXUIElement)
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: AnyObject?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard result == .success else { return nil }
        return value as? String
    }

    private enum AttributeRead {
        /// The read completed; nil when the attribute is absent.
        case value(AnyObject?)
        /// The target did not answer, or does not speak AX.
        case unresponsive
    }

    private func readAttribute(_ element: AXUIElement, _ attribute: String) -> AttributeRead {
        var value: AnyObject?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if AXTimeoutPolicy.indicatesUnresponsiveTarget(result) { return .unresponsive }
        return .value(result == .success ? value : nil)
    }

    /// Reads multiple AX attributes in one IPC call. Returns `nil` if the
    /// target is unresponsive or AX fails; missing/unsupported individual
    /// attributes map to `nil` elements in the returned array.
    nonisolated private static func readMultipleAttributes(
        _ element: AXUIElement,
        _ attributes: [String]
    ) -> [AnyObject?]? {
        var valuesRef: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(
            element,
            attributes as CFArray,
            [],
            &valuesRef
        )
        if AXTimeoutPolicy.indicatesUnresponsiveTarget(result) { return nil }
        guard result == .success, let array = valuesRef as? [AnyObject], array.count == attributes.count else {
            return nil
        }
        var output: [AnyObject?] = []
        output.reserveCapacity(attributes.count)
        for item in array {
            if CFGetTypeID(item) == AXValueGetTypeID() {
                // swiftlint:disable:next force_cast
                let axVal = item as! AXValue
                if AXValueGetType(axVal) == .axError {
                    var attrError = AXError.success
                    if AXValueGetValue(axVal, .axError, &attrError),
                       AXTimeoutPolicy.indicatesUnresponsiveTarget(attrError) {
                        return nil
                    }
                    output.append(nil)
                    continue
                }
            }
            output.append(item)
        }
        return output
    }

    private static func textRange(from value: AnyObject?) -> FocusedTextRange? {
        guard let axValue = value, CFGetTypeID(axValue) == AXValueGetTypeID() else {
            return nil
        }
        // swiftlint:disable:next force_cast
        let rangeValue = axValue as! AXValue
        var range = CFRange()
        guard AXValueGetType(rangeValue) == .cfRange,
              AXValueGetValue(rangeValue, .cfRange, &range) else {
            return nil
        }
        return FocusedTextRange(location: range.location, length: range.length)
    }
}

/// Value-changed (and optionally selection-changed) notifications from one
/// element, delivered on the main run loop until invalidated or released.
private final class AXValueChangeObservation: CancellableObservation {
    /// Heap-allocated box retained as the `AXObserver` refcon until `tearDown`
    /// removes the run-loop source on the main thread, preventing any
    /// use-after-free even if the observation is deallocated off-main.
    private final class CallbackBox: @unchecked Sendable {
        let invalidated = OSAllocatedUnfairLock<Bool>(initialState: false)
        var onChange: ((_ destroyed: Bool) -> Void)?
        init(_ onChange: @escaping (_ destroyed: Bool) -> Void) {
            self.onChange = onChange
        }
    }

    private nonisolated(unsafe) let observer: AXObserver
    private nonisolated(unsafe) let element: AXUIElement
    private let valueObserved: Bool
    private let selectionObserved: Bool
    private let destroyedObserved: Bool
    private let box: CallbackBox
    private nonisolated(unsafe) let retainedBoxRefcon: UnsafeMutableRawPointer

    init?(
        processIdentifier: pid_t,
        element: AXUIElement,
        includeSelectionChanges: Bool = false,
        observeDestroyed: Bool = true,
        onChange: @escaping (_ destroyed: Bool) -> Void
    ) {
        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(refcon).takeUnretainedValue()
            let destroyed = (notification as String) == kAXUIElementDestroyedNotification
            MainActor.assumeIsolated {
                guard !box.invalidated.withLock({ $0 }) else { return }
                box.onChange?(destroyed)
            }
        }
        guard AXObserverCreate(processIdentifier, callback, &created) == .success, let created else { return nil }

        let callbackBox = CallbackBox(onChange)
        let refcon = Unmanaged.passRetained(callbackBox).toOpaque()

        let addedValue = AXObserverAddNotification(
            created, element, kAXValueChangedNotification as CFString, refcon
        ) == .success
        // Rich Electron/Chromium editors (ProseMirror, Lexical, Tiptap) may
        // fire selected-text-changed even before or instead of value-changed.
        let addedSelection = includeSelectionChanges && AXObserverAddNotification(
            created, element, kAXSelectedTextChangedNotification as CFString, refcon
        ) == .success
        guard addedValue || addedSelection else {
            Unmanaged<CallbackBox>.fromOpaque(refcon).release()
            return nil
        }
        // Optional: not every app reports it, and the timed reads catch a
        // field that went away anyway. Skip for transient paste verification
        // to save two Mach IPCs (add + remove) on the critical path.
        let addedDestroyed = observeDestroyed && AXObserverAddNotification(
            created, element, kAXUIElementDestroyedNotification as CFString, refcon
        ) == .success

        observer = created
        self.element = element
        valueObserved = addedValue
        selectionObserved = addedSelection
        destroyedObserved = addedDestroyed
        box = callbackBox
        retainedBoxRefcon = refcon

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }

    nonisolated func invalidate() {
        let shouldTearDown = box.invalidated.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
        }
        guard shouldTearDown else { return }

        nonisolated(unsafe) let observerToRemove = observer
        nonisolated(unsafe) let elementToRemove = element
        nonisolated(unsafe) let refconToRelease = retainedBoxRefcon
        let removeValue = valueObserved
        let removeSelection = selectionObserved
        let removeDestroyed = destroyedObserved
        let callbackBox = box
        let tearDown: @Sendable () -> Void = {
            if removeValue {
                AXObserverRemoveNotification(observerToRemove, elementToRemove, kAXValueChangedNotification as CFString)
            }
            if removeSelection {
                AXObserverRemoveNotification(observerToRemove, elementToRemove, kAXSelectedTextChangedNotification as CFString)
            }
            if removeDestroyed {
                AXObserverRemoveNotification(observerToRemove, elementToRemove, kAXUIElementDestroyedNotification as CFString)
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observerToRemove), .commonModes)
            callbackBox.onChange = nil
            Unmanaged<CallbackBox>.fromOpaque(refconToRelease).release()
        }
        if Thread.isMainThread {
            tearDown()
        } else {
            DispatchQueue.main.async(execute: tearDown)
        }
    }

    deinit {
        invalidate()
    }
}

private final class SystemFocusedElementSession: FocusedElementSession {
    private let inspector: SystemAccessibilityInspector
    private let processIdentifier: pid_t
    private var element: AXUIElement
    private var isStale = false
    let details: AXInspection<FocusedElementDetails>
    private var verificationTimeoutApplied = false

    var elementID: Int? {
        isStale ? nil : Int(bitPattern: CFHash(element))
    }

    init(
        inspector: SystemAccessibilityInspector,
        processIdentifier: pid_t,
        element: AXUIElement,
        details: AXInspection<FocusedElementDetails>
    ) {
        self.inspector = inspector
        self.processIdentifier = processIdentifier
        self.element = element
        self.details = details
    }

    private func ensureVerificationTimeout() {
        if !verificationTimeoutApplied {
            inspector.applyVerificationTimeout(to: element)
            verificationTimeoutApplied = true
        }
    }

    func readTextSnapshot() -> AXInspection<FocusedTextSnapshot> {
        ensureVerificationTimeout()
        switch SystemAccessibilityInspector.readDirectTextSnapshot(from: element) {
        case .value(let snapshot):
            return .value(snapshot)
        case .staleElement:
            // Refresh the focused element handle so subsequent polls and
            // `elementID` (handed to EditLearningWatcher) refer to the live element.
            guard let refreshed = inspector.focusedElement(
                processIdentifier: processIdentifier,
                policy: .verification
            ) else {
                isStale = true
                return .axError
            }
            element = refreshed
            isStale = false
            verificationTimeoutApplied = true
            return SystemAccessibilityInspector.readTextSnapshot(from: refreshed)
        case .axError:
            return .axError
        }
    }

    func observeChanges(_ onChange: @escaping () -> Void) -> (any CancellableObservation)? {
        // Lower the element's timeout from 3.0 s (secure-field check) to 0.4 s
        // BEFORE attaching the observer so AXObserverAdd/Remove never stall.
        ensureVerificationTimeout()
        return AXValueChangeObservation(
            processIdentifier: processIdentifier,
            element: element,
            includeSelectionChanges: true,
            observeDestroyed: false
        ) { destroyed in
            if !destroyed {
                onChange()
            }
        }
    }

    func insertText(_ text: String) -> Bool {
        ensureVerificationTimeout()
        switch inspector.insertText(text, into: element) {
        case .inserted:
            return true
        case .rejected:
            return false
        case .staleElement:
            guard let refreshed = inspector.focusedElement(
                processIdentifier: processIdentifier,
                policy: .verification
            ) else {
                isStale = true
                return false
            }
            element = refreshed
            isStale = false
            verificationTimeoutApplied = true
            return inspector.insertText(text, into: refreshed) == .inserted
        }
    }
}
