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
            ("170.6.60.2", 170, 6, false),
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

@Suite("Backups never cost data")
struct BackupSafetyTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dbkonn-safe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func tool(_ script: String, in directory: URL) throws -> DumpTool {
        let url = directory.appendingPathComponent("fake_tool")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return DumpTool(url: url, versionLine: "", major: 18, minor: 0, isMariaDB: false)
    }

    private let config = ConnectionConfig(engine: .postgres, host: "127.0.0.1", port: 1)

    /// The tool writes half a file, then fails or is stopped.
    @Test(arguments: [false, true])
    func anEarlierBackupSurvivesAFailedOne(stopped: Bool) async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = folder.appendingPathComponent("shop.dump")
        try Data("good".utf8).write(to: old)
        let tool = try tool(
            "for a in \"$@\"; do case $a in --file=*) echo half > \"${a#--file=}\";; esac; done; \(stopped ? "exec sleep 20" : "exit 1")",
            in: folder)
        let config = config
        let work = Task {
            try await BackupRunner.backup(
                config, database: "shop", options: BackupOptions(format: .postgresCustom), to: old, tool: tool,
                hostKeyApprover: nil, progress: { _ in })
        }
        if stopped {
            try await Task.sleep(for: .milliseconds(400))
            work.cancel()
        }
        await #expect(throws: (any Error).self) { try await work.value }
        #expect(try String(contentsOf: old, encoding: .utf8) == "good")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["fake_tool", "shop.dump"])
    }

    @Test func theOpenSQLiteFileCannotBeTheDestination() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let live = folder.appendingPathComponent("live.sqlite")
        FileManager.default.createFile(atPath: live.path, contents: nil)
        let config = ConnectionConfig(engine: .sqlite, filePath: live.path)
        let db = try SQLiteDriver(config: config)
        _ = try await db.execute(sql: "CREATE TABLE t (id INT)")
        let link = folder.appendingPathComponent("link.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: live)
        for destination in [live, link] {
            await #expect(throws: DBKonnError.self) {
                try await BackupRunner.backup(
                    config, database: "", options: BackupOptions(format: .sqliteFile), to: destination, tool: nil,
                    hostKeyApprover: nil, progress: { _ in })
            }
        }
        #expect(try await db.execute(sql: "SELECT * FROM t").rows.isEmpty)
        await db.close()
        // Over an older backup it is fine.
        let old = folder.appendingPathComponent("old.sqlite")
        try Data("old".utf8).write(to: old)
        try await BackupRunner.backup(
            config, database: "", options: BackupOptions(format: .sqliteFile), to: old, tool: nil,
            hostKeyApprover: nil, progress: { _ in })
        #expect(RestoreSource.detect(old) == .sqliteFile)
    }

    /// sqlpackage itself needs a SQL Server; this pins down what it is told.
    @Test func sqlPackageIsToldWhereToConnect() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = try tool(
            """
            for a in "$@"; do case $a in /TargetFile:*) printf 'PK\\003\\004 model.xml' > "${a#/TargetFile:}";; esac; echo "$a"; done
            """, in: folder)
        let config = ConnectionConfig(
            engine: .mssql, host: "db.example.com", port: 1444, username: "sa", password: "p w;\"1", sslMode: .require)
        let file = folder.appendingPathComponent("my shop.bacpac")
        let lines = Lines()
        try await BackupRunner.backup(
            config, database: "shop", options: BackupOptions(format: .mssqlBacpac), to: file, tool: tool,
            hostKeyApprover: nil, progress: { if case .log(let line) = $0 { lines.add(line) } })
        #expect(RestoreSource.detect(file) == .bacpac)
        #expect(lines.all.first == "/Action:Export")
        #expect(lines.all.dropFirst(2) == [
            "/SourceServerName:tcp:db.example.com,1444", "/SourceDatabaseName:shop", "/SourceUser:sa",
            "/SourcePassword:p w;\"1", "/SourceEncryptConnection:True", "/SourceTrustServerCertificate:True",
        ])
        let restored = Lines()
        try await BackupRunner.restore(
            config, database: "copy", from: file, kind: .bacpac, options: RestoreOptions(), tool: tool,
            hostKeyApprover: nil, progress: { if case .log(let line) = $0 { restored.add(line) } })
        #expect(restored.all.prefix(4) == [
            "/Action:Import", "/SourceFile:\(file.path)", "/TargetServerName:tcp:db.example.com,1444", "/TargetDatabaseName:copy",
        ])
    }

    /// Carrying on past errors must not be reported as a clean restore.
    private func skipped(
        _ config: ConnectionConfig, database: String, script: String, tool: DumpToolKind
    ) async throws -> Int {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("s.sql")
        try Data(script.utf8).write(to: file)
        var options = RestoreOptions()
        await #expect(throws: DBKonnError.self) {
            try await BackupRunner.restore(
                config, database: database, from: file, kind: .sqlScript, options: options,
                tool: DumpToolLocator.best(tool), hostKeyApprover: nil, progress: { _ in })
        }
        options.stopOnError = false
        return try await BackupRunner.restore(
            config, database: database, from: file, kind: .sqlScript, options: options,
            tool: DumpToolLocator.best(tool), hostKeyApprover: nil, progress: { _ in })
    }

    @Test(.enabled(if: PostgresTestConfig.config != nil))
    func postgresCountsSkippedErrors() async throws {
        let config = PostgresTestConfig.config!
        let count = try await skipped(
            config, database: config.database!, script: "SELECT * FROM nope_1;\nSELECT 1;\nSELECT * FROM nope_2;\n", tool: .psql)
        #expect(count == 2)
    }

    @Test(.enabled(if: PostgresTestConfig.config != nil))
    func postgresArchiveCountsSkippedErrors() async throws {
        let config = PostgresTestConfig.config!
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let admin = try await PostgresDriver(config: config)
        for sql in ["DROP DATABASE IF EXISTS rt_skip", "CREATE DATABASE rt_skip"] { _ = try await admin.execute(sql: sql) }
        var copy = config
        copy.database = "rt_skip"
        let db = try await PostgresDriver(config: copy)
        _ = try await db.execute(sql: "CREATE TABLE a (id INT PRIMARY KEY)")
        _ = try await db.execute(sql: "INSERT INTO a VALUES (1)")
        let file = folder.appendingPathComponent("a.dump")
        try await BackupRunner.backup(
            config, database: "rt_skip", options: BackupOptions(format: .postgresCustom), to: file,
            tool: DumpToolLocator.best(.pgDump), hostKeyApprover: nil, progress: { _ in })
        // Everything is already there, so creating it again fails.
        var options = RestoreOptions()
        options.stopOnError = false
        let tool = DumpToolLocator.best(.pgRestore)
        let count = try await BackupRunner.restore(
            config, database: "rt_skip", from: file, kind: .postgresArchive, options: options, tool: tool,
            hostKeyApprover: nil, progress: { _ in })
        #expect(count >= 1)
        // Not reaching the server at all is still a failure.
        await #expect(throws: DBKonnError.self) {
            try await BackupRunner.restore(
                config, database: "rt_no_such_db", from: file, kind: .postgresArchive, options: options, tool: tool,
                hostKeyApprover: nil, progress: { _ in })
        }
        // Dropping first makes it clean.
        options.clean = true
        options.stopOnError = true
        let clean = try await BackupRunner.restore(
            config, database: "rt_skip", from: file, kind: .postgresArchive, options: options, tool: tool,
            hostKeyApprover: nil, progress: { _ in })
        #expect(clean == 0)
        #expect(try await db.execute(sql: "SELECT * FROM a").rows.count == 1)
        await db.close()
        _ = try await admin.execute(sql: "DROP DATABASE rt_skip")
        await admin.close()
    }

    @Test(.enabled(if: MySQLAuthMatrix.port != nil))
    func mysqlCountsSkippedErrors() async throws {
        let config = MySQLAuthMatrix.config(
            host: "127.0.0.1", user: "longpw", password: "this-is-a-very-long-password-123", ssl: .disable)
        let count = try await skipped(
            config, database: "t", script: "SELECT * FROM nope_1;\nSELECT 1;\nSELECT * FROM nope_2;\n", tool: .mysqlClient)
        #expect(count == 2)
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
}

private final class Fractions: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func add(_ value: Double) { lock.lock(); values.append(value); lock.unlock() }
    var last: Double? { lock.lock(); defer { lock.unlock() }; return values.last }
}
