// CoachNaturalVoice.swift
// Orttaai
//
// Natural voices for Coach's scene partners and notes, on this Mac, through
// Gradium's Phonon 13.3M Core ML bundle (xn-ptts 0.9.0) running on the Apple
// Neural Engine. The verified 33.7 MB bundle downloads once into the model
// folder; until then, and whenever it can't speak, Coach falls back to the
// Mac's own voice.

import AVFoundation
import Combine
import CoreML
import CryptoKit
import ExpressAudio
import Foundation
import Synchronization
import os

/// Type-erased handle over a persistent Phonon streaming session that yields
/// 80 ms Float32 PCM frames (24 kHz mono) as sentences are enqueued.
nonisolated final class CoachSpeechStream: Sendable {
    let frames: AsyncThrowingStream<[Float], Error>
    private let enqueueFn: @Sendable (String) -> Void
    private let finishFn: @Sendable () -> Void
    private let cancelFn: @Sendable () async -> Void

    init(
        frames: AsyncThrowingStream<[Float], Error>,
        enqueue: @escaping @Sendable (String) -> Void,
        finish: @escaping @Sendable () -> Void,
        cancel: @escaping @Sendable () async -> Void
    ) {
        self.frames = frames
        self.enqueueFn = enqueue
        self.finishFn = finish
        self.cancelFn = cancel
    }

    func enqueue(_ text: String) { enqueueFn(text) }
    func finish() { finishFn() }
    func cancel() async { await cancelFn() }
}

/// One voice in Coach's Phonon 13.3M bundle and its calibrated loudness gain
/// (measured on ANE FP16 output to match 0.11 RMS across voices).
nonisolated struct CoachVoicePreset: Equatable, Sendable {
    let voiceID: String
    let gain: Float
}

@MainActor
final class CoachNaturalVoice: ObservableObject {
    static let shared = CoachNaturalVoice()

    enum State: Equatable {
        case notInstalled
        case downloading(Double)
        case ready
        case failed(String)
    }

    nonisolated enum BundleSpec {
        static let modelID = "phonon-13.3m-en-coreml"
        static let revision = "69ad221909af44d07c33103d381fa853b632d3d7"
        static let publishedFolderName = "phonon-13.3m-\(revision.prefix(12))"
        static let stagingFolderName = "Staging-phonon-13.3m-\(revision.prefix(12))"
        static let archiveFolderName = "phonon-13.3m-en-coreml"
        static let archiveURL = URL(
            string: "https://github.com/theoyinbooke/phonon-coreml/releases/download/v0.9.0-13.3m/phonon-13.3m-en-coreml.zip"
        )!
        static let archiveSHA256 = "b78ef391d02ad2758faec21e5d723993f45a03810800f293a26e514ee44e0c92"
        static let downloadBytes: Int64 = 33_694_439
        static let sampleRate = 24_000
    }

    nonisolated enum InstallError: LocalizedError, Equatable {
        case badResponse(Int)
        case checksumMismatch(String)
        case missingFile(String)
        case extractionFailed(String)

        var errorDescription: String? {
            switch self {
            case .badResponse(let code):
                return "Download server returned HTTP \(code)."
            case .checksumMismatch(let name):
                return "Integrity check failed for \(name). Try downloading again."
            case .missingFile(let name):
                return "Voice bundle is missing \(name)."
            case .extractionFailed(let detail):
                return "Couldn't unpack voice bundle (\(detail))."
            }
        }
    }

    @Published private(set) var state: State = .notInstalled

    /// Calibrated Phonon 13.3M voices by Coach speaker key (lowercased).
    /// All 12 voices in `theoyinbooke/phonon-coreml` are Apache-2.0 (`gradium/phonon-voices`)
    /// with 0.0% WER and ANE-calibrated loudness gains matching 0.11 RMS.
    nonisolated static let voicePresets: [String: CoachVoicePreset] = [
        "atlas": CoachVoicePreset(voiceID: "Preston", gain: 0.74),
        "ola": CoachVoicePreset(voiceID: "Micah", gain: 0.91),
        "dami": CoachVoicePreset(voiceID: "Easton", gain: 0.87),
        "priya": CoachVoicePreset(voiceID: "Imogen", gain: 0.66),
        "sam": CoachVoicePreset(voiceID: "Juniper", gain: 0.95),
        "jordan": CoachVoicePreset(voiceID: "Harper", gain: 0.76),
    ]

