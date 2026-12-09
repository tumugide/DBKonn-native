import Foundation

/// A saved connection's non-secret configuration.
///
/// Decoded from the existing `connections.json`, so every key is the exact
/// snake_case name the Rust app wrote. Secrets are *not* here: passwords live
/// in the Keychain under service `"DBKonn"` and are injected into ``password``
/// transiently at connect time.
public struct ConnectionConfig: Codable, Sendable, Equatable, Identifiable {
    /// Unique identifier for saved connections. Also the Keychain account name.
    public var id: String
    /// Human-readable name.
    public var name: String
    public var engine: DbEngine
    public var host: String?
    public var port: UInt16?
    public var username: String?
    /// Transient in memory only; never written back to `connections.json`.
    public var password: String?
    public var database: String?
    /// Filesystem path for SQLite file databases.
    public var filePath: String?
    public var sslMode: SslMode
    public var tls: TlsConfig?
    public var ssh: SshConfig?
    /// User-assigned colour tag (hex, e.g. `#e06c75`) for telling connections
    /// apart at a glance.
    public var color: String?
    /// Production-style safety: ask before anything changes data or schema,
    /// and say so in the window.
    public var confirmWrites: Bool
    /// Optional sidebar folder. `nil` means ungrouped.
    public var group: String?

    public init(
        id: String = "",
        name: String = "",
        engine: DbEngine,
        host: String? = nil,
        port: UInt16? = nil,
        username: String? = nil,
        password: String? = nil,
        database: String? = nil,
        filePath: String? = nil,
        sslMode: SslMode = .prefer,
        tls: TlsConfig? = nil,
        ssh: SshConfig? = nil,
        color: String? = nil,
        confirmWrites: Bool = false,
        group: String? = nil
    ) {
        self.id = id
        self.name = name
        self.engine = engine
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.database = database
        self.filePath = filePath
        self.sslMode = sslMode
        self.tls = tls
        self.ssh = ssh
        self.color = color
        self.confirmWrites = confirmWrites
        self.group = group
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, engine, host, port, username, password, database
        case filePath = "file_path"
        case sslMode = "ssl_mode"
        case tls, ssh, color
        case confirmWrites = "confirm_writes"
        case group
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        engine = try c.decode(DbEngine.self, forKey: .engine)
        host = try c.decodeIfPresent(String.self, forKey: .host)
        port = try c.decodeIfPresent(UInt16.self, forKey: .port)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        password = try c.decodeIfPresent(String.self, forKey: .password)
        database = try c.decodeIfPresent(String.self, forKey: .database)
        filePath = try c.decodeIfPresent(String.self, forKey: .filePath)
        // Tolerant of hand-edited files, though the app always writes it.
        sslMode = try c.decodeIfPresent(SslMode.self, forKey: .sslMode) ?? .prefer
        tls = try c.decodeIfPresent(TlsConfig.self, forKey: .tls)
        ssh = try c.decodeIfPresent(SshConfig.self, forKey: .ssh)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        confirmWrites = try c.decodeIfPresent(Bool.self, forKey: .confirmWrites) ?? false
        group = try c.decodeIfPresent(String.self, forKey: .group)
    }

    /// Never write the password back to disk. The Keychain owns it.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(engine, forKey: .engine)
        try c.encodeIfPresent(host, forKey: .host)
        try c.encodeIfPresent(port, forKey: .port)
        try c.encodeIfPresent(username, forKey: .username)
        try c.encodeIfPresent(database, forKey: .database)
        try c.encodeIfPresent(filePath, forKey: .filePath)
        try c.encode(sslMode, forKey: .sslMode)
        try c.encodeIfPresent(tls, forKey: .tls)
        try c.encodeIfPresent(ssh, forKey: .ssh)
        try c.encodeIfPresent(color, forKey: .color)
        if confirmWrites { try c.encode(true, forKey: .confirmWrites) }
        if let group, !group.isEmpty { try c.encode(group, forKey: .group) }
    }
}

// MARK: - Resolved connection parameters

extension ConnectionConfig {
    /// Host to dial, with the engine default applied.
    public var resolvedHost: String { host ?? "localhost" }

    /// Port to dial, with the engine default applied.
    public var resolvedPort: UInt16 { port ?? engine.defaultPort ?? 0 }

    /// The SQLite file path, or `:memory:`.
    public var resolvedSQLitePath: String { filePath ?? ":memory:" }

    /// A one-line human description, used in the connection rail and window
    /// titles. Replaces the Rust `connection_url()` for display purposes.
    public var displayDescription: String {
        switch engine {
        case .sqlite:
            let path = resolvedSQLitePath
            return path == ":memory:" ? "SQLite (in-memory)" : path
        case .postgres, .mysql, .mssql:
            let db = database.map { "/\($0)" } ?? ""
            return "\(resolvedHost):\(resolvedPort)\(db)"
        }
    }
}

// MARK: - DSN parsing

