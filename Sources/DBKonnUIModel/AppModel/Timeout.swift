import DBKonnCore
import Foundation

/// Browse and metadata calls get a ceiling. A call that never returns would
/// otherwise leave the grid's loading overlay up forever — the Rust app's
/// `withTimeout(60s)` in `ipc.ts`, kept verbatim.
public let browseTimeout: Duration = .seconds(60)

public func withTimeout<T: Sendable>(
    _ label: String, limit: Duration = browseTimeout, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: limit)
            throw DBKonnError.connection("Timed out after \(limit.components.seconds)s: \(label)")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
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
