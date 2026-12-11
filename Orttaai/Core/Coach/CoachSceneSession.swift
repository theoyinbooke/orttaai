// CoachSceneSession.swift
// Orttaai
//
// A roleplay scene: you speak or type a turn, the partner (the scene model in
// character) answers with a mood, and at the end your turns are scored
// together on the track's checks and whether you reached the goal. Spoken,
// it runs like a conversation: the partner's reply streams in and is spoken
// sentence by sentence, and hands-free your turn starts when the partner
// stops and ends when you pause.

import CoachCore
import Combine
import Foundation
import os

@MainActor
final class CoachSceneSession: ObservableObject {
    enum Phase: Equatable {
        case starting
        case talking
        case recording(started: Date)
        case thinking
        case scoring(String)
        case ended(CoachRepResult)
        case failed(String)
    }

    enum ReplyMode: String, CaseIterable, Identifiable {
        case voice
        case text
        case both

        var id: String { rawValue }

        var title: String {
            switch self {
            case .voice: return "Voice"
            case .text: return "Text"
            case .both: return "Both"
            }
        }

        var speaks: Bool { self != .text }
    }

    let scene: CoachScene
    let skill: CoachSkill
    let persona: CoachPersona

    @Published private(set) var phase: Phase = .starting
    @Published private(set) var turns: [SceneTurn]
    @Published private(set) var mood: PartnerMood = .pushing
    @Published var replyMode: ReplyMode = .both
    @Published var typed = ""
    @Published private(set) var level: Float = 0
    /// The partner's reply while it's still arriving.
    @Published private(set) var liveReply: String?
    @Published private(set) var partnerSpeaking = false
    /// Why the last turn didn't go through, until the next one starts.
    @Published private(set) var notice: String?
    @Published var handsFree = CoachPreferences.handsFree {
        didSet { UserDefaults.standard.set(handsFree, forKey: CoachPreferences.handsFreeKey) }
    }

    private let database: DatabaseManager?
    private var detector = TurnDetector(pause: 0.65, patience: 12, calibration: 0.18, onset: 0.14)
    private var splitter = SentenceStream()
    /// Where the reply's sentences go to be spoken while it streams in.
    private var spoken: AsyncStream<String>.Continuation?
    private var cancelled = false
    private var timing: TurnTiming?
    private let usual: Double?
    /// What was actually heard on each of your spoken turns, before Polish.
    private var heard: [UUID: String] = [:]
    private var meter: Task<Void, Never>?
    private var partnerTask: Task<Void, Never>?
    private var speechTask: Task<Void, Never>?
    private var moodTask: Task<Void, Never>?
    private var noteTask: Task<Void, Never>?
    private var noteGeneration = 0
    private var isEnding = false
    private var judgeWarmed = false
    private var lastLiveReplyPublish: CFAbsoluteTime = 0
    private var pendingLiveReplyText: String = ""
    private var liveReplyFlushTask: Task<Void, Never>?

    init(scene: CoachScene, skill: CoachSkill, persona: CoachPersona, database: DatabaseManager?, usual: Double?) {
        self.scene = scene
        self.skill = skill
        self.persona = persona
        self.database = database
        self.usual = usual
        self.turns = [SceneTurn(speaker: .partner, text: scene.opening)]
        Task { await checkReady() }
    }

    var yourTurns: Int { turns.filter { $0.speaker == .you }.count }
    var canEnd: Bool { yourTurns > 0 }

