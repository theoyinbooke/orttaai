// CoachProofView.swift
// Orttaai
//
// Progress: interactive voice shape (click any axis to practise it), active
// habit experiments with direct "Practise now" actions, and your monthly
// timeline + share card in one unified destination.

import CoachCore
import SwiftUI

struct CoachProofView: View {
    enum Section: String, CaseIterable, Identifiable {
        case overview
        case month
        var id: String { rawValue }
        var title: String { self == .overview ? "Overview" : "Month" }
    }

    let snapshot: CoachSnapshot
    var onShareWeek: () -> Void = {}
    var onOpenSettings: () -> Void = {}

    @ObservedObject private var center = CoachCenter.shared
    @State private var section: Section = .overview
    @State private var lens: CoachMode?
    @State private var selectedAxis: CoachAxis?

    private var mode: CoachMode { lens ?? snapshot.busiestMode }

    var body: some View {
        if section == .month {
            CoachMonthView { section = .overview }
        } else {
            overview
        }
    }

    private var overview: some View {
        CoachPage(eyebrow: "Progress", title: "Your voice & habits") {
            HStack(spacing: 10) {
                sectionSwitcher
                Button(action: onShareWeek) {
                    Label("Share week", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(CoachSecondaryButtonStyle())
                Button(action: onOpenSettings) {
                    Image(systemName: "slider.horizontal.3")
                }
                .buttonStyle(CoachSecondaryButtonStyle())
                .accessibilityLabel("Coaches and models")
                .help("Coaches & models")
            }
        } content: {
            voiceShapeCard
            habitsSection
        }
    }

    private var sectionSwitcher: some View {
        HStack(spacing: 4) {
            ForEach(Section.allCases) { item in
                let on = item == section
                Button {
                    section = item
                } label: {
                    Text(item.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(on ? Color.orttaai(light: "FFFFFF", dark: "1B1917") : CoachStyle.ink2)
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(on ? Color.Orttaai.accent : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(CoachStyle.surfaceRaised))
    }

    // MARK: Interactive Voice Shape

    private var voiceShapeCard: some View {
        let shape = snapshot.shape(for: mode)
        let recent = snapshot.recentByMode[mode] ?? 0
        let activeAxis = (selectedAxis.flatMap { shape.axes.contains($0) ? $0 : nil })
            ?? shape.nowAxes.min(by: { $0.value < $1.value })?.key
            ?? shape.axes.first
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Text("Voice shape")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(CoachStyle.ink)
                    CoachInfoButton(
                        title: "Voice shape",
                        text: "Six signals from your last 28 days of dictation, compared against the 28 days before (dashed). Click any label on the shape to practise that skill directly."
                    )
                }
                Spacer()
                lensPicker
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 28) {
                    radar(shape: shape, recent: recent, activeAxis: activeAxis)
                        .frame(width: 420, height: 340)
                    axisActionPanel(shape: shape, recent: recent, activeAxis: activeAxis)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                VStack(spacing: 16) {
                    radar(shape: shape, recent: recent, activeAxis: activeAxis)
                        .frame(height: 340)
                    axisActionPanel(shape: shape, recent: recent, activeAxis: activeAxis)
                }
            }
        }
        .padding(22)
        .coachSurface()
    }

    private func radar(shape: CoachShape, recent: Int, activeAxis: CoachAxis?) -> some View {
        ZStack {
            VoiceShapeView(
                shape: shape,
                selectedAxis: activeAxis,
                onSelectAxis: { axis in selectedAxis = axis }
            )
            if shape.nowAxes.isEmpty {
                VStack(spacing: 2) {
                    Text("\(recent)")
                        .font(CoachStyle.display(36))
                        .foregroundStyle(CoachStyle.ink)
                    Text("of \(CoachSnapshot.fullShapeDictations) dictations")
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                }
            }
        }
    }

    private func axisActionPanel(shape: CoachShape, recent: Int, activeAxis: CoachAxis?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                legend("Now", dashed: false)
                if !shape.thenAxes.isEmpty {
                    legend("4 weeks ago", dashed: true)
                }
            }
            Text(CoachCopy.insight(shape, recent: recent, judge: center.judgeState))
                .font(.system(size: 15))
                .foregroundStyle(CoachStyle.ink2)
            if let axis = activeAxis {
                let skill = CoachTrack.skill(for: axis, mode: mode)
                let score = shape.nowAxes[axis]
                let prev = shape.thenAxes[axis]
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        CoachEyebrow(text: "Selected signal")
                        Spacer()
                        if let score {
                            Text("\(Int((score * 100).rounded()))%")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(CoachStyle.ink)
                            if let prev {
                                Text(CoachFormat.points(score - prev))
                                    .font(CoachStyle.label)
                                    .foregroundStyle(score >= prev ? CoachStyle.gain : CoachStyle.warmInk)
                            }
                        } else {
                            Text("Needs more dictations")
                                .font(CoachStyle.label)
                                .foregroundStyle(CoachStyle.ink3)
                        }
                    }
                    Text(axis.title)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(CoachStyle.ink)
                    Text(skill.why)
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        Task { await center.beginRep(skill, kind: .redo, spoken: true) }
                    } label: {
                        Label("Practise “\(skill.title)”", systemImage: "mic.fill")
                    }
                    .buttonStyle(CoachPrimaryButtonStyle(compact: true))
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(CoachStyle.surfaceRaised))
            }
        }
    }

    private var lensPicker: some View {
        HStack(spacing: 4) {
            ForEach(CoachMode.shaped) { item in
                let selected = item == mode
                Button {
                    lens = item
                    selectedAxis = nil
                } label: {
                    Text(item.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selected ? Color.orttaai(light: "FFFFFF", dark: "1B1917") : CoachStyle.ink2)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(selected ? Color.Orttaai.accent : .clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(CoachStyle.surfaceRaised))
    }

    private func legend(_ title: String, dashed: Bool) -> some View {
        HStack(spacing: 8) {
            if dashed {
                Rectangle()
                    .stroke(style: StrokeStyle(lineWidth: 2, dash: [3, 3]))
                    .foregroundStyle(CoachStyle.muted)
                    .frame(width: 16, height: 1)
            } else {
                Capsule().fill(Color.Orttaai.accent).frame(width: 16, height: 3)
            }
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(dashed ? CoachStyle.ink3 : CoachStyle.ink2)
        }
    }

    // MARK: Habits in the wild

    private var habitsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Text("Habits in the wild")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
                CoachInfoButton(
                    title: "How Coach proves a habit stuck",
                    text: driftExplanation
                )
                Spacer()
            }
            if let featured = snapshot.habits.first {
                FeaturedHabitCard(
                    state: featured,
                    onPractise: {
                        let skill = center.skill(for: featured.target, mode: featured.mode)
                        Task { await center.beginRep(skill, kind: .redo, spoken: true) }
                    },
                    onStop: { center.endHabit(featured) }
                )
                let rest = Array(snapshot.habits.dropFirst())
                if !rest.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 12)], spacing: 12) {
                        ForEach(rest) { state in
                            HabitCard(
                                state: state,
                                onPractise: {
                                    let skill = center.skill(for: state.target, mode: state.mode)
                                    Task { await center.beginRep(skill, kind: .redo, spoken: true) }
                                },
                                onStop: { center.endHabit(state) }
                            )
                        }
                    }
                }
                if snapshot.habits.count < 3, !snapshot.suggestions.isEmpty {
                    suggestionSection(title: "Try another habit", picks: Array(snapshot.suggestions.prefix(3 - snapshot.habits.count)))
                }
            } else {
                emptyHero
                if !snapshot.suggestions.isEmpty {
                    suggestionSection(title: "Picked from your dictations", picks: snapshot.suggestions)
                }
            }
        }
    }

    private var driftExplanation: String {
        let base = "Each habit compares 20 dictations before you started against the latest 20 since, controlling for natural week-to-week drift across unpractised skills."
        if let drift = snapshot.habits.compactMap(\.verdict.controlDrift).first {
            return "\(base) Unpractised skills moved \(CoachFormat.points(drift)) over the same window."
        }
        return base
    }

    private var emptyHero: some View {
        HStack(spacing: 28) {
            VStack(spacing: 7) {
                ForEach(0..<2, id: \.self) { _ in
                    HStack(spacing: 6) {
                        ForEach(0..<10, id: \.self) { _ in
                            Circle()
                                .stroke(CoachStyle.wash(0.22), style: StrokeStyle(lineWidth: 1.2, dash: [2.5, 2.5]))
                                .frame(width: 11, height: 11)
                        }
                    }
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text("No active habits yet.")
                    .font(CoachStyle.display(20))
                    .foregroundStyle(CoachStyle.ink)
                HStack(spacing: 20) {
                    step(1, "Pick a habit")
                    step(2, "Dictate as usual")
                    step(3, "See if it stuck")
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .coachSurface()
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(spacing: 8) {
            Text("\(number)")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.Orttaai.accent)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.Orttaai.accent.opacity(0.16)))
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(CoachStyle.ink2)
        }
    }

    private func suggestionSection(title: String, picks: [CoachFocusPick]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(CoachStyle.ink2)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 12)], spacing: 12) {
                ForEach(Array(picks.enumerated()), id: \.element.id) { index, pick in
                    SuggestionCard(
                        pick: pick,
                        highlighted: index == 0 && snapshot.habits.isEmpty,
                        onStart: { center.startHabit(pick) },
                        onPractise: {
                            let skill = CoachTrack.skill(for: .measure(pick.measure), mode: pick.mode)
                            Task { await center.beginRep(skill, kind: .redo, spoken: true) }
                        }
                    )
                }
            }
        }
    }
}

