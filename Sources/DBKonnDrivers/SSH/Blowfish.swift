import CryptoKit
import DBKonnCore
import Foundation

/// Blowfish, only as far as `bcrypt_pbkdf` needs it: the expensive key
/// schedule and ECB encryption of whole words.
///
/// This exists for one purpose — deriving the key that decrypts a
/// passphrase-protected OpenSSH private key (`ssh-keygen`'s default format).
/// It follows OpenBSD's `blf.c` and `bcrypt_pbkdf.c` line for line.
struct Blowfish {
    private var p: [UInt32]
    /// The four S-boxes, flattened: S0 at 0, S1 at 256, S2 at 512, S3 at 768.
    private var s: [UInt32]

    init() {
        p = Self.initialP
        s = Self.initialS0 + Self.initialS1 + Self.initialS2 + Self.initialS3
    }

    /// Read four bytes of `data` as a big-endian word, wrapping around.
    private static func streamToWord(_ data: UnsafeBufferPointer<UInt8>, _ position: inout Int) -> UInt32 {
        var word: UInt32 = 0
        for _ in 0..<4 {
            if position >= data.count { position = 0 }
            word = (word << 8) | UInt32(data[position])
            position += 1
        }
        return word
    }

    @inline(__always)
    private static func f(_ x: UInt32, _ s: UnsafeMutablePointer<UInt32>) -> UInt32 {
        ((s[Int(x >> 24)] &+ s[256 + Int((x >> 16) & 0xFF)]) ^ s[512 + Int((x >> 8) & 0xFF)])
            &+ s[768 + Int(x & 0xFF)]
    }

    @inline(__always)
    private static func encipher(
        _ left: inout UInt32, _ right: inout UInt32,
        _ p: UnsafeMutablePointer<UInt32>, _ s: UnsafeMutablePointer<UInt32>
    ) {
        var xl = left ^ p[0]
        var xr = right
        var i = 1
        while i <= 16 {
            xr ^= f(xl, s) ^ p[i]
            xl ^= f(xr, s) ^ p[i + 1]
            i += 2
        }
        left = xr ^ p[17]
        right = xl
    }

    /// `Blowfish_expandstate` (with `data`) or `Blowfish_expand0state`
    /// (without).
    private mutating func expand(key: [UInt8], data: [UInt8]?) {
        key.withUnsafeBufferPointer { key in
            p.withUnsafeMutableBufferPointer { pBuffer in
                s.withUnsafeMutableBufferPointer { sBuffer in
                    let p = pBuffer.baseAddress!, s = sBuffer.baseAddress!
                    var j = 0
                    for i in 0..<18 { p[i] ^= Self.streamToWord(key, &j) }

                    var left: UInt32 = 0, right: UInt32 = 0
                    j = 0
                    func step(_ data: UnsafeBufferPointer<UInt8>?) {
                        if let data {
                            left ^= Self.streamToWord(data, &j)
                            right ^= Self.streamToWord(data, &j)
                        }
                        Self.encipher(&left, &right, p, s)
                    }
                    let run = { (data: UnsafeBufferPointer<UInt8>?) in
                        for i in stride(from: 0, to: 18, by: 2) {
                            step(data)
                            p[i] = left
                            p[i + 1] = right
                        }
                        for i in stride(from: 0, to: 1024, by: 2) {
                            step(data)
                            s[i] = left
                            s[i + 1] = right
                        }
                    }
                    if let data {
                        data.withUnsafeBufferPointer { run($0) }
                    } else {
                        run(nil)
                    }
                }
            }
        }
    }

    /// Encrypt consecutive 64-bit blocks in place.
    private mutating func encrypt(_ words: inout [UInt32]) {
        p.withUnsafeMutableBufferPointer { pBuffer in
            s.withUnsafeMutableBufferPointer { sBuffer in
                for i in stride(from: 0, to: words.count, by: 2) {
                    var left = words[i], right = words[i + 1]
                    Self.encipher(&left, &right, pBuffer.baseAddress!, sBuffer.baseAddress!)
                    words[i] = left
                    words[i + 1] = right
                }
            }
        }
    }
}

// MARK: - bcrypt_pbkdf

extension Blowfish {
    /// OpenBSD's `bcrypt_pbkdf`, as used by `openssh-key-v1` private keys.
    static func bcryptPBKDF(password: [UInt8], salt: [UInt8], rounds: Int, keyLength: Int) throws -> [UInt8] {
        guard rounds >= 1, !password.isEmpty, !salt.isEmpty, keyLength > 0, keyLength <= 32 * 32 else {
            throw DBKonnError.ssh("The SSH key uses key-derivation parameters DBKonn cannot handle")
        }
        let blockSize = 32
        let stride = (keyLength + blockSize - 1) / blockSize
        var amount = (keyLength + stride - 1) / stride
        let sha2pass = Array(SHA512.hash(data: password))
        var key = [UInt8](repeating: 0, count: keyLength)
        var remaining = keyLength
        var count: UInt32 = 1

        while remaining > 0 {
            let countSalt = salt + withUnsafeBytes(of: count.bigEndian, Array.init)
            var sha2salt = Array(SHA512.hash(data: countSalt))
            var block = bcryptHash(sha2pass: sha2pass, sha2salt: sha2salt)
            var output = block
            for _ in 1..<rounds {
                sha2salt = Array(SHA512.hash(data: block))
                block = bcryptHash(sha2pass: sha2pass, sha2salt: sha2salt)
                for j in 0..<output.count { output[j] ^= block[j] }
            }
            amount = min(amount, remaining)
            var copied = 0
            while copied < amount {
                let destination = copied * stride + Int(count - 1)
                if destination >= keyLength { break }
                key[destination] = output[copied]
                copied += 1
            }
            remaining -= copied
            count += 1
        }
        return key
    }

    private static func bcryptHash(sha2pass: [UInt8], sha2salt: [UInt8]) -> [UInt8] {
        var state = Blowfish()
        state.expand(key: sha2pass, data: sha2salt)
        for _ in 0..<64 {
            state.expand(key: sha2salt, data: nil)
            state.expand(key: sha2pass, data: nil)
        }
        let magic = Array("OxychromaticBlowfishSwatDynamite".utf8)
        var words = magic.withUnsafeBufferPointer { buffer in
            var j = 0
            return (0..<8).map { _ in streamToWord(buffer, &j) }
        }
        for _ in 0..<64 { state.encrypt(&words) }
        // Little-endian output, as in the reference implementation.
        return words.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (8 * $0)) } }
    }
}
