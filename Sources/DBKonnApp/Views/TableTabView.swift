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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewState private var selection = IndexSet()
    @ViewState private var showingInspector = true
    @ViewState private var confirmingLoadAll = false
    @ViewState private var recordDraft = RecordDraft()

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
                if showingInspector {
                    RecordEditor(
                        tab: tab,
                        rowIndex: selection.first,
                        onClose: { showingInspector = false },
                        draft: recordDraft)
                    .frame(minWidth: 260, idealWidth: 320, maxWidth: 520, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if tab.hasPendingChanges {
                Rectangle().fill(theme.border).frame(height: 1)
                ChangesBar(tab: tab, session: session)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
            Rectangle().fill(theme.border).frame(height: 1)
            footer
        }
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 1), value: tab.hasPendingChanges)
        .sheet(isPresented: $ui.showingStructure) { StructureSheet(tab: tab) }
        .sheet(isPresented: $ui.showingChangesPreview) { ChangesPreviewSheet(tab: tab) }
        .onChange(of: tab.rowsVersion) { selection = selection.filteredIndexSet { $0 < tab.displayRowCount } }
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
                showingInspector = true
            },
            contextMenu: menu(row:column:),
            editing: tab.isEditable ? editing : nil)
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

    /// How the grid shows and takes unsaved changes.
    private var editing: GridEditing {
        GridEditing(
            extraRows: tab.pending.insertions.count,
            version: tab.pendingVersion,
            state: { row, column in
                if tab.isMarkedForDeletion(row) { return .deleted }
                if tab.insertion(at: row) != nil {
                    return .inserted(tab.stagedValue(row: row, column: column)?.displayText(tab.engine))
                }
                if let staged = tab.stagedValue(row: row, column: column) { return .edited(staged.displayText(tab.engine)) }
                return .clean
            },
            canEdit: { row, column in
                guard tab.isEditable(column: column), !tab.isMarkedForDeletion(row), !tab.saving else { return false }
                // Multi-line text is edited in the record editor, where it fits.
                return !cellText(row: row, column: column).contains(where: \.isNewline)
            },
            initialText: { row, column in cellText(row: row, column: column) },
            commit: { row, column, text in tab.stage(row: row, column: column, text: text) },
            delete: { stageDelete(selection) })
    }

    /// A cell's current text, staged change included; empty for NULL.
    private func cellText(row: Int, column: Int) -> String {
        if let staged = tab.stagedValue(row: row, column: column) {
            if case .value(.null) = staged { return "" }
            return staged.displayText(tab.engine)
        }
        guard row < tab.rows.count, column < tab.rows[row].count else { return "" }
        let value = tab.rows[row][column]
        return value.isNull ? "" : value.displayText
    }

    private func stageDelete(_ rows: IndexSet) {
        guard tab.isEditable, !rows.isEmpty else { return }
        let removesNewRows = rows.contains { tab.insertion(at: $0) != nil }
        tab.toggleDelete(Set(rows))
        // Dropped new rows shift the rows after them.
        if removesNewRows { selection = [] }
    }

    private func menu(row: Int, column: Int) -> [GridMenuItem] {
        guard column < tab.columns.count else { return [] }
        let targets = selection.contains(row) ? selection : [row]
        if tab.insertion(at: row) != nil {
            var items: [GridMenuItem] = []
            if tab.columns[column].nullable {
                items.append(GridMenuItem(title: "Set to NULL") { tab.stage(row: row, column: column, .value(.null)) })
            }
            items.append(GridMenuItem(title: "Set to Default") { tab.stage(row: row, column: column, nil) })
            items += [.separator, GridMenuItem(title: "Remove New Row") { stageDelete(targets) }]
            return items
        }
        guard row < tab.rows.count else { return [] }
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
            let deleted = targets.allSatisfy { tab.isMarkedForDeletion($0) }
            let changed = targets.contains { tab.isMarkedForDeletion($0) || tab.pending.edits[$0] != nil }
            items.append(.separator)
            if !deleted {
                items.append(GridMenuItem(title: "Edit Row") { gridEdit(row: row, column: column) })
                if tab.columns[column].nullable && !value.isNull {
                    items.append(GridMenuItem(
                        title: "Set to NULL",
                        action: { tab.stage(row: row, column: column, .value(.null)) },
                        isEnabled: tab.isEditable(column: column)))
                }
                if [.dateTime, .date, .time].contains(ColumnTypeClass(tab.columns[column].dataType)) {
                    items.append(GridMenuItem(title: "Set to Now") { tab.stage(row: row, column: column, .now) })
                }
            }
            if changed {
                items.append(GridMenuItem(title: targets.count > 1 ? "Revert \(targets.count) Rows" : "Revert Row") {
                    tab.revert(Set(targets))
                })
            }
            let count = targets.count
            items.append(GridMenuItem(title: deleted
                ? (count > 1 ? "Keep \(count) Rows" : "Keep Row")
                : (count > 1 ? "Delete \(count) Rows" : "Delete Row")) { stageDelete(targets) })
        }
        return items
    }

    /// Double-click and Return edit in place; this opens the record editor
    /// on the row instead, for the context menu.
    private func gridEdit(row: Int, column: Int) {
        selection = [row]
        showingInspector = true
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
                Button {
                    selection = [tab.stageInsert()]
                    showingInspector = true
                } label: { Image(systemName: "plus") }
                    .help("Add a row")
                Button {
                    stageDelete(selection)
                } label: { Image(systemName: "minus") }
                    .disabled(selection.isEmpty)
                    .help("Delete selected rows (⌫)")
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
            Button { showingInspector.toggle() } label: { Image(systemName: "sidebar.right") }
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

// MARK: - Unsaved changes

/// Above the footer while changes are staged: how many, and what to do.
struct ChangesBar: View {
    let tab: TableTab
    let session: ConnectionSession
    @Environment(AppModel.self) private var model
    @Environment(UIState.self) private var ui
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(Color.orange).frame(width: 7, height: 7)
            Text(summary).foregroundStyle(theme.textPrimary)
            if session.isInTransaction {
                Text("· saved into the open transaction").foregroundStyle(theme.textMuted)
            }
            Spacer()
            if tab.saving { ProgressView().controlSize(.small) }
            Button("Discard") { tab.discardChanges() }
                .disabled(tab.saving)
                .help("Throw away the unsaved changes")
            Button("Preview SQL") { ui.showingChangesPreview = true }
                .disabled(tab.saving)
                .help("Show the statements Save will run")
            Button("Save Changes") { SaveChangesAction.run(tab, model: model) }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(tab.saving)
                .help("Run every change in one transaction (⌘S)")
        }
        .buttonStyle(.borderless)
        .tint(theme.accent)
        .font(theme.uiFont(11))
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(Color.orange.opacity(0.08))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Unsaved changes")
    }

    private var summary: String {
        let pending = tab.pending
        var parts: [String] = []
        if !pending.edits.isEmpty { parts.append("\(pending.edits.count) edited") }
        if !pending.insertions.isEmpty { parts.append("\(pending.insertions.count) new") }
        if !pending.deletions.isEmpty { parts.append("\(pending.deletions.count) deleted") }
        return parts.joined(separator: ", ") + (pending.count == 1 ? " row" : " rows")
    }
}

