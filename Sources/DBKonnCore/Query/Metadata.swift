import Foundation

/// Column metadata for a table or a result set.
public struct ColumnInfo: Sendable, Equatable, Codable {
    public var name: String
    public var dataType: String
    public var nullable: Bool
    public var isPrimaryKey: Bool
    public var defaultValue: String?
    /// Declared maximum length. Meaningful for `varchar(n)`, `char(n)`, and
    /// their equivalents; `nil` otherwise.
    ///
    /// - Note: the Rust driver read this field at the wrong integer width,
    ///   which silently made it `nil` on Postgres and SQL Server. The wire
    ///   decoders are now explicit about the `Int64` conversion.
    public var maxLength: Int64?
    /// Allowed values when the column is an enum type.
    public var enumValues: [String]?
    /// The type with its length, precision and scale, as the server would
    /// write it in DDL. ``dataType`` is the short form the grid shows.
    public var fullType: String?

    public init(
        name: String,
        dataType: String,
        nullable: Bool,
        isPrimaryKey: Bool,
        defaultValue: String? = nil,
        maxLength: Int64? = nil,
        enumValues: [String]? = nil,
        fullType: String? = nil
    ) {
        self.name = name
        self.dataType = dataType
        self.nullable = nullable
        self.isPrimaryKey = isPrimaryKey
        self.defaultValue = defaultValue
        self.maxLength = maxLength
        self.enumValues = enumValues
        self.fullType = fullType
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case dataType = "data_type"
        case nullable
        case isPrimaryKey = "is_primary_key"
        case defaultValue = "default_value"
        case maxLength = "max_length"
        case enumValues = "enum_values"
        case fullType = "full_type"
    }
}

/// Index metadata.
public struct IndexInfo: Sendable, Equatable, Codable {
    public var name: String
    public var columns: [String]
    public var isUnique: Bool
    public var isPrimary: Bool

    public init(name: String, columns: [String], isUnique: Bool, isPrimary: Bool) {
        self.name = name
        self.columns = columns
        self.isUnique = isUnique
        self.isPrimary = isPrimary
    }

    private enum CodingKeys: String, CodingKey {
        case name, columns
        case isUnique = "is_unique"
        case isPrimary = "is_primary"
    }
}

/// A foreign-key constraint in normalised form:
/// `local_table(local_columns) → foreign_table(foreign_columns)`.
///
/// Both directions are returned for a given table — constraints where it is the
/// child and constraints where it is the parent. That is what lets the UI jump
/// to a referenced row (outgoing) and show referencing rows (incoming).
public struct ForeignKeyInfo: Sendable, Equatable, Codable {
    public var name: String
    /// Schema of the local (child) table. Empty for engines without schemas
    /// (MySQL, SQLite) where the database holds the table.
    public var schema: String
    /// Child table that owns the FK columns.
    public var localTable: String
    public var localColumns: [String]
    /// Referenced (parent) table and its schema, which may differ from `schema`
    /// for cross-schema FKs on Postgres / SQL Server.
    public var foreignSchema: String
    public var foreignTable: String
    public var foreignColumns: [String]

    public init(
        name: String,
        schema: String,
        localTable: String,
        localColumns: [String],
        foreignSchema: String,
        foreignTable: String,
        foreignColumns: [String]
    ) {
        self.name = name
        self.schema = schema
        self.localTable = localTable
        self.localColumns = localColumns
        self.foreignSchema = foreignSchema
        self.foreignTable = foreignTable
        self.foreignColumns = foreignColumns
    }

    private enum CodingKeys: String, CodingKey {
        case name, schema
        case localTable = "local_table"
        case localColumns = "local_columns"
        case foreignSchema = "foreign_schema"
        case foreignTable = "foreign_table"
        case foreignColumns = "foreign_columns"
    }
}

/// A table or view.
public struct TableInfo: Sendable, Equatable, Codable {
    public var schema: String
    public var name: String
    /// `"table"`, `"view"`, `"materialized view"`, …
    public var tableType: String
    public var rowCountEstimate: Int64?

    public init(schema: String, name: String, tableType: String, rowCountEstimate: Int64? = nil) {
        self.schema = schema
        self.name = name
        self.tableType = tableType
        self.rowCountEstimate = rowCountEstimate
    }

    private enum CodingKeys: String, CodingKey {
        case schema, name
        case tableType = "table_type"
        case rowCountEstimate = "row_count_estimate"
    }

    /// Whether this object supports `SELECT` browsing in the grid.
    public var isBrowsable: Bool { tableType != "foreign table" }
}

/// A schema (Postgres, SQL Server) or a pseudo-entry for schemaless engines.
public struct SchemaInfo: Sendable, Equatable, Codable {
    public var name: String
    public init(name: String) { self.name = name }
}

/// Column and index metadata for one table, returned together.
public struct TableDetails: Sendable, Equatable {
    public var columns: [ColumnInfo]
    public var indexes: [IndexInfo]

    public init(columns: [ColumnInfo], indexes: [IndexInfo]) {
        self.columns = columns
        self.indexes = indexes
    }
}

/// A user-named saved query (snippet). Named and stored per connection, so the
/// same SQL can exist under different names on different connections.
public struct SavedQuery: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    /// The connection `id` this snippet belongs to.
    public var connId: String
    public var name: String
    public var sql: String
    /// Epoch milliseconds.
    public var createdAt: Int64
    public var updatedAt: Int64

    public init(
        id: String = UUID().uuidString,
        connId: String,
        name: String,
        sql: String,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.connId = connId
        self.name = name
        self.sql = sql
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case connId = "conn_id"
        case name, sql
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}
