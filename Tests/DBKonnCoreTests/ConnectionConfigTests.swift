import Foundation
import Testing

@testable import DBKonnCore

// Ports of the 14 `core/src/connection.rs` tests.
//
// Four Rust tests exercised `connection_url()`, which built a sqlx URL. The NIO
// drivers take structured configuration, so that builder is gone and its
// decision logic lives in `resolvedTLS` / `resolvedClientIdentity`. Those four
// tests assert the same decisions against the new API, and their round trips
// parse the exact URL the Rust builder emitted.

@Suite("ConnectionConfig URL parsing")
struct ConnectionConfigURLTests {
    @Test("parses a Postgres URL with a domain host")  // parses_postgres_url_with_domain_host
    func parsesPostgresURLWithDomainHost() throws {
        let cfg = try ConnectionConfig(
            url: "postgres://alice:s3cret@db.example.com:5432/appdb?sslmode=require")
        #expect(cfg.engine == .postgres)
        #expect(cfg.host == "db.example.com")
        #expect(cfg.port == 5432)
        #expect(cfg.username == "alice")
        #expect(cfg.password == "s3cret")
        #expect(cfg.database == "appdb")
        #expect(cfg.sslMode == .require)
    }

    @Test("parses an IPv4 host with no port")  // parses_postgres_url_with_ipv4_host_and_no_port
    func parsesIPv4HostWithNoPort() throws {
        let cfg = try ConnectionConfig(url: "postgres://alice@10.0.0.5/appdb")
        #expect(cfg.host == "10.0.0.5")
        #expect(cfg.port == nil)
        #expect(cfg.password == nil)
        #expect(cfg.sslMode == .prefer)
    }

    @Test("keeps an IPv6 host bracketed")  // parses_mysql_url_with_ipv6_host
    func parsesIPv6Host() throws {
        let cfg = try ConnectionConfig(url: "mysql://root:pw@[::1]:3306/mydb")
        #expect(cfg.engine == .mysql)
        // Bracketed, as the Rust app stored it, so `host:port` stays
        // unambiguous for any code that concatenates the two.
        #expect(cfg.host == "[::1]")
        #expect(cfg.port == 3306)
    }

    @Test("parses an absolute SQLite path")  // parses_sqlite_absolute_path
    func parsesSQLiteAbsolutePath() throws {
        let cfg = try ConnectionConfig(url: "sqlite:///Users/me/data/app.sqlite")
        #expect(cfg.engine == .sqlite)
        #expect(cfg.filePath == "/Users/me/data/app.sqlite")
        #expect(cfg.host == nil)
    }

    @Test("decodes a SQLite path with escaped spaces")
    func decodesSQLitePath() throws {
        let cfg = try ConnectionConfig(url: "sqlite:///Users/me/My%20Data/app.sqlite")
        #expect(cfg.filePath == "/Users/me/My Data/app.sqlite")
    }

    @Test("parses a SQL Server URL with a non-default port")  // parses_mssql_url_with_explicit_nondefault_port
    func parsesMSSQLURL() throws {
        let cfg = try ConnectionConfig(url: "mssql://sa:Passw0rd!@host:14330/db")
        #expect(cfg.engine == .mssql)
        #expect(cfg.host == "host")
        #expect(cfg.port == 14330)
        #expect(cfg.password == "Passw0rd!")
    }

    @Test("decodes percent-encoded credentials")  // decodes_percent_encoded_credentials
    func decodesPercentEncodedCredentials() throws {
        let cfg = try ConnectionConfig(url: "postgres://us%40er:p%40ss@host/db")
        #expect(cfg.username == "us@er")
        #expect(cfg.password == "p@ss")
    }

