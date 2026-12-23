import DBKonnCore
import Foundation
import Testing

@testable import DBKonnUIModel

private func parse(_ text: String, delimiter: Unicode.Scalar = ",", quote: Unicode.Scalar? = "\"") -> [[String]] {
    var parser = DelimitedRowParser(delimiter: delimiter, quote: quote)
    var rows: [[String]] = []
    parser.feed(text) { rows.append($0) }
    parser.finish { rows.append($0) }
    return rows
}

private func tempFile(_ name: String, _ content: some DataProtocol) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dbkonn-import-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try Data(content).write(to: url)
    return url
}

@Suite("Delimited parsing")
struct DelimitedParsingTests {
    @Test("quoted fields, escaped quotes, and newlines inside quotes")
    func quoting() {
        #expect(parse("a,b,c\n1,\"x, \"\"y\"\"\",\"multi\nline\"\n")
            == [["a", "b", "c"], ["1", "x, \"y\"", "multi\nline"]])
    }

    @Test("CRLF and bare CR line endings, blank lines, and no final newline")
    func lineEndings() {
        #expect(parse("id,name\r\n1,a\r\n\r\n2,b") == [["id", "name"], ["1", "a"], ["2", "b"]])
        #expect(parse("a\r1\r2") == [["a"], ["1"], ["2"]])
        #expect(parse("\n \n").isEmpty)
    }

    @Test("a chunk boundary may fall anywhere, including inside CRLF and quotes")
    func chunking() {
        let text = "a,b\r\n\"x\r\ny\",\"q\"\"z\"\r\n3,4"
        let whole = parse(text)
        for size in 1...6 {
            var parser = DelimitedRowParser(delimiter: ",", quote: "\"")
            var rows: [[String]] = []
            var index = text.startIndex
            while index < text.endIndex {
                let end = text.index(index, offsetBy: size, limitedBy: text.endIndex) ?? text.endIndex
                parser.feed(String(text[index..<end])) { rows.append($0) }
                index = end
            }
            parser.finish { rows.append($0) }
            #expect(rows == whole, "chunk size \(size)")
        }
    }

    @Test("other delimiters and no quote character")
    func delimiters() {
        #expect(parse("a\tb\n1\t2", delimiter: "\t") == [["a", "b"], ["1", "2"]])
        #expect(parse("a;b\n\"1;2\";3", delimiter: ";") == [["a", "b"], ["1;2", "3"]])
        #expect(parse("a,b\n\"x\",y", quote: nil) == [["a", "b"], ["\"x\"", "y"]])
        #expect(parse("it's,fine") == [["it's", "fine"]])
    }

    @Test("the delimiter is detected from how consistently it splits")
    func detection() {
        #expect(DelimitedOptions.detectDelimiter(sample: "a;b;c\n1;2;3\n4;5;6\n") == ";")
        #expect(DelimitedOptions.detectDelimiter(sample: "a\tb\n1\t2\n3\t4\n") == "\t")
        #expect(DelimitedOptions.detectDelimiter(sample: "name|note\nx|\"a, b, c\"\ny|z\n") == "|")
        #expect(DelimitedOptions.detectDelimiter(sample: "id,name\n1,a\n2,b\n") == ",")
        #expect(DelimitedOptions.detectDelimiter(sample: "just one column\nnothing\n") == ",")
    }

    @Test("encoding detection: BOMs, UTF-8, and Windows-1252")
    func encodings() {
        #expect(ImportEncoding.detect(sample: Data([0xEF, 0xBB, 0xBF, 0x61])) == .utf8)
        #expect(ImportEncoding.detect(sample: Data([0xFF, 0xFE, 0x61, 0x00])) == .utf16)
        #expect(ImportEncoding.detect(sample: Data("café".utf8)) == .utf8)
        // "café" in Windows-1252 is not valid UTF-8.
        #expect(ImportEncoding.detect(sample: Data([0x63, 0x61, 0x66, 0xE9, 0x0A])) == .windows1252)
        // A UTF-8 sequence cut at the end of the sample is still UTF-8.
        #expect(ImportEncoding.detect(sample: Data("café".utf8).dropLast()) == .utf8)
    }
}

