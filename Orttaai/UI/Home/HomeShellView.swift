// HomeShellView.swift
// Orttaai

import Combine
import SwiftUI

struct HomeShellView: View {
    @ObservedObject var navigation: HomeNavigationState
    @ObservedObject var appUpdates = AppUpdateService.shared
    /// The person collapsed the sidebar; a slim rail of icons takes its place.
    @AppStorage("sidebarCollapsed") private var sidebarCollapsed = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    let onRunSetup: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let compactOverview = proxy.size.width < 1_180

            NavigationSplitView(columnVisibility: $columnVisibility) {
                HomeSidebarView(
                    selection: sidebarSelection,
                    appUpdates: appUpdates,
                    onRunSetup: onRunSetup
                )
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 240)
                // The sidebar stays dark in both looks; only the pages go light.
                .environment(\.colorScheme, .dark)
                .background(CoachStyle.rail, ignoresSafeAreaEdges: .all)
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(Color.white.opacity(0.06))
                        .frame(width: 1)
                        .ignoresSafeArea()
                }
            } detail: {
                HStack(spacing: 0) {
                    if columnVisibility == .detailOnly {
                        SectionRail(navigation: navigation, look: navigation.selectedSection == .coach ? .coach : .app) {
                            setSidebarCollapsed(false)
                        }
                        .environment(\.colorScheme, .dark)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    content(compactOverview: compactOverview)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // Home keeps its classic cards; every other section is rounded.
                        .environment(\.cardShape, navigation.selectedSection == .overview ? .classic : .rounded)
                }
                .background(Color.Orttaai.bgPrimary)
                .modifier(SolidHeaderScrollEdge())
                // The title strip takes the page's own colour, so it never
                // shows as a band in either look.
                .toolbarBackground(navigation.selectedSection == .coach ? CoachStyle.ground : Color.Orttaai.bgPrimary, for: .windowToolbar)
                .toolbarBackground(.visible, for: .windowToolbar)
                .environment(\.workspaceSidebarToggle) {
                    setSidebarCollapsed(columnVisibility != .detailOnly)
                }
            }
            .navigationSplitViewStyle(.balanced)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                MilestoneCelebrationHost(navigation: navigation)
            }
            .overlay {
                WhatsNewHost()
            }
        }
        .sheet(item: $navigation.milestoneShareSubject) { subject in
            MilestoneShareSheet(subject: subject)
        }
        .background(Color.Orttaai.bgPrimary)
        .onAppear {
            requestSyncIfShowingHome()
            if navigation.selectedSection == .coach || sidebarCollapsed {
                columnVisibility = .detailOnly
            }
        }
        .onChange(of: navigation.selectedSection) { oldValue, newValue in
            guard oldValue != newValue else { return }
            // Coach collapses into the slim rail by default (still expandable
            // on demand via the rail or toolbar button); leaving Coach
            // restores the user's saved sidebar state.
            if newValue == .coach {
                withAnimation(.easeInOut(duration: 0.2)) {
                    columnVisibility = .detailOnly
                }
            } else if oldValue == .coach {
                withAnimation(.easeInOut(duration: 0.2)) {
                    columnVisibility = sidebarCollapsed ? .detailOnly : .all
                }
            }
            if newValue == .overview {
                requestSyncIfShowingHome()
            }
        }
    }

    private func setSidebarCollapsed(_ collapsed: Bool) {
        if navigation.selectedSection != .coach || !collapsed {
            sidebarCollapsed = collapsed
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            columnVisibility = collapsed ? .detailOnly : .all
        }
    }

    private var sidebarSelection: Binding<HomeSection?> {
        Binding(
            get: { navigation.selectedSection },
            set: { navigation.selectedSection = $0 ?? .overview }
        )
    }

    @ViewBuilder
    private func content(compactOverview: Bool) -> some View {
        switch navigation.selectedSection {
        case .overview:
            HomeView(
                onOpenSettings: { navigation.selectedSection = .settings },
                onOpenModelSettings: { navigation.selectedSection = .model },
                onOpenHistory: { navigation.selectedSection = .analytics },
                onRunSetup: onRunSetup,
                layoutMode: compactOverview ? .compact : .regular
            )
        case .chatAI:
            ChatAIView(pendingPrompt: $navigation.pendingChatPrompt, onOpenAISettings: navigation.openAISettings)
        case .graph:
            SemanticMemoryView(onAskChat: navigation.askChatAI, onOpenAISettings: navigation.openAISettings)
        case .memory:
            MemoryView(openSuggestions: $navigation.openMemorySuggestions)
        case .analytics:
            AnalyticsView()
        case .milestones:
            MilestonesView(shareSubject: $navigation.milestoneShareSubject)
        case .coach:
            CoachShellView()
        case .settings:
            HomeSettingsWorkspaceView()
        case .model:
            ModelSettingsView(initialSection: navigation.pendingModelSection ?? .speech)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.Orttaai.bgPrimary)
                .onAppear { navigation.pendingModelSection = nil }
        case .about:
            ScrollView(showsIndicators: false) {
                AboutView()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.Orttaai.bgPrimary)
        }
    }

    private func requestSyncIfShowingHome() {
        guard navigation.selectedSection == .overview else { return }
        CloudSyncScheduler.requestSync(reason: .homeReturn, debounce: 0.5)
    }
}

