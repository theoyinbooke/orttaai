// ExpressEngineTests.swift
// OrttaaiTests

import XCTest
@testable import Orttaai

final class ExpressEngineTests: XCTestCase {

    private func version(_ major: Int, _ minor: Int, _ patch: Int = 0) -> OperatingSystemVersion {
        OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
    }

    func testExpressIsHiddenBelowMacOS15() {
        XCTAssertFalse(ExpressEngine.isSupported(on: version(14, 6)))
        XCTAssertFalse(ExpressEngine.isSupported(on: version(14, 7, 6)))
    }

    func testExpressIsAvailableFromMacOS15() {
        XCTAssertTrue(ExpressEngine.isSupported(on: version(15, 0)))
        XCTAssertTrue(ExpressEngine.isSupported(on: version(26, 1)))
    }

    func testExpressCoreCoversFourteenLanguagesPlusAutoDetect() {
        XCTAssertEqual(ExpressModel.core.languages.count, 15)
        for language in ["auto", "en", "ar", "zh", "ja", "ko", "vi", "fr", "de", "es", "el"] {
            XCTAssertTrue(ExpressModel.core.supportsLanguage(language), language)
            XCTAssertTrue(ExpressEngine.supportsLanguage(language), language)
        }
        XCTAssertFalse(ExpressModel.core.supportsLanguage("yo"))
        XCTAssertFalse(ExpressModel.core.supportsLanguage("ru"))
    }

    func testExpressFluidCoversTwentyFiveLanguagesButNotAutoDetect() {
        XCTAssertEqual(ExpressModel.pro.languages.count, 25)
        for language in ["en", "fr", "de", "es", "uk", "mt"] {
            XCTAssertTrue(ExpressModel.pro.supportsLanguage(language), language)
        }
        XCTAssertFalse(ExpressModel.pro.supportsLanguage("auto"))
        XCTAssertFalse(ExpressModel.pro.supportsLanguage("ja"))
        XCTAssertEqual(ExpressModel.mini.languages, ["en"])
    }

    func testExpressModelIDsRoundTrip() {
        for model in ExpressModel.allCases {
            XCTAssertEqual(ExpressModel(modelID: model.modelID), model)
            XCTAssertTrue(ExpressEngine.isModelID(model.modelID))
        }
        XCTAssertEqual(ExpressEngine.modelID, ExpressModel.core.modelID)
        XCTAssertEqual(ExpressModel.defaultModel, .core)
        XCTAssertFalse(ExpressEngine.isModelID("openai_whisper-large-v3-v20240930"))
        XCTAssertEqual(ExpressModel.mini.productName, "Express Lite")
        XCTAssertEqual(ExpressModel.core.productName, "Express Core")
        XCTAssertEqual(ExpressModel.pro.productName, "Express Fluid")
        XCTAssertEqual(ExpressModel.core.attribution, "Cohere Transcribe 2.0 Nano by Cohere")
        XCTAssertEqual(ExpressModel.pro.attribution, "Fluid Speech Pro by FluidVoice")
    }

    func testFluidSpeechMiniLoadsAsUltra() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Express needs macOS 15") }
        XCTAssertEqual(String(describing: ExpressEngine.modelVersion), "ultra")
    }

    func testUnknownTokenBetweenLettersBecomesAnApostrophe() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Express needs macOS 15") }
        XCTAssertEqual(
            ExpressTranscriber.cleanedText("I<unk>ll send you the draft later this evening."),
            "I'll send you the draft later this evening."
        )
        XCTAssertEqual(ExpressTranscriber.cleanedText("Version <unk> ships today"), "Version ships today")
        XCTAssertEqual(ExpressTranscriber.cleanedText("Don't forget the plants."), "Don't forget the plants.")
    }

    func testDisplayNameForTheExpressModelID() {
        XCTAssertEqual(ModelManager.formatDisplayName(ExpressEngine.modelID), "Cohere Transcribe 2.0 Nano")
        XCTAssertEqual(ModelManager.formatDisplayName(ExpressModel.mini.modelID), "Fluid Speech Mini")
        XCTAssertEqual(ModelManager.formatDisplayName(ExpressModel.pro.modelID), "Fluid Speech Pro")
    }

    func testCohereAlignerStripsEdgePunctuationWithoutDroppingInternalCharacters() {
        XCTAssertEqual(CohereCTCAligner.stripEdgePunctuation("AI,"), "AI")
        XCTAssertEqual(CohereCTCAligner.stripEdgePunctuation("(Orttaai)."), "Orttaai")
        XCTAssertEqual(CohereCTCAligner.stripEdgePunctuation("I'm"), "I'm")
        XCTAssertEqual(CohereCTCAligner.stripEdgePunctuation("hands-free,"), "hands-free")
        XCTAssertEqual(CohereCTCAligner.stripEdgePunctuation("3.14."), "3.14")
        XCTAssertEqual(CohereCTCAligner.stripEdgePunctuation("—"), "")
    }

    func testCohereRepetitionGuardCatchesRunawayLoopsOnly() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Express needs macOS 15") }
        XCTAssertFalse(CohereSpeechEngine.hasTrailingRepetitionLoop([1, 2, 3, 4, 5, 6]))
        XCTAssertFalse(CohereSpeechEngine.hasTrailingRepetitionLoop([10, 20, 10, 20, 10, 20]))
        XCTAssertTrue(CohereSpeechEngine.hasTrailingRepetitionLoop([5, 7, 7, 7, 7]))
        XCTAssertTrue(CohereSpeechEngine.hasTrailingRepetitionLoop([1, 2, 3, 2, 3, 2, 3, 2, 3]))
    }
}
