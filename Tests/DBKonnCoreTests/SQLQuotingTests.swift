import Foundation
import Testing

@testable import DBKonnCore

// Ports of `core/src/ident.rs` tests. The two keyset tests live here rather than
// in the tokenizer suite because they are really about quoting.

@Suite("SQLQuoting")
struct SQLQuotingTests {
    @Test("quotes identifiers per dialect")
    func quotesIdentifiersPerDialect() {
        #expect(SQLQuoting.quoteIdentifier(.postgres, "users") == "\"users\"")
        #expect(SQLQuoting.quoteIdentifier(.sqlite, "users") == "\"users\"")
        #expect(SQLQuoting.quoteIdentifier(.mysql, "users") == "`users`")
        #expect(SQLQuoting.quoteIdentifier(.mssql, "users") == "[users]")
    }

    @Test("escapes the closing quote inside identifiers")
    func escapesClosingQuoteInIdentifiers() {
        // Postgres/SQLite: embedded double quote.
        #expect(SQLQuoting.quoteIdentifier(.postgres, "we\"ird") == "\"we\"\"ird\"")

        // A classic break-out attempt is neutralised: the whole payload stays
        // inside one quoted identifier.
        #expect(
            SQLQuoting.quoteIdentifier(.postgres, "x\"; DROP TABLE y; --")
                == "\"x\"\"; DROP TABLE y; --\"")

        // MySQL: embedded backtick.
        #expect(SQLQuoting.quoteIdentifier(.mysql, "we`ird") == "`we``ird`")

        // SQL Server: embedded closing bracket.
        #expect(SQLQuoting.quoteIdentifier(.mssql, "we]ird") == "[we]]ird]")
    }

    @Test("quotes literals and doubles single quotes")
    func quotesLiteralsAndDoublesSingleQuote() {
        #expect(SQLQuoting.quoteLiteral(.postgres, "it's") == "'it''s'")
        #expect(SQLQuoting.quoteLiteral(.mssql, "it's") == "'it''s'")
        #expect(SQLQuoting.quoteLiteral(.sqlite, "it's") == "'it''s'")
    }

    @Test("MySQL literals escape backslashes")
    func mysqlLiteralEscapesBackslash() {
        // A trailing backslash would otherwise escape the closing quote.
        #expect(SQLQuoting.quoteLiteral(.mysql, "ends\\") == "'ends\\\\'")

        // `\' ... ` break-out attempt.
        #expect(
            SQLQuoting.quoteLiteral(.mysql, "a\\' OR 1=1 -- ") == "'a\\\\'' OR 1=1 -- '")
    }

    @Test("non-MySQL literals leave backslashes alone")
    func nonMysqlLiteralLeavesBackslashAlone() {
        // standard_conforming_strings: backslash is literal in pg/sqlite/mssql.
        #expect(SQLQuoting.quoteLiteral(.postgres, "a\\b") == "'a\\b'")
    }

    @Test("keyset values render numerics bare")
    func keysetValueRendersNumericsBare() {
        #expect(SQLQuoting.renderKeysetValue(.postgres, .integer(42)) == "42")
        #expect(SQLQuoting.renderKeysetValue(.mysql, .float(3.5)) == "3.5")
        #expect(SQLQuoting.renderKeysetValue(.postgres, .bool(true)) == "TRUE")
        #expect(SQLQuoting.renderKeysetValue(.postgres, .null) == "NULL")
    }

    @Test("keyset values quote text per dialect")
    func keysetValueQuotesTextPerDialect() {
        #expect(SQLQuoting.renderKeysetValue(.postgres, .text("it's")) == "'it''s'")

        // MySQL backslash escaping applies in keyset bounds too.
        #expect(
            SQLQuoting.renderKeysetValue(.mysql, .text("a\\' OR 1=1 -- "))
                == "'a\\\\'' OR 1=1 -- '")

        // A JSON bound is serialised and then quoted, so there is no injection
        // vector in the payload.
        let json: JSONValue = .object(["x": .string("'; DROP TABLE a;--")])
        #expect(
            SQLQuoting.renderKeysetValue(.postgres, .json(json))
                == "'{\"x\":\"''; DROP TABLE a;--\"}'")
    }
}
