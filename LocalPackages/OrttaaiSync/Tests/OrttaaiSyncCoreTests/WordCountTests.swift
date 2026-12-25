// WordCountTests.swift
// OrttaaiSync

import XCTest
@testable import OrttaaiSyncCore

/// `WordCount.of` reads bytes when it can. It must always agree with splitting
/// on whitespace characters, or totals would differ between devices.
final class WordCountTests: XCTestCase {
    private func check(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(WordCount.of(text), WordCount.byCharacter(text), text.debugDescription, file: file, line: line)
    }

    func testKnownCounts() {
        XCTAssertEqual(WordCount.of(""), 0)
        XCTAssertEqual(WordCount.of(" \n\t "), 0)
        XCTAssertEqual(WordCount.of("one"), 1)
        XCTAssertEqual(WordCount.of("  Hello,  world.\r\nBye\n"), 3)
        XCTAssertEqual(WordCount.of("“It’s fine” — she said…"), 5)
        XCTAssertEqual(WordCount.of("caf\u{E9}\u{A0}cr\u{E8}me"), 2)
        XCTAssertEqual(WordCount.of("👩‍👩‍👧 went home"), 3)
        XCTAssertEqual(WordCount.of("你好 世界"), 2)
    }

    /// Every scalar of the basic plane, alone and against each kind of neighbour.
    func testEveryScalarCountsLikeSplittingCharacters() {
        for value in UInt32(0)...0xFFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let text = "a \(scalar) b\(scalar)c\(scalar) \r\(scalar)\n"
            if WordCount.of(text) != WordCount.byCharacter(text) {
                XCTFail("U+\(String(value, radix: 16))")
            }
        }
    }

    func testMixedTextCountsLikeSplittingCharacters() {
        let pieces = ["a", "Z9", " ", "  ", "\n", "\r", "\r\n", "\t", "\u{B}", "\u{85}", "\u{A0}", "\u{AD}", "é", "e\u{301}", " \u{301}", "ß", "—", "’", "…", "€", "\u{2009}", "\u{2028}", "\u{200D}", "🙂", "👍🏽", "你", "\u{600}"]
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            check((0..<Int.random(in: 0...12, using: &generator)).map { _ in pieces.randomElement(using: &generator)! }.joined())
        }
    }
}