    @Test("rejects an unsupported scheme")  // rejects_unsupported_scheme
    func rejectsUnsupportedScheme() {
        #expect {
            try ConnectionConfig(url: "oracle://host/db")
        } throws: { error in
            guard case DBKonnError.parse = error else { return false }
            return true
        }
    }

    @Test("parses verify-full with a CA path")  // parses_verify_full_and_ca_path
    func parsesVerifyFullAndCAPath() throws {
        let cfg = try ConnectionConfig(
            url: "postgres://u:p@h:5432/db?sslmode=verify-full&sslrootcert=/etc/pg/ca.pem")
        #expect(cfg.sslMode == .require)
        let tls = try #require(cfg.tls)
        #expect(tls.verifyHostname)
        #expect(tls.caCertPath == "/etc/pg/ca.pem")
    }

    @Test("verify-ca keeps hostname verification off")  // verify_ca_keeps_hostname_verification_off
    func verifyCAKeepsHostnameVerificationOff() throws {
        let cfg = try ConnectionConfig(url: "postgres://u:p@h:5432/db?sslmode=verify-ca")
        #expect(cfg.sslMode == .require)
        #expect(try #require(cfg.tls).verifyHostname == false)
    }

    @Test("rejects garbage input")  // rejects_garbage_input
    func rejectsGarbageInput() {
        #expect(throws: DBKonnError.self) { try ConnectionConfig(url: "not a url") }
        #expect(throws: DBKonnError.self) { try ConnectionConfig(url: "") }
    }
}

@Suite("ConnectionConfig TLS resolution")
struct ConnectionConfigTLSTests {
    private func config(
        _ engine: DbEngine, _ sslMode: SslMode, _ tls: TlsConfig?
    ) -> ConnectionConfig {
        ConnectionConfig(
            engine: engine, host: "h", port: engine.defaultPort, username: "u",
            database: "db", sslMode: sslMode, tls: tls
        )
    }

    @Test("require with every extra resolves to verify-full")  // url_re_encodes_tls_options
    func requireWithEverythingIsVerifyFull() throws {
        let tls = TlsConfig(
            caCertPath: "/etc/pg/ca.pem", clientCertPath: "/etc/pg/cli.crt",
            clientKeyPath: "/etc/pg/cli.key", verifyHostname: true)
        let cfg = config(.postgres, .require, tls)
        #expect(cfg.resolvedTLS == .verifyFull(caCertPath: "/etc/pg/ca.pem"))
        #expect(
            cfg.resolvedClientIdentity
                == ClientIdentity(certificatePath: "/etc/pg/cli.crt", keyPath: "/etc/pg/cli.key"))

        // Round trip: the URL the Rust `connection_url()` emitted for this
        // config parses back to the same TLS options.
        let parsed = try ConnectionConfig(
            url: "postgres://u:p@h:5432/db?sslmode=verify-full"
                + "&sslrootcert=%2Fetc%2Fpg%2Fca%2Epem"
                + "&sslcert=%2Fetc%2Fpg%2Fcli%2Ecrt&sslkey=%2Fetc%2Fpg%2Fcli%2Ekey")
        #expect(parsed.tls == tls)
        #expect(parsed.resolvedTLS == cfg.resolvedTLS)
    }

    @Test("prefer never applies a CA pin")  // prefer_mode_emits_no_verify_url
    func preferIgnoresExtras() {
        let cfg = config(.mysql, .prefer, TlsConfig(caCertPath: "/etc/mysql/ca.pem"))
        // A CA is only honoured when the user asked for an authenticated
        // transport, so `prefer` must not silently upgrade.
        #expect(cfg.resolvedTLS == .prefer)
        #expect(cfg.resolvedTLS.caCertPath == nil)
        #expect(cfg.resolvedClientIdentity == nil)
    }

    @Test("plain require stays unverified")  // plain_require_keeps_legacy_sslmode
    func plainRequireStaysUnverified() {
        // Existing self-signed-certificate servers must keep working.
        let cfg = config(.postgres, .require, nil)
        #expect(cfg.resolvedTLS == .require)
        #expect(!cfg.resolvedTLS.isVerified)
    }

    @Test("require with a CA upgrades to verify-ca")  // require_with_ca_upgrades_to_verify_ca
    func requireWithCAUpgradesToVerifyCA() throws {
        let cfg = config(.mysql, .require, TlsConfig(caCertPath: "/etc/mysql/ca.pem"))
        #expect(cfg.resolvedTLS == .verifyCA(caCertPath: "/etc/mysql/ca.pem"))

        // Round trip: the MySQL `ssl-mode=VERIFY_CA` DSN parses back to a
        // verified require connection with the CA path intact.
        let parsed = try ConnectionConfig(
            url: "mysql://u@h:3306/db?ssl-mode=VERIFY_CA&ssl-ca=%2Fetc%2Fmysql%2Fca%2Epem")
        #expect(parsed.sslMode == .require)
        #expect(parsed.tls?.verifyHostname == false)
        #expect(parsed.tls?.caCertPath == "/etc/mysql/ca.pem")
        #expect(parsed.resolvedTLS == cfg.resolvedTLS)
    }

    @Test("disable resolves to no TLS at all")
    func disableIsUnencrypted() {
        let cfg = config(.postgres, .disable, TlsConfig(caCertPath: "/ca.pem", verifyHostname: true))
        #expect(cfg.resolvedTLS == .disabled)
        #expect(!cfg.resolvedTLS.isEncrypted)
    }
}

