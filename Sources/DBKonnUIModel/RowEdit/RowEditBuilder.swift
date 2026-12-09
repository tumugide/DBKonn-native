import DBKonnCore
import Foundation

/// A value the record editor writes: a bound value, or the engine's "now".
public enum EditValue: Sendable, Equatable {
    case value(RowValue)
    /// The engine's current-timestamp expression, for the editor's NOW button.
    case now

    /// What typed text means for a column: a boolean or number where the
    /// column holds one, otherwise text. An unparseable number stays text, so
    /// the database reports the mistake rather than DBKonn guessing.
    public static func parse(_ text: String, dataType: String) -> EditValue {
        switch ColumnTypeClass(dataType) {
        case .boolean:
            let lower = text.lowercased()
            if ["true", "t", "1", "yes"].contains(lower) { return .value(.bool(true)) }
            if ["false", "f", "0", "no"].contains(lower) { return .value(.bool(false)) }
        case .numeric:
            if let integer = Int64(text) { return .value(.integer(integer)) }
            if let double = Double(text) { return .value(.float(double)) }
        default:
            break
        }
        return .value(.text(text))
    }

    /// Whether writing this would leave `original` as it is.
    public func matches(_ original: RowValue) -> Bool {
        guard case .value(let value) = self else { return false }
        if value.isNull || original.isNull { return value.isNull == original.isNull }
        return value == original || value.displayText == original.displayText
    }

    /// The text a grid cell shows for a staged value.
    public func displayText(_ engine: DbEngine) -> String {
        switch self {
        case .now: EditValue.nowExpression(engine)
        case .value(.null): "NULL"
        case .value(let value): value.displayText
        }
    }

    /// SQL for the current timestamp on each engine.
    public static func nowExpression(_ engine: DbEngine) -> String {
        switch engine {
        case .postgres: "now()"
        case .mysql: "NOW()"
        case .sqlite: "CURRENT_TIMESTAMP"
        case .mssql: "SYSDATETIME()"
        }
    }
}

/// Builds the record editor's `UPDATE` / `INSERT` / `DELETE`.
///
/// Ported from the frontend's `rowEdit.ts`, with every value bound rather
/// than quoted in. The row is identified by its primary-key columns when the
/// table has any, otherwise by every column's original value. An `UPDATE` or
/// `DELETE` that affects zero rows therefore means the row changed or
/// vanished since it was read — the optimistic-concurrency conflict the UI
/// must report.
public enum RowEditBuilder {
    public static func update(
        engine: DbEngine, schema: String?, table: String, columns: [ColumnInfo],
        original: [RowValue], changes: [Int: EditValue], inline: Bool = false
    ) throws -> BoundSQL {
        guard !changes.isEmpty else { throw DBKonnError.query("Nothing to save") }
        var binds = Binder(engine: engine, inline: inline)
        let assignments = changes.keys.sorted().map { index in
            "\(SQLQuoting.quoteIdentifier(engine, columns[index].name)) = \(render(changes[index]!, engine, &binds))"
        }
        let target = targetPrefix(engine, columns: columns, verb: "UPDATE")
        let whereSQL = try identify(engine, columns: columns, original: original, binds: &binds)
        let name = TableQueryBuilder.qualifiedName(engine: engine, schema: schema, table: table)
        return BoundSQL(
            sql: "\(target)\(name) SET \(assignments.joined(separator: ", ")) WHERE \(whereSQL)\(limitSuffix(engine, columns))",
            binds: binds.values)
    }

    public static func delete(
        engine: DbEngine, schema: String?, table: String, columns: [ColumnInfo], original: [RowValue],
        inline: Bool = false
    ) throws -> BoundSQL {
        var binds = Binder(engine: engine, inline: inline)
        let whereSQL = try identify(engine, columns: columns, original: original, binds: &binds)
        let name = TableQueryBuilder.qualifiedName(engine: engine, schema: schema, table: table)
        let verb = targetPrefix(engine, columns: columns, verb: "DELETE")
        return BoundSQL(sql: "\(verb)FROM \(name) WHERE \(whereSQL)\(limitSuffix(engine, columns))", binds: binds.values)
    }

    /// `INSERT` of the given columns; the rest take their defaults.
    public static func insert(
        engine: DbEngine, schema: String?, table: String, columns: [ColumnInfo], values: [Int: EditValue],
        inline: Bool = false
    ) -> BoundSQL {
        let name = TableQueryBuilder.qualifiedName(engine: engine, schema: schema, table: table)
        guard !values.isEmpty else {
            let sql = engine == .mysql ? "INSERT INTO \(name) () VALUES ()" : "INSERT INTO \(name) DEFAULT VALUES"
            return BoundSQL(sql: sql)
        }
        var binds = Binder(engine: engine, inline: inline)
        let indices = values.keys.sorted()
        let names = indices.map { SQLQuoting.quoteIdentifier(engine, columns[$0].name) }
        let rendered = indices.map { render(values[$0]!, engine, &binds) }
        return BoundSQL(
            sql: "INSERT INTO \(name) (\(names.joined(separator: ", "))) VALUES (\(rendered.joined(separator: ", ")))",
            binds: binds.values)
    }

    /// Collects bound values, or writes them in as literals for a preview
    /// the user reads (never for SQL DBKonn runs).
    struct Binder {
        let engine: DbEngine
        let inline: Bool
        var values: [RowValue] = []

        mutating func add(_ value: RowValue) -> String {
            if inline { return Exporter.sqlLiteral(value, engine) }
            values.append(value)
            return TableQueryBuilder.placeholder(engine: engine, index: values.count)
        }
    }

    private static func render(_ value: EditValue, _ engine: DbEngine, _ binds: inout Binder) -> String {
        switch value {
        case .now:
            return EditValue.nowExpression(engine)
        case .value(.null):
            return "NULL"
        case .value(let v):
            return binds.add(v)
        }
    }

    /// `pk1 = ? AND pk2 = ?`, or every comparable column when there is no key.
    private static func identify(
        _ engine: DbEngine, columns: [ColumnInfo], original: [RowValue], binds: inout Binder
    ) throws -> String {
        let keyed = columns.indices.filter { columns[$0].isPrimaryKey }
        // JSON has no equality operator on Postgres (`json = json` fails),
        // so it cannot identify a row; binary and floats are kept, as the
        // original did.
        let indices = keyed.isEmpty
            ? columns.indices.filter { if case .json = original[$0] { false } else { true } }
            : keyed
        guard !indices.isEmpty else {
            throw DBKonnError.query("This row cannot be identified: the table has no comparable columns")
        }
        return indices.map { i in
            let column = SQLQuoting.quoteIdentifier(engine, columns[i].name)
            if original[i].isNull { return "\(column) IS NULL" }
            return "\(column) = \(binds.add(original[i]))"
        }.joined(separator: " AND ")
    }

    /// Without a primary key, duplicate rows are indistinguishable; where the
    /// engine allows it, touch only one of them.
    private static func limitSuffix(_ engine: DbEngine, _ columns: [ColumnInfo]) -> String {
        engine == .mysql && !columns.contains(where: \.isPrimaryKey) ? " LIMIT 1" : ""
    }

    private static func targetPrefix(_ engine: DbEngine, columns: [ColumnInfo], verb: String) -> String {
        if engine == .mssql && !columns.contains(where: \.isPrimaryKey) { return "\(verb) TOP (1) " }
        return verb == "UPDATE" ? "UPDATE " : "DELETE "
    }
}
