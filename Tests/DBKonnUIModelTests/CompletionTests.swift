import DBKonnCore
import Foundation
import Testing
@testable import DBKonnUIModel

@Suite("SQL completion context")
struct CompletionContextTests {
    /// Analyse with the caret at `|` in `marked`.
    func analyze(_ marked: String, _ dialect: DbEngine = .postgres) -> SQLCompletionContext {
        let caret = (marked.components(separatedBy: "|")[0] as NSString).length
        return SQLCompletionAnalyzer.analyze(marked.replacingOccurrences(of: "|", with: ""), caret: caret, dialect: dialect)
    }

    @Test func statementStartOffersKeywords() {
        let c = analyze("sel|")
        #expect(c.kind == .keyword)
        #expect(c.prefix == "sel")
        #expect(c.replaceRange == 0..<3)
        #expect(c.triggersAutomatically)
    }

    @Test func afterFromWantsTables() {
        #expect(analyze("select * from |").kind == .tableName)
        #expect(analyze("select * from us|").kind == .tableName)
        #expect(analyze("select * from a join |").kind == .tableName)
        #expect(analyze("select * from a, |").kind == .tableName)
        #expect(analyze("update |").kind == .tableName)
        #expect(analyze("insert into |").kind == .tableName)
    }

    @Test func afterTableNameWantsKeywords() {
        #expect(analyze("select * from users |").kind == .keyword)
    }

    @Test func expressionsInSelectWhereOn() {
        #expect(analyze("select | from users").kind == .expression)
        #expect(analyze("select * from users where |").kind == .expression)
        #expect(analyze("select * from users u join o on |").kind == .expression)
        #expect(analyze("select * from users order by |").kind == .expression)
        #expect(analyze("insert into users (|").kind == .expression)
    }

    @Test func subqueryInsideParensIsItsOwnClause() {
        #expect(analyze("select * from users where id in (select | from t)").kind == .expression)
        #expect(analyze("select * from users where id in (select 1 from |").kind == .tableName)
        // A closed subquery in FROM does not leave the caret inside it.
        #expect(analyze("select * from (select 1) x |").kind == .keyword)
    }

    @Test func qualifiedPath() {
        #expect(analyze("select u.| from users u").kind == .qualified(path: ["u"]))
        #expect(analyze("select public.users.|").kind == .qualified(path: ["public", "users"]))
        let c = analyze("select u.na| from users u")
        #expect(c.kind == .qualified(path: ["u"]))
        #expect(c.prefix == "na")
        #expect(c.triggersAutomatically)
        #expect(analyze("select u.| from users u").triggersAutomatically)
    }

    @Test func quotedQualifier() {
        #expect(analyze("select \"My Table\".| from \"My Table\"").kind == .qualified(path: ["My Table"]))
    }

    @Test func nothingInsideStringsCommentsNumbers() {
        #expect(analyze("select 'ab|c'").kind == .none)
        #expect(analyze("select 1 -- note|").kind == .none)
        #expect(analyze("select /* no|te */ 1").kind == .none)
        #expect(analyze("select 12|3").kind == .none)
        // After a closed string is fine.
        #expect(analyze("select 'abc' |").kind != .none)
    }

    @Test func aliasesAndTablesFromFromAndJoin() {
        let c = analyze("select | from public.users u, items i2 join orders as o on o.user_id = u.id where 1=1")
        #expect(c.tables == [
            SQLTableReference(schema: "public", name: "users", alias: "u"),
            SQLTableReference(name: "items", alias: "i2"),
            SQLTableReference(name: "orders", alias: "o"),
        ])
    }

    @Test func keywordAfterTableIsNotAnAlias() {
        let c = analyze("select | from users where id = 1")
        #expect(c.tables == [SQLTableReference(name: "users")])
        let d = analyze("select | from users left join orders on 1=1")
        #expect(d.tables.map(\.name) == ["users", "orders"])
        #expect(d.tables.allSatisfy { $0.alias == nil })
    }

    @Test func partialTableNameIsNotATableInScope() {
        let c = analyze("select * from us|")
        #expect(c.tables.isEmpty)
    }

    @Test func onlyTheStatementUnderTheCaretCounts() {
        let c = analyze("select * from a; select | from b; select * from c")
        #expect(c.tables.map(\.name) == ["b"])
    }

    @Test func updateAndInsertTargets() {
        #expect(analyze("update users u set |").tables == [SQLTableReference(name: "users", alias: "u")])
        #expect(analyze("insert into users (|) values (1)").tables == [SQLTableReference(name: "users")])
    }

    @Test func quotedPartialReplacesTheQuote() {
        let c = analyze("select * from \"us|")
        #expect(c.isQuoted)
        #expect(c.prefix == "us")
        #expect(c.replaceRange == 14..<17)
    }

    @Test func mysqlBackticks() {
        let c = analyze("select * from `or|", .mysql)
        #expect(c.isQuoted)
        #expect(c.prefix == "or")
    }

    @Test func emptyDocument() {
        let c = analyze("|")
        #expect(c.kind == .keyword)
        #expect(!c.triggersAutomatically)
    }

    @Test func caretMidWordReplacesTheWholeWord() {
        let c = analyze("select * from us|ers")
        #expect(c.prefix == "us")
        #expect(c.replaceRange == 14..<19)
    }
}

