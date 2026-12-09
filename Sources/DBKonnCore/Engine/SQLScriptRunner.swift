import Foundation

/// Runs a whole SQL file over an open connection: the restore path for
/// engines whose own tools DBKonn does not drive (SQLite, SQL Server).
public enum SQLScriptRunner {
    /// The units to send, in order.
    ///
    /// SQL Server scripts are split on `GO` lines, as `sqlcmd` and SSMS do;
    /// each batch goes over whole, because a batch is T-SQL's own unit
    /// (`CREATE PROCEDURE` must start one). Elsewhere the script is split
    /// into statements, except for SQLite, which runs a whole script itself
    /// and so keeps trigger bodies intact.
    public static func batches(_ script: String, engine: DbEngine) -> [String] {
        switch engine {
        case .mssql:
            var batches: [String] = []
            var current: [Substring] = []
            for line in script.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.caseInsensitiveCompare("GO") == .orderedSame {
                    batches.append(current.joined(separator: "\n"))
                    current = []
                } else {
                    current.append(line)
                }
            }
            batches.append(current.joined(separator: "\n"))
            return batches.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        case .sqlite:
            let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        case .postgres, .mysql:
            return SQLStatementSplitter.split(script, dialect: engine).map(\.text)
        }
    }

    /// Run every batch. With `stopOnError`, the first failure ends the run
    /// and is thrown; otherwise failures are collected and returned.
    @discardableResult
    public static func run(
        _ batches: [String], on connection: any DatabaseConnection, stopOnError: Bool,
        progress: @Sendable (_ done: Int, _ total: Int) -> Void
    ) async throws -> [String] {
        var failures: [String] = []
        for (index, batch) in batches.enumerated() {
            try Task.checkCancellation()
            do {
                _ = try await connection.execute(sql: batch)
            } catch {
                let message = "Batch \(index + 1): \((error as? LocalizedError)?.errorDescription ?? "\(error)")"
                if stopOnError { throw DBKonnError.query(message) }
                failures.append(message)
            }
            progress(index + 1, batches.count)
        }
        return failures
    }
}
