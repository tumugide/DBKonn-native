import CommonCrypto
import CryptoKit
import DBKonnCore
import Foundation
import NIOSSH

/// Loads an SSH private key file into the form swift-nio-ssh signs with.
///
/// Supported: Ed25519 and ECDSA (P-256/384/521) keys in the OpenSSH format
/// `ssh-keygen` writes by default — plain, or passphrase-protected with
/// `aes*-ctr`, `aes*-cbc`, or `aes256-gcm@openssh.com` — plus unencrypted
/// PEM ECDSA keys.
///
/// Not supported: RSA keys, because swift-nio-ssh cannot sign with them, and
/// FIDO (`sk-`) keys. Both fail with a message saying so rather than a
/// generic authentication failure.
enum SSHKeyLoader {
    static func load(path: String, passphrase: String?) throws -> NIOSSHPrivateKey {
        let expanded = (path as NSString).expandingTildeInPath
        guard let text = try? String(contentsOfFile: expanded, encoding: .utf8) else {
            throw DBKonnError.ssh("The SSH key file \(path) does not exist or is not readable")
        }
        if text.contains("BEGIN OPENSSH PRIVATE KEY") {
            let body = pemBody(text, label: "OPENSSH PRIVATE KEY")
            guard let data = Data(base64Encoded: body) else {
                throw DBKonnError.ssh("The SSH key file \(path) is corrupt")
            }
            return try parseOpenSSH([UInt8](data), passphrase: passphrase)
        }
        if text.contains("BEGIN RSA PRIVATE KEY") {
            throw unsupportedRSA
        }
        if text.contains("ENCRYPTED") {
            throw DBKonnError.ssh(
                "This key uses legacy PEM encryption, which DBKonn does not read. Convert it with "
                    + "`ssh-keygen -p -f \(path)`, which rewrites it in the OpenSSH format.")
        }
        if text.contains("BEGIN EC PRIVATE KEY") || text.contains("BEGIN PRIVATE KEY") {
            if let key = try? P256.Signing.PrivateKey(pemRepresentation: text) { return NIOSSHPrivateKey(p256Key: key) }
            if let key = try? P384.Signing.PrivateKey(pemRepresentation: text) { return NIOSSHPrivateKey(p384Key: key) }
            if let key = try? P521.Signing.PrivateKey(pemRepresentation: text) { return NIOSSHPrivateKey(p521Key: key) }
            throw DBKonnError.ssh("DBKonn could not read \(path). Ed25519 and ECDSA keys are supported.")
        }
        throw DBKonnError.ssh("\(path) is not a private key file DBKonn recognizes")
    }

    private static let unsupportedRSA = DBKonnError.ssh(
        "RSA keys are not supported yet. Use an Ed25519 or ECDSA key "
            + "(`ssh-keygen -t ed25519`), or password authentication.")

