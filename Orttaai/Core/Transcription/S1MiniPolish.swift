// S1MiniPolish.swift
// Orttaai
//
// In-process Text Polish via PolishEngine (llama.cpp on Metal GPU), supporting
// both OrttaKey Polish Pro v3 (291 MB, Qwen3-0.6B pruned to 32k vocab with
// `[Words:]` personal dictionary hints) and S1-mini by Superwhisper (484 MB).
// No local LLM server has to be running. Each paragraph is polished and
// checked on its own within a time budget that grows with the dictation, so
// long dictations are polished too instead of skipped.

import Foundation
import os
import PolishEngine

/// Which built-in in-process GGUF Polish model to download, load, and run.
enum BuiltInPolishModel: String, CaseIterable, Equatable, Sendable {
    case polishProV3
    case s1Mini

    var package: ExpressModelPackage {
        switch self {
        case .polishProV3: return ExpressModelStore.polishProV3
        case .s1Mini: return ExpressModelStore.s1Mini
        }
    }

    var fileName: String {
        switch self {
        case .polishProV3: return "orttakey-polish-pro-v3-q4_k_m.gguf"
        case .s1Mini: return "s1-mini-q4_k_m.gguf"
        }
    }

    var promptSchema: PolishPrompt.Schema {
        switch self {
        case .polishProV3: return .v3
        case .s1Mini: return .legacy
        }
    }

    var displayName: String {
        switch self {
        case .polishProV3: return "OrttaKey Polish Pro v3"
        case .s1Mini: return "S1-mini"
        }
    }

    var shortDescription: String {
        switch self {
        case .polishProV3:
            return "A fast 473M model (32k vocab) trained for dictation clean-up with personal vocabulary hints (`[Words:]`): removes fillers, resolves self-corrections, preserves numbers and names, and runs 30% faster in 40% less space."
        case .s1Mini:
            return "A 0.6B model trained only to clean up dictation: it removes fillers, resolves self-corrections, punctuates and writes lists, without rewriting what you said."
        }
    }

    var footnote: String {
        switch self {
        case .polishProV3:
            return "OrttaKey Polish Pro v3 (Qwen3-0.6B 28L, 32k vocab, Apache 2.0), pulled directly from Hugging Face (theoyinbooke/orttakey-polish-pro-GGUF). Runs inside Orttaai on this Mac."
        case .s1Mini:
            return "S1-mini by Superwhisper (Apache 2.0), built on Qwen3 0.6B. It runs inside Orttaai on this Mac."
        }
    }

    var changeLabel: String {
        switch self {
        case .polishProV3: return "Polish Pro v3 applied"
        case .s1Mini: return "S1-mini polish applied"
        }
    }

    static func from(_ choice: PolishEngineChoice) -> BuiltInPolishModel? {
        switch choice {
        case .polishProV3: return .polishProV3
        case .s1Mini: return .s1Mini
        case .localLLM, .appleIntelligence: return nil
        }
    }
}

enum BuiltInEditResult: Sendable, Equatable {
    case edited(String)
    case notInstalled
    case timedOut
    case failed(String)
}

enum S1MiniStatus: Equatable {
    case checking
    case notInstalled
    case downloading(progress: Double)
    /// On disk, not loaded (Polish is off, or another engine is chosen).
    case installed
    case loading
    case ready
    case failed(String)
}

/// Downloads the selected built-in Polish model when asked, loads it when
/// Polish needs it, and keeps only the active model resident on the GPU.
@Observable
final class S1MiniPolishController {
    static let shared = S1MiniPolishController()

    static let modelFileName = BuiltInPolishModel.s1Mini.fileName

    private(set) var statuses: [BuiltInPolishModel: S1MiniStatus] = [:]
    private(set) var statusModel: BuiltInPolishModel = .polishProV3

    var status: S1MiniStatus {
        statuses[statusModel] ?? .checking
    }

    // Shared by startup, Settings changes and recording-time warm-ups.
    // Read the current snapshot only when a warm-up actually runs.
    @ObservationIgnored weak var vocabulary: (any WordBoostVocabularyProviding & AnyObject)?
    private let locator: ModelDirectoryLocator
    private var loadedModel: BuiltInPolishModel?
    private var polisher: S1MiniPolisher?
    /// Held while the model is loaded: it's memory-mapped from the model
    /// folder, which may need a security scope.
    private var access: ModelStorageAccess?
    private var loading: (model: BuiltInPolishModel, task: Task<S1MiniPolisher?, Never>)?
    /// The warm-up run for the loaded model, so it runs once per load (or when hints change).
    private var warming: (model: BuiltInPolishModel, task: Task<Void, Never>)?
    /// The bounded `[Words:]` hints last warmed into the KV prefix cache.
    private var warmedHints: [String]?
    /// Active cancellable download tasks per model so UI navigation never
    /// orphans a download and users can cancel/resume cleanly.
    private var installTasks: [BuiltInPolishModel: Task<Void, Never>] = [:]
    /// Bumped on unload or model switch so an in-flight load never publishes a stale model.
    private var generation = 0

