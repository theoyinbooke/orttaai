// MemoryView.swift
// Orttaai

import SwiftUI
import AppKit

private enum MemorySubsection: String, CaseIterable, Identifiable {
    case dictionary
    case snippets

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .dictionary: return "character.book.closed"
        case .snippets: return "text.badge.plus"
        }
    }

    var title: String {
        switch self {
        case .dictionary: return "Dictionary"
        case .snippets: return "Snippets"
        }
    }

    var emptyTitle: String {
        switch self {
        case .dictionary: return "No dictionary entries"
        case .snippets: return "No snippets yet"
        }
    }

    var emptyMessage: String {
        switch self {
        case .dictionary: return "Add common terms, names, and preferred spellings."
        case .snippets: return "Save short triggers for long text you repeat often."
        }
    }
}

struct MemoryView: View {
    /// Set by a "Learned a word" toast to open on Dictionary with Suggestions expanded.
    var openSuggestions: Binding<Bool> = .constant(false)
    @State private var viewModel = MemoryViewModel()
    @State private var subsection: MemorySubsection = .dictionary
    @State private var searchText = ""
    @State private var isSuggestionsExpanded = false
    @State private var didInitializeSuggestionsDisclosure = false
    @State private var isDictionaryExpanded = true
    @State private var pendingDeleteDictionaryEntry: DictionaryEntry?
    @State private var pendingDeleteSnippetEntry: SnippetEntry?