    /// Voice IDs by Coach speaker key (lowercased).
    nonisolated static let presetVoices: [String: String] = voicePresets.mapValues(\.voiceID)

    /// Default voice for coach notes read-aloud when no specific scene partner is named.
    nonisolated static let defaultNoteSpeaker = "jordan"

    /// Phonon 13.3M uses Core ML 8 stateful models on macOS 15+.
    nonisolated static var presetsSupported: Bool { true }

    private var hasBundle = false
    /// Set if the runtime failed to load this launch; cleared on Try again / install.
    private var broken = false
    private var access: ModelStorageAccess?
    private var phononEngine: Phonon?
    private var currentVoiceID: String?
    private var loadTask: Task<Phonon?, Never>?
    private var generation: UInt64 = 0
    private var installTask: Task<Void, Never>?
    private var idleUnloadTask: Task<Void, Never>?
    private static let idleUnloadDelay: Duration = .seconds(300)

    init() {
        refresh()
    }

    nonisolated static func folder(in base: URL) -> URL {
        base.appendingPathComponent("Coach voices", isDirectory: true)
    }

    nonisolated static func publishedDirectory(in base: URL) -> URL {
        folder(in: base).appendingPathComponent(BundleSpec.publishedFolderName, isDirectory: true)
    }

    nonisolated static func voicePreset(for speaker: String) -> CoachVoicePreset? {
        voicePresets[speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// One-time download size shown in setup and Cast settings.
    var downloadSize: String {
        "about 34 MB"
    }

    /// The speaker has a calibrated Phonon 13.3M voice and the bundle is installed.
    func canSpeak(as speaker: String) -> Bool {
        guard Self.voicePreset(for: speaker) != nil else { return false }
        return hasBundle && !broken
    }

    func refresh() {
        if case .downloading = state { return }
        let published = Self.publishedDirectory(in: ModelStorageLocation.selectedDownloadBaseURL())
        hasBundle = Self.isComplete(published)
        state = hasBundle ? .ready : .notInstalled
    }

    /// Downloads, verifies, compiles, and validates Phonon 13.3M into the model
    /// folder, then reclaims any legacy Pocket TTS / Phonon 31M files.
    func install() async {
        if let existing = installTask {
            await existing.value
            return
        }
        broken = false
        state = .downloading(0)
        let task = Task<Void, Never> { @MainActor in
            defer { self.installTask = nil }
            do {
                let access = try ModelStorageLocation.beginAccess(createIfNeeded: true, requiresWrite: true)
                let root = Self.folder(in: access.url)
                let target = root.appendingPathComponent(BundleSpec.publishedFolderName, isDirectory: true)
                let staging = root.appendingPathComponent(BundleSpec.stagingFolderName, isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

                try await Self.installBundle(
                    root: root,
                    target: target,
                    staging: staging,
                    progress: { fraction in
                        Task { @MainActor in CoachNaturalVoice.shared.report(fraction) }
                    }
                )

                self.access = access
                self.hasBundle = true
                self.state = .ready
            } catch is CancellationError {
                self.refresh()
            } catch {
                Logger.model.error("Coach couldn't download Phonon 13.3M voices: \(error.localizedDescription, privacy: .public)")
                self.state = .failed(error.localizedDescription)
            }
        }
        installTask = task
        await task.value
    }

    private func report(_ fraction: Double) {
        guard case .downloading = state else { return }
        state = .downloading(min(1, max(0, fraction)))
    }

    func remove() {
        installTask?.cancel()
        installTask = nil
        unloadEngine()
        if let base = try? ModelStorageLocation.beginAccess(createIfNeeded: false, requiresWrite: true) {
            try? FileManager.default.removeItem(at: Self.folder(in: base.url))
        }
        access = nil
        hasBundle = false
        broken = false
        refresh()
    }

    private func unloadEngine() {
        generation &+= 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        loadTask?.cancel()
        loadTask = nil
        phononEngine = nil
        currentVoiceID = nil
    }

    /// Loads Phonon 13.3M on ANE and conditions the speaker's voice ahead of
    /// time so the opening line starts with minimal TTFA.
    func warmUp(_ speaker: String) async {
        guard let preset = Self.voicePreset(for: speaker), canSpeak(as: speaker) else { return }
        scheduleIdleUnload()
        guard let phonon = await prepareEngine() else { return }
        let gen = generation
        if currentVoiceID != preset.voiceID, phonon.voices.contains(preset.voiceID) {
            do {
                try await phonon.setVoice(preset.voiceID)
                if generation == gen {
                    currentVoiceID = preset.voiceID
                }
            } catch {
                Logger.model.error("Coach couldn't condition voice \(preset.voiceID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Opens a persistent streaming TTS session for `speaker`, yielding
    /// calibrated 80 ms 24 kHz Float32 PCM frames as sentences arrive.
    func openStream(as speaker: String) async -> CoachSpeechStream? {
        guard let preset = Self.voicePreset(for: speaker), canSpeak(as: speaker) else { return nil }
        scheduleIdleUnload()
        guard let phonon = await prepareEngine() else { return nil }

        let targetVoice = phonon.voices.contains(preset.voiceID)
            ? preset.voiceID
            : (phonon.voices.first ?? preset.voiceID)
        let gen = generation
        if currentVoiceID != targetVoice, phonon.voices.contains(targetVoice) {
            do {
                try await phonon.setVoice(targetVoice)
                guard generation == gen else { return nil }
                currentVoiceID = targetVoice
            } catch {
                Logger.model.error("Coach couldn't switch voice to \(targetVoice, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }

        let (sentenceStream, sentenceContinuation) = AsyncStream<String>.makeStream()
        let (frameStream, frameContinuation) = AsyncThrowingStream<[Float], Error>.makeStream()
        let gain = preset.gain

        let pump = Task.detached(priority: .userInitiated) {
            do {
                for await rawSentence in sentenceStream {
                    try Task.checkCancellation()
                    let text = rawSentence.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let leveler = Leveler(gain: gain)
                    try await phonon.speak(text) { chunk in
                        let leveled = leveler.apply(chunk)
                        if !leveled.isEmpty {
                            frameContinuation.yield(leveled)
                        }
                    }
                }
                frameContinuation.finish()
            } catch is CancellationError {
                frameContinuation.finish()
            } catch {
                frameContinuation.finish(throwing: error)
            }
        }

        frameContinuation.onTermination = { _ in
            sentenceContinuation.finish()
            pump.cancel()
        }

        return CoachSpeechStream(
            frames: frameStream,
            enqueue: { sentence in
                sentenceContinuation.yield(sentence)
            },
            finish: {
                sentenceContinuation.finish()
            },
            cancel: {
                sentenceContinuation.finish()
                pump.cancel()
                await pump.value
                frameContinuation.finish()
            }
        )
    }

    /// The line as 24 kHz 16-bit mono WAV in the speaker's voice, or nil.
    func speech(_ text: String, as speaker: String) async -> Data? {
        guard let preset = Self.voicePreset(for: speaker), canSpeak(as: speaker) else { return nil }
        scheduleIdleUnload()
        guard let phonon = await prepareEngine() else { return nil }
        let targetVoice = phonon.voices.contains(preset.voiceID)
            ? preset.voiceID
            : (phonon.voices.first ?? preset.voiceID)
        let gen = generation
        do {
            if currentVoiceID != targetVoice, phonon.voices.contains(targetVoice) {
                try await phonon.setVoice(targetVoice)
                guard generation == gen else { return nil }
                currentVoiceID = targetVoice
            }
            let leveler = Leveler(gain: preset.gain)
            let samples = leveler.apply(try await phonon.synthesize(text))
            guard !samples.isEmpty else { return nil }
            return Self.makeWAV(samples: samples, sampleRate: BundleSpec.sampleRate)
        } catch {
            Logger.model.error("Coach couldn't speak as \(speaker, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Reclaims ANE model weights after Coach has been quiet for 5 minutes.
    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.idleUnloadDelay)
            guard !Task.isCancelled, let self else { return }
            guard CoachCenter.shared.activeScene == nil, CoachCenter.shared.activeSession == nil else {
                self.scheduleIdleUnload()
                return
            }
            self.unloadEngine()
        }
    }

    /// Loads Phonon 13.3M once, deduplicating concurrent callers and discarding
    /// stale loads if `remove()` or idle unload happened in flight.
    private func prepareEngine() async -> Phonon? {
        if let phononEngine { return phononEngine }
        if let loadTask { return await loadTask.value }
        let gen = generation
        let task = Task<Phonon?, Never> {
            do {
                let access = try ModelStorageLocation.beginAccess(createIfNeeded: false, requiresWrite: false)
                let directory = Self.publishedDirectory(in: access.url)
                guard Self.isComplete(directory) else {
                    throw InstallError.missingFile("bundle.json")
                }
                let loaded = try await Phonon.load(
                    models: directory,
                    language: .english,
                    computeUnit: .neuralEngine
                )
                guard !Task.isCancelled, self.generation == gen else { return nil }
                self.access = access
                self.phononEngine = loaded
                self.currentVoiceID = loaded.voice
                return loaded
            } catch is CancellationError {
                return nil
            } catch {
                if self.generation == gen {
                    self.failed(error)
                }
                return nil
            }
        }
        loadTask = task
        let engine = await task.value
        if loadTask == task { loadTask = nil }
        return engine
    }

    private func failed(_ error: Error) {
        Logger.model.error("Coach's Phonon 13.3M voices didn't load: \(error.localizedDescription, privacy: .public)")
        broken = true
        state = .failed(error.localizedDescription)
    }

    // MARK: - Bundle Download, Verification, Compilation & Legacy Cleanup

    private nonisolated static func installBundle(
        root: URL,
        target: URL,
        staging: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let worker = Task.detached(priority: .utility) {
            let fm = FileManager.default
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)

            let unpacked = staging.appendingPathComponent("unpacked", isDirectory: true)
            let extractedBundle = unpacked.appendingPathComponent(BundleSpec.archiveFolderName, isDirectory: true)

            if !fm.fileExists(atPath: extractedBundle.appendingPathComponent("bundle.json").path) {
                let archiveFile = staging.appendingPathComponent("archive.zip")
                if !fm.fileExists(atPath: archiveFile.path) {
                    try await downloadArchive(from: BundleSpec.archiveURL, to: archiveFile) { fraction in
                        progress(fraction * 0.80)
                    }
                }
                try Task.checkCancellation()
                progress(0.82)

                let actualArchiveHash = try sha256(of: archiveFile)
                guard actualArchiveHash == BundleSpec.archiveSHA256 else {
                    try? fm.removeItem(at: archiveFile)
                    throw InstallError.checksumMismatch(BundleSpec.archiveURL.lastPathComponent)
                }

                let tempUnpacked = staging.appendingPathComponent("unpacked-tmp-\(UUID().uuidString)", isDirectory: true)
                defer { try? fm.removeItem(at: tempUnpacked) }
                try fm.createDirectory(at: tempUnpacked, withIntermediateDirectories: true)
                try extractZip(archiveFile, to: tempUnpacked)

                let tempBundle = tempUnpacked.appendingPathComponent(BundleSpec.archiveFolderName, isDirectory: true)
                guard fm.fileExists(atPath: tempBundle.appendingPathComponent("bundle.json").path) else {
                    throw InstallError.missingFile("bundle.json")
                }
                try? fm.removeItem(at: unpacked)
                try fm.moveItem(at: tempUnpacked, to: unpacked)
                try? fm.removeItem(at: archiveFile)
            }

            try Task.checkCancellation()
            progress(0.86)

            do {
                try verifyManifest(in: extractedBundle, boundary: staging)
            } catch {
                try? fm.removeItem(at: unpacked)
                throw error
            }

            // Compile inside a disposable working copy (APFS clone) so an
            // interrupted compile never mutates or poisons `unpacked`.
            let work = staging.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: work) }
            try fm.copyItem(at: extractedBundle, to: work)

            let packages = try fm.contentsOfDirectory(atPath: work.path)
                .filter { $0.hasSuffix(".mlpackage") }
                .sorted()
            for (idx, name) in packages.enumerated() {
                try Task.checkCancellation()
                let pkg = work.appendingPathComponent(name, isDirectory: true)
                let compiled = pkg.deletingPathExtension().appendingPathExtension("mlmodelc")
                let tempCompiled = try await MLModel.compileModel(at: pkg)
                if fm.fileExists(atPath: compiled.path) {
                    try fm.removeItem(at: compiled)
                }
                try fm.moveItem(at: tempCompiled, to: compiled)
                try fm.removeItem(at: pkg)
                let step = Double(idx + 1) / Double(max(1, packages.count))
                progress(0.86 + step * 0.09)
            }

            try storeDuplicatesOnce(in: work)
            guard isComplete(work) else {
                throw InstallError.missingFile("compiled Phonon model")
            }

            try Task.checkCancellation()
            progress(0.96)
            try publish(work, to: target, root: root)

            // Validate that Core ML / ANE actually loads the published bundle
            // before deleting staging or legacy ~700 MB voice folders.
            do {
                try Task.checkCancellation()
                _ = try await Phonon.load(
                    models: target,
                    language: .english,
                    computeUnit: .neuralEngine
                )
            } catch {
                try? fm.removeItem(at: target)
                throw error
            }

            try? fm.removeItem(at: staging)
            cleanupLegacyVoiceFiles(in: root, keeping: BundleSpec.publishedFolderName)
            progress(1.0)
        }

        try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    nonisolated static func verifyManifest(in directory: URL, boundary: URL) throws {
        struct Manifest: Decodable {
            struct Entry: Decodable {
                let path: String
                let sha256: String
            }
            let files: [Entry]
        }
        let manifestURL = directory.appendingPathComponent("bundle.json").resolvingSymlinksInPath()
        guard isInside(manifestURL, root: boundary),
              let data = try? Data(contentsOf: manifestURL),
              !data.isEmpty else {
            throw InstallError.missingFile("bundle.json")
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard !manifest.files.isEmpty else {
            throw InstallError.missingFile("bundle.json entries")
        }
        for entry in manifest.files.sorted(by: { $0.path < $1.path }) {
            let link = directory.appendingPathComponent(entry.path)
            let resolved = link.resolvingSymlinksInPath()
            guard isInside(resolved, root: boundary),
                  FileManager.default.fileExists(atPath: resolved.path) else {
                throw InstallError.missingFile(entry.path)
            }
            let digest = try sha256(of: resolved)
            guard digest == entry.sha256.lowercased() else {
                try? FileManager.default.removeItem(at: resolved)
                throw InstallError.checksumMismatch(entry.path)
            }
        }
    }

    /// Manifest-driven completeness check: every `.mlpackage` listed in
    /// `bundle.json` must be compiled to `.mlmodelc` (with `coremldata.bin` and
    /// `weights/weight.bin`) and the raw `.mlpackage` removed; every required
    /// non-voice file and every speaker preset voice must exist and be non-empty.
    nonisolated static func isComplete(_ directory: URL) -> Bool {
        struct Manifest: Decodable {
            struct Entry: Decodable {
                let path: String
                let size: Int64?
            }
            let files: [Entry]
        }
        let fm = FileManager.default
        let manifestURL = directory.appendingPathComponent("bundle.json").resolvingSymlinksInPath()
        guard isInside(manifestURL, root: directory),
              let data = try? Data(contentsOf: manifestURL),
              !data.isEmpty,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              !manifest.files.isEmpty else {
            return false
        }

        if let rootItems = try? fm.contentsOfDirectory(atPath: directory.path),
           rootItems.contains(where: { $0.hasSuffix(".mlpackage") }) {
            return false
        }

        var packageStems: Set<String> = []
        var nonVoiceFiles: [Manifest.Entry] = []
        var voiceSizes: [String: Int64] = [:]

        for entry in manifest.files {
            guard !entry.path.isEmpty else { return false }
            let first = entry.path.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            if first.hasSuffix(".mlpackage") {
                packageStems.insert(String(first.dropLast(".mlpackage".count)))
            } else if entry.path.hasPrefix("voices/") {
                if let size = entry.size { voiceSizes[entry.path] = size }
            } else {
                nonVoiceFiles.append(entry)
            }
        }

        guard !packageStems.isEmpty else { return false }
        for stem in packageStems {
            let compiled = directory.appendingPathComponent("\(stem).mlmodelc", isDirectory: true).resolvingSymlinksInPath()
            guard isInside(compiled, root: directory) else { return false }
            for required in ["coremldata.bin", "weights/weight.bin"] {
                let file = compiled.appendingPathComponent(required).resolvingSymlinksInPath()
                guard isInside(file, root: directory),
                      let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size > 0 else {
                    return false
                }
            }
        }

        for entry in nonVoiceFiles {
            let file = directory.appendingPathComponent(entry.path).resolvingSymlinksInPath()
            guard isInside(file, root: directory),
                  let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0 else {
                return false
            }
            if let expected = entry.size, Int64(size) != expected {
                return false
            }
        }

        for voiceID in Set(voicePresets.values.map(\.voiceID)) {
            let relPath = "voices/\(voiceID).safetensors"
            let file = directory.appendingPathComponent(relPath).resolvingSymlinksInPath()
            guard isInside(file, root: directory),
                  let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0 else {
                return false
            }
            if let expected = voiceSizes[relPath], Int64(size) != expected {
                return false
            }
        }

        return true
    }

    /// Removes legacy Pocket TTS (~520 MB), Phonon 31M (~175 MB), marker files,
    /// and older Phonon 13.3M revisions after the current bundle is live.
    nonisolated static func cleanupLegacyVoiceFiles(in root: URL, keeping activeFolderName: String) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        let legacyExact: Set<String> = [
            "Models",
            "phonon",
            "installed.json",
            "phonon.json",
        ]
        for name in items where name != activeFolderName {
            let shouldRemove = legacyExact.contains(name)
                || name.hasPrefix("phonon-")
                || name.hasPrefix("Staging-")
                || name.hasPrefix(".publishing-")
            if shouldRemove {
                try? fm.removeItem(at: root.appendingPathComponent(name))
            }
        }
    }

    private nonisolated static func publish(_ source: URL, to destination: URL, root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let temp = root.appendingPathComponent(".publishing-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        try fm.copyItem(at: source, to: temp)
        guard isComplete(temp) else {
            throw InstallError.missingFile("compiled Phonon model")
        }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var marked = temp
        try? marked.setResourceValues(resourceValues)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: temp, to: destination)
    }

    private nonisolated static func extractZip(_ archiveURL: URL, to destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archiveURL.path, destination.path]
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            let detail = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit \(process.terminationStatus)"
            throw InstallError.extractionFailed(detail.isEmpty ? "exit \(process.terminationStatus)" : detail)
        }
    }

    private nonisolated static func downloadArchive(
        from url: URL,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
            let destination: URL
            let expectedBytes: Int64
            let onProgress: @Sendable (Double) -> Void
            private let continuation = Mutex<CheckedContinuation<Void, Error>?>(nil)

            init(destination: URL, expectedBytes: Int64, onProgress: @escaping @Sendable (Double) -> Void) {
                self.destination = destination
                self.expectedBytes = expectedBytes
                self.onProgress = onProgress
            }

            func setContinuation(_ c: CheckedContinuation<Void, Error>) {
                continuation.withLock { $0 = c }
            }

            private func finish(_ result: Result<Void, Error>) {
                let c = continuation.withLock { current -> CheckedContinuation<Void, Error>? in
                    defer { current = nil }
                    return current
                }
                c?.resume(with: result)
            }

            func urlSession(
                _ session: URLSession,
                downloadTask: URLSessionDownloadTask,
                didWriteData bytesWritten: Int64,
                totalBytesWritten: Int64,
                totalBytesExpectedToWrite: Int64
            ) {
                let denom = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
                guard denom > 0 else { return }
                onProgress(min(1, max(0, Double(totalBytesWritten) / Double(denom))))
            }

            func urlSession(
                _ session: URLSession,
                downloadTask: URLSessionDownloadTask,
                didFinishDownloadingTo location: URL
            ) {
                if let http = downloadTask.response as? HTTPURLResponse,
                   !(200..<300).contains(http.statusCode) {
                    finish(.failure(InstallError.badResponse(http.statusCode)))
                    return
                }
                do {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: destination.path) {
                        try fm.removeItem(at: destination)
                    }
                    try fm.moveItem(at: location, to: destination)
                    finish(.success(()))
                } catch {
                    finish(.failure(error))
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                if let error {
                    finish(.failure(error))
                }
            }
        }

        let delegate = Delegate(destination: destination, expectedBytes: BundleSpec.downloadBytes, onProgress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let downloadTask = session.downloadTask(with: url)
        defer { session.finishTasksAndInvalidate() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                delegate.setContinuation(c)
                downloadTask.resume()
            }
        } onCancel: {
            downloadTask.cancel()
        }
    }

    private nonisolated static func storeDuplicatesOnce(in directory: URL, minimumBytes: Int = 1 << 20) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return }
        var bySize: [Int: [URL]] = [:]
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize, size >= minimumBytes else { continue }
            bySize[size, default: []].append(url)
        }
        for files in bySize.values where files.count > 1 {
            var originals: [String: URL] = [:]
            for file in files.sorted(by: { $0.path < $1.path }) {
                let digest = try sha256(of: file)
                guard let original = originals[digest] else {
                    originals[digest] = file
                    continue
                }
                let clone = file.deletingLastPathComponent().appendingPathComponent(".clone-\(UUID().uuidString)")
                try fm.copyItem(at: original, to: clone)
                _ = try fm.replaceItemAt(file, withItemAt: clone)
            }
        }
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = (try? handle.read(upToCount: 1 << 20)) ?? Data()
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func isInside(_ file: URL, root: URL) -> Bool {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let filePath = file.resolvingSymlinksInPath().standardizedFileURL.path
        if filePath == rootPath { return true }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return filePath.hasPrefix(prefix)
    }

    nonisolated static func makeWAV(samples: [Float], sampleRate: Int = BundleSpec.sampleRate) -> Data {
        let dataBytes = UInt32(samples.count * 2)
        let riffSize = UInt32(36) + dataBytes
        var out = Data(capacity: 44 + Int(dataBytes))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
        }
        out.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(UInt16(1)) // mono
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        out.append(contentsOf: "data".utf8)
        appendLE(dataBytes)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            let scaled = Int16((clamped * 32767.0).rounded())
            appendLE(scaled)
        }
        return out
    }

    // MARK: - Calibrated Loudness Leveler

    /// Applies each voice's calibrated gain, eases peaks above 0.85 softly
    /// toward 0.98 (never hard-clipping), and fades the first 8 ms in so
    /// streaming utterances never start with an onset click.
    nonisolated final class Leveler: Sendable {
        static let knee: Float = 0.85
        static let ceiling: Float = 0.98

        private let gain: Float
        private let played = Mutex(0)

        init(gain: Float) {
            self.gain = gain
        }

        func apply(_ samples: [Float]) -> [Float] {
            let count = samples.count
            guard count > 0 else { return [] }
            let start = played.withLock { playedCount in
                defer { playedCount += count }
                return playedCount
            }
            let fade = BundleSpec.sampleRate / 125 // 8 ms at 24 kHz (192 samples)
            let gain = self.gain
            return Array(unsafeUninitializedCapacity: count) { destination, initializedCount in
                samples.withUnsafeBufferPointer { source in
                    for index in 0..<count {
                        var value = Self.limited(source[index] * gain)
                        let position = start + index
                        if position < fade {
                            value *= Float(position) / Float(fade)
                        }
                        destination[index] = value
                    }
                }
                initializedCount = count
            }
        }

        static func limited(_ value: Float) -> Float {
            let magnitude = abs(value)
            guard magnitude > knee else { return value }
            let eased = knee + (ceiling - knee) * tanh((magnitude - knee) / (ceiling - knee))
            return value < 0 ? -eased : eased
        }
    }
}
