// CoachPractice.swift
// Orttaai
//
// A practice rep from start to reveal: what to do, recording or typing it,
// scoring it on the track's checks (counted, and judged by the local model
// one question at a time), the coach's note, and saving the numbers.

import Accelerate
import AVFoundation
import CoachCore
import Combine
import Foundation
import os

/// A rep, ready to do.
struct CoachRepPlan: Identifiable, Equatable {
    let id = UUID()
    var skill: CoachSkill
    var kind: CoachRepKind
    var spoken: Bool
    /// What to do, in a sentence.
    var instruction: String
    /// For a redo: the dictation to say again.
    var source: CoachQuote?
    var persona: CoachPersona
}

/// One counted figure on the reveal, beside your usual.
nonisolated struct CoachRepFigure: Equatable, Identifiable {
    var label: String
    var value: String
    var usual: String?
    /// True when the rep did better than usual, false worse, nil level.
    var better: Bool?

    var id: String { label }
}

struct CoachRepResult: Equatable {
    var plan: CoachRepPlan
    /// What the attempt said, after Polish. Shown, never stored.
    var text: String
    var measures: DictationMeasures
    var checks: [CheckResult]
    var score: Double?
    var usual: Double?
    var skillMet: Bool?
    var note: String
    /// The model that judged, nil when only counted checks ran.
    var judgeModel: String?
    var figures: [CoachRepFigure]
    var durationMs: Int
    /// Optional 5/5 spoken rewrite of what the speaker just said.
    var tighterVersion: String? = nil
}

/// Progress on one skill, from its reps.
nonisolated struct CoachSkillProgress: Sendable, Equatable {
    var reps: Int
    /// Reps at 4 or more with the skill's own check met.
    var strongReps: Int
    var lastAt: Date?
    /// The average of the last five scores.
    var usual: Double?

    var mastered: Bool { strongReps >= CoachScore.repsToMaster }

    func reviewDue(now: Date) -> Bool {
        guard mastered, let lastAt else { return false }
        return now.timeIntervalSince(lastAt) > 7 * 86_400
    }

    static func make(_ reps: [CoachRepRecord]) -> CoachSkillProgress {
        let scores = reps.compactMap(\.score)
        let recent = scores.suffix(5)
        return CoachSkillProgress(
            reps: reps.count,
            strongReps: reps.filter { ($0.score ?? 0) >= CoachScore.masteryScore && $0.skillMet == true }.count,
            lastAt: reps.last?.createdAt,
            usual: recent.isEmpty ? nil : recent.reduce(0, +) / Double(recent.count)
        )
    }
}

@MainActor
final class CoachPracticeSession: ObservableObject {
    /// Set at launch: practice records on dictation's own microphone.
    static weak var recorder: DictationCoordinator?

    enum Phase: Equatable {
        case ready
        case recording(started: Date)
        case scoring(String)
        case revealed(CoachRepResult)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .ready
    @Published private(set) var plan: CoachRepPlan
    @Published var spoken: Bool
    @Published var typed = ""
    @Published private(set) var level: Float = 0
    @Published private(set) var elapsed: TimeInterval = 0

    private let database: DatabaseManager?
    private let progress: CoachSkillProgress?
    private let usualSummary: CoachSummary?
    private var meter: Task<Void, Never>?
    private var noteTask: Task<Void, Never>?
    private var noteGeneration = 0
    private var cancelled = false

    init(plan: CoachRepPlan, database: DatabaseManager?, progress: CoachSkillProgress?, usualSummary: CoachSummary?) {
        self.plan = plan
        self.spoken = plan.spoken || plan.skill.speakOnly
        self.database = database
        self.progress = progress
        self.usualSummary = usualSummary
        // Pre-warm ASR, Polish, and the judge model while the person reads the
        // prompt or prepares their rep so reveal doesn't wait on cold loads.
        let wantsSpeech = self.spoken
        let hasJudgedChecks = plan.skill.checks.contains { if case .judged = $0 { return true } else { return false } }
        Task {
            if wantsSpeech {
                await Self.recorder?.preparePractice(warmPolish: true)
            }
        }
        if hasJudgedChecks {
            let setup = CoachModels.current()
            Task { await CoachModels.warmJudge(setup) }
        }
    }

    var canType: Bool { !plan.skill.speakOnly }

    // MARK: Doing it

