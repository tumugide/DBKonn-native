import Foundation
import Testing

@testable import DBKonnCore

// No Rust counterpart: the Rust app leaned on `sqlparser` and CodeMirror for
// lexing. These pin down the behaviour the splitter, highlighter, and filter
// guard all depend on.

private func tokens(_ sql: String, _ dialect: DbEngine) -> [SQLToken] {
    SQLTokenizer(dialect: dialect).tokenize(sql).filter { $0.kind != .endOfInput }
}

private func kinds(_ sql: String, _ dialect: DbEngine) -> [SQLTokenKind] {
    tokens(sql, dialect).map(\.kind)
}

@Suite("SQLTokenizer")
struct SQLTokenizerTests {
    @Test("tracks line and column")
    func tracksLineAndColumn() {
        let from = tokens("SELECT 1\nFROM t", .postgres).first { $0.text.lowercased() == "from" }
        #expect(from?.line == 2)
        #expect(from?.column == 1)
    }

    @Test("offsets are UTF-16 and slice back into the source")
    func offsetsAreUTF16() {
        // The emoji is two UTF-16 units but one column.
        let sql = "SELECT '🦆' AS d, x"
        let x = tokens(sql, .postgres).last!
        #expect(x.text == "x")
        #expect(x.offset == 18)
        #expect(x.column == 18)
        let sliced = (sql as NSString).substring(with: NSRange(location: x.offset, length: x.length))
        #expect(sliced == "x")
    }

    @Test("does not treat a quoted semicolon as a terminator")
    func quotedSemicolonIsNotTerminator() {
        let all = tokens("SELECT ';'", .postgres)
        #expect(all.contains { $0.kind == .stringLiteral && $0.text == "';'" })
        #expect(!all.contains { $0.isSemicolon })
    }

    @Test("double quotes close on a double quote")
    func doubleQuotesCloseCorrectly() {
        // Regression: the first port closed `"…"` only at a single quote, so
        // `"a" = 'x'` lexed as one giant token.
        let all = tokens("\"a;b\" = 'x'", .postgres)
        #expect(all.map(\.kind) == [.quotedIdentifier, .operatorSymbol, .stringLiteral])
        #expect(all[0].value == "a;b")
    }

    @Test("MySQL double-quoted text is a string with backslash escapes")
    func mysqlDoubleQuotes() {
        let all = tokens("\"a\\\"b\"", .mysql)
        #expect(all.count == 1)
        #expect(all[0].kind == .stringLiteral)
        #expect(all[0].value == "a\"b")
    }

    @Test("delimited identifiers per dialect")
    func delimitedIdentifiers() {
        #expect(tokens("`we``ird`", .mysql).first?.value == "we`ird")
        #expect(tokens("[we]]ird]", .mssql).first?.value == "we]ird")
        #expect(tokens("\"we\"\"ird\"", .postgres).first?.value == "we\"ird")
    }

    @Test("classifies bind parameters per dialect")
    func classifiesBindParameters() {
        #expect(kinds("SELECT $1, $2", .postgres).filter { $0 == .bindParameter }.count == 2)
        #expect(kinds("SELECT ?, ?", .mysql).filter { $0 == .bindParameter }.count == 2)
        #expect(kinds("SELECT @id, @name", .mssql).filter { $0 == .bindParameter }.count == 2)
        #expect(kinds("SELECT :a", .sqlite) == [.keyword, .bindParameter])
        // `a=?` must not glue the parameter onto the operator.
        #expect(kinds("a=?", .mysql) == [.identifier, .operatorSymbol, .bindParameter])
        // `@@ROWCOUNT` is a server variable, not a bind.
        #expect(tokens("SELECT @@ROWCOUNT", .mssql).last?.kind == .identifier)
    }

    @Test("handles escaped quotes in literals")
    func handlesEscapedQuotes() {
        #expect(
            tokens("SELECT 'it''s'", .postgres)
                .contains { $0.kind == .stringLiteral && $0.value == "it's" })
        // MySQL's backslash escape.
        #expect(
            tokens("SELECT 'a\\'b'", .mysql)
                .contains { $0.kind == .stringLiteral && $0.text == "'a\\'b'" })
        // Postgres has standard-conforming strings: the backslash is literal
        // and the quote after it closes the string.
        #expect(tokens("'a\\'b'", .postgres).first?.value == "a\\")
    }

    @Test("comments are found even when glued to an operator")
    func commentsGluedToOperators() {
        // Regression: the first port lexed `=--` and `=/*` as operator runs, so
        // the filter guard never saw these comments.
        #expect(kinds("1=1--x", .mssql) == [.numericLiteral, .operatorSymbol, .numericLiteral, .comment])
        #expect(kinds("1=1/*x*/", .postgres).last == .comment)
    }

    @Test("MySQL `#` is a comment anywhere; Postgres `#>` is an operator")
    func hashCommentsAndOperators() {
        #expect(kinds("1=1#x", .mysql).last == .comment)
        #expect(kinds("a #> '{b}'", .postgres) == [.identifier, .operatorSymbol, .stringLiteral])
        #expect(tokens("SELECT * FROM #tmp", .mssql).last?.kind == .identifier)
    }

    @Test("operators split the way the server splits them")
    func operatorSplitting() {
        #expect(tokens("a=-1", .postgres).map(\.text) == ["a", "=", "-", "1"])
        #expect(tokens("a<>b", .postgres).map(\.text) == ["a", "<>", "b"])
        #expect(tokens("x::int", .postgres).map(\.text) == ["x", "::", "int"])
        #expect(tokens("j ->> 'k'", .postgres).map(\.text) == ["j", "->>", "'k'"])
    }

    @Test("dollar quotes, prefixed strings, and numbers")
    func literals() {
        #expect(tokens("$tag$ a;'b $tag$", .postgres).first?.value == " a;'b ")
        #expect(kinds("$1", .postgres) == [.bindParameter])
        #expect(kinds("x'ff' E'\\n' N'n'", .postgres) == [.stringLiteral, .stringLiteral, .stringLiteral])
        #expect(tokens("E'a\\nb'", .postgres).first?.value == "a\nb")
        #expect(kinds("SELECT .5, 1.5e-3, 0xFF", .postgres).filter { $0 == .numericLiteral }.count == 3)
        #expect(tokens("t.col", .postgres).map(\.text) == ["t", ".", "col"])
    }

    @Test("flags unterminated literals and comments")
    func unterminated() {
        #expect(tokens("'abc", .postgres).first?.isTerminated == false)
        #expect(tokens("/* abc", .postgres).first?.isTerminated == false)
        #expect(tokens("[abc", .mssql).first?.isTerminated == false)
        #expect(tokens("'abc'", .postgres).first?.isTerminated == true)
    }
}

