// SectionRail.swift
// Orttaai
//
// Orttaai's sections as a slim column of icons: what the window shows when
// the sidebar is collapsed, and Coach's own rail, so the rest of the app is
// always one click away.

import SwiftUI

struct SectionRail: View {
    enum Look {
        /// The app's own colours, beside any section.
        case app
        /// Coach's deeper ground.
        case coach
    }

    @ObservedObject var navigation: HomeNavigationState
    var look: Look = .app
    /// Brings the full sidebar back; nil hides the button.
    var onExpand: (() -> Void)?

    static let width: CGFloat = 64
    static let workspace: [HomeSection] = [.overview, .chatAI, .graph, .analytics, .milestones, .coach]
    static let manage: [HomeSection] = [.memory, .model]

    var body: some View {
        VStack(spacing: 6) {
            OrttaaiBrandMark()
                .frame(width: 26, height: 22)
                .padding(.top, 18)
                .padding(.bottom, onExpand == nil ? 18 : 8)
            if let onExpand {
                SectionRailExpandButton(muted: muted, action: onExpand)
                    .padding(.bottom, 8)
            }
            ForEach(Self.workspace) { section in
                railButton(section)
            }
            Rectangle()
                .fill(divider)
                .frame(width: 24, height: 1)
                .padding(.vertical, 6)
                .accessibilityHidden(true)
            ForEach(Self.manage) { section in
                railButton(section)
            }
            Spacer(minLength: 0)
            railButton(.settings)
                .padding(.bottom, 18)
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .background(ground)
        .overlay(alignment: .trailing) {
            Rectangle().fill(divider).frame(width: 1)
        }
    }

    private var ground: Color {
        // Solid deep rail across both Coach and collapsed sidebar states.
        CoachStyle.rail
    }

    private var muted: Color {
        Color(hex: "8F8B86")
    }

    private var divider: Color {
        Color.white.opacity(0.06)
    }

    private func railButton(_ section: HomeSection) -> some View {
        SectionRailButton(
            section: section,
            isSelected: navigation.selectedSection == section,
            muted: muted
        ) {
            navigation.selectedSection = section
        }
    }
}

private struct SectionRailButton: View {
    let section: HomeSection
    let isSelected: Bool
    let muted: Color
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: section.icon)
                .font(.system(size: 16, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.Orttaai.accent : (isHovering ? Color(hex: "ECE8E2") : muted))
                .frame(width: 44, height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(tileFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            isSelected ? Color.Orttaai.accent.opacity(0.24) : .clear,
                            lineWidth: 0.75
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.14), value: isSelected)
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .help(section == .coach ? "Coach (beta)" : section.title)
        .accessibilityLabel(section.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var tileFill: Color {
        if isSelected { return Color.Orttaai.accent.opacity(0.16) }
        if isHovering { return Color.white.opacity(0.06) }
        return .clear
    }
}

private struct SectionRailExpandButton: View {
    let muted: Color
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "sidebar.left")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isHovering ? Color(hex: "ECE8E2") : muted)
                .frame(width: 44, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isHovering ? Color.white.opacity(0.06) : .clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .help("Show the sidebar")
        .accessibilityLabel("Show the sidebar")
    }
}