    func startRecording() {
        guard let recorder = Self.recorder else {
            phase = .failed("Dictation isn't ready yet. Try again in a moment.")
            return
        }
        do {
            try recorder.startPracticeRecording()
            let started = Date()
            phase = .recording(started: started)
            elapsed = 0
            meter = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(80))
                    guard let self, case .recording(let started) = self.phase else { return }
                    self.level = recorder.practiceLevel()
                    self.elapsed = Date().timeIntervalSince(started)
                    if self.elapsed >= Double(self.plan.kind.timeLimitSeconds) {
                        // Its own task: finishing cancels this one.
                        Task { await self.finishRecording() }
                        return
                    }
                }
            }
        } catch {
            phase = .failed(Self.message(for: error))
        }
    }

    func finishRecording() async {
        guard case .recording = phase, let recorder = Self.recorder else { return }
        meter?.cancel()
        level = 0
        phase = .scoring("Listening back…")
        do {
            let heard = try await recorder.finishPracticeRecording()
            guard !cancelled else { return }
            await score(heard: heard.raw, written: heard.polished, durationMs: heard.durationMs, spoken: true)
        } catch {
            guard !cancelled else { return }
            phase = .failed(Self.message(for: error))
        }
    }

    func submitTyped() async {
        guard phase == .ready, !cancelled else { return }
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Transition synchronously before any async server probe so the button
        // disables immediately and cannot double-submit.
        phase = .scoring("Scoring your rep…")
        await score(heard: text, written: text, durationMs: 0, spoken: false)
    }

    /// The same rep again, from the start.
    func again() {
        cancel()
        cancelled = false
        typed = ""
        phase = .ready
    }

    func cancel() {
        cancelled = true
        noteGeneration &+= 1
        meter?.cancel()
        meter = nil
        noteTask?.cancel()
        noteTask = nil
        if case .recording = phase { Self.recorder?.cancelPracticeRecording() }
        level = 0
    }

    // MARK: Scoring

    private func score(heard: String, written: String, durationMs: Int, spoken: Bool) async {
        let measures = DictationMeasures(measuring: CoachDictation(
            createdAt: Date(), heard: heard, written: written, recordingMs: spoken ? durationMs : 0, rawKnown: true
        ))
        guard measures.words >= 3 else {
            phase = .failed("That was too short to score. Try a few sentences.")
            return
        }
        let plan = self.plan
        let setup = CoachModels.current()
        // Fetch installed models once instead of probing twice when the judge is unavailable.
        let installedModels = await CoachModels.installed(setup)
        guard !cancelled else { return }
        let hasJudgedChecks = plan.skill.checks.contains { if case .judged = $0 { return true } else { return false } }
        let judgeAvailable = hasJudgedChecks
            && CoachModels.judgeTrusted(setup)
            && (installedModels?.contains(setup.judgeModel) == true)

        let judgedQuestions: [CoachQuestion] = plan.skill.checks.compactMap {
            if case .judged(let question) = $0 { return question }
            return nil
        }
        var batchedVerdicts: [CoachQuestion: (answer: JudgeAnswer, confidence: Double)] = [:]
        if judgeAvailable, !judgedQuestions.isEmpty {
            let label = judgedQuestions.count == 1
                ? "Checking: \(judgedQuestions[0].label.lowercased())…"
                : "Checking \(judgedQuestions.count) skills…"
            phase = .scoring(label)
            batchedVerdicts = await CoachModels.judgeBatch(
                questions: judgedQuestions,
                text: written,
                context: plan.instruction,
                setup: setup
            )
            guard !cancelled else { return }
        }

        var results: [CheckResult] = []
        for check in plan.skill.checks {
            switch check {
            case .counted(let count):
                results.append(.counted(count, measures))
            case .judged(let question):
                guard judgeAvailable else {
                    results.append(CheckResult(check: check, answer: nil))
                    continue
                }
                let verdict = batchedVerdicts[question]
                results.append(CheckResult(check: check, answer: verdict?.answer, confidence: verdict?.confidence))
            case .goal:
                // Only scenes have a goal.
                continue
            }
        }
        guard !cancelled else { return }
        let score = CoachScore.score(results)
        let skillResult = results.first { $0.check == plan.skill.check }
        let skillMet = skillResult?.answer.map { $0 == .yes }
        let missing = results.first { $0.check != plan.skill.check && $0.answer == .no }?.check.label

        // Reveal scores and checks immediately using the persona's fallback line,
        // then refine the coach's note asynchronously so the reveal screen never
        // waits on prose generation.
        let figures = Self.figures(measures, usual: usualSummary, spoken: spoken)
        var facts: [String] = []
        var numbers: [Double] = []
        if let score { facts.append("score \(String(format: "%.1f", score))"); numbers.append(score) }
        if let usual = progress?.usual { facts.append("usual score for this skill \(String(format: "%.1f", usual))"); numbers.append(usual) }
        facts.append("\(measures.words) words"); numbers.append(Double(measures.words))
        if let wpm = measures.wpm { facts.append("\(wpm) words a minute"); numbers.append(Double(wpm)) }
        facts.append("\(measures.umUh) um or uh"); numbers.append(Double(measures.umUh))
        let fallback = plan.persona.line(skill: plan.skill.title, met: skillMet, missing: missing)
        let coachAvailable = judgeAvailable || (installedModels?.isEmpty == false)

        let result = CoachRepResult(
            plan: plan,
            text: written,
            measures: measures,
            checks: results,
            score: score,
            usual: progress?.usual,
            skillMet: skillMet,
            note: fallback,
            judgeModel: judgeAvailable ? setup.judgeModel : nil,
            figures: figures,
            durationMs: durationMs
        )
        save(result)
        phase = .revealed(result)

        if coachAvailable {
            let prompt = plan.persona.notePrompt(skill: plan.skill, results: results, facts: facts, score: score)
            let allowed = CoachNoteGuard.allowedNumbers(from: numbers)
            noteTask?.cancel()
            noteGeneration &+= 1
            let generation = noteGeneration
            noteTask = Task { @MainActor [weak self] in
                let streamState = OSAllocatedUnfairLock(initialState: (finished: false, nextSeq: 0))
                var lastAppliedSeq = 0
                let generated = await withTaskCancellationHandler {
                    await CoachModels.noteStream(prompt: prompt, allowed: allowed, setup: setup) { partial in
                        let seq: Int? = streamState.withLock { state in
                            guard !state.finished else { return nil }
                            state.nextSeq += 1
                            return state.nextSeq
                        }
                        guard let seq else { return }
                        Task { @MainActor [weak self] in
                            guard !streamState.withLock({ $0.finished }),
                                  let self, !self.cancelled, self.noteGeneration == generation,
                                  seq > lastAppliedSeq,
                                  case .revealed(var current) = self.phase,
                                  current.plan.id == result.plan.id else { return }
                            lastAppliedSeq = seq
                            current.note = partial
                            self.phase = .revealed(current)
                        }
                    }
                } onCancel: {
                    streamState.withLock { $0.finished = true }
                }
                streamState.withLock { $0.finished = true }
                guard !Task.isCancelled, let self, !self.cancelled, self.noteGeneration == generation,
                      case .revealed(var current) = self.phase,
                      current.plan.id == result.plan.id else { return }
                current.note = generated ?? fallback
                self.phase = .revealed(current)
                if CoachPreferences.readsAloud {
                    CoachVoice.shared.speak(current.note)
                }
                if let tighter = await CoachModels.tighterVersion(
                    text: written,
                    skill: plan.skill,
                    instruction: plan.instruction,
                    setup: setup
                ) {
                    guard !Task.isCancelled, !self.cancelled, self.noteGeneration == generation,
                          case .revealed(var updated) = self.phase,
                          updated.plan.id == result.plan.id else { return }
                    updated.tighterVersion = tighter
                    self.phase = .revealed(updated)
                }
            }
        } else if CoachPreferences.readsAloud {
            CoachVoice.shared.speak(fallback)
        }
    }

    private func save(_ result: CoachRepResult) {
        guard let database else { return }
        let checks = (try? String(data: JSONEncoder().encode(result.checks), encoding: .utf8)) ?? "[]"
        let rep = CoachRepRecord(
            id: nil,
            skillID: result.plan.skill.id,
            kind: result.plan.kind.rawValue,
            spoken: result.durationMs > 0,
            createdAt: Date(),
            score: result.score,
            skillMet: result.skillMet,
            durationMs: result.durationMs,
            words: result.measures.words,
            checks: checks,
            persona: result.plan.persona.rawValue
        )
        Task.detached(priority: .utility) {
            do {
                try database.saveCoachRep(rep)
            } catch {
                Logger.database.error("Coach couldn't save a rep: \(error.localizedDescription)")
            }
            await CoachCenter.shared.refresh()
        }
    }

    nonisolated static func figures(_ m: DictationMeasures, usual: CoachSummary?, spoken: Bool) -> [CoachRepFigure] {
        var figures: [CoachRepFigure] = []
        let rate = m.words == 0 ? 0 : Double(m.umUh) / Double(m.words) * 100
        if spoken {
            let usualRate = usual.flatMap { $0.rawDictations > 0 ? $0.umUhRate : nil }
            figures.append(CoachRepFigure(label: "Ums and uhs", value: String(format: "%.1f", rate), usual: usualRate.map { String(format: "%.1f", $0) }, better: usualRate.map { rate < $0 ? true : rate > $0 ? false : nil } ?? nil))
            if let wpm = m.wpm {
                let usualPace = usual?.pace
                figures.append(CoachRepFigure(label: "Pace", value: "\(wpm)", usual: usualPace.map(String.init), better: nil))
            }
        }
        if let longest = m.longestSentence {
            let usualMedian = usual?.medianSentence
            figures.append(CoachRepFigure(label: "Longest sentence", value: "\(longest)", usual: usualMedian.map { "\($0) typical" }, better: nil))
        }
        figures.append(CoachRepFigure(label: "Words", value: "\(m.words)", usual: nil, better: nil))
        return figures
    }

    static func message(for error: Error) -> String {
        if case OrttaaiError.transcriptionFailed(let underlying) = error, let practice = underlying as? CoachPracticeError {
            return practice.errorDescription ?? "Something went wrong."
        }
        return error.localizedDescription
    }
}

