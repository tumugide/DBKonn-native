import Foundation

/// Coarse transport-encryption selector.
///
/// `RawValue` strings match the persisted Rust representation (`prefer`,
/// `require`, `disable`).
public enum SslMode: String, Codable, Sendable, CaseIterable {
    case prefer
    case require
    case disable
}

extension SslMode {
    /// Rust's `#[derive(Default)]` marked `prefer`.
    public static var `default`: SslMode { .prefer }
}

/// Client-side TLS options beyond the basic `SslMode` selector.
///
/// Persisted with snake_case keys to match the existing `connections.json`.
public struct TlsConfig: Codable, Sendable, Equatable {
    /// Path to a PEM CA certificate to trust instead of the OS root store.
    public var caCertPath: String?
    /// Path to a PEM client certificate (paired with ``clientKeyPath``).
    public var clientCertPath: String?
    /// Path to the PEM client private key.
    public var clientKeyPath: String?
    /// Verify the server hostname matches the certificate. When false the CA
    /// chain is still verified, but the hostname is not.
    public var verifyHostname: Bool

    public init(
        caCertPath: String? = nil,
        clientCertPath: String? = nil,
        clientKeyPath: String? = nil,
        verifyHostname: Bool = false
    ) {
        self.caCertPath = caCertPath
        self.clientCertPath = clientCertPath
        self.clientKeyPath = clientKeyPath
        self.verifyHostname = verifyHostname
    }

    private enum CodingKeys: String, CodingKey {
        case caCertPath = "ca_cert_path"
        case clientCertPath = "client_cert_path"
        case clientKeyPath = "client_key_path"
        case verifyHostname = "verify_hostname"
    }

    /// Whether any authenticated-TLS extras are configured. Presence upgrades an
    /// otherwise plain `require` connection to `verify-ca` so the CA pin
    /// actually takes effect.
    public var hasExtras: Bool {
        caCertPath != nil || (clientCertPath != nil && clientKeyPath != nil)
    }
}

/// A client certificate/key pair presented during the TLS handshake.
public struct ClientIdentity: Sendable, Equatable {
    public let certificatePath: String
    public let keyPath: String

    public init(certificatePath: String, keyPath: String) {
        self.certificatePath = certificatePath
        self.keyPath = keyPath
    }
}

/// The effective TLS policy for a connection, resolved from the user's
/// `SslMode` plus any ``TlsConfig`` extras.
///
/// This replaces the Rust implementation, which flattened the same decision
/// into the strings `disable` / `prefer` / `require` / `verify-ca` /
/// `verify-full` purely so it could be embedded in a sqlx connection URL. The
/// NIO drivers take structured TLS configuration rather than URLs, so a
/// dedicated type is both simpler and directly consumable:
///
/// | Verification           | PostgresNIO        | MySQLNIO                  | TDSNIO              |
/// |------------------------|--------------------|---------------------------|---------------------|
/// | `.disabled`            | `.disable`          | `nil`                     | `nil`               |
/// | `.prefer`              | `.prefer(...)`      | `TLSConfiguration`        | `.prefer(...)`      |
/// | `.require`             | `.require(...)`    | `TLSConfiguration`        | `.require(...)`    |
/// | `.verifyCA(ca)`        | `.require(...)`    | `TLSConfiguration`        | `.require(...)`    |
/// | `.verifyFull(ca)`      | `.require(...)`    | `TLSConfiguration` + host | `.require(...)`    |
public enum TLSVerification: Sendable, Equatable {
    case disabled
    case prefer
    case require
    /// Encrypt and verify the chain against `caCertPath` (or the OS store when
    /// `nil`), but do not check the hostname.
    case verifyCA(caCertPath: String?)
    /// Encrypt, verify the chain, and check that the hostname matches.
    case verifyFull(caCertPath: String?)

    /// Whether this policy performs any certificate verification at all.
    public var isVerified: Bool {
        switch self {
        case .verifyCA, .verifyFull: true
        case .disabled, .prefer, .require: false
        }
    }

    /// The custom CA to trust, if any.
    public var caCertPath: String? {
        switch self {
        case .verifyCA(let path), .verifyFull(let path): path
        case .disabled, .prefer, .require: nil
        }
    }

    /// Whether a TLS session should be established at all.
    public var isEncrypted: Bool { self != .disabled }
}

extension ConnectionConfig {
    /// Resolve the effective TLS policy. A CA path or client certificate is
    /// only honoured when the user actually asked for an authenticated
    /// transport, so `prefer` and `disable` never silently upgrade.
    public var resolvedTLS: TLSVerification {
        switch sslMode {
        case .disable:
            return .disabled
        case .prefer:
            return .prefer
        case .require:
            let verifyHostname = tls?.verifyHostname ?? false
            if verifyHostname {
                return .verifyFull(caCertPath: tls?.caCertPath)
            } else if tls?.hasExtras == true {
                return .verifyCA(caCertPath: tls?.caCertPath)
            } else {
                return .require
            }
        }
    }

    /// The client certificate to present, or `nil`. Only available when
    /// `sslMode` is `require` and both halves of the pair are configured —
    /// a lone certificate path cannot build an identity.
    public var resolvedClientIdentity: ClientIdentity? {
        guard sslMode == .require,
              let cert = tls?.clientCertPath, let key = tls?.clientKeyPath,
              !cert.isEmpty, !key.isEmpty
        else { return nil }
        return ClientIdentity(certificatePath: cert, keyPath: key)
    }
}
