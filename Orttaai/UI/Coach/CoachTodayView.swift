// CoachTodayView.swift
// Orttaai
//
// Coach's action-first home: launch today's rep (or swap it), rehearse a real
// upcoming conversation live by voice, redo a recent rough dictation, and act
// directly on your active habit or weakest signal.

import CoachCore
import SwiftUI

struct CoachTodayView: View {
    let snapshot: CoachSnapshot
    let onShowPractice: () -> Void
    let onShowProgress: () -> Void
    let onOpenSettings: () -> Void

    @ObservedObject private var center = CoachCenter.shared
    @State private var skillOffset = 0
    @State private var customSituation = ""
    @State private var redoCandidates: [CoachCenter.RedoCandidate] = []
    @State private var redoIndex = 0

    private var activeSkill: CoachSkill {
        guard skillOffset > 0 else { return snapshot.todaysSkill }
        let ordered = CoachTrack.allCases.map { snapshot.currentSkill(in: $0) }
        let baseIndex = ordered.firstIndex(of: snapshot.todaysSkill) ?? 0
        return ordered[(baseIndex + skillOffset) % ordered.count]
    }

    private var activeKind: CoachRepKind {
        skillOffset == 0 ? snapshot.todaysKind : .drill
    }

    private var weakestSignal: (mode: CoachMode, axis: CoachAxis, score: Double)? {
        let mode = snapshot.busiestMode
        let shape = snapshot.shape(for: mode)
        guard let lowest = shape.nowAxes.min(by: { $0.value < $1.value }) else { return nil }
        return (mode, lowest.key, lowest.value)
    }

    var body: some View {
        CoachPage(eyebrow: "Coach", title: CoachCopy.greeting(for: snapshot.builtAt)) {
            Button(action: onOpenSettings) {
                Label("Coaches & models", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(CoachSecondaryButtonStyle())
        } content: {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 20) {
                    leftColumn.frame(minWidth: 390, idealWidth: 520, maxWidth: .infinity)
                    rightColumn.frame(minWidth: 330, idealWidth: 440, maxWidth: .infinity)
                }
                VStack(spacing: 20) {
                    leftColumn
                    rightColumn
                }
            }
        }
        .task(id: snapshot.dictations) {
            let picks = await center.recentRedoCandidates(limit: 4)
            redoCandidates = picks
            if redoIndex >= picks.count { redoIndex = 0 }
        }
    }

    // MARK: Left column — primary spoken actions

    private var leftColumn: some View {
        VStack(spacing: 18) {
            todaysRepCard
            quickRehearseCard
        }
    }