    private static func pemBody(_ text: String, label: String) -> String {
        text.components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("-----") && !$0.contains(":") }
            .joined()
    }

    // MARK: - openssh-key-v1

    private static func parseOpenSSH(_ bytes: [UInt8], passphrase: String?) throws -> NIOSSHPrivateKey {
        var reader = SSHReader(bytes)
        let magic = Array("openssh-key-v1".utf8) + [0]
        guard try reader.readBytes(magic.count) == magic else {
            throw DBKonnError.ssh("The SSH key is not in the OpenSSH format")
        }
        let cipher = try reader.readString()
        let kdf = try reader.readString()
        var kdfOptions = SSHReader(try reader.readBlob())
        guard try reader.readUInt32() == 1 else {
            throw DBKonnError.ssh("SSH key files holding several keys are not supported")
        }
        _ = try reader.readBlob()  // public key, repeated in the private section
        var privateSection = try reader.readBlob()

        if cipher != "none" {
            guard let passphrase, !passphrase.isEmpty else {
                throw DBKonnError.ssh("The SSH key is protected by a passphrase; enter it in the connection settings")
            }
            guard kdf == "bcrypt" else {
                throw DBKonnError.ssh("The SSH key uses an unsupported key-derivation function (\(kdf))")
            }
            let salt = try kdfOptions.readBlob()
            let rounds = Int(try kdfOptions.readUInt32())
            let tag = cipher == "aes256-gcm@openssh.com" ? try reader.readBytes(16) : []
            privateSection = try decrypt(
                privateSection, cipher: cipher, passphrase: Array(passphrase.utf8),
                salt: salt, rounds: rounds, tag: tag)
        }

        var section = SSHReader(privateSection)
        // Two equal random words: a mismatch means the passphrase was wrong.
        guard try section.readUInt32() == (try section.readUInt32()) else {
            throw DBKonnError.ssh("The SSH key passphrase is incorrect")
        }
        let type = try section.readString()
        switch type {
        case "ssh-ed25519":
            _ = try section.readBlob()
            let secret = try section.readBlob()
            guard secret.count == 64 else { throw DBKonnError.ssh("The Ed25519 key is malformed") }
            return NIOSSHPrivateKey(ed25519Key: try Curve25519.Signing.PrivateKey(rawRepresentation: secret.prefix(32)))
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            _ = try section.readString()  // curve name
            _ = try section.readBlob()  // public point
            let scalar = try section.readBlob()
            switch type {
            case "ecdsa-sha2-nistp256":
                return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: fixed(scalar, 32)))
            case "ecdsa-sha2-nistp384":
                return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(rawRepresentation: fixed(scalar, 48)))
            default:
                return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(rawRepresentation: fixed(scalar, 66)))
            }
        case "ssh-rsa":
            throw unsupportedRSA
        case let other where other.hasPrefix("sk-"):
            throw DBKonnError.ssh("Security-key (FIDO) SSH keys are not supported")
        case let other:
            throw DBKonnError.ssh("Unsupported SSH key type \(other)")
        }
    }

    /// An SSH `mpint` as a fixed-width big-endian scalar.
    private static func fixed(_ mpint: [UInt8], _ width: Int) throws -> [UInt8] {
        let trimmed = Array(mpint.drop { $0 == 0 })
        guard trimmed.count <= width else { throw DBKonnError.ssh("The ECDSA key is malformed") }
        return [UInt8](repeating: 0, count: width - trimmed.count) + trimmed
    }

    private static func decrypt(
        _ data: [UInt8], cipher: String, passphrase: [UInt8], salt: [UInt8], rounds: Int, tag: [UInt8]
    ) throws -> [UInt8] {
        let keyLength: Int
        let ivLength: Int
        switch cipher {
        case "aes128-ctr", "aes128-cbc": (keyLength, ivLength) = (16, 16)
        case "aes192-ctr", "aes192-cbc": (keyLength, ivLength) = (24, 16)
        case "aes256-ctr", "aes256-cbc": (keyLength, ivLength) = (32, 16)
        case "aes256-gcm@openssh.com": (keyLength, ivLength) = (32, 12)
        default: throw DBKonnError.ssh("The SSH key is encrypted with an unsupported cipher (\(cipher))")
        }
        let derived = try Blowfish.bcryptPBKDF(
            password: passphrase, salt: salt, rounds: rounds, keyLength: keyLength + ivLength)
        let key = Array(derived.prefix(keyLength))
        let iv = Array(derived.suffix(ivLength))

        if cipher.hasSuffix("gcm@openssh.com") {
            do {
                let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: data, tag: tag)
                return Array(try AES.GCM.open(box, using: SymmetricKey(data: key)))
            } catch {
                throw DBKonnError.ssh("The SSH key passphrase is incorrect")
            }
        }
        return try commonCrypto(data, key: key, iv: iv, mode: cipher.hasSuffix("ctr") ? kCCModeCTR : kCCModeCBC)
    }

    private static func commonCrypto(_ data: [UInt8], key: [UInt8], iv: [UInt8], mode: Int) throws -> [UInt8] {
        var cryptor: CCCryptorRef?
        let options = mode == kCCModeCTR ? CCModeOptions(kCCModeOptionCTR_BE) : 0
        var status = CCCryptorCreateWithMode(
            CCOperation(kCCDecrypt), CCMode(mode), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
            iv, key, key.count, nil, 0, 0, options, &cryptor)
        guard status == kCCSuccess, let cryptor else { throw DBKonnError.ssh("Could not set up key decryption") }
        defer { CCCryptorRelease(cryptor) }
        var output = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        status = CCCryptorUpdate(cryptor, data, data.count, &output, output.count, &moved)
        guard status == kCCSuccess else { throw DBKonnError.ssh("Could not decrypt the SSH key") }
        return output
    }
}

/// Reads the SSH wire encoding: big-endian `uint32`s and length-prefixed
/// strings.
struct SSHReader {
    private let bytes: [UInt8]
    private var position = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func readBytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, position + count <= bytes.count else {
            throw DBKonnError.ssh("The SSH key file is truncated or corrupt")
        }
        defer { position += count }
        return Array(bytes[position..<position + count])
    }

    mutating func readUInt32() throws -> UInt32 {
        try readBytes(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func readBlob() throws -> [UInt8] {
        try readBytes(Int(try readUInt32()))
    }

    mutating func readString() throws -> String {
        String(decoding: try readBlob(), as: UTF8.self)
    }
}