@Suite("Import reader")
struct ImportReaderTests {
    @Test("header, NULL rules, short rows, and a BOM")
    func csv() throws {
        let url = try tempFile("a.csv", Data("\u{FEFF} id ,name,note\r\n1,Ann,\r\n2,NULL\r\n".utf8))
        let reader = try ImportReader(
            url: url, format: .delimited,
            options: ImportParseOptions(emptyAsNull: true, nullToken: "NULL"))
        #expect(reader.columns == ["id", "name", "note"])
        let rows = try reader.read(max: 10)
        #expect(rows == [[.text("1"), .text("Ann"), .null], [.text("2"), .null, .null]])
        #expect(try reader.read(max: 10).isEmpty)
        #expect(reader.rowsRead == 2)
    }

    @Test("empty strings stay empty when they are not NULL")
    func emptyKept() throws {
        let url = try tempFile("a.csv", Data("a,b\n1,\n".utf8))
        let reader = try ImportReader(
            url: url, format: .delimited, options: ImportParseOptions(emptyAsNull: false))
        #expect(try reader.read(max: 5) == [[.text("1"), .text("")]])
    }

    @Test("no header row names the columns and keeps every row")
    func noHeader() throws {
        let url = try tempFile("a.csv", Data("1,x\n2,y\n".utf8))
        let reader = try ImportReader(
            url: url, format: .delimited,
            options: ImportParseOptions(delimited: DelimitedOptions(hasHeader: false)))
        #expect(reader.columns == ["column1", "column2"])
        #expect(try reader.read(max: 5).count == 2)
    }

    @Test("duplicate and blank headers are made unique")
    func headerNames() throws {
        let url = try tempFile("a.csv", Data("a,A,,b\n1,2,3,4\n".utf8))
        let reader = try ImportReader(url: url, format: .delimited, options: ImportParseOptions())
        #expect(reader.columns == ["a", "A_2", "column3", "b"])
    }

    @Test("Windows-1252 and UTF-16 files decode")
    func decoding() throws {
        let latin = try tempFile("l.csv", Data([0x6E, 0x0A, 0x63, 0x61, 0x66, 0xE9, 0x0A]))
        let a = try ImportReader(url: latin, format: .delimited, options: ImportParseOptions(encoding: .windows1252))
        #expect(try a.read(max: 5) == [[.text("café")]])
        let utf16 = try tempFile("u.csv", ("n\nçá\n".data(using: .utf16) ?? Data()))
        let b = try ImportReader(url: utf16, format: .delimited, options: ImportParseOptions(encoding: .utf16))
        #expect(try b.read(max: 5) == [[.text("çá")]])
    }

    @Test("a file larger than a chunk streams in batches")
    func streams() throws {
        var text = "id,v\n"
        for i in 1...50_000 { text += "\(i),value-\(i)\n" }
        let url = try tempFile("big.csv", Data(text.utf8))
        let reader = try ImportReader(url: url, format: .delimited, options: ImportParseOptions())
        var total = 0
        var last: [RowValue] = []
        while true {
            let batch = try reader.read(max: 777)
            if batch.isEmpty { break }
            total += batch.count
            last = batch.last!
        }
        #expect(total == 50_000)
        #expect(last == [.text("50000"), .text("value-50000")])
        #expect(reader.fractionRead > 0.99)
    }

    @Test("multi-byte characters straddling a chunk boundary survive")
    func multibyte() throws {
        // Enough 3-byte characters that a 1 MiB chunk cuts one.
        let line = String(repeating: "€", count: 99) + "\n"
        let text = "c\n" + String(repeating: line, count: 12_000)
        let url = try tempFile("m.csv", Data(text.utf8))
        let reader = try ImportReader(url: url, format: .delimited, options: ImportParseOptions())
        let rows = try reader.read(max: 100_000)
        #expect(rows.count == 12_000)
        #expect(rows.allSatisfy { $0 == [.text(String(repeating: "€", count: 99))] })
    }

