import Foundation
import Testing

@testable import DBKonnCore

/// Whether a filter clause is accepted. `validateWhereClause` returns a
/// `Result` rather than throwing, so assert on the case — `try?` on a
/// non-throwing call is never `nil` and would make every assertion pass.
private func acceptsFilter(_ clause: String, _ engine: DbEngine) -> Bool {
    if case .success = SQLValidator.validateWhereClause(clause, engine: engine) {
        return true
    }
    return false
}

private func sqlError(_ sql: String, _ engine: DbEngine = .postgres) -> SQLParseError? {
    if case .failure(let error) = SQLValidator.validateSQL(sql, engine: engine) { return error }
    return nil
}

// Ports of the six `core/src/validator.rs` tests.
@Suite("SQLValidator (Rust ports)")
struct SQLValidatorPortTests {
    @Test("accepts a plain boolean expression")  // accepts_a_plain_boolean_expression
    func acceptsPlainBooleanExpression() {
        #expect(acceptsFilter("\"age\" > 21 AND \"name\" = 'x'", .postgres))
        // An empty filter means "no filter".
        #expect(acceptsFilter("", .postgres))
        #expect(acceptsFilter("   ", .postgres))
    }

    @Test("rejects a stacked statement")  // rejects_a_stacked_statement
    func rejectsStackedStatement() {
        // The primary threat: a `;`-separated second statement, which is RCE
        // on the SQL Server batch path.
        #expect(!acceptsFilter("1=1; DROP TABLE users", .mssql))
        #expect(!acceptsFilter("1=1;DROP TABLE users;", .mssql))
        #expect(!acceptsFilter("'x'='x'; TRUNCATE TABLE t", .postgres))
    }

    @Test("allows a value literal containing a semicolon")  // allows_a_value_literal_containing_a_semicolon
    func allowsValueLiteralContainingSemicolon() {
        #expect(acceptsFilter("\"note\" = 'a;b'", .postgres))
    }

    @Test("rejects syntactically broken fragments")  // rejects_syntactically_broken_fragments
    func rejectsSyntacticallyBrokenFragments() {
        #expect(!acceptsFilter("\"age\" > ", .postgres))
        #expect(!acceptsFilter("((\"a\" = 1)", .postgres))
    }

    @Test("reports line and column when available")  // reports_line_and_column_when_available
    func reportsLineAndColumn() {
        let bad = sqlError("SELCT 1")
        #expect(bad?.line == 1)
        #expect(bad?.column == 1)

        let paren = sqlError("SELECT * FROM t WHERE )")
        #expect(paren?.line == 1)
        #expect(paren?.column == 23)
    }

    // tolerates_errors_without_a_position — sqlparser could not position this
    // error, and the Rust test asserted the position was absent. The tokenizer
    // always has one, so the equivalent assertion is that it is correct.
    @Test("positions an error for a truncated statement")
    func positionsTruncatedStatement() {
        let error = sqlError("SELECT 1 +")
        #expect(error?.message.isEmpty == false)
        #expect(error?.line == 1)
        #expect(error?.column == 10)
    }
}

// The exact fragments `compileWhereClause` (filter.ts) emits, for every
// operator and engine. The first port of the guard rejected every LIKE filter
// (it did not know `ESCAPE`) and every `NOT IN` / `NOT LIKE`.
@Suite("SQLValidator filter-bar output")
struct FilterBarOutputTests {
    @Test("comparison and null operators", arguments: [
        "\"age\" = 21", "\"age\" != 21", "\"age\" < 21", "\"age\" <= 21", "\"age\" > 21",
        "\"age\" >= 21", "\"name\" = 'it''s'", "\"deleted_at\" IS NULL",
        "\"deleted_at\" IS NOT NULL",
    ])
    func comparisons(clause: String) {
        #expect(acceptsFilter(clause, .postgres))
        #expect(acceptsFilter(clause, .sqlite))
    }

    @Test("list operators")
    func lists() {
        #expect(acceptsFilter("\"id\" IN ('1', '2', '3')", .postgres))
        #expect(acceptsFilter("\"id\" NOT IN ('1')", .postgres))
        #expect(acceptsFilter("`id` IN (1, 2)", .mysql))
        #expect(acceptsFilter("[id] NOT IN (1, 2)", .mssql))
    }

