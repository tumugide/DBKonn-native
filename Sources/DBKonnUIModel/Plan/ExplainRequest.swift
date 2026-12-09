import DBKonnCore
import Foundation

public enum ExplainError: Error, Equatable, LocalizedError {
    case empty
    case alreadyExplain
    case unsupported(String)
    case noPlan(String)

    public var errorDescription: String? {
        switch self {
        case .empty: "There is no statement to explain."
        case .alreadyExplain: "This statement is already an EXPLAIN. Put the caret in the statement itself."
        case .unsupported(let message), .noPlan(let message): message
        }
    }
}

/// The SQL to run to obtain a plan, and how to read what comes back.
public struct ExplainRequest: Sendable, Equatable {
    public var sql: String
    public var format: PlanFormat
    /// Whether the statement is executed for real (Postgres `ANALYZE`,
    /// MySQL `EXPLAIN ANALYZE`).
    public var executes: Bool

    /// Whether `engine` can run a statement and report measured timings.
    public static func supportsAnalyze(_ engine: DbEngine) -> Bool {
        engine == .postgres || engine == .mysql
    }

    /// Whether `engine` can produce a plan at all.
    public static func supportsExplain(_ engine: DbEngine) -> Bool { engine != .mssql }

    /// Build the explain statement for one statement of SQL.
    ///
    /// `analyze` is ignored on engines that cannot do it (SQLite); check
    /// ``executes`` for what will actually happen.
    public static func build(engine: DbEngine, statement: String, analyze: Bool) throws -> ExplainRequest {
        var body = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        while body.hasSuffix(";") {
            body = String(body.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !body.isEmpty else { throw ExplainError.empty }
        let leading = String(StatementClassifier.stripLeadingNoise(body)).lowercased()
        if leading.hasPrefix("explain") && !(leading.dropFirst(7).first?.isLetter ?? false) {
            throw ExplainError.alreadyExplain
        }
        switch engine {
        case .postgres:
            let options = analyze ? "ANALYZE, FORMAT JSON" : "FORMAT JSON"
            return ExplainRequest(sql: "EXPLAIN (\(options)) \(body)", format: .postgresJSON, executes: analyze)
        case .mysql:
            return analyze
                ? ExplainRequest(sql: "EXPLAIN ANALYZE \(body)", format: .mysqlTree, executes: true)
                : ExplainRequest(sql: "EXPLAIN FORMAT=JSON \(body)", format: .mysqlJSON, executes: false)
        case .sqlite:
            return ExplainRequest(sql: "EXPLAIN QUERY PLAN \(body)", format: .sqliteQueryPlan, executes: false)
        case .mssql:
            // SET SHOWPLAN_TEXT must be switched on and off around the
            // statement on one connection, and the plan arrives as the second
            // result set — which the driver does not surface. Say so rather
            // than leave a session stuck in plan-only mode.
            throw ExplainError.unsupported(
                "Execution plans are not supported for SQL Server yet. Use SSMS or Azure Data Studio's estimated plan.")
        }
    }
}
