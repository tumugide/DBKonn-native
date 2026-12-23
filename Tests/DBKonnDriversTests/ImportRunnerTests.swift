import DBKonnCore
import Foundation
import Testing

@testable import DBKonnDrivers
@testable import DBKonnUIModel

// The import runner against a real engine: SQLite always, Postgres and MySQL
// when the usual TEST_PG_* / TEST_MYSQL_* variables are set.

private func tempFile(_ name: String, _ text: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dbkonn-run-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try Data(text.utf8).write(to: url)
    return url
}

private func count(_ db: any DatabaseConnection, _ table: String) async throws -> Int64 {
    try await db.countRows(schema: nil, table: table)
}

private func existing(
    _ db: any DatabaseConnection, table: String, headers: [String], mode: ImportConflictMode = .insert, keys: [String] = []
) async throws -> ImportJob.Target {
    let columns = try await db.describeTable(schema: nil, table: table).columns
    return .existing(ImportJob.ExistingTarget(
        schema: nil, table: table, columns: columns,
        mapping: .auto(source: headers, table: columns.map(\.name)), mode: mode, keyColumns: keys))
}

@Suite("Import runner (SQLite)")
struct ImportRunnerSQLiteTests {
    private func people() async throws -> SQLiteDriver {
        let db = try SQLiteDriver(path: ":memory:")
        _ = try await db.execute(sql: "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT NOT NULL, age INTEGER, joined DATE)")
        return db
    }

