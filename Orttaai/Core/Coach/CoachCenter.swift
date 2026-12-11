// CoachCenter.swift
// Orttaai
//
// Keeps Coach's counts current and publishes what the Coach page shows.
// Counting and working out the snapshot run off the main thread, like
// Milestones, so a dictation never waits on them.

import CoachCore
import Combine
import Foundation
import GRDB
import os

/// Whether Coach has a judge it can trust.
enum CoachJudgeState: Equatable {
    case unknown
    case noServer
    case notInstalled(String)
    case checking(model: String, done: Int, total: Int)
    case passed(JudgeGrade)
    case failed(JudgeGrade)

    var isTrusted: Bool {
        if case .passed = self { return true }
        return false
    }
}

@MainActor
final class CoachCenter: ObservableObject {
    static let shared = CoachCenter()

    @Published private(set) var snapshot: CoachSnapshot?
    @Published private(set) var isEnabled = CoachPreferences.isEnabled
    @Published private(set) var hasLoaded = false
    /// The rep in progress, shown full screen in the Studio.
    @Published private(set) var activeSession: CoachPracticeSession?

    /// A roleplay scene in progress, shown full screen.
    @Published private(set) var activeScene: CoachSceneSession?

    /// The judge in use, and whether it passed the judge check.
    @Published private(set) var judgeState: CoachJudgeState = .unknown
    private var isCheckingJudges = false

    /// The last three weeks of counted dictations, for picking redos.
    fileprivate(set) var recentInputs: [CoachInput] = []
    /// The two shape windows of dictations, by way of talking, for judging.
    fileprivate var shapeSamples: [DatedMeasures] = []
    fileprivate var isJudging = false

    private var database: DatabaseManager?
    private var observation: DatabaseCancellable?
    private var observers: [NSObjectProtocol] = []
    private var isEvaluating = false
    private var needsAnotherPass = false
    private var debounce: Task<Void, Never>?
    private var backgroundJudgeTask: Task<Void, Never>?
    private var monthReportCache: [String: CoachMonthReport] = [:]
    private var monthCacheGeneration: UInt64 = 0

    private func invalidateMonthCache() {
        monthCacheGeneration &+= 1
        monthReportCache.removeAll()
    }

    init() {}

