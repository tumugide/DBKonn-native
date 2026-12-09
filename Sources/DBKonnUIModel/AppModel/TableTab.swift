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
        renderedPage = nil
        await load(countRows: true)
    }

    public func goToPage(_ page: Int) async {
        self.page = max(0, page)
        await load(countRows: false)
    }

    public func setPageSize(_ size: Int) async {
        pageSize = size
        page = 0
        await reload()
    }

    /// Clicking a header cycles ascending → descending → unsorted.
    public func toggleSort(_ column: String) async {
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
        return WhereCompiler.compile(filterRules, engine: engine, columnTypes: types, search: quickSearch, columns: columns)
    }

    /// Re-run with the current search and rules. Skips the round-trip when
    /// nothing changed, so a debounced keystroke that lands on the same text
    /// costs nothing.
    public func applyFilter() async {
        let filter = compiledFilter()
        guard filter != appliedFilter || error != nil else { return }
        appliedFilter = filter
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

    /// Save changed cells of one row. Zero affected rows means the row changed
    /// or disappeared since it was read — reported, never ignored.
    public func update(row: Int, changes: [Int: EditValue]) async throws {
        guard let connection = session?.connection, rows.indices.contains(row) else { return }
        let statement = try RowEditBuilder.update(
            engine: engine, schema: schema, table: name, columns: columns,
            original: rows[row], changes: changes)
        try await run(statement, on: connection, conflict: "saved")
    }

    public func delete(rows indices: [Int]) async throws {
        guard let connection = session?.connection else { return }
        for index in indices.sorted(by: >) where rows.indices.contains(index) {
            let statement = try RowEditBuilder.delete(
                engine: engine, schema: schema, table: name, columns: columns, original: rows[index])
            try await run(statement, on: connection, conflict: "deleted")
        }
    }

    public func insert(values: [Int: EditValue]) async throws {
        guard let connection = session?.connection else { return }
        let statement = RowEditBuilder.insert(
            engine: engine, schema: schema, table: name, columns: columns, values: values)
        try await run(statement, on: connection, conflict: nil)
    }

    private func run(_ statement: BoundSQL, on connection: any DatabaseConnection, conflict: String?) async throws {
        let result = try await connection.execute(sql: statement.sql, binds: statement.binds)
        session?.recordHistory(statement.sql)
        if let conflict, result.affectedRows == 0 {
            await reload()
            throw DBKonnError.query(
                "The row was not \(conflict): it changed or was removed since it was loaded. The grid has been refreshed.")
        }
        await reload()
        await session?.syncTransactionState()
    }

    /// Apply one structure change and refresh the column list.
    public func alter(_ request: AlterRequest) async throws -> String {
        guard let connection = session?.connection else { return "" }
        let (schema, name) = (self.schema, self.name)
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
