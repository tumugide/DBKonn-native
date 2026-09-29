import Foundation

/// The set of open connections, keyed by connection id.
///
/// Replaces the Rust `Arc<RwLock<HashMap<String, Arc<dyn DbConnection>>>>`.
/// The Rust handlers had to "clone the driver out under a brief read lock, then
/// drop the lock before the round-trip" so one slow query could not serialize
/// every other connection behind it. Here that is structural: callers take a
/// connection out with ``connection(_:)`` and run their query on *that*
/// connection's actor, so the registry is never held across a database
/// round-trip.
public actor ConnectionRegistry {
    /// Opens a connection for a config whose secrets are already filled in.
    public typealias Connector = @Sendable (ConnectionConfig) async throws -> any DatabaseConnection

    private let connector: Connector
    private var connections: [String: any DatabaseConnection] = [:]

    public init(connector: @escaping Connector) {
        self.connector = connector
    }

    /// Open a connection for `config` and register it under `config.id`.
    ///
    /// Reconnecting an id that is already open replaces it; the old
    /// connection is closed afterwards, off the map, exactly as the Rust
    /// `connect_db` did.
    @discardableResult
    public func connect(_ config: ConnectionConfig) async throws -> any DatabaseConnection {
        // The actor is free while the connect is in flight: other ids keep
        // working, and a slow handshake cannot stall the whole app.
        let connection = try await connector(config)
        let previous = connections.updateValue(connection, forKey: config.id)
        if let previous { await previous.close() }
        return connection
    }

    /// The open connection for `id`.
    public func connection(_ id: String) throws -> any DatabaseConnection {
        guard let connection = connections[id] else {
            throw DBKonnError.connection("Connection not found")
        }
        return connection
    }

    public func isConnected(_ id: String) -> Bool { connections[id] != nil }

    public var connectedIDs: [String] { connections.keys.sorted() }

    /// Remove and close the connection for `id`. A no-op when it is not open.
    public func disconnect(_ id: String) async {
        guard let connection = connections.removeValue(forKey: id) else { return }
        await connection.close()
    }

    /// Close everything, e.g. at app termination.
    public func disconnectAll() async {
        let all = connections.values
        connections.removeAll()
        for connection in all { await connection.close() }
    }
}
