import DBKonnCore
import Foundation
import Observation

/// A table (or view) open in the grid.
@MainActor @Observable
public final class TableTab: Identifiable {
    public nonisolated let id = UUID()
    public let schema: String?
    public let name: String
    public let kind: ObjectKind
    @ObservationIgnored private weak var session: ConnectionSession?

    /// Declared columns (with primary-key flags, types, enum values).
    public private(set) var columns: [ColumnInfo] = []
    public private(set) var indexes: [IndexInfo] = []
    public private(set) var foreignKeys: [ForeignKeyInfo] = []

    public private(set) var rows: [[RowValue]] = []
    /// Bumped each time `rows` is replaced, so the grid reloads only then.
    public private(set) var rowsVersion = 0
    public private(set) var totalRows: Int64?
    public private(set) var executionTimeMs: UInt64 = 0
    public private(set) var loading = false
    public private(set) var error: String?

    public var page = 0
    public var pageSize = 100
    public var orderBy: String?
    public var orderDesc = false
    public var filterRules: [FilterRule] = []
    /// The search field above the grid. Combined with ``filterRules``.
    public var quickSearch = QuickSearch()
    public private(set) var appliedFilter: RowFilter?
    /// The search and rules behind ``appliedFilter``, restored when the user
    /// keeps unsaved changes rather than let a new search replace the rows.
    @ObservationIgnored private var appliedSearch = QuickSearch()
    @ObservationIgnored private var appliedRules: [FilterRule] = []

    /// Edits not yet saved. See ``PendingChanges``.
    public private(set) var pending = PendingChanges()
    /// Bumped on every change to ``pending``, so the grid redraws.
    public private(set) var pendingVersion = 0
    /// Saving ``pending`` is under way.
    public private(set) var saving = false

    /// Page sizes offered in the footer. The last loads everything up to the
    /// limit and requires a confirm in the UI.
    public static let pageSizes = [50, 100, 250, 500, 1_000, Int(PageRequest.loadAllLimit)]

    /// Only the latest in-flight fetch may paint the grid.
    @ObservationIgnored private var requestID = 0
    /// The page currently shown, for spotting a +1 forward step.
    @ObservationIgnored private var renderedPage: Int?
    /// Cursor continuing after the last row shown, valid for one step forward.
    @ObservationIgnored private var nextKeyset: Keyset?

    init(session: ConnectionSession, schema: String?, name: String, kind: ObjectKind) {
        self.session = session
        self.schema = schema
        self.name = name
        self.kind = kind
    }

    public var engine: DbEngine { session?.engine ?? .sqlite }
    public var isEditable: Bool { kind == .table }
    public var primaryKey: [ColumnInfo] { columns.filter(\.isPrimaryKey) }
    public var pageCount: Int? {
        totalRows.map { max(1, Int(($0 + Int64(pageSize) - 1) / Int64(pageSize))) }
    }

    // MARK: - Loading

    /// Describe the table, then load the first page.
    func open() async {
        guard let connection = session?.connection else { return }
        let (schema, name) = (self.schema, self.name)
        do {
            let details = try await withTimeout("describe \(name)") {
                try await connection.describeTable(schema: schema, table: name)
            }
            columns = details.columns
            indexes = details.indexes
            foreignKeys = (try? await withTimeout("foreign keys") {
                try await connection.listForeignKeys(schema: schema, table: name)
            }) ?? []
        } catch {
            self.error = error.userMessage
        }
        // A restored filter compiles once the column types are known.
        if appliedFilter == nil, !filterRules.isEmpty || !quickSearch.isEmpty {
            appliedFilter = compiledFilter()
            appliedSearch = quickSearch
            appliedRules = filterRules
        }
        await reload()
    }

    /// Sort, page size, and filter from a restored workspace, set before
    /// ``open()`` runs. The load-everything page size is not restored: it
    /// needs the user's confirmation each time.
    func restore(_ state: WorkspaceSnapshot.TableState) {
        orderBy = state.orderBy
        orderDesc = state.orderDesc
        if Self.pageSizes.contains(state.pageSize), UInt64(state.pageSize) < PageRequest.loadAllLimit {
            pageSize = state.pageSize
        }
        filterRules = state.filterRules
        quickSearch = state.quickSearch ?? QuickSearch()
    }

