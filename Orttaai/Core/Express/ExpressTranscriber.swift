// ExpressTranscriber.swift
// Orttaai

import Accelerate
@preconcurrency import CoreML
import ExpressAudio
import Foundation
import os

/// What TranscriptionService needs from a loaded Express model. A protocol so
/// the service can hold one without availability annotations and tests can
/// stand in for Fluid Speech Mini without Core ML models.
protocol ExpressBackend: Actor {
    /// The cleaned transcript. Numbers are formatted by the caller, once the
    /// whole dictation's text is together.
    func transcribe(_ audioSamples: [Float]) async throws -> String
    /// The same, for a recording still in progress: the Word Boost scores
    /// prepared for it are kept for a later decode, as the speaker may go on.
    func transcribe(_ audioSamples: [Float], keepingPreparedScores: Bool) async throws -> String
    /// Installs the Word Boost vocabulary for later decodes and returns how
    /// many terms it will use: 0 when the list is empty or Word Boost's model
    /// is not loaded.
    func setWordBoost(_ terms: [WordBoostTerm]) async -> Int
    /// Scores the Word Boost chunks a recording in progress has completed,
    /// so the final decode only has to score what came after them.
    func prepareWordBoost(_ audioPrefix: [Float]) async
    /// Drops scores kept for a recording that will not be decoded.
    func discardPreparedWordBoost() async
    /// What your fixes taught about how your words sound.
    func setSoundAnchors(_ book: SoundAnchorBook) async
    /// Each heard word the sound anchors judged in the last decode.
    func soundDecisions() async -> [SoundAnchorJudge.Decision]
    /// Installs the dictation language ("en", "fr", "auto", …) for multilingual
    /// Express models (Cohere Transcribe 2.0 Nano).
    func setLanguage(_ language: String) async
    /// Warms all resident model buckets so the first dictation of any length
    /// avoids first-prediction ANE latency.
    func warmUp() async
    /// What a fix teaches: in this recording you said `term` where the
    /// dictation had `heard`.
    func learnSound(from audioSamples: [Float], heard: String, term: String, occurrence: Int) async throws -> ExpressLearnedSound?
}

/// What one fix taught: the ways your word sounded, best first, and how
/// strongly the sound backed it.
nonisolated struct ExpressLearnedSound: Sendable, Equatable {
    var sounds: [String]
    var margin: Float
}

extension ExpressBackend {
    func transcribe(_ audioSamples: [Float], keepingPreparedScores: Bool) async throws -> String {
        try await transcribe(audioSamples)
    }
    func prepareWordBoost(_ audioPrefix: [Float]) async {}
    func discardPreparedWordBoost() async {}
    func setSoundAnchors(_ book: SoundAnchorBook) async {}
    func setLanguage(_ language: String) async {}
    func warmUp() async {}
    func soundDecisions() async -> [SoundAnchorJudge.Decision] { [] }
    func learnSound(from audioSamples: [Float], heard: String, term: String, occurrence: Int) async throws -> ExpressLearnedSound? { nil }
}

