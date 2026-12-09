import Foundation
import Testing
@testable import DBKonnCore

@Suite("StatementClassifier.changesData")
struct ChangesDataTests {
    @Test("reads and session commands don't ask", arguments: [
        "SELECT * FROM users", "  -- hi\n select 1", "SHOW TABLES", "EXPLAIN SELECT 1",
        "BEGIN", "COMMIT", "ROLLBACK", "SET search_path = x", "USE app", "PRAGMA table_info(t)",
        "WITH a AS (SELECT 1) SELECT * FROM a", "",
    ])
    func harmless(_ sql: String) {
        #expect(!StatementClassifier.changesData(sql))
    }

    @Test("writes, schema changes and hidden writes ask", arguments: [
        "UPDATE t SET a = 1", "delete from t", "INSERT INTO t VALUES (1)", "DROP TABLE t",
        "TRUNCATE t", "ALTER TABLE t ADD c int", "CREATE INDEX i ON t(a)",
        "WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d",
        "EXPLAIN ANALYZE UPDATE t SET a = 1", "SELECT * INTO copy FROM t",
        "PRAGMA journal_mode = wal", "VACUUM", "GRANT ALL ON t TO u", "CALL purge()",
    ])
    func changes(_ sql: String) {
        #expect(StatementClassifier.changesData(sql))
    }

    @Test("confirmWrites survives a round trip and stays out of old files")
    func configRoundTrip() throws {
        var config = ConnectionConfig(id: "1", name: "Prod", engine: .postgres)
        let plain = try JSONEncoder().encode(config)
        #expect(!String(decoding: plain, as: UTF8.self).contains("confirm_writes"))
        #expect(try JSONDecoder().decode(ConnectionConfig.self, from: plain).confirmWrites == false)
        config.confirmWrites = true
        let data = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(ConnectionConfig.self, from: data).confirmWrites)
    }
}
