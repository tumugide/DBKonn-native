import DBKonnCore
import DBKonnUIModel
import Foundation
import Testing

@testable import DBKonnDrivers

/// The explain pipeline end to end against an in-memory SQLite database:
/// request SQL, the driver's real result shape, and the parser.
@Suite("Explain on SQLite")
struct ExplainSQLiteTests {
    @Test("EXPLAIN QUERY PLAN parses into a tree with a scan warning")
    func queryPlan() async throws {
        let db = try SQLiteDriver(config: ConnectionConfig(id: "explain", engine: .sqlite, filePath: ":memory:"))
        _ = try await db.execute(sql: "CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)")
        _ = try await db.execute(sql: "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER, total REAL)")
        _ = try await db.execute(sql: "CREATE INDEX idx_orders_user ON orders(user_id)")

        let request = try ExplainRequest.build(
            engine: .sqlite,
            statement: "SELECT * FROM users u JOIN orders o ON o.user_id = u.id WHERE u.email = 'a' ORDER BY o.total;",
            analyze: true)
        #expect(!request.executes)
        let raw = try await db.execute(sql: request.sql)
        let plan = try PlanParser.parse(raw, format: request.format, analyzed: false)

        let rows = plan.rows.map(\.node)
        // The planner may drive the join from either table; what matters is
        // that the parser reads the driver's real rows into typed nodes.
        #expect(rows.contains { $0.title == "Scan" && $0.relation != nil && $0.warning != nil })
        #expect(rows.contains { $0.title == "Search" && $0.index != nil })
        #expect(rows.contains { $0.title.contains("TEMP B-TREE") })
        #expect(plan.nodeCount >= 3)
        #expect(!plan.raw.isEmpty)
    }
}
