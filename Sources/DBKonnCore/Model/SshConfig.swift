import Foundation

/// Optional SSH tunnel: when present, the database connection is established
/// through a `localhost:port` forward over this SSH login rather than directly
/// to `host:port`.
///
/// Persisted with snake_case keys to match the existing `connections.json`.
public struct SshConfig: Codable, Sendable, Equatable {
    /// SSH server host (the jump host reachable from this machine).
    public var host: String
    /// SSH server port. Defaults to 22 when absent from the stored JSON.
    public var port: UInt16
    /// Username to log in as on the jump host.
    public var username: String
    /// Password for the SSH login. Absent when authenticating with a key.
    public var password: String?
    /// Path to an SSH private key. When present, key auth is used instead of
    /// the password. The key may be passphrase-protected.
    public var keyPath: String?
    /// Passphrase for ``keyPath``, if the key is encrypted.
    public var keyPassphrase: String?

    public init(
        host: String,
        port: UInt16 = 22,
        username: String,
        password: String? = nil,
        keyPath: String? = nil,
        keyPassphrase: String? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.keyPath = keyPath
        self.keyPassphrase = keyPassphrase
    }

    private enum CodingKeys: String, CodingKey {
        case host, port, username, password
        case keyPath = "key_path"
        case keyPassphrase = "key_passphrase"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = try c.decode(String.self, forKey: .host)
        // Mirrors the Rust `#[serde(default = "default_ssh_port")]`.
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 22
        username = try c.decode(String.self, forKey: .username)
        password = try c.decodeIfPresent(String.self, forKey: .password)
        keyPath = try c.decodeIfPresent(String.self, forKey: .keyPath)
        keyPassphrase = try c.decodeIfPresent(String.self, forKey: .keyPassphrase)
    }

    /// Never write secrets to disk. The SSH password and key passphrase live in
    /// the Keychain under the accounts `<id>:ssh` and `<id>:ssh-key`; the Rust
    /// app stripped them before saving, and this makes that unforgettable.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(host, forKey: .host)
        try c.encode(port, forKey: .port)
        try c.encode(username, forKey: .username)
        try c.encodeIfPresent(keyPath, forKey: .keyPath)
    }
}