/// Low-latency 24 kHz Float32 streaming player backed by a persistent
/// `AVAudioEngine` + `AVAudioPlayerNode`. Plays the first 80 ms TTS frame
/// immediately without WAV encode/decode or per-sentence `AVAudioPlayer` spin-up,
/// and tracks exact playback completion with zero polling.
@MainActor
private final class CoachStreamingAudioPlayer {
    static let sampleRate: Double = 24_000
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private var isConfigured = false
    private var generation: UInt64 = 0
    private var pendingBuffers = 0
    private var drainFinished = false
    private var drainContinuation: CheckedContinuation<Void, Never>?
    private var configObserver: NSObjectProtocol?
    /// 1-pole 80 Hz DC-blocking high-pass filter state across streamed frames.
    private var hpPrevX: Float = 0
    private var hpPrevY: Float = 0
    private static let hpAlpha: Float = 0.9793 // exp(-2 * pi * 80 / 24000)

    init() {
        self.format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: 1,
            interleaved: false
        )!
        // Handle AirPods/Bluetooth A2DP <-> HFP route switches cleanly so
        // stopped buffers never leave `waitForDrain()` suspended forever.
        self.configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleConfigurationChange()
            }
        }
    }

    private func handleConfigurationChange() {
        generation &+= 1
        pendingBuffers = 0
        drainFinished = true
        if isConfigured {
            playerNode.stop()
            playerNode.reset()
        }
        let cont = drainContinuation
        drainContinuation = nil
        cont?.resume()
    }

    private func ensureRunning() -> Bool {
        if !isConfigured {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: format)
            isConfigured = true
        }
        if !engine.isRunning {
            do {
                engine.prepare()
                try engine.start()
            } catch {
                Logger.model.error("Coach audio engine failed to start: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
        return true
    }

    func resetFilter() {
        hpPrevX = 0
        hpPrevY = 0
    }

    /// Schedules one Float32 PCM chunk immediately and starts playback if idle.
    /// Returns true on success.
    @discardableResult
    func schedule(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty, ensureRunning() else { return false }
        let frameCount = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return false }
        buffer.frameLength = frameCount
        guard let dst = buffer.floatChannelData?[0] else { return false }

        // Stateful 80 Hz high-pass filter + soft clamp to prevent pops/clipping.
        var prevX = hpPrevX
        var prevY = hpPrevY
        let alpha = Self.hpAlpha
        for i in 0..<samples.count {
            let x = samples[i]
            let y = alpha * (prevY + x - prevX)
            prevX = x
            prevY = y
            dst[i] = max(-0.98, min(0.98, y))
        }
        hpPrevX = prevX
        hpPrevY = prevY

        let token = generation
        pendingBuffers += 1
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
                if self.drainFinished, self.pendingBuffers == 0 {
                    let cont = self.drainContinuation
                    self.drainContinuation = nil
                    cont?.resume()
                }
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        return true
    }

    /// Suspends until every scheduled buffer has finished playing out of the
    /// hardware output, or until `stop()` interrupts playback.
    func waitForDrain() async {
        drainFinished = true
        if pendingBuffers == 0 { return }
        await withCheckedContinuation { continuation in
            drainContinuation = continuation
        }
    }

    func beginUtterance() {
        stop()
        drainFinished = false
        resetFilter()
    }

    func stop() {
        generation &+= 1
        pendingBuffers = 0
        drainFinished = true
        if isConfigured {
            playerNode.stop()
            playerNode.reset()
        }
        let cont = drainContinuation
        drainContinuation = nil
        cont?.resume()
    }
}

