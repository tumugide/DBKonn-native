import DBKonnCore
import Foundation
import NIOCore

/// Where a network driver dials, and the name it verifies TLS against.
///
/// Through an SSH tunnel the driver dials `127.0.0.1:<local port>`, but the
/// server's certificate still names the real host — so TLS keeps verifying
/// against that.
struct Endpoint: Sendable {
    let host: String
    let port: Int
    /// The configured server name, for SNI and certificate verification.
    /// `nil` for IP literals, which TLS cannot use as a server name.
    let serverName: String?

    init(config: ConnectionConfig, tunnel: SSHTunnel?) {
        let realHost = Self.unbracketed(config.resolvedHost)
        if let tunnel {
            host = "127.0.0.1"
            port = tunnel.localPort
        } else {
            host = realHost
            port = Int(config.resolvedPort)
        }
        serverName = Self.isIPAddress(realHost) ? nil : realHost
    }

    static func unbracketed(_ host: String) -> String {
        host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    }

    static func isIPAddress(_ host: String) -> Bool {
        (try? SocketAddress(ipAddress: host, port: 0)) != nil
    }

    /// Resolve to a socket address. `getaddrinfo` blocks, so it runs on a
    /// GCD thread rather than the cooperative pool.
    func resolve() async throws -> SocketAddress {
        let host = host, port = port
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try SocketAddress.makeAddressResolvingHost(host, port: port))
                } catch {
                    continuation.resume(throwing: DBKonnError.connection("Could not resolve the host \(host)"))
                }
            }
        }
    }
}
