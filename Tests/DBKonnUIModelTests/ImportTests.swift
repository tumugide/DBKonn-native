import DBKonnCore
import Foundation
import Testing

@testable import DBKonnUIModel

@Suite("CSV import")
struct ImportTests {
    @Test("quoted fields, escaped quotes, and newlines inside quotes")
    func quoting() {
        let table = CSVParser.parse("a,b,c\n1,\"x, \"\"y\"\"\",\"multi\nline\"\n")
        #expect(table.headers == ["a", "b", "c"])
        #expect(table.rows == [["1", "x, \"y\"", "multi\nline"]])
    }

    @Test("CRLF and bare CR line endings, a BOM, blank lines, and no final newline")
    func lineEndings() {
        #expect(CSVParser.parse("\u{FEFF} id ,name\r\n1,a\r\n\r\n2,b").rows == [["1", "a"], ["2", "b"]])
        #expect(CSVParser.parse("\u{FEFF} id ,name\r\n1,a").headers == ["id", "name"])
        #expect(CSVParser.parse("a\r1\r2").rows == [["1"], ["2"]])
    }

    @Test("short rows are padded; empty input has no headers")
    func shapes() {
        #expect(CSVParser.parse("a,b,c\n1\n").rows == [["1", "", ""]])
        #expect(CSVParser.parse("\n \n") == CSVTable(headers: [], rows: []))
        #expect(CSVParser.parse("a,b\n\"\",x").rows == [["", "x"]])
        #expect(CSVParser.parse("a\tb\n1\t2", separator: "\t").rows == [["1", "2"]])
    }

    @Test("headers match table columns case-insensitively; the rest are ignored")
    func mapping() throws {
        let plan = try CSVImportPlan(headers: ["NAME", "extra", "Id", "id"], tableColumns: ["id", "name", "created"])
        #expect(plan.targetColumns == ["name", "id"])
        #expect(plan.sourceIndexes == [0, 2])
        #expect(plan.ignoredHeaders == ["extra", "id"])
        #expect(throws: DBKonnError.self) { try CSVImportPlan(headers: ["x"], tableColumns: ["id"]) }
    }

    @Test("batched INSERTs bind values, with empty fields as NULL")
    func statements() throws {
        let plan = try CSVImportPlan(headers: ["id", "name"], tableColumns: ["id", "name"])
        let rows = (1...150).map { ["\($0)", $0 == 2 ? "" : "n\($0)"] }
        let pg = plan.statements(engine: .postgres, schema: nil, table: "t", rows: rows)
        #expect(pg.count == 2)
        #expect(pg[0].sql.hasPrefix("INSERT INTO \"public\".\"t\" (\"id\", \"name\") VALUES\n($1, $2),\n($3, $4)"))
        #expect(pg[0].binds.count == 200)
        #expect(pg[0].binds[3] == .null)
        #expect(pg[1].binds.first == .text("101"))
        let mssql = plan.statements(engine: .mssql, schema: "s", table: "t", rows: [["1", "a"]])
        #expect(mssql[0].sql == "INSERT INTO [s].[t] ([id], [name]) VALUES\n(@p1, @p2)")
    }

    @Test("wide tables get smaller batches so no statement binds over the limit")
    func wide() throws {
        let columns = (0..<50).map { "c\($0)" }
        let plan = try CSVImportPlan(headers: columns, tableColumns: columns)
        let statements = plan.statements(
            engine: .sqlite, schema: nil, table: "t", rows: Array(repeating: Array(repeating: "v", count: 50), count: 45))
        #expect(statements.map { $0.binds.count } == [950, 950, 350])
    }
}

@Suite("Workspace snapshot")
struct WorkspaceSnapshotTests {
    @Test("round-trips through its file")
    func roundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "dbkonn-workspace-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let snapshot = WorkspaceSnapshot(
            activeConnectionID: "c1",
            sessions: [
                .init(
                    connectionID: "c1", database: "app", schema: "public", activeTabIndex: 1,
                    tabs: [
                        .query(title: "Query 1", sql: "select 1"),
                        .table(.init(
                            schema: "public", name: "users", kind: .view, orderBy: "id", orderDesc: true,
                            pageSize: 250, filterRules: [FilterRule(column: "id", op: .greater, value: "5")])),
                    ])
            ])
        snapshot.save(to: url)
        #expect(WorkspaceSnapshot.load(from: url) == snapshot)
        try Data("not json".utf8).write(to: url)
        #expect(WorkspaceSnapshot.load(from: url) == nil)
    }
}