// No Rust counterpart: the plan reuses the existing `connections.json`, so the
// on-disk shape the Rust app wrote is a contract.
@Suite("connections.json compatibility")
struct ConnectionsFileCompatibilityTests {
    /// The shape serde wrote: `null` for absent options, snake_case keys,
    /// `tls`/`ssh`/`color` omitted when absent.
    private let rustWritten = """
        [
          {
            "id": "0b6f", "name": "Local PG", "engine": "postgres",
            "host": "localhost", "port": 5432, "username": "postgres",
            "database": "app", "file_path": null, "ssl_mode": "prefer"
          },
          {
            "id": "9c1d", "name": "Prod", "engine": "mysql",
            "host": "db.internal", "port": null, "username": "root",
            "database": null, "file_path": null, "ssl_mode": "require",
            "tls": { "ca_cert_path": "/ca.pem", "verify_hostname": true },
            "ssh": { "host": "bastion", "username": "ops", "key_path": "~/.ssh/id_ed25519" },
            "color": "#e06c75"
          },
          {
            "id": "77aa", "name": "Scratch", "engine": "sqlite",
            "host": null, "port": null, "username": null, "database": null,
            "file_path": "/tmp/s.db", "ssl_mode": "disable"
          }
        ]
        """

    @Test("decodes the file the Rust app wrote")
    func decodesRustFile() throws {
        let configs = try JSONDecoder().decode(
            [ConnectionConfig].self, from: Data(rustWritten.utf8))
        #expect(configs.map(\.engine) == [.postgres, .mysql, .sqlite])
        #expect(configs[0].filePath == nil)
        #expect(configs[1].port == nil)
        #expect(configs[1].tls == TlsConfig(caCertPath: "/ca.pem", verifyHostname: true))
        // `port` was `#[serde(default = "default_ssh_port")]`.
        #expect(configs[1].ssh?.port == 22)
        #expect(configs[1].color == "#e06c75")
        #expect(configs[2].filePath == "/tmp/s.db")
        #expect(configs[2].sslMode == .disable)
    }

    @Test("never writes a password or SSH secret to disk")
    func neverEncodesSecrets() throws {
        var cfg = ConnectionConfig(id: "x", name: "x", engine: .postgres, password: "hunter2")
        cfg.ssh = SshConfig(
            host: "b", username: "u", password: "sshpw", keyPath: "/k", keyPassphrase: "phrase")
        let json = String(decoding: try JSONEncoder().encode(cfg), as: UTF8.self)
        #expect(!json.contains("hunter2"))
        #expect(!json.contains("sshpw"))
        #expect(!json.contains("phrase"))
        #expect(json.contains("\"key_path\""))
    }

    @Test("round-trips through encode and decode")
    func roundTrips() throws {
        let configs = try JSONDecoder().decode(
            [ConnectionConfig].self, from: Data(rustWritten.utf8))
        let again = try JSONDecoder().decode(
            [ConnectionConfig].self, from: JSONEncoder().encode(configs))
        #expect(again == configs)
    }
}
