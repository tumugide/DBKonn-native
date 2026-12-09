import DBKonnCore
import Foundation
import NIOCore
import NIOPosix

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

    /// Every address the host resolves to, in the resolver's preferred
    /// order. Drivers that dial a `SocketAddress` themselves must try them
    /// all: `localhost` resolves to `::1` first, and a server bound to
    /// `127.0.0.1` only refuses that — DataGrip, the `mysql` CLI and libpq all
    /// fall through to the next address, and so must DBKonn.
    func resolveAll() async throws -> [SocketAddress] {
        let host = host, port = port
        if let literal = try? SocketAddress(ipAddress: host, port: port) { return [literal] }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM
                hints.ai_protocol = IPPROTO_TCP
                var list: UnsafeMutablePointer<addrinfo>?
                let status = getaddrinfo(host, String(port), &hints, &list)
                guard status == 0, let first = list else {
                    let reason = status == 0 ? "no addresses" : String(cString: gai_strerror(status))
                    continuation.resume(throwing: DBKonnError.connection("Could not resolve the host \(host): \(reason)"))
                    return
                }
                defer { freeaddrinfo(list) }
                var addresses: [SocketAddress] = []
                var cursor: UnsafeMutablePointer<addrinfo>? = first
                while let info = cursor {
                    if let address = Self.socketAddress(info.pointee, host: host),
                       !addresses.contains(address) {
                        addresses.append(address)
                    }
                    cursor = info.pointee.ai_next
                }
                if addresses.isEmpty {
                    continuation.resume(throwing: DBKonnError.connection("Could not resolve the host \(host)"))
                } else {
                    continuation.resume(returning: addresses)
                }
            }
        }
    }

    private static func socketAddress(_ info: addrinfo, host: String) -> SocketAddress? {
        guard let raw = info.ai_addr else { return nil }
        switch info.ai_family {
        case AF_INET:
            return raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { SocketAddress($0.pointee, host: host) }
        case AF_INET6:
            return raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { SocketAddress($0.pointee, host: host) }
        default:
            return nil
        }
    }

    /// Dial each resolved address in turn until one answers. Only transport
    /// failures (refused, unreachable, timed out) move on to the next
    /// address; a server that answers and rejects the login is final.
    func connectToFirstReachable<T: Sendable>(
        _ attempt: @Sendable (SocketAddress) async throws -> T
    ) async throws -> T {
        let addresses = try await resolveAll()
        var lastError: (any Error)?
        for address in addresses {
            do {
                return try await attempt(address)
            } catch {
                lastError = error
                guard Self.isTransportFailure(error) else { throw error }
            }
        }
        throw lastError ?? DBKonnError.connection("Could not resolve the host \(host)")
    }

    static func isTransportFailure(_ error: any Error) -> Bool {
        if error is NIOConnectionError || error is IOError { return true }
        if let channel = error as? ChannelError {
            switch channel {
            case .connectTimeout, .connectPending, .ioOnClosedChannel, .alreadyClosed, .eof: return true
            default: return false
            }
        }
        return false
    }
}
