import Foundation
import Testing

@testable import DBKonnCore

// Ports of `core/src/alter.rs` tests.
@Suite("AlterBuilder")
struct AlterBuilderTests {
    @Test("ADD COLUMN quotes identifiers and the default")
    func addColumnTypesAreQuoted() throws {
        let sql = try AlterBuilder.buildAlterSQL(
            engine: .postgres,
            schema: "public",
            table: "users",
            request: .addColumn(name: "age", dataType: "INTEGER", nullable: true, defaultValue: "0")
        )
        #expect(
            sql == "ALTER TABLE \"public\".\"users\" ADD COLUMN \"age\" INTEGER DEFAULT '0' NULL")
    }

    @Test("ADD COLUMN rejects injection attempts in the data type")
    func addColumnRejectsInjectionTypes() {
        // The data type is the one field interpolated unquoted, so it carries a
        // strict charset rather than escaping.
        let bad = [
            "INTEGER); DROP TABLE users; --",
            "text`",
            "var\"char",
            "int /* x */",
        ]
        for type in bad {
            #expect(
                (try? AlterBuilder.buildAlterSQL(
                    engine: .postgres, schema: nil, table: "t",
                    request: .addColumn(
                        name: "c", dataType: type, nullable: true, defaultValue: nil)
                )) == nil,
                "type \(type) should be rejected")
        }
    }

    @Test("ADD COLUMN keeps raw expression defaults")
    func addColumnKeepsRawExpressionDefaults() throws {
        let sql = try AlterBuilder.buildAlterSQL(
            engine: .postgres,
            schema: nil,
            table: "t",
            request: .addColumn(
                name: "created", dataType: "TIMESTAMPTZ", nullable: false,
                defaultValue: "now()")
        )
        #expect(sql.hasSuffix(" DEFAULT now() NOT NULL"))
    }

    @Test("ADD COLUMN literalises string defaults")
    func stringDefaultsAreLiteralized() throws {
        let sql = try AlterBuilder.buildAlterSQL(
            engine: .postgres,
            schema: nil,
            table: "t",
            request: .addColumn(
                name: "status", dataType: "TEXT", nullable: false,
                defaultValue: "hello ' world")
        )
        #expect(sql.hasSuffix(" DEFAULT 'hello '' world' NOT NULL"))
    }

    @Test("RENAME COLUMN splits by dialect")
    func renameColumnDialectSplit() throws {
        let pg = try AlterBuilder.buildAlterSQL(
            engine: .postgres, schema: "app", table: "t",
            request: .renameColumn(oldName: "a", newName: "b")
        )
        #expect(pg == "ALTER TABLE \"app\".\"t\" RENAME COLUMN \"a\" TO \"b\"")

        // `sp_rename` takes a dotted string rather than a bracket-escaped
        // identifier, hence the different shape.
        let mssql = try AlterBuilder.buildAlterSQL(
            engine: .mssql, schema: "dbo", table: "t",
            request: .renameColumn(oldName: "a", newName: "b")
        )
        #expect(mssql == "EXEC sp_rename N'dbo.t.a', N'b', 'COLUMN'")
    }

    @Test("DROP INDEX takes a dialect-specific form")
    func dropIndexDialectForms() throws {
        let pg = try AlterBuilder.buildAlterSQL(
            engine: .postgres, schema: "public", table: "t",
            request: .dropIndex(name: "ix")
        )
        #expect(pg == "DROP INDEX \"public\".\"ix\"")

        let mysql = try AlterBuilder.buildAlterSQL(
            engine: .mysql, schema: "db", table: "t",
            request: .dropIndex(name: "ix")
        )
        #expect(mysql == "ALTER TABLE `db`.`t` DROP INDEX `ix`")

        let mssql = try AlterBuilder.buildAlterSQL(
            engine: .mssql, schema: "dbo", table: "t",
            request: .dropIndex(name: "ix")
        )
        #expect(mssql == "DROP INDEX [ix] ON [dbo].[t]")

        let sqlite = try AlterBuilder.buildAlterSQL(
            engine: .sqlite, schema: nil, table: "t",
            request: .dropIndex(name: "ix")
        )
        #expect(sqlite == "DROP INDEX \"ix\"")
    }

    // No Rust test existed for `validate_db_name`; it is a plan invariant.
    @Test("database names use the restrictive charset")
    func databaseNameCharset() {
        #expect(throws: Never.self) { try AlterBuilder.validateDatabaseName("app_db2") }
        let bad = ["", "2fast", "a-b", "a b", "x; DROP DATABASE y", "é", String(repeating: "a", count: 64)]
        for name in bad {
            #expect(throws: DBKonnError.self, "\(name) should be rejected") {
                try AlterBuilder.validateDatabaseName(name)
            }
        }
    }

    @Test("the data type guard allows real types and enum payloads")
    func dataTypeGuard() {
        for type in ["VARCHAR(255)", "NUMERIC(10,2)", "timestamp with time zone", "enum('a','b')", "int[]"] {
            #expect(AlterBuilder.validDataType(type), "\(type) should be allowed")
        }
    }
}

// Ports of `core/src/schema.rs` tests.
@Suite("MySQLEnumParser")
struct MySQLEnumParserTests {
    @Test("parses enum literals")
    func parsesEnumLiterals() {
        #expect(
            MySQLEnumParser.parseEnumType("enum('pending','active','done')")
                == ["pending", "active", "done"])
    }

    @Test("parses escaped quotes")
    func parsesEscapedQuotes() {
        #expect(MySQLEnumParser.parseEnumType("enum('it''s','ok')") == ["it's", "ok"])
    }

    @Test("ignores non-enum types")
    func ignoresNonEnumTypes() {
        #expect(MySQLEnumParser.parseEnumType("varchar(255)") == nil)
        #expect(MySQLEnumParser.parseEnumType("int") == nil)
    }
}
