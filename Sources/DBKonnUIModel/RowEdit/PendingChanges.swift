import DBKonnCore
import Foundation

/// Grid edits waiting to be saved: changed cells, rows marked for deletion,
/// and new rows. Nothing reaches the database until ``apply(_:on:engine:)``
/// runs them together in one transaction.
///
/// Rows are identified by their index in the page on screen, so the changes
/// belong to that page: whatever replaces the rows must first save or
/// discard them (``TableTab`` enforces this).
public struct PendingChanges: Equatable, Sendable {
    /// Changed cells of loaded rows: row → column → new value.
    public private(set) var edits: [Int: [Int: EditValue]] = [:]
    /// Loaded rows to delete.
    public private(set) var deletions: Set<Int> = []
    /// New rows, each the columns given a value; the rest take defaults.
    public private(set) var insertions: [[Int: EditValue]] = []

    public init() {}

    /// Rows touched: each edited, deleted, or new row counts once.
    public var count: Int { edits.count + deletions.count + insertions.count }
    public var isEmpty: Bool { count == 0 }

    // MARK: - Staging

    /// Set one cell of a loaded row. Setting it back to the loaded value
    /// drops the change. A row marked for deletion is left alone.
    public mutating func set(row: Int, column: Int, to value: EditValue, original: RowValue) {
        guard !deletions.contains(row) else { return }
        var cells = edits[row] ?? [:]
        cells[column] = value.matches(original) ? nil : value
        edits[row] = cells.isEmpty ? nil : cells
    }

    /// Replace every change of a loaded row (the record editor's Apply).
    public mutating func setRow(_ row: Int, to changes: [Int: EditValue], original: [RowValue]) {
        guard !deletions.contains(row) else { return }
        let kept = changes.filter { column, value in column < original.count && !value.matches(original[column]) }
        edits[row] = kept.isEmpty ? nil : kept
    }

    /// Add a new row; returns its position among the new rows.
    @discardableResult
    public mutating func insert(_ values: [Int: EditValue] = [:]) -> Int {
        insertions.append(values)
        return insertions.count - 1
    }

    /// Set one column of a new row; `nil` returns it to its default.
    public mutating func set(insertion: Int, column: Int, to value: EditValue?) {
        guard insertions.indices.contains(insertion) else { return }
        insertions[insertion][column] = value
    }

    public mutating func setInsertion(_ insertion: Int, to values: [Int: EditValue]) {
        guard insertions.indices.contains(insertion) else { return }
        insertions[insertion] = values
    }

    /// Mark loaded rows for deletion, or unmark them when all already are.
    /// Their cell edits go: a deleted row has nothing left to update.
    public mutating func toggleDeletion(_ rows: Set<Int>) {
        guard !rows.isEmpty else { return }
        if rows.isSubset(of: deletions) {
            deletions.subtract(rows)
        } else {
            for row in rows { edits[row] = nil }
            deletions.formUnion(rows)
        }
    }

    /// Drop new rows by their position among the new rows.
    public mutating func removeInsertions(_ positions: Set<Int>) {
        for position in positions.sorted(by: >) where insertions.indices.contains(position) {
            insertions.remove(at: position)
        }
    }

    /// Undo every change to these loaded rows.
    public mutating func revert(rows: Set<Int>) {
        for row in rows { edits[row] = nil }
        deletions.subtract(rows)
    }

    // MARK: - Statements

    public enum Kind: Sendable, Equatable { case delete, update, insert }

    public struct Statement: Sendable, Equatable {
        public var kind: Kind
        public var sql: BoundSQL
        /// The loaded row it targets; `nil` for a new row.
        public var row: Int?
    }

