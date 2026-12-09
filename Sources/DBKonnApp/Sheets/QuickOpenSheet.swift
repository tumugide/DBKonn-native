import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// ⌘P: type a few letters, press Return, the table opens.
struct QuickOpenSheet: View {
    let session: ConnectionSession
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme
    @ViewState private var query = ""
    @ViewState private var selection = 0
    @FocusState private var focused: Bool

    private var results: [TableInfo] { QuickOpen.search(query, in: session.tables) }
    private var hiddenSystemCount: Int {
        session.tables.filter(QuickOpen.isSystem).count
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Open table…", text: $query)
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
                        ForEach(Array(results.prefix(200).enumerated()), id: \.offset) { index, table in
                            row(table, selected: index == selection)
                                .id(index)
                                .onTapGesture { open(index) }
                        }
                    }
                    .padding(6)
                }
                .onChange(of: selection) { proxy.scrollTo(selection) }
            }
            .overlay {
                if results.isEmpty {
                    Text(query.isEmpty ? "No tables" : "Nothing matches “\(query)”")
                        .foregroundStyle(theme.textMuted)
                }
            }
            Divider()
            HStack {
                Text("↑↓ to choose · ⏎ to open").foregroundStyle(theme.textMuted)
                Spacer()
                if hiddenSystemCount > 0 {
                    Text("System tables hidden · add -s to include").foregroundStyle(theme.textMuted)
                }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 14).padding(.vertical, 7)
        }
        .frame(width: 520, height: 400)
        .onAppear { focused = true }
    }

    private func row(_ table: TableInfo, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: table.kind == .view ? "eye" : "tablecells")
                .foregroundStyle(theme.textMuted).frame(width: 18)
            Text(table.name).lineLimit(1)
            if !table.schema.isEmpty {
                Text(table.schema).foregroundStyle(theme.textMuted).font(.system(size: 11)).lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? theme.accent.opacity(0.25) : .clear))
        .contentShape(Rectangle())
    }

    private func move(_ delta: Int) {
        guard !results.isEmpty else { return }
        selection = min(max(selection + delta, 0), min(results.count, 200) - 1)
    }

    private func open(_ index: Int) {
        guard results.indices.contains(index) else { return }
        session.openTable(results[index])
        ui.showingQuickOpen = false
    }
}
