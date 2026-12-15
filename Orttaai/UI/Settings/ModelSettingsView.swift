// ModelSettingsView.swift
// Orttaai

import SwiftUI
import Foundation
import AppKit

private enum ModelSortMode: String, CaseIterable {
    case size
    case recommended

    var title: String {
        switch self {
        case .size:
            return "Size"
        case .recommended:
            return "Recommended"
        }
    }
}

enum ModelPageSection: String, CaseIterable, Identifiable {
    case speech
    case ai

    var id: String { rawValue }

    var title: String {
        switch self {
        case .speech: return "Speech"
        case .ai: return "AI Features"
        }
    }

    var icon: String {
        switch self {
        case .speech: return "waveform"
        case .ai: return "brain"
        }
    }
}

struct ModelSettingsView: View {
    @AppStorage("selectedModelId") private var selectedModelId = "openai_whisper-small"
    @AppStorage("activeModelId") private var activeModelId = ""
    @AppStorage("quantizedMigrationDismissedFamilies") private var dismissedMigrationFamiliesRaw = ""
    @AppStorage("modelSortMode") private var modelSortModeRaw: String = ModelSortMode.size.rawValue
    @AppStorage("dictationLanguage") private var dictationLanguage = "en"
    @AppStorage("computeMode") private var computeMode = "cpuAndNeuralEngine"
    // Read so the Performance card redraws when Express turns on or off.
    @AppStorage("expressEngineEnabled") private var expressEngineEnabled = false
    // Read so the polish model picker shows when voice editing needs it.
    @AppStorage("editCommandsEnabled") private var editCommandsEnabled = true
    @AppStorage("decodingPreset") private var decodingPresetRaw: String = DecodingPreset.balanced.rawValue
    @AppStorage("advancedDecodingEnabled") private var advancedDecodingEnabled = false
    @AppStorage("decodingTemperature") private var decodingTemperature = DecodingPreferences.defaultTemperature
    @AppStorage("decodingTopK") private var decodingTopK = DecodingPreferences.defaultTopK
    @AppStorage("decodingFallbackCount") private var decodingFallbackCount = DecodingPreferences.defaultFallbackCount
    @AppStorage("decodingCompressionRatioThreshold") private var decodingCompressionRatioThreshold = DecodingPreferences.defaultCompressionRatioThreshold
    @AppStorage("decodingLogProbThreshold") private var decodingLogProbThreshold = DecodingPreferences.defaultLogProbThreshold
    @AppStorage("decodingNoSpeechThreshold") private var decodingNoSpeechThreshold = DecodingPreferences.defaultNoSpeechThreshold
    @AppStorage("decodingWorkerCount") private var decodingWorkerCount = DecodingPreferences.defaultWorkerCount
    @AppStorage("localLLMPolishEnabled") private var localLLMPolishEnabled = false
    @AppStorage("localLLMProvider") private var localLLMProviderRaw = LocalLLMProviderKind.ollama.rawValue
    @AppStorage("aiProviderMigrationNotice") private var aiProviderMigrationNotice = ""
    @AppStorage("localLLMEndpoint") private var localLLMEndpoint = "http://127.0.0.1:11434"
    @AppStorage("lmStudioEndpoint") private var lmStudioEndpoint = "http://127.0.0.1:1234"
    @AppStorage("forgeEndpoint") private var forgeEndpoint = "http://127.0.0.1:8080"
    @AppStorage("localLLMPolishModel") private var localLLMPolishModel = "gemma4:e2b"
    @AppStorage("polishEngine") private var polishEngine = "polishProV3"
    @AppStorage("localLLMPolishTimeoutMs") private var localLLMPolishTimeoutMs = 3_000
    @AppStorage("localLLMPolishMaxChars") private var localLLMPolishMaxChars = 400
    @AppStorage("localLLMInsightsEnabled") private var localLLMInsightsEnabled = false
    @AppStorage("localLLMInsightsModel") private var localLLMInsightsModel = "gemma4:e2b"
    @AppStorage("localLLMInsightsContextTokens") private var localLLMInsightsContextTokens = 16_384
    @AppStorage("localLLMInsightsThinkingEnabled") private var localLLMInsightsThinkingEnabled = false
    @AppStorage("semanticMemoryEnabled") private var semanticMemoryEnabled = true
    @AppStorage("semanticMemoryAutoIndexEnabled") private var semanticMemoryAutoIndexEnabled = true
    @AppStorage("semanticEmbeddingFallbackEnabled") private var semanticEmbeddingFallbackEnabled = true
    @AppStorage("semanticEmbeddingModel") private var semanticEmbeddingModel = "all-minilm"
    @AppStorage("semanticActiveIndexModelID") private var semanticActiveIndexModelID = ""
    @AppStorage("semanticInsightSummaryEnabled") private var semanticInsightSummaryEnabled = true
    @AppStorage("semanticInsightSummaryModel") private var semanticInsightSummaryModel = "gemma4:e2b"
    @State private var diskUsage: String = "Checking downloaded models..."
    @State private var downloadedModelIDs: Set<String> = []
    @State private var downloadedVariants: [DownloadedVariantRecord] = []
    @State private var migratingFamilyID: String?
    @State private var migrationError: String?
    @State private var migrationSuccessMessage: String?
    @State private var models: [ModelInfo] = []
    @State private var isFetching: Bool = false
    @State private var isPickerExpanded: Bool = false
    @State private var isSwitching: Bool = false
    @State private var switchingModelId: String?
    @State private var switchError: String?
    @State private var deleteError: String?
    @State private var pendingDeleteModel: ModelInfo?
    @State private var isDeletingModel: Bool = false
    @State private var ollamaStatusMessage: String = "Check connection to validate local model availability."
    @State private var ollamaStatusReachable: Bool?
    @State private var installedOllamaModels: [String] = []
    /// Installed models that make embeddings rather than chat.
    @State private var embeddingModelNames: Set<String> = []
    /// Asks before a missing model is downloaded by the server, then runs
    /// what needed it.
    @StateObject private var modelDownloader = LocalModelDownloader()
    @ObservedObject private var forgeService = ForgeServiceManager.shared
    @State private var semanticStats: SemanticMemoryStats?
    @State private var isIndexing = false
    @State private var indexMessage: String?
    @State private var isConfirmingClearIndex = false
    @State private var isCheckingOllama: Bool = false
    @State private var isInstallingOllamaModel: Bool = false
    @State private var installingOllamaModelName: String?
    @State private var ollamaInstallStatusMessage: String?
    @State private var ollamaInstallProgress: Double?
    @State private var ollamaInstallError: String?
    @State private var ollamaInstallSuccessMessage: String?
    @State private var isWarmingOllamaModels: Bool = false
    @State private var ollamaWarmStatusMessage: String?
    @State private var ollamaWarmError: String?
    @State private var ollamaWarmSuccessMessage: String?
    @State private var downloadableOllamaModels: [OllamaCatalogModel] = []
    @State private var isLoadingOllamaCatalog: Bool = false
    @State private var ollamaCatalogMessage: String = "Check endpoint to load download options."
    @State private var selectedPolishDownloadModel: String = ""
    @State private var selectedInsightsDownloadModel: String = ""
    @State private var selectedSemanticDownloadModel: String = ""
    @State private var modelStorage = ModelStorageLocation.placeholderSnapshot()
    @State private var modelStorageError: String?
    @State private var section: ModelPageSection

    init(initialSection: ModelPageSection = .speech) {
        _section = State(initialValue: initialSection)
    }

