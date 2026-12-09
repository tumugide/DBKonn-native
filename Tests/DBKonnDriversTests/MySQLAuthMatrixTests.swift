import DBKonnCore
import Foundation
import Testing

@testable import DBKonnDrivers

// Logs in to a MySQL 8/9 server every way DBKonn can: short and long
// passwords, with and without TLS, through `localhost` and `127.0.0.1`, with
// the server's caching_sha2_password cache cold (after FLUSH PRIVILEGES) and
// warm. Opt-in: set TEST_MYSQL_AUTH_PORT to a server that has the users
//
//     CREATE USER 'short'@'%' IDENTIFIED BY 'pw12345';
//     CREATE USER 'longpw'@'%' IDENTIFIED BY 'this-is-a-very-long-password-123';
//
// and a passwordless `root`, listening on 127.0.0.1 only.

enum MySQLAuthMatrix {
    static let port: UInt16? = ProcessInfo.processInfo.environment["TEST_MYSQL_AUTH_PORT"].flatMap(UInt16.init)

    static func config(host: String, user: String, password: String?, ssl: SslMode) -> ConnectionConfig {
        ConnectionConfig(
            id: "auth", engine: .mysql, host: host, port: port, username: user, password: password,
            database: nil, sslMode: ssl)
    }

    static func flushCache() async throws {
        let root = try await MySQLDriver(config: config(host: "127.0.0.1", user: "root", password: nil, ssl: .prefer))
        _ = try await root.execute(sql: "FLUSH PRIVILEGES")
        await root.close()
    }
}

@Suite(
    "MySQL authentication matrix", .serialized,
    .enabled(if: MySQLAuthMatrix.port != nil, "set TEST_MYSQL_AUTH_PORT to enable"))
struct MySQLAuthMatrixTests {
    @Test(
        "logs in with a cold and a warm password cache",
        arguments: [
            ("short", "pw12345"),
            ("longpw", "this-is-a-very-long-password-123"),
        ],
        [SslMode.disable, .prefer])
    func login(user: (String, String), ssl: SslMode) async throws {
        for host in ["127.0.0.1", "localhost"] {
            for cache in ["cold", "warm"] {
                if cache == "cold" { try await MySQLAuthMatrix.flushCache() }
                let config = MySQLAuthMatrix.config(host: host, user: user.0, password: user.1, ssl: ssl)
                do {
                    let db = try await MySQLDriver(config: config)
                    try await db.testConnection()
                    await db.close()
                } catch {
                    Issue.record("\(user.0) ssl=\(ssl) host=\(host) cache=\(cache): \(error.localizedDescription)")
                }
            }
        }
    }
}

@Suite(
    "Reconnecting after the server drops the session", .serialized,
    .enabled(if: MySQLAuthMatrix.port != nil, "set TEST_MYSQL_AUTH_PORT to enable"))
struct ResilientConnectionTests {
    /// KILL the session from another connection, as `wait_timeout` would.
    private func killSession(of db: any DatabaseConnection) async throws {
        let id = try await db.execute(sql: "SELECT CONNECTION_ID()").rows.first?.first?.integerValue
        let root = try await MySQLDriver(config: MySQLAuthMatrix.config(host: "127.0.0.1", user: "root", password: nil, ssl: .prefer))
        _ = try await root.execute(sql: "KILL \(try #require(id))")
        await root.close()
        try await Task.sleep(for: .milliseconds(200))
    }

    private func connect() async throws -> any DatabaseConnection {
        try await DriverFactory.connect(MySQLAuthMatrix.config(
            host: "localhost", user: "longpw", password: "this-is-a-very-long-password-123", ssl: .disable))
    }

    @Test("a read after the session dies reconnects and succeeds")
    func readRetries() async throws {
        let db = try await connect()
        try await killSession(of: db)
        let result = try await db.execute(sql: "SELECT 41 + 1")
        #expect(result.rows.first?.first?.integerValue == 42)
        await db.close()
    }

    @Test("a write on a socket already closed is retried, since it never left")
    func unsentWriteRetries() async throws {
        let db = try await connect()
        _ = try await db.execute(sql: "CREATE TABLE IF NOT EXISTS demo.resilient (n INT)")
        try await killSession(of: db)
        let result = try await db.execute(sql: "INSERT INTO demo.resilient VALUES (1)")
        #expect(result.affectedRows == 1)
        _ = try await db.execute(sql: "DROP TABLE demo.resilient")
        await db.close()
    }

    @Test("a lost transaction is reported, and the next call works")
    func lostTransactionIsReported() async throws {
        let db = try await connect()
        try await db.beginTransaction()
        #expect(await db.isInTransaction)
        try await killSession(of: db)
        await #expect(throws: DBKonnError.self) { _ = try await db.execute(sql: "SELECT 1") }
        #expect(await db.isInTransaction == false)
        #expect(try await db.execute(sql: "SELECT 1").rows.count == 1)
        await db.close()
    }
}
