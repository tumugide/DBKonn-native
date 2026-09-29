import Foundation
import MySQLNIO
import NIOSSH
import PostgresNIO
import SQLite3
import TDSNIO
import Testing

@testable import DBKonnDrivers

// Phase 0 gate: every driver dependency resolves, compiles, and links under
// the Command Line Tools, with no network or database required.
@Suite("Toolchain")
struct ToolchainTests {
    @Test("the system SQLite3 module links and runs a query")
    func sqliteRuns() throws {
        #expect(!SQLiteLibrary.version.isEmpty)
        #expect(SQLiteLibrary.isThreadSafe)

        var db: OpaquePointer?
        #expect(sqlite3_open(":memory:", &db) == SQLITE_OK)
        defer { sqlite3_close(db) }

        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "SELECT sqlite_version()", -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        #expect(sqlite3_step(statement) == SQLITE_ROW)
        let reported = String(cString: sqlite3_column_text(statement, 0))
        #expect(reported == SQLiteLibrary.version)
    }

    @Test("the three NIO wire-protocol drivers and SSH link")
    func nioDriversLink() {
        // Naming the connection-oriented types is enough to prove each module
        // compiled and linked; connecting is Phase 1/2 integration work.
        #expect(String(describing: PostgresConnection.self) == "PostgresConnection")
        #expect(String(describing: MySQLConnection.self) == "MySQLConnection")
        #expect(String(describing: TDSConnection.self) == "TDSConnection")
        #expect(String(describing: SSHChildChannelOptions.self).contains("SSHChildChannelOptions"))
    }
}