    func start(database: DatabaseManager) {
        guard self.database == nil else { return }
        self.database = database
        observation = database.observeTranscriptions(limit: 1) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
        for name in [Notification.Name.cloudSyncDidComplete, .coachPreferencesDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isEnabled = CoachPreferences.isEnabled
                    self.scheduleRefresh()
                }
            })
        }
    }

    func refresh() async {
        await evaluate()
    }

    func startHabit(_ pick: CoachFocusPick) {
        startHabit(.measure(pick.measure), mode: pick.mode)
    }

    func startHabit(_ target: CoachHabitTarget, mode: CoachMode?) {
        guard let database else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try database.startCoachHabit(target: target, mode: mode)
            } catch {
                Logger.database.error("Coach couldn't start a habit: \(error.localizedDescription)")
            }
            await MainActor.run {
                self?.invalidateMonthCache()
                self?.scheduleRefresh(after: .zero)
            }
        }
    }

    func endHabit(_ state: CoachHabitState) {
        guard let database, let id = state.habit.id else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try database.endCoachHabit(id: id)
            } catch {
                Logger.database.error("Coach couldn't end a habit: \(error.localizedDescription)")
            }
            await MainActor.run {
                self?.invalidateMonthCache()
                self?.scheduleRefresh(after: .zero)
            }
        }
    }

    /// Files an app under a way of talking, or switches it off, which also
    /// forgets what Coach counted in it.
    func setRule(_ rule: CoachAppRule, for app: CoachAppUsage) {
        let builtIn = CoachAppCatalog.builtInMode(bundleID: app.bundleID, appName: app.appName)
        let stored: CoachAppRule? = rule.rawValue == builtIn.rawValue ? nil : rule
        invalidateMonthCache()
        CoachPreferences.setRule(stored, forKey: app.key)
        if rule == .off, let database {
            let key = app.key
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try database.deleteCoachMetrics(forKeys: [key])
                } catch {
                    Logger.database.error("Coach couldn't forget an app: \(error.localizedDescription)")
                }
                await MainActor.run {
                    self?.invalidateMonthCache()
                    self?.scheduleRefresh(after: .zero)
                }
            }
        }
    }

    /// A recent real dictation picked as a high-value 30-second Redo.
    struct RedoCandidate: Identifiable, Equatable {
        let quote: CoachQuote
        let skill: CoachSkill
        let reason: String
        var id: Int64 { quote.id }
    }

    // MARK: Practice

    /// Returns up to `limit` recent dictations that are worth redoing aloud
    /// (fillers, wordy sentences, or recent AI/People prompts), fetched off main.
    func recentRedoCandidates(limit: Int = 3) async -> [RedoCandidate] {
        guard let database, !recentInputs.isEmpty else { return [] }
        let overrides = CoachPreferences.overrides
        let candidates: [(id: Int64, skill: CoachSkill, reason: String)] = recentInputs
            .reversed()
            .filter { $0.measures.words >= 12 }
            .compactMap { input -> (id: Int64, skill: CoachSkill, reason: String, priority: Int)? in
                guard let mode = CoachAppCatalog.mode(bundleID: input.bundleID, appName: input.appName, overrides: overrides) else {
                    return nil
                }
                let track = CoachTrack.track(for: mode)
                let skill = snapshot?.currentSkill(in: track) ?? track.skills[0]
                let fillers = input.measures.umUh + input.measures.phraseFillers
                let avgSentence = input.measures.sentenceLengths.isEmpty
                    ? 0
                    : input.measures.sentenceLengths.reduce(0, +) / input.measures.sentenceLengths.count
                if fillers >= 2 {
                    return (input.id, CoachTrack.delivery.skills.first { $0.check == .counted(.measure(.fillers)) } ?? skill, "\(fillers) fillers · tighten it up", 3)
                }
                if avgSentence >= 24 {
                    return (input.id, CoachTrack.delivery.skills.first { $0.check == .counted(.measure(.sentences)) } ?? skill, "Long sentences · make it crisp", 2)
                }
                if mode == .ai || mode == .people {
                    return (input.id, skill, "\(skill.title)", 1)
                }
                return nil
            }
            .sorted { $0.priority > $1.priority }
            .prefix(limit)
            .map { ($0.id, $0.skill, $0.reason) }

        guard !candidates.isEmpty else { return [] }
        let ids = candidates.map(\.id)
        let quotes = await Task.detached(priority: .userInitiated) {
            (try? database.fetchCoachQuotes(ids: ids)) ?? [:]
        }.value
        return candidates.compactMap { item in
            guard let quote = quotes[item.id], !quote.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return RedoCandidate(quote: quote, skill: item.skill, reason: item.reason)
        }
    }

    /// Opens a Redo session pre-loaded with a specific real dictation quote.
    func beginRedo(_ skill: CoachSkill, source: CoachQuote, spoken: Bool = true) {
        cancelBackgroundJudging()
        let mode = skill.track.mode ?? snapshot?.busiestMode
        let plan = CoachRepPlan(
            skill: skill,
            kind: .redo,
            spoken: spoken,
            instruction: CoachRepPlanner.instruction(skill: skill, kind: .redo, hasSource: true),
            source: source,
            persona: CoachPreferences.persona(for: mode)
        )
        activeSession?.cancel()
        activeSession = CoachPracticeSession(
            plan: plan,
            database: database,
            progress: snapshot?.progress(skill),
            usualSummary: snapshot?.shape(for: mode).nowSummary
        )
    }

    /// Maps a habit target back to its best concrete practice skill.
    func skill(for target: CoachHabitTarget, mode: CoachMode?) -> CoachSkill {
        switch target {
        case .measure(let measure):
            return CoachTrack.skill(for: .measure(measure), mode: mode)
        case .question(let question):
            return CoachTrack.skill(for: .question(question), mode: mode)
        }
    }

    /// Starts a live voice roleplay scene tailored to the user's own scenario.
    func beginCustomScene(situation: String, track: CoachTrack = .messages) {
        let trimmed = situation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        beginScene(CoachScene.custom(situation: trimmed, track: track))
    }

    /// Sets up a rep and opens it in the Studio.
    func beginRep(_ skill: CoachSkill, kind: CoachRepKind, spoken: Bool) async {
        cancelBackgroundJudging()
        let overrides = CoachPreferences.overrides
        var kind = kind
        var source: CoachQuote?
        if kind == .redo {
            if let id = CoachRepPlanner.redoSource(skill: skill, inputs: recentInputs, overrides: overrides),
               let database {
                source = await Task.detached(priority: .userInitiated) {
                    try? database.fetchCoachQuotes(ids: [id])[id]
                }.value
            }
            if source == nil {
                kind = .drill
            }
        }
        let mode = skill.track.mode ?? snapshot?.busiestMode
        let plan = CoachRepPlan(
            skill: skill,
            kind: kind,
            spoken: spoken,
            instruction: CoachRepPlanner.instruction(skill: skill, kind: kind, hasSource: source != nil),
            source: source,
            persona: CoachPreferences.persona(for: mode)
        )
        activeSession?.cancel()
        activeSession = CoachPracticeSession(
            plan: plan,
            database: database,
            progress: snapshot?.progress(skill),
            usualSummary: snapshot?.shape(for: mode).nowSummary
        )
    }

    /// The next rep: the same skill, set up another way.
    func nextRep(after plan: CoachRepPlan) async {
        let order: [CoachRepKind] = [.redo, .drill, .timed]
        let next = order[((order.firstIndex(of: plan.kind) ?? 0) + 1) % order.count]
        await beginRep(plan.skill, kind: next, spoken: activeSession?.spoken ?? plan.spoken)
    }

    func endRep() {
        activeSession?.cancel()
        CoachVoice.shared.stop()
        activeSession = nil
    }

    /// Up to `limit` recent dictations in your busiest way of talking, for
    /// comparing judges. Read live; never kept.
    func comparisonSample(limit: Int = 20) -> (question: CoachQuestion, texts: [String]) {
        let mode = snapshot?.busiestMode ?? .ai
        let question: CoachQuestion = CoachTrack.track(for: mode).checks.compactMap {
            if case .judged(let q) = $0 { return q } else { return nil }
        }.first ?? .taskFirst
        let overrides = CoachPreferences.overrides
        let ids = Array(recentInputs.reversed().filter { input in
            input.measures.words >= 12
                && CoachAppCatalog.mode(bundleID: input.bundleID, appName: input.appName, overrides: overrides) == mode
        }.prefix(limit).map(\.id))
        let quotes = (try? database?.fetchCoachQuotes(ids: ids)) ?? [:]
        let texts = ids.compactMap { quotes[$0]?.text }
        return (question, texts)
    }

    // MARK: Scenes

    func beginScene(_ scene: CoachScene) {
        cancelBackgroundJudging()
        activeSession?.cancel()
        activeSession = nil
        activeScene?.cancel()
        let track = scene.track
        let skill = snapshot?.currentSkill(in: track) ?? track.skills[0]
        let mode = track.mode ?? snapshot?.busiestMode
        activeScene = CoachSceneSession(
            scene: scene,
            skill: skill,
            persona: CoachPreferences.persona(for: mode),
            database: database,
            usual: snapshot?.progress(skill).usual
        )
    }

    func endScene() {
        activeScene?.cancel()
        CoachVoice.shared.stop()
        activeScene = nil
    }

    // MARK: Month report

    /// The report for the calendar month holding `date`, worked out off the
    /// main thread from the stored counts, reps and answers, and cached until
    /// underlying Coach data changes.
    func monthReport(for date: Date) async -> CoachMonthReport? {
        guard let database else { return nil }
        let comps = Calendar.current.dateComponents([.year, .month], from: date)
        let judgeModel = CoachModels.current().judgeModel
        let cacheKey = "\(comps.year ?? 0)-\(comps.month ?? 0)-\(judgeModel)"
        if let cached = monthReportCache[cacheKey] {
            return cached
        }
        let generation = monthCacheGeneration
        let overrides = CoachPreferences.overrides
        let report = try? await Task.detached(priority: .userInitiated) {
            let calendar = Calendar.current
            let monthInterval = calendar.dateInterval(of: .month, for: date)
            let previousStart = monthInterval.flatMap { calendar.date(byAdding: .month, value: -1, to: $0.start) }
            let habits = try database.fetchCoachHabits()
            let hasOverlappingHabit = monthInterval.map { interval in
                habits.contains { $0.startedAt < interval.end && ($0.endedAt ?? .distantFuture) >= interval.start }
            } ?? true
            // Without overlapping habits (which need up to 20 pre-habit samples
            // of arbitrary age), only the target month + previous month are needed.
            let since = hasOverlappingHabit ? nil : previousStart
            let inputs = try database.fetchCoachInputs(since: since, before: monthInterval?.end)
            let firstInputDate = since != nil ? try database.fetchFirstCoachInputDate() : nil
            return CoachMonthReportBuilder.build(
                month: date,
                inputs: inputs,
                habits: habits,
                reps: try database.fetchCoachReps(),
                scores: try database.fetchCoachJudgementScores(model: judgeModel),
                overrides: overrides,
                quotes: { ids in (try? database.fetchCoachQuotes(ids: ids)) ?? [:] },
                firstInputDate: firstInputDate
            )
        }.value
        if let report, generation == monthCacheGeneration {
            monthReportCache[cacheKey] = report
        }
        return report
    }

    // MARK: Evaluation

    fileprivate func scheduleRefresh(after delay: Duration = .milliseconds(600)) {
        debounce?.cancel()
        debounce = Task { @MainActor [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await self?.evaluate()
        }
    }

    private func evaluate() async {
        guard let database else { return }
        guard CoachPreferences.isEnabled else {
            hasLoaded = true
            CoachDigest.update(nil)
            return
        }
        if isEvaluating {
            needsAnotherPass = true
            return
        }
        isEvaluating = true
        defer { isEvaluating = false }

        repeat {
            needsAnotherPass = false
            guard CoachPreferences.isEnabled else {
                hasLoaded = true
                CoachDigest.update(nil)
                return
            }

            let overrides = CoachPreferences.overrides
            let offKeys = CoachPreferences.offKeys
            let judgeModel = CoachModels.current().judgeModel
            do {
                let built = try await Task.detached(priority: .utility) {
                    try CoachIndexer.catchUp(database: database, skippingKeys: offKeys)
                    let inputs = try database.fetchCoachInputs()
                    let habits = try database.fetchCoachHabits()
                    let apps = try database.fetchCoachApps()
                    let reps = try database.fetchCoachReps()
                    let scores = try database.fetchCoachJudgementScores(model: judgeModel)
                    let judgements = scores.mapValues { $0.mapValues { $0 == JudgeAnswer.yes.points } }
                    let snapshot = CoachSnapshotBuilder.build(
                        inputs: inputs,
                        habits: habits,
                        apps: apps,
                        overrides: overrides,
                        reps: reps,
                        judgements: judgements,
                        axisJudgements: scores,
                        quotes: { ids in (try? database.fetchCoachQuotes(ids: ids)) ?? [:] }
                    )
                    let since = Date().addingTimeInterval(-21 * 86_400)
                    let shapeStart = Date().addingTimeInterval(-Double(CoachShape.days * 2 + 1) * 86_400)
                    let samples: [DatedMeasures] = inputs.compactMap { input in
                        guard input.createdAt >= shapeStart,
                              let mode = CoachAppCatalog.mode(bundleID: input.bundleID, appName: input.appName, overrides: overrides) else { return nil }
                        return DatedMeasures(id: input.id, createdAt: input.createdAt, mode: mode, measures: input.measures)
                    }
                    return (snapshot, inputs.filter { $0.createdAt >= since }, samples)
                }.value
                recentInputs = built.1
                shapeSamples = built.2
                if built.0 != snapshot {
                    snapshot = built.0
                    invalidateMonthCache()
                }
                // The phone sees it with the Mac's next summary.
                CoachDigest.update(CoachDigest.make(from: built.0))
            } catch {
                Logger.database.error("Coach evaluation failed: \(error.localizedDescription)")
            }
            hasLoaded = true
        } while needsAnotherPass

        // A first judge check takes a while; the snapshot doesn't wait for it.
        Task { [weak self] in await self?.refreshJudgeState() }
        judgeInBackground()
    }
}