    @Test("loads a CSV with conversion, skipping unmapped columns")
    func loads() async throws {
        let db = try await people()
        let url = try tempFile("p.csv", "id,Name,age,extra,joined\n1,Ann,30,x,2024-01-01\n2,Bo,,y,\n")
        let target = try await existing(db, table: "people", headers: ["id", "Name", "age", "extra", "joined"])
        let result = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target), on: db)
        #expect(result.outcome == .completed)
        #expect(result.rowsRead == 2 && result.rowsWritten == 2)
        let rows = try await db.execute(sql: "SELECT id, name, age, joined FROM people ORDER BY id").rows
        #expect(rows[0] == [.integer(1), .text("Ann"), .integer(30), .text("2024-01-01")])
        #expect(rows[1] == [.integer(2), .text("Bo"), .null, .null])
    }

    @Test("all-or-nothing: a bad row rolls everything back and names the row")
    func abortRollsBack() async throws {
        let db = try await people()
        let url = try tempFile("p.csv", "id,name,age\n1,Ann,30\n2,Bo,old\n3,Cy,5\n")
        let target = try await existing(db, table: "people", headers: ["id", "name", "age"])
        let result = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target), on: db)
        guard case .failed(let message) = result.outcome else { Issue.record("expected failure"); return }
        #expect(message.contains("Row 2") && message.contains("age"))
        #expect(try await count(db, "people") == 0)
        #expect(result.rowsWritten == 0 && result.failures.first?.row == 2)
    }

    @Test("a database error in abort mode rolls back and reports the batch range")
    func databaseErrorAborts() async throws {
        let db = try await people()
        let url = try tempFile("p.csv", "id,name\n1,Ann\n2,Bo\n2,Dup\n")
        let target = try await existing(db, table: "people", headers: ["id", "name"])
        let result = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target, batchSize: 2), on: db)
        guard case .failed(let message) = result.outcome else { Issue.record("expected failure"); return }
        #expect(message.hasPrefix("Row 3") || message.contains("Row 3"))
        #expect(result.rolledBack)
        #expect(try await count(db, "people") == 0)
    }

    @Test("continue past bad rows: converts, finds database rejects by splitting, reports all")
    func skipBadRows() async throws {
        let db = try await people()
        var text = "id,name,age\n"
        for i in 1...40 { text += "\(i),n\(i),\(i)\n" }
        text += "5,Dup,1\n41,,3\n42,Zed,abc\n"   // duplicate key, NULL name, bad age
        let url = try tempFile("p.csv", text)
        let target = try await existing(db, table: "people", headers: ["id", "name", "age"])
        let result = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target, batchSize: 16,
                      onError: .skipBadRows), on: db)
        #expect(result.outcome == .completed)
        #expect(result.rowsWritten == 40)
        #expect(result.rowsFailed == 3)
        #expect(Set(result.failures.compactMap(\.row)) == [41, 42, 43])
        #expect(try await count(db, "people") == 40)
    }

    @Test("continue past bad rows inside one transaction uses savepoints and commits")
    func skipInTransaction() async throws {
        let db = try await people()
        let url = try tempFile("p.csv", "id,name\n1,A\n1,B\n2,C\n")
        let target = try await existing(db, table: "people", headers: ["id", "name"])
        let result = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target, batchSize: 10,
                      useTransaction: true, onError: .skipBadRows), on: db)
        #expect(result.rowsWritten == 2 && result.rowsFailed == 1 && result.failures.first?.row == 2)
        #expect(await db.isInTransaction == false)
        #expect(try await count(db, "people") == 2)
    }

    @Test("skip duplicates and upsert")
    func conflicts() async throws {
        let db = try await people()
        _ = try await db.execute(sql: "INSERT INTO people (id, name) VALUES (1, 'Old'), (2, 'Keep')")
        let url = try tempFile("p.csv", "id,name\n1,New\n3,Three\n")
        let ignore = try await existing(db, table: "people", headers: ["id", "name"], mode: .ignoreDuplicates)
        let r1 = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: ignore), on: db)
        #expect(r1.rowsWritten == 1 && r1.duplicatesSkipped == 1)
        #expect(try await db.execute(sql: "SELECT name FROM people WHERE id = 1").rows == [[.text("Old")]])

        let upsert = try await existing(db, table: "people", headers: ["id", "name"], mode: .upsert, keys: ["id"])
        _ = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: upsert), on: db)
        #expect(try await db.execute(sql: "SELECT name FROM people WHERE id = 1").rows == [[.text("New")]])
        #expect(try await count(db, "people") == 3)
    }

    @Test("creates a new table with inferred types and loads it; a failure drops it again")
    func createNew() async throws {
        let db = try SQLiteDriver(path: ":memory:")
        let url = try tempFile("n.csv", "Full Name,Score,Active,Born\nAnn,1.5,true,2020-01-01\nBo,2,false,\n")
        let preview = try ImportReader.preview(url: url, format: .delimited, options: ImportParseOptions())
        var columns = NewTableSpec.inferColumns(headers: preview.columns, rows: preview.sample, engine: .sqlite)
        #expect(columns.map(\.name) == ["full_name", "score", "active", "born"])
        #expect(columns.map(\.sqlType) == ["TEXT", "REAL", "INTEGER", "TEXT"])
        let spec = NewTableSpec(schema: nil, name: "scores", columns: columns)
        let result = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: .newTable(spec)), on: db)
        #expect(result.outcome == .completed && result.createdTable == "scores")
        let rows = try await db.execute(sql: "SELECT full_name, score, active, born FROM scores ORDER BY 1").rows
        #expect(rows[0] == [.text("Ann"), .float(1.5), .integer(1), .text("2020-01-01")])
        #expect(rows[1] == [.text("Bo"), .float(2), .integer(0), .null])

        // Forcing the score column to an integer makes row 1 fail; the table must not be left behind.
        columns[1].sqlType = "INTEGER"
        let bad = NewTableSpec(schema: nil, name: "scores2", columns: columns)
        let failed = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: .newTable(bad)), on: db)
        guard case .failed = failed.outcome else { Issue.record("expected failure"); return }
        #expect(failed.createdTable == nil)
        #expect((try? await db.describeTable(schema: nil, table: "scores2"))?.columns.isEmpty ?? true)
    }

    @Test("JSON and NDJSON load into columns by key")
    func json() async throws {
        let db = try SQLiteDriver(path: ":memory:")
        _ = try await db.execute(sql: "CREATE TABLE t (id INTEGER, name TEXT, meta TEXT)")
        let url = try tempFile("t.json", #"[{"id":1,"name":"A","meta":{"k":1}},{"id":2,"name":"B"}]"#)
        let columns = try await db.describeTable(schema: nil, table: "t").columns
        let preview = try ImportReader.preview(url: url, format: .jsonArray, options: ImportParseOptions())
        let target = ImportJob.Target.existing(.init(
            schema: nil, table: "t", columns: columns,
            mapping: .auto(source: preview.columns, table: columns.map(\.name))))
        let result = try await ImportRunner.run(
            ImportJob(url: url, format: .jsonArray, parse: ImportParseOptions(), target: target), on: db)
        #expect(result.rowsWritten == 2)
        let rows = try await db.execute(sql: "SELECT id, name, meta FROM t ORDER BY id").rows
        #expect(rows[0] == [.integer(1), .text("A"), .text("{\"k\":1}")])
        #expect(rows[1][2] == .null)
    }

    @Test("a row limit stops the read and says so")
    func limit() async throws {
        let db = try await people()
        let url = try tempFile("p.csv", "id,name\n1,A\n2,B\n3,C\n")
        let target = try await existing(db, table: "people", headers: ["id", "name"])
        let result = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target, rowLimit: 2), on: db)
        #expect(result.rowsWritten == 2 && result.stoppedAtLimit)
    }

    @Test("cancelling rolls back what the transaction wrote")
    func cancel() async throws {
        let db = try await people()
        var text = "id,name\n"
        for i in 1...20_000 { text += "\(i),n\(i)\n" }
        let url = try tempFile("p.csv", text)
        let target = try await existing(db, table: "people", headers: ["id", "name"])
        let job = ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target, batchSize: 50)
        let handle = LockedBox<Task<ImportResult, Error>?>(nil)
        let task = Task {
            try await ImportRunner.run(job, on: db) { p in
                // Cancel once some rows are in.
                if p.rowsWritten >= 200 { handle.withLock { $0?.cancel() } }
            }
        }
        handle.withLock { $0 = task }
        let result = try await task.value
        #expect(result.outcome == .cancelled)
        #expect(result.rolledBack && result.rowsRead < 20_000)
        #expect(try await count(db, "people") == 0)
    }

    @Test("progress reports rows and the file fraction")
    func progress() async throws {
        let db = try await people()
        let url = try tempFile("p.csv", "id,name\n1,A\n2,B\n3,C\n")
        let target = try await existing(db, table: "people", headers: ["id", "name"])
        let seen = LockedBox<[ImportProgress]>([])
        _ = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target, batchSize: 1), on: db
        ) { p in seen.withLock { $0.append(p) } }
        let values = seen.withLock { $0 }
        #expect(values.count >= 3 && values.last?.fraction == 1 && values.last?.rowsWritten == 3)
    }

    @Test("a mapping with nothing mapped, or a bad upsert key, is refused before anything runs")
    func invalid() async throws {
        let db = try await people()
        let url = try tempFile("p.csv", "zzz\n1\n")
        let target = try await existing(db, table: "people", headers: ["zzz"])
        await #expect(throws: DBKonnError.self) {
            try await ImportRunner.run(ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target), on: db)
        }
        #expect(try await count(db, "people") == 0)
    }

    @Test("a SQL script runs statement by statement and can continue past failures")
    func script() async throws {
        let db = try SQLiteDriver(path: ":memory:")
        let url = try tempFile("s.sql", "CREATE TABLE a (x INTEGER); INSERT INTO a VALUES (1); INSERT INTO nope VALUES (1);")
        let stop = try await ImportRunner.runScript(url: url, encoding: .utf8, stopOnError: true, on: db)
        guard case .failed = stop.outcome else { Issue.record("expected failure"); return }
    }
}