    private var todaysRepCard: some View {
        let skill = activeSkill
        let kind = activeKind
        let persona = CoachPreferences.persona(for: skill.track.mode ?? snapshot.busiestMode)
        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                CoachEyebrow(text: "Today's rep")
                Text("· \(skill.track.title) · \(kind.title)")
                    .font(CoachStyle.label)
                    .foregroundStyle(Color.orttaai(light: "6B5532", dark: "C9B79B"))
                Spacer()
                Button {
                    skillOffset += 1
                } label: {
                    Label("Swap", systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(CoachStyle.warmInk)
                }
                .buttonStyle(.plain)
                .help("Pick a different skill for today's rep")
            }
            HStack(alignment: .top, spacing: 14) {
                CoachPersonaGlyph(persona: persona, size: 46)
                Text("“\(CoachCopy.repIntro(persona, skill: skill, kind: kind))”")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(skill.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(CoachStyle.ink)
                    Text(skill.why)
                        .font(CoachStyle.label)
                        .foregroundStyle(Color.orttaai(light: "6B5532", dark: "C9B79B"))
                        .lineLimit(2)
                }
                Spacer(minLength: 10)
                Button {
                    Task { await center.beginRep(skill, kind: kind, spoken: true) }
                } label: {
                    Label("Start rep", systemImage: "mic.fill")
                }
                .buttonStyle(CoachPrimaryButtonStyle())
            }
        }
        .padding(26)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .coachSurface(CoachStyle.warm, border: CoachStyle.warmBorder)
    }

    private var quickRehearseCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    CoachEyebrow(text: "Rehearse live")
                    Text("Talk through a real conversation before it happens")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(CoachStyle.ink)
                }
                Spacer()
                Button("All scenes →", action: onShowPractice)
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.Orttaai.accent)
            }
            HStack(spacing: 10) {
                TextField("e.g. Tell a client Friday's launch slips to Monday…", text: $customSituation)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(CoachStyle.ink)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(CoachStyle.surfaceRaised))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(CoachStyle.line, lineWidth: 1))
                    .onSubmit { launchCustomScene() }
                Button {
                    launchCustomScene()
                } label: {
                    Label("Rehearse", systemImage: "waveform")
                }
                .buttonStyle(CoachPrimaryButtonStyle(compact: true))
                .disabled(customSituation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            HStack(spacing: 8) {
                ForEach(Array(CoachScene.all.prefix(3))) { scene in
                    Button {
                        center.beginScene(scene)
                    } label: {
                        HStack(spacing: 6) {
                            Text(String(scene.partnerName.prefix(1)))
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(CoachStyle.ink)
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(Color.orttaai(light: "C9DBF0", dark: "3E5F82")))
                            Text(scene.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(CoachStyle.ink2)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(Capsule().fill(CoachStyle.surfaceRaised))
                        .overlay(Capsule().stroke(CoachStyle.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .coachSurface()
    }

    private func launchCustomScene() {
        let trimmed = customSituation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        customSituation = ""
        center.beginCustomScene(situation: trimmed)
    }

    // MARK: Right column — real dictation redo, active habit, weekly pulse

    private var rightColumn: some View {
        VStack(spacing: 16) {
            redoOrCaughtCard
            habitOrFocusCard
            pulseStrip
        }
    }

    @ViewBuilder
    private var redoOrCaughtCard: some View {
        if !redoCandidates.isEmpty {
            let candidate = redoCandidates[redoIndex % redoCandidates.count]
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    CoachEyebrow(text: "Redo a real dictation")
                    Spacer()
                    if redoCandidates.count > 1 {
                        Button("Another") {
                            redoIndex = (redoIndex + 1) % redoCandidates.count
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(CoachStyle.ink3)
                    }
                }
                Text(redoMeta(candidate))
                    .font(CoachStyle.label)
                    .foregroundStyle(CoachStyle.ink3)
                Text("“\(candidate.quote.text)”")
                    .font(.system(size: 15))
                    .foregroundStyle(CoachStyle.ink)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(candidate.reason)
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.warmInk)
                    Spacer()
                    Button {
                        center.beginRedo(candidate.skill, source: candidate.quote, spoken: true)
                    } label: {
                        Label("Redo aloud", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(CoachSecondaryButtonStyle(compact: true))
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .coachSurface()
        } else if let caught = snapshot.caught {
            Button(action: onShowProgress) {
                HStack(spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(CoachCopy.caughtLabel(caught.quote))
                            .font(CoachStyle.label)
                            .foregroundStyle(CoachStyle.ink3)
                        Text("“\(caught.quote.text)”")
                            .font(.system(size: 15))
                            .foregroundStyle(CoachStyle.ink)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                    if caught.streak >= 2 {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(caught.streak)")
                                .font(CoachStyle.display(30))
                                .foregroundStyle(CoachStyle.gain)
                            Text("in a row")
                                .font(CoachStyle.label)
                                .foregroundStyle(CoachStyle.ink3)
                        }
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .coachSurface()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func redoMeta(_ candidate: CoachCenter.RedoCandidate) -> String {
        let when = candidate.quote.createdAt.formatted(.relative(presentation: .named))
        if let app = candidate.quote.appName, !app.isEmpty {
            return "In \(app) · \(when)"
        }
        return "Dictated \(when)"
    }

    @ViewBuilder
    private var habitOrFocusCard: some View {
        if let habit = snapshot.habits.first {
            let verdict = habit.verdict
            let matchingSkill = center.skill(for: habit.target, mode: habit.mode)
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 6) {
                    CoachEyebrow(text: "Active habit")
                    Text("· " + CoachFormat.modeLabel(habit.mode))
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                    Spacer()
                    CoachTag(text: verdict.status.title, color: verdict.status.color)
                }
                Text(habit.title)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(CoachFormat.percent(verdict.beforeShare))
                        .font(CoachStyle.display(22))
                        .foregroundStyle(CoachStyle.muted)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 13))
                        .foregroundStyle(CoachStyle.ink3)
                    Text(CoachFormat.percent(verdict.afterShare))
                        .font(CoachStyle.display(34))
                        .foregroundStyle(verdict.status == .working ? CoachStyle.gain : CoachStyle.ink)
                    Text("of dictations")
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                }
                HStack(spacing: 5) {
                    ForEach(0..<HabitJudge.window, id: \.self) { index in
                        if index < verdict.after.count {
                            Circle()
                                .fill(verdict.after[index] ? Color.Orttaai.accent : CoachStyle.wash(0.14))
                                .frame(width: 10, height: 10)
                        } else {
                            Circle()
                                .stroke(CoachStyle.wash(0.2), style: StrokeStyle(lineWidth: 1.2, dash: [2.5, 2.5]))
                                .frame(width: 10, height: 10)
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(verdict.after.filter { $0 }.count) of \(verdict.after.count) dictations met it")
                HStack(spacing: 10) {
                    Text(CoachCopy.progressLine(verdict))
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Button("Practise now") {
                        Task { await center.beginRep(matchingSkill, kind: .redo, spoken: true) }
                    }
                    .buttonStyle(CoachPrimaryButtonStyle(compact: true))
                    Button("Progress →", action: onShowProgress)
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(CoachStyle.ink2)
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .coachSurface()
        } else if let pick = snapshot.suggestions.first {
            let matchingSkill = CoachTrack.skill(for: .measure(pick.measure), mode: pick.mode)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    CoachEyebrow(text: "Biggest opportunity")
                    Text("· " + CoachFormat.modeLabel(pick.mode))
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                    Spacer()
                }
                Text(pick.measure.habitTitle)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(CoachFormat.figure(pick.figure, pick.measure))
                        .font(CoachStyle.display(30))
                        .foregroundStyle(CoachStyle.ink)
                    Text(pick.measure.unit + " right now")
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                }
                HStack(spacing: 10) {
                    Button("Practise now") {
                        Task { await center.beginRep(matchingSkill, kind: .redo, spoken: true) }
                    }
                    .buttonStyle(CoachPrimaryButtonStyle(compact: true))
                    Button("Track as habit") {
                        center.startHabit(pick)
                    }
                    .buttonStyle(CoachSecondaryButtonStyle(compact: true))
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .coachSurface()
        }
    }

    private var pulseStrip: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("This week")
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("\(snapshot.repsThisWeek)")
                            .font(CoachStyle.display(22))
                            .foregroundStyle(CoachStyle.ink)
                        Text(snapshot.repsThisWeek == 1 ? "rep" : "reps")
                            .font(.system(size: 13))
                            .foregroundStyle(CoachStyle.ink3)
                    }
                }
                .frame(width: 96, alignment: .leading)
                HStack {
                    ForEach(snapshot.week) { day in
                        let practised = snapshot.repDays.contains(day.date)
                        VStack(spacing: 5) {
                            Circle()
                                .stroke(
                                    practised ? Color.Orttaai.accent : day.dictated ? Color.Orttaai.accent.opacity(0.32) : CoachStyle.wash(day.isFuture ? 0.08 : 0.14),
                                    style: StrokeStyle(lineWidth: 4, dash: day.isFuture ? [2.5, 4] : [])
                                )
                                .frame(width: 26, height: 26)
                            Text(day.label)
                                .font(.system(size: 11, weight: day.isToday ? .semibold : .regular))
                                .foregroundStyle(day.isToday ? CoachStyle.ink : CoachStyle.ink3)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            Divider().overlay(CoachStyle.line)
            HStack(spacing: 10) {
                if let weak = weakestSignal {
                    let weakSkill = CoachTrack.skill(for: weak.axis, mode: weak.mode)
                    Button {
                        Task { await center.beginRep(weakSkill, kind: .drill, spoken: true) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "scope")
                                .font(.system(size: 12))
                                .foregroundStyle(Color.Orttaai.accent)
                            Text("Sharpen: \(weak.axis.title) (\(Int((weak.score * 100).rounded()))%)")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(CoachStyle.ink)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Start a rep targeting \(weak.axis.title)")
                } else {
                    Text("\(snapshot.dictationsThisWeek) dictations counted this week")
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                }
                Spacer()
                Button("Voice shape →", action: onShowProgress)
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.Orttaai.accent)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .coachSurface()
    }
}

// MARK: - Copy

/// Coach's words, from the numbers.
enum CoachCopy {
    static func greeting(for date: Date) -> String {
        switch Calendar.current.component(.hour, from: date) {
        case 5..<12: return "Good morning."
        case 12..<17: return "Good afternoon."
        default: return "Good evening."
        }
    }

    static func insight(_ shape: CoachShape, recent: Int, judge: CoachJudgeState) -> String {
        if shape.waitsOnJudge { return judgeLine(judge) }
        if !shape.isComplete {
            if recent < CoachSnapshot.fullShapeDictations {
                return "\(recent) of \(CoachSnapshot.fullShapeDictations) dictations so far; your shape fills in."
            }
            let waiting = shape.axes.filter { shape.nowAxes[$0] == nil && !$0.isJudged }.map(\.title)
            if !waiting.isEmpty {
                return "\(ListFormatter.localizedString(byJoining: waiting)) needs a few more dictations."
            }
            return judgeLine(judge)
        }
        if let gain = shape.biggestGain { return "\(gain.title) grew most in 4 weeks" }
        if !shape.thenIsComplete { return "Four weeks from now, you'll see how it moved" }
        return "Holding steady over 4 weeks"
    }

    /// Why the judged points aren't drawn yet.
    static func judgeLine(_ judge: CoachJudgeState) -> String {
        switch judge {
        case .noServer: return "Start Ollama or LM Studio to judge the rest."
        case .notInstalled(let model): return "\(model) isn't installed. Pick a judge in Coaches & models."
        case .checking(let model, _, _): return "Checking whether \(model) can judge fairly…"
        case .failed(let grade): return "\(grade.model) didn't pass the judge check. Try another in Coaches & models."
        case .passed, .unknown: return "Your local model is judging the rest, a few a day."
        }
    }

    /// The coach introducing today's rep, in its own way.
    static func repIntro(_ persona: CoachPersona, skill: CoachSkill, kind: CoachRepKind) -> String {
        let what = skill.title.prefix(1).lowercased() + skill.title.dropFirst()
        let redo = kind == .redo
        switch persona {
        case .mentor: return redo ? "Let's take one of yours and work on \(what)." : "Today, let's work on \(what)."
        case .editor: return "Today: \(what)."
        case .socratic: return "What would change if you focused on \(what) today?"
        case .sergeant: return redo ? "One of yours, redone. Focus: \(what)." : "Today's drill: \(what). No excuses."
        case .peer: return redo ? "Want to redo one of yours? Let's try \(what)." : "Quick one today: \(what)."
        }
    }

    static func progressLine(_ verdict: HabitVerdict) -> String {
        switch verdict.status {
        case .watching:
            if verdict.before.count < HabitJudge.minimumBaseline { return "Building a baseline: \(verdict.sinceCount) dictations so far" }
            return "\(verdict.stillNeeded) more dictations to know"
        case .working: return "It's working on your real dictations"
        case .notMoving: return "Not moving yet. Keep at it."
        }
    }

    static func caughtLabel(_ quote: CoachQuote) -> String {
        let when = quote.createdAt.formatted(.relative(presentation: .named))
        if let app = quote.appName, !app.isEmpty { return "Caught in the wild · \(app), \(when)" }
        return "Caught in the wild · \(when)"
    }
}