    private func checkReady() async {
        let setup = CoachModels.current()
        guard let installed = await CoachModels.installed(setup) else {
            phase = .failed("Scenes need your local model server. Start Ollama or LM Studio, then try again.")
            return
        }
        guard installed.contains(setup.sceneModel) else {
            phase = .failed("\(setup.sceneModel) isn't installed. Pick a scene partner in Coaches & models.")
            return
        }
        // Warm the speech model and the LLM partner in parallel while the
        // partner delivers the static opening line, so opening a scene never
        // blocks 2-5 seconds waiting for a cold Ollama model load.
        Task { await CoachPracticeSession.recorder?.preparePractice() }
        Task { await CoachModels.warmPartner(setup) }
        if replyMode.speaks {
            await CoachNaturalVoice.shared.warmUp(scene.partnerName)
        }
        guard !cancelled else { return }
        phase = .talking
        if replyMode.speaks {
            partnerSpeaking = true
            let speech = Task {
                await CoachVoice.shared.speak(
                    sentences: Self.single(scene.opening),
                    as: scene.partnerName,
                    cacheWholeText: scene.opening
                ) { [weak self] in
                    self?.listenOverPartner()
                }
            }
            speechTask = speech
            await speech.value
            if speechTask == speech { speechTask = nil }
            guard !cancelled else { return }
            partnerSpeaking = false
        }
        listenIfHandsFree()
    }