    var body: some View {
        TabbedWorkspacePage(
            title: "Model",
            tabs: ModelPageSection.allCases,
            selection: $section,
            tabTitle: \.title,
            tabIcon: \.icon
        ) { section in
            switch section {
            case .speech:
                VStack(alignment: .leading, spacing: Spacing.md) {
                    if ExpressEngine.isSupported, let express = ModelManager.shared?.express {
                        ExpressEngineCard(controller: express) {
                            self.section = .ai
                        }
                    }
                    modelSelectorCard
                    modelStorageCard
                    performanceCard
                }
            case .ai:
                VStack(alignment: .leading, spacing: Spacing.md) {
                    providerCard
                    polishCard
                    insightsCard
                    semanticMemoryCard
                    graphInsightsCard
                    if providerKind.supportsModelInstall {
                        modelDownloadsCard
                    }
                }
            }
        }
        .localModelDownloadPrompt(modelDownloader)
        .onAppear {
            loadInitialModels()
            normalizeAdvancedDecodingValues()
            normalizeLocalLLMSettings()
            if section == .ai || localLLMPolishEnabled || localLLMInsightsEnabled {
                Task {
                    await checkOllamaAvailability()
                    if localLLMPolishEnabled || localLLMInsightsEnabled {
                        await warmEnabledOllamaModelsIfNeeded(silent: true)
                    }
                }
            }
        }
        .onChange(of: section) { _, newSection in
            if newSection == .ai, ollamaStatusReachable == nil {
                Task { await checkOllamaAvailability() }
            }
        }
        .onChange(of: modelSortModeRaw) { _, _ in
            models = sortedModelsForCurrentMode(models)
        }
        .onChange(of: dictationLanguage) { _, _ in
            switchToLanguageOptimizedSmallModelIfNeeded()
        }
        .onChange(of: localLLMPolishEnabled) { _, enabled in
            // S1-mini polishes in-process; there's no server model to warm.
            guard enabled, polishEngine == "localLLM" else { return }
            Task {
                if ollamaStatusReachable != true {
                    await checkOllamaAvailability()
                }
                await warmEnabledOllamaModelsIfNeeded(silent: true)
            }
        }
        .onChange(of: localLLMInsightsEnabled) { _, enabled in
            guard enabled else { return }
            Task {
                if ollamaStatusReachable != true {
                    await checkOllamaAvailability()
                }
                await warmEnabledOllamaModelsIfNeeded(silent: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ModelStorageLocation.didChangeNotification)) { _ in
            refreshModelStorage()
        }
        .confirmationDialog(
            "Remove Downloaded Model?",
            isPresented: Binding(
                get: { pendingDeleteModel != nil },
                set: { isPresented in
                    if !isPresented { pendingDeleteModel = nil }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove Downloaded Files", role: .destructive) {
                guard let model = pendingDeleteModel else { return }
                pendingDeleteModel = nil
                deleteDownloadedModel(model)
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteModel = nil
            }
        } message: {
            Text("Removes the model from this shared folder. You can download it again.")
        }
    }

    private var selectedModel: ModelInfo? {
        let canonicalSelection = ModelManager.canonicalModelListID(selectedModelId)
        return models.first(where: { ModelManager.canonicalModelListID($0.id) == canonicalSelection })
    }

    private var displayNameForCurrentModel: String {
        selectedModel?.name ?? selectedModelId
    }

    private var switchingProgressMessage: String? {
        guard isSwitching, let switchingModelId else { return nil }
        let displayName = models.first(where: { $0.id == switchingModelId })?.name ?? switchingModelId
        return "Preparing \(displayName)..."
    }

    private var ollamaStatusIconName: String {
        if ollamaStatusReachable == nil {
            return "questionmark.circle"
        }
        return ollamaStatusReachable == true ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
    }

    private var ollamaStatusTint: Color {
        if ollamaStatusReachable == nil {
            return Color.Orttaai.textTertiary
        }
        return ollamaStatusReachable == true ? Color.Orttaai.success : Color.Orttaai.warning
    }

    private var normalizedPolishOllamaModel: String {
        localLLMPolishModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedInsightsOllamaModel: String {
        localLLMInsightsModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedSemanticEmbeddingModel: String {
        semanticEmbeddingModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedSelectedPolishDownloadModel: String {
        selectedPolishDownloadModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedSelectedInsightsDownloadModel: String {
        selectedInsightsDownloadModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedSelectedSemanticDownloadModel: String {
        selectedSemanticDownloadModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canInstallPolishModel: Bool {
        !normalizedSelectedPolishDownloadModel.isEmpty
    }

    private var canInstallInsightsModel: Bool {
        !normalizedSelectedInsightsDownloadModel.isEmpty
    }

    private var canInstallSemanticModel: Bool {
        !normalizedSelectedSemanticDownloadModel.isEmpty
    }

    private var modelSortMode: ModelSortMode {
        ModelSortMode(rawValue: modelSortModeRaw) ?? .size
    }

    private var recommendedPolishTimeoutMs: Int {
        let lower = normalizedPolishOllamaModel.lowercased()
        if lower.contains("qwen3.5:0.8b") { return 1_300 }
        if lower.contains("qwen3.5:2b") { return 1_400 }
        if lower.contains("qwen3.5:4b") { return 1_500 }
        if lower.contains("gemma4:e2b") { return 2_500 }
        if lower.contains("gemma4:e4b") { return 3_000 }
        return 600
    }

    private var polishRecommendationMessage: String {
        let lower = normalizedPolishOllamaModel.lowercased()
        if lower.contains(":4b") {
            return "This model is usually too heavy for fast polish. `gemma4:e2b` is the eval-proven default."
        }
        if localLLMPolishTimeoutMs < recommendedPolishTimeoutMs {
            return "Current timeout is aggressive for this model. Expect cold-start fallbacks until it is warmed."
        }
        return "Warm the model once after launch to keep polish inside the timeout budget."
    }

    private var insightsRecommendationMessage: String {
        let lower = normalizedInsightsOllamaModel.lowercased()
        if localLLMInsightsThinkingEnabled {
            return "Thinking is enabled for deeper analysis and can use more tokens."
        }
        if lower.contains("qwen3.5:4b") {
            return "This model can take longer for deeper on-device insights."
        }
        return "Thinking is off by default to keep insight runs lean."
    }

    private var decodingPreset: DecodingPreset {
        DecodingPreset(rawValue: decodingPresetRaw) ?? .balanced
    }

    // MARK: - Speech tab

    private var modelSelectorCard: some View {
        SettingsCard(
            "Transcription Model",
            info: "The speech-recognition model that turns your voice into text. Larger models are more accurate but slower and use more memory."
        ) {
            HStack(spacing: Spacing.sm) {
                if isFetching {
                    ProgressView()
                        .controlSize(.small)
                }

                OrttaaiSegmentedControl(
                    title: "Sort models",
                    selection: $modelSortModeRaw,
                    options: ModelSortMode.allCases.map { .init($0.rawValue, $0.title) }
                )

                Button {
                    Task { await fetchModels() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                .disabled(isFetching)
                .help("Refresh the model list")
                .accessibilityLabel("Refresh model list")
            }
        } content: {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isPickerExpanded.toggle()
                    }
                } label: {
                    selectorTrigger
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Current model: \(displayNameForCurrentModel)")
                .accessibilityHint(isPickerExpanded ? "Hides the model list" : "Shows the model list")

                if isPickerExpanded {
                    ScrollView(showsIndicators: false) {
                        LazyVStack(spacing: Spacing.xs) {
                            ForEach(models) { model in
                                compactModelRow(model)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .frame(maxHeight: 280)
                }

                if models.isEmpty && !isFetching {
                    SettingsFootnote("Loading models…")
                }

                if let switchingProgressMessage {
                    HStack(spacing: Spacing.sm) {
                        ProgressView()
                            .controlSize(.small)
                        Text(switchingProgressMessage)
                            .lineLimit(2)
                    }
                    .font(.Orttaai.caption)
                    .foregroundStyle(Color.Orttaai.accent)
                }

                // Results appear here, next to the list that triggered them.
                if let switchError {
                    SettingsNotice(kind: .error, message: "Couldn't switch models: \(switchError)") {
                        self.switchError = nil
                    }
                }

                if let deleteError {
                    SettingsNotice(kind: .error, message: "Couldn't remove the model: \(deleteError)") {
                        self.deleteError = nil
                    }
                }

                if let migrationError {
                    SettingsNotice(kind: .error, message: "Quantized migration failed: \(migrationError)") {
                        self.migrationError = nil
                    }
                }

                if let migrationSuccessMessage {
                    SettingsNotice(kind: .success, message: migrationSuccessMessage) {
                        self.migrationSuccessMessage = nil
                    }
                }
            }
            .padding(.bottom, Spacing.xs)
        }
    }

    private var modelStorageCard: some View {
        SettingsCard(
            "Model Storage",
            info: "Where downloaded models are kept. Choose a folder on an external drive to save space on your Mac."
        ) {
            modelStorageStatusLabel
        } content: {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack(spacing: Spacing.sm) {
                    Image(systemName: modelStorage.isCustom ? "externaldrive" : "internaldrive")
                        .foregroundStyle(modelStorage.isAvailable ? Color.Orttaai.accent : Color.Orttaai.error)
                        .accessibilityHidden(true)

                    Text(modelStorage.url.path)
                        .font(.Orttaai.mono)
                        .foregroundStyle(Color.Orttaai.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    Spacer(minLength: 0)
                }

                Text(diskUsage)
                    .font(.Orttaai.caption)
                    .foregroundStyle(Color.Orttaai.textTertiary)

                if !modelStorage.isAvailable {
                    SettingsNotice(kind: .error, message: "Folder unavailable. Reconnect the drive or choose another folder.")
                } else if !modelStorage.isWritable {
                    SettingsNotice(kind: .warning, message: "Choose a writable folder for downloads.")
                }

                if let modelStorageError {
                    SettingsNotice(kind: .error, message: modelStorageError) {
                        self.modelStorageError = nil
                    }
                }

                HStack(spacing: Spacing.sm) {
                    Button {
                        chooseModelStorageLocation()
                    } label: {
                        Label("Choose Folder…", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))

                    Button {
                        revealModelStorageLocation()
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                    .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                    .disabled(!modelStorage.isAvailable)

                    if modelStorage.isCustom {
                        Button("Use Default") {
                            ModelStorageLocation.resetToDefault()
                        }
                        .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                    }

                    Spacer()

                    Button {
                        refreshModelStorage()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                    .help("Refresh model storage status")
                    .accessibilityLabel("Refresh model storage status")
                }
            }
            .padding(.bottom, Spacing.xs)
        }
    }

    private var modelStorageStatusLabel: some View {
        let tint = modelStorage.isAvailable && modelStorage.isWritable
            ? Color.Orttaai.success
            : (modelStorage.isAvailable ? Color.Orttaai.warning : Color.Orttaai.error)

        return StatusChip(
            title: modelStorage.isCustom ? "Custom folder" : "Default folder",
            systemImage: modelStorage.isAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            tint: tint
        )
    }

    private func chooseModelStorageLocation() {
        guard let url = ModelStorageFolderPicker.chooseFolder(
            startingAt: modelStorage.isAvailable ? modelStorage.url : nil
        ) else { return }

        do {
            try ModelStorageLocation.setCustomLocation(url)
            modelStorageError = nil
            refreshModelStorage()
        } catch {
            modelStorageError = error.localizedDescription
        }
    }

    private func revealModelStorageLocation() {
        Task {
            do {
                let access = try await ModelDirectoryLocator.shared.beginAccess(
                    createIfNeeded: true,
                    requiresWrite: false
                )
                NSWorkspace.shared.activateFileViewerSelecting([access.url])
            } catch {
                modelStorageError = error.localizedDescription
            }
        }
    }

    private func refreshModelStorage() {
        modelStorageError = nil
        Task {
            modelStorage = await ModelDirectoryLocator.shared.storageSnapshot()
            await refreshDownloadedMetrics()
        }
    }

    /// Express never reads Compute Mode or the decoding settings; only
    /// Whisper does.
    private var isExpressEngineActive: Bool {
        AppSettings().isExpressEngineActive
    }

    /// Marks a Whisper-only setting while Express is the speech engine.
    private func whisperOnlyInfo(_ info: String, separator: String = " ") -> String {
        isExpressEngineActive ? "Whisper only. Express doesn't use this.\(separator)\(info)" : info
    }

    private var performanceCard: some View {
        SettingsCard("Performance", info: "Decoding changes apply from your next dictation.") {
            SettingsRow(
                title: "Compute Mode",
                info: whisperOnlyInfo("Which chips run the speech model. CPU + Neural Engine is usually fastest on Apple silicon. Applies the next time the model loads, like after switching models or restarting Orttaai.")
            ) {
                OrttaaiDropdown(
                    selection: $computeMode,
                    options: [
                        .init("cpuAndNeuralEngine", "CPU + Neural Engine"),
                        .init("cpuAndGPU", "CPU + GPU"),
                        .init("cpuOnly", "CPU Only")
                    ],
                    width: SettingsLayout.controlWidth
                )
            }
            .disabled(isExpressEngineActive)

            SettingsDivider()

            SettingsRow(
                title: "Decoding Profile",
                info: whisperOnlyInfo(
                    DecodingPreset.allCases
                        .map { "\($0.title): \($0.summary)" }
                        .joined(separator: "\n"),
                    separator: "\n"
                )
            ) {
                OrttaaiSegmentedControl(
                    title: "Decoding Profile",
                    selection: $decodingPresetRaw,
                    options: DecodingPreset.allCases.map { .init($0.rawValue, $0.title) }
                )
            }
            .disabled(isExpressEngineActive)

            SettingsDivider()

            SettingsToggleRow(
                title: "Advanced Decoding",
                info: whisperOnlyInfo("Replaces the decoding profile with manual Whisper settings. Leave it off unless you are tuning accuracy."),
                isOn: $advancedDecodingEnabled
            )
            .disabled(isExpressEngineActive)
            .accessibilityIdentifier("advancedDecodingToggle")

            if advancedDecodingEnabled {
                SettingsFootnote("\(decodingPreset.title) stays selected, but its values are paused while Advanced Decoding is on.")
                advancedDecodingControls
                    .disabled(isExpressEngineActive)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: advancedDecodingEnabled)
    }

    private var advancedDecodingControls: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSliderRow(
                title: "Temperature",
                info: "Higher values increase randomness. Lower is more deterministic.",
                value: $decodingTemperature,
                range: 0...1,
                step: 0.05,
                valueText: String(format: "%.2f", decodingTemperature)
            )

            SettingsStepperRow(
                title: "Top-K",
                info: "Limits candidate tokens when Temperature is above zero.",
                value: $decodingTopK,
                range: 1...20
            )

            SettingsStepperRow(
                title: "Fallback Count",
                info: "Retry attempts when decode confidence is low.",
                value: $decodingFallbackCount,
                range: 0...10
            )

            SettingsSliderRow(
                title: "No-Speech Threshold",
                info: "Higher values make silence detection stricter.",
                value: $decodingNoSpeechThreshold,
                range: 0...1,
                step: 0.05,
                valueText: String(format: "%.2f", decodingNoSpeechThreshold)
            )

            SettingsSliderRow(
                title: "Log-Prob Threshold",
                info: "Minimum token confidence before a fallback triggers.",
                value: $decodingLogProbThreshold,
                range: -3.0...0.0,
                step: 0.1,
                valueText: String(format: "%.1f", decodingLogProbThreshold)
            )

            SettingsSliderRow(
                title: "Compression Threshold",
                info: "Detects repetitive output. Lower values can trigger more fallbacks.",
                value: $decodingCompressionRatioThreshold,
                range: 1.5...4.0,
                step: 0.1,
                valueText: String(format: "%.1f", decodingCompressionRatioThreshold)
            )

            SettingsStepperRow(
                title: "Worker Count",
                info: "Parallel decode workers. Auto uses model-aware defaults.",
                value: $decodingWorkerCount,
                range: 0...8,
                format: { $0 == 0 ? "Auto" : "\($0)" }
            )
        }
        .padding(.leading, Spacing.md)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color.Orttaai.border)
                .frame(width: 1)
        }
        .padding(.bottom, Spacing.xs)
    }

    // MARK: - AI Features tab

    private var providerBinding: Binding<LocalLLMProviderKind> {
        Binding(
            get: { providerKind },
            set: { newKind in
                localLLMProviderRaw = newKind.rawValue
                ollamaStatusReachable = nil
                ollamaStatusMessage = "Check connection to validate local model availability."
                installedOllamaModels = []
                Task { await checkOllamaAvailability() }
            }
        )
    }

    /// One line: provider, its server address, and a connection check that
    /// turns green when ready. Rows below appear only when there's a fix to
    /// make or something to say.
    private var providerCard: some View {
        SettingsCard(
            "AI Provider",
            info: "Where AI features run. Everything stays on your own hardware: Forge (native Metal 4.0 engine built for Apple Silicon), Ollama, or LM Studio (which Bionic also runs). Cloud models are never used."
        ) {
            HStack(spacing: Spacing.sm) {
                OrttaaiDropdown(
                    selection: providerBinding,
                    options: [LocalLLMProviderKind.forge, .ollama, .lmStudio].map { .init($0, $0.displayName) },
                    width: 150
                )

                providerDetailControl

                ConnectionCheckButton(
                    isChecking: isCheckingOllama,
                    isReady: ollamaStatusReachable,
                    message: ollamaStatusMessage
                ) {
                    Task { await checkOllamaAvailability() }
                }
                .disabled(isInstallingOllamaModel || isLoadingOllamaCatalog || forgeService.isWorking)
            }
        } content: {
            if !aiProviderMigrationNotice.isEmpty {
                SettingsNotice(kind: .info, message: aiProviderMigrationNotice) {
                    aiProviderMigrationNotice = ""
                }
            }
            localProviderRows
        }
    }

    /// The server address; models are chosen per feature in the cards below.
    private var providerDetailControl: some View {
        OrttaaiTextField(
            placeholder: providerKind.defaultEndpoint,
            text: activeLLMEndpointBinding
        )
        .frame(width: 190)
        .id(providerKind)
        .help("\(providerKind.displayName) server address. It must be on this Mac or your local network.")
    }

    @ViewBuilder
    private var localProviderRows: some View {
        if providerKind == .forge {
            forgeRuntimeRows
        }

        if ollamaStatusReachable == false && !(providerKind == .forge && !forgeService.isInstalled && forgeService.isSupportedMac) {
            SettingsNotice(kind: .error, message: ollamaStatusMessage)
        }

        SettingsRow(
            title: "Warm Models",
            info: "Loads the enabled models into memory so the first polish after launch is fast."
        ) {
            HStack(spacing: Spacing.sm) {
                if let ollamaWarmStatusMessage, isWarmingOllamaModels {
                    ProgressView().controlSize(.small)
                    Text(ollamaWarmStatusMessage)
                        .font(.Orttaai.caption)
                        .foregroundStyle(Color.Orttaai.textSecondary)
                        .lineLimit(1)
                }

                Button {
                    Task {
                        if ollamaStatusReachable != true {
                            await checkOllamaAvailability()
                        }
                        await warmEnabledOllamaModelsIfNeeded(silent: false)
                    }
                } label: {
                    Label(isWarmingOllamaModels ? "Warming…" : "Warm Now", systemImage: "bolt.fill")
                }
                .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                .disabled(
                    isCheckingOllama ||
                    isInstallingOllamaModel ||
                    isLoadingOllamaCatalog ||
                    isWarmingOllamaModels ||
                    forgeService.isWorking
                )
            }
        }

        if let ollamaWarmSuccessMessage {
            SettingsNotice(kind: .success, message: ollamaWarmSuccessMessage) {
                self.ollamaWarmSuccessMessage = nil
            }
        }

        if let ollamaWarmError {
            SettingsNotice(kind: .error, message: ollamaWarmError) {
                self.ollamaWarmError = nil
            }
        }
    }

    private var polishCard: some View {
        SettingsCard(
            "Text Polish",
            info: "Fixes grammar and punctuation in each dictation with a language model before it's inserted. OrttaKey Polish Pro v3 handles both polish and voice editing on this Mac; S1-mini and Apple Intelligence use the local model on Ollama or LM Studio for voice editing."
        ) {
            SettingsToggleRow(
                title: "Local Text Polish",
                info: "Polishes each dictation on this Mac before it's inserted, a paragraph at a time. Whatever can't be polished safely or in time is inserted unpolished.",
                isOn: $localLLMPolishEnabled
            )

            SettingsDivider()

            SettingsRow(title: "Polish Engine", info: polishEngineInfo) {
                OrttaaiDropdown(
                    selection: $polishEngine,
                    options: polishEngineOptions,
                    width: SettingsLayout.controlWidth
                )
            }

            SettingsDivider()

            if polishEngine == "localLLM" {
                SettingsRow(
                    title: "Polish Model",
                    info: editCommandsEnabled ? "Voice editing uses this model too." : nil
                ) {
                    polishModelDropdown
                }

                SettingsDivider()

                SettingsSliderRow(
                    title: "Polish Timeout",
                    info: "How long to wait for polish before inserting the unpolished text.",
                    value: Binding(
                        get: { Double(localLLMPolishTimeoutMs) },
                        set: { localLLMPolishTimeoutMs = Int($0) }
                    ),
                    range: 80...4_000,
                    step: 10,
                    valueText: "\(localLLMPolishTimeoutMs) ms"
                )

                SettingsDivider()

                SettingsStepperRow(
                    title: "Max Characters",
                    info: "Longer dictations skip polish to stay responsive.",
                    value: $localLLMPolishMaxChars,
                    range: 80...2_000,
                    step: 20
                )

                SettingsFootnote(polishRecommendationMessage)
            } else {
                if polishEngine == PolishEngineChoice.appleIntelligence.rawValue {
                    if !AppleIntelligencePolishProcessor.isModelAvailable {
                        SettingsNotice(
                            kind: .warning,
                            message: "Apple Intelligence isn't available on this Mac right now, so Polish uses OrttaKey Polish Pro v3. Turn it on in System Settings › Apple Intelligence & Siri."
                        )
                        SettingsDivider()
                        S1MiniPolishRow(controller: S1MiniPolishController.shared, model: .polishProV3)
                    }
                } else if polishEngine == PolishEngineChoice.polishProV3.rawValue {
                    S1MiniPolishRow(controller: S1MiniPolishController.shared, model: .polishProV3)
                } else {
                    S1MiniPolishRow(controller: S1MiniPolishController.shared, model: .s1Mini)
                }

                // OrttaKey Polish Pro v3 handles voice edits in-process; S1-mini
                // and Apple Intelligence still need a model on the local LLM server.
                if editCommandsEnabled {
                    SettingsDivider()

                    if polishEngine == PolishEngineChoice.polishProV3.rawValue {
                        SettingsFootnote("Voice editing also runs on OrttaKey Polish Pro v3 on this Mac — no local LLM server needed.")
                    } else {
                        SettingsRow(
                            title: "Voice Editing Model",
                            info: "Voice editing uses this model on \(providerKind.displayName). The polish engine only polishes."
                        ) {
                            polishModelDropdown
                        }
                    }
                }
            }
        }
        .onChange(of: polishEngine) { _, _ in applyS1MiniLoading() }
        .onChange(of: localLLMPolishEnabled) { _, _ in applyS1MiniLoading() }
    }

    /// The local LLM server model used for polish and for voice editing.
    private var polishModelDropdown: some View {
        OrttaaiDropdown(
            selection: Binding(
                get: { resolvedModelSelection(for: normalizedPolishOllamaModel) },
                set: { localLLMPolishModel = $0 }
            ),
            options: modelDropdownOptions(current: normalizedPolishOllamaModel),
            width: SettingsLayout.controlWidth
        )
    }

    /// Keeps S1-mini loaded and warm only while it's the engine and Polish is on.
    private func applyS1MiniLoading() {
        S1MiniPolishController.shared.sync(with: AppSettings())
    }

    /// Apple Intelligence is offered where this Mac can run it, and stays
    /// listed while chosen so the choice is visible if it becomes unavailable.
    private var polishEngineOptions: [OrttaaiDropdown<String>.Option] {
        var options: [OrttaaiDropdown<String>.Option] = [
            .init(PolishEngineChoice.polishProV3.rawValue, "OrttaKey Polish Pro v3 (built in)"),
            .init(PolishEngineChoice.s1Mini.rawValue, "S1-mini (built in)"),
            .init(PolishEngineChoice.localLLM.rawValue, "Local LLM server"),
        ]
        if AppleIntelligencePolishProcessor.isModelAvailable
            || polishEngine == PolishEngineChoice.appleIntelligence.rawValue {
            options.append(.init(PolishEngineChoice.appleIntelligence.rawValue, "Apple Intelligence"))
        }
        return options
    }

    private var polishEngineInfo: String {
        var info = "OrttaKey Polish Pro v3 (291 MB) and S1-mini (484 MB) are built in and run on this Mac's GPU. The local LLM server uses the model you pick below."
        if AppleIntelligencePolishProcessor.isModelAvailable {
            info += " Apple Intelligence uses Apple's on-device model."
        }
        return info
    }

    private var insightsCard: some View {
        SettingsCard(
            "Writing Insights",
            info: "Uses a local model to surface speaking and writing patterns."
        ) {
            OrttaaiSwitch(title: "Writing Insights", isOn: $localLLMInsightsEnabled)
        } content: {
            if localLLMInsightsEnabled {
                SettingsRow(title: "Insights Model") {
                    OrttaaiDropdown(
                        selection: Binding(
                            get: { resolvedModelSelection(for: normalizedInsightsOllamaModel) },
                            set: { localLLMInsightsModel = $0 }
                        ),
                        options: modelDropdownOptions(current: normalizedInsightsOllamaModel),
                        width: SettingsLayout.controlWidth
                    )
                }

                SettingsDivider()

                SettingsStepperRow(
                    title: "Context Window",
                    info: "How much of your history the model reads at once. Larger windows need more memory.",
                    value: $localLLMInsightsContextTokens,
                    range: 8_192...262_144,
                    step: 8_192,
                    format: { "\($0 / 1_024)K tokens" }
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: "Thinking",
                    info: "Lets the model reason step by step for deeper analysis. Slower, and uses more tokens.",
                    isOn: $localLLMInsightsThinkingEnabled
                )

                SettingsFootnote(insightsRecommendationMessage)
            }
        }
    }

    private var semanticMemoryCard: some View {
        SettingsCard(
            "Semantic Memory",
            info: "Indexes your dictations by meaning so ChatAI and Memory can find related notes, not only exact words."
        ) {
            OrttaaiSwitch(title: "Semantic Memory", isOn: $semanticMemoryEnabled)
        } content: {
            if semanticMemoryEnabled {
                SettingsRow(
                    title: "Embedding Model",
                    info: "Changing the model rebuilds the index."
                ) {
                    OrttaaiDropdown(
                        selection: Binding(
                            get: { resolvedModelSelection(for: normalizedSemanticEmbeddingModel) },
                            set: { newValue in
                                semanticEmbeddingModel = newValue
                                semanticActiveIndexModelID = ""
                            }
                        ),
                        options: modelDropdownOptions(current: normalizedSemanticEmbeddingModel, embedding: true),
                        width: SettingsLayout.controlWidth
                    )
                }

                SettingsDivider()

                recommendedEmbeddingRow

                LocalModelDownloadStatus(downloader: modelDownloader)

                SettingsDivider()

                indexRow

                SettingsDivider()

                SettingsToggleRow(
                    title: "Auto-index for ChatAI",
                    info: "Indexes new dictations the next time ChatAI searches your history.",
                    isOn: $semanticMemoryAutoIndexEnabled
                )

                SettingsDivider()

                SettingsToggleRow(
                    title: "Keyword Fallback",
                    info: "Falls back to keyword search when the embedding model isn't available.",
                    isOn: $semanticEmbeddingFallbackEnabled
                )

                SettingsDivider()

                SettingsRow(
                    title: "Clear Index",
                    info: "Deletes the index and the Memory Graph built from it. Your dictations stay; the index rebuilds from them."
                ) {
                    Button(role: .destructive) {
                        isConfirmingClearIndex = true
                    } label: {
                        Label("Clear…", systemImage: "trash")
                    }
                    .buttonStyle(OrttaaiButtonStyle(.secondary, destructive: true, size: .small))
                    .disabled(isIndexing || (semanticStats?.chunkCount ?? 0) == 0)
                }
            }
        }
        .task {
            refreshSemanticStats()
        }
        .confirmationDialog(
            "Clear the semantic memory index?",
            isPresented: $isConfirmingClearIndex,
            titleVisibility: .visible
        ) {
            Button("Clear Index", role: .destructive) { clearSemanticIndex() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the index and the Memory Graph built from it. Your dictations stay, and the index rebuilds from them.")
        }
    }

    /// Memory Graph insights: always computed from your notes; a model only
    /// phrases them.
    private var graphInsightsCard: some View {
        SettingsCard(
            "Graph Insights",
            info: "Memory Graph insights are computed from the connections between your notes. A local model phrases them; with it off, they use plain phrasing."
        ) {
            OrttaaiSwitch(title: "Graph Insights Model", isOn: $semanticInsightSummaryEnabled)
        } content: {
            if semanticInsightSummaryEnabled {
                SettingsRow(
                    title: "Insight Model",
                    info: "If it isn't on \(providerKind.displayName) yet, Generate Insights offers to download it first."
                ) {
                    OrttaaiDropdown(
                        selection: Binding(
                            get: { resolvedModelSelection(for: semanticInsightSummaryModel) },
                            set: { semanticInsightSummaryModel = $0 }
                        ),
                        options: modelDropdownOptions(current: semanticInsightSummaryModel),
                        width: SettingsLayout.controlWidth
                    )
                }
            }
        }
    }

    // MARK: - Semantic index

    /// How much is indexed and with what, with Index Now.
    private var indexRow: some View {
        SettingsRow(title: "Index", info: "Auto-index keeps this current; Index Now catches up straight away.") {
            HStack(spacing: Spacing.sm) {
                Text(indexStatusText)
                    .font(.Orttaai.caption)
                    .foregroundStyle(Color.Orttaai.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button {
                    Task {
                        await modelDownloader.run(model: normalizedSemanticEmbeddingModel, purpose: "Semantic memory") {
                            await indexSemanticMemory()
                        }
                    }
                } label: {
                    Label(isIndexing ? "Indexing…" : "Index Now", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                .disabled(isIndexing || modelDownloader.isDownloading)
            }
        }
    }

    private var indexStatusText: String {
        if let indexMessage { return indexMessage }
        guard let stats = semanticStats, stats.chunkCount > 0 else { return "Nothing indexed yet" }
        let model = stats.activeModelID.isEmpty ? "keywords" : stats.activeModelID
        return "\(stats.embeddedChunkCount.formatted()) of \(stats.chunkCount.formatted()) notes · \(model)"
    }

    private func refreshSemanticStats() {
        semanticStats = SemanticMemoryService().stats()
    }

    private func indexSemanticMemory() async {
        isIndexing = true
        indexMessage = "Indexing…"
        let result = await SemanticMemoryService().indexPendingTranscriptions(limit: 1_000)
        if let error = result.errorMessage {
            indexMessage = error
        } else {
            indexMessage = nil
        }
        refreshSemanticStats()
        isIndexing = false
    }

    private func clearSemanticIndex() {
        do {
            try SemanticMemoryService().clearIndex()
            indexMessage = nil
        } catch {
            indexMessage = "Couldn't clear the index: \(error.localizedDescription)"
        }
        refreshSemanticStats()
    }

    private var modelDownloadsCard: some View {
        SettingsCard(
            "Model Downloads",
            info: "Curated lightweight models from \(providerKind.displayName). Installing one also selects it for that feature."
        ) {
            if isLoadingOllamaCatalog {
                HStack(spacing: Spacing.xs) {
                    ProgressView().controlSize(.small)
                    Text("Loading curated models…")
                        .font(.Orttaai.caption)
                        .foregroundStyle(Color.Orttaai.textSecondary)
                }
                .padding(.bottom, Spacing.xs)
            } else if !downloadableOllamaModels.isEmpty {
                downloadRow(
                    title: "Polish",
                    selection: $selectedPolishDownloadModel,
                    model: normalizedSelectedPolishDownloadModel,
                    canInstall: canInstallPolishModel
                ) { model in
                    localLLMPolishModel = model
                }

                SettingsDivider()

                downloadRow(
                    title: "Insights",
                    selection: $selectedInsightsDownloadModel,
                    model: normalizedSelectedInsightsDownloadModel,
                    canInstall: canInstallInsightsModel
                ) { model in
                    localLLMInsightsModel = model
                }

                SettingsDivider()

                downloadRow(
                    title: "Semantic",
                    selection: $selectedSemanticDownloadModel,
                    model: normalizedSelectedSemanticDownloadModel,
                    canInstall: canInstallSemanticModel
                ) { model in
                    semanticEmbeddingModel = model
                    semanticActiveIndexModelID = ""
                }
            } else {
                SettingsFootnote(ollamaCatalogMessage)
            }

            if let ollamaInstallStatusMessage {
                if let ollamaInstallProgress {
                    ProgressView(value: ollamaInstallProgress) {
                        Text(ollamaInstallStatusMessage)
                            .font(.Orttaai.caption)
                            .foregroundStyle(Color.Orttaai.textSecondary)
                    }
                    .tint(Color.Orttaai.accent)
                    .padding(.vertical, Spacing.xs)
                } else {
                    HStack(spacing: Spacing.xs) {
                        if isInstallingOllamaModel {
                            ProgressView().controlSize(.small)
                        }
                        Text(ollamaInstallStatusMessage)
                            .font(.Orttaai.caption)
                            .foregroundStyle(Color.Orttaai.textSecondary)
                    }
                    .padding(.vertical, Spacing.xs)
                }
            }

            if let ollamaInstallSuccessMessage {
                SettingsNotice(kind: .success, message: ollamaInstallSuccessMessage) {
                    self.ollamaInstallSuccessMessage = nil
                }
            }

            if let ollamaInstallError {
                SettingsNotice(kind: .error, message: ollamaInstallError) {
                    self.ollamaInstallError = nil
                }
            }
        }
    }

    /// One curated-download row: pick a model, install it, and select it for
    /// the feature once the download finishes.
    private func downloadRow(
        title: String,
        selection: Binding<String>,
        model: String,
        canInstall: Bool,
        onInstalled: @escaping (String) -> Void
    ) -> some View {
        SettingsRow(title: title) {
            HStack(spacing: Spacing.sm) {
                OrttaaiDropdown(
                    selection: selection,
                    options: downloadableOllamaModels.map { .init($0.name, ollamaCatalogLabel(for: $0)) },
                    width: 260
                )

                Button {
                    Task {
                        let installed = await installOllamaModel(named: model)
                        if installed {
                            await MainActor.run { onInstalled(model) }
                        }
                    }
                } label: {
                    if isInstallingOllamaModel && installingOllamaModelName == model {
                        Label("Installing…", systemImage: "arrow.down.circle")
                    } else if isOllamaModelInstalled(model) {
                        Label("Installed", systemImage: "checkmark.circle")
                    } else {
                        Label("Install", systemImage: "arrow.down.circle")
                    }
                }
                .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                .frame(minWidth: 96, alignment: .leading)
                .disabled(
                    !canInstall ||
                    isCheckingOllama ||
                    isLoadingOllamaCatalog ||
                    isInstallingOllamaModel ||
                    isOllamaModelInstalled(model)
                )
            }
        }
    }

    private var selectorTrigger: some View {
        HStack(spacing: Spacing.md) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(spacing: Spacing.sm) {
                    Text(displayNameForCurrentModel)
                        .font(.Orttaai.bodyMedium)
                        .foregroundStyle(Color.Orttaai.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.86)

                    if let selectedModel {
                        modelBadgeCluster(for: selectedModel, precision: resolvedRow(for: selectedModel).precision)
                    }
                }

                Text(metaLine(for: selectedModel))
                    .font(.Orttaai.secondary)
                    .foregroundStyle(Color.Orttaai.textSecondary)
                    .lineLimit(1)
            }

            Spacer()

            Image(systemName: isPickerExpanded ? "chevron.up" : "chevron.down")
                .font(.Orttaai.caption.weight(.semibold))
                .foregroundStyle(Color.Orttaai.textSecondary)
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: CornerRadius.input, style: .continuous)
                .fill(Color.Orttaai.bgPrimary.opacity(0.48))
        )
        .overlay(
            RoundedRectangle(cornerRadius: CornerRadius.input, style: .continuous)
                .stroke(Color.Orttaai.border, lineWidth: BorderWidth.standard)
        )
    }

    private func metaLine(for model: ModelInfo?) -> String {
        guard let model else { return "No model selected" }
        // Size follows the loaded/downloaded variant, never the curated alias.
        let sizeText = ModelSizeFormatter.text(for: resolvedRow(for: model))
        return "\(sizeText) • \(model.speedLabel.rawValue) • \(model.accuracyLabel.rawValue) accuracy"
    }

    // MARK: - Model Row

    private func compactModelRow(_ model: ModelInfo) -> some View {
        let modelID = ModelManager.canonicalModelListID(model.id)
        let selectedID = ModelManager.canonicalModelListID(selectedModelId)
        let resolved = resolvedRow(for: model)
        let isSelected = modelID == selectedID
        let isDownloaded = resolved.isDownloaded
        let isUnsupported = !model.isDeviceSupported
        let storageBlocksDownload = !isDownloaded && (!modelStorage.isAvailable || !modelStorage.isWritable)
        let isThisSwitching = switchingModelId == model.id && isSwitching
        let isMigratingThisFamily = migratingFamilyID == modelID
        let switchingStatusText = isDownloaded ? "Loading + warm-up..." : "Downloading + warm-up..."

        return VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.sm) {
            Button {
                guard !isUnsupported, !isSwitching, !isDeletingModel, migratingFamilyID == nil else { return }
                switchToModel(model)
            } label: {
                HStack(spacing: Spacing.sm) {
                    if isThisSwitching {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 13, height: 13)
                    } else {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isSelected ? Color.Orttaai.accent : Color.Orttaai.textTertiary)
                    }

                    Text(model.name)
                        .font(.Orttaai.bodyMedium)
                        .foregroundStyle(isUnsupported ? Color.Orttaai.textTertiary : Color.Orttaai.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.86)

                    // Measured on-disk size for downloaded builds; the exact
                    // selected variant's estimate for models not on this Mac.
                    Text(ModelSizeFormatter.text(for: resolved))
                        .font(.Orttaai.secondary)
                        .foregroundStyle(Color.Orttaai.textSecondary)
                        .lineLimit(1)

                    modelBadgeCluster(for: model, precision: resolved.precision)

                    Spacer(minLength: Spacing.sm)

                    if isThisSwitching {
                        Text(switchingStatusText)
                            .font(.Orttaai.caption)
                            .foregroundStyle(Color.Orttaai.accent)
                    } else if isSelected {
                        Text("Current")
                            .font(.Orttaai.caption)
                            .foregroundStyle(Color.Orttaai.accent)
                    } else if isDownloaded {
                        Text("Downloaded")
                            .font(.Orttaai.caption)
                            .foregroundStyle(Color.Orttaai.textSecondary)
                    }
                }
                .padding(.horizontal, Spacing.sm)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: CornerRadius.input, style: .continuous)
                        .fill(isSelected ? Color.Orttaai.accentSubtle : Color.Orttaai.bgPrimary.opacity(0.36))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.input, style: .continuous)
                        .stroke(isSelected ? Color.Orttaai.accent.opacity(0.35) : Color.Orttaai.border, lineWidth: BorderWidth.standard)
                )
                .opacity(isUnsupported ? 0.62 : 1.0)
            }
            .buttonStyle(.plain)
            .disabled(isUnsupported || storageBlocksDownload || isSwitching || isDeletingModel || migratingFamilyID != nil)
            .help(storageBlocksDownload ? "Choose an available, writable model folder before downloading." : "")

            if isDownloaded && !isSelected {
                Button {
                    deleteError = nil
                    pendingDeleteModel = model
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(OrttaaiButtonStyle(.secondary, destructive: true, size: .small))
                .help("Remove this model's downloaded files")
                .accessibilityLabel("Remove downloaded files for \(model.name)")
                .disabled(isSwitching || isDeletingModel || migratingFamilyID != nil)
            }
            }

            if let offer = resolved.migrationOffer {
                QuantizedMigrationOfferView(
                    offer: offer,
                    isMigrating: isMigratingThisFamily,
                    isDisabled: isSwitching || isDeletingModel
                        || !modelStorage.isAvailable || !modelStorage.isWritable
                        || (migratingFamilyID != nil && !isMigratingThisFamily),
                    onMigrate: { startQuantizedMigration(offer) },
                    onDismiss: { dismissMigrationOffer(offer) }
                )
                .padding(.leading, Spacing.lg)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Variant Truth & Quantized Migration

    /// Resolves what this family row must show so it never contradicts the
    /// disk or the loaded model: loaded variant first, then the downloaded
    /// build with its measured size, then the exact download estimate.
    private func resolvedRow(for model: ModelInfo) -> ResolvedModelRow {
        ModelVariantResolver.resolveRow(
            family: model,
            downloadedVariants: downloadedVariants,
            activeModelID: activeModelId.isEmpty ? nil : activeModelId,
            dismissedMigrationFamilies: QuantizedMigrationDismissals.parse(dismissedMigrationFamiliesRaw)
        )
    }

    private func startQuantizedMigration(_ offer: QuantizedMigrationOffer) {
        guard let manager = ModelManager.shared else {
            migrationError = "Model manager unavailable."
            return
        }

        migrationError = nil
        migrationSuccessMessage = nil
        migratingFamilyID = offer.familyID
        let previousActiveModelID = activeModelId

        Task {
            defer { migratingFamilyID = nil }
            let migrator = QuantizedMigrator(
                operations: ModelManagerQuantizedMigrationOperations(manager: manager)
            )
            do {
                try await migrator.migrate(offer: offer, previousActiveModelID: previousActiveModelID)
                if ModelManager.canonicalModelListID(selectedModelId) == offer.familyID {
                    selectedModelId = offer.quantizedVariantID
                }
                let reclaimed = ModelSizeFormatter.text(forBytes: offer.estimatedReclaimedBytes)
                migrationSuccessMessage = "Switched to \(ModelManager.formatDisplayName(offer.quantizedVariantID)). Reclaimed ~\(reclaimed)."
            } catch {
                migrationError = error.localizedDescription
            }
            await refreshDownloadedMetrics()
        }
    }

    private func dismissMigrationOffer(_ offer: QuantizedMigrationOffer) {
        dismissedMigrationFamiliesRaw = QuantizedMigrationDismissals.adding(
            offer.familyID,
            to: dismissedMigrationFamiliesRaw
        )
    }

    private func switchToModel(_ model: ModelInfo) {
        let targetModelID = TranscriptionModelSelectionPolicy.resolvedModelID(
            selectedModelID: model.id,
            dictationLanguage: dictationLanguage
        )
        guard let manager = ModelManager.shared else {
            // ModelManager not initialized yet — fall back to just setting the preference
            selectedModelId = targetModelID
            activeModelId = ""
            return
        }

        switchError = nil
        isSwitching = true
        switchingModelId = targetModelID

        Task {
            do {
                try await manager.switchModel(toModelId: targetModelID)
                selectedModelId = targetModelID
                withAnimation(.easeInOut(duration: 0.15)) {
                    isPickerExpanded = false
                }
                await refreshDownloadedMetrics()
            } catch {
                switchError = error.localizedDescription
            }
            isSwitching = false
            switchingModelId = nil
        }
    }

    /// As in Dictation settings: Express loads the model the language calls
    /// for, and while it dictates the language the Whisper fallback is only
    /// recorded, never loaded over it.
    private func switchToLanguageOptimizedSmallModelIfNeeded() {
        let express = ExpressEngine.isSupported ? ModelManager.shared?.express : nil
        let targetModelID = TranscriptionModelSelectionPolicy.resolvedModelID(
            selectedModelID: selectedModelId,
            dictationLanguage: dictationLanguage
        )
        guard targetModelID != selectedModelId else {
            express?.dictationLanguageDidChange()
            return
        }

        guard let manager = ModelManager.shared else {
            selectedModelId = targetModelID
            activeModelId = ""
            return
        }

        if AppSettings().isExpressEngineActive {
            selectedModelId = targetModelID
            activeModelId = ""
            express?.dictationLanguageDidChange()
            return
        }

        switchError = nil
        isSwitching = true
        switchingModelId = targetModelID
        Task {
            do {
                try await manager.switchModel(toModelId: targetModelID)
                selectedModelId = targetModelID
                await refreshDownloadedMetrics()
            } catch {
                switchError = error.localizedDescription
            }
            isSwitching = false
            switchingModelId = nil
            express?.dictationLanguageDidChange()
        }
    }

    private func deleteDownloadedModel(_ model: ModelInfo) {
        guard let manager = ModelManager.shared else {
            deleteError = "Model manager unavailable."
            return
        }

        let normalizedModelID = ModelManager.normalizedModelID(model.id)
        guard ModelManager.normalizedModelID(selectedModelId) != normalizedModelID else {
            deleteError = "Can't remove the current model. Switch models first."
            return
        }

        isDeletingModel = true
        Task {
            defer { isDeletingModel = false }
            do {
                try await manager.deleteModel(named: model.id)
                await refreshDownloadedMetrics()
            } catch {
                deleteError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func modelBadgeCluster(for model: ModelInfo, precision: ModelVariantPrecision? = nil) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.xs) {
                compatibilityBadge(for: model)
                languageBadge(for: model)
                if let precision {
                    ModelPrecisionChip(precision: precision)
                }
            }

            HStack(spacing: Spacing.xs) {
                compatibilityBadge(for: model, compact: true)
                languageBadge(for: model, compact: true)
                if let precision {
                    ModelPrecisionChip(precision: precision, compact: true)
                }
            }

            compatibilityDot(for: model)
        }
    }

    /// English-only and Multilingual chips are mutually exclusive by
    /// construction: one call, one boolean, one chip.
    private func languageBadge(for model: ModelInfo, compact: Bool = false) -> some View {
        badge(
            compact
                ? ModelVariantResolver.compactLanguageBadgeTitle(isEnglishOnly: model.isEnglishOnly)
                : ModelVariantResolver.languageBadgeTitle(isEnglishOnly: model.isEnglishOnly),
            color: Color.Orttaai.textTertiary,
            compact: compact
        )
    }

    @ViewBuilder
    private func compatibilityBadge(for model: ModelInfo, compact: Bool = false) -> some View {
        if model.isDeviceRecommended {
            badge(compact ? "Rec" : "Recommended", color: Color.Orttaai.accent, compact: compact)
        } else if model.isDeviceSupported {
            badge(compact ? "OK" : "Supported", color: Color.Orttaai.textSecondary, compact: compact)
        } else {
            badge("Heavy", color: Color.Orttaai.warning, compact: compact)
        }
    }

    private func compatibilityDot(for model: ModelInfo) -> some View {
        Circle()
            .fill(compatibilityColor(for: model))
            .frame(width: 8, height: 8)
            .overlay(
                Circle()
                    .stroke(Color.black.opacity(0.25), lineWidth: 0.5)
            )
            .accessibilityLabel(compatibilityText(for: model))
    }

    private func compatibilityColor(for model: ModelInfo) -> Color {
        if model.isDeviceRecommended { return Color.Orttaai.accent }
        if model.isDeviceSupported { return Color.Orttaai.textSecondary }
        return Color.Orttaai.warning
    }

    private func compatibilityText(for model: ModelInfo) -> String {
        if model.isDeviceRecommended { return "Recommended for this Mac" }
        if model.isDeviceSupported { return "Supported on this Mac" }
        return "May be heavy for this Mac"
    }

    private func badge(_ text: String, color: Color, compact: Bool = false) -> some View {
        Text(text)
            .font(.Orttaai.caption)
            .foregroundStyle(color)
            .padding(.horizontal, compact ? 6 : Spacing.sm)
            .padding(.vertical, compact ? 1 : 2)
            .background(color.opacity(0.12))
            .clipShape(Capsule())
            .lineLimit(1)
    }

    private func normalizeAdvancedDecodingValues() {
        let normalized = DecodingPreferences(
            preset: decodingPreset,
            expertOverridesEnabled: advancedDecodingEnabled,
            temperature: decodingTemperature,
            topK: decodingTopK,
            fallbackCount: decodingFallbackCount,
            compressionRatioThreshold: decodingCompressionRatioThreshold,
            logProbThreshold: decodingLogProbThreshold,
            noSpeechThreshold: decodingNoSpeechThreshold,
            workerCount: decodingWorkerCount
        ).clamped()

        decodingPresetRaw = normalized.preset.rawValue
        advancedDecodingEnabled = normalized.expertOverridesEnabled
        decodingTemperature = normalized.temperature
        decodingTopK = normalized.topK
        decodingFallbackCount = normalized.fallbackCount
        decodingCompressionRatioThreshold = normalized.compressionRatioThreshold
        decodingLogProbThreshold = normalized.logProbThreshold
        decodingNoSpeechThreshold = normalized.noSpeechThreshold
        decodingWorkerCount = normalized.workerCount
    }

    private func normalizeLocalLLMSettings() {
        localLLMEndpoint = localLLMEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if localLLMEndpoint.isEmpty {
            localLLMEndpoint = "http://127.0.0.1:11434"
        }
        forgeEndpoint = forgeEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if forgeEndpoint.isEmpty {
            forgeEndpoint = LocalLLMProviderKind.forge.defaultEndpoint
        }

        localLLMPolishModel = sanitizeLocalLLMModel(localLLMPolishModel, fallback: "gemma4:e2b")
        localLLMInsightsModel = sanitizeLocalLLMModel(localLLMInsightsModel, fallback: "gemma4:e2b")
        semanticEmbeddingModel = semanticEmbeddingModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if semanticEmbeddingModel.isEmpty {
            semanticEmbeddingModel = "all-minilm"
        }
        semanticActiveIndexModelID = semanticActiveIndexModelID.trimmingCharacters(in: .whitespacesAndNewlines)

        // Old defaults are migrated once in AppSettings; here we only keep
        // values inside the ranges the controls offer.
        localLLMPolishTimeoutMs = max(80, min(4_000, localLLMPolishTimeoutMs))
        localLLMPolishMaxChars = max(80, min(2_000, localLLMPolishMaxChars))
        localLLMInsightsContextTokens = max(8_192, min(262_144, localLLMInsightsContextTokens))
    }

    private var providerKind: LocalLLMProviderKind {
        LocalLLMProviderKind(rawValue: localLLMProviderRaw) ?? .ollama
    }

    private var activeLLMClient: any LocalLLMServing {
        LocalLLM.client(for: providerKind)
    }

    private var activeLLMEndpoint: String {
        switch providerKind {
        case .ollama: return localLLMEndpoint
        case .lmStudio: return lmStudioEndpoint
        case .forge: return forgeEndpoint
        }
    }

    private var activeLLMEndpointBinding: Binding<String> {
        switch providerKind {
        case .ollama: return $localLLMEndpoint
        case .lmStudio: return $lmStudioEndpoint
        case .forge: return $forgeEndpoint
        }
    }

    @ViewBuilder
    private var forgeRuntimeRows: some View {
        if let unsupportedReason = forgeService.unsupportedReason {
            SettingsNotice(kind: .info, message: unsupportedReason)
        } else if ollamaStatusReachable != true || forgeService.isWorking {
            SettingsRow(
                title: "Forge Engine",
                info: "Native Apple Silicon Metal 4.0 inference engine with fast multi-model residency and persistent Radix prefix caching. Downloads the signed v\(ForgeServiceManager.releaseVersion) binary (\(ForgeServiceManager.releaseSizeLabel)) and runs locally."
            ) {
                HStack(spacing: Spacing.sm) {
                    if forgeService.isWorking {
                        ProgressView().controlSize(.small)
                        Text(forgeService.statusMessage ?? "Working…")
                            .font(.Orttaai.caption)
                            .foregroundStyle(Color.Orttaai.textSecondary)
                            .lineLimit(1)
                    } else if forgeService.isInstalled {
                        Button {
                            Task {
                                let started = await forgeService.start(endpoint: forgeEndpoint)
                                if started {
                                    await checkOllamaAvailability()
                                }
                            }
                        } label: {
                            Label("Start Forge", systemImage: "play.fill")
                        }
                        .buttonStyle(OrttaaiButtonStyle(.primary, size: .small))
                        .disabled(isCheckingOllama)
                    } else {
                        Button {
                            Task {
                                let started = await forgeService.installAndStart(endpoint: forgeEndpoint)
                                if started {
                                    await checkOllamaAvailability()
                                }
                            }
                        } label: {
                            Label(
                                forgeService.hasOlderManagedInstall
                                    ? "Update & Start Forge (\(ForgeServiceManager.releaseSizeLabel))"
                                    : "Install & Start Forge (\(ForgeServiceManager.releaseSizeLabel))",
                                systemImage: "arrow.down.circle.fill"
                            )
                        }
                        .buttonStyle(OrttaaiButtonStyle(.primary, size: .small))
                        .disabled(isCheckingOllama)
                    }
                }
            }

            if let progress = forgeService.downloadProgress {
                ProgressView(value: progress)
                    .tint(Color.Orttaai.accent)
                    .padding(.bottom, Spacing.xs)
            }

            if !forgeService.isInstalled && !forgeService.isWorking {
                SettingsFootnote("Native Metal 4.0 inference engine for Apple Silicon — fast multi-model residency, Radix prefix caching, and built-in Hugging Face model downloads.")
            }

            SettingsDivider()
        } else if forgeService.isManagedProcessRunning {
            SettingsRow(
                title: "Forge Engine",
                info: "Running in the background on this Mac, managed by Orttaai."
            ) {
                HStack(spacing: Spacing.sm) {
                    Label("Managed by Orttaai", systemImage: "checkmark.circle.fill")
                        .font(.Orttaai.caption)
                        .foregroundStyle(Color.Orttaai.success)
                    Button("Stop") {
                        Task {
                            await forgeService.stopAndWait()
                            await checkOllamaAvailability()
                        }
                    }
                    .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                    .disabled(forgeService.isWorking)
                }
            }

            SettingsDivider()
        }

        if let forgeError = forgeService.errorMessage {
            SettingsNotice(kind: .error, message: forgeError) {
                forgeService.dismissError()
            }
        }
    }

    private func checkOllamaAvailability() async {
        isCheckingOllama = true
        defer { isCheckingOllama = false }

        let providerName = providerKind.displayName
        let health = await activeLLMClient.checkHealth(
            baseURLString: activeLLMEndpoint,
            timeoutMs: 1_500
        )
        let embeddingModels = await Self.embeddingModels(
            among: health.installedModels,
            client: activeLLMClient,
            endpoint: activeLLMEndpoint
        )
        await MainActor.run {
            ollamaStatusReachable = health.isReachable
            ollamaStatusMessage = health.message
            installedOllamaModels = health.installedModels
            embeddingModelNames = embeddingModels
        }

        // Curated one-click downloads only exist for Ollama; LM Studio manages
        // its own downloads.
        guard providerKind.supportsModelInstall else {
            await MainActor.run {
                downloadableOllamaModels = []
                ollamaCatalogMessage = ""
            }
            return
        }

        guard health.isReachable else {
            await MainActor.run {
                downloadableOllamaModels = []
                ollamaCatalogMessage = "\(providerName) must be reachable before loading downloadable models."
            }
            return
        }

        await fetchOllamaLibraryModels()
    }

    private func fetchOllamaLibraryModels() async {
        let provider = providerKind
        await MainActor.run {
            isLoadingOllamaCatalog = true
            ollamaCatalogMessage = "Loading curated models for \(provider.displayName)..."
        }

        do {
            let catalog: [OllamaCatalogModel]
            switch provider {
            case .forge:
                catalog = await LocalLLM.forgeClient.fetchLibraryModels(limit: 80)
            case .ollama:
                catalog = try await LocalLLM.ollamaClient.fetchLibraryModels(limit: 80)
            case .lmStudio:
                catalog = []
            }
            await MainActor.run {
                downloadableOllamaModels = catalog
                if catalog.isEmpty {
                    ollamaCatalogMessage = "No curated models configured."
                } else {
                    ollamaCatalogMessage = "Loaded \(catalog.count) curated \(provider.displayName) models."
                    syncDownloadSelectionsFromCatalog()
                }
            }
        } catch {
            await MainActor.run {
                downloadableOllamaModels = []
                ollamaCatalogMessage = "Could not load \(provider.displayName) library models: \(error.localizedDescription)"
            }
        }

        await MainActor.run {
            isLoadingOllamaCatalog = false
        }
    }

    private func syncDownloadSelectionsFromCatalog() {
        let names = downloadableOllamaModels.map(\.name)
        if !names.contains(selectedPolishDownloadModel) {
            selectedPolishDownloadModel = names.first(where: {
                canonicalOllamaModelName($0) == canonicalOllamaModelName(localLLMPolishModel)
            }) ?? names.first ?? ""
        }
        if !names.contains(selectedInsightsDownloadModel) {
            selectedInsightsDownloadModel = names.first(where: {
                canonicalOllamaModelName($0) == canonicalOllamaModelName(localLLMInsightsModel)
            }) ?? names.first ?? ""
        }
        if !names.contains(selectedSemanticDownloadModel) {
            selectedSemanticDownloadModel = names.first(where: {
                canonicalOllamaModelName($0) == canonicalOllamaModelName(semanticEmbeddingModel)
            }) ?? names.first(where: { $0.lowercased().contains("embed") || $0.lowercased().contains("minilm") }) ?? names.first ?? ""
        }
    }

    /// The installed model matching the stored value, or the stored value
    /// itself when the current provider doesn't have it.
    private func resolvedModelSelection(for currentValue: String) -> String {
        let canonicalCurrent = canonicalOllamaModelName(currentValue)
        return installedOllamaModels.first { canonicalOllamaModelName($0) == canonicalCurrent } ?? currentValue
    }

    /// Installed models, with the stored value injected at the top (flagged as
    /// not installed) when the current provider doesn't have it — so the
    /// dropdown always displays the active model without a separate text field.
    // MARK: - Recommended embedding model

    /// Recommended embedding model (`nomic-embed-text` for Ollama/LM Studio,
    /// `Qwen3-Embedding-0.6B` for Forge): optional, downloaded and served by the
    /// user's own server. Download when it's missing, Use when it's installed but
    /// not chosen, In use when it is.
    @ViewBuilder
    private var recommendedEmbeddingRow: some View {
        let recommendedName = providerKind.recommendedEmbeddingName
        let installed = providerKind.installedRecommendedEmbeddingModel(in: installedOllamaModels)
        SettingsRow(
            title: "Recommended",
            info: "\(recommendedName) finds related notes by meaning. It's optional: without it, semantic memory uses keywords. \(providerKind.displayName) downloads, stores and serves it; Orttaai doesn't host models."
        ) {
            HStack(spacing: Spacing.sm) {
                Text(recommendedName)
                    .font(.Orttaai.mono)
                    .foregroundStyle(Color.Orttaai.textSecondary)

                if let installed, canonicalOllamaModelName(installed) == canonicalOllamaModelName(normalizedSemanticEmbeddingModel) {
                    Label("In use", systemImage: "checkmark.circle.fill")
                        .font(.Orttaai.caption)
                        .foregroundStyle(Color.Orttaai.success)
                } else if let installed {
                    Button {
                        useEmbeddingModel(installed)
                    } label: {
                        Label("Use", systemImage: "checkmark.circle")
                    }
                    .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                    .help("Use \(installed) for semantic memory. The index rebuilds with it.")
                } else if ollamaStatusReachable == true {
                    Button {
                        Task { await downloadRecommendedEmbeddingModel() }
                    } label: {
                        if modelDownloader.isDownloading {
                            Label("Downloading…", systemImage: "arrow.down.circle")
                        } else {
                            Label(
                                providerKind.recommendedEmbeddingSize.map { "Download (\($0))" } ?? "Download",
                                systemImage: "arrow.down.circle"
                            )
                        }
                    }
                    .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                    .disabled(modelDownloader.isDownloading || isInstallingOllamaModel)
                    .help("\(providerKind.displayName) downloads it and serves it from this Mac.")
                } else {
                    Text("Start \(providerKind.displayName) to download")
                        .font(.Orttaai.caption)
                        .foregroundStyle(Color.Orttaai.textTertiary)
                }
            }
        }
    }

    private func useEmbeddingModel(_ model: String) {
        semanticEmbeddingModel = model
        // A different model means a different index.
        semanticActiveIndexModelID = ""
    }

    /// Through the download prompt: the server downloads it, then it becomes
    /// the embedding model.
    private func downloadRecommendedEmbeddingModel() async {
        let provider = providerKind
        await modelDownloader.run(
            model: provider.recommendedEmbeddingName,
            downloadName: provider.recommendedEmbeddingDownload,
            purpose: "Semantic memory"
        ) {
            await checkOllamaAvailability()
            if let installed = provider.installedRecommendedEmbeddingModel(in: installedOllamaModels) {
                useEmbeddingModel(installed)
            }
        }
    }

    /// Asks the server what each model does (Ollama's capabilities, LM
    /// Studio's model type), falling back to the name.
    private static func embeddingModels(
        among models: [String],
        client: any LocalLLMServing,
        endpoint: String
    ) async -> Set<String> {
        await withTaskGroup(of: (String, Bool).self) { group in
            for model in models {
                group.addTask {
                    let capabilities = await client.modelCapabilities(baseURLString: endpoint, model: model, timeoutMs: 2_000)
                    let embeds = capabilities.map { $0.contains("embedding") && !$0.contains("completion") }
                        ?? LocalAIMigration.looksLikeEmbeddingModel(model)
                    return (model, embeds)
                }
            }
            return await group.reduce(into: Set<String>()) { result, pair in
                if pair.1 { result.insert(pair.0) }
            }
        }
    }

    /// Chat pickers list chat models; the embedding picker lists embedding
    /// models (or everything, when none could be told apart).
    private func modelDropdownOptions(current: String, embedding: Bool = false) -> [OrttaaiDropdown<String>.Option] {
        let matching = installedOllamaModels.filter { embeddingModelNames.contains($0) == embedding }
        let names = embedding && matching.isEmpty ? installedOllamaModels : matching
        var options = names.map { OrttaaiDropdown<String>.Option($0, $0) }
        let canonicalCurrent = canonicalOllamaModelName(current)
        let isInstalled = installedOllamaModels.contains { canonicalOllamaModelName($0) == canonicalCurrent }
        if !isInstalled, !current.isEmpty {
            options.insert(.init(current, "\(current) (not installed)"), at: 0)
        }
        return options
    }

    private func ollamaCatalogLabel(for model: OllamaCatalogModel) -> String {
        if let size = model.sizeBytes, size > 0 {
            return "\(model.name) (\(formattedByteCount(size)))"
        }
        return model.name
    }

    private func formattedByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func sanitizeLocalLLMModel(_ value: String, fallback: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return fallback
        }
        return trimmed
    }

    private func enabledOllamaModelsToWarm() -> [String] {
        var models: [String] = []
        if localLLMPolishEnabled, polishEngine == "localLLM" {
            models.append(normalizedPolishOllamaModel)
        }
        if localLLMInsightsEnabled {
            models.append(normalizedInsightsOllamaModel)
        }

        return Array(Set(models.filter { !$0.isEmpty })).sorted()
    }

    private func warmEnabledOllamaModelsIfNeeded(silent: Bool) async {
        guard ollamaStatusReachable == true else {
            if !silent {
                await MainActor.run {
                    ollamaWarmError = "Ollama must be reachable before models can be warmed."
                    ollamaWarmSuccessMessage = nil
                }
            }
            return
        }

        let models = enabledOllamaModelsToWarm()
        guard !models.isEmpty else {
            if !silent {
                await MainActor.run {
                    ollamaWarmError = "Turn on polish with the local LLM server, or Writing Insights, to warm a model."
                    ollamaWarmSuccessMessage = nil
                }
            }
            return
        }

        await MainActor.run {
            isWarmingOllamaModels = true
            ollamaWarmStatusMessage = "Priming \(models.joined(separator: ", "))..."
            ollamaWarmError = nil
            ollamaWarmSuccessMessage = nil
        }

        let client = activeLLMClient
        let endpoint = activeLLMEndpoint
        var warmed: [(name: String, elapsedMs: Int)] = []

        do {
            for model in models {
                let elapsedMs = try await client.warmModel(
                    baseURLString: endpoint,
                    model: model,
                    timeoutMs: 40_000,
                    keepAlive: LocalLLMTextProcessor.polishKeepAlive
                )
                warmed.append((name: model, elapsedMs: elapsedMs))
                await MainActor.run {
                    ollamaWarmStatusMessage = "Warmed \(model) in \(elapsedMs) ms."
                }
            }

            let summary = warmed
                .map { "\($0.name) (\($0.elapsedMs) ms)" }
                .joined(separator: ", ")
            await MainActor.run {
                ollamaWarmStatusMessage = nil
                ollamaWarmSuccessMessage = "Warm-up complete: \(summary)"
            }
        } catch {
            await MainActor.run {
                ollamaWarmError = "Warm-up failed: \(error.localizedDescription)"
            }
        }

        await MainActor.run {
            isWarmingOllamaModels = false
            if ollamaWarmError != nil {
                ollamaWarmStatusMessage = nil
            }
        }
    }

    @discardableResult
    private func installOllamaModel(named modelName: String) async -> Bool {
        let normalizedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedModel.isEmpty else {
            ollamaInstallError = "Enter a model name before install."
            return false
        }

        let downloadSpec = downloadableOllamaModels.first { $0.name == normalizedModel }?.downloadSpec ?? normalizedModel
        let client = activeLLMClient
        let endpoint = activeLLMEndpoint

        await MainActor.run {
            normalizeLocalLLMSettings()
            isInstallingOllamaModel = true
            installingOllamaModelName = normalizedModel
            ollamaInstallStatusMessage = "Starting download for \(normalizedModel)..."
            ollamaInstallProgress = nil
            ollamaInstallError = nil
            ollamaInstallSuccessMessage = nil
        }

        var succeeded = false
        do {
            try await client.downloadModel(
                baseURLString: endpoint,
                model: downloadSpec
            ) { progress in
                let message = formattedInstallMessage(progress)
                Task { @MainActor in
                    ollamaInstallStatusMessage = message
                    ollamaInstallProgress = progress.fractionCompleted
                }
            }

            await MainActor.run {
                ollamaInstallStatusMessage = nil
                ollamaInstallProgress = nil
                ollamaInstallSuccessMessage = "Installed \(normalizedModel)."
            }
            succeeded = true
            await checkOllamaAvailability()
        } catch {
            await MainActor.run {
                ollamaInstallProgress = nil
                ollamaInstallError = "Install failed for \(normalizedModel): \(error.localizedDescription)"
            }
        }

        await MainActor.run {
            isInstallingOllamaModel = false
            installingOllamaModelName = nil
        }
        return succeeded
    }

    private func formattedInstallMessage(_ progress: OllamaPullProgress) -> String {
        let status = progress.status.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanStatus = status.isEmpty ? "Downloading \(progress.model)..." : status
        guard let completedBytes = progress.completedBytes, let totalBytes = progress.totalBytes, totalBytes > 0 else {
            return cleanStatus
        }

        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        let completed = formatter.string(fromByteCount: completedBytes)
        let total = formatter.string(fromByteCount: totalBytes)
        let percent = Int((Double(completedBytes) / Double(totalBytes)) * 100)
        return "\(cleanStatus) (\(percent)% • \(completed)/\(total))"
    }

    private func isOllamaModelInstalled(_ modelName: String) -> Bool {
        let canonical = canonicalOllamaModelName(modelName)
        guard !canonical.isEmpty else { return false }
        return installedOllamaModels.contains { canonicalOllamaModelName($0) == canonical }
    }

    private func canonicalOllamaModelName(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains(":") {
            return trimmed
        }
        return "\(trimmed):latest"
    }

    private func loadInitialModels() {
        // Start with hardcoded fallback, then fetch dynamically
        models = sortedModelsForCurrentMode(hardcodedFallbackModels())
        Task { modelStorage = await ModelDirectoryLocator.shared.storageSnapshot() }
        Task { await refreshDownloadedMetrics() }
        Task { await fetchModels() }
    }

    private func fetchModels() async {
        isFetching = true
        defer { isFetching = false }

        // Use ModelManager.shared to fetch the real model list from WhisperKit
        if let manager = ModelManager.shared {
            await manager.fetchModels()
            if !manager.availableModels.isEmpty {
                models = sortedModelsForCurrentMode(manager.availableModels)
                await refreshDownloadedMetrics()
                return
            }
        }

        // Fallback: build list from hardcoded model IDs
        let fetched = hardcodedModelIds().compactMap { name -> ModelInfo? in
            guard !name.contains("test") else { return nil }

            return ModelInfo(
                id: name,
                name: formatDisplayName(name),
                downloadSizeMB: estimateSize(name),
                description: descriptionFor(name),
                minimumTier: tierFor(name),
                speedLabel: speedLabelFor(name),
                accuracyLabel: accuracyLabelFor(name),
                isDeviceRecommended: isRecommended(name),
                isDeviceSupported: isSupported(name),
                isEnglishOnly: isEnglishOnlyModel(name)
            )
        }

        models = sortedModelsForCurrentMode(fetched)
        await refreshDownloadedMetrics()
    }

    // MARK: - Disk Usage

    private func refreshDownloadedMetrics() async {
        let (metrics, isComplete) = await ModelDirectoryLocator.shared.metrics()

        let summary: String
        if metrics.downloadedModelIDs.isEmpty {
            summary = isComplete ? "No models downloaded" : "Model folder unavailable"
        } else {
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = [.useMB, .useGB]
            formatter.countStyle = .file
            let modelCount = metrics.downloadedModelIDs.count
            let sizeText = formatter.string(fromByteCount: metrics.totalBytes)
            summary = "\(modelCount) model\(modelCount == 1 ? "" : "s") downloaded • \(sizeText)"
                + (isComplete ? "" : " • some folders unavailable")
        }

        await MainActor.run {
            downloadedModelIDs = metrics.downloadedModelIDs
            downloadedVariants = metrics.variants
            diskUsage = summary
        }
    }

    private func sortedModelsForCurrentMode(_ models: [ModelInfo]) -> [ModelInfo] {
        switch modelSortMode {
        case .size:
            return ModelManager.sortModelsBySize(models)
        case .recommended:
            return ModelManager.sortModelsByRecommendation(models)
        }
    }

    // MARK: - Model Metadata Helpers (fallback when ModelManager.shared is nil)

    private func hardcodedModelIds() -> [String] {
        [
            "openai_whisper-tiny",
            "openai_whisper-tiny.en",
            "openai_whisper-base",
            "openai_whisper-base.en",
            "openai_whisper-small",
            "openai_whisper-small.en",
            "openai_whisper-medium",
            "openai_whisper-medium.en",
            "openai_whisper-large-v3-v20240930",
            "openai_whisper-large-v3",
        ]
    }

    private func hardcodedFallbackModels() -> [ModelInfo] {
        hardcodedModelIds().map { name in
            ModelInfo(
                id: name,
                name: formatDisplayName(name),
                downloadSizeMB: estimateSize(name),
                description: descriptionFor(name),
                minimumTier: tierFor(name),
                speedLabel: speedLabelFor(name),
                accuracyLabel: accuracyLabelFor(name),
                isDeviceRecommended: isRecommended(name),
                isDeviceSupported: isSupported(name),
                isEnglishOnly: isEnglishOnlyModel(name)
            )
        }
    }

    private func formatDisplayName(_ id: String) -> String {
        var name = ModelManager.formatDisplayName(id)
        // ModelManager keeps ".en" tokens intact; render them as a suffix here.
        name = name.replacingOccurrences(of: ".en", with: " (English)", options: [.caseInsensitive])
        while name.contains("  ") { name = name.replacingOccurrences(of: "  ", with: " ") }
        return name.trimmingCharacters(in: .whitespaces)
    }

    private func estimateSize(_ id: String) -> Int {
        ModelManager.estimateSize(id)
    }

    private func descriptionFor(_ id: String) -> String {
        let lowered = id.lowercased()
        if lowered.contains("tiny") { return "Quick notes, commands" }
        if lowered.contains("base") { return "Short dictation" }
        if lowered.contains("small") { return "General dictation" }
        if lowered.contains("medium") { return "Longer dictation" }
        if ModelManager.isTurboFamily(lowered) { return "Maximum accuracy, optimized speed" }
        if lowered.contains("large") { return "Highest accuracy, slowest" }
        return "WhisperKit model"
    }

    private func tierFor(_ id: String) -> HardwareTier {
        let lowered = id.lowercased()
        if lowered.contains("tiny") || lowered.contains("base") || lowered.contains("small") {
            return .m1_8gb
        }
        if lowered.contains("medium") || ModelManager.isTurboFamily(lowered) {
            return .m1_16gb
        }
        return .m3_16gb
    }

    private func speedLabelFor(_ id: String) -> SpeedLabel {
        let lowered = id.lowercased()
        if lowered.contains("tiny") { return .fastest }
        if lowered.contains("base") || lowered.contains("small") { return .fast }
        if lowered.contains("medium") || ModelManager.isTurboFamily(lowered) { return .moderate }
        return .slow
    }

    private func accuracyLabelFor(_ id: String) -> AccuracyLabel {
        let lowered = id.lowercased()
        if lowered.contains("tiny") { return .basic }
        if lowered.contains("base") { return .good }
        if lowered.contains("small") || lowered.contains("medium") { return .great }
        return .best
    }

    private func isEnglishOnlyModel(_ id: String) -> Bool {
        let lowered = ModelManager.normalizedModelID(id.lowercased())
        return lowered.hasSuffix(".en") || lowered.hasSuffix("-en") || lowered.hasSuffix("_en")
    }

    private func isRecommended(_ id: String) -> Bool {
        let hardware = HardwareDetector.detect()
        return ModelManager.canonicalModelListID(id) == ModelManager.canonicalModelListID(hardware.recommendedModel)
    }

    private func isSupported(_ id: String) -> Bool {
        let hardware = HardwareDetector.detect()
        let tier = tierFor(id)
        switch (tier, hardware.tier) {
        case (.m1_8gb, _): return true
        case (.m1_16gb, .m1_16gb), (.m1_16gb, .m3_16gb): return true
        case (.m3_16gb, .m3_16gb): return true
        default: return hardware.tier != .intel_unsupported
        }
    }
}
