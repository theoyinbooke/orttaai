// AppSettings.swift
// Orttaai

import CoreAudio
import SwiftUI
import Combine

enum TranscriptionModelSelectionPolicy {
    static let multilingualSmallModelID = "openai_whisper-small"
    static let englishSmallModelID = "openai_whisper-small.en"

    static func resolvedModelID(
        selectedModelID: String,
        dictationLanguage: String
    ) -> String {
        let selected = selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard selected == multilingualSmallModelID else { return selected }

        let language = dictationLanguage
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard language == "en" || language.hasPrefix("en-") else { return selected }
        return englishSmallModelID
    }
}

/// The engines Text Polish can run on (the `polishEngine` setting).
enum PolishEngineChoice: String, CaseIterable, Sendable {
    /// OrttaKey Polish Pro v3 (291 MB, 32k vocab, `[Words:]` hints), built in on this Mac's GPU.
    case polishProV3
    /// S1-mini by Superwhisper, built in, on this Mac's GPU.
    case s1Mini
    /// A model on the Ollama or LM Studio server.
    case localLLM
    /// Apple's on-device foundation model (macOS 26+, Apple Intelligence on).
    case appleIntelligence
}

enum DecodingPreset: String, CaseIterable, Sendable {
    case fast
    case balanced
    case accuracy

    var title: String {
        switch self {
        case .fast:
            return "Fast"
        case .balanced:
            return "Balanced"
        case .accuracy:
            return "Accuracy"
        }
    }

    var summary: String {
        switch self {
        case .fast:
            return "Fastest response for quick dictation."
        case .balanced:
            return "Balanced speed and reliable accuracy."
        case .accuracy:
            return "Higher resilience for difficult audio."
        }
    }
}

struct DecodingPreferences: Sendable, Equatable {
    let preset: DecodingPreset
    let expertOverridesEnabled: Bool
    let temperature: Double
    let topK: Int
    let fallbackCount: Int
    let compressionRatioThreshold: Double
    let logProbThreshold: Double
    let noSpeechThreshold: Double
    let workerCount: Int

    nonisolated static let defaultTemperature = 0.0
    nonisolated static let defaultTopK = 5
    nonisolated static let defaultFallbackCount = 3
    nonisolated static let defaultCompressionRatioThreshold = 2.4
    nonisolated static let defaultLogProbThreshold = -1.0
    nonisolated static let defaultNoSpeechThreshold = 0.6
    nonisolated static let defaultWorkerCount = 0 // 0 means auto

    nonisolated static let `default` = DecodingPreferences(
        preset: .fast,
        expertOverridesEnabled: false,
        temperature: defaultTemperature,
        topK: defaultTopK,
        fallbackCount: defaultFallbackCount,
        compressionRatioThreshold: defaultCompressionRatioThreshold,
        logProbThreshold: defaultLogProbThreshold,
        noSpeechThreshold: defaultNoSpeechThreshold,
        workerCount: defaultWorkerCount
    )

    nonisolated func clamped() -> DecodingPreferences {
        DecodingPreferences(
            preset: preset,
            expertOverridesEnabled: expertOverridesEnabled,
            temperature: max(0.0, min(1.0, temperature)),
            topK: max(1, min(20, topK)),
            fallbackCount: max(0, min(10, fallbackCount)),
            compressionRatioThreshold: max(1.5, min(4.0, compressionRatioThreshold)),
            logProbThreshold: max(-3.0, min(0.0, logProbThreshold)),
            noSpeechThreshold: max(0.0, min(1.0, noSpeechThreshold)),
            workerCount: max(0, min(8, workerCount))
        )
    }
}

