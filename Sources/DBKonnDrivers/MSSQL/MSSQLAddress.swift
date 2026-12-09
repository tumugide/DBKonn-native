import DBKonnCore
import Foundation

/// SQL Server's own spellings of a server address, as SSMS, DataGrip and
/// `sqlcmd` accept them:
///
/// | Typed               | Means                                    |
/// |---------------------|------------------------------------------|
/// | `db.example.com`    | that host, the configured port           |
/// | `db,14330`          | that host, port 14330                    |
/// | `db\SQLEXPRESS`     | a named instance; SQL Browser has the port |
/// | `tcp:db,1433`       | the `tcp:` prefix is ignored             |
/// | `.` / `(local)`     | this Mac                                 |
enum MSSQLAddress {
    struct Parsed: Equatable {
        var host: String
        var instance: String?
        var port: UInt16?
    }

    static func parse(_ raw: String) -> Parsed {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.lowercased().hasPrefix("tcp:") { text.removeFirst(4) }
        var port: UInt16?
        if let comma = text.lastIndex(of: ","), let value = UInt16(text[text.index(after: comma)...].trimmingCharacters(in: .whitespaces)) {
            port = value
            text = String(text[..<comma])
        }
        var instance: String?
        if let slash = text.firstIndex(of: "\\") {
            let name = String(text[text.index(after: slash)...])
            instance = name.isEmpty ? nil : name
            text = String(text[..<slash])
        }
        if text == "." || text.lowercased() == "(local)" || text.isEmpty { text = "localhost" }
        return Parsed(host: text, instance: instance, port: port)
    }

    /// Rewrite `config`'s host and port into a plain host and TCP port.
    static func normalize(_ config: ConnectionConfig, tunneled: Bool) async throws -> ConnectionConfig {
        guard config.engine == .mssql, let host = config.host else { return config }
        let parsed = parse(host)
        var config = config
        config.host = parsed.host
        if let port = parsed.port {
            config.port = port
        } else if let instance = parsed.instance {
            guard !tunneled else {
                throw DBKonnError.connection("""
                    The named instance \(instance) is found through SQL Browser over UDP, which an SSH tunnel \
                    cannot carry. Enter the instance's TCP port instead (host,port).
                    """)
            }
            config.port = try await SQLBrowser.port(host: parsed.host, instance: instance)
        }
        return config
    }
}

/// Asks the SQL Server Browser service (UDP 1434) which TCP port a named
/// instance listens on — the `CLNT_UCAST_INST` request of [MC-SQLR].
enum SQLBrowser {
    static func port(host: String, instance: String, timeout: TimeInterval = 3) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try query(host: host, instance: instance, timeout: timeout) })
            }
        }
    }

    private static func query(host: String, instance: String, timeout: TimeInterval) throws -> UInt16 {
        let failure = DBKonnError.connection("""
            SQL Browser on \(host) did not answer for the instance \(instance). Make sure the SQL Server Browser \
            service is running and UDP 1434 is open, or enter the instance's port instead (host,port).
            """)
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "1434", &hints, &list) == 0, let first = list else {
            throw DBKonnError.connection("Could not resolve the host \(host)")
        }
        defer { freeaddrinfo(list) }

        var request: [UInt8] = [0x04]
        request += Array(instance.utf8.prefix(32))
        request.append(0)

        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            defer { cursor = info.pointee.ai_next }
            let fd = socket(info.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var wait = timeval(tv_sec: Int(timeout), tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            guard sendto(fd, request, request.count, 0, info.pointee.ai_addr, info.pointee.ai_addrlen) == request.count
            else { continue }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let received = recv(fd, &buffer, buffer.count, 0)
            guard received > 3, buffer[0] == 0x05 else { continue }
            let text = String(decoding: buffer[3..<received], as: UTF8.self)
            if let port = parsePort(text, instance: instance) { return port }
            throw DBKonnError.connection("""
                The instance \(instance) on \(host) does not accept TCP connections. Enable TCP/IP for it in \
                SQL Server Configuration Manager.
                """)
        }
        throw failure
    }

    /// `ServerName;HOST;InstanceName;SQLEXPRESS;IsClustered;No;Version;16.0;tcp;49712;;`
    static func parsePort(_ response: String, instance: String) -> UInt16? {
        for record in response.components(separatedBy: ";;") {
            let fields = record.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
            var pairs: [String: String] = [:]
            var index = 0
            while index + 1 < fields.count {
                pairs[fields[index].lowercased()] = fields[index + 1]
                index += 2
            }
            guard pairs["instancename"]?.caseInsensitiveCompare(instance) == .orderedSame || pairs["instancename"] == nil,
                  let port = pairs["tcp"].flatMap(UInt16.init)
            else { continue }
            return port
        }
        return nil
    }
}
