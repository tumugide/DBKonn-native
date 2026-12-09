import Foundation

/// Errors surfaced by the database engine.
///
/// Ported from the Rust `CoreError`. The two driver-specific cases
/// (`Sqlx`, `Tiberius`) are gone because the drivers are now NIO-based and
/// their errors are normalised at the driver boundary instead.
public enum DBKonnError: Error, Sendable, Equatable {
    case connection(String)
    case query(String)
    case unsupported(String)
    case parse(message: String, position: Int?)
    case driver(String)
    case tls(String)
    case ssh(String)
    case storage(String)
    case encoding(String)
}

extension DBKonnError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .connection(let m): "Connection error: \(m)"
        case .query(let m): "Query error: \(m)"
        case .unsupported(let m): "Unsupported operation: \(m)"
        case .parse(let message, _): "Parse error: \(message)"
        case .driver(let m): "Driver error: \(m)"
        case .tls(let m): "TLS error: \(m)"
        case .ssh(let m): "SSH error: \(m)"
        case .storage(let m): "Storage error: \(m)"
        case .encoding(let m): "Encoding error: \(m)"
        }
    }
}

// MARK: - Connection loss

extension DBKonnError {
    /// How every network driver words a session that died under it. The
    /// reconnecting wrapper recognises losses by this prefix.
    public static let connectionLostPrefix = "The connection to the server was lost"

    public static func connectionLost(_ detail: String? = nil) -> DBKonnError {
        .connection(connectionLostPrefix + (detail.map { ": \($0)" } ?? ""))
    }

    /// The session was already gone when a statement was about to be sent,
    /// so the statement certainly did not run and is safe to retry.
    public static let connectionLostBeforeSending = DBKonnError.connection(
        connectionLostPrefix + " before the statement was sent")

    /// Whether the session is gone (as opposed to the server rejecting a
    /// statement or a login), so a fresh connection may succeed.
    public var isConnectionLoss: Bool {
        guard case .connection(let message) = self else { return false }
        return message.hasPrefix(Self.connectionLostPrefix) || message.hasSuffix("connection is closed")
    }
}
