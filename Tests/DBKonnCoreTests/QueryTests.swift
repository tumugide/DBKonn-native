import Foundation
import Testing

@testable import DBKonnCore

// Ports of the three `core/src/query.rs` tests.

@Suite("StatementClassifier")
struct StatementClassifierTests {
    @Test("classifies row-returning statements")  // classifies_row_returning_statements
    func classifiesRowReturningStatements() {
        #expect(StatementClassifier.statementReturnsRows("SELECT * FROM t"))
        #expect(StatementClassifier.statementReturnsRows("  \n\t select 1"))
        #expect(StatementClassifier.statementReturnsRows("-- a comment\nSELECT 1"))
        #expect(
            StatementClassifier.statementReturnsRows(
                "/* block */ WITH x AS (SELECT 1) SELECT * FROM x"))
        #expect(StatementClassifier.statementReturnsRows("CALL my_proc()"))
        #expect(StatementClassifier.statementReturnsRows("VALUES (1), (2)"))
        #expect(
            StatementClassifier.statementReturnsRows("INSERT INTO t (a) VALUES (1) RETURNING id"))
        #expect(StatementClassifier.statementReturnsRows("delete from t where a = 1 returning *"))
    }

    @Test("classifies non-row-returning statements")  // classifies_non_row_returning_statements
    func classifiesNonRowReturningStatements() {
        #expect(!StatementClassifier.statementReturnsRows("INSERT INTO t (a) VALUES (1)"))
        #expect(!StatementClassifier.statementReturnsRows("UPDATE t SET a = 1 WHERE id = 2"))
        #expect(!StatementClassifier.statementReturnsRows("DELETE FROM t"))
        #expect(!StatementClassifier.statementReturnsRows("CREATE TABLE t (id int)"))
        // "returning" only inside a string literal is not a RETURNING clause.
        #expect(
            !StatementClassifier.statementReturnsRows(
                "UPDATE t SET note = 'returning soon' WHERE id = 1"))
    }
}

@Suite("RowValue")
struct RowValueTests {
    // big_integers_serialize_as_strings — the Rust test pinned a workaround
    // for JavaScript's 53-bit numbers: large i64s went over IPC as strings.
    // There is no IPC boundary or JavaScript any more; the invariant that
    // survives is that a 64-bit integer is never rounded anywhere.
    @Test("64-bit integers keep full precision")
    func bigIntegersKeepPrecision() throws {
        #expect(RowValue.integer(.max).displayText == "9223372036854775807")
        #expect(RowValue.integer(-.max).displayText == "-9223372036854775807")
        #expect(SQLQuoting.renderKeysetValue(.postgres, .integer(.max)) == "9223372036854775807")

        // A JSONB document holding a big integer survives decode and re-encode.
        let json = try JSONDecoder().decode(JSONValue.self, from: Data("[9223372036854775807]".utf8))
        #expect(json == .array([.integer(.max)]))
        #expect(RowValue.json(json).displayText == "[9223372036854775807]")
    }

    @Test("binary values are real bytes; truncation is presentation only")
    func binaryIsData() {
        let bytes = Data(repeating: 0xAB, count: 100)
        #expect(RowValue.binary(bytes).displayText.count == 200)
        #expect(bytes.hexPreview(maxBytes: 2) == "abab… (100 bytes)")
    }

    @Test("booleans bind as booleans")
    func booleansBindAsBooleans() {
        // Postgres rejects `boolean = bigint`, so the bind must stay a Bool and
        // each driver decides its own representation.
        #expect(RowValue.bool(true).bindValue == .bool(true))
        #expect(RowValue.json(.object(["b": .integer(1), "a": .null])).bindValue
            == .text("{\"a\":null,\"b\":1}"))
    }

    @Test("floats render like the Rust app")
    func floatRendering() {
        #expect(RowValue.float(3.5).displayText == "3.5")
        #expect(RowValue.float(3).displayText == "3")
        #expect(RowValue.float(-0.25).displayText == "-0.25")
    }
}

@Suite("QueryResult")
struct QueryResultTests {
    @Test("execution time keeps sub-second durations")
    func subSecondDurations() {
        // Regression: the first port reported 0 ms for anything under a second,
        // and microseconds instead of milliseconds for the fraction.
        #expect(Duration.milliseconds(250).millisecondsUInt64 == 250)
        #expect(Duration.seconds(2).millisecondsUInt64 == 2_000)
        #expect(Duration.milliseconds(1_500).millisecondsUInt64 == 1_500)
        #expect(Duration.microseconds(999).millisecondsUInt64 == 0)
        #expect(Duration.seconds(-1).millisecondsUInt64 == 0)
        #expect(QueryResult.withError("x", elapsed: .milliseconds(42)).executionTimeMs == 42)
    }

    @Test("a failed result throws on demand")
    func throwingIfFailed() {
        #expect(throws: DBKonnError.query("boom")) {
            try QueryResult.withError("boom").throwingIfFailed()
        }
        #expect(QueryResult.empty().isEmptyResult)
    }
}
