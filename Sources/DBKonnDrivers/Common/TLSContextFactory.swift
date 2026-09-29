import DBKonnCore
import Foundation
import NIOSSL

/// Builds the TLS configuration for a connection from its resolved policy.
///
/// The mapping follows libpq's `sslmode` semantics, which is what the Rust app
/// got from sqlx:
///
/// | Policy        | Encrypt | Verify chain          | Verify hostname |
/// |---------------|---------|-----------------------|-----------------|
/// | `.disabled`   | no      | —                     | —               |
/// | `.prefer`     | if able | no                    | no              |
/// | `.require`    | yes     | no                    | no              |
/// | `.verifyCA`   | yes     | yes (custom CA or OS) | no              |
/// | `.verifyFull` | yes     | yes (custom CA or OS) | yes             |
///
/// `prefer` and `require` deliberately skip verification: that is what those
/// modes mean in every client, and existing connections to servers with
/// self-signed certificates depend on it.
enum TLSContextFactory {
    static func configuration(
        _ policy: TLSVerification, identity: ClientIdentity?
    ) throws -> TLSConfiguration? {
        guard policy.isEncrypted else { return nil }
        var tls = TLSConfiguration.makeClientConfiguration()
        switch policy {
        case .disabled:
            return nil
        case .prefer, .require:
            tls.certificateVerification = .none
        case .verifyCA:
            tls.certificateVerification = .noHostnameVerification
        case .verifyFull:
            tls.certificateVerification = .fullVerification
        }
        if let caPath = policy.caCertPath {
            tls.trustRoots = .certificates(try load("CA certificate", caPath) {
                try NIOSSLCertificate.fromPEMFile($0)
            })
        }
        if let identity {
            tls.certificateChain = try load("client certificate", identity.certificatePath) {
                try NIOSSLCertificate.fromPEMFile($0)
            }.map { .certificate($0) }
            tls.privateKey = .privateKey(try load("client key", identity.keyPath) {
                try NIOSSLPrivateKey(file: $0, format: .pem)
            })
        }
        return tls
    }

    static func context(_ policy: TLSVerification, identity: ClientIdentity?) throws -> NIOSSLContext? {
        guard let configuration = try configuration(policy, identity: identity) else { return nil }
        do {
            return try NIOSSLContext(configuration: configuration)
        } catch {
            throw DBKonnError.tls("Could not set up TLS: \(error)")
        }
    }

    /// Load a PEM file, turning NIOSSL's opaque errors into one that names the
    /// file the user configured.
    private static func load<T>(_ what: String, _ path: String, _ body: (String) throws -> T) throws -> T {
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.isReadableFile(atPath: expanded) else {
            throw DBKonnError.tls("The \(what) file \(path) does not exist or is not readable")
        }
        do {
            return try body(expanded)
        } catch {
            throw DBKonnError.tls("The \(what) file \(path) is not a valid PEM file")
        }
    }
}
