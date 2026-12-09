import DBKonnCore
import Foundation

/// Browse and metadata calls get a ceiling. A call that never returns would
/// otherwise leave the grid's loading overlay up forever — the Rust app's
/// `withTimeout(60s)` in `ipc.ts`, kept verbatim.
public let browseTimeout: Duration = .seconds(60)

public func withTimeout<T: Sendable>(
    _ label: String, limit: Duration = browseTimeout, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await Deadline.run(
        limit, onTimeout: DBKonnError.connection("Timed out after \(limit.components.seconds)s: \(label)"), body)
}

extension Error {
    /// The text to show a person.
    public var userMessage: String {
        if let error = self as? DBKonnError {
            switch error {
            case .connection(let m), .query(let m), .unsupported(let m), .driver(let m), .tls(let m),
                 .ssh(let m), .storage(let m), .encoding(let m):
                return m
            case .parse(let message, _):
                return message
            }
        }
        if self is CancellationError { return "Cancelled" }
        return localizedDescription
    }
}
