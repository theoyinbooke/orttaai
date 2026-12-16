// CoachNaturalVoiceTests.swift
// OrttaaiTests
//
// Coach's scene partners and notes speak through Phonon 13.3M once the verified
// 33.7 MB Core ML bundle is installed; everyone else, and everyone before then,
// uses the Mac's own voice.

import CoachCore
import CryptoKit
import XCTest
@testable import Orttaai

@MainActor
final class CoachNaturalVoiceTests: XCTestCase {
    private static let curatedPhonon13mVoices: Set<String> = [
        "Harper", "Zoey", "Juniper", "Easton", "Preston", "Micah",
        "Freya", "Imogen", "Lottie", "Teddy", "Edwin", "Hugh",
    ]

    func testEveryScenePartnerHasACalibratedPhonon13mVoice() {
        for scene in CoachScene.all {
            let preset = CoachNaturalVoice.voicePreset(for: scene.partnerName)
            XCTAssertNotNil(preset, "\(scene.partnerName) would fall back to the Mac's voice")
            if let preset {
                XCTAssertTrue(
                    Self.curatedPhonon13mVoices.contains(preset.voiceID),
                    "\(scene.partnerName) maps to unknown voice \(preset.voiceID)"
                )
                XCTAssertGreaterThan(preset.gain, 0.4)
                XCTAssertLessThan(preset.gain, 1.5)
            }
        }
        // Custom scenes ("Jordan") and Coach notes read-aloud also have calibrated voices.
        let custom = CoachScene.custom(situation: "Tell a client launch moved to Monday")
        XCTAssertNotNil(CoachNaturalVoice.voicePreset(for: custom.partnerName))
        XCTAssertNotNil(CoachNaturalVoice.voicePreset(for: CoachNaturalVoice.defaultNoteSpeaker))
    }

    func testEveryMappedSpeakerMatchesAKnownScenePartner() {
        var allowed = Set(CoachScene.all.map { $0.partnerName.lowercased() })
        allowed.insert(CoachScene.custom(situation: "Test").partnerName.lowercased())
        for speaker in CoachNaturalVoice.presetVoices.keys {
            XCTAssertTrue(allowed.contains(speaker), "\(speaker) isn't a scene partner")
        }
    }

    func testOnlyMappedSpeakersWithInstalledBundleCanSpeak() {
        let voice = CoachNaturalVoice.shared
        XCTAssertEqual(voice.downloadSize, "about 34 MB")
        if voice.state == .ready {
            XCTAssertTrue(voice.canSpeak(as: "Ola"))
            XCTAssertTrue(voice.canSpeak(as: "Atlas"))
            XCTAssertTrue(voice.canSpeak(as: "Priya"))
            XCTAssertTrue(voice.canSpeak(as: "Jordan"))
        } else if voice.state == .notInstalled {
            XCTAssertFalse(voice.canSpeak(as: "Ola"))
            XCTAssertFalse(voice.canSpeak(as: "Atlas"))
        }
        XCTAssertFalse(voice.canSpeak(as: "Someone else"))
    }

    func testTheModelLivesInItsOwnFolderUnderTheModelFolder() {
        let base = URL(fileURLWithPath: "/tmp/models", isDirectory: true)
        XCTAssertEqual(CoachNaturalVoice.folder(in: base).path, "/tmp/models/Coach voices")
        XCTAssertEqual(
            CoachNaturalVoice.publishedDirectory(in: base).path,
            "/tmp/models/Coach voices/\(CoachNaturalVoice.BundleSpec.publishedFolderName)"
        )
    }

    func testLevelerFadesOnsetAndSoftLimitsPeaks() {
        let leveler = CoachNaturalVoice.Leveler(gain: 2.0)
        var input = [Float](repeating: 0.25, count: 300)
        input[248] = 0.50 // 1.0 after gain — mid-knee soft compression strictly below ceiling
        input[249] = -0.50
        input[250] = 1.50 // 3.0 after gain — saturates smoothly at ceiling without exceeding it
        input[251] = -1.50
        let out = leveler.apply(input)
        XCTAssertEqual(out.count, 300)
        XCTAssertEqual(out[0], 0.0, accuracy: 1e-6, "First sample fades from zero to avoid onset click")
        XCTAssertGreaterThan(out[100], 0.2)
        XCTAssertLessThan(out[100], 0.5)
        XCTAssertEqual(out[200], 0.5, accuracy: 1e-5, "Steady-state gain below knee is linear")
        XCTAssertGreaterThan(out[248], CoachNaturalVoice.Leveler.knee)
        XCTAssertLessThan(out[248], CoachNaturalVoice.Leveler.ceiling)
        XCTAssertLessThan(out[249], -CoachNaturalVoice.Leveler.knee)
        XCTAssertGreaterThan(out[249], -CoachNaturalVoice.Leveler.ceiling)
        XCTAssertLessThanOrEqual(out[250], CoachNaturalVoice.Leveler.ceiling)
        XCTAssertGreaterThanOrEqual(out[251], -CoachNaturalVoice.Leveler.ceiling)
    }