final class AppSettings: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()

    init(defaults: UserDefaults = .standard) {
        // Remove retired insertion/rewrite state. Version this reliability
        // recovery so users can deliberately re-enable optional polish later
        // without every launch overriding their choice.
        // Apple Intelligence Polish used to be a separate switch that ran
        // after the chosen engine, even with Polish off (and polished twice
        // with it on). It's now one of the Polish engines: whoever used it on
        // its own keeps it, as their engine with Polish on.
        if let appleOn = defaults.object(forKey: "appleIntelligencePolishEnabled") as? Bool {
            if appleOn, !defaults.bool(forKey: "localLLMPolishEnabled") {
                defaults.set(true, forKey: "localLLMPolishEnabled")
                defaults.set(PolishEngineChoice.appleIntelligence.rawValue, forKey: "polishEngine")
            }
            defaults.removeObject(forKey: "appleIntelligencePolishEnabled")
        }
        // Only remove retired keys that actually exist. On macOS 27,
        // `removeObject(forKey:)` posts `UserDefaults.didChangeNotification`
        // even for missing keys, which can trigger an infinite SwiftUI
        // re-render loop if `AppSettings()` is constructed inside a view
        // hierarchy observing `@AppStorage`.
        for key in Self.retiredKeys where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
        }
        let recoveryVersionKey = "dictationReliabilityRecoveryVersion"
        if defaults.integer(forKey: recoveryVersionKey) < 1 {
            defaults.set(false, forKey: "localLLMPolishEnabled")
            defaults.removeObject(forKey: "inFieldStreamingEnabled")
            defaults.removeObject(forKey: "KeyboardShortcuts_pasteLastTranscript")
            defaults.set(1, forKey: recoveryVersionKey)
        }
        // Old defaults that were too low, rewritten once so a value the user
        // picks afterwards sticks (these used to be replaced on every read).
        let polishDefaultsVersionKey = "polishDefaultsMigrationVersion"
        if defaults.integer(forKey: polishDefaultsVersionKey) < 1 {
            // 220 (pre-1.5) and 650 (pre-polish-default-on) were too short for
            // real local generation.
            if [220, 650].contains(defaults.integer(forKey: "localLLMPolishTimeoutMs")) {
                defaults.set(3_000, forKey: "localLLMPolishTimeoutMs")
            }
            if defaults.integer(forKey: "localLLMPolishMaxChars") == 280 {
                defaults.set(400, forKey: "localLLMPolishMaxChars")
            }
            if defaults.integer(forKey: "localLLMInsightsContextTokens") == 65_536 {
                defaults.set(16_384, forKey: "localLLMInsightsContextTokens")
            }
            defaults.set(1, forKey: polishDefaultsVersionKey)
        }
    }

    /// Keys of settings that no longer exist, deleted at launch so they don't
    /// linger: Polish Mode (orphaned in 1.7), Low Latency Mode (removed in
    /// 1.19: Express covers speed, and it barely changed decoding), the
    /// fast-first onboarding that setup stopped using, the Home auto-open
    /// flag that nothing set, and the voice-edit limits that are now fixed.
    static let retiredKeys = [
        "polishModeEnabled",
        "lowLatencyModeEnabled",
        "fastFirstOnboardingEnabled",
        "fastFirstRecommendedModelId",
        "fastFirstPrefetchStarted",
        "fastFirstPrefetchReady",
        "fastFirstUpgradeDismissed",
        "fastFirstPrefetchErrorMessage",
        "homeWorkspaceAutoOpenEnabled",
        "editCommandTimeoutMs",
        "editCommandMaxChars",
    ]

    @AppStorage("selectedModelId") var selectedModelId: String = "openai_whisper-small"
    @AppStorage("activeModelId") var activeModelId: String = ""
    /// Dictate with Express (Cohere Transcribe 2.0 Nano or Fluid Speech)
    /// instead of the selected Whisper model, which stays selected as the
    /// fallback. Per Mac: the model package is downloaded on each Mac separately.
    @AppStorage("expressEngineEnabled") var expressEngineEnabled: Bool = false
    /// Which Express model runs: `ExpressModel.rawValue`, Core by default.
    /// Per Mac, like the switch above.
    @AppStorage("expressModel") var expressModelRaw: String = ExpressModel.defaultModel.rawValue
    /// Express checks Personal Memory dictionary words against the audio.
    @AppStorage("expressWordBoostEnabled") var expressWordBoostEnabled: Bool = true
    /// Express decodes each stretch of speech at the speaker's pauses while
    /// recording, leaving only the last stretch for after the key is released.
    @AppStorage("expressLiveSegmentsEnabled") var expressLiveSegmentsEnabled: Bool = false
    @AppStorage("selectedAudioDeviceID") var selectedAudioDeviceID: String = ""
    /// Persistent UID of the chosen microphone; see `AudioInputSelection`.
    /// Empty for System Default and for choices made before it was kept.
    @AppStorage("selectedAudioDeviceUID") var selectedAudioDeviceUID: String = ""
    @AppStorage("launchAtLogin") var launchAtLogin: Bool = false
    @AppStorage("hasCompletedSetup") var hasCompletedSetup: Bool = false
    @AppStorage("showProcessingEstimate") var showProcessingEstimate: Bool = true
    /// Corner toast and in-window celebration when a badge is earned.
    @AppStorage("celebrateMilestones") var celebrateMilestones: Bool = true
    @AppStorage("spokenFormattingEnabled") var spokenFormattingEnabled: Bool = true
    /// Breaks a long dictation that came out as one block into paragraphs.
    @AppStorage("autoParagraphsEnabled") var autoParagraphsEnabled: Bool = true
    @AppStorage("dictionaryEnabled") var dictionaryEnabled: Bool = true
    /// Corrects recognizer near-misses of dictionary targets (Tematope ->
    /// Temitope) after the literal source rows have run.
    @AppStorage("fuzzyDictionaryEnabled") var fuzzyDictionaryEnabled: Bool = true
    /// Removes fillers and stutters and capitalizes a lowercase "i" in the
    /// recognizer's output.
    @AppStorage("disfluencyCleanupEnabled") var disfluencyCleanupEnabled: Bool = true
    @AppStorage("snippetsEnabled") var snippetsEnabled: Bool = true
    /// Feeds active dictionary targets and snippet triggers to short,
    /// whole-utterance recognizer decodes. Live clip bias is disabled because
    /// the ASR corpus measured worse WER, latency, and prompt hallucinations;
    /// post-hoc dictionary replacement still applies to every path.
    @AppStorage("vocabularyBiasEnabled") var vocabularyBiasEnabled: Bool = true
    @AppStorage("aiSuggestionsEnabled") var aiSuggestionsEnabled: Bool = false
    /// Suggests dictionary words from fixes the user makes right after a
    /// dictation is inserted (`EditLearningWatcher`).
    @AppStorage("learnFromEditsEnabled") var learnFromEditsEnabled: Bool = true
    @AppStorage("githubStarPromptCompleted") var githubStarPromptCompleted: Bool = false
    @AppStorage("githubStarPromptShownCount") var githubStarPromptShownCount: Int = 0
    @AppStorage("githubStarPromptLastShownAtEpoch") var githubStarPromptLastShownAtEpoch: Double = 0

    // Transcription
    @AppStorage("dictationLanguage") var dictationLanguage: String = "en"
    @AppStorage("maxRecordingDuration") var maxRecordingDuration: Int = 90

    // Hands-free (tap-to-toggle) dictation
    @AppStorage("handsFreeModeEnabled") var handsFreeModeEnabled: Bool = true
    @AppStorage("handsFreeSilenceStopEnabled") var handsFreeSilenceStopEnabled: Bool = true
    @AppStorage("handsFreeSilenceStopSeconds") var handsFreeSilenceStopSeconds: Double = 4.0
    /// Hands-free recordings get their own generous cap (seconds), separate
    /// from the push-to-talk max duration.
    @AppStorage("handsFreeMaxRecordingDuration") var handsFreeMaxRecordingDuration: Int = 600
    /// Tap Right Option to start and tap again to stop. Off by default: it
    /// needs Input Monitoring, and that permission belongs to this Mac, so
    /// the setting isn't synced.
    @AppStorage("rightOptionDictationEnabled") var rightOptionDictationEnabled: Bool = false

    // Voice edit commands (select text, speak an instruction, selection is
    // transformed in place). Rides the polish LLM provider/model; when no
    // local provider is reachable the edit fails honestly and the selection
    // stays untouched, so the default is safe.
    @AppStorage("editCommandsEnabled") var editCommandsEnabled: Bool = true
    /// With text selected, an instruction spoken on the dictation shortcut
    /// ("make this shorter") edits the selection; anything else replaces it
    /// as before. Needs `editCommandsEnabled`.
    @AppStorage("editWithDictationKeyEnabled") var editWithDictationKeyEnabled: Bool = true
    /// Tap Right Command to record an edit (of the selection, or the last
    /// dictation) and tap again to apply it. Off by default: like the Right
    /// Option key it needs Input Monitoring, which belongs to this Mac, so
    /// the setting isn't synced.
    @AppStorage("rightCommandEditEnabled") var rightCommandEditEnabled: Bool = false
    /// How long a voice edit may take, and the longest selection it accepts.
    static let editCommandTimeoutMs = 6_000
    static let editCommandMaxChars = 1_500

    // Advanced / Compute
    @AppStorage("computeMode") var computeMode: String = "cpuAndNeuralEngine"
    @AppStorage("decodingPreset") var decodingPresetRaw: String = DecodingPreset.balanced.rawValue
    @AppStorage("advancedDecodingEnabled") var advancedDecodingEnabled: Bool = false
    @AppStorage("decodingTemperature") var decodingTemperature: Double = DecodingPreferences.defaultTemperature
    @AppStorage("decodingTopK") var decodingTopK: Int = DecodingPreferences.defaultTopK
    @AppStorage("decodingFallbackCount") var decodingFallbackCount: Int = DecodingPreferences.defaultFallbackCount
    @AppStorage("decodingCompressionRatioThreshold") var decodingCompressionRatioThreshold: Double = DecodingPreferences.defaultCompressionRatioThreshold
    @AppStorage("decodingLogProbThreshold") var decodingLogProbThreshold: Double = DecodingPreferences.defaultLogProbThreshold
    @AppStorage("decodingNoSpeechThreshold") var decodingNoSpeechThreshold: Double = DecodingPreferences.defaultNoSpeechThreshold
    @AppStorage("decodingWorkerCount") var decodingWorkerCount: Int = DecodingPreferences.defaultWorkerCount

    // Local LLM (Forge, Ollama, or LM Studio)
    // Provider choice and endpoints are device-specific and intentionally not
    // synced across Macs.
    @AppStorage("localLLMProvider") var localLLMProviderRaw: String = LocalLLMProviderKind.ollama.rawValue
    @AppStorage("lmStudioEndpoint") var lmStudioEndpoint: String = "http://127.0.0.1:1234"
    @AppStorage("forgeEndpoint") var forgeEndpoint: String = "http://127.0.0.1:8080"
    /// Optional rewriting is off by default so the recognizer's final result
    /// remains authoritative. Users can opt in from Model settings.
    @AppStorage("localLLMPolishEnabled") var localLLMPolishEnabled: Bool = false
    @AppStorage("localLLMEndpoint") var localLLMEndpoint: String = "http://127.0.0.1:11434"
    @AppStorage("localLLMPolishModel") var localLLMPolishModel: String = "gemma4:e2b"
    /// Which model Text Polish uses: "polishProV3" (OrttaKey Polish Pro v3,
    /// built in), "s1Mini" (S1-mini by Superwhisper, built in), "localLLM"
    /// (the local LLM server's model below), or "appleIntelligence".
    @AppStorage("polishEngine") var polishEngine: String = "polishProV3"
    @AppStorage("localLLMPolishTimeoutMs") var localLLMPolishTimeoutMs: Int = 3_000
    @AppStorage("localLLMPolishMaxChars") var localLLMPolishMaxChars: Int = 400
    @AppStorage("localLLMInsightsEnabled") var localLLMInsightsEnabled: Bool = false
    @AppStorage("localLLMInsightsModel") var localLLMInsightsModel: String = "gemma4:e2b"
    @AppStorage("localLLMInsightsContextTokens") var localLLMInsightsContextTokens: Int = 16_384
    @AppStorage("localLLMInsightsThinkingEnabled") var localLLMInsightsThinkingEnabled: Bool = false
    @AppStorage("semanticMemoryEnabled") var semanticMemoryEnabled: Bool = true
    @AppStorage("semanticMemoryAutoIndexEnabled") var semanticMemoryAutoIndexEnabled: Bool = true
    @AppStorage("semanticEmbeddingFallbackEnabled") var semanticEmbeddingFallbackEnabled: Bool = true
    @AppStorage("semanticEmbeddingModel") var semanticEmbeddingModel: String = "all-minilm"
    @AppStorage("semanticActiveIndexModelID") var semanticActiveIndexModelID: String = ""
    @AppStorage("semanticInsightSummaryEnabled") var semanticInsightSummaryEnabled: Bool = true
    @AppStorage("semanticInsightSummaryModel") var semanticInsightSummaryModel: String = "gemma4:e2b"

    /// Set once LocalAIMigration has moved this install off the removed
    /// cloud providers; see `LocalAIMigration.currentVersion`.
    @AppStorage("aiProviderMigrationVersion") var aiProviderMigrationVersion: Int = 0
    /// Shown once in Model settings after the migration switched provider.
    @AppStorage("aiProviderMigrationNotice") var aiProviderMigrationNotice: String = ""

    var selectedAudioDevice: String? {
        selectedAudioDeviceID.isEmpty ? nil : selectedAudioDeviceID
    }

    /// The device to record from for the chosen mic, nil for System Default
    /// (including when the chosen mic is not connected).
    var selectedInputDeviceID: AudioDeviceID? {
        AudioInputSelection.deviceID(
            selectedUID: selectedAudioDeviceUID,
            legacyID: selectedAudioDevice,
            devices: AudioDeviceManager.currentInputDevices
        )
    }

    var decodingPreset: DecodingPreset {
        DecodingPreset(rawValue: decodingPresetRaw) ?? .balanced
    }

    var decodingPreferences: DecodingPreferences {
        DecodingPreferences(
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
    }

    /// The silence window (seconds) after which a hands-free recording
    /// auto-stops, or nil when silence auto-stop is turned off. Clamped to
    /// the supported 1–10s range.
    var effectiveHandsFreeSilenceStopSeconds: TimeInterval? {
        guard handsFreeSilenceStopEnabled else { return nil }
        return max(1.0, min(10.0, handsFreeSilenceStopSeconds))
    }

    /// Supported recording caps (seconds); the Settings sliders use the same
    /// ranges. The stored values arrive from cloud sync and from test runs
    /// that share this defaults domain, so they are never trusted raw.
    static let pushToTalkMaxRecordingDurationRange: ClosedRange<Int> = 10...300
    static let handsFreeMaxRecordingDurationRange: ClosedRange<Int> = 120...1800

    /// Push-to-talk recording cap, clamped to the supported range.
    var effectiveMaxRecordingDuration: TimeInterval {
        let range = Self.pushToTalkMaxRecordingDurationRange
        return TimeInterval(max(range.lowerBound, min(range.upperBound, maxRecordingDuration)))
    }

    /// Hands-free recording cap, clamped to the supported range so a stray
    /// tiny value can never cut a recording off after a few seconds.
    var effectiveHandsFreeMaxRecordingDuration: TimeInterval {
        let range = Self.handsFreeMaxRecordingDurationRange
        return TimeInterval(max(range.lowerBound, min(range.upperBound, handsFreeMaxRecordingDuration)))
    }

    /// The language dictation runs in ("auto" detects it).
    var effectiveDictationLanguage: String {
        dictationLanguage
    }

    var effectiveSelectedModelId: String {
        TranscriptionModelSelectionPolicy.resolvedModelID(
            selectedModelID: selectedModelId,
            dictationLanguage: dictationLanguage
        )
    }

    /// Keeps an explicit English Small selection on Whisper's English-only
    /// checkpoint. The multilingual checkpoint remains authoritative for
    /// Auto Detect and every non-English language.
    @discardableResult
    func applyLanguageOptimizedSmallModelSelection() -> String {
        let resolved = effectiveSelectedModelId
        if resolved != selectedModelId {
            selectedModelId = resolved
            activeModelId = ""
        }
        return resolved
    }

    var expressModel: ExpressModel {
        get { ExpressModel(rawValue: expressModelRaw) ?? .defaultModel }
        set { expressModelRaw = newValue.rawValue }
    }

    /// Express runs only when it is on, this Mac supports it, and dictation is
    /// in a language the chosen model knows (English for Lite, 14 global
    /// languages + Auto Detect for Core, 25 European languages for Fluid);
    /// anything else dictates with the selected Whisper model.
    var isExpressEngineActive: Bool {
        expressEngineEnabled
            && ExpressEngine.isSupported
            && expressModel.supportsLanguage(effectiveDictationLanguage)
    }

    /// Word Boost runs with Express on English dictation: its model and the
    /// dictionary matching it feeds are English.
    var isExpressWordBoostActive: Bool {
        isExpressEngineActive
            && expressWordBoostEnabled
            && ExpressEngine.usesEnglishPostProcessing(language: effectiveDictationLanguage)
    }

    /// The model dictation runs on, for the dashboards: Express when it is
    /// active (it is never stored as `activeModelId`), otherwise the loaded
    /// Whisper model; nil before any model has loaded.
    var dictationModelIDForDisplay: String? {
        if isExpressEngineActive { return expressModel.modelID }
        let active = activeModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        return active.isEmpty ? nil : active
    }

    /// The model dictation should load: Express when it is active, otherwise
    /// the Whisper selection (with its English Small adjustment applied).
    @discardableResult
    func dictationModelID() -> String {
        let whisperModelID = applyLanguageOptimizedSmallModelSelection()
        return isExpressEngineActive ? expressModel.modelID : whisperModelID
    }

    /// Records the model that just transcribed. `activeModelId` names the
    /// Whisper model, so an Express load never overwrites it.
    func recordLoadedModel(_ modelID: String) {
        guard !ExpressEngine.isModelID(modelID) else { return }
        activeModelId = modelID
    }

    var normalizedLocalLLMEndpoint: String {
        let trimmed = localLLMEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "http://127.0.0.1:11434" : trimmed
    }

    /// The local model server in use. A stored value from a removed cloud
    /// provider reads as Ollama until LocalAIMigration rewrites it.
    var localLLMProvider: LocalLLMProviderKind {
        get { LocalLLMProviderKind(rawValue: localLLMProviderRaw) ?? .ollama }
        set { localLLMProviderRaw = newValue.rawValue }
    }

    var normalizedLMStudioEndpoint: String {
        let trimmed = lmStudioEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? LocalLLMProviderKind.lmStudio.defaultEndpoint : trimmed
    }

    var normalizedForgeEndpoint: String {
        ForgeClient.normalizedEndpoint(forgeEndpoint)
    }

    func endpoint(for kind: LocalLLMProviderKind) -> String {
        switch kind {
        case .ollama: return normalizedLocalLLMEndpoint
        case .lmStudio: return normalizedLMStudioEndpoint
        case .forge: return normalizedForgeEndpoint
        }
    }

    /// Endpoint for the currently selected LLM provider. Every feature
    /// (polish, insights, chat, tone, semantic memory) resolves through this.
    var activeLocalLLMEndpoint: String {
        endpoint(for: localLLMProvider)
    }

    /// Client for the currently selected LLM provider.
    var activeLocalLLMClient: any LocalLLMServing {
        LocalLLM.client(for: localLLMProvider)
    }

    /// Embeddings and dictation polish run on the same local provider as
    /// everything else; these names remain for their call sites.
    var embeddingLLMClient: any LocalLLMServing { activeLocalLLMClient }
    var embeddingLLMEndpoint: String { activeLocalLLMEndpoint }
    var polishLLMProvider: LocalLLMProviderKind { localLLMProvider }
    var polishLLMClient: any LocalLLMServing { activeLocalLLMClient }
    var polishLLMEndpoint: String { activeLocalLLMEndpoint }

    var normalizedLocalLLMPolishModel: String {
        sanitizeLocalLLMModel(localLLMPolishModel, fallback: "gemma4:e2b")
    }

    var normalizedLocalLLMInsightsModel: String {
        sanitizeLocalLLMModel(localLLMInsightsModel, fallback: "gemma4:e2b")
    }

    var normalizedSemanticEmbeddingModel: String {
        sanitizeSemanticEmbeddingModel(semanticEmbeddingModel, fallback: "all-minilm")
    }

    var normalizedSemanticInsightSummaryModel: String {
        sanitizeLocalLLMModel(semanticInsightSummaryModel, fallback: "gemma4:e2b")
    }

    var localLLMInsightCandidateModels: [String] {
        var candidates: [String] = []
        if localLLMInsightsEnabled {
            candidates.append(normalizedLocalLLMInsightsModel)
        }
        // The polish model doubles as an insights fallback.
        if localLLMPolishEnabled {
            candidates.append(normalizedLocalLLMPolishModel)
        }
        var seen = Set<String>()
        return candidates.filter { model in
            let key = model.lowercased()
            guard !key.isEmpty, !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
    }

    /// The engine Text Polish runs on. Apple Intelligence falls back to
    /// OrttaKey Polish Pro v3 when the Mac can't run it right now (turned off
    /// in System Settings, or the model is still downloading), so Polish keeps
    /// working.
    var polishEngineChoice: PolishEngineChoice {
        switch PolishEngineChoice(rawValue: polishEngine) {
        case .polishProV3, nil: return .polishProV3
        case .s1Mini: return .s1Mini
        case .localLLM: return .localLLM
        case .appleIntelligence:
            return AppleIntelligencePolishProcessor.isModelAvailable ? .appleIntelligence : .polishProV3
        }
    }

    /// Text Polish runs OrttaKey Polish Pro v3 in-process.
    var usesPolishProV3: Bool { polishEngineChoice == .polishProV3 }
    /// Text Polish runs S1-mini in-process.
    var usesS1MiniPolish: Bool { polishEngineChoice == .s1Mini }
    /// Text Polish runs one of the built-in in-process GGUF polish models.
    var usesBuiltInPolish: Bool { polishEngineChoice == .polishProV3 || polishEngineChoice == .s1Mini }
    /// Text Polish runs on the Ollama / LM Studio server.
    var usesLocalLLMPolish: Bool { polishEngineChoice == .localLLM }
    /// Text Polish runs on Apple's on-device model.
    var usesAppleIntelligencePolish: Bool { polishEngineChoice == .appleIntelligence }

    var clampedLocalLLMPolishTimeoutMs: Int {
        max(80, min(4_000, localLLMPolishTimeoutMs))
    }

    var clampedLocalLLMPolishMaxChars: Int {
        max(80, min(2_000, localLLMPolishMaxChars))
    }

    var clampedLocalLLMInsightsContextTokens: Int {
        max(8_192, min(262_144, localLLMInsightsContextTokens))
    }

    private func sanitizeLocalLLMModel(_ value: String, fallback: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // The model the user picked is the model that runs.
        return trimmed.isEmpty ? fallback : trimmed
    }

    private func sanitizeSemanticEmbeddingModel(_ value: String, fallback: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    func syncTranscriptionSettings(to transcriptionService: any Transcribing) async {
        await transcriptionService.updateSettings(
            language: effectiveDictationLanguage,
            computeMode: computeMode,
            decodingPreferences: decodingPreferences
        )
        await transcriptionService.setExpressLiveSegments(expressLiveSegmentsEnabled)
    }
}
