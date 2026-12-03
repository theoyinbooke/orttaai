// KeyEventPoster.swift
// Orttaai

import Cocoa
import os

/// Testable seam over synthetic keyboard events so injection fallback logic
/// can be exercised in unit tests without posting real CGEvents.
protocol KeyEventPosting: AnyObject {
    /// Posts a synthetic Cmd+V chord to the HID event tap.
    func postPasteChord()
    /// Asynchronous variant of `postPasteChord()` that yields instead of
    /// blocking the caller's thread between key-down and key-up so the main
    /// run loop can immediately receive AX value-change notifications.
    func postPasteChordAsync() async
    /// Posts a synthetic Cmd+C chord to the HID event tap (selection capture
    /// fallback for apps whose AX tree hides the selected text).
    func postCopyChord()
    /// Types `text` as ordered unicode keystrokes, chunked so long transcripts
    /// stay within CGEvent's per-event unicode payload limits.
    func postTypedText(_ text: String)
    /// Posts `count` Delete (backspace) keystrokes.
    func postBackspaces(count: Int)
}

extension KeyEventPosting {
    func postPasteChordAsync() async {
        postPasteChord()
    }
}

final class CGKeyEventPoster: KeyEventPosting {
    /// CGEventKeyboardSetUnicodeString accepts long payloads, but small
    /// chunks with inter-event gaps keep ordering reliable across apps.
    static let typedChunkLength = 20
    /// Gap between Cmd+V key-down and key-up: macOS triggers paste on
    /// key-down, and 2 ms keeps distinct HID event timestamps without wasting
    /// 7 ms of blocking sleep on every paste.
    static let pasteChordKeyUpDelayNs: UInt64 = 2_000_000

    /// Splits `text` into UTF-16 payloads of at most `maxUTF16Length` units,
    /// always breaking on `Character` boundaries so surrogate pairs and
    /// grapheme clusters (emoji, ZWJ sequences) are never split across
    /// events. A single cluster longer than the limit is emitted whole as an
    /// oversized chunk — CGEvent accepts longer payloads; only ordering
    /// suffers with very large ones.
    static func typedTextChunks(_ text: String, maxUTF16Length: Int = typedChunkLength) -> [[UInt16]] {
        precondition(maxUTF16Length >= 1, "Chunk length must be positive")
        var chunks: [[UInt16]] = []
        var current: [UInt16] = []

        for character in text {
            let units = Array(String(character).utf16)
            if !current.isEmpty, current.count + units.count > maxUTF16Length {
                chunks.append(current)
                current = []
            }
            current.append(contentsOf: units)
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    func postPasteChord() {
        postCommandChord(virtualKey: 0x09, name: "paste", delayUs: 2_000) // 0x09 = V key
    }

    func postPasteChordAsync() async {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false) else {
            Logger.injection.error("Failed to create CGEvents for paste simulation")
            return
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: Self.pasteChordKeyUpDelayNs)
        keyUp.post(tap: .cghidEventTap)
    }

    func postCopyChord() {
        postCommandChord(virtualKey: 0x08, name: "copy", delayUs: 4_000) // 0x08 = C key
    }

    private func postCommandChord(virtualKey: CGKeyCode, name: String, delayUs: useconds_t) {
        let source = CGEventSource(stateID: .hidSystemState)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
            Logger.injection.error("Failed to create CGEvents for \(name, privacy: .public) simulation")
            return
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        usleep(delayUs)
        keyUp.post(tap: .cghidEventTap)
    }

    func postBackspaces(count: Int) {
        guard count > 0 else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        let deleteKey: CGKeyCode = 0x33

        for _ in 0..<count {
            guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: deleteKey, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: deleteKey, keyDown: false) else {
                Logger.injection.error("Failed to create CGEvents for backspace")
                return
            }
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
            usleep(3_000) // 3ms between deletes preserves ordering in slow apps
        }
    }

    func postTypedText(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)

        for var chunk in Self.typedTextChunks(text) {
            guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                Logger.injection.error("Failed to create CGEvents for typed injection")
                return
            }

            keyDown.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            keyUp.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
            usleep(3_000) // 3ms between chunks preserves ordering in slow apps
        }
    }
}
