// CoachSceneView.swift
// Orttaai
//
// A scene, full screen: the partner with a mood that moves, the goal, the
// conversation as subtitles (the partner's reply appears as it's written),
// and your turn by voice or by typing. Hands-free, the microphone opens when
// the partner stops, or while they speak if you're on headphones, so talking
// cuts in; Space always does.

import CoachCore
import SwiftUI

struct CoachSceneView: View {
    @ObservedObject var session: CoachSceneSession
    @ObservedObject private var center = CoachCenter.shared

    var body: some View {
        VStack(spacing: 20) {
            header
            switch session.phase {
            case .ended(let result):
                CoachRevealView(
                    result: result,
                    nextTitle: "Another scene",
                    onAgain: { center.beginScene(session.scene) },
                    onNext: { center.beginScene(nextScene) },
                    onDone: { center.endScene() }
                )
            case .scoring(let message):
                VStack(spacing: 14) {
                    ProgressView()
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
                        .frame(maxWidth: 520)
                    Button("Back to Practice") { center.endScene() }
                        .buttonStyle(CoachPrimaryButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            default:
                stage
            }
        }
        .padding(.horizontal, 40)
        .padding(.top, 24)
        .padding(.bottom, 30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(alignment: .topLeading) {
            Circle()
                .fill(RadialGradient(colors: [Color(hex: "78AAE6").opacity(0.12), .clear], center: .center, startRadius: 0, endRadius: 280))
                .frame(width: 560, height: 560)
                .offset(x: -80, y: 80)
                .accessibilityHidden(true)
        }
        .background(Color.orttaai(light: "F5F3F0", dark: "111214"))
        .onExitCommand { center.endScene() }
    }

    private var nextScene: CoachScene {
        let all = CoachScene.all
        let index = all.firstIndex(of: session.scene) ?? 0
        return all[(index + 1) % all.count]
    }

    private var header: some View {
        HStack(spacing: 16) {
            Button { center.endScene() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(CoachStyle.wash(0.05)))
                    .overlay(Circle().stroke(CoachStyle.wash(0.14), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Leave the scene")
            Spacer()
            VStack(spacing: 2) {
                Text("SCENE")
                    .font(CoachStyle.eyebrow)
                    .tracking(1)
                    .foregroundStyle(Color.Orttaai.accent)
                Text(session.scene.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
            }
            Spacer()
            HStack(spacing: 4) {
                ForEach(CoachSceneSession.ReplyMode.allCases) { mode in
                    let on = session.replyMode == mode
                    Button {
                        session.replyMode = mode
                        if !mode.speaks { CoachVoice.shared.stop() }
                    } label: {
                        Text(mode.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(on ? Color.orttaai(light: "FFFFFF", dark: "1B1917") : CoachStyle.ink2)
                            .padding(.horizontal, 16)
                            .frame(height: 36)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(on ? Color.Orttaai.accent : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(CoachStyle.wash(0.05)))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(session.scene.partnerName) replies in")
        }
    }

    // MARK: The stage

    private var stage: some View {
        HStack(alignment: .top, spacing: 32) {
            VStack(spacing: 16) {
                partnerCard
                goalCard
                HStack(spacing: 10) {
                    CoachPersonaGlyph(persona: session.persona, size: 24)
                    Text("\(session.persona.name) is listening. Notes when the scene ends.")
                        .font(CoachStyle.label)
                        .foregroundStyle(Color.orttaai(light: "4A4642", dark: "C9C5BF"))
                }
            }
            .frame(width: 320)
            VStack(spacing: 0) {
                conversation
                yourTurn
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var partnerCard: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().stroke(Color(hex: "78AAE6").opacity(0.3), lineWidth: 1).frame(width: 150, height: 150)
                Circle().stroke(Color(hex: "78AAE6").opacity(0.45), lineWidth: 1).frame(width: 122, height: 122)
                Circle().fill(Color.orttaai(light: "C9DBF0", dark: "3E5F82")).frame(width: 94, height: 94)
                Text(String(session.scene.partnerName.prefix(1)))
                    .font(CoachStyle.display(40))
                    .foregroundStyle(CoachStyle.ink)
            }
            .scaleEffect(session.phase == .thinking ? 1.04 : 1)
            .animation(
                session.phase == .thinking
                    ? .easeInOut(duration: 0.6).repeatForever(autoreverses: true)
                    : .default,
                value: session.phase == .thinking
            )
            VStack(spacing: 2) {
                Text(session.scene.partnerName)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(CoachStyle.ink)
                Text(session.scene.partnerRole)
                    .font(CoachStyle.label)
                    .foregroundStyle(CoachStyle.ink3)
            }
            VStack(spacing: 10) {
                Text(moodLine)
                    .font(.system(size: 14))
                    .foregroundStyle(Color.orttaai(light: "2F5A8A", dark: "C4DAF5"))
                HStack(spacing: 6) {
                    ForEach(PartnerMood.allCases, id: \.self) { mood in
                        VStack(spacing: 6) {
                            Capsule()
                                .fill(mood.step <= session.mood.step ? Color.orttaai(light: "4F7DB5", dark: "9CC0EA") : CoachStyle.wash(0.10))
                                .frame(height: 6)
                            Text(mood.title)
                                .font(.system(size: 12, weight: mood == session.mood ? .semibold : .regular))
                                .foregroundStyle(mood == session.mood ? CoachStyle.ink : CoachStyle.ink3)
                        }
                    }
                }
                .animation(.easeOut(duration: 0.4), value: session.mood)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Mood: \(session.mood.title)")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .coachSurface(Color.orttaai(light: "EEF3FA", dark: "1A1D22"), border: Color(hex: "78AAE6").opacity(0.22))
    }

    private var moodLine: String {
        let name = session.scene.partnerName
        switch session.mood {
        case .pushing: return "\(name) is pushing"
        case .weighing: return "\(name) is weighing it"
        case .agreed: return "\(name) agrees"
        }
    }

    private var goalCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Your goal")
                .font(CoachStyle.label)
                .foregroundStyle(CoachStyle.ink3)
            Text(session.scene.goal)
                .font(.system(size: 16))
                .foregroundStyle(CoachStyle.ink)
            Text("Turn \(min(session.yourTurns + 1, CoachScene.maxTurns)) of \(CoachScene.maxTurns)")
                .font(.system(size: 12))
                .foregroundStyle(CoachStyle.ink3)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .coachSurface(Color.orttaai(light: "FFFFFF", dark: "1D1C1F"))
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(Array(session.turns.enumerated()), id: \.element.id) { index, turn in
                        let latest = index == session.turns.count - 1
                        turnView(turn, latest: latest)
                            .id(turn.id)
                    }
                    if let live = session.liveReply, !live.isEmpty {
                        liveView(live)
                            .id("live")
                    } else if session.phase == .thinking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("\(session.scene.partnerName) is thinking…")
                                .font(CoachStyle.label)
                                .foregroundStyle(CoachStyle.ink3)
                        }
                    } else if session.phase == .starting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Warming up \(session.scene.partnerName)…")
                                .font(CoachStyle.label)
                                .foregroundStyle(CoachStyle.ink3)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 16)
            }
            .onChange(of: session.turns.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: session.liveReply) { _, newValue in
                if let newValue, !newValue.isEmpty {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: session.phase) { _, phase in
                if phase == .thinking {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }

    private func liveView(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(session.scene.partnerName)
                .font(CoachStyle.label)
                .foregroundStyle(Color.orttaai(light: "2F5A8A", dark: "C4DAF5"))
            Text("“\(text)”")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(CoachStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func turnView(_ turn: SceneTurn, latest: Bool) -> some View {
        switch turn.speaker {
        case .partner:
            VStack(alignment: .leading, spacing: 8) {
                Text(session.scene.partnerName)
                    .font(CoachStyle.label)
                    .foregroundStyle(Color.orttaai(light: "2F5A8A", dark: "C4DAF5"))
                if session.replyMode != .voice || latest {
                    Text(latest ? "“\(turn.text)”" : turn.text)
                        .font(.system(size: latest ? 28 : 18, weight: latest ? .medium : .regular))
                        .foregroundStyle(CoachStyle.ink.opacity(latest ? 1 : 0.6))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if session.replyMode.speaks {
                    Button {
                        CoachVoice.shared.speak(turn.text, as: session.scene.partnerName)
                    } label: {
                        Label("Hear again", systemImage: "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.orttaai(light: "2F5A8A", dark: "C4DAF5"))
                            .padding(.horizontal, 14)
                            .frame(height: 32)
                            .background(Capsule().fill(Color(hex: "78AAE6").opacity(0.10)))
                            .overlay(Capsule().stroke(Color(hex: "78AAE6").opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(session.phase != .talking)
                }
            }
        case .you:
            VStack(alignment: .trailing, spacing: 6) {
                Text(turn.durationMs == nil ? "You · typed" : "You · spoken")
                    .font(CoachStyle.label)
                    .foregroundStyle(CoachStyle.warmInk)
                Text(turn.text)
                    .font(.system(size: 18))
                    .foregroundStyle(Color.orttaai(light: "6B4A12", dark: "F0DDBF"))
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // MARK: Your turn

    @ViewBuilder
    private var yourTurn: some View {
        let recording: Bool = { if case .recording = session.phase { return true } else { return false } }()
        let ready = session.phase == .talking
        if session.replyMode == .text {
            SceneComposerView(
                partnerName: session.scene.partnerName,
                initialText: session.typed,
                ready: ready,
                canEnd: session.canEnd,
                onSaveDraft: { session.typed = $0 },
                onSend: { text in
                    session.typed = ""
                    Task { await session.sendTyped(text) }
                },
                onEnd: {
                    Task { await session.end() }
                }
            )
        } else {
            HStack(spacing: 16) {
                Button {
                    if session.partnerSpeaking {
                        session.cutIn()
                    } else if recording {
                        Task { await session.finishRecording() }
                    } else {
                        session.startRecording()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.Orttaai.accent.opacity(0.35), lineWidth: 5)
                            .frame(width: 66, height: 66)
                            .scaleEffect(1 + CGFloat(session.level) * 0.22)
                            .animation(.easeOut(duration: 0.05), value: session.level)
                        Circle().fill(Color.Orttaai.accent).frame(width: 60, height: 60)
                        Image(systemName: recording ? "stop.fill" : "mic.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(Color.orttaai(light: "FFFFFF", dark: "1B1917"))
                    }
                    .frame(width: 68, height: 68)
                }
                .buttonStyle(.plain)
                .disabled(!(ready || recording || session.partnerSpeaking))
                .keyboardShortcut(.space, modifiers: [])
                .accessibilityLabel(session.partnerSpeaking ? "Cut in" : recording ? "Finish your turn" : "Talk")
                Text(status(recording: recording, ready: ready))
                    .font(.system(size: 15))
                    .foregroundStyle(ready && session.notice != nil ? CoachStyle.warmInk : CoachStyle.ink2)
                    .lineLimit(2)
                    .help(session.notice ?? "")
                Spacer(minLength: 0)
                Toggle(isOn: $session.handsFree) {
                    Text("Hands-free")
                        .font(CoachStyle.label)
                        .foregroundStyle(CoachStyle.ink2)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .onChange(of: session.handsFree) { _, enabled in
                    if enabled, session.phase == .talking, !session.partnerSpeaking {
                        session.startRecording()
                    }
                }
                .help("Your turn starts when \(session.scene.partnerName) stops, and ends when you pause.")
                endButton
            }
            .padding(.horizontal, 16)
            .frame(height: 92)
            .background(Capsule().fill(Color.orttaai(light: "FFFFFF", dark: "1D1C1F")))
            .overlay(Capsule().stroke(CoachStyle.wash(0.08), lineWidth: 1))
        }
    }

    private func status(recording: Bool, ready: Bool) -> String {
        let name = session.scene.partnerName
        if session.phase == .starting { return "Warming up \(name)…" }
        if recording, session.partnerSpeaking { return "\(name) is speaking. Just talk to cut in." }
        if recording {
            return session.handsFree ? "Listening. Pause when you're done." : "Listening. Press again when you're done."
        }
        if session.partnerSpeaking { return "\(name) is speaking. Press Space to cut in." }
        if ready, let notice = session.notice { return notice }
        if ready { return "Your turn. Press to talk, or the space bar." }
        return "\(name) is answering…"
    }

    private var endButton: some View {
        Button("End scene") { Task { await session.end() } }
            .buttonStyle(CoachSecondaryButtonStyle())
            .disabled(!session.canEnd)
    }
}

/// Self-contained typed scene composer so per-keystroke edits never re-render
/// `CoachSceneView` and keyboard focus automatically returns after every turn.
private struct SceneComposerView: View {
    let partnerName: String
    let ready: Bool
    let canEnd: Bool
    let onSaveDraft: (String) -> Void
    let onSend: (String) -> Void
    let onEnd: () -> Void

    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(
        partnerName: String,
        initialText: String,
        ready: Bool,
        canEnd: Bool,
        onSaveDraft: @escaping (String) -> Void,
        onSend: @escaping (String) -> Void,
        onEnd: @escaping () -> Void
    ) {
        self.partnerName = partnerName
        self.ready = ready
        self.canEnd = canEnd
        self.onSaveDraft = onSaveDraft
        self.onSend = onSend
        self.onEnd = onEnd
        _draft = State(initialValue: initialText)
    }

    private var canSend: Bool {
        ready && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 12) {
            TextField("Reply to \(partnerName)", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 18))
                .foregroundStyle(CoachStyle.ink)
                .lineLimit(1...4)
                .focused($isFocused)
                .onSubmit { submit() }
            Button("Send") { submit() }
                .buttonStyle(CoachPrimaryButtonStyle())
                .disabled(!canSend)
            Button("End scene") { onEnd() }
                .buttonStyle(CoachSecondaryButtonStyle())
                .disabled(!canEnd)
        }
        .padding(.leading, 22)
        .padding(.trailing, 10)
        .padding(.vertical, 12)
        .frame(minHeight: 68)
        .background(RoundedRectangle(cornerRadius: 34, style: .continuous).fill(Color.orttaai(light: "FFFFFF", dark: "1D1C1F")))
        .overlay(RoundedRectangle(cornerRadius: 34, style: .continuous).stroke(CoachStyle.wash(0.08), lineWidth: 1))
        .onAppear {
            if ready { isFocused = true }
        }
        .onDisappear {
            onSaveDraft(draft)
        }
        .onChange(of: ready) { _, isReady in
            if isReady { isFocused = true }
        }
    }

    private func submit() {
        guard canSend else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        onSend(text)
    }
}