    /// Re-fetch the current page and the row count.
    public func reload() async {
        guard await resolvePendingChanges() else { return }
        renderedPage = nil
        await load(countRows: true)
    }

    public func goToPage(_ page: Int) async {
        guard await resolvePendingChanges() else { return }
        self.page = max(0, page)
        await load(countRows: false)
    }

    public func setPageSize(_ size: Int) async {
        guard await resolvePendingChanges() else { return }
        pageSize = size
        page = 0
        await reload()
    }

    /// Clicking a header cycles ascending → descending → unsorted.
    public func toggleSort(_ column: String) async {
        guard await resolvePendingChanges() else { return }
        if orderBy != column {
            orderBy = column
            orderDesc = false
        } else if !orderDesc {
            orderDesc = true
        } else {
            orderBy = nil
            orderDesc = false
        }
        page = 0
        await reload()
    }

    private func compiledFilter() -> RowFilter? {
        let types = Dictionary(columns.map { ($0.name, $0.dataType) }, uniquingKeysWith: { a, _ in a })
        return WhereCompiler.compile(filterRules, engine: engine, columnTypes: types, search: quickSearch, columns: columns,
            keyColumns: Set(foreignKeys.filter { $0.localTable == name }.flatMap(\.localColumns)))
    }

    /// Re-run with the current search and rules. Skips the round-trip when
    /// nothing changed, so a debounced keystroke that lands on the same text
    /// costs nothing.
    public func applyFilter() async {
        let filter = compiledFilter()
        guard filter != appliedFilter || error != nil else { return }
        guard await resolvePendingChanges() else {
            quickSearch = appliedSearch
            filterRules = appliedRules
            return
        }
        appliedFilter = filter
        appliedSearch = quickSearch
        appliedRules = filterRules
        page = 0
        await reload()
    }

    public func clearFilter() async {
        filterRules = []
        await applyFilter()
    }

    public func clearSearch() async {
        quickSearch.text = ""
        await applyFilter()
    }

    /// Rules that actually filter: a column picked, and a value unless the
    /// operator takes none. The rule builder starts with a blank one.
    public var activeFilterRules: [FilterRule] {
        filterRules.filter { !$0.column.isEmpty && ($0.op.isNullary || !$0.value.trimmingCharacters(in: .whitespaces).isEmpty) }
    }

    /// Whether the search or the rules are narrowing the rows.
    public var isFiltered: Bool { appliedFilter != nil }

    /// Show only rows whose `column` equals `value` — foreign-key click-through.
    public func filter(column: String, equals value: RowValue) async {
        quickSearch.text = ""
        filterRules = [FilterRule(column: column, op: value.isNull ? .isNull : .equal, value: value.displayText)]
        await applyFilter()
    }

    private func load(countRows: Bool) async {
        guard let session else { return }
        let connection = session.connection
        requestID += 1
        let request = requestID
        loading = true
        error = nil

        // Keyset pagination needs a stable single-column key. Unsorted tables
        // with one are ordered by it, so paging is deterministic.
        let key = primaryKey.count == 1 ? primaryKey[0].name : nil
        let effectiveOrder = orderBy ?? key
        var keyset: Keyset?
        if let next = nextKeyset, renderedPage == page - 1, effectiveOrder == key {
            keyset = next
        }
        let pageRequest = PageRequest(
            limit: UInt64(pageSize), offset: keyset == nil ? UInt64(page * pageSize) : 0,
            orderBy: effectiveOrder, orderDesc: orderDesc, keyset: keyset)
        let (schema, name, filter) = (self.schema, self.name, appliedFilter)

        do {
            let result = try await withTimeout("fetch \(name)") {
                try await connection.fetchRows(schema: schema, table: name, page: pageRequest, filter: filter)
            }
            var total: Int64?
            if countRows {
                total = try await withTimeout("count \(name)") {
                    try await connection.countRows(schema: schema, table: name, filter: filter)
                }
            }
            guard request == requestID else { return }  // superseded
            rows = result.rows
            rowsVersion += 1
            executionTimeMs = result.executionTimeMs
            if columns.isEmpty { columns = result.columns }
            if let total { totalRows = total }
            renderedPage = page
            if let key, effectiveOrder == key, rows.count == pageSize,
               let keyIndex = columns.firstIndex(where: { $0.name == key }),
               let last = rows.last, keyIndex < last.count, !last[keyIndex].isNull
            {
                nextKeyset = Keyset(column: key, value: last[keyIndex], ascending: !orderDesc)
            } else {
                nextKeyset = nil
            }
            session.setStatus("\(name): \(rows.count) rows in \(result.executionTimeMs) ms")
        } catch {
            guard request == requestID else { return }
            self.error = error.userMessage
        }
        if request == requestID { loading = false }
    }

