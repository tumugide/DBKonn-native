import DBKonnCore
import Foundation
import Testing

@testable import DBKonnUIModel

@Suite("Query limits")
struct QueryLimitsTests {
    static func result(_ n: Int) -> QueryResult {
        QueryResult(
            columns: [ColumnInfo(name: "id", dataType: "integer", nullable: false, isPrimaryKey: true)],
            rows: (0..<n).map { [.integer(Int64($0))] }, rowCount: n)
    }

    @Test("cap truncates and reports the original total")
    func caps() {
        let (r, total) = QueryLimits.capped(Self.result(50), cap: 10)
        #expect(r.rows.count == 10 && r.rowCount == 10 && total == 50)
    }

    @Test("a result the driver already truncated is reported as capped")
    func driverTruncated() {
        var driverResult = Self.result(10)
        driverResult.truncated = true
        let (r, total) = QueryLimits.capped(driverResult, cap: 10)
        #expect(r.rows.count == 10 && total == 10)
        #expect(QueryLimits.capped(Self.result(50), cap: 10).result.truncated)
    }

    @Test("under the cap, or cap 0, leaves the result alone")
    func untouched() {
        #expect(QueryLimits.capped(Self.result(5), cap: 10).total == nil)
        #expect(QueryLimits.capped(Self.result(50), cap: 0).result.rows.count == 50)
    }

    @Test("defaults keys and values stay put, so saved choices survive")
    func storage() {
        #expect(QueryLimits.timeoutKey == "dbkonn.queryTimeoutSeconds" && QueryLimits.defaultTimeoutSeconds == 60)
        #expect(QueryLimits.rowCapKey == "dbkonn.queryRowCap" && QueryLimits.defaultRowCap == 10_000)
    }

    @Test("a picker can show a value outside the choices, with no limit last")
    func options() {
        #expect(QueryLimits.options(QueryLimits.timeoutChoices, including: 60) == QueryLimits.timeoutChoices)
        #expect(QueryLimits.options(QueryLimits.timeoutChoices, including: 45) == [15, 30, 45, 60, 300, 900, 0])
    }

    @Test("the timeout message points to Settings")
    func messagePointsToSettings() {
        #expect(QueryLimits.timeoutMessage(seconds: 5).contains("Settings"))
    }

    @Test("a statement past the deadline is cancelled with a clear message")
    func timeout() async {
        do {
            _ = try await Deadline.run(.milliseconds(50), onTimeout: QueryTimedOut(seconds: 1)) {
                try await Task.sleep(for: .seconds(10))
                return 1
            }
            Issue.record("expected timeout")
        } catch let error as QueryTimedOut {
            #expect(QueryLimits.timeoutMessage(seconds: error.seconds).contains("timed out after 1s"))
        } catch {
            Issue.record("wrong error \(error)")
        }
    }
}

@Suite("Result paging")
struct ResultPagingTests {
    @Test func appendsLimitOffsetWithOneExtraRow() {
        let sql = ResultPaging.nextPage(engine: .postgres, statement: "select * from t order by id;  ", offset: 100, pageSize: 50)
        #expect(sql == "select * from t order by id\nLIMIT 51 OFFSET 100")
        #expect(ResultPaging.nextPage(engine: .mysql, statement: "SELECT 1 -- c", offset: 0, pageSize: 10)
            == "SELECT 1 -- c\nLIMIT 11 OFFSET 0")
        #expect(ResultPaging.nextPage(engine: .sqlite, statement: "with x as (select 1) select * from x", offset: 5, pageSize: 5) != nil)
    }

    @Test func sqlServerNeedsOrderByAndUsesOffsetFetch() {
        #expect(ResultPaging.nextPage(engine: .mssql, statement: "select * from t", offset: 0, pageSize: 10) == nil)
        #expect(ResultPaging.nextPage(engine: .mssql, statement: "select * from (select id from t order by id desc) x", offset: 0, pageSize: 10) == nil)
        #expect(ResultPaging.nextPage(engine: .mssql, statement: "select * from t order by id", offset: 20, pageSize: 10)
            == "select * from t order by id\nOFFSET 20 ROWS FETCH NEXT 11 ROWS ONLY")
        #expect(ResultPaging.nextPage(engine: .mssql, statement: "select top 5 * from t order by id", offset: 0, pageSize: 10) == nil)
    }

    @Test func refusesStatementsThatShapeTheirOwnWindowOrWrite() {
        for sql in [
            "select * from t limit 5", "select * from t order by id offset 3", "select * into x from t",
            "select * from t for update", "update t set a = 1", "delete from t", "insert into t select 1",
            "with c as (delete from t returning *) select * from c", "select 1; select 2", "show tables",
            "select 'unterminated", "select * from t order by id fetch first 3 rows only",
        ] {
            #expect(!ResultPaging.isPageable(engine: .postgres, statement: sql), "\(sql)")
        }
    }

    @Test func ignoresKeywordsInStringsAndComments() {
        #expect(ResultPaging.isPageable(engine: .postgres, statement: "select 'limit 5' as a /* offset */ from t"))
        #expect(ResultPaging.isPageable(engine: .postgres, statement: "select * from t where a in (select b from u order by b)"))
    }

    @Test func orderByDetection() {
        #expect(ResultPaging.hasTopLevelOrderBy(engine: .postgres, statement: "select * from t order by a"))
        #expect(!ResultPaging.hasTopLevelOrderBy(engine: .postgres, statement: "select * from (select * from t order by a) x"))
    }

    @Test func pageSizesAndCaps() {
        #expect(ResultPaging.pageSize(rowCap: 1_000) == 1_000)
        #expect(ResultPaging.pageSize(rowCap: 100_000) == ResultPaging.maxPageSize)
        #expect(ResultPaging.pageSize(rowCap: 0) == ResultPaging.maxPageSize)
        #expect(QueryLimits.nextRowCap(after: 10_000) == 100_000)
        #expect(QueryLimits.nextRowCap(after: 1_000_000) == nil)
        #expect(QueryLimits.nextRowCap(after: 0) == nil)
    }
}

@Suite("Query context scope")
struct QueryContextScopeTests {
    @Test func sqlServerSchemaIsBrowsingOnly() {
        #expect(QueryContext.schemaEffect(.mssql) == .browsingOnly)
        #expect(QueryContext.contextStatement(engine: .mssql, schema: "sales") == nil)
        #expect(QueryContext.schemaEffect(.postgres) == .resolvesNames)
        #expect(QueryContext.schemaEffect(.sqlite) == .none)
        let help = QueryContext.schemaHelp(engine: .mssql, current: "sales")
        #expect(help.contains("sidebar and completion only") && help.contains("sales.table"))
    }
}