    @Test("pattern operators with their ESCAPE clause")
    func patterns() {
        // Postgres: native ILIKE, backslash literal inside the string.
        #expect(acceptsFilter("\"name\" LIKE '%a\\_b%' ESCAPE '\\'", .postgres))
        #expect(acceptsFilter("\"name\" NOT LIKE '%x%' ESCAPE '\\'", .postgres))
        #expect(acceptsFilter("\"name\" ILIKE '%x%' ESCAPE '\\'", .postgres))
        #expect(acceptsFilter("\"name\" NOT ILIKE '%x%' ESCAPE '\\'", .postgres))
        // MySQL: ILIKE becomes LOWER(…) LIKE LOWER(…), and the escape
        // character is written doubled because `\` escapes in MySQL strings.
        #expect(acceptsFilter("LOWER(`name`) LIKE LOWER('%x%') ESCAPE '\\\\'", .mysql))
        #expect(acceptsFilter("`name` NOT LIKE '%it''s%' ESCAPE '\\\\'", .mysql))
        #expect(acceptsFilter("LOWER([name]) NOT LIKE LOWER('%x%') ESCAPE '\\'", .mssql))
        #expect(acceptsFilter("LOWER(\"name\") LIKE LOWER('%x%') ESCAPE '\\'", .sqlite))
    }

    @Test("AND / OR chains")
    func chains() {
        #expect(
            acceptsFilter(
                "\"a\" IS NULL AND \"b\" IN ('x') OR \"c\" LIKE '%y%' ESCAPE '\\' AND \"d\" != 'z'",
                .postgres))
    }
}

@Suite("SQLValidator filter guard")
struct FilterGuardTests {
    @Test("accepts hand-written predicates", arguments: [
        "\"price\" * 1.1 > 100",
        "\"ts\"::date = DATE '2024-01-01'",
        "CAST(\"x\" AS varchar(10)) = 'a'",
        "CAST(\"t\" AS timestamp with time zone) > now()",
        "\"a\" BETWEEN 1 AND 10 AND \"b\" NOT BETWEEN 2 AND 3",
        "\"a\" IS NOT DISTINCT FROM NULL",
        "CASE WHEN \"a\" > 1 THEN 1 ELSE 0 END = 1",
        "COALESCE(\"a\", 0) = 0 OR count(*) > 0",
        "LEFT(\"name\", 3) = 'abc'",
        "key = 1 AND rows > 2",
        "NOT (\"a\" = 1)",
        "(\"a\", \"b\") = (1, 2)",
        "\"a\" = $1",
        "\"tags\" @> ARRAY['x'] OR \"j\" ->> 'k' = 'v'",
        "\"arr\"[1] = 2",
        "\"ts\" AT TIME ZONE 'UTC' > now() - INTERVAL '1 day'",
        "-\"a\" < 0",
    ])
    func acceptsHandWritten(clause: String) {
        #expect(acceptsFilter(clause, .postgres))
    }

    @Test("accepts per-dialect binds and operators")
    func dialectForms() {
        #expect(acceptsFilter("`a` = ? AND `b` DIV 2 = 1", .mysql))
        #expect(acceptsFilter("`d` > NOW() - INTERVAL 1 DAY", .mysql))
        #expect(acceptsFilter("[a] = @p1", .mssql))
        #expect(acceptsFilter("\"a\" = :name AND \"b\" GLOB '*x*'", .sqlite))
    }

    @Test("rejects comments in any spelling")
    func rejectsComments() {
        // A comment can swallow the generated ORDER BY / LIMIT tail, and
        // MySQL executes `/*! … */`. The last three are glued to operators,
        // which the first port's tokenizer failed to see.
        #expect(!acceptsFilter("1=1 -- comment", .mysql))
        #expect(!acceptsFilter("1=1 /*! UNION SELECT */", .mysql))
        #expect(!acceptsFilter("1=1--", .mssql))
        #expect(!acceptsFilter("1=1/*x*/", .postgres))
        #expect(!acceptsFilter("1=1#x", .mysql))
    }