    // MARK: - Export

    /// Every row the grid's filter and sort select, up to
    /// ``Exporter/maxRows`` — not just the page on screen. `truncated` says
    /// the table held more.
    public func exportData() async throws -> (data: ExportData, truncated: Bool) {
        guard let session else { throw DBKonnError.query("The connection is closed.") }
        let connection = session.connection
        let (schema, name, filter) = (self.schema, self.name, appliedFilter)
        // One row past the cap reveals whether there were more, without a count.
        let page = PageRequest(
            limit: UInt64(Exporter.maxRows + 1), offset: 0,
            orderBy: orderBy ?? (primaryKey.count == 1 ? primaryKey[0].name : nil), orderDesc: orderDesc)
        let result = try await withTimeout("export \(name)") {
            try await connection.fetchRows(schema: schema, table: name, page: page, filter: filter)
        }
        let truncated = result.rows.count > Exporter.maxRows
        let names = (result.columns.isEmpty ? columns : result.columns).map(\.name)
        return (
            ExportData(columns: names, rows: Array(result.rows.prefix(Exporter.maxRows)), tableName: name, engine: engine),
            truncated
        )
    }

    // MARK: - Editing
    //
    // Edits are staged in ``pending`` and saved together by
    // ``saveChanges()``. Display rows are the loaded rows followed by the
    // new ones.

    public var hasPendingChanges: Bool { !pending.isEmpty }

    /// Loaded rows plus new, unsaved ones.
    public var displayRowCount: Int { rows.count + pending.insertions.count }

    /// The position among new rows of display row `row`, if it is one.
    public func insertion(at row: Int) -> Int? {
        let position = row - rows.count
        return pending.insertions.indices.contains(position) ? position : nil
    }

    /// The change staged for a cell: an edit of a loaded row, or a new row's
    /// value. `nil` means unchanged, or for a new row, the column's default.
    public func stagedValue(row: Int, column: Int) -> EditValue? {
        if let position = insertion(at: row) { return pending.insertions[position][column] }
        return pending.edits[row]?[column]
    }

    public func isMarkedForDeletion(_ row: Int) -> Bool { pending.deletions.contains(row) }

    /// Whether a column can be typed into: not binary, which has no text form.
    public func isEditable(column: Int) -> Bool {
        isEditable && columns.indices.contains(column) && ColumnTypeClass(columns[column].dataType) != .binary
    }

    /// Stage a new value for one cell (inline grid editing).
    public func stage(row: Int, column: Int, _ value: EditValue?) {
        guard isEditable, columns.indices.contains(column) else { return }
        if let position = insertion(at: row) {
            pending.set(insertion: position, column: column, to: value)
        } else if rows.indices.contains(row), column < rows[row].count {
            pending.set(row: row, column: column, to: value ?? .value(rows[row][column]), original: rows[row][column])
        }
        changed()
    }

    /// Stage typed text for a cell, read by the column's type.
    public func stage(row: Int, column: Int, text: String) {
        guard columns.indices.contains(column) else { return }
        stage(row: row, column: column, EditValue.parse(text, dataType: columns[column].dataType))
    }

    /// Stage every change of one row at once (the record editor).
    public func stage(row: Int, changes: [Int: EditValue]) {
        guard isEditable else { return }
        if let position = insertion(at: row) {
            pending.setInsertion(position, to: changes)
        } else if rows.indices.contains(row) {
            pending.setRow(row, to: changes, original: rows[row])
        }
        changed()
    }

    /// Add a new row; returns its display row.
    @discardableResult
    public func stageInsert(_ values: [Int: EditValue] = [:]) -> Int {
        guard isEditable else { return displayRowCount - 1 }
        let position = pending.insert(values)
        changed()
        return rows.count + position
    }