    @Test("JSON array of objects: key order, types, nested values, big integers")
    func jsonArray() throws {
        let json = """
            [ {"id": 1, "name": "Ann \\u00e9\\ud83d\\ude00", "tags": ["a", "b"], "n": null, "ok": true, "x": 1.5},
              {"id": 12345678901234567890, "extra": {"k": [1]}, "name": "}{\\"[" } ]
            """
        let url = try tempFile("a.json", Data(json.utf8))
        let reader = try ImportReader(url: url, format: .jsonArray, options: ImportParseOptions())
        #expect(reader.columns == ["id", "name", "tags", "n", "ok", "x", "extra"])
        let rows = try reader.read(max: 5)
        #expect(rows.count == 2)
        #expect(rows[0][0] == .integer(1))
        #expect(rows[0][1] == .text("Ann é😀"))
        #expect(rows[0][2] == .json(.array([.string("a"), .string("b")])))
        #expect(rows[0][3] == .null)
        #expect(rows[0][4] == .bool(true))
        #expect(rows[0][5] == .float(1.5))
        #expect(rows[1][0] == .text("12345678901234567890"))
        #expect(rows[1][1] == .text("}{\"["))
        #expect(rows[1][6] == .json(.object(["k": .array([.integer(1)])])))
        #expect(rows[1][3] == .null)
    }

    @Test("NDJSON, and format detection from the first character")
    func ndjson() throws {
        let url = try tempFile("a.json", Data("{\"a\":1}\n{\"a\":2,\"b\":\"x\"}\n\n".utf8))
        #expect(ImportFormat.detect(url: url) == .ndjson)
        let reader = try ImportReader(url: url, format: .ndjson, options: ImportParseOptions())
        #expect(reader.columns == ["a", "b"])
        #expect(try reader.read(max: 5) == [[.integer(1), .null], [.integer(2), .text("x")]])
        let array = try tempFile("b.json", Data("  [{\"a\":1}]".utf8))
        #expect(ImportFormat.detect(url: array) == .jsonArray)
    }

    @Test("JSON that is not objects is refused with a reason")
    func jsonErrors() throws {
        let scalars = try tempFile("s.json", Data("[1, 2, 3]".utf8))
        #expect(throws: DBKonnError.self) { try ImportReader(url: scalars, format: .jsonArray, options: ImportParseOptions()) }
        let broken = try tempFile("t.json", Data("[{\"a\": 1".utf8))
        #expect(throws: DBKonnError.self) { try ImportReader(url: broken, format: .jsonArray, options: ImportParseOptions()) }
        let empty = try tempFile("e.csv", Data())
        #expect(throws: DBKonnError.self) { try ImportReader(url: empty, format: .delimited, options: ImportParseOptions()) }
    }

    @Test("a large JSON array streams")
    func jsonStreams() throws {
        var text = "["
        for i in 1...20_000 { text += (i > 1 ? "," : "") + "{\"i\":\(i),\"s\":\"v\(i)\"}" }
        text += "]"
        let url = try tempFile("big.json", Data(text.utf8))
        let reader = try ImportReader(url: url, format: .jsonArray, options: ImportParseOptions())
        var total = 0
        while case let batch = try reader.read(max: 999), !batch.isEmpty { total += batch.count }
        #expect(total == 20_000)
    }
}

@Suite("Types and conversion")
struct ImportTypeTests {
    private func inferred(_ values: [RowValue]) -> InferredType {
        var profile = ColumnProfile()
        values.forEach { profile.observe($0) }
        return profile.inferred
    }

    @Test("inference from text")
    func inference() {
        #expect(inferred([.text("1"), .text("-20"), .null]) == .integer)
        #expect(inferred([.text("1"), .text("5000000000")]) == .bigint)
        #expect(inferred([.text("1"), .text("2.5")]) == .double)
        #expect(inferred([.text("true"), .text("False")]) == .boolean)
        #expect(inferred([.text("2024-01-31"), .text("2023-12-01")]) == .date)
        #expect(inferred([.text("2024-01-31 10:00:00"), .text("2024-01-31T10:00:00.123Z"), .text("2024-02-01")]) == .timestamp)
        #expect(inferred([.text("02134"), .text("90210")]) == .text(maxLength: 5), "leading zeros are kept")
        #expect(inferred([.text("1"), .text("abc")]) == .text(maxLength: 3))
        #expect(inferred([.null, .null]) == .text(maxLength: 0))
        #expect(inferred([.integer(1), .float(2.5)]) == .double)
        #expect(inferred([.json(.array([]))]) == .json)
        #expect(inferred([.text("0"), .text("1")]) == .integer, "0/1 is a number, not a boolean")
    }

