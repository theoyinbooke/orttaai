// PolishChecker.swift
// PolishEngine
//
// Decides whether a polished dictation can replace the rules text. Polish may
// punctuate, capitalise, paragraph, make lists, drop fillers and false starts,
// and write spoken numbers as digits. It may not add words the person didn't
// say, lose a number they said, or shrink or grow the text out of all
// proportion. Anything else falls back to the rules text, which is always
// safe to type in.
//
// Copied from Orttakey (Packages/OrttakeySpeech/Sources/OrttakeyPolish), with
// its tests, so S1-mini's answers are judged the same way on iPhone and Mac.

import Foundation

public nonisolated enum PolishChecker {
    public enum Verdict: Equatable, Sendable {
        case accepted(String)
        case rejected(Reason)

        public var text: String? {
            if case .accepted(let text) = self { return text }
            return nil
        }
    }

    public enum Reason: Equatable, Sendable, CustomStringConvertible {
        case empty
        case tooShort
        case tooLong
        case lostNumber(String)
        case lostBreaks
        case lostContent
        case inventedWords([String])
        case changedYourWord(String)

        public var description: String {
            switch self {
            case .empty: "empty"
            case .tooShort: "too short"
            case .tooLong: "too long"
            case .lostNumber(let number): "lost the number \(number)"
            case .lostBreaks: "lost a list or line break"
            case .lostContent: "lost part of the dictation"
            case .inventedWords(let words): "added \(words.joined(separator: ", "))"
            case .changedYourWord(let word): "changed \(word), one of your words"
            }
        }
    }

    /// Words polish may add although they weren't said: the halves of
    /// contractions and colloquialisms it writes out ("gonna" → "going to"),
    /// and what spoken numbers and symbols become.
    static let allowedAdditions: Set<String> = [
        "i", "am", "is", "are", "was", "were", "be", "been", "will", "would", "have", "has", "had",
        "not", "do", "does", "did", "going", "to", "want", "got", "let", "us", "you", "it", "that",
        "and", "or", "of", "a", "an", "the", "percent", "dollars", "dollar", "pounds", "euros",
        "naira", "am", "pm", "st", "nd", "rd", "th", "okay", "ok",
    ]

    /// How many unspoken words a polish may add before it's treated as making
    /// things up: a couple, or one in twelve for long dictations.
    static func addedWordAllowance(outputWords: Int) -> Int {
        max(2, outputWords / 12)
    }

    /// - Parameters:
    ///   - protected: your words (Words tab) found in the input, spelled your
    ///     way; each must come through exactly as written.
    ///   - hintedWords: personal dictionary hints passed via `[Words: ...]`
    ///     (v3). Whitelisted in the invented-word/name guard so valid phonetic
    ///     resolutions (`"orbit"` → `"Arhbit"`, `"auto ai"` → `"Orttaai"`) are
    ///     accepted while unhinted invented names stay rejected.
    ///   - isKnownWord: Optional language-specific check for new vocabulary.
    ///     Receives lowercase words with contractions intact.
    public static func check(
        _ candidate: String,
        against input: String,
        protecting protected: [String] = [],
        hintedWords: [String] = [],
        isKnownWord: ((String) -> Bool)? = nil
    ) -> Verdict {
        let output = cleaned(candidate, input: input)
        guard !output.isEmpty else { return .rejected(.empty) }

        let inputLength = max(1, input.count)
        guard output.count >= Int(Double(inputLength) * 0.45) else { return .rejected(.tooShort) }
        guard output.count <= Int(Double(inputLength) * 1.6) + 24 else { return .rejected(.tooLong) }

        // Lists and breaks the person dictated ("number one", "new paragraph")
        // are already in the input; polish may add breaks, never remove them.
        if output.filter({ $0 == "\n" }).count < input.filter({ $0 == "\n" }).count {
            return .rejected(.lostBreaks)
        }

        // Every number said as digits must survive (formatting aside).
        var produced = numbers(in: output)
        for number in numbers(in: input) {
            guard let index = produced.firstIndex(of: number) else { return .rejected(.lostNumber(number)) }
            produced.remove(at: index)
        }

        for word in protected where !keepsProtected(output: output, word: word) {
            return .rejected(.changedYourWord(word))
        }

        guard output != input else { return .accepted(output) }

        // Guard against a lowercase `[Words:]` hint downgrading a capitalized
        // word. Sentence-start capitals moved mid-sentence during a merge
        // ("Next week. Arrow keys…" → "Next week, arrow keys…") are allowed;
        // mid-sentence proper nouns and sentence-start lowercase downgrades are not.
        if !hintedWords.isEmpty {
            let inputMidSentenceCapitals = Set(capitalisedWords(in: input))
            let inputAllCapitals = Set(
                input.split(whereSeparator: { !$0.isLetter })
                    .filter { $0.first?.isUppercase == true }
                    .map { $0.lowercased() }
            )
            let outputSentenceStartLowercase = sentenceStartLowercaseWords(in: output)
            for hint in hintedWords where hint == hint.lowercased() && output.contains(hint) {
                let outParts = output.split(whereSeparator: { !$0.isLetter })
                guard outParts.contains(Substring(hint)) else { continue }
                let inParts = input.split(whereSeparator: { !$0.isLetter })
                guard !inParts.contains(Substring(hint)) else { continue }
                let downgradedProperNoun = inputMidSentenceCapitals.contains(hint)
                let downgradedSentenceStart = inputAllCapitals.contains(hint) && outputSentenceStartLowercase.contains(hint)
                if downgradedProperNoun || downgradedSentenceStart,
                   let capitalized = inParts.first(where: { $0.lowercased() == hint }) {
                    return .rejected(.changedYourWord(String(capitalized)))
                }
            }
        }

        let inputExtracted = extractTokens(in: input)
        let inputTokens = inputExtracted.map(\.text)
        let inputTokenSet = Set(inputTokens)
        let hintTokens = Set(hintedWords.flatMap { extractTokens(in: $0).map(\.text) })
        let outputExtracted = extractTokens(in: output)
        let outputTokens = outputExtracted.map(\.text)
        // Validate before folding "I'm" and "im" together. Otherwise a
        // misplaced apostrophe can look like an allowed addition.
        for item in outputExtracted where item.text.contains("'") && !item.attachedToDigit && !validApostrophes(in: item.text) {
            if !inputTokenSet.contains(item.text), !hintTokens.contains(item.text) {
                return .rejected(.inventedWords([item.text]))
            }
        }

        let inputWords = inputTokens.map(folded)
        let said = Set(inputWords)
        let hinted = Set(hintTokens.map(folded))
        // Adjacent spoken words joined into a standard compound ("end point" -> "endpoint",
        // "co worker" -> "coworker") come directly from the speaker's own words.
        var adjacentJoins: Set<String> = []
        if inputWords.count >= 2 {
            for i in 0..<(inputWords.count - 1) {
                adjacentJoins.insert(inputWords[i] + inputWords[i + 1])
            }
        }
        let outputWords = outputTokens.map(folded)
        // A possessive or standard contraction of a supplied/allowed word
        // ("I am" -> "I'm", "it is" -> "it's", "do not" -> "don't") adds no new content.
        let contracted = Set(outputExtracted.compactMap { item -> String? in
            let token = item.text
            guard token.contains("'"), !item.attachedToDigit, validApostrophes(in: token) else { return nil }
            let suffixes = ["n't", "'s", "'m", "'re", "'ve", "'ll", "'d"]
            for suffix in suffixes where token.hasSuffix(suffix) {
                let base = folded(String(token.dropLast(suffix.count)))
                guard !base.isEmpty else { continue }
                let irregularBase: String? = switch token {
                case "won't": "will"
                case "can't": "can"
                case "shan't": "shall"
                default: nil
                }
                if said.contains(base) || hinted.contains(base) || allowedAdditions.contains(base)
                    || irregularBase.map({ said.contains($0) || allowedAdditions.contains($0) }) == true {
                    return folded(token)
                }
            }
            return nil
        })
        func supplied(_ word: String) -> Bool {
            said.contains(word) || hinted.contains(word) || contracted.contains(word)
                || adjacentJoins.contains(word) || allowedAdditions.contains(word)
        }

        // A new mid-sentence name is suspicious even if it is also a real word.
        let names = capitalisedWords(in: output).filter { !supplied($0) }
        if !names.isEmpty { return .rejected(.inventedWords(Array(names.prefix(5)))) }

        var added: [String] = []
        for (word, item) in zip(outputWords, outputExtracted) where !supplied(word) && !isNumberWord(word) {
            if item.attachedToDigit { continue }
            if let isKnownWord, word.count >= 3, !isKnownWord(item.text) {
                return .rejected(.inventedWords([item.text]))
            }
            added.append(word)
        }
        if added.count > addedWordAllowance(outputWords: outputWords.count) {
            return .rejected(.inventedWords(Array(added.prefix(5))))
        }
        if lostContent(in: input, words: inputWords, output: outputWords) {
            return .rejected(.lostContent)
        }
        return .accepted(output)
    }

    /// Allow elisions and names in any language. Reject doubled separators,
    /// broken n't and dangling separators.
    private static func validApostrophes(in token: String) -> Bool {
        guard token != "'", !token.contains("''") else { return false }
        let parts = token.split(separator: "'", omittingEmptySubsequences: false)
        for (left, right) in zip(parts, parts.dropFirst()) {
            // Allow Dutch leading `'t` ("'t is"), reject other bare `'t` like `I't`.
            if right == "nt" { return false }
            if right == "t" && !left.isEmpty && !left.hasSuffix("n") { return false }
            if right.isEmpty {
                // Plural possessives (`users'`), short elided prefixes (`l'`, `d'`, `qu'`),
                // and short vowel-final apocopes (`po'`, `di'`, `fa'`).
                return left.hasSuffix("s") || left.hasSuffix("qu")
                    || (left.count == 1 && !"aeiou".contains(left))
                    || (left.count == 2 && left.last.map { "aeiou".contains($0) } == true)
            }
        }
        return true
    }

    private static let nonSubstantiveClauseWords: Set<String> = [
        "these", "those", "their", "there", "which", "where", "every", "other",
        "about", "would", "could", "should", "really", "actually", "think", "going",
    ]

    private static let restartCuePhrases: [[String]] = [
        ["was", "going", "to"],
        ["were", "going", "to"],
        ["actually"],
        ["never", "mind"],
        ["scratch", "that"],
        ["i", "mean"],
    ]

    /// A global retention ratio also rejects valid restarts, repeated
    /// phrases and spoken numbers. Look for narrow, aligned losses instead.
    private static func lostContent(in input: String, words source: [String], output: [String]) -> Bool {
        // A single substitution of an article for the name before a spoken
        // version number. Require every other word to align exactly.
        if source.count == output.count,
           let i = source.indices.first(where: { source[$0] != output[$0] }),
           i > 0, i + 1 < source.count, isNumberWord(source[i + 1]),
           ["a", "an", "the"].contains(output[i]),
           source[i].count >= 5, !allowedAdditions.contains(source[i]),
           !nonSubstantiveClauseWords.contains(source[i]), !isNumberWord(source[i]),
           !output.contains(source[i]), source[(i + 1)...] == output[(i + 1)...] {
            return true
        }

        // An entire opening clause disappeared, and the answer starts
        // verbatim at the next clause. Repeated ideas and explicit restarts do not count as loss.
        guard output.count >= 3, source.count >= output.count + 6 else { return false }
        var searchStart = input.startIndex
        var clauseWordCount = 0
        while let boundary = input[searchStart...].firstIndex(where: { ",;:.!?".contains($0) }) {
            let candidateCount = words(in: String(input[..<boundary])).count
            if candidateCount >= 6 {
                clauseWordCount = candidateCount
                break
            }
            // Skip short introductory discourse markers ("So,", "Well,", "Okay,")
            // to check the substantive opening clause that follows.
            let nextIndex = input.index(after: boundary)
            if candidateCount <= 3, nextIndex < input.endIndex {
                searchStart = nextIndex
                continue
            }
            return false
        }
        guard clauseWordCount >= 6, !source.starts(with: output.prefix(2)),
              source.dropFirst(clauseWordCount).starts(with: output.prefix(3)) else { return false }
        let droppedSlice = Array(source.prefix(clauseWordCount))
        // Do not reject abandoned-start self-corrections ("I was going to suggest..., let's just...").
        if containsRestartCue(in: droppedSlice) { return false }
        let missing = Set(droppedSlice).subtracting(output)
        return missing.filter {
            $0.count >= 5 && !allowedAdditions.contains($0)
                && !nonSubstantiveClauseWords.contains($0) && !isNumberWord($0)
        }.count >= 2
    }

    private static func containsRestartCue(in words: [String]) -> Bool {
        for phrase in restartCuePhrases where words.count >= phrase.count {
            for i in 0...(words.count - phrase.count) {
                if Array(words[i..<(i + phrase.count)]) == phrase { return true }
            }
        }
        return false
    }

    /// Lowercased words that appear at the start of a sentence or line in lowercase.
    private static func sentenceStartLowercaseWords(in text: String) -> Set<String> {
        var result: Set<String> = []
        var sentenceStart = true
        for token in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }) {
            let core = token.drop { !$0.isLetter && !$0.isNumber }
            let isListMarker = core.isEmpty || core.allSatisfy(\.isNumber)
            if let first = core.first, first.isLowercase, sentenceStart {
                let letters = String(core.prefix(while: \.isLetter))
                if !letters.isEmpty { result.insert(letters) }
            }
            if isListMarker {
                sentenceStart = true
            } else {
                sentenceStart = token.last.map { ".?!:".contains($0) } ?? false
            }
        }
        return result
    }

    /// Protected word must appear verbatim; an all-lowercase word may also be
    /// title-cased only at the start of a sentence (never mid-sentence).
    private static func keepsProtected(output: String, word: String) -> Bool {
        if output.contains(word) { return true }
        guard word == word.lowercased(), let first = word.first else { return false }
        let title = String(first).uppercased() + word.dropFirst()
        var sentenceStart = true
        for token in output.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }) {
            let core = token.drop { !$0.isLetter && !$0.isNumber }
            let isListMarker = core.isEmpty || core.allSatisfy(\.isNumber)
            if sentenceStart {
                let trimmed = core.prefix(while: { $0.isLetter || $0.isNumber || $0 == "-" })
                if trimmed == title { return true }
            }
            if isListMarker {
                sentenceStart = true
            } else {
                sentenceStart = token.last.map { ".?!:".contains($0) } ?? false
            }
        }
        return false
    }

    /// The model's answer without wrapping it sometimes adds: code fences,
    /// quotes around the whole text, typographic quotes the input didn't use.
    static func cleaned(_ candidate: String, input: String) -> String {
        var value = candidate
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("```") {
            value = value.replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !input.contains("\u{2019}") && !input.contains("\u{2018}") {
            value = value.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
        }
        if !input.contains("\u{201C}") && !input.contains("\u{201D}") {
            value = value.replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
        }
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\""), !input.hasPrefix("\"") {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }

    private static let singleQuotes = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])'(\S(?:.*?\S)?)'(?![\p{L}\p{N}])"#
    )

    private struct ExtractedToken {
        let text: String
        let attachedToDigit: Bool
    }

    private static func extractTokens(in text: String) -> [ExtractedToken] {
        var value = text.lowercased()
        if value.contains("’") || value.contains("‘") {
            value = value.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
        }
        // Paired single quotes are punctuation, not elisions.
        if value.contains("'"), let singleQuotes {
            value = singleQuotes.stringByReplacingMatches(
                in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "$1"
            )
        }
        var result: [ExtractedToken] = []
        var idx = value.startIndex
        while idx < value.endIndex {
            let ch = value[idx]
            guard ch.isLetter || ch == "'" else {
                idx = value.index(after: idx)
                continue
            }
            let start = idx
            let precededByDigit = start > value.startIndex && value[value.index(before: start)].isNumber
            while idx < value.endIndex, value[idx].isLetter || value[idx] == "'" {
                idx = value.index(after: idx)
            }
            let followedByDigit = idx < value.endIndex && value[idx].isNumber
            let token = String(value[start..<idx])
            let attached = precededByDigit || followedByDigit
            // Ignore bare apostrophes touching digits (e.g. "'90s", "6'2\"").
            if token == "'", attached { continue }
            result.append(ExtractedToken(text: token, attachedToDigit: attached))
        }
        return result
    }

    private static func tokens(in text: String) -> [String] {
        extractTokens(in: text).map(\.text)
    }

    private static func folded(_ token: String) -> String {
        token.contains("'") ? token.filter { $0 != "'" } : token
    }

    static func words(in text: String) -> [String] {
        tokens(in: text).map(folded)
    }

    /// Words written with a capital away from the start of a sentence or line,
    /// lowercased the way `words(in:)` writes them.
    static func capitalisedWords(in text: String) -> [String] {
        var result: [String] = []
        var sentenceStart = true
        for token in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }) {
            let core = token.drop { !$0.isLetter && !$0.isNumber }
            let isListMarker = core.isEmpty || core.allSatisfy(\.isNumber)
            if let first = core.first, first.isUppercase, !sentenceStart {
                result += words(in: String(core))
            }
            if isListMarker {
                sentenceStart = true
            } else {
                sentenceStart = token.last.map { ".?!:".contains($0) } ?? false
            }
        }
        return result
    }

    /// Each run of digits, with thousands separators removed: "4,200" and
    /// "4200" are the same number; "3.5" keeps its point.
    static func numbers(in text: String) -> [String] {
        var result: [String] = []
        var current = ""
        func flush() {
            var number = current
            while let last = number.last, last == "." || last == "," { number.removeLast() }
            if !number.isEmpty { result.append(number.replacingOccurrences(of: ",", with: "")) }
            current = ""
        }
        for character in text {
            if character.isNumber {
                current.append(character)
            } else if (character == "," || character == "."), !current.isEmpty {
                current.append(character)
            } else {
                flush()
            }
        }
        flush()
        return result
    }

    /// Spoken numbers polish turns into digits ("forty two" → "42"), so when
    /// they appear in the output they were said, not invented.
    static func isNumberWord(_ word: String) -> Bool {
        numberWords.contains(word)
    }

    private static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
        "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
        "hundred", "thousand", "million", "billion", "first", "second", "third", "fourth", "fifth",
        "half", "quarter",
    ]
}
