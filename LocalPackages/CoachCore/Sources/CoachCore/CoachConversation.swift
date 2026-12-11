// CoachConversation.swift
// CoachCore
//
// What a scene needs to feel like talking, not taking turns at a form: the
// partner's reply as a chat it can stream, its mood as a separate quick
// question, sentences handed on as soon as each is complete, and a turn that
// ends when you pause.

import Foundation

public enum ChatRole: String, Sendable {
    case system
    case user
    case assistant
}

public struct ChatLine: Sendable, Equatable {
    public var role: ChatRole
    public var content: String

    public init(_ role: ChatRole, _ content: String) {
        self.role = role
        self.content = content
    }
}

extension CoachPartnerPrompt {
    /// The scene as a chat: the partner's brief, then its lines as the
    /// assistant's and yours as the user's. The reply is plain speech, so it
    /// can be spoken while it's still being written.
    public static func chat(scene: CoachScene, turns: [SceneTurn]) -> [ChatLine] {
        var lines = [
            ChatLine(.system, [
                scene.partnerBrief,
                "Stay in character as \(scene.partnerName). Speak in one to three short sentences, as in conversation. Never mention being an AI model or a roleplay.",
                "Reply with only what \(scene.partnerName) says: no name, no quotation marks, no stage directions.",
                "On a new line at the very end, add one bracketed mood word: [pushing], [weighing], or [agreed].",
            ].joined(separator: "\n")),
            // Chat templates expect the person to speak first.
            ChatLine(.user, "(The conversation starts.)"),
        ]
        for turn in turns {
            lines.append(ChatLine(turn.speaker == .partner ? .assistant : .user, turn.text))
        }
        return lines
    }