    /// Mark rows for deletion, or unmark them if all already are. New rows
    /// among them are simply dropped.
    public func toggleDelete(_ displayRows: Set<Int>) {
        guard isEditable else { return }
        pending.removeInsertions(Set(displayRows.compactMap(insertion(at:))))
        pending.toggleDeletion(displayRows.filter { rows.indices.contains($0) })
        changed()
    }

    /// Undo all changes to these rows; new rows among them are dropped.
    public func revert(_ displayRows: Set<Int>) {
        pending.removeInsertions(Set(displayRows.compactMap(insertion(at:))))
        pending.revert(rows: displayRows.filter { rows.indices.contains($0) })
        changed()
    }

    public func discardChanges() {
        guard hasPendingChanges else { return }
        pending = PendingChanges()
        changed()
    }

    private func changed() { pendingVersion += 1 }

    /// The SQL ``saveChanges()`` would run, with values written in, for the
    /// user to read.
    public func previewSQL() throws -> String {
        try pending.statements(
            engine: engine, schema: schema, table: name, columns: columns, rows: rows, inline: true
        ).map { $0.sql.sql + ";" }.joined(separator: "\n")
    }

    /// Run every staged change in one transaction, then reload. On failure
    /// nothing is applied and the changes stay staged, to fix or discard.
    public func saveChanges() async throws {
        _ = try await save(reloading: true)
    }

    /// `false` when the user called off a confirmation.
    @discardableResult
    private func save(reloading: Bool) async throws -> Bool {
        guard hasPendingChanges, !saving, let session else { return true }
        let statements = try pending.statements(engine: engine, schema: schema, table: name, columns: columns, rows: rows)
        let (connection, engine) = (session.connection, self.engine)
        let count = pending.count
        guard await session.confirmChange(
            "Save \(count) change\(count == 1 ? "" : "s") to \(name)",
            detail: "\(count) row change\(count == 1 ? "" : "s") will be written to \(name).",
            action: "Save")
        else { return false }
        saving = true
        defer { saving = false }
        do {
            try await PendingChanges.apply(statements, on: connection, engine: engine)
        } catch {
            await session.syncTransactionState()
            throw error
        }
        for statement in statements { session.recordHistory(statement.sql.sql) }
        let summary = "\(name): saved \(pending.count) change\(pending.count == 1 ? "" : "s")"
            + (session.isInTransaction ? " in the open transaction" : "")
        pending = PendingChanges()
        changed()
        if reloading {
            renderedPage = nil
            await load(countRows: true)
        }
        session.setStatus(summary)
        await session.syncTransactionState()
        return true
    }

    /// Before the rows are replaced: unsaved changes are saved, discarded,
    /// or the action is called off (`false`).
    public func resolvePendingChanges() async -> Bool {
        guard hasPendingChanges, let session else { return true }
        let count = pending.count
        let message = "\(name) has \(count) unsaved change\(count == 1 ? "" : "s")."
        switch await session.askAboutUnsavedChanges(message) {
        case .save:
            do {
                return try await save(reloading: false)
            } catch {
                session.report(error.userMessage)
                return false
            }
        case .discard:
            discardChanges()
            return true
        case .cancel:
            return false
        }
    }

    /// Apply one structure change and refresh the column list. On a production
    /// connection the person confirms first; declining throws
    /// `CancellationError`.
    public func alter(_ request: AlterRequest) async throws -> String {
        guard let connection = session?.connection else { return "" }
        // Staged edits are keyed by column position, which a structure
        // change can shift.
        guard !hasPendingChanges else {
            throw DBKonnError.query("Save or discard the unsaved row changes before changing the structure.")
        }
        let (schema, name) = (self.schema, self.name)
        if let session, session.config.confirmWrites {
            // The SQL that is about to run, so the confirmation is concrete.
            let preview = try AlterBuilder.buildAlterSQL(engine: engine, schema: schema, table: name, request: request)
            guard await session.confirmChange(
                "Change the structure of \(name)", detail: preview, action: "Change")
            else { throw CancellationError() }
        }
        let sql = try await connection.alterTable(schema: schema, table: name, request)
        session?.recordHistory(sql)
        columns = []
        await open()
        return sql
    }

    /// The foreign key leaving this table from `column`, if any.
    public func outgoingKey(for column: String) -> ForeignKeyInfo? {
        foreignKeys.first { $0.localTable == name && $0.localColumns.first == column }
    }
}