@Suite("SQL completion engine")
struct CompletionEngineTests {
    let users = [
        ColumnInfo(name: "id", dataType: "integer", nullable: false, isPrimaryKey: true),
        ColumnInfo(name: "email", dataType: "text", nullable: false, isPrimaryKey: false),
    ]
    let orders = [
        ColumnInfo(name: "id", dataType: "integer", nullable: false, isPrimaryKey: true),
        ColumnInfo(name: "user_id", dataType: "integer", nullable: false, isPrimaryKey: false),
        ColumnInfo(name: "Total", dataType: "numeric", nullable: true, isPrimaryKey: false),
    ]

    func metadata(columns: Bool = true, engine: DbEngine = .postgres, selected: String? = "public") -> SQLCompletionMetadata {
        var m = SQLCompletionMetadata(
            engine: engine, selectedSchema: selected, schemas: ["public", "audit"],
            tables: [
                selected ?? "": [
                    TableInfo(schema: selected ?? "", name: "users", tableType: "table"),
                    TableInfo(schema: selected ?? "", name: "orders", tableType: "table"),
                    TableInfo(schema: selected ?? "", name: "order", tableType: "table"),
                    TableInfo(schema: selected ?? "", name: "active_users", tableType: "view"),
                ]
            ])
        if columns {
            m.columns[SQLTableKey(schema: selected ?? "", name: "users")] = users
            m.columns[SQLTableKey(schema: selected ?? "", name: "orders")] = orders
        }
        return m
    }

    func suggest(_ marked: String, _ m: SQLCompletionMetadata) -> SQLCompletionResult {
        let caret = (marked.components(separatedBy: "|")[0] as NSString).length
        let ctx = SQLCompletionAnalyzer.analyze(
            marked.replacingOccurrences(of: "|", with: ""), caret: caret, dialect: m.engine)
        return SQLCompletionEngine.suggest(ctx, metadata: m)
    }

    @Test func tablesAfterFromFilteredByPrefix() {
        let r = suggest("select * from us|", metadata())
        #expect(r.suggestions.first?.label == "users")
        #expect(r.suggestions.contains { $0.label == "active_users" })
        #expect(!r.suggestions.contains { $0.label == "orders" })
        #expect(r.suggestions.first?.kind == .table)
        #expect(r.suggestions.first { $0.label == "active_users" }?.kind == .view)
    }

    @Test func schemasOfferedAndOtherSchemaNotQualifiedUntilTyped() {
        let r = suggest("select * from |", metadata())
        let audit = r.suggestions.first { $0.label == "audit" }
        #expect(audit?.kind == .schema)
        #expect(audit?.insert == "audit.")
    }

    @Test func columnsAfterAlias() {
        let r = suggest("select u.| from users u", metadata())
        #expect(r.suggestions.map(\.label) == ["email", "id"] || r.suggestions.map(\.label) == ["id", "email"])
        #expect(r.missingColumns.isEmpty)
    }

    @Test func columnsAfterTableNameWithoutAlias() {
        let r = suggest("select users.e| from users", metadata())
        #expect(r.suggestions.map(\.label) == ["email"])
    }

    @Test func aliasShadowsTableName() {
        // `o` is orders; asking `orders.` when it is aliased finds nothing in scope
        // but still resolves the table by name as a fallback.
        let r = suggest("select o.us| from orders o", metadata())
        #expect(r.suggestions.map(\.label) == ["user_id"])
    }

    @Test func expressionOffersColumnsOfFromTables() {
        let r = suggest("select | from users u join orders o on 1=1", metadata())
        let labels = r.suggestions.map(\.label)
        #expect(labels.contains("email"))
        #expect(labels.contains("user_id"))
        #expect(labels.contains("COUNT") || labels.contains("count"))
        // `id` exists in both, so it is inserted qualified.
        let ids = r.suggestions.filter { $0.label == "id" }.map(\.insert)
        #expect(Set(ids) == ["u.id", "o.id"])
    }

    @Test func missingColumnsAreReportedNotBlocked() {
        let r = suggest("select u.| from users u", metadata(columns: false))
        #expect(r.suggestions.isEmpty)
        #expect(r.missingColumns == [SQLTableKey(schema: "public", name: "users")])
    }

    @Test func schemaDotListsItsTablesAndAsksForThemWhenUncached() {
        let r = suggest("select * from audit.|", metadata())
        #expect(r.suggestions.isEmpty)
        #expect(r.missingSchemas == ["audit"])

        var m = metadata()
        m.tables["audit"] = [TableInfo(schema: "audit", name: "log", tableType: "table")]
        #expect(suggest("select * from audit.|", m).suggestions.map(\.label) == ["log"])
    }