/// Delegate bridging `AVSpeechSynthesizer` completion to async/await with zero polling.
/// Matches utterance identity so a stale `didCancel` from an earlier `stop()` can
/// never prematurely resume the next utterance's wait.
@MainActor
private final class MacVoiceSpeechDelegate: NSObject, AVSpeechSynthesizerDelegate {
    private var activeUtterance: AVSpeechUtterance?
    private var continuation: CheckedContinuation<Void, Never>?

    func wait(for utterance: AVSpeechUtterance) async {
        activeUtterance = utterance
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func cancel() {
        activeUtterance = nil
        let cont = continuation
        continuation = nil
        cont?.resume()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            let cont = self.continuation
            self.continuation = nil
            cont?.resume()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            let cont = self.continuation
            self.continuation = nil
            cont?.resume()
        }
    }
}

/// Speaks Coach's words on this Mac: a partner's natural voice streamed frame-by-frame
/// through a persistent `AVAudioEngine` when installed, else the Mac's own voice.
@MainActor
final class CoachVoice {
    static let shared = CoachVoice()
    private let synthesizer = AVSpeechSynthesizer()
    private let speechDelegate = MacVoiceSpeechDelegate()
    private let streamPlayer = CoachStreamingAudioPlayer()
    private var activeStream: CoachSpeechStream?
    private var speaking: Task<Void, Never>?

