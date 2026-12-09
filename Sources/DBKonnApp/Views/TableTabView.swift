import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// A table open in the grid: filter bar, rows, pagination, record editor.
struct TableTabView: View {
    let tab: TableTab
    let session: ConnectionSession
    @Environment(AppModel.self) private var model
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme

    @ViewState private var selection = IndexSet()
    @ViewState private var inspector: InspectorMode? = .edit
    @ViewState private var confirmingDelete: [Int]?
    @ViewState private var confirmingLoadAll = false
    @ViewState private var recordDraft = RecordDraft()

    enum InspectorMode: Equatable { case edit, insert }

    var body: some View {
        @Bindable var ui = ui
        VStack(spacing: 0) {
            if tab.kind.isBrowsable {
                RowSearchBar(tab: tab)
                Rectangle().fill(theme.border).frame(height: 1)
            }
            if ui.showingFilter || !tab.activeFilterRules.isEmpty {
                FilterBar(tab: tab)
                Rectangle().fill(theme.border).frame(height: 1)
            }
            HSplitView {
                grid.frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                if let inspector {
                    RecordEditor(
                        tab: tab,
                        rowIndex: inspector == .insert ? nil : selection.first,
                        onClose: { self.inspector = nil },
                        onInserted: { self.inspector = .edit },
                        draft: recordDraft)
                    .frame(minWidth: 260, idealWidth: 320, maxWidth: 520, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle().fill(theme.border).frame(height: 1)
            footer
        }
        .sheet(isPresented: $ui.showingStructure) { StructureSheet(tab: tab) }
        .confirmationDialog(
            "Delete \(confirmingDelete?.count ?? 0) row(s)?",
            isPresented: Binding(get: { confirmingDelete != nil }, set: { if !$0 { confirmingDelete = nil } }),
            presenting: confirmingDelete
        ) { rows in
            Button("Delete", role: .destructive) {
                Task {
                    do {
                        try await tab.delete(rows: rows)
                        selection = []
                    } catch {
                        model.alert = error.userMessage
                    }
                }
            }
        } message: { _ in
            Text(session.isInTransaction ? "Inside the open transaction." : "This runs immediately and cannot be undone.")
        }
        .confirmationDialog("Load up to 50,000 rows?", isPresented: $confirmingLoadAll) {
            Button("Load") { Task { await tab.setPageSize(Int(PageRequest.loadAllLimit)) } }
        } message: {
            Text("Very large pages use a lot of memory and take a while to fetch.")
        }
    }

    // MARK: - Grid

    private var grid: some View {
        // The grid is the base layer and always fills the pane; the error,
        // empty and loading states are overlays, so none of them can change
        // the pane's size.
        DataGrid(
            columns: tab.columns,
            rows: tab.rows,
            version: tab.rowsVersion,
            sortColumn: tab.orderBy,
            sortDescending: tab.orderDesc,
            selection: $selection,
            theme: theme,
            onSort: { column in Task { await tab.toggleSort(column) } },
            onDoubleClick: { row in
                selection = [row]
                inspector = .edit
            },
            contextMenu: menu(row:column:))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if let error = tab.error {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").font(.title)
                        Text(error).multilineTextAlignment(.center).textSelection(.enabled)
                        Button("Retry") { Task { await tab.reload() } }
                    }
                    .foregroundStyle(theme.danger)
                    .padding(20)
                    .background(theme.bgOverlay, in: RoundedRectangle(cornerRadius: 8))
                } else if !tab.loading && tab.rows.isEmpty && !tab.columns.isEmpty {
                    if tab.isFiltered {
                        VStack(spacing: 8) {
                            Text(tab.quickSearch.isEmpty ? "No rows match the filters"
                                 : "No rows match “\(tab.quickSearch.term)”")
                                .foregroundStyle(theme.textSecondary)
                            Button("Show All Rows") {
                                Task {
                                    tab.filterRules = []
                                    await tab.clearSearch()
                                }
                            }
                            .buttonStyle(.borderless)
                            .tint(theme.accent)
                        }
                    } else {
                        Text("No rows").foregroundStyle(theme.textMuted)
                    }
                }
            }
            .overlay {
                if tab.loading { LoadingOverlay(label: "Loading…") }
            }
            .clipped()
    }

    private func menu(row: Int, column: Int) -> [GridMenuItem] {
        guard row < tab.rows.count, column < tab.columns.count else { return [] }
        let value = tab.rows[row][column]
        let columnName = tab.columns[column].name
        var items: [GridMenuItem] = [
            GridMenuItem(title: "Copy Value") { copy(value.isNull ? "NULL" : value.displayText) },
            GridMenuItem(title: selection.count > 1 ? "Copy \(selection.count) Rows" : "Copy Row") {
                copy(DataGrid.tsv(selection.sorted().filter { $0 < tab.rows.count }.map { tab.rows[$0] }, header: nil))
            },
            GridMenuItem(title: "Copy Rows with Header") {
                copy(DataGrid.tsv(selection.sorted().filter { $0 < tab.rows.count }.map { tab.rows[$0] },
                                  header: tab.columns.map(\.name)))
            },
            .separator,
            GridMenuItem(title: "Filter: \(columnName) = \(DataGrid.cellText(value).prefix(30))") {
                ui.showingFilter = true
                Task { await tab.filter(column: columnName, equals: value) }
            },
        ]
        if let key = tab.outgoingKey(for: columnName), !value.isNull {
            items.append(GridMenuItem(title: "Open Referenced Row in \(key.foreignTable)") {
                openRelated(schema: key.foreignSchema, table: key.foreignTable,
                            column: key.foreignColumns.first ?? columnName, value: value)
            })
        }
        for key in tab.foreignKeys where key.foreignTable == tab.name && key.localTable != tab.name {
            if let referenced = key.foreignColumns.first,
               let index = tab.columns.firstIndex(where: { $0.name == referenced }),
               let local = key.localColumns.first
            {
                let keyValue = tab.rows[row][index]
                items.append(GridMenuItem(title: "Show Referencing Rows in \(key.localTable)") {
                    openRelated(schema: key.schema, table: key.localTable, column: local, value: keyValue)
                })
            }
        }
        if tab.isEditable {
            items += [
                .separator,
                GridMenuItem(title: "Edit Row") {
                    selection = [row]
                    inspector = .edit
                },
                GridMenuItem(title: "Delete \(max(selection.count, 1)) Row(s)…") {
                    confirmingDelete = selection.isEmpty ? [row] : Array(selection)
                },
            ]
        }
        return items
    }

    private var tableInfo: TableInfo {
        TableInfo(schema: tab.schema ?? "", name: tab.name, tableType: tab.kind.rawValue)
    }

    private func openRelated(schema: String, table: String, column: String, value: RowValue) {
        let opened = session.openTable(TableInfo(schema: schema, name: table, tableType: "table"))
        Task { await opened.filter(column: column, equals: value) }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if tab.isEditable {
                Button { inspector = .insert } label: { Image(systemName: "plus") }
                    .help("Insert a row")
                Button {
                    confirmingDelete = Array(selection)
                } label: { Image(systemName: "minus") }
                    .disabled(selection.isEmpty)
                    .help("Delete selected rows")
                Button { ui.showingStructure = true } label: { Image(systemName: "list.bullet.rectangle") }
                    .help("Structure (⌘I)")
            }
            if tab.isEditable {
                Button {
                    ImportCSVAction.run(session: session, into: tableInfo, ui: ui, model: model)
                } label: { Image(systemName: "square.and.arrow.down") }
                    .help("Import CSV into \(tab.name)…")
            }
            ExportMenu(tab: .table(tab))
            Spacer()

            Button { Task { await tab.goToPage(tab.page - 1) } } label: { Image(systemName: "chevron.left") }
                .disabled(tab.page == 0 || tab.loading)
            Text("Page \(tab.page + 1)\(tab.pageCount.map { " of \($0)" } ?? "")")
                .monospacedDigit()
                .foregroundStyle(theme.textPrimary)
            Button { Task { await tab.goToPage(tab.page + 1) } } label: { Image(systemName: "chevron.right") }
                .disabled(tab.loading || (tab.pageCount.map { tab.page + 1 >= $0 } ?? (tab.rows.count < tab.pageSize)))
            ThemedMenu {
                ForEach(TableTab.pageSizes, id: \.self) { size in
                    if size == Int(PageRequest.loadAllLimit) {
                        Button("All (up to 50,000)…") { confirmingLoadAll = true }
                    } else {
                        Button("\(size)") { Task { await tab.setPageSize(size) } }
                    }
                }
            } label: {
                Text("\(tab.pageSize == Int(PageRequest.loadAllLimit) ? "All (50k)" : "\(tab.pageSize)") / page")
            }

            Spacer()
            if let total = tab.totalRows {
                Text("\(total.formatted()) rows").foregroundStyle(theme.textMuted)
            }
            Text("\(tab.executionTimeMs) ms").foregroundStyle(theme.textMuted).monospacedDigit()
            Button { Task { await tab.reload() } } label: { Image(systemName: "arrow.clockwise") }
                .help("Reload")
            Button { inspector = inspector == nil ? .edit : nil } label: { Image(systemName: "sidebar.right") }
                .help("Record editor")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(theme.textPrimary)
        .tint(theme.accent)
        .font(theme.uiFont(11))
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(theme.bgSurface)
    }
}

// MARK: - Filter bar

struct FilterBar: View {
    let tab: TableTab
    @Environment(\.theme) private var theme

