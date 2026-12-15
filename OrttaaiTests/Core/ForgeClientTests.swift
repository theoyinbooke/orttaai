// ForgeClientTests.swift
// OrttaaiTests

import XCTest
@testable import Orttaai

@MainActor
final class ForgeClientTests: XCTestCase {
    func testForgeProviderDefaultsAndCapabilities() {
        let forge = LocalLLMProviderKind.forge
        XCTAssertEqual(forge.displayName, "Forge")
        XCTAssertEqual(forge.defaultEndpoint, "http://127.0.0.1:8080")
        XCTAssertTrue(forge.supportsModelInstall)
        XCTAssertTrue(forge.supportsThinkFlag)
        XCTAssertEqual(LocalLLM.client(for: .forge).providerKind, .forge)
        XCTAssertEqual(forge.recommendedEmbeddingName, "Qwen3-Embedding-0.6B")
        XCTAssertEqual(forge.recommendedEmbeddingDownload, "Qwen/Qwen3-Embedding-0.6B")
        XCTAssertEqual(forge.recommendedEmbeddingSize, "1.1 GB")
    }

    func testForgeRecommendedEmbeddingMatchesInstalledCopy() {
        XCTAssertEqual(
            LocalLLMProviderKind.forge.installedRecommendedEmbeddingModel(
                in: ["Qwen3-1.7B-4bit", "Qwen3-Embedding-0.6B"]
            ),
            "Qwen3-Embedding-0.6B"
        )
        XCTAssertNil(
            LocalLLMProviderKind.forge.installedRecommendedEmbeddingModel(in: ["Qwen3-1.7B-4bit"])
        )
    }

    func testForgeCuratedCatalogHasLocalIDsAndHuggingFaceSpecs() {
        let catalog = ForgeClient.curatedLibraryModels
        XCTAssertTrue(catalog.contains { $0.name == "Qwen3-1.7B-4bit" && $0.downloadSpec == "mlx-community/Qwen3-1.7B-4bit" })
        XCTAssertTrue(catalog.contains { $0.name == "Qwen3-Embedding-0.6B" && $0.downloadSpec == "Qwen/Qwen3-Embedding-0.6B" })
        XCTAssertNotNil(ForgeClient.catalogSize(of: "Qwen3-1.7B-4bit"))
        XCTAssertNotNil(ForgeClient.catalogSize(of: "mlx-community/Qwen3-1.7B-4bit"))
        XCTAssertEqual(LocalModelDownloader.sizeText(for: "Qwen/Qwen3-Embedding-0.6B", provider: .forge), "1.1 GB")
    }

    func testForgeRefusesCloudEndpoints() async {
        let health = await ForgeClient().checkHealth(baseURLString: "https://api.openai.com", timeoutMs: 200)
        let reachable = health.isReachable
        let message = health.message
        XCTAssertFalse(reachable)
        XCTAssertTrue(message.contains("own hardware"), message)
    }

    func testForgeEndpointWithoutPortMeansForgePort() {
        XCTAssertEqual(ForgeClient.normalizedEndpoint(""), "http://127.0.0.1:8080")
        XCTAssertEqual(ForgeClient.normalizedEndpoint("   "), "http://127.0.0.1:8080")
        XCTAssertEqual(ForgeClient.normalizedEndpoint("http://127.0.0.1"), "http://127.0.0.1:8080")
        XCTAssertEqual(ForgeClient.normalizedEndpoint(" http://localhost "), "http://localhost:8080")
        XCTAssertEqual(ForgeClient.normalizedEndpoint("http://[::1]"), "http://[::1]:8080")
        XCTAssertEqual(ForgeClient.normalizedEndpoint("http://mac-studio.local/forge"), "http://mac-studio.local:8080/forge")
        XCTAssertEqual(ForgeClient.normalizedEndpoint("http://localhost:9090"), "http://localhost:9090")
        XCTAssertEqual(ForgeClient.normalizedEndpoint("https://forge.example"), "https://forge.example")
    }

    func testForgeRecognizesOnlyItsOwnHealthVersion() {
        XCTAssertTrue(ForgeClient.isForgeVersion("forge-4.1.1"))
        XCTAssertTrue(ForgeClient.isForgeVersion(" Forge-4.2.0 "))
        XCTAssertFalse(ForgeClient.isForgeVersion(""))
        // llama.cpp's llama-server, which also defaults to port 8080.
        XCTAssertFalse(ForgeClient.isForgeVersion("b6123"))
        XCTAssertFalse(ForgeClient.isForgeVersion("0.12.3"))
    }

