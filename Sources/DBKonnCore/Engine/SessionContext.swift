import Foundation

/// Where a session resolves unqualified names, and how to put another session
/// there: Postgres' `search_path`, MySQL's and SQL Server's current database.
///
/// It is session state, so a replacement session starts without it. See
/// ``DatabaseConnection/setSessionContext(_:schema:)``.
public struct SessionContext: Sendable, Equatable {
    /// The setting as the server reports it: the `search_path` text, or the
    /// database name.
    public var value: String
    /// The schemas names resolve in, first match first. Empty when the
    /// setting names nothing that exists.
    public var schemas: [String]
    /// The statement that restores the setting on another session.
    public var sql: String
    public var binds: [RowValue]
    /// The setting is wanted but not in effect yet: a session was replaced
    /// and it could not be restored, or a rollback reverted it. It is put
    /// back before the next statement, or that statement fails.
    public var isPending: Bool

    public init(value: String, schemas: [String], sql: String, binds: [RowValue] = [], isPending: Bool = false) {
        self.value = value
        self.schemas = schemas
        self.sql = sql
        self.binds = binds
        self.isPending = isPending
    }
}