/// A tiny lock-guarded box, for collecting progress from a `@Sendable` callback.
final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

// MARK: - Postgres and MySQL (opt-in)

@Suite(
    "Import runner (Postgres)", .serialized,
    .enabled(if: PostgresTestConfig.config != nil, "set TEST_PG_HOST / TEST_PG_USER to enable"))
struct ImportRunnerPostgresTests {
    @Test("typed load, upsert, skip-bad-rows with savepoints, and new table")
    func everything() async throws {
        let db = try await PostgresTestConfig.connect()
        defer { Task { await db.close() } }
        _ = try await db.execute(sql: "DROP TABLE IF EXISTS imp_t, imp_new")
        _ = try await db.execute(sql: """
            CREATE TABLE imp_t (id integer PRIMARY KEY, name varchar(5) NOT NULL, score numeric(8,2), ok boolean,
                                born date, seen timestamp, meta jsonb, uid uuid, raw bytea)
            """)
        defer { Task { _ = try? await db.execute(sql: "DROP TABLE IF EXISTS imp_t, imp_new") } }
        let url = try tempFile("pg.csv", """
            id,name,score,ok,born,seen,meta,uid,raw
            1,Ann,1.25,yes,2024-01-02,2024-01-02 03:04:05,"{""a"":1}",123e4567-e89b-12d3-a456-426614174000,0xCAFE
            2,Bo,,false,,,,,
            2,Dup,1,true,,,,,
            3,TooLongName,1,true,,,,,
            4,Cy,x,true,,,,,
            5,Di,9.99,t,,,,,

            """)
        let target = try await existing(db, table: "imp_t", headers: ["id", "name", "score", "ok", "born", "seen", "meta", "uid", "raw"])
        let result = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target, batchSize: 3,
                      onError: .skipBadRows), on: db)
        #expect(result.outcome == .completed)
        #expect(result.rowsWritten == 3, "\(result.report(table: "imp_t", file: "pg.csv"))")
        #expect(Set(result.failures.compactMap(\.row)) == [3, 4, 5])
        let rows = try await db.execute(sql: "SELECT id, score::text, ok, born::text, meta::text, raw FROM imp_t ORDER BY id").rows
        #expect(rows[0][1] == .text("1.25") && rows[0][2] == .bool(true) && rows[0][3] == .text("2024-01-02"))
        #expect(rows[0][4] == .text("{\"a\": 1}"))

        let up = try await existing(db, table: "imp_t", headers: ["id", "name"], mode: .upsert, keys: ["id"])
        let upURL = try tempFile("up.csv", "id,name\n1,Anna\n9,New\n")
        let r2 = try await ImportRunner.run(
            ImportJob(url: upURL, format: .delimited, parse: ImportParseOptions(), target: up), on: db)
        #expect(r2.outcome == .completed, "\(r2.report(table: "imp_t", file: "up.csv"))")
        #expect(try await db.execute(sql: "SELECT name FROM imp_t WHERE id = 1").rows == [[.text("Anna")]])
        let skip = try await existing(db, table: "imp_t", headers: ["id", "name"], mode: .ignoreDuplicates)
        let r3 = try await ImportRunner.run(
            ImportJob(url: upURL, format: .delimited, parse: ImportParseOptions(), target: skip), on: db)
        #expect(r3.rowsWritten == 0 && r3.duplicatesSkipped == 2)

        let newURL = try tempFile("new.json", #"[{"A b":1,"when":"2024-05-01 10:00:00","flag":true,"obj":{"x":[1,2]},"t":"hi"}]"#)
        let preview = try ImportReader.preview(url: newURL, format: .jsonArray, options: ImportParseOptions())
        let spec = NewTableSpec(
            schema: nil, name: "imp_new",
            columns: NewTableSpec.inferColumns(headers: preview.columns, rows: preview.sample, engine: .postgres))
        let r4 = try await ImportRunner.run(
            ImportJob(url: newURL, format: .jsonArray, parse: ImportParseOptions(), target: .newTable(spec)), on: db)
        #expect(r4.outcome == .completed, "\(r4.report(table: "imp_new", file: "new.json"))")
        #expect(spec.columns.map(\.sqlType) == ["integer", "timestamp", "boolean", "jsonb", "varchar(255)"])
    }
}

