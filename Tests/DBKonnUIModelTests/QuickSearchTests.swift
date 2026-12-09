import DBKonnCore
import Testing

@testable import DBKonnUIModel

@Suite("Quick search")
struct QuickSearchTests {
    static let columns = [
        ColumnInfo(name: "id", dataType: "integer", nullable: false, isPrimaryKey: true),
        ColumnInfo(name: "email", dataType: "varchar", nullable: true, isPrimaryKey: false),
        ColumnInfo(name: "created", dataType: "timestamp", nullable: true, isPrimaryKey: false),
        ColumnInfo(name: "avatar", dataType: "blob", nullable: true, isPrimaryKey: false),
    ]

    @Test(
        "every match mode passes the WHERE guard on every engine",
        arguments: DbEngine.allCases, QuickSearch.Match.allCases)
    func passesGuard(engine: DbEngine, match: QuickSearch.Match) throws {
        for column in [nil, "email", "id", "created"] as [String?] {
            let search = QuickSearch(text: "50%_o'k\\", column: column, match: match)
            let filter = try #require(WhereCompiler.compile(
                [FilterRule(column: "id", op: .greater, value: "1", conjunction: .or),
                 FilterRule(column: "email", op: .isNotNull)],
                engine: engine, search: search, columns: Self.columns))
            try SQLValidator.requireValidWhereClause(filter.clause, engine: engine)
            // Every bind has exactly one placeholder.
            let n = filter.binds.count
            switch engine {
            case .mysql, .sqlite:
                #expect(filter.clause.filter { $0 == "?" }.count == n)
            case .postgres, .mssql:
                let marker = engine == .postgres ? "$" : "@p"
                #expect(filter.clause.contains("\(marker)\(n)") && !filter.clause.contains("\(marker)\(n + 1)"))
            }
        }
    }

    @Test("all columns skips binary ones; text columns are not cast")
    func allColumns() throws {
        let filter = try #require(WhereCompiler.compile(
            [], engine: .postgres, search: QuickSearch(text: "ann"), columns: Self.columns))
        #expect(filter.clause == #"("id"::text ILIKE $1 ESCAPE '\' OR "email" ILIKE $2 ESCAPE '\' OR CAST("created" AS TEXT) ILIKE $3 ESCAPE '\')"#
            || filter.clause == #"(CAST("id" AS TEXT) ILIKE $1 ESCAPE '\' OR "email" ILIKE $2 ESCAPE '\' OR CAST("created" AS TEXT) ILIKE $3 ESCAPE '\')"#)
        #expect(filter.binds == [.text("%ann%"), .text("%ann%"), .text("%ann%")])
    }

    @Test("equals on a number compares numbers, and a word never matches one")
    func numericEquals() throws {
        let number = try #require(WhereCompiler.compile(
            [], engine: .mysql, search: QuickSearch(text: "42", column: "id", match: .equals), columns: Self.columns))
        #expect(number.clause == "`id` = ?")
        #expect(number.binds == [.integer(42)])
        let word = try #require(WhereCompiler.compile(
            [], engine: .mysql, search: QuickSearch(text: "ann", column: "id", match: .equals), columns: Self.columns))
        #expect(word.clause == "1 = 0")
    }

    @Test("advanced rules are AND-ed with the search, kept together in parentheses")
    func combined() throws {
        let filter = try #require(WhereCompiler.compile(
            [FilterRule(column: "id", op: .equal, value: "1", conjunction: .or),
             FilterRule(column: "id", op: .equal, value: "2")],
            engine: .sqlite, columnTypes: ["id": "integer"],
            search: QuickSearch(text: "x", column: "email"), columns: Self.columns))
        #expect(filter.clause == #"LOWER("email") LIKE LOWER(?) ESCAPE '\' AND ("id" = ? OR "id" = ?)"#)
        #expect(filter.binds == [.text("%x%"), .integer(1), .integer(2)])
    }

    @Test("an empty search adds nothing")
    func empty() {
        #expect(WhereCompiler.compile([], engine: .sqlite, search: QuickSearch(text: "  "), columns: Self.columns) == nil)
    }
}