    /// Extracts an inline trailing mood tag (`[pushing]`, `[weighing]`, or
    /// `[agreed]`) appended to a partner reply, returning the clean spoken
    /// text and the parsed mood. Keeps the multi-turn KV cache warm without a
    /// separate mood request.
    public static func extractMood(from reply: String) -> (text: String, mood: PartnerMood?) {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        // Tolerate an occasional stray period/exclamation right after `]`.
        let withoutTrailingPunct = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        guard withoutTrailingPunct.hasSuffix("]"), let open = withoutTrailingPunct.lastIndex(of: "[") else {
            return (trimmed, nil)
        }
        let innerStart = withoutTrailingPunct.index(after: open)
        let innerEnd = withoutTrailingPunct.index(before: withoutTrailingPunct.endIndex)
        guard innerStart < innerEnd else { return (trimmed, nil) }
        let tag = withoutTrailingPunct[innerStart..<innerEnd].lowercased().trimmingCharacters(in: .whitespaces)
        guard let mood = PartnerMood(rawValue: tag) else {
            return (trimmed, nil)
        }
        let body = withoutTrailingPunct[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        return (body, mood)
    }

    /// Strips any complete or in-progress trailing mood tag (`[`, `[push...`,
    /// `[pushing]`, `[pushing].`) at the very end of streamed text so tags
    /// never flicker in the UI or leak into speech synthesis, without ever
    /// hiding mid-sentence bracketed words.
    public static func strippingStreamingMoodTag(_ text: String) -> String {
        guard let open = text.lastIndex(of: "[") else { return text }
        let tail = text[open...].lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let tailNoPunct = tail.trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        let candidates = ["[pushing]", "[weighing]", "[agreed]"]
        let isTrailingPartial = candidates.contains { $0.hasPrefix(tail) }
        let isTrailingComplete = candidates.contains(tailNoPunct)
        guard isTrailingPartial || isTrailingComplete else { return text }
        return String(text[..<open]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static let moodSchema = """
    {"type":"object","properties":{"mood":{"type":"string","enum":["pushing","weighing","agreed"]}},"required":["mood"]}
    """

    /// How the partner feels after its last line, asked separately so it
    /// never holds up the reply.
    public static func moodPrompt(scene: CoachScene, turns: [SceneTurn]) -> String {
        var lines = [
            "\(scene.partnerName) is \(scene.partnerRole.prefix(1).lowercased() + scene.partnerRole.dropFirst()) in this conversation:",
            "",
        ]
        for turn in turns {
            lines.append("\(turn.speaker == .you ? "Them" : scene.partnerName): \(turn.text)")
        }
        lines += [
            "",
            "After \(scene.partnerName)'s last line, how does \(scene.partnerName) feel: pushing (not convinced), weighing (coming round) or agreed?",
            #"Reply with JSON only: {"mood": "pushing" | "weighing" | "agreed"}"#,
        ]
        return lines.joined(separator: "\n")
    }

    public static func parseMood(_ reply: String) -> PartnerMood? {
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"), start < end,
              let data = String(reply[start...end]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = (object["mood"] as? String)?.lowercased() else { return nil }
        return PartnerMood(rawValue: raw)
    }

    static let quotes = CharacterSet(charactersIn: "\"“”")

    /// A reply as it streams in, without a speaker name the model added
    /// anyway. Only ever removes from the start, so text that grows stays
    /// in step with what has already been handed on.
    public static func withoutName(_ reply: String, partnerName: String) -> String {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix(partnerName.lowercased() + ":") else { return text }
        return String(text.dropFirst(partnerName.count + 1)).trimmingCharacters(in: .whitespaces)
    }

    /// The finished reply: no speaker name, and no quotation marks wrapping
    /// the whole of it. Quotes around a phrase inside it stay.
    public static func cleaned(_ reply: String, partnerName: String) -> String {
        let text = withoutName(reply, partnerName: partnerName)
        guard let first = text.unicodeScalars.first, quotes.contains(first) else { return text }
        let inner = text.unicodeScalars.dropFirst()
        // Wrapped only when the first closing quote is the last character.
        guard let close = inner.firstIndex(where: { quotes.contains($0) }), inner.index(after: close) == inner.endIndex else {
            return text
        }
        return String(String.UnicodeScalarView(inner.dropLast())).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A sentence ready to be spoken: stray quotation marks at its ends add nothing.
    public static func spoken(_ sentence: String) -> String {
        sentence.trimmingCharacters(in: quotes).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Hands on each sentence of a reply as soon as it's complete, from text that
/// grows as it streams in. Scans only the newly appended suffix (O(delta))
/// instead of re-scanning from the beginning on every token.
public struct SentenceStream: Sendable {
    private var handedOnUTF8 = 0

    public init() {}

    private static func alignedIndex(in text: String, utf8Offset: Int) -> String.Index {
        let utf8 = text.utf8
        let clamped = min(max(0, utf8Offset), utf8.count)
        let raw = utf8.index(utf8.startIndex, offsetBy: clamped)
        return raw.samePosition(in: text) ?? text.index(before: text.index(after: raw))
    }

    /// New complete sentences in `text`, the whole reply so far.
    public mutating func feed(_ text: String) -> [String] {
        let utf8 = text.utf8
        guard handedOnUTF8 < utf8.count else { return [] }
        var start = Self.alignedIndex(in: text, utf8Offset: handedOnUTF8)
        var index = start
        var sentences: [String] = []
        while index < text.endIndex {
            let character = text[index]
            let nextIndex = text.index(after: index)
            if ".?!".contains(character), nextIndex < text.endIndex {
                let next = text[nextIndex]
                // A sentence ends at . ? ! once whitespace or a trailing mood tag '[' follows,
                // so "3.5" and "e.g." mid-word wait.
                if next == " " || next == "\n" || next == "[" {
                    let sentence = text[start...index].trimmingCharacters(in: .whitespacesAndNewlines)
                    if sentence.count > 1 { sentences.append(sentence) }
                    start = nextIndex
                }
            }
            index = nextIndex
        }
        handedOnUTF8 = utf8.distance(from: utf8.startIndex, to: start)
        return sentences
    }

    /// Whatever is left once the reply is complete.
    public mutating func finish(_ text: String) -> String? {
        let utf8 = text.utf8
        guard handedOnUTF8 < utf8.count else { return nil }
        let start = Self.alignedIndex(in: text, utf8Offset: handedOnUTF8)
        let rest = text[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        handedOnUTF8 = utf8.count
        return rest.isEmpty ? nil : rest
    }
}

/// Decides when you've finished speaking, from the microphone's level: it
/// learns the room's quiet first, waits for you to start, and ends the turn
/// after a pause.
public struct TurnDetector: Sendable {
    public enum Event: Equatable, Sendable {
        case none
        case started
        case ended
        case gaveUp
    }

    public var pause: TimeInterval
    public var patience: TimeInterval
    private let calibration: TimeInterval
    private let onset: TimeInterval
    private var startedAt: TimeInterval?
    private var patienceFrom: TimeInterval?
    private var floorSamples: [Float] = []
    private var threshold: Float = 0.08
    private var lastLoud: TimeInterval?
    private var loudSince: TimeInterval?
    private var done = false
    public private(set) var heardSpeech = false
    /// When the speech that counted began, so the quiet before it can be left out.
    public private(set) var speechStartedAt: TimeInterval?

    /// - Parameters:
    ///   - pause: Quiet that ends a turn once you've spoken.
    ///   - patience: How long to wait for you to start before giving up.
    ///   - calibration: Initial room-floor sampling window.
    ///   - onset: Continuous sound required to count as speech.
    public init(
        pause: TimeInterval = 0.8,
        patience: TimeInterval = 12,
        calibration: TimeInterval = 0.3,
        onset: TimeInterval = 0.2
    ) {
        self.pause = pause
        self.patience = patience
        self.calibration = calibration
        self.onset = onset
    }

    /// Starts the wait for you to speak afresh from `time`: listening began
    /// while the partner was still talking, and the wait counts from when
    /// they stop.
    public mutating func restartPatience(at time: TimeInterval) {
        patienceFrom = time
    }

    /// One level reading, 0 to 1, at `time` seconds, with an optional voice
    /// activity detector verdict (`true`/`false` when Silero VAD is active,
    /// `nil` to fall back to the adaptive RMS floor threshold).
    /// Reports `.ended` or `.gaveUp` once, then nothing more.
    public mutating func feed(level: Float, at time: TimeInterval, speechDetected: Bool? = nil) -> Event {
        guard !done else { return .none }
        if startedAt == nil { startedAt = time }
        let elapsed = time - (startedAt ?? time)
        let isSpeech: Bool
        if let speechDetected {
            // Silero VAD does not depend on RMS room-floor calibration; run the
            // state machine directly so silence immediately resets `loudSince`
            // and never pollutes the RMS fallback floor with speech.
            isSpeech = speechDetected
        } else {
            if elapsed < calibration {
                floorSamples.append(level)
                let floor = floorSamples.sorted()[floorSamples.count / 2]
                threshold = max(0.08, floor * 3 + 0.03)
                return .none
            }
            isSpeech = level >= threshold
        }
        if isSpeech {
            loudSince = loudSince ?? time
            lastLoud = time
            // A short click isn't speech; sustained sound is.
            if !heardSpeech, let since = loudSince, time - since >= onset {
                heardSpeech = true
                speechStartedAt = since
                return .started
            }
        } else {
            loudSince = nil
        }
        if heardSpeech, let lastLoud, time - lastLoud >= pause {
            done = true
            return .ended
        }
        if !heardSpeech, time - (patienceFrom ?? startedAt ?? time) >= patience {
            done = true
            return .gaveUp
        }
        return .none
    }
}