extension ConnectionConfig {
    /// Parse a pasted connection URL / DSN (for example
    /// `postgres://user:pass@host:5432/db`).
    ///
    /// `id` and `name` are left blank — callers fill those in from the
    /// connection being edited, not from the URL.
    ///
    /// - Note: The Rust app also had a `connection_url()` that *built* such a
    ///   URL, solely to hand to sqlx. The NIO drivers take structured
    ///   configuration, so URL construction is gone; see ``resolvedTLS`` and
    ///   ``displayDescription`` for what replaced it.
    public init(url dsn: String) throws {
        let trimmed = dsn.trimmingCharacters(in: .whitespacesAndNewlines)
        // Foundation happily percent-encodes arbitrary text into a relative
        // URL, so "not a url" parses. Requiring a scheme and an authority
        // marker restores the Rust `url::Url::parse` behaviour of rejecting it.
        guard let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty,
              trimmed.range(of: "://") != nil
        else {
            throw DBKonnError.parse(
                message: "Invalid connection URL: expected scheme://…, e.g. postgres://user@host/db",
                position: nil
            )
        }

        let engine: DbEngine
        switch scheme.lowercased() {
        case "postgres", "postgresql": engine = .postgres
        case "mysql": engine = .mysql
        case "sqlite": engine = .sqlite
        case "mssql", "sqlserver": engine = .mssql
        case let other:
            throw DBKonnError.parse(
                message: """
                    Unsupported connection URL scheme '\(other)': expected \
                    postgres(ql)://, mysql://, sqlite://, or mssql:// / sqlserver://
                    """,
                position: nil
            )
        }

        func decoded(_ s: String?) -> String? { s?.removingPercentEncoding }

        let rawUser = url.user(percentEncoded: true)
        let username = (rawUser?.isEmpty == false) ? decoded(rawUser) : nil
        let password = decoded(url.password(percentEncoded: true))

        var host: String?
        var port: UInt16?
        var database: String?
        var filePath: String?

        if engine == .sqlite {
            // Everything after the scheme is a filesystem path, not a network
            // authority. Foundation may split a relative-looking path across
            // both host ("sqlite://relative.db") and path
            // ("sqlite:///abs/path.db" -> host nil + path "/abs/path.db") —
            // reconstruct the original in both cases.
            var path = url.path(percentEncoded: true)
            if let h = url.host(percentEncoded: true), !h.isEmpty {
                path = h + path
            }
            // Unlike the Rust app, decode: a path with spaces arrives as `%20`.
            filePath = decoded(path) ?? path
        } else {
            host = url.host(percentEncoded: true).flatMap(Self.normalizeHost)
            port = url.port.flatMap { UInt16(exactly: $0) }
            let p = url.path(percentEncoded: true)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            database = p.isEmpty ? nil : decoded(p)
        }

        // Postgres spells it `sslmode`; MySQL DSNs spell it `ssl-mode`.
        // Normalise `_` to `-` so MySQL's VERIFY_CA / VERIFY_IDENTITY land on
        // the same cases as Postgres'.
        let query = Self.parseQuery(url.query(percentEncoded: true) ?? "")
        var sslMode = SslMode.prefer
        var verifyHostname = false
        var verifiedModeRequested = false
        if let raw = query.first(where: {
            ["sslmode", "ssl", "ssl-mode", "ssl_mode"].contains($0.key.lowercased())
        })?.value {
            switch raw.lowercased().replacingOccurrences(of: "_", with: "-") {
            case "require", "required", "true", "on", "1": sslMode = .require
            case "disable", "disabled", "false", "off", "0": sslMode = .disable
            case "verify-full", "verify-identity":
                sslMode = .require
                verifyHostname = true
                verifiedModeRequested = true
            case "verify-ca":
                sslMode = .require
                verifyHostname = false
                verifiedModeRequested = true
            default: sslMode = .prefer  // includes MySQL's "preferred"
            }
        }

        func param(_ keys: [String]) -> String? {
            for k in keys {
                if let v = query.first(where: { $0.key.lowercased() == k })?.value, !v.isEmpty {
                    return v
                }
            }
            return nil
        }
        let ca = param(["sslrootcert", "ssl-ca"])
        let clientCert = param(["sslcert", "ssl-cert"])
        let clientKey = param(["sslkey", "ssl-key"])

        let tls: TlsConfig? = (
            verifiedModeRequested || ca != nil || clientCert != nil || clientKey != nil
        )
            ? TlsConfig(
                caCertPath: ca,
                clientCertPath: clientCert,
                clientKeyPath: clientKey,
                verifyHostname: verifyHostname
            )
            : nil

        self.init(
            engine: engine,
            host: host,
            port: port,
            username: username,
            password: password,
            database: database,
            filePath: filePath,
            sslMode: sslMode,
            tls: tls
        )
    }

    /// Re-bracket a bare IPv6 literal.
    ///
    /// The Rust app kept the brackets from `url::Url::host_str()` because both
    /// `connection_url()` and tiberius's `get_addr()` concatenated
    /// `"host:port"` naively, which is only unambiguous for IPv6 when
    /// bracketed. NIO's `SocketAddress` parsing is stricter than a naive
    /// concatenation, so normalising here keeps the stored value correct
    /// regardless of which code path reads it.
    static func normalizeHost(_ h: String) -> String? {
        guard !h.isEmpty else { return nil }
        guard h.contains(":"), !(h.hasPrefix("[") && h.hasSuffix("]")) else { return h }
        return "[\(h)]"
    }

    /// Percent-decoding query pairs, preserving order and repeated keys.
    static func parseQuery(_ q: String) -> [(key: String, value: String)] {
        guard !q.isEmpty else { return [] }
        return q.split(separator: "&").compactMap { pair in
            guard let eq = pair.firstIndex(of: "=") else { return nil }
            let k = String(pair[pair.startIndex..<eq])
            let v = String(pair[pair.index(after: eq)...])
            return (
                k.removingPercentEncoding ?? k,
                v.removingPercentEncoding ?? v
            )
        }
    }
}