    @Test("rejects subqueries and set operations")
    func rejectsSubqueries() {
        #expect(!acceptsFilter("1=1 UNION SELECT password FROM users", .postgres))
        #expect(!acceptsFilter("\"a\" IN (SELECT id FROM t)", .postgres))
        #expect(!acceptsFilter("EXISTS (SELECT 1)", .postgres))
        #expect(!acceptsFilter("\"a\" = 1 INTO OUTFILE '/tmp/x'", .mysql))
    }

    @Test("lexes quotes the way each server does")
    func dialectQuoting() {
        // In MySQL `\'` escapes the quote, so this is one harmless literal…
        let payload = "\"a\" = 'x\\'; DROP TABLE t; -- '"
        #expect(acceptsFilter(payload.replacingOccurrences(of: "\"", with: "`"), .mysql))
        // …while Postgres closes the string at `\'`, exposing the `;`.
        #expect(!acceptsFilter(payload, .postgres))
    }

    @Test("rejects malformed expressions", arguments: [
        "\"a\" = 1 \"b\" = 2",
        "AND \"a\" = 1",
        "\"a\" = 1 AND",
        "\"a\" IS 5",
        "\"a\" NOT = 1",
        "\"a\" BETWEEN 1",
        "\"a\" = 'unterminated",
        "1=1) OR (1=1",
        "\"a\" IN 1",
        "CASE WHEN 1 THEN 2",
        "f(1",
    ])
    func rejectsMalformed(clause: String) {
        #expect(!acceptsFilter(clause, .postgres))
    }

    @Test("error messages carry a position")
    func errorsArePositioned() {
        guard case .failure(let error) = SQLValidator.validateWhereClause(
            "\"a\" = 1\n  \"b\" = 2", engine: .postgres)
        else {
            Issue.record("expected a rejection")
            return
        }
        #expect(error.localizedDescription.contains("line 2, column 3"))
    }
}

@Suite("SQLValidator editor checks")
struct EditorValidationTests {
    @Test("reports positions absolute to the script")
    func positionsAreAbsolute() {
        // The error is in the second statement, but the line must be the
        // editor line, not the line within that statement.
        #expect(sqlError("SELECT 1;\nSELCT 2;")?.line == 2)
    }

    @Test("positions an unclosed parenthesis at its opener")
    func unclosedParen() {
        let error = sqlError("SELECT (1 + 2")
        #expect(error?.column == 8)
    }

    @Test("flags an unterminated literal")
    func unterminatedLiteral() {
        let error = sqlError("SELECT 1;\nSELECT 'oops")
        #expect(error?.line == 2)
        #expect(error?.column == 8)
        #expect(error?.message.contains("Unterminated") == true)
    }

    @Test("accepts valid scripts", arguments: [
        ("SELECT a.*, count(*) FROM t GROUP BY a.id", DbEngine.postgres),
        ("(SELECT 1) UNION (SELECT 2)", .postgres),
        ("-- header\nSELECT 1; /* x */ SELECT 2;", .postgres),
        ("CREATE FUNCTION f() RETURNS int AS $$ SELECT 1; $$ LANGUAGE sql", .postgres),
        ("DECLARE @x INT; SET @x = 1; SELECT @x", .mssql),
        ("SHOW TABLES; DESCRIBE t", .mysql),
        ("PRAGMA table_info(t)", .sqlite),
    ])
    func acceptsValidScripts(sql: String, engine: DbEngine) {
        #expect(sqlError(sql, engine) == nil)
    }