    init(locator: ModelDirectoryLocator = .shared) {
        self.locator = locator
    }

    private func setStatus(_ newStatus: S1MiniStatus, for model: BuiltInPolishModel) {
        statuses[model] = newStatus
        statusModel = model
    }

    /// Status for a specific built-in Polish model (used by Settings rows).
    func status(for model: BuiltInPolishModel) -> S1MiniStatus {
        statuses[model] ?? .checking
    }

    /// Re-reads whether `model` is on disk (Settings calls this).
    func refresh(for model: BuiltInPolishModel = .polishProV3) async {
        if case .downloading = statuses[model] { return }
        if case .loading = statuses[model] { return }
        if loadedModel == model, polisher != nil {
            setStatus(.ready, for: model)
            return
        }
        let installed = await isInstalled(model)
        if case .downloading = statuses[model] { return }
        if case .loading = statuses[model] { return }
        if loadedModel == model, polisher != nil {
            setStatus(.ready, for: model)
            return
        }
        setStatus(installed ? .installed : .notInstalled, for: model)
    }

    /// Starts a tracked, cancellable download for `model`.
    func startInstall(_ model: BuiltInPolishModel = .polishProV3) {
        if installTasks[model] != nil { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.install(model)
            self.installTasks[model] = nil
        }
        installTasks[model] = task
    }

    /// Cancels an active download for `model`, keeping partial bytes on disk so
    /// a later retry resumes from where it stopped.
    func cancelInstall(_ model: BuiltInPolishModel) {
        installTasks[model]?.cancel()
        installTasks[model] = nil
        if case .downloading = statuses[model] {
            setStatus(.notInstalled, for: model)
        }
    }