    var body: some View {
        @Bindable var tab = tab
        VStack(alignment: .leading, spacing: 6) {
            ForEach($tab.filterRules) { $rule in
                HStack(spacing: 6) {
                    ThemedPicker(selection: $rule.column, options: tab.columns.map { ($0.name, $0.name) })
                        .frame(width: 170)
                    ThemedPicker(selection: $rule.op, options: FilterOperator.allCases.map { ($0, $0.rawValue) })
                        .frame(width: 120)
                    if !rule.op.isNullary {
                        TextField(rule.op.isList ? "a, b, c" : "value", text: $rule.value)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { Task { await tab.applyFilter() } }
                    } else {
                        Spacer()
                    }
                    ThemedPicker(selection: $rule.conjunction, options: Conjunction.allCases.map { ($0, $0.rawValue) })
                        .frame(width: 70)
                    Button {
                        tab.filterRules.removeAll { $0.id == rule.id }
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }
            HStack {
                Button {
                    tab.filterRules.append(FilterRule(column: tab.columns.first?.name ?? ""))
                } label: { Label("Add Rule", systemImage: "plus.circle") }
                Spacer()
                Button("Clear") { Task { await tab.clearFilter() } }
                Button("Apply") { Task { await tab.applyFilter() } }
                    .keyboardShortcut(.defaultAction)
            }
            .buttonStyle(.borderless)
        }
        .foregroundStyle(theme.textPrimary)
        .padding(8)
        .background(theme.bgSurface)
        .onAppear {
            if tab.filterRules.isEmpty, let first = tab.columns.first {
                tab.filterRules = [FilterRule(column: first.name)]
            }
        }
    }
}
