// BuiltInPolishDriveTests.swift
// OrttaaiTests
//
// Built-in Polish when the drive holding its model is missing or never
// answers: the dictation keeps its unpolished text. The drive is a stand-in;
// no real one is touched.

import XCTest
@testable import Orttaai

@MainActor
final class BuiltInPolishDriveTests: XCTestCase {
    private struct Rules: TextProcessor {
        func process(_ input: TextProcessorInput) async throws -> TextProcessorOutput {
            TextProcessorOutput(text: "Rules text of \(input.rawTranscript)", changes: [])
        }
        func isAvailable() -> Bool { true }
    }

    private let keys = ["localLLMPolishEnabled", "polishEngine"]
    private var savedDefaults: [String: Any] = [:]

    override func setUp() async throws {
        SharedDefaultsLock.acquire()
        for key in keys { savedDefaults[key] = UserDefaults.standard.object(forKey: key) }
    }

    override func tearDown() async throws {
        for key in keys { UserDefaults.standard.set(savedDefaults[key], forKey: key) }
        SharedDefaultsLock.release()
    }

    private func dictate(drive: @escaping @Sendable () throws -> ModelStorageAccess) async throws -> String {
        var probes = ModelStorageProbes.live
        probes.beginAccess = { _, _ in try drive() }
        let settings = AppSettings()
        settings.localLLMPolishEnabled = true
        settings.polishEngine = PolishEngineChoice.polishProV3.rawValue
        let processor = S1MiniPolishProcessor(
            baseProcessor: Rules(),
            settings: settings,
            controller: S1MiniPolishController(
                locator: ModelDirectoryLocator(probes: probes, probeTimeout: 0.2, notificationCenter: NotificationCenter())
            )
        )
        return try await processor.process(
            TextProcessorInput(rawTranscript: "the words that were said", targetApp: nil, mode: .raw)
        ).text
    }

    func testMissingDriveKeepsTheUnpolishedText() async throws {
        let text = try await dictate { throw CocoaError(.fileNoSuchFile) }

        XCTAssertEqual(text, "Rules text of the words that were said")
    }

    func testDriveThatNeverAnswersKeepsTheUnpolishedText() async throws {
        let answer = DispatchSemaphore(value: 0)
        defer { answer.signal() }

        let text = try await dictate {
            answer.wait()
            throw CocoaError(.fileReadUnknown)
        }

        XCTAssertEqual(text, "Rules text of the words that were said")
    }
}