    @Test("type names per engine")
    func names() {
        #expect(ImportTypeMapper.sqlType(.integer, engine: .postgres) == "integer")
        #expect(ImportTypeMapper.sqlType(.integer, engine: .sqlite) == "INTEGER")
        #expect(ImportTypeMapper.sqlType(.boolean, engine: .mysql) == "tinyint(1)")
        #expect(ImportTypeMapper.sqlType(.json, engine: .postgres) == "jsonb")
        #expect(ImportTypeMapper.sqlType(.json, engine: .mssql) == "nvarchar(max)")
        #expect(ImportTypeMapper.sqlType(.text(maxLength: 10), engine: .mysql) == "VARCHAR(255)")
        #expect(ImportTypeMapper.sqlType(.text(maxLength: 5000), engine: .mysql) == "TEXT")
        #expect(ImportTypeMapper.sqlType(.text(maxLength: 50), engine: .mssql) == "nvarchar(255)")
        #expect(ImportTypeMapper.sqlType(.timestamp, engine: .sqlite) == "TEXT")
    }

    @Test("column names are cleaned and made unique")
    func columnNames() {
        #expect(NewTableSpec.columnNames(from: ["First Name", "first_name", "", "2nd", "Ünï-code!"])
            == ["first_name", "first_name_2", "column3", "c_2nd", "ünï_code"])
    }

    private func column(_ type: String, nullable: Bool = true, max: Int64? = nil) -> ImportTarget {
        ImportTarget(column: ColumnInfo(name: "c", dataType: type, nullable: nullable, isPrimaryKey: false, maxLength: max))
    }

    @Test("conversion to existing column types")
    func conversion() {
        func ok(_ v: RowValue, _ type: String) -> RowValue? {
            if case .success(let r) = ImportValueConverter.convert(v, to: column(type)) { return r }
            return nil
        }
        #expect(ok(.text(" 42 "), "integer") == .integer(42))
        #expect(ok(.text("4.0"), "bigint") == .integer(4))
        #expect(ok(.text("4.5"), "integer") == nil)
        #expect(ok(.text("abc"), "int") == nil)
        #expect(ok(.text("1.25"), "numeric") == .text("1.25"))
        #expect(ok(.text("007.50"), "numeric") == .text("007.50"))
        #expect(ok(.text("nan"), "double precision") == nil)
        #expect(ok(.text("0x10"), "double precision") == nil)
        #expect(ok(.text("2.5"), "double precision") == .float(2.5))
        #expect(ok(.text("yes"), "boolean") == .bool(true))
        #expect(ok(.text("0"), "tinyint") == .integer(0))
        #expect(ok(.text("maybe"), "boolean") == nil)
        #expect(ok(.text("2024-02-30"), "date") == .text("2024-02-30"), "day range only; the server judges the calendar")
        #expect(ok(.text("24/01/2024"), "date") == nil)
        #expect(ok(.text("2024-01-02 03:04:05"), "timestamp without time zone") == .text("2024-01-02 03:04:05"))
        #expect(ok(.text("nope"), "datetime") == nil)
        #expect(ok(.text("12:30"), "time") == .text("12:30"))
        #expect(ok(.text("{\"a\":1}"), "jsonb") == .text("{\"a\":1}"))
        #expect(ok(.text("{a:1}"), "json") == nil)
        #expect(ok(.text("123e4567-e89b-12d3-a456-426614174000"), "uuid") != nil)
        #expect(ok(.text("xyz"), "uuid") == nil)
        #expect(ok(.text("0xDEADBEEF"), "bytea") == .binary(Data([0xDE, 0xAD, 0xBE, 0xEF])))
        #expect(ok(.text("zz"), "blob") == nil)
        #expect(ok(.integer(5), "text") == .text("5"))
        #expect(ok(.bool(true), "integer") == .integer(1))
        #expect(ok(.integer(1), "boolean") == .bool(true))
        #expect(ok(.integer(7), "boolean") == nil)
        #expect(ok(.json(.array([.integer(1)])), "text") == .text("[1]"))
    }

    @Test("length, NULL, and enum checks")
    func constraints() {
        let short = column("varchar(3)", max: 3)
        #expect(ImportValueConverter.convert(.text("abcd"), to: short) == .failure(ImportCellError(column: "c", message: "4 characters, but the column holds at most 3")))
        #expect(ImportValueConverter.convert(.text("abc"), to: short) == .success(.text("abc")))
        let required = column("text", nullable: false)
        if case .failure = ImportValueConverter.convert(.null, to: required) {} else { Issue.record("NULL should be refused") }
        let key = ImportTarget(column: ColumnInfo(name: "id", dataType: "integer", nullable: false, isPrimaryKey: true))
        #expect(ImportValueConverter.convert(.null, to: key) == .success(.null))
        let kind = ImportTarget(column: ColumnInfo(name: "k", dataType: "enum", nullable: true, isPrimaryKey: false, enumValues: ["a", "b"]))
        if case .failure = ImportValueConverter.convert(.text("c"), to: kind) {} else { Issue.record("enum value should be refused") }
    }

    @Test("MySQL tinyint(1) is a boolean, other tinyints are integers")
    func mysqlBool() {
        #expect(ColumnCategory.classify(ColumnInfo(name: "a", dataType: "tinyint", nullable: true, isPrimaryKey: false, fullType: "tinyint(1)")) == .boolean)
        #expect(ColumnCategory.classify(ColumnInfo(name: "a", dataType: "tinyint", nullable: true, isPrimaryKey: false, fullType: "tinyint(4)")) == .integer)
        #expect(ColumnCategory.classify("int unsigned") == .integer)
        #expect(ColumnCategory.classify("character varying") == .text)
        #expect(ColumnCategory.classify("timestamp with time zone") == .timestamp)
    }
}

