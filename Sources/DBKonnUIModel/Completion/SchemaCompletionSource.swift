import DBKonnCore
import Foundation

/// Feeds ``SQLCompletionEngine`` from a session's cached metadata and fetches
/// what is missing in the background. Asking for suggestions never waits on
/// the database: whatever is cached answers immediately, and `onChange` fires
/// when a fetch lands so the list can refresh.
@MainActor
public final class SchemaCompletionSource {
    private weak var session: ConnectionSession?
    public let engine: DbEngine

    private var columns: [SQLTableKey: [ColumnInfo]] = [:]
    private var otherSchemas: [String: [TableInfo]] = [:]
    private var inFlight = Set<String>()
    private var failed = Set<String>()
    private var tablesSignature = 0

    /// Called after a background fetch stored new metadata.
    public var onChange: (@MainActor () -> Void)?

    public init(session: ConnectionSession) {
        self.session = session
        self.engine = session.engine
    }

    /// Forget cached columns, e.g. after DDL changed a table.
    public func invalidate() {
        columns.removeAll()
        otherSchemas.removeAll()
        failed.removeAll()
    }

    public func complete(sql: String, caret: Int) -> (context: SQLCompletionContext, suggestions: [SQLSuggestion]) {
        let context = SQLCompletionAnalyzer.analyze(sql, caret: caret, dialect: engine)
        guard let session, context.kind != .none else { return (context, []) }

        let signature = session.tables.map { "\($0.schema).\($0.name).\($0.tableType)" }.hashValue
        if signature != tablesSignature {
            tablesSignature = signature
            columns.removeAll()
            failed.removeAll()
        }

        let selected = session.schemaArgument
        var tables = otherSchemas
        tables[selected ?? ""] = session.tables
        let metadata = SQLCompletionMetadata(
            engine: engine, selectedSchema: selected,
            schemas: engine == .sqlite ? [] : session.schemas.map(\.name),
            tables: tables, columns: columns)
        let result = SQLCompletionEngine.suggest(context, metadata: metadata)
        fetch(result, session: session)
        return (context, result.suggestions)
    }

    // MARK: - Background fetches

    private func fetch(_ result: SQLCompletionResult, session: ConnectionSession) {
        // A running statement owns the connection; asking it for metadata now
        // would only queue behind it. The next keystroke tries again.
        guard !session.isBusy else { return }
        let connection = session.connection

        for key in result.missingColumns {
            let token = "c|\(key.schema)|\(key.name)"
            guard !inFlight.contains(token), !failed.contains(token) else { continue }
            inFlight.insert(token)
            Task { [weak self] in
                let schema = key.schema.isEmpty ? nil : key.schema
                do {
                    let details = try await withTimeout("columns of \(key.name)", limit: .seconds(15)) {
                        try await connection.describeTable(schema: schema, table: key.name)
                    }
                    self?.columns[key] = details.columns
                } catch {
                    self?.failed.insert(token)
                }
                self?.inFlight.remove(token)
                self?.onChange?()
            }
        }
        for schema in result.missingSchemas where schema != (session.schemaArgument ?? "") {
            let token = "s|\(schema)"
            guard !inFlight.contains(token), !failed.contains(token) else { continue }
            inFlight.insert(token)
            Task { [weak self] in
                do {
                    let tables = try await withTimeout("tables of \(schema)", limit: .seconds(15)) {
                        try await connection.listTables(schema: schema)
                    }
                    self?.otherSchemas[schema] = tables
                } catch {
                    self?.failed.insert(token)
                }
                self?.inFlight.remove(token)
                self?.onChange?()
            }
        }
    }
}