// Statement splitting and caret resolution back the editor's ⌘⏎ "run the
// statement under the caret" — the Swift replacement for `sqlSplit.ts`.
@Suite("SQLStatementSplitter")
struct SQLStatementSplitterTests {
    @Test("splits on top-level semicolons")
    func splitsOnTopLevelSemicolons() {
        let spans = SQLStatementSplitter.split("SELECT 1; SELECT 2;\nSELECT 3", dialect: .postgres)
        #expect(spans.map(\.text) == ["SELECT 1", "SELECT 2", "SELECT 3"])
        #expect(spans.map(\.isTerminated) == [true, true, false])
    }

    @Test("a trailing semicolon ends the script cleanly")
    func trailingSemicolon() {
        // Regression: the first port stepped past the end of the string here.
        let spans = SQLStatementSplitter.split("SELECT 1;", dialect: .postgres)
        #expect(spans.map(\.text) == ["SELECT 1"])
        #expect(spans.first?.terminatorEnd == 9)
    }

    @Test("does not split inside a string literal")
    func doesNotSplitInsideStringLiteral() {
        let spans = SQLStatementSplitter.split("SELECT 'a;b' AS x; SELECT 2", dialect: .postgres)
        #expect(spans.map(\.text) == ["SELECT 'a;b' AS x", "SELECT 2"])
    }

    @Test("does not split inside comments")
    func doesNotSplitInsideComments() {
        let sql = "SELECT 1 -- ; not a split\n; /* another ; */ SELECT 2"
        #expect(SQLStatementSplitter.split(sql, dialect: .postgres).map(\.text) == ["SELECT 1", "SELECT 2"])
    }

    @Test("keeps inner comments but trims leading ones")
    func commentPlacement() {
        let spans = SQLStatementSplitter.split("-- header\nSELECT 1 -- note\n, 2;", dialect: .postgres)
        #expect(spans.map(\.text) == ["SELECT 1 -- note\n, 2"])
        #expect(SQLStatementSplitter.split("-- only a comment;", dialect: .postgres).isEmpty)
    }

    @Test("does not split inside a quoted identifier or dollar quote")
    func doesNotSplitInsideQuotedIdentifier() {
        #expect(SQLStatementSplitter.split("SELECT \"a;b\"", dialect: .postgres).count == 1)
        #expect(SQLStatementSplitter.split("SELECT `a;b`", dialect: .mysql).count == 1)
        #expect(SQLStatementSplitter.split("SELECT [a;b]", dialect: .mssql).count == 1)
        #expect(SQLStatementSplitter.split("SELECT $$a;b$$", dialect: .postgres).count == 1)
        #expect(SQLStatementSplitter.split("SELECT $tag$a;b$tag$", dialect: .postgres).count == 1)
    }

    @Test("drops empty statements from repeated semicolons")
    func dropsEmptyStatements() {
        let spans = SQLStatementSplitter.split(";; SELECT 1 ;;", dialect: .postgres)
        #expect(spans.map(\.text) == ["SELECT 1"])
    }

    @Test("ranges are UTF-16 and slice back into the script")
    func rangesSliceBack() {
        let sql = "SELECT '🦆';\nSELECT 2"
        let spans = SQLStatementSplitter.split(sql, dialect: .postgres)
        let ns = sql as NSString
        #expect(spans.map { ns.substring(with: $0.nsRange) } == ["SELECT '🦆'", "SELECT 2"])
    }

    @Test("finds the statement under the caret")
    func findsStatementUnderCaret() {
        let sql = "SELECT 1;\nSELECT 2;\n\nSELECT 3"
        func at(_ offset: Int) -> String? {
            SQLStatementSplitter.statement(containing: offset, in: sql, dialect: .postgres)?.text
        }
        #expect(at(0) == "SELECT 1")
        #expect(at(13) == "SELECT 2")  // inside
        #expect(at(18) == "SELECT 2")  // just before the `;`
        #expect(at(19) == "SELECT 2")  // just after the `;`
        #expect(at(20) == nil)  // on the blank line between statements
        #expect(at(sql.utf16.count) == "SELECT 3")  // end of an unterminated statement
    }
}