// MARK: - The judge check

extension CoachCenter {
    /// Works out the judge's state, and checks the judge in use the first
    /// time it's seen with these examples.
    func refreshJudgeState() async {
        guard !isCheckingJudges else { return }
        let setup = CoachModels.current()
        guard let installed = await CoachModels.installed(setup) else {
            judgeState = .noServer
            return
        }
        guard installed.contains(setup.judgeModel) else {
            judgeState = .notInstalled(setup.judgeModel)
            return
        }
        if let grade = CoachPreferences.judgeGrade(for: setup.judgeModel) {
            judgeState = grade.passes ? .passed(grade) : .failed(grade)
        } else {
            await checkJudges([setup.judgeModel])
        }
    }

    /// Grades each model in turn on the judge check, keeping every grade.
    /// Unless the person chose models, the best that passes is used next.
    func checkJudges(_ models: [String]) async {
        guard !isCheckingJudges, !models.isEmpty else { return }
        isCheckingJudges = true
        let setup = CoachModels.current()
        for model in models {
            judgeState = .checking(model: model, done: 0, total: CoachCalibration.examples.count)
            let grade = await CoachModels.grade(model: model, setup: setup) { done, total in
                Task { @MainActor [weak self] in
                    guard let self, case .checking(let current, _, _) = self.judgeState, current == model else { return }
                    self.judgeState = .checking(model: model, done: done, total: total)
                }
            }
            CoachPreferences.saveJudgeGrade(grade)
        }
        isCheckingJudges = false
        await refreshJudgeState()
        scheduleRefresh()
    }
}

