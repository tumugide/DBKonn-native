import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// The search row above every table: the easy way to find rows.
///
///     [🔍 Search rows…            ] [All columns ▾] [Contains ▾] [Filters ²]
///
/// Typing searches as you go, after a short pause so each keystroke is not a
/// query; Return searches now and Escape clears. It ignores case and matches
/// part of a value unless *Equals* is picked. The SQL-flavoured rule builder
/// stays one click away behind *Filters* (⇧⌘F) for everything else.
struct RowSearchBar: View {
    let tab: TableTab
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme
    @FocusState private var focused: Bool
    @ViewState private var pending: Task<Void, Never>?

    /// Long enough to swallow a burst of typing, short enough to feel live.
    static let debounce: Duration = .milliseconds(350)

    var body: some View {
        @Bindable var tab = tab
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(focused ? theme.accent : theme.textMuted)
                TextField(placeholder, text: $tab.quickSearch.text)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit { search(now: true) }
                    .onExitCommand {
                        if tab.quickSearch.text.isEmpty { focused = false } else { clear() }
                    }
                    .onChange(of: tab.quickSearch.text) { search(now: false) }
                if tab.loading && !tab.quickSearch.isEmpty {
                    ProgressView().controlSize(.mini)
                } else if !tab.quickSearch.text.isEmpty {
                    Button(action: clear) { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.textMuted)
                        .help("Clear search (Esc)")
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(theme.bgOverlay, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(focused ? theme.accent.opacity(0.6) : theme.border, lineWidth: 1))
            .frame(maxWidth: 520)

            ThemedMenu {
                columnButton(nil, title: "All Columns")
                Divider()
                ForEach(tab.columns, id: \.name) { column in
                    columnButton(column.name, title: column.name)
                }
                Divider()
                Button {
                    tab.quickSearch.includeKeys.toggle()
                    search(now: true)
                } label: {
                    if tab.quickSearch.includeKeys {
                        Label("Include IDs and Foreign Keys", systemImage: "checkmark")
                    } else {
                        Text("Include IDs and Foreign Keys")
                    }
                }
            } label: {
                Text(tab.quickSearch.column ?? (tab.quickSearch.includeKeys ? "All columns" : "Text columns")).lineLimit(1)
            }
            .help("Which column to search")

            ThemedMenu {
                ForEach(QuickSearch.Match.allCases) { match in
                    Button {
                        tab.quickSearch.match = match
                        search(now: true)
                    } label: {
                        if match == tab.quickSearch.match {
                            Label(match.label, systemImage: "checkmark")
                        } else {
                            Text(match.label)
                        }
                    }
                }
            } label: {
                Text(tab.quickSearch.match.label)
            }
            .help("How the text has to match")

            Spacer(minLength: 0)

            Button { ui.showingFilter.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: activeRules.isEmpty
                        ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    Text("Filters")
                    if !activeRules.isEmpty {
                        Text("\(activeRules.count)")
                            .font(theme.uiFont(10, weight: .semibold))
                            .padding(.horizontal, 5)
                            .background(theme.accent.opacity(0.25), in: Capsule())
                    }
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(ui.showingFilter ? theme.accent : theme.textSecondary)
            .help("Advanced filters: operators, NULLs, lists, AND/OR (⇧⌘F)")
        }
        .font(theme.uiFont(12))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(theme.bgSurface)
        .onChange(of: ui.searchFocusRequest) { focused = true }
        .onDisappear { pending?.cancel() }
    }

    private var placeholder: String {
        if let column = tab.quickSearch.column { return "Search \(column)…" }
        return "Search \(tab.name)…"
    }

    private var activeRules: [FilterRule] { tab.activeFilterRules }

    private func columnButton(_ name: String?, title: String) -> some View {
        Button {
            tab.quickSearch.column = name
            search(now: true)
        } label: {
            if tab.quickSearch.column == name {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private func search(now: Bool) {
        pending?.cancel()
        let tab = self.tab
        pending = Task {
            if !now {
                try? await Task.sleep(for: Self.debounce)
                guard !Task.isCancelled else { return }
            }
            await tab.applyFilter()
        }
    }

    private func clear() {
        pending?.cancel()
        Task { await tab.clearSearch() }
    }
}