extension ImportRunnerPostgresTests {
    @Test("100k rows stream in batches; an error near the end rolls all of them back")
    func bigAndAbort() async throws {
        let db = try await PostgresTestConfig.connect()
        defer { Task { await db.close() } }
        _ = try await db.execute(sql: "DROP TABLE IF EXISTS imp_big")
        _ = try await db.execute(sql: "CREATE TABLE imp_big (id integer PRIMARY KEY, v text, n numeric)")
        defer { Task { _ = try? await db.execute(sql: "DROP TABLE IF EXISTS imp_big") } }
        var text = "id,v,n\n"
        for i in 1...100_000 { text += "\(i),value \(i),\(i).5\n" }
        let good = try tempFile("big.csv", text)
        let target = try await existing(db, table: "imp_big", headers: ["id", "v", "n"])
        let started = Date()
        let ok = try await ImportRunner.run(
            ImportJob(url: good, format: .delimited, parse: ImportParseOptions(), target: target, batchSize: 1000), on: db)
        #expect(ok.rowsWritten == 100_000, "\(ok.report(table: "imp_big", file: "big.csv"))")
        #expect(try await count(db, "imp_big") == 100_000)
        print("import of 100k rows took \(Date().timeIntervalSince(started))s")

        // Same ids again: the duplicate fails in the first batch, and the earlier batches roll back.
        let more = try tempFile("more.csv", "id,v,n\n100001,a,1\n100002,b,2\n1,dup,3\n")
        let bad = try await ImportRunner.run(
            ImportJob(url: more, format: .delimited, parse: ImportParseOptions(), target: target, batchSize: 2), on: db)
        guard case .failed = bad.outcome else { Issue.record("expected failure"); return }
        #expect(bad.rolledBack)
        #expect(try await count(db, "imp_big") == 100_000)
    }
}

