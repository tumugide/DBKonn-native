import Foundation

/// The database engines DBKonn speaks to.
///
/// `RawValue` strings are part of the on-disk contract: they match the Rust
/// `#[serde(rename_all = "lowercase")]` values byte-for-byte so an existing
/// `connections.json` deserializes without migration.
public enum DbEngine: String, Codable, Sendable, CaseIterable {
    case postgres
    case mysql
    case sqlite
    case mssql

    /// The Rust `Display` impl — the identifier used in generated SQL and logs.
    public var displayName: String { rawValue }

    /// Human-facing label for the UI. Not persisted.
    public var uiName: String {
        switch self {
        case .postgres: "PostgreSQL"
        case .mysql: "MySQL"
        case .sqlite: "SQLite"
        case .mssql: "SQL Server"
        }
    }

    /// Whether this engine exposes named schemas (MySQL and SQLite fold the
    /// schema into the database name).
    public var supportsSchemas: Bool {
        switch self {
        case .postgres, .mssql: true
        case .mysql, .sqlite: false
        }
    }

    /// Default port, or `nil` for file-backed engines.
    public var defaultPort: UInt16? {
        switch self {
        case .postgres: 5432
        case .mysql: 3306
        case .mssql: 1433
        case .sqlite: nil
        }
    }

    /// Whether this engine has a separate "create database" concept reachable
    /// from the UI. SQLite creates databases by creating files.
    public var supportsCreateDatabase: Bool { self != .sqlite }
}
