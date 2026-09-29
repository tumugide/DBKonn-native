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
