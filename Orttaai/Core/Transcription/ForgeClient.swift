// ForgeClient.swift
// Orttaai

import Foundation

/// Client for Forge (native Apple Silicon Metal 4.0 inference server).
/// Forge exposes Ollama-compatible `/api/*` endpoints alongside its own
/// `GET /health` endpoint and native Hugging Face `POST /api/pull` downloads.
actor ForgeClient: LocalLLMServing {
    nonisolated var providerKind: LocalLLMProviderKind { .forge }

    nonisolated static let curatedChatModels: [OllamaCatalogModel] = [
        OllamaCatalogModel(
            name: "Qwen3-1.7B-4bit",
            sizeBytes: 960_000_000,
            downloadSpec: "mlx-community/Qwen3-1.7B-4bit"
        ),
        OllamaCatalogModel(
            name: "LFM3-1.7B-MLX-4bit",
            sizeBytes: 960_000_000,
            downloadSpec: "mlx-community/LFM3-1.7B-MLX-4bit"
        ),
        OllamaCatalogModel(
            name: "gemma-4-e4b-it-4bit",
            sizeBytes: 4_800_000_000,
            downloadSpec: "mlx-community/gemma-4-e4b-it-4bit"
        ),
        OllamaCatalogModel(
            name: "Qwen4-35B-A3B-oQ4e-mtp",
            sizeBytes: 32_800_000_000,
            downloadSpec: "mlx-community/Qwen4-35B-A3B-oQ4e-mtp"
        ),
    ]

    nonisolated static let curatedEmbeddingModels: [OllamaCatalogModel] = [
        OllamaCatalogModel(
            name: "Qwen3-Embedding-0.6B",
            sizeBytes: 1_180_000_000,
            downloadSpec: "Qwen/Qwen3-Embedding-0.6B"
        ),
    ]

    nonisolated static var curatedLibraryModels: [OllamaCatalogModel] {
        curatedChatModels + curatedEmbeddingModels
    }

    nonisolated static func catalogSize(of model: String) -> Int64? {
        let target = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return nil }
        return curatedLibraryModels.first {
            $0.name.lowercased() == target || $0.downloadSpec.lowercased() == target
        }?.sizeBytes
    }

    /// What answered at a Forge address.
    enum ServerProbe: Sendable, Equatable {
        /// Forge, with its `/health` version (for example `forge-4.1.1`).
        case forge(version: String)
        /// A server that isn't Forge, such as llama.cpp's `llama-server`,
        /// which also defaults to port 8080.
        case otherServer
        /// Nothing answered, or the address isn't allowed.
        case unreachable(message: String)
    }

    /// Where Forge listens unless told otherwise.
    nonisolated static let defaultEndpoint = "http://127.0.0.1:8080"

    /// Forge reports `"version": "forge-<x.y.z>"` from `GET /health`.
    nonisolated static func isForgeVersion(_ version: String) -> Bool {
        version.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("forge")
    }

    /// The address to use for Forge. Forge listens on 8080 unless told
    /// otherwise, so an `http` address typed without a port means 8080, not 80.
    nonisolated static func normalizedEndpoint(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultEndpoint }
        guard var components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "http",
              let host = components.host, !host.isEmpty,
              components.port == nil else {
            return trimmed
        }
        components.port = 8080
        return components.string ?? trimmed
    }

    /// What to send to Forge's `POST /api/pull`: a Hugging Face repo
    /// (`owner/name`, optionally `hf.co/…` or with a `:quant` suffix). A curated
    /// model's local ID maps to its repo. Ollama library names (`gemma4:e2b`,
    /// `nomic-embed-text`) have no Forge equivalent, so they give nil.
    nonisolated static func pullSpec(for model: String) -> String? {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let target = trimmed.lowercased()
        if let curated = curatedLibraryModels.first(where: {
            $0.name.lowercased() == target || $0.downloadSpec.lowercased() == target
        }) {
            return curated.downloadSpec
        }
        return trimmed.contains("/") ? trimmed : nil
    }

    private let session: URLSession
    private let ollama: OllamaClient

    init(session: URLSession = .shared) {
        self.session = session
        self.ollama = OllamaClient(session: session)
    }

    func fetchLibraryModels(limit: Int = 80) async -> [OllamaCatalogModel] {
        let catalog = Self.curatedLibraryModels
        return Array(catalog.prefix(max(1, min(limit, catalog.count))))
    }

    /// Asks `GET /health` who is answering. Only a reply carrying Forge's
    /// version counts as Forge; any other HTTP reply is another server.
    func probe(baseURLString: String, timeoutMs: Int = 1_200) async -> ServerProbe {
        let endpoint = normalizedBaseURLString(baseURLString)
        do {
            let healthURL = try endpointURL(baseURLString: endpoint, path: "/health")
            var request = URLRequest(url: healthURL)
            request.httpMethod = "GET"
            request.timeoutInterval = max(0.08, Double(timeoutMs) / 1_000.0)

            let (data, response) = try await session.data(for: request)
            guard response is HTTPURLResponse else {
                return .unreachable(message: "The server's reply wasn't HTTP.")
            }
            let healthJSON = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let version = (healthJSON["version"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Self.isForgeVersion(version) ? .forge(version: version) : .otherServer
        } catch {
            return .unreachable(message: error.localizedDescription)
        }
    }

    func checkHealth(baseURLString: String, timeoutMs: Int = 1_200) async -> OllamaHealthStatus {
        let endpoint = normalizedBaseURLString(baseURLString)
        let version: String
        switch await probe(baseURLString: endpoint, timeoutMs: timeoutMs) {
        case .forge(let reported):
            version = reported
        case .otherServer:
            return OllamaHealthStatus(
                isReachable: false,
                installedModels: [],
                message: Self.otherServerMessage(endpoint: endpoint)
            )
        case .unreachable(let message):
            return OllamaHealthStatus(
                isReachable: false,
                installedModels: [],
                message: "Forge unreachable: \(message)"
            )
        }

        let lowered = version.lowercased()
        let label = lowered.hasPrefix("forge-") ? "Forge \(version.dropFirst("forge-".count))" : "Forge"
        let models = (try? await fetchModelNames(baseURLString: endpoint, timeoutMs: timeoutMs)) ?? []
        let installed = models.sorted()
        if installed.isEmpty {
            return OllamaHealthStatus(
                isReachable: true,
                installedModels: [],
                message: "\(label) is running (no models downloaded yet)."
            )
        }

        return OllamaHealthStatus(
            isReachable: true,
            installedModels: installed,
            message: "\(label) is reachable. \(installed.count) local model\(installed.count == 1 ? "" : "s") available."
        )
    }

    nonisolated static func otherServerMessage(endpoint: String) -> String {
        "Another server, not Forge, is answering at \(endpoint). Stop it, or give Forge a different port."
    }

    func fetchModelNames(baseURLString: String, timeoutMs: Int = 1_200) async throws -> [String] {
        try await ollama.fetchModelNames(
            baseURLString: normalizedBaseURLString(baseURLString),
            timeoutMs: timeoutMs
        )
    }

    func modelCapabilities(baseURLString: String, model: String, timeoutMs: Int) async -> Set<String>? {
        await ollama.modelCapabilities(
            baseURLString: normalizedBaseURLString(baseURLString),
            model: model,
            timeoutMs: timeoutMs
        )
    }

    func downloadModel(
        baseURLString: String,
        model: String,
        onProgress: @escaping @Sendable (OllamaPullProgress) -> Void
    ) async throws {
        guard let spec = Self.pullSpec(for: model) else {
            throw OllamaClientError.requestFailed(
                message: "Forge downloads models from Hugging Face, and \(model) isn't one of them. Pick a model from Forge's list in Model Downloads."
            )
        }
        try await ollama.downloadModel(
            baseURLString: normalizedBaseURLString(baseURLString),
            model: spec,
            onProgress: onProgress
        )
    }

    /// Reserves at least 40% of Forge's `num_predict` cap for the final answer
    /// when thinking is enabled, so Forge 4.2.0 closes `</think>` cleanly
    /// instead of exhausting output tokens inside reasoning.
    nonisolated static func thinkingBudget(for numPredict: Int, think: Bool?) -> Int? {
        guard think == true else { return nil }
        let clamped = max(32, min(16_000, numPredict))
        guard clamped >= 64 else { return nil }
        let reserve = max(32, (clamped * 2) / 5)
        return max(32, clamped - reserve)
    }

    func generate(
        baseURLString: String,
        model: String,
        prompt: String,
        timeoutMs: Int?,
        think: Bool?,
        format: String?,
        formatJSONSchema: String?,
        temperature: Double,
        numPredict: Int,
        numContext: Int?,
        keepAlive: String
    ) async throws -> String {
        try await ollama.generateWithThinkingBudget(
            baseURLString: normalizedBaseURLString(baseURLString),
            model: model,
            prompt: prompt,
            timeoutMs: timeoutMs,
            think: think,
            thinkingBudget: Self.thinkingBudget(for: numPredict, think: think),
            format: format,
            formatJSONSchema: formatJSONSchema,
            temperature: temperature,
            numPredict: numPredict,
            numContext: numContext,
            keepAlive: keepAlive
        )
    }

    func chat(
        baseURLString: String,
        model: String,
        messages: [OllamaChatMessage],
        timeoutMs: Int?,
        think: Bool?,
        temperature: Double,
        numPredict: Int,
        numContext: Int?,
        keepAlive: String
    ) async throws -> String {
        try await ollama.chatWithThinkingBudget(
            baseURLString: normalizedBaseURLString(baseURLString),
            model: model,
            messages: messages,
            timeoutMs: timeoutMs,
            think: think,
            thinkingBudget: Self.thinkingBudget(for: numPredict, think: think),
            temperature: temperature,
            numPredict: numPredict,
            numContext: numContext,
            keepAlive: keepAlive
        )
    }

    func chatStream(
        baseURLString: String,
        model: String,
        messages: [OllamaChatMessage],
        timeoutMs: Int?,
        think: Bool?,
        temperature: Double,
        numPredict: Int,
        numContext: Int?,
        keepAlive: String,
        onDelta: @escaping @Sendable (String) -> Void,
        onThinking: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        try await ollama.chatStreamWithThinkingBudget(
            baseURLString: normalizedBaseURLString(baseURLString),
            model: model,
            messages: messages,
            timeoutMs: timeoutMs,
            think: think,
            thinkingBudget: Self.thinkingBudget(for: numPredict, think: think),
            temperature: temperature,
            numPredict: numPredict,
            numContext: numContext,
            keepAlive: keepAlive,
            onDelta: onDelta,
            onThinking: onThinking
        )
    }

    func embed(
        baseURLString: String,
        model: String,
        inputs: [String],
        timeoutMs: Int?,
        keepAlive: String,
        truncate: Bool
    ) async throws -> [[Float]] {
        try await ollama.embed(
            baseURLString: normalizedBaseURLString(baseURLString),
            model: model,
            inputs: inputs,
            timeoutMs: timeoutMs,
            keepAlive: keepAlive,
            truncate: truncate
        )
    }

    func warmModel(
        baseURLString: String,
        model: String,
        timeoutMs: Int,
        keepAlive: String
    ) async throws -> Int {
        try await ollama.warmModel(
            baseURLString: normalizedBaseURLString(baseURLString),
            model: model,
            timeoutMs: timeoutMs,
            keepAlive: keepAlive
        )
    }

    func warmModel(
        baseURLString: String,
        model: String,
        timeoutMs: Int,
        numContext: Int?,
        keepAlive: String
    ) async throws -> Int {
        try await ollama.warmModel(
            baseURLString: normalizedBaseURLString(baseURLString),
            model: model,
            timeoutMs: timeoutMs,
            numContext: numContext,
            keepAlive: keepAlive
        )
    }

    private func normalizedBaseURLString(_ raw: String) -> String {
        Self.normalizedEndpoint(raw)
    }

    private func endpointURL(baseURLString: String, path: String) throws -> URL {
        guard let baseURL = URL(string: baseURLString) else {
            throw OllamaClientError.invalidBaseURL
        }
        guard LocalModelPolicy.isAllowedEndpoint(baseURL) else {
            throw OllamaClientError.notLocal(
                message: "\(LocalModelPolicy.refusalMessage) The Forge address must be on this Mac or your local network."
            )
        }
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return baseURL.appendingPathComponent(cleanPath)
    }
}
