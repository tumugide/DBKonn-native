import CryptoKit
import DBKonnCore
import Foundation
import NIOSSH
import Testing

@testable import DBKonnDrivers

// Key loading is checked against real keys from the system `ssh-keygen`, so
// the OpenSSH parser, bcrypt_pbkdf, and the ciphers are all exercised
// against OpenSSH's own output.

private func sshKeygen(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
}

/// Generate a key, load it, and check it matches the `.pub` file.
private func roundTrip(type: String, bits: String? = nil, passphrase: String, cipher: String? = nil) throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "dbkonn-ssh-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appending(path: "key").path

    var arguments = ["-q", "-t", type, "-N", passphrase, "-f", path, "-C", "test"]
    if let bits { arguments += ["-b", bits] }
    if let cipher { arguments += ["-Z", cipher] }
    try sshKeygen(arguments)

    let key = try SSHKeyLoader.load(path: path, passphrase: passphrase.isEmpty ? nil : passphrase)
    let expected = try String(contentsOfFile: path + ".pub", encoding: .utf8)
        .split(separator: " ").prefix(2).joined(separator: " ")
    #expect(String(openSSHPublicKey: key.publicKey) == expected)
}

@Suite("SSH private keys", .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen")))
struct SSHKeyLoaderTests {
    @Test("unencrypted Ed25519 and ECDSA keys")
    func plain() throws {
        try roundTrip(type: "ed25519", passphrase: "")
        try roundTrip(type: "ecdsa", bits: "256", passphrase: "")
        try roundTrip(type: "ecdsa", bits: "384", passphrase: "")
        try roundTrip(type: "ecdsa", bits: "521", passphrase: "")
    }

    @Test("passphrase-protected keys: bcrypt_pbkdf with each supported cipher")
    func encrypted() throws {
        try roundTrip(type: "ed25519", passphrase: "correct horse")
        try roundTrip(type: "ecdsa", bits: "256", passphrase: "pw", cipher: "aes128-ctr")
        try roundTrip(type: "ed25519", passphrase: "pw", cipher: "aes256-cbc")
        try roundTrip(type: "ed25519", passphrase: "pw", cipher: "aes256-gcm@openssh.com")
    }

    @Test("a wrong or missing passphrase, and RSA keys, fail with a clear message")
    func failures() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "dbkonn-ssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ed = directory.appending(path: "ed").path
        try sshKeygen(["-q", "-t", "ed25519", "-N", "right", "-f", ed])
        #expect(throws: DBKonnError.ssh("The SSH key passphrase is incorrect")) {
            try SSHKeyLoader.load(path: ed, passphrase: "wrong")
        }
        #expect(throws: DBKonnError.self) { try SSHKeyLoader.load(path: ed, passphrase: nil) }

        let rsa = directory.appending(path: "rsa").path
        try sshKeygen(["-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", rsa])
        #expect {
            try SSHKeyLoader.load(path: rsa, passphrase: nil)
        } throws: { error in
            (error as? DBKonnError)?.localizedDescription.contains("RSA") == true
        }
    }
}

@Suite("known_hosts matching")
struct KnownHostsTests {
    @Test("host patterns: port form, wildcards, negation")
    func patterns() throws {
        #expect(KnownHosts.hostPattern("db.example.com", port: 22) == "db.example.com")
        #expect(KnownHosts.hostPattern("db.example.com", port: 2222) == "[db.example.com]:2222")
        #expect(KnownHosts.hostPattern("[::1]", port: 2222) == "[::1]:2222")

        let entry = try #require(KnownHosts.Entry("*.example.com,!bad.example.com ssh-ed25519 AAAA"))
        #expect(entry.matches("db.example.com"))
        #expect(entry.matches("DB.Example.com"))
        #expect(!entry.matches("bad.example.com"))
        #expect(!entry.matches("example.org"))
        #expect(KnownHosts.Entry("# comment") == nil)
        #expect(KnownHosts.Entry("@revoked host ssh-ed25519 AAAA")?.marker == "@revoked")
    }

    @Test("hashed entries match the host they were hashed from")
    func hashed() throws {
        let salt = Data((0..<20).map { UInt8($0) })
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data("[db.internal]:2222".utf8), using: SymmetricKey(data: salt))
        let line = "|1|\(salt.base64EncodedString())|\(Data(mac).base64EncodedString()) ssh-ed25519 AAAA"
        let entry = try #require(KnownHosts.Entry(Substring(line)))
        #expect(entry.matches("[db.internal]:2222"))
        #expect(!entry.matches("db.internal"))
    }

    @Test("fingerprints use OpenSSH's SHA256 form")
    func fingerprint() throws {
        let key = NIOSSHPrivateKey(ed25519Key: .init()).publicKey
        let fingerprint = KnownHosts.fingerprint(key)
        #expect(fingerprint.hasPrefix("SHA256:"))
        #expect(!fingerprint.contains("="))
        #expect(KnownHosts.keyType(key) == "ssh-ed25519")
    }
}
