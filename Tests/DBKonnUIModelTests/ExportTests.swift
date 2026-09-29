import DBKonnCore
import Foundation
import Testing
import ZIPFoundation

@testable import DBKonnUIModel

private let sample = ExportData(
    columns: ["id", "name", "note"],
    rows: [
        [.integer(1), .text("Ann, \"A\""), .null],
        [.integer(-2), .text("=HYPERLINK(\"x\")"), .text("line1\nline2")],
    ],
    tableName: "people", engine: .postgres)

@Suite("Export formats")
struct ExportTests {
    @Test("CSV quotes separators, quotes, and newlines, and guards text formulas only")
    func csv() throws {
        let text = String(decoding: try Exporter.render(.csv, sample), as: UTF8.self)
        #expect(text == #"""
            id,name,note
            1,"Ann, ""A""",
            -2,"'=HYPERLINK(""x"")","line1
            line2"
            """#)
    }

    @Test("TSV uses tabs; a leading tab in text is guarded")
    func tsv() throws {
        let data = ExportData(columns: ["a"], rows: [[.text("\tx")], [.text("plain")]], tableName: "t", engine: .sqlite)
        #expect(String(decoding: try Exporter.render(.tsv, data), as: UTF8.self) == "a\n\"'\tx\"\nplain")
    }

    @Test("JSON keeps column order, suffixes repeated names, and nests JSON values")
    func json() throws {
        let data = ExportData(
            columns: ["id", "id", "doc", "bin", "ok"],
            rows: [[.integer(1), .integer(2), .json(.object(["b": .integer(1), "a": .null])), .binary(Data([0xAB])), .bool(true)]],
            tableName: "t", engine: .postgres)
        let text = String(decoding: try Exporter.render(.json, data), as: UTF8.self)
        #expect(text == """
            [
              {
                "id": 1,
                "id_2": 2,
                "doc": {"a":null,"b":1},
                "bin": "ab",
                "ok": true
              }
            ]
            """)
        let parsed = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]]
        #expect(parsed?.count == 1)
        #expect(String(decoding: try Exporter.render(.json, ExportData(columns: ["a"], rows: [], tableName: "t", engine: .mysql)), as: UTF8.self) == "[]")
        #expect(Exporter.jsonString("a\"\\\u{01}") == "\"a\\\"\\\\\\u0001\"")
    }

    @Test("Markdown escapes pipes and folds newlines")
    func markdown() throws {
        let text = String(decoding: try Exporter.render(.markdown, sample), as: UTF8.self)
        #expect(text.split(separator: "\n").count == 4)
        #expect(text.contains("| 1 | Ann, \"A\" |  |"))
        #expect(text.contains("line1 line2"))
        #expect(Exporter.markdown(ExportData(columns: ["a|b"], rows: [], tableName: "t", engine: .sqlite)).hasPrefix("| a\\|b |"))
    }

    @Test("HTML escapes markup")
    func html() throws {
        let data = ExportData(columns: ["<b>"], rows: [[.text("a & 'b'")]], tableName: "x<y", engine: .sqlite)
        let text = String(decoding: try Exporter.render(.html, data), as: UTF8.self)
        #expect(text.contains("<title>x&lt;y</title>"))
        #expect(text.contains("<th>&lt;b&gt;</th>"))
        #expect(text.contains("<td>a &amp; &#39;b&#39;</td>"))
    }

    @Test("SQL INSERT literals per engine")
    func sql() throws {
        let row: [RowValue] = [.null, .bool(true), .integer(7), .text("O'Brien\\"), .binary(Data([0xDE, 0xAD]))]
        let columns = ["a", "b", "c", "d", "e"]
        func render(_ engine: DbEngine) -> String {
            Exporter.sqlInserts(ExportData(columns: columns, rows: [row], tableName: "t", engine: engine))
        }
        #expect(render(.postgres) == #"INSERT INTO "t" ("a", "b", "c", "d", "e") VALUES (NULL, TRUE, 7, 'O''Brien\', decode('dead', 'hex'));"#)
        #expect(render(.mysql) == #"INSERT INTO `t` (`a`, `b`, `c`, `d`, `e`) VALUES (NULL, 1, 7, 'O''Brien\\', X'dead');"#)
        #expect(render(.mssql) == #"INSERT INTO [t] ([a], [b], [c], [d], [e]) VALUES (NULL, 1, 7, 'O''Brien\', 0xdead);"#)
    }

    @Test("XLSX is a valid package with typed cells and a frozen header")
    func xlsx() throws {
        let data = ExportData(
            columns: ["id", "big", "ok", "name"],
            rows: [[.integer(1), .integer(Int64.max), .bool(false), .text("  a<b\u{01}  ")], [.null, .float(2.5), .null, .text("")]],
            tableName: "a/b:c", engine: .postgres)
        let bytes = try Exporter.render(.xlsx, data)
        let archive = try Archive(data: bytes, accessMode: .read)
        func part(_ path: String) throws -> String {
            let entry = try #require(archive[path])
            var out = Data()
            _ = try archive.extract(entry) { out.append($0) }
            return String(decoding: out, as: UTF8.self)
        }
        for path in ["[Content_Types].xml", "_rels/.rels", "xl/workbook.xml", "xl/_rels/workbook.xml.rels", "xl/styles.xml"] {
            #expect(archive[path] != nil, "\(path)")
        }
        let sheet = try part("xl/worksheets/sheet1.xml")
        #expect(sheet.contains(#"<c r="A2"><v>1</v></c>"#))
        #expect(sheet.contains(#"<c r="B2" t="inlineStr"><is><t xml:space="preserve">9223372036854775807</t></is></c>"#))
        #expect(sheet.contains(#"<c r="C2" t="b"><v>0</v></c>"#))
        #expect(sheet.contains(#"<t xml:space="preserve">  a&lt;b  </t>"#))
        #expect(sheet.contains(#"<c r="B3"><v>2.5</v></c>"#))
        #expect(sheet.contains(#"state="frozen""#))
        #expect(try part("xl/workbook.xml").contains(#"name="abc""#))
        // Well-formed XML throughout.
        for path in ["xl/worksheets/sheet1.xml", "xl/workbook.xml", "xl/styles.xml", "[Content_Types].xml"] {
            #expect(XMLParser(data: Data(try part(path).utf8)).parse(), "\(path)")
        }
    }

    @Test("XLSX column names and sheet names")
    func xlsxNames() {
        #expect(XLSXWriter.columnName(0) == "A")
        #expect(XLSXWriter.columnName(25) == "Z")
        #expect(XLSXWriter.columnName(26) == "AA")
        #expect(XLSXWriter.columnName(701) == "ZZ")
        #expect(XLSXWriter.columnName(702) == "AAA")
        #expect(XLSXWriter.safeSheetName("'[]'") == "Sheet1")
        #expect(XLSXWriter.safeSheetName(String(repeating: "x", count: 40)).count == 31)
    }
}
