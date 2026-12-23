import DBKonnCore
import Foundation
import Observation

/// One statement's outcome in the SQL editor's result strip.
public struct StatementOutcome: Identifiable, Sendable {
    public nonisolated let id: UUID
    public let sql: String
    public let result: QueryResult?
    public let error: String?
    /// Non-nil when more rows exist than ``result`` holds (the row cap
    /// stopped the fetch): the number of rows kept.
    public let truncatedFrom: Int?
    /// The schema or database setting it ran under, when one was in effect:
    /// more rows may only come from the same place.
    let context: String?

    public init(
        id: UUID = UUID(), sql: String, result: QueryResult?, error: String?, truncatedFrom: Int? = nil,
        context: String? = nil
    ) {
        self.id = id
        self.sql = sql
        self.result = result
        self.error = error
        self.truncatedFrom = truncatedFrom
        self.context = context
    }

    public var summary: String {
        if let error { return "Error: \(error.split(separator: "\n").first ?? "")" }
        guard let result else { return "" }
        if !result.columns.isEmpty {
            let capped = truncatedFrom == nil ? "" : "+"
            return "\(result.rowCount)\(capped) rows · \(result.executionTimeMs) ms"
        }
        return "\(result.affectedRows ?? 0) affected · \(result.executionTimeMs) ms"
    }
}

struct QueryTimedOut: Error { let seconds: Int }

/// The result of an Explain: a parsed plan, or why there is none.
public struct ExplainOutcome: Identifiable, Sendable {
    public nonisolated let id = UUID()
    public let sql: String
    public let engine: DbEngine
    public let analyze: Bool
    public let plan: QueryPlan?
    public let error: String?
    public let elapsedMs: Int
    /// Something the person should know about how the plan was obtained.
    public let note: String?
}

/// A SQL editor tab.
@MainActor @Observable
public final class QueryTab: Identifiable {
    public nonisolated let id = UUID()
    public var title: String
    public var sql: String {
        didSet { validate() }
    }
    public private(set) var outcomes: [StatementOutcome] = []
    public var selectedOutcomeID: UUID?
    public private(set) var running = false
    /// The advisory syntax marker. Never blocks running.
    public private(set) var syntaxError: SQLParseError?
    /// The editor's selection (UTF-16), kept so menu commands can act on it.
    public var selection = NSRange(location: 0, length: 0)

    /// The plan from the last Explain; shown while ``showingPlan``.
    public private(set) var explainOutcome: ExplainOutcome?
    public var showingPlan = false
    public private(set) var explaining = false

    /// Schema-aware completion for this editor. Nil only if the session is gone.
    @ObservationIgnored public let completion: SchemaCompletionSource

    @ObservationIgnored private weak var session: ConnectionSession?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(session: ConnectionSession, title: String, sql: String) {
        self.session = session
        self.title = title
        self.sql = sql
        self.completion = SchemaCompletionSource(session: session)
        validate()
    }

    public var engine: DbEngine { session?.engine ?? .sqlite }
    public var selectedOutcome: StatementOutcome? {
        outcomes.first { $0.id == selectedOutcomeID } ?? outcomes.last
    }

    /// The selected result, when it has rows to export.
    public var exportableResult: QueryResult? {
        guard let result = selectedOutcome?.result, !result.columns.isEmpty else { return nil }
        return result
    }

    private func validate() {
        if case .failure(let error) = SQLValidator.validateSQL(sql, engine: engine) {
            syntaxError = error
        } else {
            syntaxError = nil
        }
    }

    public enum Scope {
        case all
        /// The statement under the caret (UTF-16 offset) — ⌘⏎.
        case statement(at: Int)
        /// A selected range of the text.
        case selection(NSRange)
        /// One given statement, e.g. a re-run.
        case text(String)
    }