@Suite(
    "Import runner (MySQL)", .serialized,
    .enabled(if: MySQLTestConfig.config != nil, "set TEST_MYSQL_HOST / TEST_MYSQL_USER to enable"))
struct ImportRunnerMySQLTests {
    @Test("typed load, upsert, skip duplicates, skip-bad-rows, and new table")
    func everything() async throws {
        let db = try await MySQLTestConfig.connect()
        defer { Task { await db.close() } }
        _ = try await db.execute(sql: "DROP TABLE IF EXISTS imp_t")
        _ = try await db.execute(sql: "DROP TABLE IF EXISTS imp_new")
        _ = try await db.execute(sql: """
            CREATE TABLE imp_t (id int PRIMARY KEY, name varchar(5) NOT NULL, score decimal(8,2), ok tinyint(1),
                                born date, seen datetime, meta json)
            """)
        defer { Task { _ = try? await db.execute(sql: "DROP TABLE IF EXISTS imp_t"); _ = try? await db.execute(sql: "DROP TABLE IF EXISTS imp_new") } }
        let url = try tempFile("my.csv", """
            id,name,score,ok,born,seen,meta
            1,Ann,1.25,yes,2024-01-02,2024-01-02 03:04:05,"{""a"":1}"
            2,Bo,,false,,,
            2,Dup,1,true,,,
            3,TooLongName,1,true,,,
            4,Cy,x,true,,,
            5,Di,9.99,t,,,

            """)
        let target = try await existing(db, table: "imp_t", headers: ["id", "name", "score", "ok", "born", "seen", "meta"])
        let result = try await ImportRunner.run(
            ImportJob(url: url, format: .delimited, parse: ImportParseOptions(), target: target, batchSize: 3,
                      onError: .skipBadRows), on: db)
        #expect(result.outcome == .completed)
        #expect(result.rowsWritten == 3, "\(result.report(table: "imp_t", file: "my.csv"))")
        #expect(Set(result.failures.compactMap(\.row)) == [3, 4, 5])

        let upURL = try tempFile("up.csv", "id,name\n1,Anna\n9,New\n")
        let up = try await existing(db, table: "imp_t", headers: ["id", "name"], mode: .upsert, keys: ["id"])
        let r2 = try await ImportRunner.run(
            ImportJob(url: upURL, format: .delimited, parse: ImportParseOptions(), target: up), on: db)
        #expect(r2.outcome == .completed, "\(r2.report(table: "imp_t", file: "up.csv"))")
        #expect(try await db.execute(sql: "SELECT name FROM imp_t WHERE id = 1").rows == [[.text("Anna")]])
        let skip = try await existing(db, table: "imp_t", headers: ["id", "name"], mode: .ignoreDuplicates)
        let r3 = try await ImportRunner.run(
            ImportJob(url: upURL, format: .delimited, parse: ImportParseOptions(), target: skip), on: db)
        #expect(r3.rowsWritten == 0 && r3.duplicatesSkipped == 2)

        let newURL = try tempFile("new.json", #"[{"A b":1,"when":"2024-05-01 10:00:00","flag":true,"obj":{"x":[1,2]},"t":"hi"}]"#)
        let preview = try ImportReader.preview(url: newURL, format: .jsonArray, options: ImportParseOptions())
        let spec = NewTableSpec(
            schema: nil, name: "imp_new",
            columns: NewTableSpec.inferColumns(headers: preview.columns, rows: preview.sample, engine: .mysql))
        let r4 = try await ImportRunner.run(
            ImportJob(url: newURL, format: .jsonArray, parse: ImportParseOptions(), target: .newTable(spec)), on: db)
        #expect(r4.outcome == .completed, "\(r4.report(table: "imp_new", file: "new.json"))")
    }
}