private struct FeaturedHabitCard: View {
    let state: CoachHabitState
    let onPractise: () -> Void
    let onStop: () -> Void

    var body: some View {
        let v = state.verdict
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 28) {
                headline.frame(width: 260, alignment: .leading)
                dots
                example.frame(width: 280)
            }
            .frame(idealWidth: 980)
            VStack(alignment: .leading, spacing: 16) {
                headline
                dots
                example
            }
        }
        .padding(20)
        .coachSurface()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(state.title), \(v.status.title)")
    }

    private var headline: some View {
        let v = state.verdict
        return VStack(alignment: .leading, spacing: 10) {
            CoachTag(text: v.status.title, color: v.status.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.title)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(CoachFormat.modeLabel(state.mode))
                    .font(CoachStyle.label)
                    .foregroundStyle(CoachStyle.ink3)
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(CoachFormat.percent(v.beforeShare))
                    .font(CoachStyle.display(26))
                    .foregroundStyle(CoachStyle.muted)
                Image(systemName: "arrow.right")
                    .foregroundStyle(CoachStyle.ink3)
                Text(CoachFormat.percent(v.afterShare))
                    .font(CoachStyle.display(30))
                    .foregroundStyle(v.status == .working ? CoachStyle.gain : CoachStyle.ink)
            }
            Text("\(v.sinceCount) dictations since \(state.habit.startedAt.formatted(.dateTime.month().day()))")
                .font(CoachStyle.label)
                .foregroundStyle(CoachStyle.ink3)
            HStack(spacing: 12) {
                Button("Practise now", action: onPractise)
                    .buttonStyle(CoachPrimaryButtonStyle(compact: true))
                Button("Stop", action: onStop)
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink3)
            }
            .padding(.top, 2)
        }
    }

    private var dots: some View {
        let v = state.verdict
        return VStack(alignment: .leading, spacing: 14) {
            dotRow(title: "\(v.before.count) dictations before", hits: v.before, total: HabitJudge.window, warm: false)
            dotRow(title: v.after.isEmpty ? "Since you started" : "\(v.after.count) since you started", hits: v.after, total: HabitJudge.window, warm: true)
            HStack(spacing: 16) {
                key(Color.Orttaai.accent, state.hitTitle)
                key(CoachStyle.wash(0.14), "Not this time")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dotRow(title: String, hits: [Bool], total: Int, warm: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(CoachStyle.label)
                .foregroundStyle(warm ? CoachStyle.warmInk : CoachStyle.ink3)
            HStack(spacing: 6) {
                ForEach(0..<total, id: \.self) { index in
                    if index < hits.count {
                        Circle()
                            .fill(hits[index] ? Color.Orttaai.accent : CoachStyle.wash(0.14))
                            .frame(width: 13, height: 13)
                    } else {
                        Circle()
                            .stroke(CoachStyle.wash(0.2), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                            .frame(width: 13, height: 13)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(hits.filter { $0 }.count) of \(hits.count) met it")
        }
    }

    private func key(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(CoachStyle.ink2)
        }
    }

    @ViewBuilder
    private var example: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let quote = state.example {
                Text(exampleLabel(quote))
                    .font(CoachStyle.label)
                    .foregroundStyle(CoachStyle.ink3)
                Text("“\(quote.text)”")
                    .font(.system(size: 15))
                    .foregroundStyle(CoachStyle.ink)
                    .lineLimit(5)
            } else {
                Text("Best example")
                    .font(CoachStyle.label)
                    .foregroundStyle(CoachStyle.ink3)
                Text("Your first dictation that does it will show here.")
                    .font(.system(size: 14))
                    .foregroundStyle(CoachStyle.ink3)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.orttaai(light: "F7F3EC", dark: "1B1A1D")))
    }

    private func exampleLabel(_ quote: CoachQuote) -> String {
        let when = quote.createdAt.formatted(.dateTime.weekday(.abbreviated))
        if let app = quote.appName, !app.isEmpty { return "Best example · \(app), \(when)" }
        return "Best example · \(when)"
    }
}

private struct HabitCard: View {
    let state: CoachHabitState
    let onPractise: () -> Void
    let onStop: () -> Void

    var body: some View {
        let v = state.verdict
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(state.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
                Spacer()
                CoachTag(text: v.status.title, color: v.status.color)
            }
            Text(CoachFormat.modeLabel(state.mode))
                .font(CoachStyle.label)
                .foregroundStyle(CoachStyle.ink3)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(state.figure(v.beforeValue))
                    .font(CoachStyle.display(22))
                    .foregroundStyle(CoachStyle.muted)
                Text("→").foregroundStyle(CoachStyle.ink3)
                Text(state.figure(v.afterValue))
                    .font(CoachStyle.display(36))
                    .foregroundStyle(CoachStyle.ink)
                Text(state.unit)
                    .font(CoachStyle.label)
                    .foregroundStyle(CoachStyle.ink3)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(CoachStyle.wash(0.08))
                    Capsule()
                        .fill(Color.Orttaai.accent)
                        .frame(width: proxy.size.width * Double(min(v.sinceCount, HabitJudge.window)) / Double(HabitJudge.window))
                }
            }
            .frame(height: 8)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(min(v.sinceCount, HabitJudge.window)) of \(HabitJudge.window) dictations since it started")
            HStack {
                Button("Practise", action: onPractise)
                    .buttonStyle(CoachSecondaryButtonStyle(compact: true))
                Spacer()
                Button("Stop", action: onStop)
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink3)
            }
        }
        .padding(20)
        .coachSurface()
    }
}

private struct SuggestionCard: View {
    let pick: CoachFocusPick
    let highlighted: Bool
    let onStart: () -> Void
    let onPractise: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(CoachFormat.modeLabel(pick.mode))
                .font(.system(size: 12))
                .foregroundStyle(highlighted ? CoachStyle.warmInk : CoachStyle.ink3)
            Text(pick.measure.habitTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(CoachStyle.ink)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(CoachFormat.figure(pick.figure, pick.measure))
                    .font(CoachStyle.display(26))
                    .foregroundStyle(CoachStyle.ink)
                Text(pick.measure.unit + " now")
                    .font(.system(size: 12))
                    .foregroundStyle(CoachStyle.ink3)
                    .lineLimit(1)
            }
            HStack(spacing: 8) {
                Button("Start habit", action: onStart)
                    .buttonStyle(CoachPrimaryButtonStyle(compact: true))
                Button("Practise", action: onPractise)
                    .buttonStyle(CoachSecondaryButtonStyle(compact: true))
            }
            .padding(.top, 2)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .coachSurface(highlighted ? CoachStyle.warm : CoachStyle.surface, border: highlighted ? CoachStyle.warmBorder : CoachStyle.line)
    }
}
