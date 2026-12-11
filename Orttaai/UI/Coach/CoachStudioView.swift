// CoachStudioView.swift
// Orttaai
//
// Studio: today's rep and where each track left off. Starting one opens the
// rep full screen, by voice or by typing.

import CoachCore
import SwiftUI

struct CoachStudioView: View {
    let snapshot: CoachSnapshot
    var onOpenSettings: () -> Void = {}
    @ObservedObject private var center = CoachCenter.shared
    @State private var customSituation = ""
    @State private var selectedTrack: CoachTrack?
    @State private var repKind: CoachRepKind = .drill
    @State private var redoCandidates: [CoachCenter.RedoCandidate] = []

    private var track: CoachTrack { selectedTrack ?? snapshot.todaysSkill.track }

    var body: some View {
        CoachPage(eyebrow: "Practice", title: "Scenes & drills") {
            Button(action: onOpenSettings) {
                Label("Coaches & models", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(CoachSecondaryButtonStyle())
        } content: {
            section("Live voice scenes", subtitle: "Rehearse a real conversation or pick a preset partner") {
                customSceneBar
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 12)], spacing: 12) {
                    ForEach(CoachScene.all) { scene in
                        sceneTile(scene)
                    }
                }
            }
            if !redoCandidates.isEmpty {
                section("Redo your recent dictations", subtitle: "Real moments from your workday, said cleaner") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 12)], spacing: 12) {
                        ForEach(redoCandidates) { candidate in
                            redoTile(candidate)
                        }
                    }
                }
            }
            skillsSection
        }
        .task(id: snapshot.dictations) {
            redoCandidates = await center.recentRedoCandidates(limit: 3)
        }
    }

    private func section(_ title: String, subtitle: String? = nil, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
                if let subtitle {
                    Text(subtitle)
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                }
            }
            content()
        }
    }

    private var customSceneBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 26))
                .foregroundStyle(Color.Orttaai.accent)
            TextField("Rehearse anything — e.g. \"Push back on adding scope before Friday\"…", text: $customSituation)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .foregroundStyle(CoachStyle.ink)
                .onSubmit { launchCustomScene() }
            Button("Rehearse") { launchCustomScene() }
                .buttonStyle(CoachPrimaryButtonStyle(compact: true))
                .disabled(customSituation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .coachSurface(CoachStyle.warm, border: CoachStyle.warmBorder)
    }

    private func launchCustomScene() {
        let trimmed = customSituation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        customSituation = ""
        center.beginCustomScene(situation: trimmed, track: track)
    }

    /// Every scene card is the same size: one line each for the title, the
    /// partner and the goal. The full text is in the tooltip and VoiceOver.
    private func sceneTile(_ scene: CoachScene) -> some View {
        let role = scene.partnerRole.prefix(1).lowercased() + scene.partnerRole.dropFirst()
        let partner = "\(scene.partnerName), \(role)"
        let shortPartner = "\(scene.partnerName), \(role.split(separator: ",").first.map(String.init) ?? role)"
        return Button {
            center.beginScene(scene)
        } label: {
            HStack(alignment: .center, spacing: 14) {
                Text(String(scene.partnerName.prefix(1)))
                    .font(CoachStyle.display(18))
                    .foregroundStyle(CoachStyle.ink)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color.orttaai(light: "C9DBF0", dark: "3E5F82")))
                VStack(alignment: .leading, spacing: 2) {
                    Text(scene.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(CoachStyle.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text(shortPartner)
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                        .lineLimit(1)
                    Text(scene.goal)
                        .font(.system(size: 13))
                        .foregroundStyle(CoachStyle.ink2)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink3)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .coachSurface()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(scene.title) — \(partner). \(scene.goal)")
        .accessibilityLabel("Scene: \(scene.title), with \(partner). Goal: \(scene.goal)")
    }

    private func redoTile(_ candidate: CoachCenter.RedoCandidate) -> some View {
        let when = candidate.quote.createdAt.formatted(.relative(presentation: .named))
        let meta = candidate.quote.appName.map { "\($0) · \(when)" } ?? when
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(meta)
                    .font(.system(size: 12))
                    .foregroundStyle(CoachStyle.ink3)
                Spacer()
                Text(candidate.reason)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CoachStyle.warmInk)
                    .lineLimit(1)
            }
            Text("“\(candidate.quote.text)”")
                .font(.system(size: 14))
                .foregroundStyle(CoachStyle.ink)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack {
                Text(candidate.skill.title)
                    .font(.system(size: 12))
                    .foregroundStyle(CoachStyle.ink3)
                Spacer()
                Button {
                    center.beginRedo(candidate.skill, source: candidate.quote, spoken: true)
                } label: {
                    Label("Redo", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(CoachSecondaryButtonStyle(compact: true))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 144, alignment: .topLeading)
        .coachSurface()
    }

    private var skillsSection: some View {
        let current = snapshot.currentSkill(in: track)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Focused skills")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(CoachStyle.ink)
                    Text("Pick any skill for a 60-second rep — speak or switch to typing inside.")
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                }
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    ForEach(CoachRepKind.practice, id: \.self) { kind in
                        let on = repKind == kind
                        Button {
                            repKind = kind
                        } label: {
                            Text(kind.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(on ? Color.orttaai(light: "FFFFFF", dark: "1B1917") : CoachStyle.ink2)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(on ? Color.Orttaai.accent : .clear))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(CoachStyle.surfaceRaised))
            }
            HStack(spacing: 8) {
                ForEach(CoachTrack.allCases) { item in
                    let on = item == track
                    let mastered = snapshot.masteredCount(in: item)
                    Button {
                        selectedTrack = item
                    } label: {
                        HStack(spacing: 6) {
                            Text(item.title)
                                .font(.system(size: 13, weight: .semibold))
                            if mastered > 0 {
                                Text("\(mastered)/\(item.skills.count)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(on ? Color.orttaai(light: "FFFFFF", dark: "1B1917").opacity(0.8) : CoachStyle.ink3)
                            }
                        }
                        .foregroundStyle(on ? Color.orttaai(light: "FFFFFF", dark: "1B1917") : CoachStyle.ink2)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(Capsule().fill(on ? Color.Orttaai.accent : CoachStyle.surface))
                        .overlay(Capsule().stroke(on ? .clear : CoachStyle.line, lineWidth: 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            VStack(spacing: 8) {
                ForEach(track.skills) { skill in
                    skillRow(skill, isRecommended: skill == current)
                }
            }
        }
    }

    private func skillRow(_ skill: CoachSkill, isRecommended: Bool) -> some View {
        let progress = snapshot.progress(skill)
        let due = progress.reviewDue(now: snapshot.builtAt)
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(skill.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(CoachStyle.ink)
                    if isRecommended {
                        CoachTag(text: "Up next", color: CoachStyle.warmInk)
                    } else if due {
                        CoachTag(text: "Review", color: CoachStyle.warmInk)
                    } else if progress.mastered {
                        CoachTag(text: "Mastered", color: CoachStyle.gain)
                    }
                }
                Text(skill.why)
                    .font(CoachStyle.label)
                    .foregroundStyle(CoachStyle.ink3)
                    .lineLimit(1)
            }
            Spacer(minLength: 10)
            HStack(spacing: 5) {
                ForEach(0..<CoachScore.repsToMaster, id: \.self) { idx in
                    Circle()
                        .fill(idx < progress.strongReps ? Color.Orttaai.accent : CoachStyle.wash(0.12))
                        .frame(width: 8, height: 8)
                }
            }
            .accessibilityLabel("\(min(progress.strongReps, CoachScore.repsToMaster)) of \(CoachScore.repsToMaster) strong reps")
            if isRecommended {
                Button("Start") {
                    Task { await center.beginRep(skill, kind: repKind, spoken: true) }
                }
                .buttonStyle(CoachPrimaryButtonStyle(compact: true))
            } else {
                Button("Start") {
                    Task { await center.beginRep(skill, kind: repKind, spoken: true) }
                }
                .buttonStyle(CoachSecondaryButtonStyle(compact: true))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .coachSurface(isRecommended ? CoachStyle.warm : CoachStyle.surface, border: isRecommended ? CoachStyle.warmBorder : CoachStyle.line)
    }
}

/// A rep, full screen: what to do, then doing it, then the reveal.
struct CoachSessionView: View {
    @ObservedObject var session: CoachPracticeSession
    @ObservedObject private var center = CoachCenter.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            Group {
                switch session.phase {
                case .revealed(let result):
                    CoachRevealView(
                        result: result,
                        onAgain: { session.again() },
                        onNext: { Task { await center.nextRep(after: result.plan) } },
                        onDone: { center.endRep() }
                    )
                case .scoring(let message):
                    VStack(spacing: 14) {
                        ProgressView().controlSize(.regular)
                        Text(message)
                            .font(.system(size: 15))
                            .foregroundStyle(CoachStyle.ink2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed(let message):
                    VStack(spacing: 16) {
                        Text(message)
                            .font(.system(size: 17))
                            .foregroundStyle(CoachStyle.ink)
                            .multilineTextAlignment(.center)
                        Button("Try again") { session.again() }
                            .buttonStyle(CoachPrimaryButtonStyle())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready, .recording:
                    if session.spoken {
                        ViewThatFits(in: .vertical) {
                            doing
                            ScrollView(showsIndicators: false) {
                                doing.padding(.vertical, 24)
                            }
                        }
                    } else {
                        // Avoid ViewThatFits double-measuring TextEditor on every keystroke.
                        doing.padding(.vertical, 8)
                    }
                }
            }
        }
        .padding(.horizontal, 40)
        .padding(.top, 24)
        .padding(.bottom, 30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(alignment: .center) {
            Circle()
                .fill(RadialGradient(colors: [Color.Orttaai.accent.opacity(0.14), .clear], center: .center, startRadius: 0, endRadius: 300))
                .frame(width: 600, height: 600)
                .offset(y: 60)
                .accessibilityHidden(true)
        }
        .background(Color.orttaai(light: "F5F3F0", dark: "121113"))
        .onExitCommand { center.endRep() }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Button { center.endRep() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(CoachStyle.wash(0.05)))
                    .overlay(Circle().stroke(CoachStyle.wash(0.14), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Leave practice")
            Spacer()
            Text("\(session.plan.skill.title) · \(session.plan.kind.title)")
                .font(.system(size: 14))
                .foregroundStyle(CoachStyle.ink3)
            Spacer()
            if session.phase == .ready && session.canType {
                HStack(spacing: 4) {
                    modeButton("Speak", on: session.spoken) { session.spoken = true }
                    modeButton("Type", on: !session.spoken) { session.spoken = false }
                }
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(CoachStyle.wash(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(CoachStyle.wash(0.08), lineWidth: 1))
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
        }
    }

    private func modeButton(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(on ? Color.orttaai(light: "FFFFFF", dark: "1B1917") : CoachStyle.ink2)
                .padding(.horizontal, 18)
                .frame(height: 36)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(on ? Color.Orttaai.accent : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Doing the rep

    private var doing: some View {
        VStack(spacing: 22) {
            brief
            if session.spoken {
                speaking
            } else {
                typing
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var brief: some View {
        VStack(spacing: 10) {
            if let source = session.plan.source {
                Text(sourceLabel(source))
                    .font(CoachStyle.label)
                    .foregroundStyle(CoachStyle.ink3)
                Text("“\(source.text)”")
                    .font(.system(size: 17))
                    .foregroundStyle(Color.orttaai(light: "5E5A55", dark: "B9B5AF"))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
            }
            Text(session.plan.instruction)
                .font(CoachStyle.display(30))
                .foregroundStyle(CoachStyle.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, session.plan.source == nil ? 30 : 8)
        }
        .frame(maxWidth: 880)
    }

    private func sourceLabel(_ quote: CoachQuote) -> String {
        let when = quote.createdAt.formatted(.dateTime.month(.abbreviated).day())
        if let app = quote.appName, !app.isEmpty { return "You said, to \(app) · \(when)" }
        return "You said · \(when)"
    }

    @ViewBuilder
    private var speaking: some View {
        let recording: Bool = { if case .recording = session.phase { return true } else { return false } }()
        let limit = Double(session.plan.kind.timeLimitSeconds)
        VStack(spacing: 22) {
            Spacer(minLength: 0)
            Button {
                if recording {
                    Task { await session.finishRecording() }
                } else {
                    session.startRecording()
                }
            } label: {
                ZStack {
                    Circle().stroke(CoachStyle.wash(0.07), lineWidth: 4).frame(width: 280, height: 280)
                    if recording {
                        Circle()
                            .trim(from: 0, to: min(1, session.elapsed / limit))
                            .stroke(Color.Orttaai.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 280, height: 280)
                    }
                    Circle().stroke(Color.Orttaai.accent.opacity(0.22), lineWidth: 1.5)
                        .frame(width: 200, height: 200)
                        .scaleEffect(1 + CGFloat(session.level) * 0.25)
                        .animation(.easeOut(duration: 0.06), value: session.level)
                    Circle().stroke(Color.Orttaai.accent.opacity(0.35), lineWidth: 1.5)
                        .frame(width: 170, height: 170)
                        .scaleEffect(1 + CGFloat(session.level) * 0.18)
                        .animation(.easeOut(duration: 0.06), value: session.level)
                    Circle().fill(Color.Orttaai.accent).frame(width: 140, height: 140)
                    Image(systemName: recording ? "stop.fill" : "mic.fill")
                        .font(.system(size: 40, weight: .medium))
                        .foregroundStyle(Color.orttaai(light: "FFFFFF", dark: "1B1917"))
                }
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recording ? "Finish and reveal" : "Start speaking")
            .keyboardShortcut(.space, modifiers: [])
            Text(recording ? "\(timeText(session.elapsed)) of \(timeText(limit))" : "Press to start, or the space bar")
                .font(.system(size: 15))
                .foregroundStyle(CoachStyle.ink2)
                .monospacedDigit()
            Spacer(minLength: 0)
            HStack(spacing: 14) {
                if recording {
                    Button("Start over") { session.again() }
                        .buttonStyle(CoachSecondaryButtonStyle())
                    Button("Finish and reveal") { Task { await session.finishRecording() } }
                        .buttonStyle(CoachPrimaryButtonStyle())
                } else {
                    Text("Coach stays quiet until you finish.")
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                }
            }
        }
    }

    private var typing: some View {
        PracticeTypingComposerView(
            drillLabel: session.plan.skill.drill,
            initialText: session.typed,
            canSubmit: session.phase == .ready,
            onSaveDraft: { session.typed = $0 },
            onSubmit: { text in
                session.typed = text
                Task { await session.submitTyped() }
            }
        )
    }

    private func timeText(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Self-contained typed practice composer: isolates per-keystroke state,
/// focuses automatically on appear, and counts words/sentences in O(N) without
/// allocating `Array(text)` or invalidating `CoachSessionView`.
private struct PracticeTypingComposerView: View {
    let drillLabel: String
    let canSubmit: Bool
    let onSaveDraft: (String) -> Void
    let onSubmit: (String) -> Void

    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(
        drillLabel: String,
        initialText: String,
        canSubmit: Bool,
        onSaveDraft: @escaping (String) -> Void,
        onSubmit: @escaping (String) -> Void
    ) {
        self.drillLabel = drillLabel
        self.canSubmit = canSubmit
        self.onSaveDraft = onSaveDraft
        self.onSubmit = onSubmit
        _draft = State(initialValue: initialText)
    }

    var body: some View {
        let counts = Self.quickCounts(draft)
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                chip("\(counts.words) \(counts.words == 1 ? "word" : "words")")
                chip("\(counts.sentences) \(counts.sentences == 1 ? "sentence" : "sentences")")
                chip(drillLabel)
            }
            TextEditor(text: $draft)
                .font(.system(size: 20, weight: .medium))
                .scrollContentBackground(.hidden)
                .focused($isFocused)
                .padding(24)
                .frame(maxWidth: 860, minHeight: 160, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(Color.orttaai(light: "FFFFFF", dark: "1D1C1F")))
                .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(CoachStyle.wash(0.10), lineWidth: 1))
                .accessibilityLabel("Your attempt")
            HStack(spacing: 16) {
                Text("Typed reps score what you wrote. Press ⌘↩ to reveal.")
                    .font(CoachStyle.label)
                    .foregroundStyle(CoachStyle.ink3)
                Button("Reveal") {
                    guard canSubmit, counts.words >= 3 else { return }
                    onSubmit(draft)
                }
                .buttonStyle(CoachPrimaryButtonStyle())
                .disabled(!canSubmit || counts.words < 3)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .onAppear { isFocused = true }
        .onDisappear { onSaveDraft(draft) }
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(CoachStyle.ink2)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(Capsule().fill(CoachStyle.wash(0.06)))
            .overlay(Capsule().stroke(CoachStyle.wash(0.10), lineWidth: 1))
    }

    /// Single-pass UTF-8 word and sentence count without `Array(text)` allocation.
    private static func quickCounts(_ text: String) -> (words: Int, sentences: Int) {
        var words = 0
        var sentences = 0
        var inWord = false
        var sentenceHasWord = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                if !inWord {
                    words += 1
                    inWord = true
                    sentenceHasWord = true
                }
            } else if inWord && (scalar == "'" || scalar == "\u{2019}") {
                // Contractions/possessives stay inside the current word; standalone apostrophes don't start one.
                continue
            } else {
                inWord = false
                if (scalar == "." || scalar == "?" || scalar == "!" || scalar == "\n"), sentenceHasWord {
                    sentences += 1
                    sentenceHasWord = false
                }
            }
        }
        if sentenceHasWord { sentences += 1 }
        return (words, sentences)
    }
}