@Suite("Mapping and statements")
struct ImportStatementTests {
    @Test("auto-match: exact, then ignoring punctuation; each table column once")
    func autoMatch() {
        let m = ImportMapping.auto(
            source: ["NAME", "extra", "Id", "id", "First Name"], table: ["id", "name", "first_name", "created"])
        #expect(m.targets == ["name", nil, "id", nil, "first_name"])
        #expect(m.pairs.map(\.source) == [0, 2, 4])
        #expect(m.problem == nil)
        #expect(ImportMapping.auto(source: ["x"], table: ["id"]).problem != nil)
        #expect(ImportMapping(targets: ["a", "a"]).problem != nil)
    }

    private func builder(_ engine: DbEngine, mode: ImportConflictMode = .insert, keys: [String] = []) -> ImportStatementBuilder {
        ImportStatementBuilder(engine: engine, schema: nil, table: "t", columns: ["id", "name"], mode: mode, keyColumns: keys)
    }

    private let rows: [[RowValue]] = [[.integer(1), .text("a")], [.integer(2), .null]]

    @Test("plain inserts bind every value, per engine placeholder")
    func inserts() {
        let pg = ImportStatementBuilder(engine: .postgres, schema: "public", table: "t", columns: ["id", "name"])
            .statement(rows: rows)
        #expect(pg.sql == "INSERT INTO \"public\".\"t\" (\"id\", \"name\") VALUES\n($1, $2),\n($3, $4)")
        #expect(pg.binds == [.integer(1), .text("a"), .integer(2), .null])
        #expect(builder(.sqlite).statement(rows: rows).sql.contains("VALUES\n(?, ?),\n(?, ?)"))
        #expect(builder(.mssql).statement(rows: rows).sql.contains("(@p1, @p2),\n(@p3, @p4)"))
        #expect(builder(.mysql).statement(rows: rows).sql.hasPrefix("INSERT INTO `t` (`id`, `name`)"))
    }

    @Test("skip-duplicates per engine")
    func ignore() {
        #expect(builder(.postgres, mode: .ignoreDuplicates).statement(rows: rows).sql.hasSuffix("ON CONFLICT DO NOTHING"))
        #expect(builder(.postgres, mode: .ignoreDuplicates, keys: ["id"]).statement(rows: rows).sql.hasSuffix("ON CONFLICT (\"id\") DO NOTHING"))
        #expect(builder(.mysql, mode: .ignoreDuplicates).statement(rows: rows).sql.hasPrefix("INSERT IGNORE INTO"))
        #expect(builder(.sqlite, mode: .ignoreDuplicates).statement(rows: rows).sql.hasPrefix("INSERT OR IGNORE INTO"))
        #expect(builder(.mssql, mode: .ignoreDuplicates).problem != nil)
    }

