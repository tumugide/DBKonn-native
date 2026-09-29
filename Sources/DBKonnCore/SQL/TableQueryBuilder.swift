import Foundation

/// A SQL statement and the values bound into it, in placeholder order.
public struct BoundSQL: Sendable, Equatable {
    public var sql: String
    public var binds: [RowValue]

    public init(sql: String, binds: [RowValue] = []) {
        self.sql = sql
        self.binds = binds
    }
}

/// Builds the grid's browse queries — one page of rows, and the matching
/// count — for every engine.
///
/// The Rust app duplicated this in each driver and rendered the keyset bound
/// into the SQL as a quoted literal. Here it exists once, and the bound is a
/// bind parameter. The only interpolated text is:
///
/// * identifiers, through ``SQLQuoting/quoteIdentifier(_:_:)``;
/// * `LIMIT`/`OFFSET`, which are integers by type;
/// * the filter fragment, which must pass
///   ``SQLValidator/validateWhereClause(_:engine:)`` first.
public enum TableQueryBuilder {
    /// The schema each engine assumes when none is given. MySQL and SQLite
    /// have no default: an unqualified name resolves against the connection's
    /// current database.
    public static func defaultSchema(for engine: DbEngine) -> String? {
        switch engine {
        case .postgres: "public"
        case .mssql: "dbo"
        case .mysql, .sqlite: nil
        }
    }

    /// `"schema"."table"`, applying the engine's default schema.
    public static func qualifiedName(engine: DbEngine, schema: String?, table: String) -> String {
        let quotedTable = SQLQuoting.quoteIdentifier(engine, table)
        let schema = schema.flatMap { $0.isEmpty ? nil : $0 } ?? defaultSchema(for: engine)
        guard let schema else { return quotedTable }
        return "\(SQLQuoting.quoteIdentifier(engine, schema)).\(quotedTable)"
    }

    /// The placeholder for the `index`th (1-based) bound value.
    public static func placeholder(engine: DbEngine, index: Int) -> String {
        switch engine {
        case .postgres: "$\(index)"
        case .mssql: "@p\(index)"
        case .mysql, .sqlite: "?"
        }
    }

    /// `SELECT * … [WHERE …] [ORDER BY …] <limit/offset>`.
    ///
    /// With a keyset, the page continues after the keyset bound and is ordered
    /// by the keyset column alone. Otherwise it is ordered by `page.orderBy`,
    /// if any.
    public static func selectPage(
        engine: DbEngine, schema: String?, table: String, page: PageRequest, filter: RowFilter?
    ) throws -> BoundSQL {
        let (whereSQL, filterBinds) = try whereClause(engine: engine, filter: filter)
        var conditions = whereSQL.map { [$0] } ?? []
        var binds = filterBinds
        var order: String?

        if let keyset = page.keyset {
            let column = SQLQuoting.quoteIdentifier(engine, keyset.column)
            binds.append(keyset.value)
            let bound = placeholder(engine: engine, index: binds.count)
            // Parenthesise the filter so its OR cannot swallow the bound.
            conditions = conditions.map { "(\($0))" }
            conditions.append("\(column) \(keyset.comparisonOperator) \(bound)")
            order = "\(column) \(keyset.ascending ? "ASC" : "DESC")"
        } else if let orderBy = page.orderBy {
            order = "\(SQLQuoting.quoteIdentifier(engine, orderBy)) \(page.orderDesc ? "DESC" : "ASC")"
        }

        var sql = "SELECT * FROM \(qualifiedName(engine: engine, schema: schema, table: table))"
        if !conditions.isEmpty { sql += " WHERE " + conditions.joined(separator: " AND ") }

        switch engine {
        case .mssql:
            // OFFSET/FETCH requires an ORDER BY; `(SELECT NULL)` imposes none.
            sql += " ORDER BY \(order ?? "(SELECT NULL)")"
            sql += " OFFSET \(page.offset) ROWS FETCH NEXT \(page.limit) ROWS ONLY"
        case .postgres, .mysql, .sqlite:
            if let order { sql += " ORDER BY \(order)" }
            sql += " LIMIT \(page.limit) OFFSET \(page.offset)"
        }
        return BoundSQL(sql: sql, binds: binds)
    }

    /// `SELECT COUNT(*) … [WHERE …]`.
    public static func count(
        engine: DbEngine, schema: String?, table: String, filter: RowFilter?
    ) throws -> BoundSQL {
        let (whereSQL, binds) = try whereClause(engine: engine, filter: filter)
        var sql = "SELECT COUNT(*) FROM \(qualifiedName(engine: engine, schema: schema, table: table))"
        if let whereSQL { sql += " WHERE \(whereSQL)" }
        return BoundSQL(sql: sql, binds: binds)
    }

    private static func whereClause(
        engine: DbEngine, filter: RowFilter?
    ) throws -> (String?, [RowValue]) {
        guard let filter, !filter.isEmpty else { return (nil, []) }
        try SQLValidator.requireValidWhereClause(filter.clause, engine: engine)
        return (filter.clause.trimmingCharacters(in: .whitespacesAndNewlines), filter.binds)
    }
}
