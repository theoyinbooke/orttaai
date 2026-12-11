// ExpressModelStoreTests.swift
// OrttaaiTests

import CryptoKit
import XCTest
@testable import Orttaai

final class ExpressModelStoreTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDownWithError() throws {
        for directory in directories {
            try? FileManager.default.removeItem(at: directory)
        }
        directories = []
    }

    private func makeDirectory() throws -> URL {
        let directory = try ModelProbeTestSupport.makeTemporaryDirectory()
        directories.append(directory)
        return directory
    }

    /// A small stand-in repository: real files with real checksums.
    private func makePackage(_ contents: [String: String]) throws -> (source: URL, package: ExpressModelPackage) {
        let source = try makeDirectory()
        var files: [ExpressModelPackage.File] = []
        for (path, text) in contents.sorted(by: { $0.key < $1.key }) {
            let url = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = Data(text.utf8)
            try data.write(to: url)
            let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let localPath = path.replacingOccurrences(of: "JointDecision.mlmodelc/", with: "JointDecisionv3.mlmodelc/")
            files.append(.init(remotePath: path, localPath: localPath, size: Int64(data.count), sha256: sha))
        }
        let package = ExpressModelPackage(
            name: "Test Model",
            repository: "TestOrg/test-model",
            revision: String(repeating: "a", count: 40),
            files: files
        )
        return (source, package)
    }

    func testSpeechManifestCoversEveryComponentFluidAudioLoads() {
        let localPaths = Set(ExpressModelStore.speech.files.map(\.localPath))
        for component in ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"] {
            XCTAssertTrue(
                localPaths.contains("\(component).mlmodelc/weights/weight.bin"),
                "\(component) weights missing from the manifest"
            )
        }
        XCTAssertTrue(localPaths.contains("parakeet_vocab.json"))
        XCTAssertFalse(localPaths.contains { $0.hasPrefix("JointDecision.mlmodelc/") })
        XCTAssertEqual(ExpressModelStore.speech.files.count, localPaths.count, "duplicate paths")
        XCTAssertEqual(ExpressModelStore.speech.totalBytes, 252_730_493)
    }

    func testProManifestCoversEveryComponentFluidAudioLoads() {
        let package = ExpressModelStore.speechPro
        let localPaths = Set(package.files.map(\.localPath))
        for component in ["Preprocessor", "Encoder", "Decoder", "JointDecisionv3"] {
            XCTAssertTrue(
                localPaths.contains("\(component).mlmodelc/weights/weight.bin"),
                "\(component) weights missing from the manifest"
            )
        }
        XCTAssertTrue(localPaths.contains("parakeet_vocab.json"))
        XCTAssertTrue(localPaths.contains("LICENSE"))
        XCTAssertTrue(localPaths.contains("NOTICE"))
        XCTAssertFalse(localPaths.contains { $0.hasPrefix("JointDecision.mlmodelc/") })
        XCTAssertEqual(package.files.count, localPaths.count, "duplicate paths")
        XCTAssertEqual(package.totalBytes, 652_324_639)
        XCTAssertNotEqual(
            ExpressModelStore.folder(for: package, in: URL(fileURLWithPath: "/m")),
            ExpressModelStore.folder(for: ExpressModelStore.speech, in: URL(fileURLWithPath: "/m"))
        )
    }

    func testCoreManifestCoversEveryComponentCohereLoads() {
        let package = ExpressModelStore.speechCore
        let localPaths = Set(package.files.map(\.localPath))
        for required in [
            "CohereEncoder_int8.mlmodelc/weights/weight.bin",
            "CohereDecoder_int8.mlmodelc/weights/weight.bin",
            "vocab.json",
            "alignment_vocab.json",
            "mel_filters_128x257_f32.bin",
            "cohere_manifest.json",
            "README.md",
        ] {
            XCTAssertTrue(localPaths.contains(required), "\(required) missing from Core manifest")
        }
        XCTAssertEqual(package.files.count, localPaths.count, "duplicate paths")
        XCTAssertEqual(package.totalBytes, 462_727_240)
        XCTAssertEqual(package.revision.count, 40)
    }

    func testEachModelInstallsItsSpeechPackageAndWordBoost() {
        XCTAssertEqual(ExpressModelStore.packages(for: .mini).map(\.name), ["Fluid Speech Mini", "Parakeet CTC 110M"])
        XCTAssertEqual(ExpressModelStore.packages(for: .core).map(\.name), ["Cohere Transcribe 2.0 Nano", "Parakeet CTC 110M"])
        XCTAssertEqual(ExpressModelStore.packages(for: .pro).map(\.name), ["Fluid Speech Pro", "Parakeet CTC 110M"])
        XCTAssertEqual(ExpressModelStore.packages, ExpressModelStore.packages(for: .core))
        XCTAssertEqual(Set(ExpressModelStore.allPackages.map(\.repository)).count, 4)
    }

    func testWordBoostManifestCoversWhatTheCTCLoaderReads() {
        let localPaths = Set(ExpressModelStore.wordBoost.files.map(\.localPath))
        for required in [
            "MelSpectrogram.mlmodelc/weights/weight.bin",
            "AudioEncoder.mlmodelc/weights/weight.bin",
            "vocab.json",
            "tokenizer.json",
        ] {
            XCTAssertTrue(localPaths.contains(required), "\(required) missing from the manifest")
        }
        XCTAssertEqual(ExpressModelStore.wordBoost.totalBytes, 102_810_906)
        XCTAssertEqual(ExpressModelStore.totalBytes, 462_727_240 + 102_810_906)
    }

    func testPackagesArePinnedToFullCommitHashes() {
        for package in ExpressModelStore.allPackages + [ExpressModelStore.s1Mini, ExpressModelStore.polishProV3, ExpressModelStore.voiceDetector] {
            XCTAssertEqual(package.revision.count, 40, "\(package.name) must be pinned to a full commit hash")
            XCTAssertTrue(package.sourceBase.absoluteString.contains(package.revision))
        }
    }

    func testPolishProV3ManifestPinsPublishedHuggingFaceGGUF() {
        let pkg = ExpressModelStore.polishProV3
        XCTAssertEqual(pkg.repository, "theoyinbooke/orttakey-polish-pro-GGUF")
        XCTAssertEqual(pkg.revision, "0edce449469e73134d128a5a61271a631f768d7e")
        XCTAssertEqual(pkg.files.first?.localPath, BuiltInPolishModel.polishProV3.fileName)
        XCTAssertEqual(pkg.files.first?.size, 291_122_848)
        XCTAssertEqual(pkg.files.first?.sha256, "e58b6eb7c2f2cb9a27ad83b7483d2a4cde373229b8db40518e2f24abe33a5fe7")
    }

    func testFoldersSitBesideWhisperModelsInTheStorageBase() {
        let base = URL(fileURLWithPath: "/Volumes/Models", isDirectory: true)
        XCTAssertEqual(
            ExpressModelStore.folder(for: ExpressModelStore.speech, in: base).path,
            "/Volumes/Models/models/FluidVoice-Labs/fluid-speech-mini-coreml"
        )
        XCTAssertEqual(
            ExpressModelStore.folder(for: ExpressModelStore.speechCore, in: base).path,
            "/Volumes/Models/models/theoyinbooke/cohere-transcribe-2.0-nano-coreml"
        )
        XCTAssertEqual(
            ExpressModelStore.folder(for: ExpressModelStore.wordBoost, in: base).path,
            "/Volumes/Models/models/FluidInference/parakeet-ctc-110m-coreml"
        )
    }

    func testInstallVerifiesAndMovesThePackageIntoPlace() async throws {
        let (source, package) = try makePackage([
            "Encoder.mlmodelc/weights/weight.bin": "encoder",
            "JointDecision.mlmodelc/weights/weight.bin": "joint",
            "parakeet_vocab.json": "{}",
        ])
        let base = try makeDirectory()
        XCTAssertFalse(ExpressModelStore.isInstalled(package, in: base))

        let progressValues = ProgressRecorder()
        try await ExpressModelStore.install(package, into: base, sourceBase: source) { progressValues.record($0) }

        XCTAssertTrue(ExpressModelStore.isInstalled(package, in: base))
        let folder = ExpressModelStore.folder(for: package, in: base)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("JointDecisionv3.mlmodelc/weights/weight.bin").path
        ))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["test-model"], "no staging folder may remain")
        XCTAssertEqual(progressValues.last, 1)
    }

    func testChecksumMismatchInstallsNothing() async throws {
        let (source, good) = try makePackage(["Encoder.mlmodelc/weights/weight.bin": "encoder"])
        let file = good.files[0]
        let corrupted = ExpressModelPackage(
            name: good.name,
            repository: good.repository,
            revision: good.revision,
            files: [.init(remotePath: file.remotePath, localPath: file.localPath, size: file.size, sha256: String(repeating: "0", count: 64))]
        )
        let base = try makeDirectory()

        do {
            try await ExpressModelStore.install(corrupted, into: base, sourceBase: source) { _ in }
            XCTFail("a corrupted file must not install")
        } catch let error as ExpressModelStoreError {
            XCTAssertEqual(error, .verificationFailed(file: "Encoder.mlmodelc/weights/weight.bin"))
        }
        let parent = ExpressModelStore.folder(for: corrupted, in: base).deletingLastPathComponent()
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        XCTAssertTrue(contents.isEmpty, "neither the package nor a staging folder may remain: \(contents)")
    }

    func testRemoveDeletesOnlyTheExpressFolders() async throws {
        let base = try makeDirectory()
        let whisper = ModelProbeTestSupport.repositoryRoot(under: base)
        try FileManager.default.createDirectory(at: whisper, withIntermediateDirectories: true)
        for package in ExpressModelStore.packages {
            try FileManager.default.createDirectory(
                at: ExpressModelStore.folder(for: package, in: base),
                withIntermediateDirectories: true
            )
        }

        try await ExpressModelStore.remove(from: base)

        for package in ExpressModelStore.packages {
            XCTAssertFalse(FileManager.default.fileExists(atPath: ExpressModelStore.folder(for: package, in: base).path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: whisper.path))
    }

    func testSourceBaseHonorsHFEndpointMirrorForManagedDevices() {
        let suiteName = "com.orttaai.tests.hfendpoint.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let envURL = ExpressModelPackage.resolvedSourceBase(
            repository: "theoyinbooke/orttakey-polish-pro-GGUF",
            revision: String(repeating: "a", count: 40),
            environment: ["HF_ENDPOINT": "https://hf-mirror.corp.internal/"],
            defaults: defaults
        )
        XCTAssertEqual(
            envURL.absoluteString,
            "https://hf-mirror.corp.internal/theoyinbooke/orttakey-polish-pro-GGUF/resolve/\(String(repeating: "a", count: 40))/"
        )

        defaults.set("https://proxy.example.org", forKey: "huggingFaceMirrorURL")
        let defaultsURL = ExpressModelPackage.resolvedSourceBase(
            repository: "theoyinbooke/orttakey-polish-pro-GGUF",
            revision: String(repeating: "b", count: 40),
            environment: [:],
            defaults: defaults
        )
        XCTAssertEqual(
            defaultsURL.absoluteString,
            "https://proxy.example.org/theoyinbooke/orttakey-polish-pro-GGUF/resolve/\(String(repeating: "b", count: 40))/"
        )
    }

    func testDownloaderResumesPartialBytesWithRangeAndRetriesTransient503() async throws {
        let payload = Data("0123456789abcdefghijklmnopqrstuvwxyz".utf8)
        let base = try makeDirectory()
        let dest = base.appendingPathComponent("model.gguf")
        let part = dest.appendingPathExtension("part")
        // Pre-seed the first 10 bytes to simulate a previous interrupted download.
        try payload.prefix(10).write(to: part)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDownloadURLProtocol.self]
        let attempts = AttemptCounter()
        MockDownloadURLProtocol.setHandler { request in
            let count = attempts.increment()
            if count == 1 {
                let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, Data())
            }
            let range = request.value(forHTTPHeaderField: "Range")
            XCTAssertEqual(range, "bytes=10-")
            XCTAssertFalse(request.assumesHTTP3Capable)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/octet-stream"]
            )!
            return (response, Data(payload.dropFirst(10)))
        }
        defer { MockDownloadURLProtocol.clearHandler() }

        let downloader = ExpressFileDownloader(configuration: config, stallTimeout: 5, maxAttempts: 3)
        defer { downloader.invalidate() }
        try await downloader.fetchWithRetry(
            URL(string: "https://huggingface.co/theoyinbooke/test/resolve/main/model.gguf")!,
            to: dest,
            expectedSize: Int64(payload.count),
            fileLabel: "model.gguf",
            onBytes: { _ in }
        )

        XCTAssertEqual(try Data(contentsOf: dest), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path))
        XCTAssertEqual(attempts.value, 2)
    }

    func testDownloaderRejectsCaptivePortalHTMLWithoutRetrying() async throws {
        let base = try makeDirectory()
        let dest = base.appendingPathComponent("weight.bin")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDownloadURLProtocol.self]
        let attempts = AttemptCounter()
        MockDownloadURLProtocol.setHandler { request in
            _ = attempts.increment()
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/html; charset=utf-8"]
            )!
            return (response, Data("<html><body>Corporate Login</body></html>".utf8))
        }
        defer { MockDownloadURLProtocol.clearHandler() }

        let downloader = ExpressFileDownloader(configuration: config, stallTimeout: 5, maxAttempts: 4)
        defer { downloader.invalidate() }
        do {
            try await downloader.fetchWithRetry(
                URL(string: "https://us.aws.cdn.hf.co/model/weight.bin")!,
                to: dest,
                expectedSize: 1024,
                fileLabel: "weight.bin",
                onBytes: { _ in }
            )
            XCTFail("HTML captive portal response must be rejected")
        } catch let error as ExpressModelStoreError {
            guard case .blockedByNetwork(let file, let host, _) = error else {
                return XCTFail("Expected blockedByNetwork, got \(error)")
            }
            XCTAssertEqual(file, "weight.bin")
            XCTAssertEqual(host, "us.aws.cdn.hf.co")
        }
        XCTAssertEqual(attempts.value, 1, "captive portal HTML block must fail fast without retrying")
    }
}

private final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class MockDownloadURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    private static var handler: Handler?

    static func setHandler(_ newHandler: @escaping Handler) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    static func clearHandler() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let current = Self.handler
        Self.lock.unlock()
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (response, data) = current(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    func record(_ value: Double) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var last: Double? {
        lock.lock()
        defer { lock.unlock() }
        return values.last
    }
}