    private static func single(_ text: String) -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        continuation.yield(text)
        continuation.finish()
        return stream
    }

    // MARK: Your turn

    /// Hands-free, the microphone opens as soon as the partner stops.
    private func listenIfHandsFree() {
        guard handsFree, replyMode != .text, phase == .talking, !cancelled else { return }
        startRecording()
    }

    /// With headphones on, the microphone opens while the partner is still
    /// speaking, so you can cut in just by talking. On speakers it would hear
    /// the partner, so it waits for them to stop.
    private func listenOverPartner() {
        guard handsFree, partnerSpeaking, replyMode != .text, !cancelled else { return }
        guard phase == .talking || phase == .thinking else { return }
        Task { @MainActor [weak self] in
            let isPrivate = await Task.detached(priority: .userInitiated) {
                AudioOutputRoute.isPrivate
            }.value
            guard let self, isPrivate, self.handsFree, self.partnerSpeaking,
                  self.replyMode != .text, !self.cancelled,
                  (self.phase == .talking || self.phase == .thinking) else { return }
            self.startRecording(overPartner: true)
        }
    }

    /// Stops the partner mid-sentence (even while still streaming) and gives you the turn.
    func cutIn() {
        let wasSpeakingOrStreaming = partnerSpeaking || phase == .thinking
        moodTask?.cancel()
        moodTask = nil
        if wasSpeakingOrStreaming {
            // Preserve whatever partial reply already streamed into the transcript
            // before stopping speech and cancelling the HTTP stream.
            cancelActivePartnerTurn(keepPartialReply: true)
        }
        if phase == .talking { startRecording() }
    }

    private func cancelActivePartnerTurn(keepPartialReply: Bool) {
        partnerTask?.cancel()
        partnerTask = nil
        speechTask?.cancel()
        speechTask = nil
        liveReplyFlushTask?.cancel()
        liveReplyFlushTask = nil
        spoken?.finish()
        spoken = nil
        CoachVoice.shared.stop()
        partnerSpeaking = false
        if keepPartialReply {
            let partial = (pendingLiveReplyText.isEmpty ? (liveReply ?? "") : pendingLiveReplyText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !partial.isEmpty {
                turns.append(SceneTurn(speaker: .partner, text: CoachPartnerPrompt.cleaned(partial, partnerName: scene.partnerName)))
            }
        }
        pendingLiveReplyText = ""
        liveReply = nil
        if phase == .thinking {
            phase = .talking
        }
    }

    /// Starts your turn. Over the partner, it listens without stopping them.
    func startRecording(overPartner: Bool = false) {
        guard (phase == .talking || (overPartner && phase == .thinking)),
              let recorder = CoachPracticeSession.recorder else { return }
        moodTask?.cancel()
        moodTask = nil
        if !overPartner {
            CoachVoice.shared.stop()
            partnerSpeaking = false
        }
        notice = nil
        do {
            try recorder.startPracticeRecording(monitorVoice: handsFree)
            let started = Date()
            phase = .recording(started: started)
            detector = TurnDetector(pause: 0.65, patience: 12, calibration: 0.18, onset: 0.14)
            // The time limit counts from when the partner stops.
            var limitFrom = 0.0
            meter = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(30))
                    guard let self, case .recording = self.phase else { return }
                    let level = recorder.practiceLevel()
                    self.level = level
                    let elapsed = Date().timeIntervalSince(started)
                    if self.partnerSpeaking {
                        self.detector.restartPatience(at: elapsed)
                        limitFrom = elapsed
                    }
                    if self.handsFree {
                        switch self.detector.feed(level: level, at: elapsed, speechDetected: recorder.practiceSpeechDetected()) {
                        case .started where self.partnerSpeaking:
                            // You started talking: the partner gives way immediately.
                            self.cancelActivePartnerTurn(keepPartialReply: true)
                        case .ended:
                            // Its own task: finishing cancels this one, and
                            // would cancel the transcription with it.
                            Task { await self.finishRecording() }
                            return
                        case .gaveUp:
                            // Nobody spoke: close the microphone and wait for a tap.
                            recorder.cancelPracticeRecording()
                            self.level = 0
                            self.phase = .talking
                            self.notice = "Didn't catch anything — press Space or click Speak when ready."
                            return
                        case .none, .started:
                            break
                        }
                    }
                    if elapsed - limitFrom >= Double(CoachRepKind.scene.timeLimitSeconds) {
                        Task { await self.finishRecording() }
                        return
                    }
                }
            }
        } catch {
            phase = .failed(CoachPracticeSession.message(for: error))
        }
    }

    func finishRecording() async {
        guard !cancelled, case .recording = phase, let recorder = CoachPracticeSession.recorder else { return }
        meter?.cancel()
        level = 0
        phase = .thinking
        timing = TurnTiming()
        do {
            // The partner answers what you said; Polish would only slow it down.
            // The quiet before you spoke (a little margin kept) isn't your turn.
            let skip = max(0, (detector.speechStartedAt ?? 0) - 0.4)
            let result = try await recorder.finishPracticeRecording(polish: false, skippingFirst: skip)
            guard !cancelled else { return }
            timing?.mark(\.heard)
            let turn = SceneTurn(speaker: .you, text: result.polished, durationMs: result.durationMs)
            heard[turn.id] = result.raw
            turns.append(turn)
            await partnerTurn()
        } catch {
            guard !cancelled else { return }
            phase = .talking
            if case OrttaaiError.transcriptionFailed(let underlying) = error, underlying is CoachPracticeError {
                listenIfHandsFree()
                return
            }
            // Say so, and wait: listening again would only fail the same way.
            notice = "That turn didn't go through: \(CoachPracticeSession.message(for: error))"
            Logger.dictation.error("Coach scene turn failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func sendTyped(_ overrideText: String? = nil) async {
        let source = overrideText ?? typed
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phase == .talking, !text.isEmpty else { return }
        moodTask?.cancel()
        moodTask = nil
        typed = ""
        notice = nil
        turns.append(SceneTurn(speaker: .you, text: text))
        phase = .thinking
        timing = TurnTiming()
        timing?.mark(\.heard)
        await partnerTurn()
    }

    private func partnerTurn() async {
        if yourTurns >= CoachScene.maxTurns {
            await end()
            return
        }
        let setup = CoachModels.current()
        // Pre-warm the judge model from Turn 2 onward when it differs from the
        // scene model so ending the scene doesn't hit a multi-second cold load.
        if !judgeWarmed, yourTurns >= 2, setup.judgeModel != setup.sceneModel {
            judgeWarmed = true
            Task { await CoachModels.warmJudge(setup) }
        }
        let speaks = replyMode.speaks
        let (sentences, continuation) = AsyncStream<String>.makeStream()
        splitter = SentenceStream()
        spoken = speaks ? continuation : nil
        liveReply = ""
        pendingLiveReplyText = ""
        lastLiveReplyPublish = 0
        partnerSpeaking = speaks
        let speech: Task<Void, Never>? = speaks
            ? Task { [weak self] in
                await CoachVoice.shared.speak(sentences: sentences, as: self?.scene.partnerName) { [weak self] in
                    self?.timing?.mark(\.firstSound)
                    // Open headphone barge-in the instant the partner starts
                    // speaking, not after the entire LLM stream finishes.
                    self?.listenOverPartner()
                }
            }
            : nil
        speechTask = speech
        let task = Task { @MainActor [weak self] in
            defer { continuation.finish() }
            guard let self else { return }
            let name = self.scene.partnerName
            let reply = await CoachModels.partnerReply(scene: self.scene, turns: self.turns, setup: setup) { text in
                Task { @MainActor [weak self] in
                    self?.received(text)
                }
            }
            guard !Task.isCancelled, !self.cancelled else { return }
            self.timing?.mark(\.replyDone)
            if let reply {
                self.received(reply.text, flushImmediately: true)
                if speaks, let rest = self.splitter.finish(reply.text) { self.say(rest) }
                let cleaned = CoachPartnerPrompt.cleaned(reply.text, partnerName: name)
                self.turns.append(SceneTurn(speaker: .partner, text: cleaned))
                if let inlineMood = reply.mood {
                    // Inline mood tag parsed with zero extra LLM call and 100% KV reuse.
                    self.mood = inlineMood
                } else {
                    let sofar = self.turns
                    self.moodTask?.cancel()
                    self.moodTask = Task { [weak self] in
                        guard let self, !Task.isCancelled,
                              let mood = await CoachModels.partnerMood(scene: self.scene, turns: sofar, setup: setup),
                              !Task.isCancelled else { return }
                        self.mood = mood
                    }
                }
            }
            continuation.finish()
            self.spoken = nil
            self.liveReplyFlushTask?.cancel()
            self.liveReplyFlushTask = nil
            self.pendingLiveReplyText = ""
            self.liveReply = nil
            if self.phase == .thinking {
                self.phase = .talking
            }
            await speech?.value
            if let speech, self.speechTask == speech { self.speechTask = nil }
            guard !Task.isCancelled, !self.cancelled else { return }
            self.partnerSpeaking = false
            if let timing = self.timing {
                Logger.dictation.info("Coach scene turn with \(setup.sceneModel, privacy: .public): \(timing.summary, privacy: .public)")
                self.timing = nil
            }
            if reply != nil { self.listenIfHandsFree() }
        }
        partnerTask = task
        await task.value
        if partnerTask == task { partnerTask = nil }
    }

    /// The reply so far: coalesced for smooth UI rendering, and each finished
    /// sentence handed straight to streaming TTS (skipped in text-only mode).
    private func received(_ text: String, flushImmediately: Bool = false) {
        guard !cancelled, liveReply != nil else { return }
        let baseline = pendingLiveReplyText.isEmpty ? (liveReply ?? "") : pendingLiveReplyText
        guard text.count > baseline.count || flushImmediately else { return }
        timing?.mark(\.firstWord)
        if spoken != nil {
            for sentence in splitter.feed(text) { say(sentence) }
        }
        pendingLiveReplyText = text
        let now = CFAbsoluteTimeGetCurrent()
        if flushImmediately || now - lastLiveReplyPublish >= 0.035 {
            liveReplyFlushTask?.cancel()
            liveReplyFlushTask = nil
            liveReply = text
            lastLiveReplyPublish = now
        } else if liveReplyFlushTask == nil {
            liveReplyFlushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(35))
                guard !Task.isCancelled, let self, self.liveReply != nil else { return }
                self.liveReply = self.pendingLiveReplyText
                self.lastLiveReplyPublish = CFAbsoluteTimeGetCurrent()
                self.liveReplyFlushTask = nil
            }
        }
    }

    private func say(_ sentence: String) {
        let text = CoachPartnerPrompt.spoken(sentence)
        guard !text.isEmpty else { return }
        timing?.mark(\.firstSentence)
        spoken?.yield(text)
    }

    // MARK: The end

    func end() async {
        guard canEnd, !isEnding else { return }
        isEnding = true
        cancelled = true
        meter?.cancel()
        meter = nil
        partnerTask?.cancel()
        partnerTask = nil
        speechTask?.cancel()
        speechTask = nil
        moodTask?.cancel()
        moodTask = nil
        liveReplyFlushTask?.cancel()
        liveReplyFlushTask = nil
        spoken?.finish()
        spoken = nil
        if case .recording = phase { CoachPracticeSession.recorder?.cancelPracticeRecording() }
        CoachVoice.shared.stop()
        partnerSpeaking = false
        phase = .scoring("Reading the scene back…")

        let yours = turns.filter { $0.speaker == .you }
        let written = yours.map(\.text).joined(separator: "\n")
        let said = yours.map { heard[$0.id] ?? $0.text }.joined(separator: "\n")
        let spokenMs = yours.allSatisfy { $0.durationMs != nil } ? yours.reduce(0) { $0 + ($1.durationMs ?? 0) } : 0
        let measures = DictationMeasures(measuring: CoachDictation(
            createdAt: Date(), heard: said, written: written, recordingMs: spokenMs, rawKnown: true
        ))
        let transcript = turns.map { "\($0.speaker == .you ? "Speaker" : scene.partnerName): \($0.text)" }.joined(separator: "\n")
        let setup = CoachModels.current()

        let judgedQuestions: [CoachQuestion] = scene.track.checks.compactMap {
            if case .judged(let question) = $0 { return question }
            return nil
        }
        var batchedVerdicts: [CoachQuestion: (answer: JudgeAnswer, confidence: Double)] = [:]
        if !judgedQuestions.isEmpty, CoachModels.judgeTrusted(setup) {
            let label = judgedQuestions.count == 1
                ? "Checking: \(judgedQuestions[0].label.lowercased())…"
                : "Checking \(judgedQuestions.count) skills…"
            phase = .scoring(label)
            batchedVerdicts = await CoachModels.judgeBatch(
                questions: judgedQuestions,
                text: written,
                context: "In a conversation: \(scene.goal)",
                setup: setup
            )
            guard !cancelled else { return }
        }

        var results: [CheckResult] = []
        for check in scene.track.checks {
            switch check {
            case .counted(let count):
                results.append(.counted(count, measures))
            case .judged(let question):
                let verdict = batchedVerdicts[question]
                results.append(CheckResult(check: check, answer: verdict?.answer, confidence: verdict?.confidence))
            case .goal:
                break
            }
        }
        phase = .scoring("Checking the goal…")
        let goal = await CoachModels.judge(questionText: scene.goalQuestion, text: transcript, context: "\(scene.partnerName), \(scene.partnerRole.lowercased())", setup: setup)
        guard !cancelled else { return }
        results.append(CheckResult(check: .goal(scene.id), answer: goal?.answer, confidence: goal?.confidence))

        let score = CoachScore.score(results)
        let skillMet = results.first { $0.check == skill.check }?.answer.map { $0 == .yes }
        let goalMet = goal.map { $0.answer == .yes }
        let missing = results.first { $0.answer == .no }?.check.label
        var numbers: [Double] = [Double(yours.count), Double(measures.words)]
        var facts = ["\(yours.count) turns", "\(measures.words) words", "goal reached: \(goalMet == true ? "yes" : goalMet == false ? "no" : "not known")"]
        if let score { facts.append("score \(String(format: "%.1f", score))"); numbers.append(score) }
        let fallback = persona.line(skill: scene.goal, met: goalMet, missing: missing)
        let plan = CoachRepPlan(skill: skill, kind: .scene, spoken: spokenMs > 0, instruction: scene.goal, source: nil, persona: persona)
        let result = CoachRepResult(
            plan: plan,
            text: written,
            measures: measures,
            checks: results,
            score: score,
            usual: usual,
            skillMet: skillMet,
            note: fallback,
            judgeModel: CoachModels.judgeTrusted(setup) ? setup.judgeModel : nil,
            figures: CoachPracticeSession.figures(measures, usual: nil, spoken: spokenMs > 0),
            durationMs: spokenMs
        )
        save(result)
        phase = .ended(result)

        let prompt = persona.notePrompt(skill: skill, results: results, facts: facts, score: score)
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
                              case .ended(var current) = self.phase,
                              current.plan.id == result.plan.id else { return }
                        lastAppliedSeq = seq
                        current.note = partial
                        self.phase = .ended(current)
                    }
                }
            } onCancel: {
                streamState.withLock { $0.finished = true }
            }
            streamState.withLock { $0.finished = true }
            guard !Task.isCancelled, let self, !self.cancelled, self.noteGeneration == generation,
                  case .ended(var current) = self.phase,
                  current.plan.id == result.plan.id else { return }
            current.note = generated ?? fallback
            self.phase = .ended(current)
            if CoachPreferences.readsAloud {
                CoachVoice.shared.speak(current.note)
            }
            if let tighter = await CoachModels.tighterVersion(
                text: written,
                skill: self.skill,
                instruction: self.scene.goal,
                setup: setup
            ) {
                guard !Task.isCancelled, !self.cancelled, self.noteGeneration == generation,
                      case .ended(var updated) = self.phase,
                      updated.plan.id == result.plan.id else { return }
                updated.tighterVersion = tighter
                self.phase = .ended(updated)
            }
        }
    }

    private func save(_ result: CoachRepResult) {
        guard let database else { return }
        let checks = (try? String(data: JSONEncoder().encode(result.checks), encoding: .utf8)) ?? "[]"
        let rep = CoachRepRecord(
            id: nil, skillID: skill.id, kind: CoachRepKind.scene.rawValue, spoken: result.durationMs > 0,
            createdAt: Date(), score: result.score, skillMet: result.skillMet, durationMs: result.durationMs,
            words: result.measures.words, checks: checks, persona: persona.rawValue
        )
        Task.detached(priority: .utility) {
            do {
                try database.saveCoachRep(rep)
            } catch {
                Logger.database.error("Coach couldn't save a scene: \(error.localizedDescription)")
            }
            await CoachCenter.shared.refresh()
        }
    }

    func cancel() {
        cancelled = true
        noteGeneration &+= 1
        partnerTask?.cancel()
        partnerTask = nil
        speechTask?.cancel()
        speechTask = nil
        moodTask?.cancel()
        moodTask = nil
        noteTask?.cancel()
        noteTask = nil
        liveReplyFlushTask?.cancel()
        liveReplyFlushTask = nil
        spoken?.finish()
        spoken = nil
        CoachVoice.shared.stop()
        meter?.cancel()
        meter = nil
        if case .recording = phase { CoachPracticeSession.recorder?.cancelPracticeRecording() }
        partnerSpeaking = false
        level = 0
    }
}

/// How long each step of a partner's turn took, counted from the end of
/// yours, for the log.
struct TurnTiming {
    private let start = Date()
    var heard: TimeInterval?
    var firstWord: TimeInterval?
    var firstSentence: TimeInterval?
    var firstSound: TimeInterval?
    var replyDone: TimeInterval?

    /// Records a step the first time it happens.
    mutating func mark(_ step: WritableKeyPath<TurnTiming, TimeInterval?>) {
        if self[keyPath: step] == nil { self[keyPath: step] = Date().timeIntervalSince(start) }
    }

    var summary: String {
        [("heard", heard), ("first word", firstWord), ("first sentence", firstSentence), ("first sound", firstSound), ("reply done", replyDone)]
            .map { "\($0.0) \($0.1.map { String(format: "%.2f s", $0) } ?? "–")" }
            .joined(separator: ", ")
    }
}
