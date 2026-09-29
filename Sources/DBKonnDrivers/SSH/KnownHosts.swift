import CryptoKit
import DBKonnCore
import Foundation
import NIOSSH

/// An SSH server key DBKonn has not seen before, awaiting the user's
/// decision.
public struct HostKeyChallenge: Sendable, Equatable {
    public let host: String
    public let port: Int
    /// `ssh-ed25519`, `ecdsa-sha2-nistp256`, …
    public let keyType: String
    /// `SHA256:…`, the form `ssh-keygen -lf` and OpenSSH's prompt print.
    public let fingerprint: String
}

/// Asks the user whether to trust an unknown host key. Returns `true` to
/// trust it — it is then remembered, so later connections do not ask.
public typealias HostKeyApprover = @Sendable (HostKeyChallenge) async -> Bool

/// Host-key verification against OpenSSH-format `known_hosts` files.
///
/// The Rust app used `ServerCheckMethod::NoCheck`: any server could
/// impersonate the bastion. Now a key is trusted when it appears in the
/// user's `~/.ssh/known_hosts` (read, never written) or in DBKonn's own
/// `~/Library/Application Support/DBKonn/known_hosts`. An unknown key is
/// shown to the user; a key that *differs* from a remembered one is refused
/// outright, exactly as `ssh` refuses it.
enum KnownHosts {
    enum Verdict: Equatable {
        case trusted
        case unknown
        case changed(file: String)
        case revoked
    }

    static var userFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh/known_hosts")
    }

    static var dbkonnFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "DBKonn/known_hosts")
    }

    /// The host as `known_hosts` writes it: bare for port 22, else
    /// `[host]:port`.
    static func hostPattern(_ host: String, port: Int) -> String {
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return port == 22 ? bare : "[\(bare)]:\(port)"
    }

    static func verify(_ key: NIOSSHPublicKey, host: String, port: Int) -> Verdict {
        let (type, blob) = split(String(openSSHPublicKey: key))
        let name = hostPattern(host, port: port)
        var changedIn: String?
        for file in [userFile, dbkonnFile] {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for line in text.split(whereSeparator: \.isNewline) {
                guard let entry = Entry(line), entry.matches(name) else { continue }
                if entry.marker == "@revoked" {
                    if entry.blob == blob { return .revoked }
                    continue
                }
                guard entry.marker == nil, entry.type == type else { continue }
                if entry.blob == blob { return .trusted }
                changedIn = changedIn ?? file.path
            }
        }
        return changedIn.map { .changed(file: $0) } ?? .unknown
    }

    /// Remember a key the user approved.
    static func remember(_ key: NIOSSHPublicKey, host: String, port: Int) throws {
        let line = "\(hostPattern(host, port: port)) \(String(openSSHPublicKey: key))\n"
        let url = dbkonnFile
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } else {
            try Data(line.utf8).write(to: url, options: .atomic)
        }
    }

    static func fingerprint(_ key: NIOSSHPublicKey) -> String {
        let (_, blob) = split(String(openSSHPublicKey: key))
        let digest = SHA256.hash(data: Data(base64Encoded: blob) ?? Data())
        return "SHA256:" + Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    static func keyType(_ key: NIOSSHPublicKey) -> String {
        split(String(openSSHPublicKey: key)).type
    }

    private static func split(_ openSSH: String) -> (type: String, blob: String) {
        let parts = openSSH.split(separator: " ")
        return (parts.first.map(String.init) ?? "", parts.count > 1 ? String(parts[1]) : "")
    }

    /// One `known_hosts` line: `[@marker] patterns type base64 [comment]`.
    struct Entry {
        let marker: String?
        let patterns: [Substring]
        let type: Substring
        let blob: Substring

        init?(_ line: Substring) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
            var fields = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })[...]
            marker = fields.first?.hasPrefix("@") == true ? String(fields.removeFirst()) : nil
            guard fields.count >= 3 else { return nil }
            patterns = fields[fields.startIndex].split(separator: ",")
            type = fields[fields.startIndex + 1]
            blob = fields[fields.startIndex + 2]
        }

        /// OpenSSH semantics: any positive match and no negated match.
        func matches(_ host: String) -> Bool {
            var matched = false
            for pattern in patterns {
                if pattern.hasPrefix("|1|") {
                    if Self.hashedMatch(pattern, host) { matched = true }
                } else if pattern.hasPrefix("!") {
                    if Self.wildcard(pattern.dropFirst(), host) { return false }
                } else if Self.wildcard(pattern, host) {
                    matched = true
                }
            }
            return matched
        }

        /// `|1|base64(salt)|base64(HMAC-SHA1(salt, host))`.
        private static func hashedMatch(_ pattern: Substring, _ host: String) -> Bool {
            let parts = pattern.split(separator: "|")
            guard parts.count == 3, let salt = Data(base64Encoded: String(parts[1])),
                  let expected = Data(base64Encoded: String(parts[2]))
            else { return false }
            let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(host.utf8), using: SymmetricKey(data: salt))
            return Data(mac) == expected
        }

        /// `*` and `?` globbing, case-insensitive like OpenSSH host matching.
        static func wildcard(_ pattern: Substring, _ text: String) -> Bool {
            let p = Array(pattern.lowercased()), t = Array(text.lowercased())
            var pi = 0, ti = 0, star = -1, mark = 0
            while ti < t.count {
                if pi < p.count, p[pi] == "?" || p[pi] == t[ti] {
                    pi += 1
                    ti += 1
                } else if pi < p.count, p[pi] == "*" {
                    star = pi
                    mark = ti
                    pi += 1
                } else if star >= 0 {
                    pi = star + 1
                    mark += 1
                    ti = mark
                } else {
                    return false
                }
            }
            while pi < p.count, p[pi] == "*" { pi += 1 }
            return pi == p.count
        }
    }
}
