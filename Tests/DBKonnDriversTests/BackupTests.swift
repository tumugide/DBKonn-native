import DBKonnCore
import Foundation
import Testing

@testable import DBKonnDrivers

@Suite("Dump tool discovery")
struct DumpToolTests {
    @Test(
        "reads versions the way each tool prints them",
        arguments: [
            ("pg_dump (PostgreSQL) 18.1", 18, 1, false),
            ("pg_dump (PostgreSQL) 16.4 (Homebrew)", 16, 4, false),
            ("mysqldump  Ver 9.7.1 for macos15.7 on arm64 (MySQL Community Server - GPL)", 9, 7, false),
            ("mysqldump  Ver 8.0.36 for Linux on x86_64", 8, 0, false),
            ("mariadb-dump from 11.4.2-MariaDB, client 10.19 for osx10.19 (arm64)", 11, 4, true),
            ("mysqldump  Ver 10.19 Distrib 10.6.16-MariaDB, for Linux (x86_64)", 10, 6, true),
        ])
    func parse(line: String, major: Int, minor: Int, mariaDB: Bool) throws {
        let tool = try #require(DumpToolLocator.parse(versionOutput: line + "\n", url: URL(fileURLWithPath: "/x")))
        #expect(tool.major == major && tool.minor == minor && tool.isMariaDB == mariaDB)
    }

    @Test("sniffs restore files by content, not extension")
    func detect() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = directory.appendingPathComponent("a.sql")
        try Data("PGDMP\u{1}\u{e}".utf8).write(to: archive)
        let script = directory.appendingPathComponent("b.dump")
        try Data("CREATE TABLE t (id int);".utf8).write(to: script)
        #expect(RestoreSource.detect(archive) == .postgresArchive)
        #expect(RestoreSource.detect(script) == .sqlScript)
    }
}

/// Backs up a seeded database with each format and restores it into a fresh
/// one, through the real tools. Opt-in, like the other integration suites.
@Suite("Backup and restore round trip", .serialized)
struct BackupRoundTripTests {
    static let seed = [
        "CREATE TABLE rt_items (id INT PRIMARY KEY, name VARCHAR(50), note TEXT)",
        "INSERT INTO rt_items VALUES (1, 'alpha', 'it''s'), (2, 'beta', NULL), (3, 'gamma', 'línea\nnueva')",
    ]

    static func scratch(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dbkonn-rt-\(UUID().uuidString).\(name)")
    }

    private func roundTrip(
        admin: any DatabaseConnection, config: ConnectionConfig, format: BackupFormat,
        restoreKind: DumpToolKind, connectTo: (String) async throws -> any DatabaseConnection
    ) async throws {
        let source = "rt_src_\(format.rawValue.lowercased())", target = "rt_dst_\(format.rawValue.lowercased())"
        for name in [source, target] {
            _ = try? await admin.execute(sql: "DROP DATABASE IF EXISTS \(name)")
            _ = try await admin.execute(sql: "CREATE DATABASE \(name)")
        }
        let seeded = try await connectTo(source)
        for statement in Self.seed { _ = try await seeded.execute(sql: statement) }
        await seeded.close()

        let file = Self.scratch(format.fileExtension)
        defer { try? FileManager.default.removeItem(at: file) }
        let kind = try #require(format.tool)
        let tool = try #require(DumpToolLocator.best(kind), "no \(kind.displayName) on this Mac")
        try await BackupRunner.backup(
            config, database: source, options: BackupOptions(format: format), to: file, tool: tool,
            hostKeyApprover: nil, progress: { _ in })
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0) > 0)

        let detected = RestoreSource.detect(file)
        #expect(detected == (format == .postgresCustom ? .postgresArchive : .sqlScript))
        let fractions = Fractions()
        try await BackupRunner.restore(
            config, database: target, from: file, kind: detected, options: RestoreOptions(),
            tool: DumpToolLocator.best(restoreKind), hostKeyApprover: nil,
            progress: { if case .fraction(let f) = $0 { fractions.add(f) } })
        if detected == .sqlScript { #expect(fractions.last == 1) }

        let restored = try await connectTo(target)
        let rows = try await restored.execute(sql: "SELECT id, name, note FROM rt_items ORDER BY id").rows
        #expect(rows == [
            [.integer(1), .text("alpha"), .text("it's")],
            [.integer(2), .text("beta"), .null],
            [.integer(3), .text("gamma"), .text("línea\nnueva")],
        ])
        await restored.close()
        for name in [source, target] { _ = try? await admin.execute(sql: "DROP DATABASE IF EXISTS \(name)") }
    }

    @Test("PostgreSQL", .enabled(if: PostgresTestConfig.config != nil), arguments: [BackupFormat.postgresCustom, .postgresPlain])
    func postgres(format: BackupFormat) async throws {
        let config = PostgresTestConfig.config!
        let admin = try await PostgresDriver(config: config)
        try await roundTrip(admin: admin, config: config, format: format, restoreKind: format == .postgresCustom ? .pgRestore : .psql) { db in
            var copy = config
            copy.database = db
            return try await PostgresDriver(config: copy)
        }
        await admin.close()
    }

    @Test("MySQL", .enabled(if: MySQLAuthMatrix.port != nil))
    func mysql() async throws {
        // A long password with no TLS: the case the options file and the
        // driver fix both have to get right.
        let config = MySQLAuthMatrix.config(host: "127.0.0.1", user: "longpw", password: "this-is-a-very-long-password-123", ssl: .disable)
        let admin = try await MySQLDriver(config: config)
        try await roundTrip(admin: admin, config: config, format: .mysqlSQL, restoreKind: .mysqlClient) { db in
            var copy = config
            copy.database = db
            return try await MySQLDriver(config: copy)
        }
        await admin.close()
    }

    @Test("SQLite copies the file consistently")
    func sqlite() async throws {
        let original = Self.scratch("sqlite"), copy = Self.scratch("sqlite")
        defer { [original, copy].forEach { try? FileManager.default.removeItem(at: $0) } }
        FileManager.default.createFile(atPath: original.path, contents: nil)  // an empty file is a new database
        let db = try SQLiteDriver(config: ConnectionConfig(engine: .sqlite, filePath: original.path))
        for statement in Self.seed { _ = try await db.execute(sql: statement) }
        await db.close()
        try await BackupRunner.backup(
            ConnectionConfig(engine: .sqlite, filePath: original.path), database: "", options: BackupOptions(format: .sqliteFile),
            to: copy, tool: nil, hostKeyApprover: nil, progress: { _ in })
        #expect(RestoreSource.detect(copy) == .sqliteFile)
        let restored = try SQLiteDriver(config: ConnectionConfig(engine: .sqlite, filePath: copy.path))
        #expect(try await restored.execute(sql: "SELECT COUNT(*) FROM rt_items").rows.first?.first?.integerValue == 3)
        await restored.close()
    }
}

private final class Fractions: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func add(_ value: Double) { lock.lock(); values.append(value); lock.unlock() }
    var last: Double? { lock.lock(); defer { lock.unlock() }; return values.last }
}
