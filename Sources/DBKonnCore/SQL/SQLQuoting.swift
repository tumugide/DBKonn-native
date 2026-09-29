import Foundation

/// Dialect-correct SQL quoting.
///
/// DBKonn interpolates identifiers and literals into generated SQL (schema
/// browsing, table paging, sorting, the row editor). Those names originate in
/// user data and can contain the very characters that delimit them. Every such
/// interpolation goes through ``quoteIdentifier(_:_:)`` or
/// ``quoteLiteral(_:_:)`` so a table called `foo"; DROP TABLE bar; --` cannot
/// break out of its quoting.
///
/// - Important: this is *not* a substitute for parameter binding. Metadata
///   queries should bind values wherever the engine allows it; these helpers
///   exist for the places that genuinely cannot bind — DDL identifiers, and the
///   `DEFAULT` clause of `ADD COLUMN`.
public enum SQLQuoting {
    /// Quote an identifier (schema / table / column / index name) for `engine`,
    /// escaping the closing delimiter by doubling it.
    ///
    /// * Postgres / SQLite → `"name"` (`"` doubled)
    /// * MySQL / MariaDB    → `` `name` `` (`` ` `` doubled)
    /// * SQL Server         → `[name]` (`]` doubled)
    public static func quoteIdentifier(_ engine: DbEngine, _ name: String) -> String {
        switch engine {
        case .mysql: "`\(name.replacingOccurrences(of: "`", with: "``"))`"
        case .mssql: "[\(name.replacingOccurrences(of: "]", with: "]]"))]"
        case .postgres, .sqlite: "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
    }

    /// Quote a string value as a SQL literal for `engine`.
    ///
    /// Every dialect doubles `'`. MySQL/MariaDB additionally treat `\` as an
    /// escape character inside string literals unless `NO_BACKSLASH_ESCAPES` is
    /// set (off by default), so a trailing `\` or an embedded `\'` would
    /// otherwise escape the closing quote — the backslash is doubled first for
    /// that engine.
    public static func quoteLiteral(_ engine: DbEngine, _ value: String) -> String {
        switch engine {
        case .mysql:
            let escaped =
                value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "''")
            return "'\(escaped)'"
        case .postgres, .sqlite, .mssql:
            return "'\(value.replacingOccurrences(of: "'", with: "''"))'"
        }
    }

    /// Render a ``RowValue`` as the bound value in a keyset comparison
    /// (`WHERE col > <value>`), i.e. the ordering column's value on the last row
    /// of the previous page. Numerics and booleans map to bare literals;
    /// everything else goes through ``quoteLiteral(_:_:)``. Callers interpolate
    /// the keyset column itself with ``quoteIdentifier(_:_:)`` — the two
    /// together keep the keyset path injection-safe.
    ///
    /// `NULL` deliberately renders as `NULL` (comparisons are then always false,
    /// so a NULL keyset bound simply returns an empty page). The UI only ever
    /// chooses a keyset column with no NULLs — a single-column primary key or
    /// unique index.
    ///
    /// - Note: once every driver adopts parameter binding, callers should bind
    ///   ``RowValue/bindValue`` directly and use this only for engines that
    ///   cannot bind in `LIMIT`/`ORDER BY` position.
    public static func renderKeysetValue(_ engine: DbEngine, _ value: RowValue) -> String {
        switch value {
        case .null: "NULL"
        case .bool(let b): b ? "TRUE" : "FALSE"
        case .integer(let i): String(i)
        case .float(let f): RowValue.formatFloat(f)
        case .text(let s): quoteLiteral(engine, s)
        case .json(let j): quoteLiteral(engine, RowValue.jsonText(j))
        case .binary(let d): "X'\(d.hexString)'"
        }
    }
}
