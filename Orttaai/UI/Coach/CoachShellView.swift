// CoachShellView.swift
// Orttaai
//
// Coach shares the window's sidebar and collapsed rail with the rest of the
// app, with a floating glass tab bar moving between Coach's three pages.

import CoachCore
import SwiftUI

enum CoachTab: String, CaseIterable, Identifiable {
    case today
    case practice
    case progress

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return "Today"
        case .practice: return "Practice"
        case .progress: return "Progress"
        }
    }

    var icon: String {
        switch self {
        case .today: return "sun.max"
        case .practice: return "mic"
        case .progress: return "chart.line.uptrend.xyaxis"
        }
    }
}

struct CoachShellView: View {
    @ObservedObject private var center = CoachCenter.shared
    @AppStorage(CoachPreferences.firstRunDoneKey) private var firstRunDone = false
    @State private var tab: CoachTab = .today
    @State private var sharingWeek = false
    @State private var showingSettings = false
    @AppStorage(CoachPreferences.modelSetupSeenKey) private var modelSetupSeen = false

    var body: some View {
        Group {
            if let scene = center.activeScene {
                CoachSceneView(session: scene)
                    .id(ObjectIdentifier(scene))
            } else if let session = center.activeSession {
                // A rep is a focus mode: no tabs.
                CoachSessionView(session: session)
                    .id(ObjectIdentifier(session))
            } else {
                ZStack(alignment: .bottom) {
                    page
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if center.isEnabled, firstRunDone {
                        CoachTabBar(selection: $tab)
                            .padding(.bottom, 22)
                    }
                }
            }
        }
        .background(CoachStyle.ground)
        .modifier(CoachSidebarToolbar())
        .sheet(isPresented: $sharingWeek) {
            if let snapshot = center.snapshot {
                CoachWeekShareSheet(snapshot: snapshot)
            }
        }
        .sheet(isPresented: $showingSettings) {
            if let snapshot = center.snapshot {
                CoachSettingsSheet(snapshot: snapshot)
            }
        }
        .overlay { CoachSetupHost() }
        .task {
            if !center.hasLoaded || center.snapshot == nil {
                await center.refresh()
            }
            await offerModelSetup()
        }
        .onChange(of: firstRunDone) { _, _ in Task { await offerModelSetup() } }
    }

    /// The first time Coach opens without its models, it offers to set them up.
    private func offerModelSetup() async {
        guard center.isEnabled, firstRunDone, !modelSetupSeen else { return }
        let setup = CoachModelSetupCenter.shared
        await setup.refresh()
        if !setup.isSetUp { setup.present() }
    }

    @ViewBuilder
    private var page: some View {
        if !center.isEnabled {
            CoachOffView()
        } else if !firstRunDone {
            CoachWelcomeView { firstRunDone = true }
        } else if let snapshot = center.snapshot {
            switch tab {
            case .today:
                CoachTodayView(
                    snapshot: snapshot,
                    onShowPractice: { tab = .practice },
                    onShowProgress: { tab = .progress },
                    onOpenSettings: { showingSettings = true }
                )
            case .practice:
                CoachStudioView(
                    snapshot: snapshot,
                    onOpenSettings: { showingSettings = true }
                )
            case .progress:
                CoachProofView(
                    snapshot: snapshot,
                    onShareWeek: { sharingWeek = true },
                    onOpenSettings: { showingSettings = true }
                )
            }
        } else {
            CoachLoadingView()
        }
    }
}

/// Coach's pages on a floating Liquid Glass bar.
struct CoachTabBar: View {
    @Binding var selection: CoachTab

    var body: some View {
        HStack(spacing: 6) {
            ForEach(CoachTab.allCases) { tab in
                let selected = tab == selection
                Button {
                    selection = tab
                } label: {
                    Label(tab.title, systemImage: tab.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(selected ? Color.orttaai(light: "FFFFFF", dark: "1B1917") : CoachStyle.ink2)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .background(Capsule().fill(selected ? Color.Orttaai.accent : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(6)
        .modifier(CoachGlass())
        .shadow(color: .black.opacity(0.4), radius: 20, y: 12)
    }
}

/// Liquid Glass on macOS 26, a thin material before it.
private struct CoachGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(CoachStyle.wash(0.12), lineWidth: 1))
        }
    }
}

struct CoachLoadingView: View {
    var body: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text("Counting your dictations…")
                .font(CoachStyle.label)
                .foregroundStyle(CoachStyle.ink3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct CoachOffView: View {
    var body: some View {
        VStack(spacing: 16) {
            CoachEyebrow(text: "Coach")
            Text("Coach is off.")
                .font(CoachStyle.display(34))
                .foregroundStyle(CoachStyle.ink)
            Button("Turn on Coach") { CoachPreferences.setEnabled(true) }
                .buttonStyle(CoachPrimaryButtonStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension EnvironmentValues {
    /// Off only where a page is drawn to an image, which can't hold a
    /// scroll view.
    @Entry var coachPageScrolls = true
}

/// A Coach page: big title, eyebrow, room at the bottom for the tab bar.
struct CoachPage<Accessory: View, Content: View>: View {
    let eyebrow: String
    let title: String
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content
    @Environment(\.coachPageScrolls) private var scrolls

    var body: some View {
        if scrolls {
            ScrollView(showsIndicators: false) { page }
        } else {
            page.frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    CoachEyebrow(text: eyebrow)
                    Text(title)
                        .font(CoachStyle.display(36))
                        .foregroundStyle(CoachStyle.ink)
                }
                Spacer(minLength: 0)
                accessory()
            }
            content()
        }
        .padding(.horizontal, 32)
        .padding(.top, 16)
        .padding(.bottom, 120)
        .frame(maxWidth: 1_240, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

/// Puts the same sidebar collapse/expand button in Coach's top-left window
/// toolbar as every other workspace page.
private struct CoachSidebarToolbar: ViewModifier {
    @Environment(\.workspaceSidebarToggle) private var toggleSidebar

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.toolbar {
                if let toggleSidebar {
                    ToolbarItem(placement: .navigation) {
                        toggleButton(action: toggleSidebar)
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
        } else {
            content.toolbar {
                if let toggleSidebar {
                    ToolbarItem(placement: .navigation) {
                        toggleButton(action: toggleSidebar)
                    }
                }
            }
        }
    }

    private func toggleButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "sidebar.left")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(CoachStyle.ink3)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show or hide the sidebar")
        .accessibilityLabel("Toggle sidebar")
    }
}

/// The round ⓘ beside a Coach heading.
struct CoachInfoButton: View {
    let title: String
    let text: String

    var body: some View {
        InfoButton(title: title, text: text)
    }
}