    @AppStorage("dictionaryEnabled") private var dictionaryEnabled = true
    @AppStorage("snippetsEnabled") private var snippetsEnabled = true
    @AppStorage("vocabularyBiasEnabled") private var vocabularyBiasEnabled = true
    @AppStorage("aiSuggestionsEnabled") private var aiSuggestionsEnabled = false
    @AppStorage("learnFromEditsEnabled") private var learnFromEditsEnabled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: Spacing.md) {
                    flashMessages

                    if viewModel.isLoading {
                        loadingCard
                    } else {
                        switch subsection {
                        case .dictionary:
                            dictionaryContent
                        case .snippets:
                            snippetsContent
                        }
                    }
                }
                .padding(.horizontal, WorkspaceLayout.contentHorizontalPadding)
                .padding(.top, WorkspaceLayout.contentTopPadding)
                .padding(.bottom, WorkspaceLayout.contentBottomPadding)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.Orttaai.bgPrimary)
        .workspaceHeader("Memory") {
            OrttaaiTabBar(
                tabs: MemorySubsection.allCases,
                selection: $subsection,
                title: \.title,
                icon: \.icon
            )
        } trailing: {
            searchField
                .frame(width: 240)
        }
        .onAppear {
            viewModel.load()
            if !didInitializeSuggestionsDisclosure {
                isSuggestionsExpanded = !viewModel.pendingSuggestions.isEmpty
                didInitializeSuggestionsDisclosure = true
            }
            showSuggestionsIfAsked()
        }
        .onChange(of: openSuggestions.wrappedValue) { _, _ in showSuggestionsIfAsked() }
        .onChange(of: viewModel.pendingSuggestions.count) { oldCount, newCount in
            if oldCount == 0 && newCount > 0 {
                isSuggestionsExpanded = true
            }
        }
        .onChange(of: searchText) { _, newValue in
            guard subsection == .dictionary, !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            if !filteredSuggestions.isEmpty {
                isSuggestionsExpanded = true
            }
            if !filteredDictionaryEntries.isEmpty {
                isDictionaryExpanded = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .editChecksDidChange)) { _ in viewModel.load() }
        .onReceive(NotificationCenter.default.publisher(for: .personalMemoryDidChange)) { _ in viewModel.load() }
        .onChange(of: subsection) { _, _ in
            searchText = ""
        }
        .confirmationDialog(
            "Delete Dictionary Entry?",
            isPresented: Binding(
                get: { pendingDeleteDictionaryEntry != nil },
                set: { isPresented in
                    if !isPresented { pendingDeleteDictionaryEntry = nil }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let pendingDeleteDictionaryEntry {
                    viewModel.deleteDictionaryEntry(pendingDeleteDictionaryEntry)
                    self.pendingDeleteDictionaryEntry = nil
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteDictionaryEntry = nil
            }
        } message: {
            Text("This dictionary rule will no longer apply during dictation.")
        }
        .confirmationDialog(
            "Delete Snippet?",
            isPresented: Binding(
                get: { pendingDeleteSnippetEntry != nil },
                set: { isPresented in
                    if !isPresented { pendingDeleteSnippetEntry = nil }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let pendingDeleteSnippetEntry {
                    viewModel.deleteSnippetEntry(pendingDeleteSnippetEntry)
                    self.pendingDeleteSnippetEntry = nil
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteSnippetEntry = nil
            }
        } message: {
            Text("This snippet trigger will no longer expand.")
        }
    }

    private var searchField: some View {
        HStack(spacing: Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.Orttaai.textTertiary)

            TextField("Search entries", text: $searchText)
                .textFieldStyle(.plain)
                .font(.Orttaai.body)
                .foregroundStyle(Color.Orttaai.textPrimary)

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.Orttaai.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .background(Color.Orttaai.bgSecondary)
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.input))
        .overlay(
            RoundedRectangle(cornerRadius: CornerRadius.input)
                .stroke(Color.Orttaai.border, lineWidth: BorderWidth.standard)
        )
    }

    @ViewBuilder
    private var flashMessages: some View {
        if let errorMessage = viewModel.errorMessage {
            Text(errorMessage)
                .font(.Orttaai.secondary)
                .foregroundStyle(Color.Orttaai.error)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.sm)
                .background(Color.Orttaai.errorSubtle)
                .clipShape(RoundedRectangle(cornerRadius: CornerRadius.card))
        }

        if let analysisMessage = viewModel.analysisMessage {
            Text(analysisMessage)
                .font(.Orttaai.secondary)
                .foregroundStyle(Color.Orttaai.textSecondary)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.sm)
                .background(Color.Orttaai.bgSecondary)
                .clipShape(RoundedRectangle(cornerRadius: CornerRadius.card))
        }
    }

    private var loadingCard: some View {
        HStack(spacing: Spacing.sm) {
            ProgressView()
                .controlSize(.small)
            Text("Loading memory entries...")
                .font(.Orttaai.secondary)
                .foregroundStyle(Color.Orttaai.textSecondary)
        }
        .padding(Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard()
    }

    // MARK: - Dictionary

    private var dictionaryContent: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            SettingsCard {
                SettingsToggleRow(
                    title: "Dictionary Replacements",
                    info: "Replaces what you said with how you want it written, as you dictate.",
                    isOn: $dictionaryEnabled
                )
                SettingsDivider()
                SettingsToggleRow(
                    title: "Bias Recognition to My Words",
                    info: "Nudges speech recognition toward the words in your dictionary, so names are heard right the first time. Whisper only, for dictations up to about 28 seconds. Express uses Word Boost instead.",
                    isOn: $vocabularyBiasEnabled
                )
            }

            suggestionsCard

            collapsibleCard(
                "Dictionary",
                info: "What speech recognition hears, and how Orttaai should write it.",
                isExpanded: $isDictionaryExpanded
            ) {
                countChip(active: viewModel.dictionaryEntries.filter(\.isActive).count, total: viewModel.dictionaryEntries.count)
            } content: {
                dictionaryEditorRow
                    .padding(.bottom, Spacing.sm)

                if filteredDictionaryEntries.isEmpty {
                    emptyState(
                        title: searchText.isEmpty ? subsection.emptyTitle : "No dictionary matches",
                        message: searchText.isEmpty ? subsection.emptyMessage : "Try a different search query.",
                        systemImage: "text.badge.checkmark"
                    )
                } else {
                    tableHeader([("Heard as", nil), ("Written as", nil), ("Used", 56), ("Active", 56), ("", 64)])
                    LazyVStack(spacing: 0) {
                        ForEach(filteredDictionaryEntries, id: \.id) { entry in
                            SettingsDivider()
                            dictionaryRow(entry)
                        }
                    }
                    .padding(.bottom, Spacing.xs)
                }
            }
        }
    }

    /// One line to add or edit an entry.
    private var dictionaryEditorRow: some View {
        HStack(spacing: Spacing.sm) {
            OrttaaiTextField(placeholder: "Heard as", text: $viewModel.dictionarySourceDraft)
            Image(systemName: "arrow.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.Orttaai.textTertiary)
                .accessibilityHidden(true)
            OrttaaiTextField(placeholder: "Written as", text: $viewModel.dictionaryTargetDraft)

            Button {
                viewModel.dictionaryCaseSensitiveDraft.toggle()
            } label: {
                Text("Aa")
                    .font(.Orttaai.secondary.weight(.semibold))
                    .foregroundStyle(viewModel.dictionaryCaseSensitiveDraft ? Color.Orttaai.accent : Color.Orttaai.textTertiary)
                    .frame(width: 30, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: CornerRadius.input, style: .continuous)
                            .fill(viewModel.dictionaryCaseSensitiveDraft ? Color.Orttaai.accentSubtle : Color.Orttaai.bgPrimary.opacity(0.5))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: CornerRadius.input, style: .continuous)
                            .stroke(Color.Orttaai.border, lineWidth: BorderWidth.standard)
                    )
            }
            .buttonStyle(.plain)
            .help(viewModel.dictionaryCaseSensitiveDraft ? "Matches exact capitalization" : "Matches any capitalization")
            .accessibilityLabel("Case sensitive")
            .accessibilityValue(viewModel.dictionaryCaseSensitiveDraft ? "On" : "Off")

            Button(viewModel.editingDictionaryID == nil ? "Add" : "Update") {
                viewModel.saveDictionaryDraft()
            }
            .buttonStyle(OrttaaiButtonStyle(.primary, size: .small))
            .disabled(!isDictionaryDraftValid)

            if viewModel.editingDictionaryID != nil {
                Button("Cancel") {
                    viewModel.resetDictionaryDraft()
                }
                .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
            }
        }
    }

    private func dictionaryRow(_ entry: DictionaryEntry) -> some View {
        HStack(spacing: Spacing.sm) {
            HStack(spacing: Spacing.xs) {
                Text(entry.source)
                    .font(.Orttaai.secondary)
                    .foregroundStyle(Color.Orttaai.textPrimary)
                    .lineLimit(1)
                if entry.isCaseSensitive {
                    Text("Aa")
                        .font(.Orttaai.caption.weight(.semibold))
                        .foregroundStyle(Color.Orttaai.textTertiary)
                        .help("Case sensitive")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(entry.target)
                .font(.Orttaai.secondary.weight(.medium))
                .foregroundStyle(Color.Orttaai.accent)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text("\(entry.usageCount)×")
                .font(.Orttaai.caption.monospacedDigit())
                .foregroundStyle(Color.Orttaai.textTertiary)
                .frame(width: 56, alignment: .leading)

            OrttaaiSwitch(
                title: "\(entry.source) active",
                isOn: Binding(
                    get: { entry.isActive },
                    set: { viewModel.setDictionaryEntryActive(entry, isActive: $0) }
                )
            )
            .scaleEffect(0.8, anchor: .leading)
            .frame(width: 56, alignment: .leading)

            rowActions(width: 64) {
                rowIconButton("pencil", label: "Edit \(entry.source)") {
                    viewModel.beginEditingDictionary(entry)
                }
                rowIconButton("trash", label: "Delete \(entry.source)", tint: Color.Orttaai.error) {
                    pendingDeleteDictionaryEntry = entry
                }
            }
        }
        .frame(minHeight: 34)
        .opacity(entry.isActive ? 1 : 0.6)
    }

    // MARK: - Snippets

    private var snippetsContent: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            SettingsCard {
                SettingsToggleRow(
                    title: "Snippet Expansions",
                    info: "Say a trigger phrase and Orttaai types its full text.",
                    isOn: $snippetsEnabled
                )
            }

            SettingsCard(
                "Snippets",
                info: "Short phrases that expand into text you repeat often."
            ) {
                countChip(active: viewModel.snippetEntries.filter(\.isActive).count, total: viewModel.snippetEntries.count)
            } content: {
                snippetEditorRow
                    .padding(.bottom, Spacing.sm)

                if filteredSnippetEntries.isEmpty {
                    emptyState(
                        title: searchText.isEmpty ? subsection.emptyTitle : "No snippet matches",
                        message: searchText.isEmpty ? subsection.emptyMessage : "Try a different search query.",
                        systemImage: "text.insert"
                    )
                } else {
                    tableHeader([("Say", 180), ("Types", nil), ("Used", 56), ("Active", 56), ("", 92)])
                    LazyVStack(spacing: 0) {
                        ForEach(filteredSnippetEntries, id: \.id) { entry in
                            SettingsDivider()
                            snippetRow(entry)
                        }
                    }
                    .padding(.bottom, Spacing.xs)
                }
            }
        }
    }

    private var snippetEditorRow: some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            OrttaaiTextField(placeholder: "Trigger phrase", text: $viewModel.snippetTriggerDraft)
                .frame(width: 180)
            TextField("Text it types", text: $viewModel.snippetExpansionDraft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .font(.Orttaai.body)
                .foregroundStyle(Color.Orttaai.textPrimary)
                .padding(.horizontal, Spacing.sm)
                .padding(.vertical, Spacing.sm)
                .background(Color.Orttaai.bgSecondary)
                .clipShape(RoundedRectangle(cornerRadius: CornerRadius.input))
                .overlay(
                    RoundedRectangle(cornerRadius: CornerRadius.input)
                        .stroke(Color.Orttaai.border, lineWidth: BorderWidth.standard)
                )

            Button(viewModel.editingSnippetID == nil ? "Add" : "Update") {
                viewModel.saveSnippetDraft()
            }
            .buttonStyle(OrttaaiButtonStyle(.primary, size: .small))
            .disabled(!isSnippetDraftValid)
            .padding(.top, 3)

            if viewModel.editingSnippetID != nil {
                Button("Cancel") {
                    viewModel.resetSnippetDraft()
                }
                .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                .padding(.top, 3)
            }
        }
    }

    private func snippetRow(_ entry: SnippetEntry) -> some View {
        HStack(spacing: Spacing.sm) {
            Text(entry.trigger)
                .font(.Orttaai.secondary.weight(.medium))
                .foregroundStyle(Color.Orttaai.accent)
                .lineLimit(1)
                .frame(width: 180, alignment: .leading)

            Text(entry.expansion.replacingOccurrences(of: "\n", with: " "))
                .font(.Orttaai.secondary)
                .foregroundStyle(Color.Orttaai.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(entry.expansion)

            Text("\(entry.usageCount)×")
                .font(.Orttaai.caption.monospacedDigit())
                .foregroundStyle(Color.Orttaai.textTertiary)
                .frame(width: 56, alignment: .leading)

            OrttaaiSwitch(
                title: "\(entry.trigger) active",
                isOn: Binding(
                    get: { entry.isActive },
                    set: { viewModel.setSnippetEntryActive(entry, isActive: $0) }
                )
            )
            .scaleEffect(0.8, anchor: .leading)
            .frame(width: 56, alignment: .leading)

            rowActions(width: 92) {
                rowIconButton("doc.on.doc", label: "Copy text") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.expansion, forType: .string)
                }
                rowIconButton("pencil", label: "Edit \(entry.trigger)") {
                    viewModel.beginEditingSnippet(entry)
                }
                rowIconButton("trash", label: "Delete \(entry.trigger)", tint: Color.Orttaai.error) {
                    pendingDeleteSnippetEntry = entry
                }
            }
        }
        .frame(minHeight: 34)
        .opacity(entry.isActive ? 1 : 0.6)
    }

    private func showSuggestionsIfAsked() {
        guard openSuggestions.wrappedValue else { return }
        subsection = .dictionary
        isSuggestionsExpanded = true
        openSuggestions.wrappedValue = false
    }

    // MARK: - Suggestions

    private var suggestionsCard: some View {
        collapsibleCard(
            "Suggestions",
            info: "Words and phrases found from your edits or history that can become dictionary entries or snippets.",
            isExpanded: $isSuggestionsExpanded
        ) {
            HStack(spacing: Spacing.sm) {
                suggestionsCountChip
                Button(viewModel.isAnalyzing ? "Analyzing…" : "Analyze History") {
                    isSuggestionsExpanded = true
                    viewModel.analyzeHistory()
                }
                .buttonStyle(OrttaaiButtonStyle(.secondary, size: .small))
                .disabled(viewModel.isAnalyzing)
            }
        } content: {
            if filteredSuggestions.isEmpty {
                emptyState(
                    title: searchText.isEmpty ? "No pending suggestions" : "No suggestion matches",
                    message: searchText.isEmpty
                        ? "Fix a misheard name right after dictating it and it appears here, or run Analyze History."
                        : "Try a different search query.",
                    systemImage: "brain"
                )
            } else {
                tableHeader([("Type", 84), ("Heard as", nil), ("Suggested", nil), ("Confidence", 80), ("", 150)])
                LazyVStack(spacing: 0) {
                    ForEach(filteredSuggestions, id: \.id) { suggestion in
                        SettingsDivider()
                        suggestionRow(suggestion)
                    }
                }
                .padding(.bottom, Spacing.xs)
            }

            SettingsDivider()
                .padding(.top, Spacing.xs)

            SettingsToggleRow(
                title: "Learn from My Edits",
                info: "When you fix a name or term right after dictating it, Orttaai suggests it here as a dictionary word. Only the word pair is kept, never the text around it, and password fields are never read.",
                isOn: $learnFromEditsEnabled
            )

            if AppleIntelligencePolishProcessor.isModelAvailable {
                SettingsDivider()

                SettingsToggleRow(
                    title: "Prefer Apple AI for Suggestions",
                    info: "Uses Apple's on-device model to propose dictionary words and snippets from your history.",
                    isOn: $aiSuggestionsEnabled
                )
            }

            if learnFromEditsEnabled {
                SettingsDivider()
                editChecksInlineSection
            }
        }
    }

    private var suggestionsCountChip: some View {
        let count = viewModel.pendingSuggestions.count
        return Text(count == 0 ? "0 pending" : "\(count) pending")
            .font(.Orttaai.caption.monospacedDigit().weight(count > 0 ? .semibold : .regular))
            .foregroundStyle(count > 0 ? Color.Orttaai.accent : Color.Orttaai.textTertiary)
            .padding(.horizontal, count > 0 ? 7 : 0)
            .padding(.vertical, count > 0 ? 2 : 0)
            .background(
                Capsule()
                    .fill(count > 0 ? Color.Orttaai.accentSubtle : Color.clear)
            )
    }

    private func collapsibleCard<Accessory: View, Content: View>(
        _ title: String,
        info: String? = nil,
        isExpanded: Binding<Bool>,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: Spacing.sm) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isExpanded.wrappedValue.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.Orttaai.textTertiary)
                            .frame(width: 12)
                        Text(title)
                            .font(.Orttaai.subheading)
                            .foregroundStyle(Color.Orttaai.textPrimary)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                .accessibilityLabel(isExpanded.wrappedValue ? "Collapse \(title)" : "Expand \(title)")

                if let info {
                    InfoButton(title: title, text: info)
                }

                Spacer(minLength: Spacing.sm)
                accessory()
            }
            .frame(minHeight: 26)
            .padding(.bottom, isExpanded.wrappedValue ? Spacing.xs : 0)

            if isExpanded.wrappedValue {
                content()
            }
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm + 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard()
    }

    /// The last few dictations Learn from My Edits looked at, and what it
    /// found: so the feature can be seen working. Never any text.
    private var editChecksInlineSection: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: 5) {
                Text("Recent edit checks")
                    .font(.Orttaai.caption.weight(.semibold))
                    .foregroundStyle(Color.Orttaai.textTertiary)
                InfoButton(
                    title: "Learning from your edits",
                    text: "After each dictation, Orttaai watches the same text box for about a minute. If you fix a misheard name or term in what you dictated, the fix appears above as a suggestion. Rewording and ordinary typos don't count. Only the outcome is kept here, never the text."
                )
            }
            .padding(.top, Spacing.xs)

            if viewModel.editChecks.isEmpty {
                Text("Nothing checked yet. Dictate into any app; if you then fix a misheard name in the same box, Orttaai will notice.")
                    .font(.Orttaai.secondary)
                    .foregroundStyle(Color.Orttaai.textSecondary)
                    .padding(.vertical, Spacing.xs)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(viewModel.editChecks.enumerated()), id: \.element.id) { index, check in
                        if index > 0 { SettingsDivider() }
                        editCheckRow(check)
                    }
                }
            }
        }
    }

    private func editCheckRow(_ check: EditCheckRecord) -> some View {
        let outcome = check.checkOutcome
        return HStack(spacing: Spacing.sm) {
            Image(systemName: Self.symbol(for: outcome))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(outcome == .learned ? Color.Orttaai.accent : Color.Orttaai.textTertiary)
                .frame(width: 20)
            Text(Self.description(for: outcome, learned: check.learnedCount))
                .font(.Orttaai.secondary.weight(outcome == .learned ? .semibold : .regular))
                .foregroundStyle(outcome == .learned ? Color.Orttaai.textPrimary : Color.Orttaai.textSecondary)
                .lineLimit(1)
            Spacer(minLength: Spacing.sm)
            if let app = check.appName {
                Text(app)
                    .font(.Orttaai.caption)
                    .foregroundStyle(Color.Orttaai.textTertiary)
                    .lineLimit(1)
            }
            Text(check.checkedAt, format: .relative(presentation: .named))
                .font(.Orttaai.caption)
                .foregroundStyle(Color.Orttaai.textTertiary)
                .frame(width: 96, alignment: .trailing)
        }
        .frame(minHeight: 32)
    }

    /// "Your edit" for suggestions learned from a fix, "History" otherwise.
    static func origin(of suggestion: LearningSuggestion) -> String {
        (suggestion.evidence ?? "").hasPrefix("Corrected after dictating") ? "Your edit" : "History"
    }

    static func description(for outcome: EditCheckOutcome?, learned: Int) -> String {
        switch outcome {
        case .learned: return learned == 1 ? "Learned a word from your fix" : "Learned \(learned) words from your fixes"
        case .alreadyKnown: return "Fixed a word Orttaai already knows"
        case .editedNoName: return "Edited, but no misheard name to learn"
        case .noChange: return "Left as dictated"
        case .textNotFound: return "Couldn't find the dictation in the box"
        case .unreadable: return "This app didn't let Orttaai read the box"
        case .secureField: return "Password box: not read"
        case .notEnglish: return "Learning works on English dictation only"
        case nil: return "Checked"
        }
    }

    static func symbol(for outcome: EditCheckOutcome?) -> String {
        switch outcome {
        case .learned: return "character.book.closed.fill"
        case .alreadyKnown: return "checkmark.circle"
        case .editedNoName: return "pencil"
        case .noChange: return "checkmark"
        case .textNotFound, .unreadable: return "eye.slash"
        case .secureField: return "lock"
        case .notEnglish: return "globe"
        case nil: return "circle"
        }
    }

    private func suggestionRow(_ suggestion: LearningSuggestion) -> some View {
        HStack(spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: 1) {
                Text(suggestion.suggestionType == .dictionary ? "Dictionary" : "Snippet")
                    .font(.Orttaai.caption)
                    .foregroundStyle(Color.Orttaai.textSecondary)
                Text(Self.origin(of: suggestion))
                    .font(.system(size: 10))
                    .foregroundStyle(Color.Orttaai.textTertiary)
                    .lineLimit(1)
            }
            .frame(width: 84, alignment: .leading)

            // A word learned by its sound is suggested as itself.
            let isNewWord = suggestion.candidateSource.caseInsensitiveCompare(suggestion.candidateTarget) == .orderedSame
            Text(isNewWord ? "New word" : suggestion.candidateSource)
                .font(.Orttaai.secondary)
                .foregroundStyle(isNewWord ? Color.Orttaai.textTertiary : Color.Orttaai.textPrimary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(suggestion.candidateTarget)
                .font(.Orttaai.secondary.weight(.medium))
                .foregroundStyle(Color.Orttaai.accent)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(suggestion.evidence ?? "")

            Text("\(Int((suggestion.confidence * 100).rounded()))%")
                .font(.Orttaai.caption.monospacedDigit())
                .foregroundStyle(Color.Orttaai.textTertiary)
                .frame(width: 80, alignment: .leading)

            HStack(spacing: Spacing.xs) {
                Button("Accept") {
                    viewModel.acceptSuggestion(suggestion)
                }
                .buttonStyle(OrttaaiButtonStyle(.primary, size: .small))
                Button("Reject") {
                    viewModel.rejectSuggestion(suggestion)
                }
                .buttonStyle(OrttaaiButtonStyle(.secondary, destructive: true, size: .small))
            }
            .frame(width: 150, alignment: .trailing)
        }
        .frame(minHeight: 38)
    }

    // MARK: - Table parts

    /// Column labels. A nil width is a flexible column.
    private func tableHeader(_ columns: [(title: String, width: CGFloat?)]) -> some View {
        HStack(spacing: Spacing.sm) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                let label = Text(column.title.uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.Orttaai.textTertiary)
                if let width = column.width {
                    label.frame(width: width, alignment: column.title.isEmpty ? .trailing : .leading)
                } else {
                    label.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityHidden(true)
    }

    private func rowActions<Content: View>(width: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 2) {
            content()
        }
        .frame(width: width, alignment: .trailing)
    }

    private func rowIconButton(
        _ systemName: String,
        label: String,
        tint: Color = Color.Orttaai.textSecondary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private func countChip(active: Int, total: Int) -> some View {
        Text(active == total ? "\(total) entries" : "\(active) of \(total) active")
            .font(.Orttaai.caption.monospacedDigit())
            .foregroundStyle(Color.Orttaai.textTertiary)
    }

    private func emptyState(title: String, message: String, systemImage: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.Orttaai.textTertiary)
                Text(title)
                    .font(.Orttaai.bodyMedium)
                    .foregroundStyle(Color.Orttaai.textPrimary)
            }
            Text(message)
                .font(.Orttaai.secondary)
                .foregroundStyle(Color.Orttaai.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Spacing.sm)
    }

    private var isDictionaryDraftValid: Bool {
        !viewModel.dictionarySourceDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !viewModel.dictionaryTargetDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isSnippetDraftValid: Bool {
        !viewModel.snippetTriggerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !viewModel.snippetExpansionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var filteredDictionaryEntries: [DictionaryEntry] {
        filterText(searchText) { query in
            viewModel.dictionaryEntries.filter { entry in
                entry.source.localizedCaseInsensitiveContains(query) ||
                    entry.target.localizedCaseInsensitiveContains(query)
            }
        } fallback: {
            viewModel.dictionaryEntries
        }
    }

    private var filteredSnippetEntries: [SnippetEntry] {
        filterText(searchText) { query in
            viewModel.snippetEntries.filter { entry in
                entry.trigger.localizedCaseInsensitiveContains(query) ||
                    entry.expansion.localizedCaseInsensitiveContains(query)
            }
        } fallback: {
            viewModel.snippetEntries
        }
    }

    private var filteredSuggestions: [LearningSuggestion] {
        filterText(searchText) { query in
            viewModel.pendingSuggestions.filter { suggestion in
                suggestion.candidateSource.localizedCaseInsensitiveContains(query) ||
                    suggestion.candidateTarget.localizedCaseInsensitiveContains(query)
            }
        } fallback: {
            viewModel.pendingSuggestions
        }
    }

    private func filterText<T>(
        _ rawQuery: String,
        filtered: (String) -> [T],
        fallback: () -> [T]
    ) -> [T] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return fallback() }
        return filtered(query)
    }
}