    /// Bounded PCM replay cache so "Hear again" plays in 0 ms without re-synthesizing.
    private struct CacheKey: Hashable {
        let speaker: String
        let text: String
    }
    private var replayCache: [CacheKey: [Float]] = [:]
    private var replayOrder: [CacheKey] = []
    private static let maxCachedUtterances = 8

    var isSpeaking: Bool { speaking != nil }

    init() {
        synthesizer.delegate = speechDelegate
    }

    /// Says it in the speaker's own natural voice when there is one and it's
    /// installed, else in the Mac's own voice.
    func speak(_ text: String, as speaker: String? = nil) {
        stop()
        let (sentences, continuation) = AsyncStream<String>.makeStream()
        continuation.yield(text)
        continuation.finish()
        speaking = Task { [weak self] in
            guard let self else { return }
            await self.say(sentences, as: speaker, cacheWholeText: text)
        }
    }

    /// Speaks sentences as they arrive, streaming 80 ms Float32 frames straight
    /// into `AVAudioEngine` as soon as each frame is generated (~25-50 ms TTFA).
    /// `onFirstSound` runs the moment the first audio frame starts playing.
    func speak(
        sentences: AsyncStream<String>,
        as speaker: String?,
        cacheWholeText: String? = nil,
        onFirstSound: (@MainActor () -> Void)? = nil
    ) async {
        stop()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.say(sentences, as: speaker, cacheWholeText: cacheWholeText, onFirstSound: onFirstSound)
        }
        speaking = task
        await task.value
    }

    func stop() {
        speaking?.cancel()
        speaking = nil
        if let stream = activeStream {
            activeStream = nil
            Task { await stream.cancel() }
        }
        streamPlayer.stop()
        synthesizer.stopSpeaking(at: .immediate)
        speechDelegate.cancel()
    }

    private func rememberReplay(_ samples: [Float], key: CacheKey) {
        guard !samples.isEmpty else { return }
        if replayCache[key] == nil {
            replayOrder.append(key)
            while replayOrder.count > Self.maxCachedUtterances {
                let oldest = replayOrder.removeFirst()
                replayCache.removeValue(forKey: oldest)
            }
        }
        replayCache[key] = samples
    }

    private func say(
        _ sentences: AsyncStream<String>,
        as speaker: String?,
        cacheWholeText: String? = nil,
        onFirstSound: (@MainActor () -> Void)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        defer { if !Task.isCancelled { speaking = nil } }
        var firstSound = onFirstSound

        let effectiveSpeaker = speaker ?? CoachNaturalVoice.defaultNoteSpeaker

        // 0 ms replay path for cached utterances ("Hear again" or repeated opening).
        if let cacheWholeText {
            let key = CacheKey(speaker: effectiveSpeaker.lowercased(), text: cacheWholeText)
            if let cached = replayCache[key] {
                streamPlayer.beginUtterance()
                if streamPlayer.schedule(cached) {
                    firstSound?()
                    firstSound = nil
                    await streamPlayer.waitForDrain()
                    return
                }
            }
        }

        let natural = CoachNaturalVoice.shared.canSpeak(as: effectiveSpeaker)
        if natural, let stream = await CoachNaturalVoice.shared.openStream(as: effectiveSpeaker) {
            guard !Task.isCancelled else {
                await stream.cancel()
                return
            }
            activeStream = stream
            streamPlayer.beginUtterance()

            // Feed sentences into the persistent TTS session concurrently while
            // draining generated 80 ms PCM frames straight into AVAudioPlayerNode.
            var collectedSentences: [String] = []
            let feeder = Task { @MainActor in
                for await sentence in sentences {
                    if Task.isCancelled { break }
                    collectedSentences.append(sentence)
                    stream.enqueue(sentence)
                }
                stream.finish()
            }
            defer { feeder.cancel() }

            var recordedSamples: [Float] = []
            var playedAnyFrame = false
            do {
                for try await samples in stream.frames {
                    if Task.isCancelled { break }
                    if streamPlayer.schedule(samples) {
                        if !playedAnyFrame {
                            playedAnyFrame = true
                            firstSound?()
                            firstSound = nil
                        }
                        recordedSamples.append(contentsOf: samples)
                    }
                }
            } catch {
                Logger.model.error("Coach streaming TTS failed: \(error.localizedDescription, privacy: .public)")
            }

            if Task.isCancelled {
                feeder.cancel()
                if activeStream === stream { activeStream = nil }
                await stream.cancel()
                return
            }
            feeder.cancel()
            await feeder.value
            if activeStream === stream { activeStream = nil }
            if playedAnyFrame {
                await streamPlayer.waitForDrain()
                let fullText = cacheWholeText ?? collectedSentences.joined(separator: " ")
                if !fullText.isEmpty {
                    rememberReplay(recordedSamples, key: CacheKey(speaker: effectiveSpeaker.lowercased(), text: fullText))
                }
                return
            }
            // Fall through to Mac voice if natural stream produced zero audio.
            for sentence in collectedSentences {
                guard !Task.isCancelled else { break }
                await speakSentenceWithMacVoice(sentence, firstSound: &firstSound)
            }
            return
        }

        // Mac system voice path (delegate-driven, zero polling).
        for await sentence in sentences {
            guard !Task.isCancelled else { break }
            await speakSentenceWithMacVoice(sentence, firstSound: &firstSound)
        }
    }

    private func speakSentenceWithMacVoice(_ text: String, firstSound: inout (@MainActor () -> Void)?) async {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.95
        synthesizer.speak(utterance)
        firstSound?()
        firstSound = nil
        await speechDelegate.wait(for: utterance)
    }
}

