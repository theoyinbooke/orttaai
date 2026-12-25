// Normalization.swift
// OrttaaiSync
//
// How a dictionary source or snippet trigger becomes the key two devices
// agree on. Frozen: changing it would give the same word two records. A new
// rule needs a new version and a migration.

import CryptoKit
import Foundation

public enum SyncNormalization {
    /// Bumped only with a migration of every dictionary and snippet name.
    public static let version = 1

    /// Orttaai's `PersonalMemoryNormalizer.normalizedKey`, which both apps
    /// use for their unique index: trimmed, lowercased (Unicode default case
    /// mapping, independent of the device's locale) and inner whitespace
    /// collapsed to one space.
    public static func normalizedKey(_ text: String) -> String {
        text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    /// The record-name part for a normalized key: the SHA-256 of its NFC form
    /// (so "é" typed composed or decomposed is one word), in lowercase hex.
    public static func digest(_ normalizedKey: String) -> String {
        let canonical = normalizedKey.precomposedStringWithCanonicalMapping
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// How words are counted everywhere: Home, summaries, milestones.
public enum WordCount {
    public static func of(_ text: String) -> Int {
        var text = text
        return text.withUTF8(countSimple) ?? byCharacter(text)
    }

    /// The definition: runs of characters that aren't whitespace. Splitting
    /// finds every grapheme cluster and builds an array, so it's slow on a
    /// whole history.
    static func byCharacter(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    /// The same count straight from the bytes, for text where every scalar is
    /// a character of its own (a CR LF pair is whitespace either way): ASCII,
    /// Latin letters up to U+02FF, and the dashes, curly quotes and ellipsis
    /// of U+2010 to U+2027. Nil when there's anything else.
    private static func countSimple(_ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        var words = 0
        var inWord = false
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            var isSpace = false
            switch byte {
            case 0x09...0x0D, 0x20:
                isSpace = true
                index += 1
            case 0..<0x80:
                index += 1
            case 0xC2...0xCB:
                // U+0085 (next line) and U+00A0 (no-break space).
                isSpace = byte == 0xC2 && (bytes[index + 1] == 0x85 || bytes[index + 1] == 0xA0)
                index += 2
            case 0xE2 where bytes[index + 1] == 0x80 && (0x90...0xA7).contains(bytes[index + 2]):
                index += 3
            default:
                return nil
            }
            if !isSpace, !inWord { words += 1 }
            inWord = !isSpace
        }
        return words
    }
}