    @Test func schemaQualifiedColumns() {
        var m = metadata()
        m.tables["audit"] = [TableInfo(schema: "audit", name: "log", tableType: "table")]
        m.columns[SQLTableKey(schema: "audit", name: "log")] =
            [ColumnInfo(name: "at", dataType: "timestamptz", nullable: false, isPrimaryKey: false)]
        #expect(suggest("select audit.log.| from audit.log", m).suggestions.map(\.label) == ["at"])
        // And via FROM audit.log l → l.
        #expect(suggest("select l.| from audit.log l", m).suggestions.map(\.label) == ["at"])
    }

    @Test func otherSchemaTablesAreQualifiedWhenOffered() {
        var m = metadata()
        m.tables["audit"] = [TableInfo(schema: "audit", name: "log", tableType: "table")]
        let log = suggest("select * from lo|", m).suggestions.first { $0.label == "log" }
        #expect(log?.insert == "audit.log")
    }

    @Test func respectsSelectedSchema() {
        let m = metadata(selected: "audit")
        let r = suggest("select * from us|", m)
        #expect(r.suggestions.first?.label == "users")
        #expect(r.suggestions.first?.insert == "users")
    }

    @Test func mysqlTablesAreBareAndBacktickedWhenNeeded() {
        var m = metadata(engine: .mysql, selected: "shop")
        m.tables["shop"] = [
            TableInfo(schema: "", name: "order", tableType: "table"),
            TableInfo(schema: "", name: "customers", tableType: "table"),
        ]
        let r = suggest("select * from |", m)
        #expect(r.suggestions.first { $0.label == "order" }?.insert == "`order`")
        #expect(r.suggestions.first { $0.label == "customers" }?.insert == "customers")
    }

    @Test func postgresQuotesMixedCaseAndMssqlBrackets() {
        #expect(SQLCompletionEngine.identifierText("Total", engine: .postgres, forceQuote: false) == "\"Total\"")
        #expect(SQLCompletionEngine.identifierText("total", engine: .postgres, forceQuote: false) == "total")
        #expect(SQLCompletionEngine.identifierText("Total", engine: .mysql, forceQuote: false) == "Total")
        #expect(SQLCompletionEngine.identifierText("my col", engine: .mssql, forceQuote: false) == "[my col]")
        #expect(SQLCompletionEngine.identifierText("select", engine: .sqlite, forceQuote: false) == "\"select\"")
        #expect(SQLCompletionEngine.identifierText("1abc", engine: .postgres, forceQuote: false) == "\"1abc\"")
        #expect(SQLCompletionEngine.identifierText("x", engine: .postgres, forceQuote: true) == "\"x\"")
    }

    @Test func mixedCaseColumnInsertedQuoted() {
        let r = suggest("select o.| from orders o", metadata())
        #expect(r.suggestions.first { $0.label == "Total" }?.insert == "\"Total\"")
    }

    @Test func keywordsFollowTypedCase() {
        let lower = suggest("sel|", metadata()).suggestions.first
        #expect(lower?.insert == "select")
        let upper = suggest("SEL|", metadata()).suggestions.first
        #expect(upper?.insert == "SELECT")
    }

    @Test func noExactMatchNoise() {
        let r = suggest("select * from users|", metadata())
        #expect(!r.suggestions.contains { $0.label == "users" })
    }

    @Test func nothingInsideAString() {
        #expect(suggest("select 'us|'", metadata()).suggestions.isEmpty)
    }

    @Test func dialectSpecificKeywordsAndFunctions() {
        #expect(suggest("ret|", metadata()).suggestions.contains { $0.label == "RETURNING" })
        #expect(!suggest("ret|", metadata(engine: .mysql, selected: nil)).suggestions.contains { $0.label == "RETURNING" })
        #expect(suggest("select ifn|", metadata(engine: .mysql, selected: nil)).suggestions.contains { $0.label == "IFNULL" })
    }

    @Test func sqliteHasNoSchemasOffered() {
        var m = metadata(engine: .sqlite, selected: nil)
        m.schemas = ["main"]
        #expect(!suggest("select * from |", m).suggestions.contains { $0.kind == .schema })
    }

    @Test func capped() {
        let r = suggest("select * from |", metadata())
        #expect(r.suggestions.count <= SQLCompletionEngine.maxSuggestions)
    }
}

@Suite("Query context")
struct QueryContextTests {
    @Test func contextStatements() {
        #expect(QueryContext.contextStatement(engine: .postgres, schema: "public") == "SET search_path TO \"public\"")
        #expect(QueryContext.contextStatement(engine: .postgres, schema: "my\"s") == "SET search_path TO \"my\"\"s\", \"public\"")
        #expect(QueryContext.contextStatement(engine: .mysql, schema: "shop") == "USE `shop`")
        #expect(QueryContext.contextStatement(engine: .mssql, schema: "dbo") == nil)
        #expect(QueryContext.contextStatement(engine: .sqlite, schema: "main") == nil)
        #expect(QueryContext.contextStatement(engine: .postgres, schema: nil) == nil)
    }

    @Test func pickerAvailability() {
        #expect(QueryContext.offersDatabases(.postgres) && QueryContext.offersDatabases(.mssql))
        #expect(!QueryContext.offersDatabases(.mysql) && !QueryContext.offersDatabases(.sqlite))
        #expect(!QueryContext.offersSchemas(.sqlite))
    }
}