private struct HomeSidebarView: View {
    @Binding var selection: HomeSection?
    @ObservedObject var appUpdates: AppUpdateService
    @StateObject private var pendingSuggestions = PendingSuggestionCount()
    let onRunSetup: () -> Void

    private let workspaceSections: [HomeSection] = [.overview, .chatAI, .graph, .analytics, .milestones, .coach]
    private let systemSections: [HomeSection] = [.memory, .model, .settings, .about]

    var body: some View {
        VStack(spacing: 0) {
            sidebarHeader

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 3) {
                    sectionHeader("Workspace")
                    ForEach(workspaceSections) { section in
                        HomeSidebarRow(
                            section: section,
                            isSelected: selection == section
                        ) {
                            selection = section
                        }
                    }

                    sectionHeader("Manage")
                        .padding(.top, Spacing.md)
                    ForEach(systemSections) { section in
                        HomeSidebarRow(
                            section: section,
                            isSelected: selection == section,
                            count: section == .memory ? pendingSuggestions.count : 0
                        ) {
                            selection = section
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, Spacing.xs)
                .padding(.bottom, Spacing.sm)
            }

            Rectangle()
                .fill(Color.white.opacity(0.06))
                .frame(height: 1)

            VStack(spacing: 6) {
                AppUpdateSidebarButton(updates: appUpdates)
                    .animation(.easeOut(duration: 0.2), value: appUpdates.phase == .idle)

                HomeSidebarFooterButton(
                    title: "Run Setup",
                    icon: "slider.horizontal.3",
                    help: "Run setup again",
                    action: onRunSetup
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(Color.white.opacity(0.36))
            .padding(.horizontal, 10)
            .padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }

    private var sidebarHeader: some View {
        HStack(spacing: 10) {
            OrttaaiBrandMark()
                .frame(width: 24, height: 20)
                .frame(width: 30, height: 30)

            Text("Orttaai")
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(Color(hex: "F4F1EC"))
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.top, WorkspaceLayout.sidebarHeaderTopPadding)
        .padding(.horizontal, 16)
        .padding(.bottom, Spacing.sm)
    }
}

private struct HomeSidebarRow: View {
    let section: HomeSection
    let isSelected: Bool
    /// A small count after the title (suggestions waiting in Memory).
    var count: Int = 0
    let action: () -> Void

    /// A section that's still being shaped says so (Coach is in beta).
    private var tag: String? { section == .coach ? "Beta" : nil }

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: section.icon)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(iconTileBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color.Orttaai.accent.opacity(0.28) : .clear,
                                lineWidth: 0.75
                            )
                    )

                Text(section.title)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(labelColor)
                    .lineLimit(1)

                if let tag {
                    Text(tag)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.Orttaai.accent)
                        .padding(.horizontal, 6)
                        .frame(height: 16)
                        .background(Capsule().fill(Color.Orttaai.accent.opacity(0.14)))
                        .overlay(Capsule().stroke(Color.Orttaai.accent.opacity(0.35), lineWidth: 1))
                }

                Spacer(minLength: 0)

                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(Color(hex: "1B1917"))
                        .padding(.horizontal, 6)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(Capsule().fill(Color.Orttaai.accent))
                        .accessibilityLabel("\(count) suggestions waiting")
                }
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(rowBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.Orttaai.accent.opacity(0.18) : .clear,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.14), value: isSelected)
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .accessibilityLabel(tag.map { "\(section.title), \($0)" } ?? section.title)
        .accessibilityIdentifier("Sidebar-\(section.title)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var iconColor: Color {
        if isSelected { return Color.Orttaai.accent }
        if isHovering { return Color(hex: "ECE8E2") }
        return Color(hex: "8F8B86")
    }

    private var labelColor: Color {
        if isSelected { return Color(hex: "F4F1EC") }
        if isHovering { return Color(hex: "ECE8E2") }
        return Color(hex: "B5B0A9")
    }

    private var iconTileBackground: Color {
        if isSelected { return Color.Orttaai.accent.opacity(0.18) }
        if isHovering { return Color.white.opacity(0.06) }
        return .clear
    }

    private var rowBackground: Color {
        if isSelected { return Color.Orttaai.accent.opacity(0.08) }
        if isHovering { return Color.white.opacity(0.05) }
        return .clear
    }
}

private struct HomeSidebarFooterButton: View {
    let title: String
    let icon: String
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isHovering ? Color(hex: "ECE8E2") : Color(hex: "8F8B86"))
                    .frame(width: 28, height: 28)

                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isHovering ? Color(hex: "F4F1EC") : Color(hex: "A29E99"))
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHovering ? Color.white.opacity(0.05) : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .help(help)
    }
}

/// Suggestions waiting in Memory, kept current as they are added or decided.
@MainActor
private final class PendingSuggestionCount: ObservableObject {
    @Published private(set) var count = 0
    private var observer: NSObjectProtocol?
    private let database = try? DatabaseManager()

    init() {
        refresh()
        observer = NotificationCenter.default.addObserver(forName: .personalMemoryDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func refresh() {
        count = (try? database?.pendingLearningSuggestionCount()) ?? 0
    }
}

/// Page headers live in the transparent toolbar strip. Clipping the page to
/// its own area keeps scrolled content from drawing up under the title.
private struct SolidHeaderScrollEdge: ViewModifier {
    func body(content: Content) -> some View {
        content.clipped()
    }
}