/// Fluid Speech Mini through FluidAudio. Decoding is fast enough (about 40 ms
/// for a short dictation, 1.5 s for a 10-minute one on the Neural Engine)
/// that it decodes the whole recording once at the end, unless live segments
/// are on (`TranscriptionService`), which decode windows of it as it grows.
/// With Word Boost, a second small model (Parakeet CTC 110M) checks the
/// user's dictionary words against the audio and `WordBoostGuard` decides
/// which of its proposed replacements to keep. That model's scores are
/// computed in 15 s chunks as the recording grows (`prepareWordBoost`).
@available(macOS 15, *)
actor ExpressTranscriber: ExpressBackend {
    private static let sampleRate = 16_000
    /// FluidAudio rejects audio shorter than one second; silence is padded on.
    private static let minimumSampleCount = sampleRate

    private struct WordBoostModel {
        let directory: URL
        let ctcModels: CtcModels
        let spotter: CtcKeywordSpotter
        let tokenizer: CtcTokenizer
        let blankID: Int
        /// Token id to SentencePiece piece, for spelling what was heard.
        let pieces: [Int: String]
    }

    private struct WordBoostSession {
        let terms: [WordBoostTerm]
        let vocabulary: CustomVocabularyContext
        let rescorer: VocabularyRescorer
        let sizeConfig: ContextBiasingConstants.VocabSizeConfig
    }

    /// One Word Boost chunk's CTC scores and the audio they were computed on.
    private struct ScoredChunk {
        let range: Range<Int>
        let fingerprint: Int
        let logProbs: [[Float]]
        let frameDuration: Double
    }

    private enum SpeechRecognizer {
        case fluid(AsrManager)
        case cohere(CohereSpeechEngine)
    }

    private let recognizer: SpeechRecognizer
    private let wordBoostModel: WordBoostModel?
    private var wordBoost: WordBoostSession?
    private var language: String = "en"
    /// Chunks scored for the current recording, by first sample.
    private var scoredChunks: [Int: ScoredChunk] = [:]
    private var preparing: Task<Void, Never>?
    private var isTranscribing = false

    private init(recognizer: SpeechRecognizer, wordBoostModel: WordBoostModel?) {
        self.recognizer = recognizer
        self.wordBoostModel = wordBoostModel
    }

    /// Loads the packages installed by `ExpressModelStore` — either Cohere
    /// Transcribe 2.0 Nano (`Express Core`) or Fluid Speech (`Express Lite` /
    /// `Express Fluid`). Word Boost is optional: without its folder Express
    /// transcribes unboosted.
    static func load(from folder: URL, wordBoostFolder: URL?) async throws -> ExpressTranscriber {
        let recognizer: SpeechRecognizer
        if CohereSpeechEngine.isCohereFolder(folder) {
            recognizer = .cohere(try CohereSpeechEngine(modelDir: folder))
        } else {
            let models = try AsrModels.loadLocal(from: folder, version: ExpressEngine.modelVersion)
            let asr = AsrManager()
            try await asr.loadModels(models)
            recognizer = .fluid(asr)
        }

        var wordBoostModel: WordBoostModel?
        if let wordBoostFolder {
            do {
                let ctcModels = try await CtcModels.loadDirect(from: wordBoostFolder)
                wordBoostModel = WordBoostModel(
                    directory: wordBoostFolder,
                    ctcModels: ctcModels,
                    spotter: CtcKeywordSpotter(models: ctcModels, blankId: ctcModels.vocabulary.count),
                    tokenizer: try await CtcTokenizer.load(from: wordBoostFolder),
                    blankID: ctcModels.vocabulary.count,
                    pieces: Self.pieces(in: wordBoostFolder)
                )
            } catch {
                Logger.transcription.error("Word Boost model failed to load: \(error.localizedDescription, privacy: .public)")
            }
        }
        Logger.transcription.info(
            "Express model loaded from \(folder.path, privacy: .public) (Word Boost \(wordBoostModel == nil ? "off" : "ready"))"
        )
        return ExpressTranscriber(recognizer: recognizer, wordBoostModel: wordBoostModel)
    }

    func setLanguage(_ language: String) async {
        self.language = language
    }

    func warmUp() async {
        if case .cohere(let cohere) = recognizer {
            cohere.warmUp()
        }
    }

    func setWordBoost(_ terms: [WordBoostTerm]) async -> Int {
        guard let model = wordBoostModel, !terms.isEmpty else {
            wordBoost = nil
            return 0
        }
        // Usage-count tie flips reorder terms for Polish hints; Word Boost is
        // order-independent, so canonicalize before checking for changes.
        let canonicalTerms = terms.map {
            WordBoostTerm(
                text: $0.text,
                aliases: $0.aliases.sorted { ($0.lowercased(), $0) < ($1.lowercased(), $1) }
            )
        }.sorted { ($0.text.lowercased(), $0.text) < ($1.text.lowercased(), $1.text) }
        if let wordBoost, wordBoost.terms == canonicalTerms {
            return wordBoost.vocabulary.terms.count
        }
        let vocabularyTerms = canonicalTerms.compactMap { term -> CustomVocabularyTerm? in
            let tokenIDs = model.tokenizer.encode(term.text)
            guard !tokenIDs.isEmpty else { return nil }
            return CustomVocabularyTerm(
                text: term.text,
                aliases: term.aliases.isEmpty ? nil : term.aliases,
                ctcTokenIds: tokenIDs
            )
        }
        guard !vocabularyTerms.isEmpty else {
            wordBoost = nil
            return 0
        }
        let vocabulary = CustomVocabularyContext(terms: vocabularyTerms)
        do {
            let rescorer = try await VocabularyRescorer.create(
                spotter: model.spotter,
                vocabulary: vocabulary,
                config: VocabularyBoostingSession.itnDefaultConfig,
                ctcModelDirectory: model.directory
            )
            wordBoost = WordBoostSession(
                terms: canonicalTerms,
                vocabulary: vocabulary,
                rescorer: rescorer,
                sizeConfig: ContextBiasingConstants.rescorerConfig(forVocabSize: vocabularyTerms.count)
            )
            return vocabularyTerms.count
        } catch {
            Logger.transcription.error("Word Boost vocabulary failed: \(error.localizedDescription, privacy: .public)")
            wordBoost = nil
            return 0
        }
    }

    func prepareWordBoost(_ audioPrefix: [Float]) async {
        guard let session = wordBoost, let model = wordBoostModel, preparing == nil, !isTranscribing else { return }
        let task = Task {
            for range in WordBoostChunks.completeChunks(inPrefixOf: audioPrefix.count) {
                guard !Task.isCancelled else { return }
                // Growing prefix of the active recording: skip chunks already
                // scored so long dictations don't re-hash all prior chunks.
                if let cached = self.scoredChunks[range.lowerBound], cached.range == range {
                    continue
                }
                _ = try? await self.scoredChunk(range, of: audioPrefix, model: model, session: session)
            }
        }
        preparing = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        preparing = nil
    }

    func discardPreparedWordBoost() async {
        preparing?.cancel()
        await preparing?.value
        scoredChunks = [:]
    }

    func transcribe(_ audioSamples: [Float]) async throws -> String {
        try await transcribe(audioSamples, keepingPreparedScores: false)
    }

    func transcribe(_ audioSamples: [Float], keepingPreparedScores: Bool) async throws -> String {
        isTranscribing = true
        defer {
            isTranscribing = false
            // A finished recording's scores are used once.
            if !keepingPreparedScores { scoredChunks = [:] }
        }
        await preparing?.value
        try Task.checkCancellation()

        var samples = ExpressAudioConditioner.liftingQuietTail(audioSamples)
        if samples.count < Self.minimumSampleCount {
            samples.append(contentsOf: [Float](repeating: 0, count: Self.minimumSampleCount - samples.count))
        }
        let wantsWordBoost = wordBoost != nil && wordBoostModel != nil
        // For short Cohere dictations without prepared chunks, overlap Parakeet
        // CTC 110M scoring with Cohere decoding so Word Boost adds ~2 ms instead of ~11 ms.
        var precomputedScores: (logProbs: [[Float]], frameDuration: Double)?
        let recognized: (text: String, tokenTimings: [TokenTiming])
        if case .cohere(let cohere) = recognizer,
           wantsWordBoost,
           let model = wordBoostModel,
           scoredChunks.isEmpty,
           samples.count <= WordBoostChunks.chunkSampleCount {
            let chunkRange = 0..<samples.count
            let chunkSamples = samples
            let ctcModels = model.ctcModels
            let blankID = model.blankID
            let activeLanguage = language
            async let ctcTask: (logProbs: [[Float]], frameDuration: Double)? = try? await FastCtcLogProbs.compute(
                for: chunkSamples[chunkRange],
                models: ctcModels,
                blankID: blankID
            )
            recognized = try cohere.transcribe(samples, language: activeLanguage, cleanMode: true, alignWords: true)
            precomputedScores = await ctcTask
        } else {
            recognized = try await recognizeSpeech(samples, alignWords: wantsWordBoost)
        }
        try Task.checkCancellation()
        var text = recognized.text
        lastSoundDecisions = []
        if let wordBoost, let model = wordBoostModel, !recognized.tokenTimings.isEmpty {
            text = await boosted(
                text,
                timings: recognized.tokenTimings,
                samples: samples,
                session: wordBoost,
                model: model,
                precomputedScores: precomputedScores
            )
        }
        try Task.checkCancellation()
        return Self.cleanedText(text)
    }

    private func recognizeSpeech(_ samples: [Float], alignWords: Bool) async throws -> (text: String, tokenTimings: [TokenTiming]) {
        switch recognizer {
        case .fluid(let asr):
            var decoderState = TdtDecoderState.make()
            let result = try await asr.transcribe(samples, decoderState: &decoderState)
            return (result.text, result.tokenTimings ?? [])
        case .cohere(let cohere):
            return try cohere.transcribe(samples, language: language, cleanMode: true, alignWords: alignWords)
        }
    }

    /// Applies the replacements FluidAudio's own rescorer would apply, minus
    /// the ones `WordBoostGuard` rejects. Boosting must never break a
    /// dictation: any failure returns the unboosted text.
    private func boosted(
        _ text: String,
        timings: [TokenTiming],
        samples: [Float],
        session: WordBoostSession,
        model: WordBoostModel,
        precomputedScores: (logProbs: [[Float]], frameDuration: Double)? = nil
    ) async -> String {
        do {
            let scores: (logProbs: [[Float]], frameDuration: Double)
            if let precomputedScores {
                scores = precomputedScores
            } else {
                scores = try await wordBoostScores(for: samples, model: model, session: session)
            }
            guard !scores.logProbs.isEmpty else { return text }
            let evidence = session.rescorer.ctcTokenEvaluateCandidates(
                transcript: text,
                tokenTimings: timings,
                logProbs: scores.logProbs,
                frameDuration: scores.frameDuration,
                cbw: session.sizeConfig.cbw,
                marginSeconds: 0.5,
                minSimilarity: max(session.sizeConfig.minSimilarity, session.vocabulary.minSimilarity)
            )
            var replacements = evidence.candidates.compactMap { candidate -> (Range<Int>, String)? in
                guard candidate.legacyOutcome == .applied,
                      let range = candidate.baseTextUTF8Range,
                      let vocabularyScore = candidate.rawVocabularyCTCScore,
                      let originalScore = candidate.rawOriginalCTCScore,
                      // A heard phrase your fixes or dictionary handed to the
                      // sound check is decided by the sound; other mishearings
                      // of the same term stay eligible for Word Boost.
                      !soundAnchors.decidesBySound(heard: candidate.basePhrase, term: candidate.canonicalTerm) else { return nil }
                let margin = vocabularyScore - originalScore
                let accepted = WordBoostGuard.accepts(.init(
                    heard: candidate.basePhrase,
                    term: candidate.canonicalTerm,
                    acousticMargin: margin
                ))
                // Every proposal, kept or not, so a wrong swap can be traced
                // to its numbers. What was said stays private in the log.
                let similarity = WordBoostGuard.spellingSimilarity(
                    WordBoostGuard.words(in: candidate.basePhrase).joined(),
                    WordBoostGuard.words(in: candidate.canonicalTerm).joined()
                )
                Logger.transcription.info(
                    "Word Boost \(accepted ? "applied" : "rejected", privacy: .public): \(candidate.basePhrase, privacy: .private) -> \(candidate.canonicalTerm, privacy: .public) [margin \(margin, format: .fixed(precision: 2), privacy: .public), spelling \(similarity, format: .fixed(precision: 2), privacy: .public)]"
                )
                return accepted ? (range, candidate.canonicalTerm) : nil
            }
            Logger.transcription.info("Word Boost: \(replacements.count, privacy: .public) of \(evidence.candidates.count, privacy: .public) proposals applied")
            if !soundAnchors.isEmpty {
                let anchored = await soundAnchorReplacements(text, timings: timings, samples: samples, scores: scores, model: model)
                replacements.removeAll { kept in anchored.contains { $0.0.overlaps(kept.0) } }
                replacements += anchored
            }
            return Self.applying(replacements, to: evidence.baseText)
        } catch {
            Logger.transcription.error("Word Boost skipped: \(error.localizedDescription, privacy: .public)")
            return text
        }
    }

    /// The CTC scores for the whole recording, reusing chunks scored while it
    /// was being recorded.
    private func wordBoostScores(
        for samples: [Float],
        model: WordBoostModel,
        session: WordBoostSession
    ) async throws -> (logProbs: [[Float]], frameDuration: Double) {
        var chunks: [ScoredChunk] = []
        for range in WordBoostChunks.chunks(forSampleCount: samples.count) {
            chunks.append(try await scoredChunk(range, of: samples, model: model, session: session))
        }
        guard let frameDuration = chunks.first?.frameDuration else { return ([], 0) }
        return (WordBoostChunks.stitch(chunks.map(\.logProbs), frameDuration: frameDuration), frameDuration)
    }

    private func scoredChunk(
        _ range: Range<Int>,
        of samples: [Float],
        model: WordBoostModel,
        session: WordBoostSession
    ) async throws -> ScoredChunk {
        let fingerprint = WordBoostChunks.fingerprint(samples[range])
        if let cached = scoredChunks[range.lowerBound], cached.range == range, cached.fingerprint == fingerprint {
            return cached
        }
        let scored = try await FastCtcLogProbs.compute(
            for: samples[range],
            models: model.ctcModels,
            blankID: model.blankID
        )
        let chunk = ScoredChunk(range: range, fingerprint: fingerprint, logProbs: scored.logProbs, frameDuration: scored.frameDuration)
        scoredChunks[range.lowerBound] = chunk
        return chunk
    }

    // MARK: Sound anchors

    /// What your fixes taught about how your words sound (SoundAnchors):
    /// "email" written as Eimailar only where the sound says Eimailar.
    private var soundAnchors = SoundAnchorBook()
    /// Each heard word the anchors judged in the last decode.
    private var lastSoundDecisions: [SoundAnchorJudge.Decision] = []

    // `async`, as the protocol's do-nothing defaults are: from async code
    // Swift prefers an async overload, and a plain method here lost to them.
    func setSoundAnchors(_ book: SoundAnchorBook) async {
        soundAnchors = book
    }

    func soundDecisions() async -> [SoundAnchorJudge.Decision] {
        lastSoundDecisions
    }

    /// For the own-voice eval: anchors set, Word Boost model and session.
    func soundState() -> (anchors: Int, model: Bool, session: Bool) {
        (soundAnchors.anchors.count, wordBoostModel != nil, wordBoost != nil)
    }

    private func soundAnchorReplacements(
        _ text: String,
        timings: [TokenTiming],
        samples: [Float],
        scores: (logProbs: [[Float]], frameDuration: Double),
        model: WordBoostModel
    ) async -> [(Range<Int>, String)] {
        let words = SoundWord.words(fromTokens: timings.map { ($0.token, $0.startTime, $0.endTime) })
        var (replacements, decisions) = SoundAnchorJudge.judge(soundAnchors, text: text, words: words) { range, heard, sound in
            guard let window = SoundContrast.window(for: range, in: words, frameDuration: scores.frameDuration, frameCount: scores.logProbs.count) else { return nil }
            return SoundContrast.margin(scores.logProbs, window: window, heard: heard, term: sound, blank: model.blankID) { model.tokenizer.encode($0) }
        }
        // Where the sound check kept a lost-ending word, listen again slowed
        // down: a fast Eimailar whose ending was swallowed is often heard then.
        // Non-ending pairs (e.g. cloud -> claude) skip slow-listen, and checks
        // are capped + cached per window so repeated words stay fast.
        let spellings = SoundAnchorJudge.soundSpellings(soundAnchors)
        let ranges = SoundAnchorJudge.utf8Ranges(of: words, in: text)
        var slowCache: [Range<Int>: [[String]]] = [:]
        var slowChecks = 0
        for index in decisions.indices where !decisions[index].applied {
            guard !Task.isCancelled, slowChecks < SoundAnchorJudge.maxSlowListenChecksPerDecode else { break }
            guard let range = decisions[index].wordRange, range.count == 1, let utf8 = ranges[range.lowerBound],
                  SoundAnchorJudge.looksLikeLostEnding(decisions[index].term, of: decisions[index].heard),
                  !replacements.contains(where: { $0.0.overlaps(utf8) }) else { continue }
            slowChecks += 1
            guard await heardWhenSlowed(range, words: words, samples: samples, heard: decisions[index].heard,
                                        term: decisions[index].term, spellings: spellings, cache: &slowCache) else { continue }
            replacements.append((utf8, decisions[index].term))
            decisions[index].applied = true
            decisions[index].margin = SoundAnchorJudge.slowListenMargin
        }
        guard !Task.isCancelled else { return replacements }
        lastSoundDecisions = decisions
        // Scores only, never what was said.
        let scoresText = decisions.map { String(format: "%@%.1f", $0.applied ? "+" : "kept ", $0.margin) }.joined(separator: ", ")
        Logger.transcription.info("Sound anchors: \(decisions.filter(\.applied).count, privacy: .public) of \(decisions.count, privacy: .public) heard words written your way (\(scoresText, privacy: .public))")
        return replacements
    }

    /// The heard word and two words either side, slowed with the pitch kept
    /// and transcribed again: whether your word was heard at `range`.
    private func heardWhenSlowed(
        _ range: Range<Int>,
        words: [SoundWord],
        samples: [Float],
        heard: String,
        term: String,
        spellings: [String: String],
        cache: inout [Range<Int>: [[String]]]
    ) async -> Bool {
        let lower = max(0, range.lowerBound - 2), upper = min(words.count - 1, range.upperBound + 1)
        let windowRange = lower..<(upper + 1)
        let windowWords = Array(words[windowRange])
        let localRange = (range.lowerBound - lower)..<(range.upperBound - lower)

        if let cachedRates = cache[windowRange] {
            return cachedRates.contains { slowedWords in
                SoundAnchorJudge.slowListenHeard(
                    slowedWords, at: localRange, in: windowWords, heard: heard, term: term, spellings: spellings
                )
            }
        }

        let start = max(0, Int((words[lower].start - 0.3) * Double(Self.sampleRate)))
        let end = min(samples.count, Int((words[upper].end + 0.3) * Double(Self.sampleRate)))
        guard start < end else { return false }
        let window = Array(samples[start..<end])
        var transcribedByRate: [[String]] = []
        for rate in SoundAnchorJudge.slowListenRates {
            guard !Task.isCancelled else { return false }
            guard var slowed = SlowListen.stretched(window, rate: rate) else { return false }
            if slowed.count < Self.minimumSampleCount { slowed += [Float](repeating: 0, count: Self.minimumSampleCount - slowed.count) }
            guard let recognized = try? await recognizeSpeech(slowed, alignWords: false) else { return false }
            let slowedWords = SoundContrast.key(recognized.text)
            transcribedByRate.append(slowedWords)
            if SoundAnchorJudge.slowListenHeard(
                slowedWords, at: localRange, in: windowWords, heard: heard, term: term, spellings: spellings
            ) {
                cache[windowRange] = transcribedByRate
                return true
            }
        }
        cache[windowRange] = transcribedByRate
        return false
    }

    /// Learns from a fix: in this recording you said `term` where the
    /// dictation had `heard` (its `occurrence`-th time, from 0). Nil without
    /// Word Boost's model or when the heard words aren't found.
    func learnSound(from audioSamples: [Float], heard: String, term: String, occurrence: Int) async throws -> ExpressLearnedSound? {
        guard let model = wordBoostModel, let session = wordBoost else { return nil }
        var samples = ExpressAudioConditioner.liftingQuietTail(audioSamples)
        if samples.count < Self.minimumSampleCount {
            samples += [Float](repeating: 0, count: Self.minimumSampleCount - samples.count)
        }
        let recognized = try await recognizeSpeech(samples, alignWords: true)
        let words = SoundWord.words(fromTokens: recognized.tokenTimings.map { ($0.token, $0.startTime, $0.endTime) })
        let found = SoundContrast.occurrences(of: heard, in: words)
        guard !found.isEmpty else { return nil }
        let range = found[min(max(0, occurrence), found.count - 1)]
        var chunks: [[[Float]]] = []
        var frameDuration: Double?
        for chunk in WordBoostChunks.chunks(forSampleCount: samples.count) {
            let scored = try await FastCtcLogProbs.compute(
                for: samples[chunk],
                models: model.ctcModels,
                blankID: model.blankID
            )
            chunks.append(scored.logProbs)
            if frameDuration == nil { frameDuration = scored.frameDuration }
        }
        guard let frameDuration else { return nil }
        let logProbs = WordBoostChunks.stitch(chunks, frameDuration: frameDuration)
        var options = SoundAnchorJudge.soundOptions(heard: heard, term: term)
        if let spelled = Self.spelling(of: range, in: words, logProbs: logProbs, model: model),
           SoundAnchorJudge.isPlausibleSound(spelled, heard: heard, term: term) { options.append(spelled) }
        let heardText = words[range].map(\.text).joined(separator: " ")
        guard let window = SoundContrast.window(for: range, in: words, frameDuration: frameDuration, frameCount: logProbs.count) else { return nil }
        var scored: [(String, Float)] = []
        for option in Set(options.map { $0.lowercased() }) {
            if let margin = SoundContrast.margin(logProbs, window: window, heard: heardText, term: option, blank: model.blankID, encode: { model.tokenizer.encode($0) }) {
                scored.append((option, margin))
            }
        }
        scored.sort { $0.1 > $1.1 }
        guard let best = scored.first else { return nil }
        // Keep the top sound and close runners-up; drop options that scored
        // much worse so bogus spellings don't ride along.
        let keptSounds = scored
            .filter { $0.1 >= best.1 - 2.0 }
            .prefix(SoundAnchorJudge.soundsLearnedPerFix)
            .map(\.0)
        return ExpressLearnedSound(sounds: keptSounds, margin: best.1)
    }

    /// The CTC model's own best path through the recording, lined up with
    /// the speech model's words: how `range` sounded, spelled its way.
    private static func spelling(of range: Range<Int>, in words: [SoundWord], logProbs: [[Float]], model: WordBoostModel) -> String? {
        var pieces: [Int] = []
        var previous = -1
        for row in logProbs {
            guard let best = row.indices.max(by: { row[$0] < row[$1] }) else { continue }
            if best != previous, best != model.blankID { pieces.append(best) }
            previous = best
        }
        let text = pieces.compactMap { model.pieces[$0] }.joined().replacingOccurrences(of: "▁", with: " ").lowercased()
        return SoundContrast.spelling(of: range, in: words, spelled: text.split(separator: " ").map(String.init))
    }

    private static func pieces(in folder: URL) -> [Int: String] {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("vocab.json")),
              let table = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        var pieces: [Int: String] = [:]
        for (key, piece) in table { if let id = Int(key) { pieces[id] = piece } }
        return pieces
    }

    /// Replaces UTF-8 byte ranges of `text` with terms, keeping punctuation
    /// that was attached to the heard phrase ("release." keeps its period).
    nonisolated static func applying(_ replacements: [(Range<Int>, String)], to text: String) -> String {
        var result = text
        let utf8Count = text.utf8.count
        for (range, term) in replacements.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            guard range.lowerBound >= 0, range.upperBound <= utf8Count,
                  let lower = result.utf8.index(result.startIndex, offsetBy: range.lowerBound, limitedBy: result.endIndex),
                  let upper = result.utf8.index(result.startIndex, offsetBy: range.upperBound, limitedBy: result.endIndex),
                  lower <= upper else { continue }
            let heard = result[lower..<upper]
            let leading = heard.prefix { !($0.isLetter || $0.isNumber) }
            let trailing = String(heard.reversed().prefix { !($0.isLetter || $0.isNumber) }.reversed())
            result.replaceSubrange(lower..<upper, with: leading + term + trailing)
        }
        return result
    }

    /// Mini occasionally emits `<unk>` where an apostrophe belongs ("I<unk>ll",
    /// once in 50 real recordings). Between letters it becomes an apostrophe;
    /// anywhere else it is dropped.
    nonisolated static func cleanedText(_ text: String) -> String {
        text
            .replacingOccurrences(of: #"(?<=\p{L})<unk>(?=\p{L})"#, with: "'", options: .regularExpression)
            .replacingOccurrences(of: "<unk>", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Direct Core ML + Accelerate CTC log-probability extraction for Word Boost.
///
/// FluidAudio's `CtcKeywordSpotter.spotKeywordsWithLogProbs` writes 240,000
/// samples one `NSNumber` at a time (~26 ms), reads every `[T, V]` logit via
/// `[NSNumber]` index arrays (~58 ms), and then runs a per-term keyword search
/// whose detections Orttaai discards. Calling the public `melSpectrogram` and
/// `encoder` models directly with raw buffer transfers (`vImage` / `vDSP` /
/// `vForce`) drops chunk scoring from ~108 ms to ~10–12 ms on Apple Silicon
/// while producing log-probabilities identical to FluidAudio within ~4e-6 nats.
@available(macOS 15, *)
nonisolated enum FastCtcLogProbs {
    private static let sampleRate = 16_000

    static func compute(
        for audioSamples: ArraySlice<Float>,
        models: CtcModels,
        blankID: Int,
        temperature: Float = ContextBiasingConstants.ctcTemperature,
        blankBias: Float = ContextBiasingConstants.blankBias
    ) async throws -> (logProbs: [[Float]], frameDuration: Double) {
        guard !audioSamples.isEmpty else { return ([], 0) }
        let maxSamples = WordBoostChunks.chunkSampleCount
        let audioDesc = models.melSpectrogram.modelDescription.inputDescriptionsByName["audio"]
        let expectedRank = audioDesc?.multiArrayConstraint?.shape.count ?? 1
        let dataType: MLMultiArrayDataType =
            audioDesc?.multiArrayConstraint?.dataType == .float16 ? .float16 : .float32

        let (audioInput, clampedCount) = try makePaddedAudioArray(
            audioSamples,
            maxSamples: maxSamples,
            rank: expectedRank,
            dataType: dataType
        )
        let lengthArray = try MLMultiArray(shape: [1], dataType: .int32)
        lengthArray.withUnsafeMutableBytes { ptr, _ in
            ptr.bindMemory(to: Int32.self)[0] = Int32(clampedCount)
        }

        let melInput = try MLDictionaryFeatureProvider(dictionary: [
            "audio": MLFeatureValue(multiArray: audioInput),
            "audio_length": MLFeatureValue(multiArray: lengthArray),
        ])
        let options = AsrModels.optimizedPredictionOptions()
        let melOutput = try await models.melSpectrogram.prediction(from: melInput, options: options)

        guard let melFeatures = melOutput.featureValue(for: "melspectrogram_features")?.multiArrayValue else {
            throw ASRError.processingFailed("Missing melspectrogram_features from CTC MelSpectrogram model")
        }
        var melLengthValue =
            melOutput.featureValue(for: "mel_length")?.multiArrayValue?[0].intValue
            ?? melFeatures.shape.last?.intValue
        if melFeatures.shape.count == 4 {
            melLengthValue = melFeatures.shape[2].intValue
        }
        guard let melLengthValue, melLengthValue > 0 else {
            throw ASRError.processingFailed("Invalid mel_length for CTC encoder input")
        }

        let melLengthArray = try MLMultiArray(shape: [1], dataType: .int32)
        melLengthArray.withUnsafeMutableBytes { ptr, _ in
            ptr.bindMemory(to: Int32.self)[0] = Int32(melLengthValue)
        }
        var encoderDict: [String: MLFeatureValue] = [
            "melspectrogram_features": MLFeatureValue(multiArray: melFeatures),
            "mel_length": MLFeatureValue(multiArray: melLengthArray),
        ]
        if let input1 = try? MLMultiArray(shape: [1, 1, 1, 1], dataType: .float16) {
            input1[0] = 1
            encoderDict["input_1"] = MLFeatureValue(multiArray: input1)
        }

        let encoderInput = try MLDictionaryFeatureProvider(dictionary: encoderDict)
        let encoderOutput = try await models.encoder.prediction(from: encoderInput, options: options)

        guard let ctcRaw =
            encoderOutput.featureValue(for: "ctc_head_raw_output")?.multiArrayValue
            ?? encoderOutput.featureValue(for: "ctc_head_output")?.multiArrayValue
        else {
            throw ASRError.processingFailed("Missing CTC head output from encoder model")
        }

        let logProbs = try extractLogProbs(
            from: ctcRaw,
            clampedSamples: clampedCount,
            maxModelSamples: maxSamples,
            blankID: blankID,
            temperature: temperature,
            blankBias: blankBias
        )
        let frameDuration = logProbs.isEmpty
            ? 0
            : Double(clampedCount) / Double(logProbs.count) / Double(sampleRate)
        return (logProbs, frameDuration)
    }

    static func makePaddedAudioArray(
        _ audioSamples: ArraySlice<Float>,
        maxSamples: Int,
        rank: Int,
        dataType: MLMultiArrayDataType
    ) throws -> (MLMultiArray, Int) {
        let clampedCount = min(audioSamples.count, maxSamples)
        let shape: [NSNumber] = rank == 2
            ? [1, NSNumber(value: maxSamples)]
            : [NSNumber(value: maxSamples)]
        let array = try MLMultiArray(shape: shape, dataType: dataType)
        let lastStride = array.strides.last?.intValue ?? 1

        if lastStride == 1 && (dataType == .float16 || dataType == .float32) {
            let elemSize = dataType == .float16 ? MemoryLayout<UInt16>.stride : MemoryLayout<Float>.stride
            array.withUnsafeMutableBytes { dstRaw, _ in
                guard let dstBase = dstRaw.baseAddress else { return }
                memset(dstBase, 0, maxSamples * elemSize)
                if clampedCount > 0 {
                    audioSamples.withUnsafeBufferPointer { srcBuf in
                        guard let srcBase = srcBuf.baseAddress else { return }
                        if dataType == .float32 {
                            memcpy(dstBase, srcBase, clampedCount * MemoryLayout<Float>.stride)
                        } else {
                            var src = vImage_Buffer(
                                data: UnsafeMutableRawPointer(mutating: srcBase),
                                height: 1,
                                width: vImagePixelCount(clampedCount),
                                rowBytes: clampedCount * MemoryLayout<Float>.stride
                            )
                            var dst = vImage_Buffer(
                                data: dstBase,
                                height: 1,
                                width: vImagePixelCount(clampedCount),
                                rowBytes: clampedCount * MemoryLayout<UInt16>.stride
                            )
                            vImageConvert_PlanarFtoPlanar16F(&src, &dst, vImage_Flags(kvImageNoFlags))
                        }
                    }
                }
            }
        } else {
            for i in 0..<maxSamples {
                array[i] = i < clampedCount ? NSNumber(value: audioSamples[audioSamples.startIndex + i]) : 0
            }
        }
        return (array, clampedCount)
    }

    /// Reads only the valid (non-padded) frames from `ctcRaw` via direct memory
    /// access + `vImage`/`vDSP`/`vForce`, returning `[clampedFrames][vocabSize]`
    /// log-probabilities identical to FluidAudio's `makeLogProbs` + `trimLogProbs`.
    static func extractLogProbs(
        from ctcOutput: MLMultiArray,
        clampedSamples: Int,
        maxModelSamples: Int,
        blankID: Int,
        temperature: Float = 1.0,
        blankBias: Float = 0.0
    ) throws -> [[Float]] {
        let rank = ctcOutput.shape.count
        guard rank == 3 || rank == 4 else {
            throw ASRError.processingFailed("Unexpected CTC output rank: \(ctcOutput.shape)")
        }

        let totalFrames: Int
        let vocabSize: Int
        let tStride: Int
        let vStride: Int
        if rank == 3 {
            // [1, timeSteps, vocabSize]
            totalFrames = ctcOutput.shape[1].intValue
            vocabSize = ctcOutput.shape[2].intValue
            tStride = ctcOutput.strides[1].intValue
            vStride = ctcOutput.strides[2].intValue
        } else {
            // [1, vocabSize, 1, timeSteps]
            vocabSize = ctcOutput.shape[1].intValue
            totalFrames = ctcOutput.shape[3].intValue
            vStride = ctcOutput.strides[1].intValue
            tStride = ctcOutput.strides[3].intValue
        }
        guard totalFrames > 0, vocabSize > 0 else { return [] }

        let clampedFrames: Int
        if clampedSamples >= maxModelSamples {
            clampedFrames = totalFrames
        } else {
            let samplesPerFrame = Double(maxModelSamples) / Double(totalFrames)
            let validFrames = Int(ceil(Double(clampedSamples) / samplesPerFrame))
            clampedFrames = max(1, min(validFrames, totalFrames))
        }

        // Convert the valid slice into a contiguous [clampedFrames, vocabSize] Float32 buffer.
        // Use `withUnsafeBytes` so IOSurface-backed ANE MLMultiArray outputs are
        // locked and synchronized before reading.
        var flat = [Float](repeating: 0, count: clampedFrames * vocabSize)
        let dataType = ctcOutput.dataType

        if vStride == 1 && (dataType == .float16 || dataType == .float32) {
            ctcOutput.withUnsafeBytes { rawBuf in
                guard let rawBase = rawBuf.baseAddress else { return }
                flat.withUnsafeMutableBufferPointer { dstBuf in
                    guard let dstBase = dstBuf.baseAddress else { return }
                    if dataType == .float16 {
                        var src = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: rawBase),
                            height: vImagePixelCount(clampedFrames),
                            width: vImagePixelCount(vocabSize),
                            rowBytes: tStride * MemoryLayout<UInt16>.stride
                        )
                        var dst = vImage_Buffer(
                            data: dstBase,
                            height: vImagePixelCount(clampedFrames),
                            width: vImagePixelCount(vocabSize),
                            rowBytes: vocabSize * MemoryLayout<Float>.stride
                        )
                        vImageConvert_Planar16FtoPlanarF(&src, &dst, vImage_Flags(kvImageNoFlags))
                    } else {
                        let srcFloat = rawBase.assumingMemoryBound(to: Float.self)
                        if tStride == vocabSize {
                            memcpy(dstBase, srcFloat, clampedFrames * vocabSize * MemoryLayout<Float>.stride)
                        } else {
                            for t in 0..<clampedFrames {
                                memcpy(
                                    dstBase + t * vocabSize,
                                    srcFloat + t * tStride,
                                    vocabSize * MemoryLayout<Float>.stride
                                )
                            }
                        }
                    }
                }
            }
        } else if tStride == 1 && (dataType == .float16 || dataType == .float32) {
            // [1, vocabSize, 1, timeSteps] -> convert [vocabSize, clampedFrames] then transpose.
            var transposed = [Float](repeating: 0, count: vocabSize * clampedFrames)
            ctcOutput.withUnsafeBytes { rawBuf in
                guard let rawBase = rawBuf.baseAddress else { return }
                transposed.withUnsafeMutableBufferPointer { tmpBuf in
                    guard let tmpBase = tmpBuf.baseAddress else { return }
                    if dataType == .float16 {
                        var src = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: rawBase),
                            height: vImagePixelCount(vocabSize),
                            width: vImagePixelCount(clampedFrames),
                            rowBytes: vStride * MemoryLayout<UInt16>.stride
                        )
                        var dst = vImage_Buffer(
                            data: tmpBase,
                            height: vImagePixelCount(vocabSize),
                            width: vImagePixelCount(clampedFrames),
                            rowBytes: clampedFrames * MemoryLayout<Float>.stride
                        )
                        vImageConvert_Planar16FtoPlanarF(&src, &dst, vImage_Flags(kvImageNoFlags))
                    } else {
                        let srcFloat = rawBase.assumingMemoryBound(to: Float.self)
                        for v in 0..<vocabSize {
                            memcpy(
                                tmpBase + v * clampedFrames,
                                srcFloat + v * vStride,
                                clampedFrames * MemoryLayout<Float>.stride
                            )
                        }
                    }
                }
            }
            vDSP_mtrans(transposed, 1, &flat, 1, vDSP_Length(clampedFrames), vDSP_Length(vocabSize))
        } else if dataType == .float16 {
            // General strided Float16 fallback: gather UInt16 bits and convert in bulk
            // via vImage so this builds identically on both arm64 and x86_64 macOS.
            let totalCount = flat.count
            var gathered = [UInt16](repeating: 0, count: totalCount)
            ctcOutput.withUnsafeBytes { rawBuf in
                guard let rawBase = rawBuf.baseAddress else { return }
                let src16 = rawBase.assumingMemoryBound(to: UInt16.self)
                for t in 0..<clampedFrames {
                    let rowOffset = t * vocabSize
                    for v in 0..<vocabSize {
                        gathered[rowOffset + v] = src16[t * tStride + v * vStride]
                    }
                }
            }
            gathered.withUnsafeMutableBytes { srcBytes in
                flat.withUnsafeMutableBytes { dstBytes in
                    guard let srcBase = srcBytes.baseAddress, let dstBase = dstBytes.baseAddress else { return }
                    var src = vImage_Buffer(
                        data: srcBase,
                        height: 1,
                        width: vImagePixelCount(totalCount),
                        rowBytes: totalCount * MemoryLayout<UInt16>.stride
                    )
                    var dst = vImage_Buffer(
                        data: dstBase,
                        height: 1,
                        width: vImagePixelCount(totalCount),
                        rowBytes: totalCount * MemoryLayout<Float>.stride
                    )
                    vImageConvert_Planar16FtoPlanarF(&src, &dst, vImage_Flags(kvImageNoFlags))
                }
            }
        } else if dataType == .float32 {
            ctcOutput.withUnsafeBytes { rawBuf in
                guard let rawBase = rawBuf.baseAddress else { return }
                let srcFloat = rawBase.assumingMemoryBound(to: Float.self)
                for t in 0..<clampedFrames {
                    let rowOffset = t * vocabSize
                    for v in 0..<vocabSize {
                        flat[rowOffset + v] = srcFloat[t * tStride + v * vStride]
                    }
                }
            }
        } else {
            // General strided fallback for other MLMultiArray types.
            for t in 0..<clampedFrames {
                let rowOffset = t * vocabSize
                for v in 0..<vocabSize {
                    let key: [NSNumber] = rank == 3
                        ? [0, NSNumber(value: t), NSNumber(value: v)]
                        : [0, NSNumber(value: v), 0, NSNumber(value: t)]
                    flat[rowOffset + v] = ctcOutput[key].floatValue
                }
            }
        }

        // Vectorized per-frame log-softmax.
        var logProbs: [[Float]] = []
        logProbs.reserveCapacity(clampedFrames)
        var scaled = [Float](repeating: 0, count: vocabSize)
        var shifted = [Float](repeating: 0, count: vocabSize)
        var expBuf = [Float](repeating: 0, count: vocabSize)
        var n32 = Int32(vocabSize)
        let nLen = vDSP_Length(vocabSize)

        flat.withUnsafeBufferPointer { flatBuf in
            guard let flatBase = flatBuf.baseAddress else { return }
            for t in 0..<clampedFrames {
                let rowPtr = flatBase + t * vocabSize
                var maxLogit: Float = 0
                if temperature != 1.0 {
                    var invTemp = 1.0 / temperature
                    vDSP_vsmul(rowPtr, 1, &invTemp, &scaled, 1, nLen)
                    vDSP_maxv(scaled, 1, &maxLogit, nLen)
                    var negMax = -maxLogit
                    vDSP_vsadd(scaled, 1, &negMax, &shifted, 1, nLen)
                } else {
                    vDSP_maxv(rowPtr, 1, &maxLogit, nLen)
                    var negMax = -maxLogit
                    vDSP_vsadd(rowPtr, 1, &negMax, &shifted, 1, nLen)
                }

                vvexpf(&expBuf, &shifted, &n32)
                var sumExp: Float = 0
                vDSP_sve(expBuf, 1, &sumExp, nLen)
                var negLogSumExp = -logf(sumExp)

                var outRow = [Float](repeating: 0, count: vocabSize)
                vDSP_vsadd(shifted, 1, &negLogSumExp, &outRow, 1, nLen)
                if blankBias != 0.0 && blankID < vocabSize {
                    outRow[blankID] -= blankBias
                }
                logProbs.append(outRow)
            }
        }
        return logProbs
    }
}
