import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// ⌘P: type a few letters, press Return, and the table opens or the action
/// runs. With no connection open it lists only the actions that still apply.
struct QuickOpenSheet: View {
    let session: ConnectionSession?
    let actions: [QuickAction]
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme
    @ViewState private var query = ""
    @ViewState private var selection = 0
    @FocusState private var focused: Bool

    private var tables: [TableInfo] { session?.tables ?? [] }
    private var results: [QuickOpenItem] { QuickOpen.find(query, tables: tables, actions: actions) }

    var body: some View {
        let results = self.results
        VStack(spacing: 0) {
            TextField(session == nil ? "Run an action…" : "Open a table or run an action…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 17))
                .padding(14)
                .focused($focused)
                .onSubmit { open(selection) }
                .onKeyPress(.downArrow) { move(1); return .handled }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                .onKeyPress(.escape) { ui.showingQuickOpen = false; return .handled }
                .onChange(of: query) { selection = 0 }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(results.enumerated()), id: \.offset) { index, item in
                            row(item, selected: index == selection)
                                .id(index)
                                .onTapGesture { open(index) }
                                .accessibilityAction { open(index) }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: selection) { proxy.scrollTo(selection) }
            }
            .overlay {
                if results.isEmpty {
                    Text("Nothing matches “\(query)”")
                        .foregroundStyle(theme.textMuted)
                }
            }
            Divider()
            HStack {
                Text("↑↓ to choose · ⏎ to open · > for actions only").foregroundStyle(theme.textMuted)
                Spacer()
                if tables.contains(where: QuickOpen.isSystem) {
                    Text("System tables hidden · add -s to include").foregroundStyle(theme.textMuted)
                }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 14).padding(.vertical, 7)
        }
        .frame(width: 520, height: 400)
        .onAppear { focused = true }
    }

    private func row(_ item: QuickOpenItem, selected: Bool) -> some View {
        HStack(spacing: 8) {
            switch item {
            case .table(let table):
                Image(systemName: table.kind == .view ? "eye" : "tablecells")
                    .foregroundStyle(theme.textMuted).frame(width: 18)
                Text(table.name).lineLimit(1)
                if !table.schema.isEmpty {
                    Text(table.schema).foregroundStyle(theme.textMuted).font(.system(size: 11)).lineLimit(1)
                }
                Spacer()
            case .action(let item):
                Image(systemName: item.action.symbol)
                    .foregroundStyle(theme.accent).frame(width: 18)
                Text(item.title).lineLimit(1)
                Spacer()
                Text(item.action.shortcutLabel).foregroundStyle(theme.textMuted).font(.system(size: 11))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? theme.accent.opacity(0.25) : .clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func move(_ delta: Int) {
        let count = results.count
        guard count > 0 else { return }
        selection = min(max(selection + delta, 0), count - 1)
    }

    private func open(_ index: Int) {
        let results = self.results
        guard results.indices.contains(index) else { return }
        switch results[index] {
        case .table(let table): session?.openTable(table)
        // Run by `MainView` once this sheet has closed.
        case .action(let item): ui.actionAfterQuickOpen = item.action
        }
        ui.showingQuickOpen = false
    }
}