    /// Run statements one at a time, one result tab each, stopping at the
    /// first error.
    public func run(_ scope: Scope) {
        guard !running, let session else { return }
        let statements: [String]
        switch scope {
        case .all:
            statements = SQLStatementSplitter.split(sql, dialect: engine).map(\.text)
        case .statement(let offset):
            statements = SQLStatementSplitter.statement(containing: offset, in: sql, dialect: engine)
                .map { [$0.text] }
                ?? SQLStatementSplitter.split(sql, dialect: engine).map(\.text)
        case .selection(let range):
            let text = (sql as NSString).substring(with: range)
            statements = SQLStatementSplitter.split(text, dialect: engine).map(\.text)
        case .text(let text):
            statements = [text]
        }
        guard !statements.isEmpty else { return }

        let connection = session.connection
        running = true
        outcomes = []
        session.setStatus("Running…")
        let (timeout, rowCap) = (QueryLimits.timeoutSeconds, QueryLimits.rowCap)
        let maxRows = rowCap > 0 ? rowCap : nil  // drivers stop reading at the cap
        let changing = statements.filter(StatementClassifier.changesData)
        task = Task { [weak self] in
            if !changing.isEmpty {
                let first = changing[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let preview = first.count > 240 ? String(first.prefix(240)) + "…" : first
                let more = changing.count > 1 ? "\n\n(+\(changing.count - 1) more that change data)" : ""
                let go = await session.confirmChange(
                    "Run \(changing.count == 1 ? "this change" : "\(changing.count) changes")",
                    detail: preview + more, action: "Run")
                if !go {
                    self?.running = false
                    session.setStatus("Cancelled")
                    return
                }
            }
            var contextApplied = false
            for statement in statements {
                if Task.isCancelled { break }
                let outcome: StatementOutcome
                do {
                    // A leading ROLLBACK must get through first: an aborted
                    // transaction refuses the context statement too.
                    if !contextApplied, !StatementClassifier.endsTransaction(statement) {
                        try await session.applyQueryContext()
                        contextApplied = true
                    }
                    let raw: QueryResult
                    if timeout > 0 {
                        raw = try await Deadline.run(
                            .seconds(timeout), onTimeout: QueryTimedOut(seconds: timeout)
                        ) { try await connection.execute(sql: statement, binds: [], maxRows: maxRows) }
                    } else {
                        raw = try await connection.execute(sql: statement, binds: [], maxRows: maxRows)
                    }
                    let (result, total) = QueryLimits.capped(raw, cap: rowCap)
                    outcome = StatementOutcome(
                        sql: statement, result: result, error: nil, truncatedFrom: total,
                        context: await connection.sessionContext?.value)
                } catch let error as QueryTimedOut {
                    outcome = StatementOutcome(
                        sql: statement, result: nil, error: QueryLimits.timeoutMessage(seconds: error.seconds))
                } catch {
                    outcome = StatementOutcome(sql: statement, result: nil, error: error.userMessage)
                }
                guard let self else { return }
                session.recordHistory(statement)
                outcomes.append(outcome)
                selectedOutcomeID = outcome.id
                if outcome.error != nil { break }
            }
            guard let self else { return }
            running = false
            let failed = outcomes.contains { $0.error != nil }
            session.setStatus(failed ? "Query failed" : "Ran \(outcomes.count) statement(s)")
            await session.syncTransactionState()
            // DDL may have changed the schema tree.
            if statements.contains(where: { !StatementClassifier.statementReturnsRows($0) }) {
                completion.invalidate()
                await session.refreshTables()
            }
        }
    }

    // MARK: - Load more

    public private(set) var loadingMore = false

    /// The statement that fetches the rows after `outcome`'s, when paging it
    /// is safe; nil means only "Raise cap & re-run" applies.
    public func nextPageSQL(for outcome: StatementOutcome) -> String? {
        guard outcome.error == nil, let result = outcome.result, outcome.truncatedFrom != nil,
            result.rows.count < ResultPaging.maxLoadedRows
        else { return nil }
        let size = min(ResultPaging.pageSize(rowCap: QueryLimits.rowCap), ResultPaging.maxLoadedRows - result.rows.count)
        return ResultPaging.nextPage(engine: engine, statement: outcome.sql, offset: result.rows.count, pageSize: size)
    }

    public func canLoadMore(_ outcome: StatementOutcome) -> Bool { nextPageSQL(for: outcome) != nil }

    /// Whether page boundaries are well defined for `outcome`'s statement.
    public func pagesAreOrdered(_ outcome: StatementOutcome) -> Bool {
        ResultPaging.hasTopLevelOrderBy(engine: engine, statement: outcome.sql)
    }

    /// Fetch the next chunk of the selected result and append it. The chunk is
    /// bounded by the row cap (at most ``ResultPaging/maxPageSize`` rows) and
    /// the total by ``ResultPaging/maxLoadedRows``.
    public func loadMore() {
        guard !running, let session, let outcome = selectedOutcome, let before = outcome.result,
            let paged = nextPageSQL(for: outcome)
        else { return }
        let size = min(ResultPaging.pageSize(rowCap: QueryLimits.rowCap), ResultPaging.maxLoadedRows - before.rows.count)
        let connection = session.connection
        let timeout = QueryLimits.timeoutSeconds
        running = true
        loadingMore = true
        session.setStatus("Loading more rows…")
        task = Task { [weak self] in
            var message: String?
            var page: QueryResult?
            do {
                try await session.applyQueryContext()
                guard await connection.sessionContext?.value == outcome.context else {
                    throw DBKonnError.unsupported(
                        "The schema changed since this query ran, so more rows could come from another table. Run the query again.")
                }
                // `size + 1` rows were asked for: the extra one only says more follow.
                if timeout > 0 {
                    page = try await Deadline.run(
                        .seconds(timeout), onTimeout: QueryTimedOut(seconds: timeout)
                    ) { try await connection.execute(sql: paged, binds: [], maxRows: size + 1) }
                } else {
                    page = try await connection.execute(sql: paged, binds: [], maxRows: size + 1)
                }
            } catch let error as QueryTimedOut {
                message = QueryLimits.timeoutMessage(seconds: error.seconds)
            } catch {
                message = error.userMessage
            }
            guard let self else { return }
            running = false
            loadingMore = false
            if let page, page.columns.count != before.columns.count, !page.rows.isEmpty {
                message = "The next page came back with different columns; re-run the query instead."
            }
            if let message {
                session.setStatus("Load more failed")
                session.report(message)
                return
            }
            guard let page, let index = outcomes.firstIndex(where: { $0.id == outcome.id }) else { return }
            var merged = before
            merged.rows += page.rows.prefix(size)
            merged.rowCount = merged.rows.count
            merged.executionTimeMs += page.executionTimeMs
            let more = page.rows.count > size
            merged.truncated = more
            outcomes[index] = StatementOutcome(
                id: outcome.id, sql: outcome.sql, result: merged, error: nil,
                truncatedFrom: more ? merged.rows.count : nil, context: outcome.context)
            session.setStatus("Loaded \(merged.rows.count.formatted()) rows")
        }
    }

    /// For statements that cannot be paged: raise the row cap one step and
    /// run the statement again.
    public func raiseCapAndRerun(_ outcome: StatementOutcome) {
        guard !running, let next = QueryLimits.nextRowCap(after: QueryLimits.rowCap) else { return }
        QueryLimits.rowCap = next
        run(.text(outcome.sql))
    }

    /// ⌘⏎: the selection when there is one, else the statement under the caret.
    public func runAtCaret() {
        run(selection.length > 0 ? .selection(selection) : .statement(at: selection.location))
    }

    /// Stop the running statement — the task's cancellation reaches the
    /// driver, which asks the server to abandon it.
    public func cancel() {
        task?.cancel()
    }

    // MARK: - Explain

    /// The statement Explain acts on: the selection, else the statement under
    /// the caret.
    public func explainTarget() -> String? {
        let length = (sql as NSString).length
        if selection.length > 0, NSMaxRange(selection) <= length {
            let text = (sql as NSString).substring(with: selection)
            return SQLStatementSplitter.split(text, dialect: engine).first?.text
        }
        return SQLStatementSplitter.statement(containing: selection.location, in: sql, dialect: engine)?.text
    }

    public var canExplain: Bool { ExplainRequest.supportsExplain(engine) }

    /// Show the execution plan of the statement under the caret.
    ///
    /// With `analyze` the statement is *executed* (Postgres, MySQL). A data
    /// change is wrapped in a transaction that is rolled back afterwards, and
    /// confirmed first: through the connection's production guard when it has
    /// one, else through `acknowledge`.
    public func explain(analyze: Bool, acknowledge: (@MainActor (String) async -> Bool)? = nil) {
        guard !running, !explaining, let session else { return }
        let engine = self.engine
        func fail(_ message: String) {
            explainOutcome = ExplainOutcome(
                sql: "", engine: engine, analyze: analyze, plan: nil, error: message, elapsedMs: 0, note: nil)
            showingPlan = true
        }
        guard let statement = explainTarget() else {
            session.report("Put the caret inside a statement to explain it.")
            return
        }
        let request: ExplainRequest
        do {
            request = try ExplainRequest.build(
                engine: engine, statement: statement, analyze: analyze && ExplainRequest.supportsAnalyze(engine))
        } catch {
            fail(error.userMessage)
            return
        }

        let connection = session.connection
        let timeout = QueryLimits.timeoutSeconds
        let changes = request.executes && StatementClassifier.changesData(statement)
        explaining = true
        session.setStatus("Explaining…")
        task = Task { [weak self] in
            if changes {
                let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
                let preview = trimmed.count > 240 ? String(trimmed.prefix(240)) + "…" : trimmed
                let warning = "Analyze runs this statement for real. DBKonn rolls the change back afterwards."
                let go: Bool
                if session.config.confirmWrites {
                    go = await session.confirmChange(
                        "Explain Analyze (executes the statement)", detail: warning + "\n\n" + preview, action: "Run")
                } else {
                    go = await acknowledge?(warning + "\n\n" + preview) ?? false
                }
                if !go {
                    self?.explaining = false
                    session.setStatus("Cancelled")
                    return
                }
            }
            do {
                try await session.applyQueryContext()
            } catch {
                session.setStatus("Explain failed")
                self?.finishExplain(ExplainOutcome(
                    sql: statement, engine: engine, analyze: request.executes, plan: nil,
                    error: error.userMessage, elapsedMs: 0, note: nil))
                return
            }

            var rollback = false
            var note: String?
            if changes {
                if await connection.isInTransaction {
                    note = "Ran inside your open transaction. Roll it back to undo the statement's changes."
                } else {
                    do {
                        try await connection.beginTransaction()
                        rollback = true
                    } catch {
                        self?.explaining = false
                        session.setStatus("Explain failed")
                        self?.finishExplain(ExplainOutcome(
                            sql: statement, engine: engine, analyze: true, plan: nil,
                            error: "Could not open a transaction to protect the data: \(error.userMessage)",
                            elapsedMs: 0, note: nil))
                        return
                    }
                }
            }

            let clock = ContinuousClock()
            let start = clock.now
            var plan: QueryPlan?
            var failure: String?
            do {
                let raw: QueryResult
                if timeout > 0 {
                    raw = try await Deadline.run(
                        .seconds(timeout), onTimeout: QueryTimedOut(seconds: timeout)
                    ) { try await connection.execute(sql: request.sql) }
                } else {
                    raw = try await connection.execute(sql: request.sql)
                }
                plan = try PlanParser.parse(raw, format: request.format, analyzed: request.executes)
            } catch let error as QueryTimedOut {
                failure = QueryLimits.timeoutMessage(seconds: error.seconds)
            } catch {
                failure = error.userMessage
            }
            if rollback {
                do {
                    try await connection.rollbackTransaction()
                    note = "The statement was executed; its changes were rolled back."
                } catch {
                    note = "The statement was executed and the rollback failed: \(error.userMessage). A transaction may still be open."
                }
            }
            await session.syncTransactionState()
            guard let self else { return }
            let elapsed = Int((clock.now - start).millisecondsUInt64)
            session.setStatus(failure == nil ? "Explained" : "Explain failed")
            finishExplain(ExplainOutcome(
                sql: statement, engine: engine, analyze: request.executes, plan: plan, error: failure,
                elapsedMs: elapsed, note: note))
        }
    }

    private func finishExplain(_ outcome: ExplainOutcome) {
        explaining = false
        explainOutcome = outcome
        showingPlan = true
    }
}
