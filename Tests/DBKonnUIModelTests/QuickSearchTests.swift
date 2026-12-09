import Foundation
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
        #expect(filter.clause == #"("email" ILIKE $1 ESCAPE '\' OR CAST("created" AS TEXT) ILIKE $2 ESCAPE '\')"#)
        #expect(filter.binds == [.text("%ann%"), .text("%ann%")])
    }

    @Test("ids and foreign keys are skipped unless asked for; uuid is cast")
    func keysSkipped() throws {
        let columns = [
            ColumnInfo(name: "id", dataType: "uuid", nullable: false, isPrimaryKey: true),
            ColumnInfo(name: "account", dataType: "uuid", nullable: true, isPrimaryKey: false),
            ColumnInfo(name: "owner_id", dataType: "uuid", nullable: true, isPrimaryKey: false),
            ColumnInfo(name: "name", dataType: "text", nullable: true, isPrimaryKey: false),
            ColumnInfo(name: "kind", dataType: "mood", nullable: true, isPrimaryKey: false),
        ]
        let search = QuickSearch(text: "ann")
        let plain = try #require(WhereCompiler.compile(
            [], engine: .postgres, search: search, columns: columns, keyColumns: ["account"]))
        #expect(!plain.clause.contains("\"id\"") && !plain.clause.contains("account") && !plain.clause.contains("owner_id"))
        #expect(plain.clause.contains(#""name" ILIKE"#))
        // Picking the column by name searches it, cast so Postgres accepts it.
        let picked = try #require(WhereCompiler.compile(
            [], engine: .postgres, search: QuickSearch(text: "ab", column: "id"), columns: columns))
        #expect(picked.clause == #"CAST("id" AS TEXT) ILIKE $1 ESCAPE '\'"#)
        var withKeys = search
        withKeys.includeKeys = true
        let all = try #require(WhereCompiler.compile([], engine: .postgres, search: withKeys, columns: columns))
        #expect(all.clause.contains(#"CAST("id" AS TEXT)"#) && all.clause.contains(#"CAST("kind" AS TEXT)"#))
    }

    @Test("a filter rule's LIKE on a uuid column casts it")
    func ruleOnUUID() throws {
        let filter = try #require(WhereCompiler.compile(
            [FilterRule(column: "id", op: .ilike, value: "ab")], engine: .postgres, columnTypes: ["id": "uuid"]))
        #expect(filter.clause.hasPrefix(#"CAST("id" AS TEXT) ILIKE"#))
    }

    @Test("old saved searches decode")
    func oldSnapshot() throws {
        let old = Data(#"{"text":"x","match":"contains"}"#.utf8)
        let decoded = try JSONDecoder().decode(QuickSearch.self, from: old)
        #expect(decoded.includeKeys == false && decoded.text == "x")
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