    /// The SQL, in the order it runs: deletes first, so a new row may reuse a
    /// key a deleted one held; then updates; then inserts.
    ///
    /// With `inline`, values are written in as literals: that SQL is for the
    /// user to read, never to run.
    public func statements(
        engine: DbEngine, schema: String?, table: String, columns: [ColumnInfo], rows: [[RowValue]],
        inline: Bool = false
    ) throws -> [Statement] {
        var out: [Statement] = []
        for row in deletions.sorted() where rows.indices.contains(row) {
            let sql = try RowEditBuilder.delete(
                engine: engine, schema: schema, table: table, columns: columns, original: rows[row], inline: inline)
            out.append(Statement(kind: .delete, sql: sql, row: row))
        }
        for row in edits.keys.sorted() where rows.indices.contains(row) {
            let sql = try RowEditBuilder.update(
                engine: engine, schema: schema, table: table, columns: columns,
                original: rows[row], changes: edits[row]!, inline: inline)
            out.append(Statement(kind: .update, sql: sql, row: row))
        }
        for values in insertions {
            let sql = RowEditBuilder.insert(
                engine: engine, schema: schema, table: table, columns: columns, values: values, inline: inline)
            out.append(Statement(kind: .insert, sql: sql, row: nil))
        }
        return out
    }

    // MARK: - Applying

    /// A statement that failed, with what it was doing.
    public struct Failure: LocalizedError, Equatable {
        public var statement: Statement
        public var message: String
        public var errorDescription: String? { message }
    }

    /// Run the statements as one unit: all of them, or none.
    ///
    /// Outside a transaction they get one of their own, committed at the end
    /// and rolled back on the first failure. Inside the user's transaction
    /// they run under a savepoint instead, so a failure undoes only this
    /// batch and leaves the transaction (and the user's other work in it)
    /// open. An update or delete that touches no row means the row changed
    /// or vanished since it was loaded; that fails the batch too.
    public static func apply(
        _ statements: [Statement], on connection: any DatabaseConnection, engine: DbEngine
    ) async throws {
        guard !statements.isEmpty else { return }
        let nested = await connection.isInTransaction
        let savepoint = "dbkonn_grid_edit"
        if nested {
            _ = try await connection.execute(sql: savepointSQL(engine, savepoint), binds: [])
        } else {
            try await connection.beginTransaction()
        }
        do {
            for statement in statements {
                let result: QueryResult
                do {
                    result = try await connection.execute(sql: statement.sql.sql, binds: statement.sql.binds)
                } catch {
                    throw Failure(statement: statement, message: describe(statement, failedWith: error))
                }
                if statement.kind != .insert, result.affectedRows == 0 {
                    let verb = statement.kind == .delete ? "deleted" : "updated"
                    throw Failure(
                        statement: statement,
                        message: "\(rowLabel(statement)) was not \(verb): it changed or was removed since it was loaded.")
                }
            }
            if nested {
                // Releasing is optional on every engine; SQL Server has no
                // RELEASE at all, and its savepoint simply ends with the
                // transaction.
                if engine != .mssql {
                    _ = try? await connection.execute(sql: "RELEASE SAVEPOINT \(savepoint)", binds: [])
                }
            } else {
                try await connection.commitTransaction()
            }
        } catch {
            if nested {
                _ = try? await connection.execute(sql: rollbackToSavepointSQL(engine, savepoint), binds: [])
            } else {
                try? await connection.rollbackTransaction()
            }
            throw error
        }
    }

    static func savepointSQL(_ engine: DbEngine, _ name: String) -> String {
        engine == .mssql ? "SAVE TRANSACTION \(name)" : "SAVEPOINT \(name)"
    }

    static func rollbackToSavepointSQL(_ engine: DbEngine, _ name: String) -> String {
        engine == .mssql ? "ROLLBACK TRANSACTION \(name)" : "ROLLBACK TO SAVEPOINT \(name)"
    }

    private static func rowLabel(_ statement: Statement) -> String {
        statement.row.map { "Row \($0 + 1)" } ?? "A new row"
    }

    private static func describe(_ statement: Statement, failedWith error: Error) -> String {
        let action = switch statement.kind {
        case .delete: "Deleting \(rowLabel(statement).lowercased())"
        case .update: "Saving \(rowLabel(statement).lowercased())"
        case .insert: "Inserting a new row"
        }
        return "\(action) failed: \(error.userMessage)"
    }
}