    func testManifestVerificationAndCompletenessChecks() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("coach-phonon-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        func writeFile(_ relPath: String, data: Data) throws -> (String, Int, String) {
            let url = tempRoot.appendingPathComponent(relPath)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return (relPath, data.count, digest)
        }

        // 1. Build a valid uncompiled staging layout & verify manifest SHA-256.
        var manifestEntries: [[String: Any]] = []
        for (rel, payload) in [
            ("flow-c1200.mlpackage/Manifest.json", Data("{\"pkg\":1}".utf8)),
            ("mimi-c266.mlpackage/Manifest.json", Data("{\"pkg\":2}".utf8)),
            ("host.safetensors", Data(repeating: 7, count: 32)),
            ("tokenizer.json", Data("{}".utf8)),
        ] {
            let (p, sz, sha) = try writeFile(rel, data: payload)
            manifestEntries.append(["path": p, "size": sz, "sha256": sha])
        }
        for voiceID in Set(CoachNaturalVoice.voicePresets.values.map(\.voiceID)).sorted() {
            let (p, sz, sha) = try writeFile("voices/\(voiceID).safetensors", data: Data(repeating: 3, count: 16))
            manifestEntries.append(["path": p, "size": sz, "sha256": sha])
        }
        let manifestData = try JSONSerialization.data(withJSONObject: ["files": manifestEntries])
        try manifestData.write(to: tempRoot.appendingPathComponent("bundle.json"))

        XCTAssertNoThrow(try CoachNaturalVoice.verifyManifest(in: tempRoot, boundary: tempRoot))
        // Uncompiled raw .mlpackage must NOT be considered complete.
        XCTAssertFalse(CoachNaturalVoice.isComplete(tempRoot))

        // 2. Replace .mlpackage with compiled .mlmodelc directories.
        for stem in ["flow-c1200", "mimi-c266"] {
            try fm.removeItem(at: tempRoot.appendingPathComponent("\(stem).mlpackage"))
            _ = try writeFile("\(stem).mlmodelc/coremldata.bin", data: Data([1, 2, 3, 4]))
            _ = try writeFile("\(stem).mlmodelc/weights/weight.bin", data: Data([5, 6, 7, 8]))
        }
        XCTAssertTrue(CoachNaturalVoice.isComplete(tempRoot))

        // 3. Corrupt a file -> verifyManifest rejects checksum mismatch.
        try Data(repeating: 9, count: 32).write(to: tempRoot.appendingPathComponent("host.safetensors"))
        XCTAssertThrowsError(try CoachNaturalVoice.verifyManifest(in: tempRoot, boundary: tempRoot))
    }

    func testLegacyCleanupReclaimsOldVoiceFoldersWithoutTouchingActiveBundle() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("coach-legacy-cleanup-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let activeName = CoachNaturalVoice.BundleSpec.publishedFolderName
        let activeDir = root.appendingPathComponent(activeName, isDirectory: true)
        try fm.createDirectory(at: activeDir, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: activeDir.appendingPathComponent("bundle.json"))

        let legacyPaths = [
            "Models/pocket-tts/english/dummy",
            "phonon/phonon-31m-en/dummy",
            "installed.json",
            "phonon.json",
            "phonon-13.3m-oldrev/dummy",
            "Staging-phonon-13.3m-old/dummy",
        ]
        for rel in legacyPaths {
            let url = root.appendingPathComponent(rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("legacy".utf8).write(to: url)
        }

        CoachNaturalVoice.cleanupLegacyVoiceFiles(in: root, keeping: activeName)

        XCTAssertTrue(fm.fileExists(atPath: activeDir.appendingPathComponent("bundle.json").path))
        for top in ["Models", "phonon", "installed.json", "phonon.json", "phonon-13.3m-oldrev", "Staging-phonon-13.3m-old"] {
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(top).path), "\(top) should have been cleaned up")
        }
    }

    func testMakeWAVProducesValid24kHzMonoPCMHeader() {
        let wav = CoachNaturalVoice.makeWAV(samples: [0.0, 0.5, -0.5, 1.0])
        XCTAssertEqual(wav.count, 44 + 8)
        XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
    }
}