    func install(_ model: BuiltInPolishModel = .polishProV3) async {
        if case .downloading = statuses[model] { return }
        if loadedModel != nil, loadedModel != model {
            unload()
        }
        setStatus(.downloading(progress: 0), for: model)
        do {
            let access = try await locator.beginAccess(createIfNeeded: true, requiresWrite: true)
            let reported = OSAllocatedUnfairLock<Double>(initialState: -1.0)
            try await ExpressModelStore.install(model.package, into: access.url) { fraction in
                let shouldEmit = reported.withLock { last -> Bool in
                    if fraction - last >= 0.01 || fraction >= 1 || (last < 0 && fraction > 0) {
                        last = fraction
                        return true
                    }
                    return false
                }
                guard shouldEmit else { return }
                Task { @MainActor [weak self] in
                    guard let self, case .downloading = self.statuses[model] else { return }
                    self.statuses[model] = .downloading(progress: fraction)
                }
            }
            try Task.checkCancellation()
            Logger.model.info("\(model.displayName, privacy: .public) installed")
            setStatus(.installed, for: model)
            await warmUp(model)
        } catch is CancellationError {
            Logger.model.info("Installing \(model.displayName, privacy: .public) cancelled; partial bytes kept for resume")
            setStatus(.notInstalled, for: model)
        } catch {
            Logger.model.error("Installing \(model.displayName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            setStatus(.failed(error.localizedDescription), for: model)
        }
    }

    /// The loaded polisher for `model`, loading it first if it's on disk; nil
    /// when it isn't downloaded or couldn't load.
    func readyPolisher(for model: BuiltInPolishModel = .s1Mini) async -> S1MiniPolisher? {
        if loadedModel == model, let polisher { return polisher }
        if let loading, loading.model == model { return await loading.task.value }
        if loadedModel != nil, loadedModel != model {
            unload()
        }
        let task = Task { await load(model) }
        loading = (model, task)
        let loaded = await task.value
        if loading?.model == model {
            loading = nil
        }
        return loaded
    }

    /// Keeps the selected built-in model ready while Polish is on; unloads when
    /// Polish is off or switched to Ollama / Apple Intelligence.
    func sync(with settings: AppSettings) {
        guard settings.localLLMPolishEnabled,
              let target = BuiltInPolishModel.from(settings.polishEngineChoice) else {
            unload()
            return
        }
        if loadedModel != nil, loadedModel != target {
            unload()
        }
        statusModel = target
        let targetHints = target == .polishProV3
            ? PolishPrompt.boundedHints(from: vocabulary?.wordBoostTerms().map(\.text) ?? [])
            : []
        if let warming, warming.model == target, warmedHints == targetHints { return }
        switch statuses[target] {
        case .notInstalled, .downloading, .failed: return
        default: break
        }
        warming?.task.cancel()
        warmedHints = targetHints
        let task = Task { await self.runWarmUp(for: target, hints: targetHints) }
        warming = (target, task)
    }

    /// Loads `model` and warms it; waits when that's already running.
    func warmUp(_ model: BuiltInPolishModel = .s1Mini) async {
        if warming?.model != model {
            warming?.task.cancel()
            let task = Task { await self.runWarmUp(for: model) }
            warming = (model, task)
        }
        await warming?.task.value
    }

    /// Warms `model` only when already downloaded on disk (used when Voice
    /// Editing starts recording with Polish Pro v3).
    func warmUpIfInstalled(_ model: BuiltInPolishModel) {
        if loadedModel == model, polisher != nil { return }
        if warming?.model == model { return }
        let task = Task {
            guard await self.isInstalled(model) else { return }
            await self.runWarmUp(for: model)
        }
        warming = (model, task)
    }

    /// Runs OrttaKey Polish Pro v3's `[Task: edit]` mode in-process on the GPU.
    func editWithPolishProV3(
        selection: String,
        request: String,
        wordHints: [String],
        timeoutMs: Int
    ) async -> BuiltInEditResult {
        guard await isInstalled(.polishProV3) else { return .notInstalled }
        guard let polisher = await readyPolisher(for: .polishProV3) else {
            return .failed("OrttaKey Polish Pro v3 couldn't load")
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(max(500, timeoutMs)))
        do {
            guard let text = try await polisher.edit(
                selection: selection,
                request: request,
                wordHints: wordHints,
                deadline: deadline
            ) else {
                return .timedOut
            }
            return .edited(text)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func runWarmUp(for model: BuiltInPolishModel, hints explicitHints: [String]? = nil) async {
        guard let polisher = await readyPolisher(for: model) else {
            if warming?.model == model {
                warming = nil
                warmedHints = nil
            }
            return
        }
        let started = ContinuousClock.now
        let sample = "so um this is a quick warm up sentence, uh, to get polish ready"
        let hints = explicitHints ?? (model == .polishProV3 ? PolishPrompt.boundedHints(from: vocabulary?.wordBoostTerms().map(\.text) ?? []) : [])
        warmedHints = hints
        _ = try? await polisher.polish(sample, wordHints: hints, deadline: started.advanced(by: .seconds(5)))
        let elapsed = started.duration(to: .now)
        Logger.ai.info("\(model.displayName, privacy: .public) warmed in \(Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000), privacy: .public) ms")
    }

    /// Frees the model's memory when Polish is turned off or another engine is chosen.
    func unload() {
        generation += 1
        warming?.task.cancel()
        warming = nil
        warmedHints = nil
        guard polisher != nil else { return }
        let previous = loadedModel
        polisher = nil
        loadedModel = nil
        access = nil
        if let previous {
            statuses[previous] = .installed
        }
        Logger.ai.info("\(previous?.displayName ?? "Built-in polish", privacy: .public) unloaded")
    }

    /// Whether quitting has to free the model first.
    var holdsModel: Bool { polisher != nil || loading != nil }

    /// Frees the model before the app exits: llama.cpp aborts at exit while a
    /// model is still on the GPU.
    func unloadBeforeQuit() async {
        let loaded: S1MiniPolisher?
        if let polisher {
            loaded = polisher
        } else {
            loaded = await loading?.task.value
        }
        unload()
        await loaded?.unload()
    }

    private func load(_ model: BuiltInPolishModel) async -> S1MiniPolisher? {
        let loadGeneration = generation
        do {
            let access = try await locator.beginAccess(createIfNeeded: false, requiresWrite: false)
            guard await locator.probe({ ExpressModelStore.isInstalled(model.package, in: access.url) }) == true else {
                if generation == loadGeneration { setStatus(.notInstalled, for: model) }
                return nil
            }
            guard generation == loadGeneration else { return nil }
            setStatus(.loading, for: model)
            let path = ExpressModelStore.folder(for: model.package, in: access.url)
                .appendingPathComponent(model.fileName).path
            let loaded = S1MiniPolisher(modelPath: path, promptSchema: model.promptSchema)
            let seconds = try await loaded.load()
            guard generation == loadGeneration else {
                await loaded.unload()
                return nil
            }
            self.access = access
            self.loadedModel = model
            self.polisher = loaded
            setStatus(.ready, for: model)
            Logger.ai.info("\(model.displayName, privacy: .public) loaded in \(Int(seconds * 1_000), privacy: .public) ms")
            return loaded
        } catch {
            Logger.ai.error("Loading \(model.displayName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            if generation == loadGeneration { setStatus(.failed(error.localizedDescription), for: model) }
            return nil
        }
    }

    private func isInstalled(_ model: BuiltInPolishModel) async -> Bool {
        guard let access = try? await locator.beginAccess(createIfNeeded: false, requiresWrite: false) else { return false }
        return await locator.probe({ ExpressModelStore.isInstalled(model.package, in: access.url) }) == true
    }
}

/// Polishes the rules text with the chosen built-in GGUF model (`OrttaKey
/// Polish Pro v3` or `S1-mini`) when Text Polish is on; otherwise passes the
/// text through. Whatever can't polish safely or in time keeps the rules text.
final class S1MiniPolishProcessor: TextProcessor {
    private let baseProcessor: TextProcessor
    private let settings: AppSettings
    private let controller: S1MiniPolishController

    init(baseProcessor: TextProcessor, settings: AppSettings, controller: S1MiniPolishController = .shared) {
        self.baseProcessor = baseProcessor
        self.settings = settings
        self.controller = controller
    }

    func process(_ input: TextProcessorInput) async throws -> TextProcessorOutput {
        let baseOutput = try await baseProcessor.process(input)
        guard settings.localLLMPolishEnabled,
              let model = BuiltInPolishModel.from(settings.polishEngineChoice),
              !input.deferPolish else {
            return baseOutput
        }
        let text = baseOutput.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 8, let polisher = await controller.readyPolisher(for: model) else {
            return baseOutput
        }

        let words = text.split(whereSeparator: \.isWhitespace).count
        let started = ContinuousClock.now
        let deadline = started.advanced(by: S1MiniPolisher.timeBudget(forWords: words))
        // Dictionary words already in the transcript must survive verbatim; on
        // Polish Pro v3, personal dictionary terms are also passed via `[Words:]`.
        let dictionaryTerms = wordBoostTerms().map(\.text)
        let hints = model == .polishProV3 ? dictionaryTerms : []
        let checkEnglish = settings.effectiveDictationLanguage == "en" && EnglishLexicon.isAvailable
        do {
            let outcome = try await polisher.polish(
                text,
                protecting: dictionaryTerms,
                wordHints: hints,
                isKnownWord: checkEnglish ? EnglishLexicon.polishValidator(for: text) : nil,
                deadline: deadline
            )
            let elapsed = started.duration(to: .now)
            let milliseconds = Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
            let kept = outcome.notes.isEmpty ? "" : " (kept the rules text: \(outcome.notes.joined(separator: "; ")))"
            Logger.ai.info(
                "\(model.displayName, privacy: .public) polish: \(outcome.polished, privacy: .public) of \(outcome.paragraphs, privacy: .public) paragraphs in \(milliseconds, privacy: .public) ms\(kept, privacy: .public)"
            )
            guard outcome.applied, outcome.text != text else { return baseOutput }

            var polishedText = outcome.text
            var changes = baseOutput.changes
            if settings.spokenFormattingEnabled {
                let formatted = SpokenFormattingFormatter.format(polishedText)
                polishedText = formatted.text
                for change in formatted.changes where !changes.contains(change) { changes.append(change) }
            }
            guard polishedText != text else { return baseOutput }
            changes.append(model.changeLabel)
            return TextProcessorOutput(text: polishedText, changes: changes)
        } catch {
            Logger.ai.debug("\(model.displayName, privacy: .public) polish unavailable: \(error.localizedDescription, privacy: .public)")
            return baseOutput
        }
    }

    func isAvailable() -> Bool {
        baseProcessor.isAvailable()
    }
}

extension S1MiniPolishProcessor: PolishWarming {
    func warmPolishIfIdle() {
        controller.sync(with: settings)
        (baseProcessor as? PolishWarming)?.warmPolishIfIdle()
    }
}

extension S1MiniPolishProcessor: WordBoostVocabularyProviding {
    func wordBoostTerms() -> [WordBoostTerm] {
        (baseProcessor as? WordBoostVocabularyProviding)?.wordBoostTerms() ?? []
    }
}

extension S1MiniPolishProcessor: VocabularyBiasProviding {
    func vocabularyBiasTerms() -> [String] {
        (baseProcessor as? VocabularyBiasProviding)?.vocabularyBiasTerms() ?? []
    }
}