/// Picks what to practise and sets it up.
nonisolated enum CoachRepPlanner {
    /// A dictation of yours to say again: recent, in the track's way of
    /// talking, long enough to improve, and for Delivery one that missed.
    static func redoSource(
        skill: CoachSkill,
        inputs: [CoachInput],
        overrides: [String: CoachAppRule],
        avoiding: Set<Int64> = [],
        now: Date = Date()
    ) -> Int64? {
        let since = now.addingTimeInterval(-21 * 86_400)
        let candidates = inputs.reversed().filter { input in
            guard input.createdAt >= since, !avoiding.contains(input.id),
                  (15...140).contains(input.measures.words),
                  let mode = CoachAppCatalog.mode(bundleID: input.bundleID, appName: input.appName, overrides: overrides) else { return false }
            if let wanted = skill.track.mode, mode != wanted { return false }
            if let measure = skill.measure, measure.isHit(input.measures) != false { return false }
            return true
        }
        return candidates.prefix(12).randomElement()?.id
    }

    static func instruction(skill: CoachSkill, kind: CoachRepKind, hasSource: Bool) -> String {
        switch kind {
        case .redo where hasSource:
            switch skill.track {
            case .prompting: return "Say it again so the agent knows exactly what to do. \(skill.drill)"
            case .messages: return "Say it again so they can answer at a glance. \(skill.drill)"
            case .delivery, .explaining: return "Say it again, better. \(skill.drill)"
            }
        case .redo, .drill:
            return "\(skill.track.openBrief) \(skill.drill)"
        case .timed:
            return "\(skill.track.openBrief) You have a minute. \(skill.drill)"
        case .scene:
            return skill.drill
        }
    }
}