    func testForgePullsOnlyHuggingFaceRepos() {
        XCTAssertEqual(ForgeClient.pullSpec(for: "Qwen3-1.7B-4bit"), "mlx-community/Qwen3-1.7B-4bit")
        XCTAssertEqual(ForgeClient.pullSpec(for: "qwen3-embedding-0.6b"), "Qwen/Qwen3-Embedding-0.6B")
        XCTAssertEqual(ForgeClient.pullSpec(for: "mlx-community/Qwen3-1.7B-4bit"), "mlx-community/Qwen3-1.7B-4bit")
        XCTAssertEqual(ForgeClient.pullSpec(for: "unsloth/gemma-3-1b-it-GGUF"), "unsloth/gemma-3-1b-it-GGUF")
        // Ollama library names have no Forge equivalent.
        XCTAssertNil(ForgeClient.pullSpec(for: "gemma4:e2b"))
        XCTAssertNil(ForgeClient.pullSpec(for: "nomic-embed-text"))
        XCTAssertNil(ForgeClient.pullSpec(for: "  "))
    }

    func testForgeDownloadRefusesOllamaLibraryNamesBeforeAnyRequest() async {
        do {
            try await ForgeClient().downloadModel(
                baseURLString: "http://127.0.0.1:9",
                model: "gemma4:e2b",
                onProgress: { _ in }
            )
            XCTFail("Expected Forge to refuse an Ollama library name")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Hugging Face"), error.localizedDescription)
        }
    }

    func testForgeOtherServerMessageNamesTheAddress() {
        let message = ForgeClient.otherServerMessage(endpoint: "http://127.0.0.1:8080")
        XCTAssertTrue(message.contains("not Forge"), message)
        XCTAssertTrue(message.contains("http://127.0.0.1:8080"), message)
    }

    func testForgeServiceManagerParsesLoopbackEndpointsOnly() {
        let defaultLoopback = ForgeServiceManager.loopbackHostAndPort(from: "http://127.0.0.1:8080")
        XCTAssertEqual(defaultLoopback?.host, "127.0.0.1")
        XCTAssertEqual(defaultLoopback?.port, 8080)

        let customPort = ForgeServiceManager.loopbackHostAndPort(from: "http://localhost:9090")
        XCTAssertEqual(customPort?.host, "127.0.0.1")
        XCTAssertEqual(customPort?.port, 9090)

        let ipv6Loopback = ForgeServiceManager.loopbackHostAndPort(from: "http://[::1]:8081")
        XCTAssertEqual(ipv6Loopback?.host, "::1")
        XCTAssertEqual(ipv6Loopback?.port, 8081)

        XCTAssertNil(ForgeServiceManager.loopbackHostAndPort(from: "http://192.168.1.50:8080"))
        XCTAssertNil(ForgeServiceManager.loopbackHostAndPort(from: "http://mac-studio.local:8080"))
    }

    func testForgeReleaseIsPinnedToThePublicBinariesRepo() {
        XCTAssertEqual(ForgeServiceManager.releaseVersion, "4.2.0")
        XCTAssertEqual(ForgeServiceManager.releaseURL.host, "github.com")
        XCTAssertTrue(
            ForgeServiceManager.releaseURL.path.hasPrefix("/theoyinbooke/forge-releases/releases/download/v\(ForgeServiceManager.releaseVersion)/"),
            ForgeServiceManager.releaseURL.absoluteString
        )
        XCTAssertEqual(ForgeServiceManager.releaseSHA256.count, 64)
    }

    func testForgeThinkingBudgetReservesAnswerHeadroom() {
        XCTAssertNil(ForgeClient.thinkingBudget(for: 1_800, think: nil))
        XCTAssertNil(ForgeClient.thinkingBudget(for: 1_800, think: false))
        XCTAssertNil(ForgeClient.thinkingBudget(for: 48, think: true))
        XCTAssertEqual(ForgeClient.thinkingBudget(for: 1_800, think: true), 1_080)
        XCTAssertEqual(ForgeClient.thinkingBudget(for: 220, think: true), 132)
        XCTAssertEqual(ForgeClient.thinkingBudget(for: 20_000, think: true), 9_600)
    }

    func testMigrationPicksForgeWhenOnlyForgeAnswers() {
        let decision = LocalAIMigration.decideProvider(
            storedRaw: "codex",
            installed: [.ollama: nil, .lmStudio: nil, .forge: ["Qwen3-1.7B-4bit"]]
        )
        XCTAssertEqual(decision, .init(provider: .forge, switched: true))
    }
}
