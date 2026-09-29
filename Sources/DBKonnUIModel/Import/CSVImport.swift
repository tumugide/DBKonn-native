import DBKonnCore
import Foundation

/// How a CSV's columns map onto a table's, and the `INSERT`s that load it.
///
/// Ported from `import.ts` and `runCsvImport`: headers match table columns
/// case-insensitively, unmatched CSV columns are ignored, unmatched table
/// columns take their defaults, and an empty field is `NULL`. The difference
/// is that values are **bound**, where `import.ts` quoted them into the SQL.
public struct CSVImportPlan: Sendable, Equatable {
    /// Table columns written, in `INSERT` order.
    public let targetColumns: [String]
    /// For each target column, the CSV field it is read from.
    public let sourceIndexes: [Int]
    /// CSV headers that match no table column (or repeat one already matched).
    public let ignoredHeaders: [String]

    /// Rows per `INSERT`, as in `import.ts`, reduced for wide tables so no
    /// statement binds more than ``maxBinds`` values. SQL Server allows 2,100
    /// parameters per call and SQLite builds before 3.32 allowed 999.
    public static let rowsPerBatch = 100
    public static let maxBinds = 999

    public init(headers: [String], tableColumns: [String]) throws {
        var targets: [String] = []
        var sources: [Int] = []
        var ignored: [String] = []
        for (index, header) in headers.enumerated() {
            let match = tableColumns.first { $0.caseInsensitiveCompare(header) == .orderedSame }
            if let match, !targets.contains(match) {
                targets.append(match)
                sources.append(index)
            } else {
                ignored.append(header)
            }
        }
        guard !targets.isEmpty else {
            throw DBKonnError.query(
                "None of the CSV column names matched the target table's columns.\n"
                    + "CSV: \(headers.joined(separator: ", "))\nTable: \(tableColumns.joined(separator: ", "))")
        }
        targetColumns = targets
        sourceIndexes = sources
        ignoredHeaders = ignored
    }

    /// Multi-row `INSERT`s covering `rows`, in order.
    public func statements(engine: DbEngine, schema: String?, table: String, rows: [[String]]) -> [BoundSQL] {
        let name = TableQueryBuilder.qualifiedName(engine: engine, schema: schema, table: table)
        let columnList = targetColumns.map { SQLQuoting.quoteIdentifier(engine, $0) }.joined(separator: ", ")
        let batchSize = max(1, min(Self.rowsPerBatch, Self.maxBinds / targetColumns.count))

        return stride(from: 0, to: rows.count, by: batchSize).map { start in
            var binds: [RowValue] = []
            let groups = rows[start..<min(start + batchSize, rows.count)].map { row in
                let placeholders = sourceIndexes.map { index -> String in
                    let field = index < row.count ? row[index] : ""
                    binds.append(field.isEmpty ? .null : .text(field))
                    return TableQueryBuilder.placeholder(engine: engine, index: binds.count)
                }
                return "(\(placeholders.joined(separator: ", ")))"
            }
            return BoundSQL(
                sql: "INSERT INTO \(name) (\(columnList)) VALUES\n\(groups.joined(separator: ",\n"))", binds: binds)
        }
    }
}

extension ConnectionSession {
    /// Load `csv` into `table`, all or nothing: the batches run in one
    /// transaction, rolled back if any fails. `import.ts` committed batch by
    /// batch, so a bad row half-way left the table half-loaded. Inside a
    /// transaction the user already opened, the batches join it and the
    /// user commits or rolls back as usual.
    ///
    /// Returns the number of rows inserted.
    public func importCSV(_ csv: CSVTable, into table: TableInfo) async throws -> Int {
        let connection = self.connection
        let schema = table.schema.isEmpty ? schemaArgument : table.schema
        let name = table.name
        let details = try await withTimeout("describe \(name)") {
            try await connection.describeTable(schema: schema, table: name)
        }
        let plan = try CSVImportPlan(headers: csv.headers, tableColumns: details.columns.map(\.name))
        let statements = plan.statements(engine: engine, schema: schema, table: name, rows: csv.rows)

        let ownTransaction = !(await connection.isInTransaction)
        if ownTransaction { try await connection.beginTransaction() }
        var imported = 0
        do {
            for statement in statements {
                try Task.checkCancellation()
                let result = try await connection.execute(sql: statement.sql, binds: statement.binds)
                imported += Int(result.affectedRows ?? 0)
            }
            if ownTransaction { try await connection.commitTransaction() }
        } catch {
            if ownTransaction { try? await connection.rollbackTransaction() }
            await syncTransactionState()
            let note = ownTransaction ? "No rows were imported." : "The open transaction may hold some of the rows."
            throw DBKonnError.query("Import into \(name) failed: \(error.userMessage)\n\(note)")
        }
        await syncTransactionState()
        await tableChanged(schema: schema, name: name)
        return imported
    }
}
