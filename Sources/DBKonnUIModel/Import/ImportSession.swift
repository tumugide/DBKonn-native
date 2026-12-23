import DBKonnCore
import Foundation

extension ConnectionSession {
    /// The columns of `table`, for mapping a file onto them.
    public func importColumns(of table: TableInfo) async throws -> (schema: String?, columns: [ColumnInfo]) {
        let connection = self.connection
        let schema = table.schema.isEmpty ? schemaArgument : table.schema
        let name = table.name
        let details = try await withTimeout("describe \(name)") {
            try await connection.describeTable(schema: schema, table: name)
        }
        return (schema, details.columns)
    }

    /// Load a tabular file. Asks first on a connection marked as production;
    /// `nil` means the user declined and nothing was touched.
    public func runImport(
        _ job: ImportJob, fileName: String, progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws -> ImportResult? {
        let creating: Bool
        if case .newTable = job.target { creating = true } else { creating = false }
        let how = job.useTransaction ? "in one transaction" : "without a transaction"
        let detail = (creating ? "Create table \(job.tableName) and load " : "Load ")
            + "\(fileName) into \(creating ? "it" : job.tableName), \(how)."
        guard await confirmChange("Import \(fileName)", detail: detail, action: "Import") else { return nil }

        let connection = self.connection
        let result = try await ImportRunner.run(job, on: connection, progress: progress)
        await syncTransactionState()
        if result.createdTable != nil || result.rowsWritten > 0 {
            await tableChanged(schema: job.schemaName, name: job.tableName)
        }
        return result
    }

    /// Run a `.sql` file. Same confirmation rule as ``runImport(_:fileName:progress:)``.
    public func runImportScript(
        url: URL, encoding: ImportEncoding, stopOnError: Bool, progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws -> ImportResult? {
        guard
            await confirmChange(
                "Run \(url.lastPathComponent)",
                detail: "Run every statement in \(url.lastPathComponent). It can change or delete data.",
                action: "Run Script")
        else { return nil }
        // A schema picked but not used yet: the script's unqualified names
        // must land there, not in the server's default.
        try await applyQueryContext()
        let connection = self.connection
        let result = try await ImportRunner.runScript(
            url: url, encoding: encoding, stopOnError: stopOnError, on: connection, progress: progress)
        await syncTransactionState()
        await refreshTables()
        return result
    }
}
