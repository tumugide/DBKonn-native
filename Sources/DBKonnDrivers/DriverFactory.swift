import DBKonnCore

/// Opens the right driver for a connection config. Its ``connector(hostKeyApprover:)``
/// is the ``ConnectionRegistry/Connector`` the app installs.
public enum DriverFactory {
    /// A connector that asks `hostKeyApprover` about SSH host keys it has not
    /// seen. Without an approver, unknown keys are refused.
    public static func connector(hostKeyApprover: HostKeyApprover?) -> ConnectionRegistry.Connector {
        { config in try await connect(config, hostKeyApprover: hostKeyApprover) }
    }

    /// Connect using `config`, whose secrets (password, SSH credentials) are
    /// already filled in from the Keychain.
    ///
    /// Network connections come wrapped in a ``ResilientConnection``, which
    /// reconnects (tunnel included) when the server drops the session.
    public static func connect(
        _ config: ConnectionConfig, hostKeyApprover: HostKeyApprover? = nil
    ) async throws -> any DatabaseConnection {
        let first = try await connectOnce(config, hostKeyApprover: hostKeyApprover)
        guard config.engine != .sqlite else { return first }
        return ResilientConnection(engine: config.engine, connection: first) {
            try await connectOnce(config, hostKeyApprover: hostKeyApprover)
        }
    }

    /// One physical connection, with no reconnect behaviour.
    public static func connectOnce(
        _ config: ConnectionConfig, hostKeyApprover: HostKeyApprover? = nil
    ) async throws -> any DatabaseConnection {
        // SQL Server's `host\INSTANCE` and `host,port` become a plain host
        // and port before anything dials — the tunnel included.
        let config = try await MSSQLAddress.normalize(config, tunneled: config.ssh != nil)
        // With a tunnel configured, the only route is through it: never fall
        // back to dialling the server directly, which would silently bypass
        // the bastion.
        var tunnel: SSHTunnel?
        if let ssh = config.ssh, config.engine != .sqlite {
            tunnel = try await SSHTunnel.open(
                ssh, targetHost: Endpoint.unbracketed(config.resolvedHost),
                targetPort: Int(config.resolvedPort), approver: hostKeyApprover)
        }
        do {
            switch config.engine {
            case .postgres: return try await PostgresDriver(config: config, tunnel: tunnel)
            case .mysql: return try await MySQLDriver(config: config, tunnel: tunnel)
            case .mssql: return try await MSSQLDriver(config: config, tunnel: tunnel)
            case .sqlite: return try SQLiteDriver(config: config)
            }
        } catch {
            await tunnel?.close()
            throw error
        }
    }
}