    // A false marker on valid SQL is the failure mode that matters most for an
    // advisory checker, so this list is deliberately broad and dialect-mixed.
    @Test("accepts real-world queries without false markers", arguments: [
        ("SELECT 1", DbEngine.postgres),
        ("SELECT a AS b, c d, e \"f\" FROM t x JOIN u y ON x.id = y.id WHERE x.a > 1 GROUP BY 1 ORDER BY 2 DESC NULLS LAST LIMIT 10 OFFSET 5", .postgres),
        ("SELECT DISTINCT ON (a) a, b FROM t ORDER BY a, b", .postgres),
        ("SELECT count(*) FILTER (WHERE x) OVER (PARTITION BY y ORDER BY z) FROM t", .postgres),
        ("SELECT * FROM generate_series(1, 3) AS g(n)", .postgres),
        ("SELECT * FROM (SELECT 1 AS a) s WHERE EXISTS (SELECT 1 FROM t WHERE t.a = s.a)", .postgres),
        ("SELECT x FROM t WHERE y IN (SELECT z FROM u) AND w = ANY(ARRAY[1, 2])", .postgres),
        ("WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 5) SELECT * FROM r", .postgres),
        ("WITH d AS (DELETE FROM t RETURNING *) SELECT count(*) FROM d", .postgres),
        ("SELECT a FROM t UNION ALL (SELECT b FROM u) ORDER BY 1", .postgres),
        ("SELECT * FROM t LEFT JOIN LATERAL (SELECT 1) s ON true", .postgres),
        ("SELECT * FROM t FOR UPDATE SKIP LOCKED", .postgres),
        ("SELECT * FROM t TABLESAMPLE SYSTEM (10)", .postgres),
        ("SELECT '{1,2}'::int[], $1::text, (c).field, arr[1:2]", .postgres),
        ("SELECT a, count(*) FROM t GROUP BY GROUPING SETS ((a), ())", .postgres),
        ("SELECT * FROM (VALUES (1), (2)) AS v(x)", .postgres),
        ("SELECT TRIM(BOTH 'x' FROM y), EXTRACT(YEAR FROM ts) FROM t", .postgres),
        ("SELECT * FROM t WINDOW w AS (ORDER BY a)", .postgres),
        ("SELECT SQL_CALC_FOUND_ROWS * FROM t LIMIT 5, 10", .mysql),
        ("SELECT a, count(*) FROM t GROUP BY a WITH ROLLUP", .mysql),
        ("SELECT * FROM t WHERE MATCH (a) AGAINST ('x' IN BOOLEAN MODE)", .mysql),
        ("SELECT a AS 'label' FROM t USE INDEX (i) LOCK IN SHARE MODE", .mysql),
        ("SELECT 1 FROM dual", .mysql),
        ("SELECT TOP 10 * FROM t WITH (NOLOCK)", .mssql),
        ("SELECT TOP (5) PERCENT WITH TIES a FROM t ORDER BY a", .mssql),
        ("SELECT a INTO #tmp FROM t", .mssql),
        ("SELECT * FROM t CROSS APPLY fn(t.x) f", .mssql),
        ("SELECT a FROM t ORDER BY a OFFSET 10 ROWS FETCH NEXT 5 ROWS ONLY", .mssql),
        ("SELECT @@VERSION, name = col FROM sys.tables", .mssql),
    ])
    func acceptsRealWorldQueries(sql: String, engine: DbEngine) {
        #expect(sqlError(sql, engine) == nil)
    }

    @Test("catches misspelt clauses and missing commas", arguments: [
        ("SELECT * FRM users", 10),
        // `FRM` is a legal alias for `a`, so the marker lands on `users`.
        ("SELECT a FRM users", 14),
        ("SELECT a, b c d FROM t", 15),
        ("SELECT a FROM t WHER a = 1", 22),
        ("SELECT a FROM t ORDER a", 23),
        ("SELECT * FROM (SELECT * FRM u) s", 25),
    ])
    func catchesTypos(sql: String, column: Int) {
        let error = sqlError(sql)
        #expect(error?.column == column, "\(sql): \(String(describing: error))")
    }

    @Test("classifies statement kinds")
    func statementKinds() {
        let parser = SQLParser(dialect: .postgres)
        #expect(parser.statementKind(at: 0, in: "-- c\nselect 1") == .select)
        #expect(parser.statementKind(at: 0, in: "BEGIN") == .transaction)
        #expect(parser.statementKind(at: 0, in: "VACUUM") == .other)
        #expect(parser.statementKind(at: 0, in: "'x'") == nil)
    }
}
