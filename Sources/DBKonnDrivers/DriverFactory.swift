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
    public static func connect(
        _ config: ConnectionConfig, hostKeyApprover: HostKeyApprover? = nil
    ) async throws -> any DatabaseConnection {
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
