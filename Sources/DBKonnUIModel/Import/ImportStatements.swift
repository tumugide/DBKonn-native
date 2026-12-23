import DBKonnCore
import Foundation

/// What to do when a row's key is already in the table.
public enum ImportConflictMode: String, Sendable, CaseIterable, Identifiable {
    /// Plain `INSERT`; a duplicate is an error.
    case insert
    /// Keep the existing row; skip the file's.
    case ignoreDuplicates
    /// Update the existing row from the file's.
    case upsert

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .insert: "Insert (duplicates are errors)"
        case .ignoreDuplicates: "Insert, skip duplicates"
        case .upsert: "Insert or update existing rows"
        }
    }

    /// Whether the engine can do it in one statement. SQL Server would need
    /// `MERGE`, which is not used here.
    public func isSupported(by engine: DbEngine) -> Bool {
        self == .insert || engine != .mssql
    }
}

/// Builds the multi-row `INSERT`s that load a file, with every value bound.
public struct ImportStatementBuilder: Sendable {
    public let engine: DbEngine
    public let schema: String?
    public let table: String
    public let columns: [String]
    public let mode: ImportConflictMode
    /// The columns that identify a row, for ``ImportConflictMode/upsert``
    /// (and, where the engine wants them, to skip duplicates).
    public let keyColumns: [String]

    public init(
        engine: DbEngine, schema: String?, table: String, columns: [String],
        mode: ImportConflictMode = .insert, keyColumns: [String] = []
    ) {
        self.engine = engine
        self.schema = schema
        self.table = table
        self.columns = columns
        self.mode = mode
        self.keyColumns = keyColumns
    }

    /// Bound values one statement may carry. SQLite builds before 3.32 allow
    /// 999, SQL Server 2,100.
    public var maxBinds: Int {
        switch engine {
        case .sqlite: 999
        case .mssql: 2000
        case .postgres, .mysql: 30_000
        }
    }

    /// Rows per statement for a requested batch size: no more than a
    /// statement can bind, and SQL Server's 1,000-row `VALUES` limit.
    public func rowsPerStatement(requested: Int) -> Int {
        max(1, min(requested, maxBinds / max(columns.count, 1), engine == .mssql ? 1000 : 10_000))
    }

    /// Why this combination cannot run, or `nil`.
    public var problem: String? {
        if columns.isEmpty { return "No columns are mapped." }
        if !mode.isSupported(by: engine) { return "\(engine.uiName) cannot \(mode == .upsert ? "update existing rows" : "skip duplicates") during an import." }
        if mode == .upsert {
            if keyColumns.isEmpty { return "Choose the key columns that identify an existing row." }
            if let missing = keyColumns.first(where: { key in !columns.contains { $0.caseInsensitiveCompare(key) == .orderedSame } }) {
                return "Key column \(missing) is not mapped."
            }
        }
        return nil
    }

    /// One statement inserting `rows`, each already aligned to ``columns``.
    public func statement(rows: [[RowValue]]) -> BoundSQL {
        let name = TableQueryBuilder.qualifiedName(engine: engine, schema: schema, table: table)
        let quote = { (c: String) in SQLQuoting.quoteIdentifier(engine, c) }
        var binds: [RowValue] = []
        binds.reserveCapacity(rows.count * columns.count)
        let groups = rows.map { row -> String in
            let placeholders = columns.indices.map { index -> String in
                binds.append(index < row.count ? row[index] : .null)
                return TableQueryBuilder.placeholder(engine: engine, index: binds.count)
            }
            return "(\(placeholders.joined(separator: ", ")))"
        }
        let columnList = columns.map(quote).joined(separator: ", ")
        let verb: String
        switch (mode, engine) {
        case (.ignoreDuplicates, .mysql): verb = "INSERT IGNORE INTO"
        case (.ignoreDuplicates, .sqlite): verb = "INSERT OR IGNORE INTO"
        default: verb = "INSERT INTO"
        }
        var sql = "\(verb) \(name) (\(columnList)) VALUES\n\(groups.joined(separator: ",\n"))"
        sql += conflictClause
        return BoundSQL(sql: sql, binds: binds)
    }

    private var conflictClause: String {
        let keys = Set(keyColumns.map { $0.lowercased() })
        let updated = columns.filter { !keys.contains($0.lowercased()) }
        let quote = { (c: String) in SQLQuoting.quoteIdentifier(engine, c) }
        switch (mode, engine) {
        case (.ignoreDuplicates, .postgres):
            return keyColumns.isEmpty ? "\nON CONFLICT DO NOTHING" : "\nON CONFLICT (\(keyColumns.map(quote).joined(separator: ", "))) DO NOTHING"
        case (.upsert, .postgres), (.upsert, .sqlite):
            let target = keyColumns.map(quote).joined(separator: ", ")
            guard !updated.isEmpty else { return "\nON CONFLICT (\(target)) DO NOTHING" }
            let sets = updated.map { "\(quote($0)) = EXCLUDED.\(quote($0))" }.joined(separator: ", ")
            return "\nON CONFLICT (\(target)) DO UPDATE SET \(sets)"
        case (.upsert, .mysql):
            // With nothing to update, assign a key to itself: the row stays as it was.
            let sets = updated.isEmpty
                ? "\(quote(keyColumns[0])) = \(quote(keyColumns[0]))"
                : updated.map { "\(quote($0)) = VALUES(\(quote($0)))" }.joined(separator: ", ")
            return "\nON DUPLICATE KEY UPDATE \(sets)"
        default:
            return ""
        }
    }
}

/// `CREATE TABLE` for a file's columns.
public enum ImportCreateTable {
    public static func sql(engine: DbEngine, spec: NewTableSpec) -> String {
        let name = TableQueryBuilder.qualifiedName(engine: engine, schema: spec.schema, table: spec.name)
        let columns = spec.included.map { column -> String in
            let notNull = (!column.nullable || column.isPrimaryKey) ? " NOT NULL" : ""
            return "  \(SQLQuoting.quoteIdentifier(engine, column.name)) \(column.sqlType)\(notNull)"
        }
        var lines = columns
        let keys = spec.included.filter(\.isPrimaryKey).map { SQLQuoting.quoteIdentifier(engine, $0.name) }
        if !keys.isEmpty { lines.append("  PRIMARY KEY (\(keys.joined(separator: ", ")))") }
        return "CREATE TABLE \(name) (\n\(lines.joined(separator: ",\n"))\n)"
    }

    public static func dropSQL(engine: DbEngine, schema: String?, table: String) -> String {
        "DROP TABLE \(TableQueryBuilder.qualifiedName(engine: engine, schema: schema, table: table))"
    }
}

/// Savepoint statements, so one bad batch can be undone without ending the
/// transaction it is part of (Postgres aborts the whole transaction on any error).
enum ImportSavepoint {
    static let name = "dbkonn_import"

    static func create(_ engine: DbEngine) -> String {
        engine == .mssql ? "SAVE TRANSACTION \(name)" : "SAVEPOINT \(name)"
    }

    static func rollback(_ engine: DbEngine) -> String {
        engine == .mssql ? "ROLLBACK TRANSACTION \(name)" : "ROLLBACK TO SAVEPOINT \(name)"
    }

    static func release(_ engine: DbEngine) -> String? {
        engine == .mssql ? nil : "RELEASE SAVEPOINT \(name)"
    }
}