    @Test("upsert per engine, and key validation")
    func upsert() {
        #expect(builder(.postgres, mode: .upsert, keys: ["id"]).statement(rows: rows).sql
            .hasSuffix("ON CONFLICT (\"id\") DO UPDATE SET \"name\" = EXCLUDED.\"name\""))
        #expect(builder(.sqlite, mode: .upsert, keys: ["id"]).statement(rows: rows).sql
            .hasSuffix("ON CONFLICT (\"id\") DO UPDATE SET \"name\" = EXCLUDED.\"name\""))
        #expect(builder(.mysql, mode: .upsert, keys: ["id"]).statement(rows: rows).sql
            .hasSuffix("ON DUPLICATE KEY UPDATE `name` = VALUES(`name`)"))
        #expect(builder(.postgres, mode: .upsert).problem != nil)
        #expect(builder(.postgres, mode: .upsert, keys: ["nope"]).problem != nil)
        #expect(builder(.postgres, mode: .upsert, keys: ["id"]).problem == nil)
        #expect(builder(.mssql, mode: .upsert, keys: ["id"]).problem != nil)
        let onlyKey = ImportStatementBuilder(engine: .mysql, schema: nil, table: "t", columns: ["id"], mode: .upsert, keyColumns: ["id"])
        #expect(onlyKey.statement(rows: [[.integer(1)]]).sql.hasSuffix("ON DUPLICATE KEY UPDATE `id` = `id`"))
    }

    @Test("statements are sized so none binds more than the engine allows")
    func sizing() {
        let wide = ImportStatementBuilder(engine: .sqlite, schema: nil, table: "t", columns: (0..<50).map { "c\($0)" })
        #expect(wide.rowsPerStatement(requested: 500) == 19)
        #expect(builder(.postgres).rowsPerStatement(requested: 500) == 500)
        #expect(builder(.mssql).rowsPerStatement(requested: 5000) == 1000)
        #expect(builder(.postgres).rowsPerStatement(requested: 0) == 1)
    }

    @Test("CREATE TABLE from a spec")
    func createTable() {
        var columns = NewTableSpec.inferColumns(
            headers: ["Id", "Full Name", "Joined"],
            rows: [[.text("1"), .text("Ann"), .text("2024-01-01")], [.text("2"), .text("Bo"), .null]], engine: .postgres)
        columns[0].isPrimaryKey = true
        let spec = NewTableSpec(schema: "public", name: "people", columns: columns)
        #expect(spec.problem == nil)
        #expect(ImportCreateTable.sql(engine: .postgres, spec: spec) == """
            CREATE TABLE "public"."people" (
              "id" integer NOT NULL,
              "full_name" varchar(255),
              "joined" date,
              PRIMARY KEY ("id")
            )
            """)
        var bad = spec
        bad.columns[1].name = "id"
        #expect(bad.problem != nil)
        bad = spec
        bad.name = " "
        #expect(bad.problem != nil)
        // The inferred category governs checks until another type is picked.
        var bool = NewTableColumn(sourceIndex: 0, name: "b", inferred: .boolean, engine: .sqlite)
        #expect(bool.sqlType == "INTEGER" && bool.target.category == .boolean)
        bool.sqlType = "TEXT"
        #expect(bool.target.category == .text)
    }

    @Test("a converter checks rows against the targets and lists every bad cell")
    func converter() {
        let targets = [
            ImportTarget(name: "id", typeName: "integer", category: .integer),
            ImportTarget(name: "d", typeName: "date", category: .date),
        ]
        let converter = ImportRowConverter(sourceIndexes: [1, 0], targets: targets)
        guard case .converted(let cells) = converter.convert([.text("2024-01-01"), .text("7")]) else {
            Issue.record("expected conversion")
            return
        }
        #expect(cells == [.integer(7), .text("2024-01-01")])
        let issues = converter.issues(in: [[.text("x"), .text("y")], [.text("2024-01-01"), .text("1")]], firstRow: 10)
        #expect(issues.map(\.row) == [10, 10])
        #expect(Set(issues.map(\.column)) == ["id", "d"])
    }
}