// MARK: - Background judging

extension CoachCenter {
    /// Asks the judge about real dictations: first for habits on judged
    /// skills (the 20 before each started and every one since), then to fill
    /// the judged axes of the voice shape. At most 10 a pass and 40 a day,
    /// only while the server is up and Coach is idle, each answer cached.
    func cancelBackgroundJudging() {
        backgroundJudgeTask?.cancel()
        backgroundJudgeTask = nil
    }

    func judgeInBackground() {
        guard !isJudging, let database, let snapshot, activeSession == nil, activeScene == nil else { return }
        let judged = snapshot.habits.compactMap { state -> (CoachQuestion, CoachMode?, Date)? in
            if case .question(let q) = state.target { return (q, state.mode, state.habit.startedAt) }
            return nil
        }
        let samples = shapeSamples
        let modes = CoachMode.shaped.sorted { (snapshot.recentByMode[$0] ?? 0) > (snapshot.recentByMode[$1] ?? 0) }
        let overrides = CoachPreferences.overrides
        let inputs = recentInputs
        isJudging = true
        backgroundJudgeTask = Task.detached(priority: .background) { [weak self] in
            let setup = CoachModels.current()
            var asked = 0
            defer { Task { @MainActor [weak self] in self?.finishJudgingPass(asked: asked) } }
            guard !Task.isCancelled,
                  CoachModels.judgeTrusted(setup),
                  await CoachModels.installed(setup)?.contains(setup.judgeModel) == true else { return }
            let dayStart = Calendar.current.startOfDay(for: Date())
            let budget = min(10, 40 - ((try? database.countCoachJudgements(since: dayStart)) ?? 40))
            guard budget > 0, !Task.isCancelled else { return }
            let known = (try? database.fetchCoachJudgementScores(model: setup.judgeModel)) ?? [:]

            var queue: [(question: CoachQuestion, id: Int64)] = []
            for (question, mode, startedAt) in judged {
                let inMode = inputs.filter { input in
                    guard input.measures.words >= CoachShapeJudging.minimumWords,
                          let m = CoachAppCatalog.mode(bundleID: input.bundleID, appName: input.appName, overrides: overrides) else { return false }
                    return mode == nil || m == mode
                }
                let before = inMode.filter { $0.createdAt < startedAt }.suffix(HabitJudge.window)
                let since = inMode.filter { $0.createdAt >= startedAt }
                // Newest first since the start, then the baseline.
                queue += (Array(since.reversed()) + Array(before.reversed())).map { (question, $0.id) }
            }
            queue += CoachShapeJudging.queue(samples, modes: modes, known: known, now: Date())

            var seen: Set<String> = []
            for item in queue where known[item.question]?[item.id] == nil {
                guard !Task.isCancelled, asked < budget else { return }
                guard seen.insert("\(item.question.rawValue)-\(item.id)").inserted,
                      let text = try? database.fetchCoachText(id: item.id),
                      let verdict = await CoachModels.judge(item.question, text: text, context: nil, setup: setup) else { continue }
                guard !Task.isCancelled else { return }
                try? database.saveCoachJudgement(transcriptionId: item.id, question: item.question, model: setup.judgeModel, answer: verdict.answer, confidence: verdict.confidence)
                asked += 1
            }
        }
    }

    fileprivate func finishJudgingPass(asked: Int) {
        isJudging = false
        backgroundJudgeTask = nil
        if asked > 0 {
            invalidateMonthCache()
            scheduleRefresh()
        }
    }
}

/// Counts dictations that have no counts yet, newest first, in batches.
nonisolated enum CoachIndexer {
    static let batchSize = 500

    static func catchUp(database: DatabaseManager, skippingKeys: Set<String>) throws {
        while true {
            let batch = try database.fetchCoachBacklog(skippingKeys: skippingKeys, limit: batchSize)
            guard !batch.isEmpty else { return }
            let counted = batch.map { (id: $0.id, measures: DictationMeasures(measuring: $0.dictation)) }
            try database.saveCoachMetrics(counted)
            if batch.count < batchSize { return }
        }
    }
}