/// Saving from the bar, the menu, or the preview: errors become an alert,
/// and the changes stay staged to fix or discard.
@MainActor
enum SaveChangesAction {
    static func run(_ tab: TableTab, model: AppModel, then done: (() -> Void)? = nil) {
        Task {
            do {
                try await tab.saveChanges()
                done?()
            } catch {
                model.alert = "Nothing was saved.\n\n\(error.userMessage)"
            }
        }
    }
}

/// The statements Save will run, with values written in.
struct ChangesPreviewSheet: View {
    let tab: TableTab
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    var body: some View {
        let preview = Result { try tab.previewSQL() }
        VStack(alignment: .leading, spacing: 12) {
            Text("Unsaved Changes to \(tab.name)").font(.title3.bold())
            Text("These run in one transaction: all of them, or none.")
                .foregroundStyle(theme.textMuted)
            ScrollView {
                Text((try? preview.get()) ?? "")
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            if case .failure(let error) = preview {
                Text(error.userMessage).foregroundStyle(theme.danger)
            }
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString((try? preview.get()) ?? "", forType: .string)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Changes") { SaveChangesAction.run(tab, model: model) { dismiss() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(tab.saving || (try? preview.get()) == nil || !tab.hasPendingChanges)
            }
        }
        .padding(20)
        .frame(width: 640, height: 420)
    }
}
