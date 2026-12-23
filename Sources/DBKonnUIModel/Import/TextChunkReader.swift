import Foundation

/// Reads a text file in chunks, decoding each, so a large file never sits in
/// memory whole. A multi-byte character cut by a chunk boundary is carried to
/// the next chunk.
final class TextChunkReader {
    let url: URL
    let encoding: ImportEncoding
    let chunkBytes: Int
    let fileSize: Int64
    private(set) var bytesRead: Int64 = 0

    private var handle: FileHandle
    private var carry = Data()
    private var atStart = true
    private var utf16BigEndian = false

    init(url: URL, encoding: ImportEncoding, chunkBytes: Int = 1 << 20) throws {
        self.url = url
        self.encoding = encoding
        self.chunkBytes = max(4096, chunkBytes & ~1)
        handle = try FileHandle(forReadingFrom: url)
        fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }

    deinit { try? handle.close() }

    /// Fraction of the file consumed, 0...1.
    var fraction: Double { fileSize > 0 ? min(1, Double(bytesRead) / Double(fileSize)) : 0 }

    /// The next decoded chunk, or `nil` at the end of the file.
    func next() throws -> String? {
        while true {
            let fresh = try handle.read(upToCount: chunkBytes) ?? Data()
            bytesRead += Int64(fresh.count)
            let atEnd = fresh.isEmpty
            if atEnd && carry.isEmpty { return nil }
            var data = carry + fresh
            carry = Data()
            if atStart {
                if data.isEmpty { return nil }
                atStart = false
                data = strippingByteOrderMark(data)
            }
            let text = decode(data, atEnd: atEnd)
            if atEnd { return text.isEmpty ? nil : text }
            if !text.isEmpty { return text }
        }
    }

    private func strippingByteOrderMark(_ data: Data) -> Data {
        switch encoding {
        case .utf8:
            return data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
        case .utf16:
            if data.starts(with: [0xFE, 0xFF]) {
                utf16BigEndian = true
                return data.dropFirst(2)
            }
            return data.starts(with: [0xFF, 0xFE]) ? data.dropFirst(2) : data
        case .windows1252:
            return data
        }
    }

    private func decode(_ data: Data, atEnd: Bool) -> String {
        switch encoding {
        case .utf8:
            if let text = String(data: data, encoding: .utf8) { return text }
            if !atEnd {
                for cut in 1...3 where data.count > cut {
                    if let text = String(data: data.dropLast(cut), encoding: .utf8) {
                        carry = Data(data.suffix(cut))
                        return text
                    }
                }
            }
            return String(decoding: data, as: UTF8.self)
        case .utf16:
            let order: String.Encoding = utf16BigEndian ? .utf16BigEndian : .utf16LittleEndian
            var whole = data
            if whole.count % 2 == 1, !atEnd {
                carry = Data(whole.suffix(1))
                whole = whole.dropLast()
            }
            if let text = String(data: whole, encoding: order) { return text }
            if !atEnd, whole.count >= 2 {
                // A surrogate pair cut in two.
                carry = Data(whole.suffix(2)) + carry
                if let text = String(data: whole.dropLast(2), encoding: order) { return text }
                carry = Data()
            }
            return String(decoding: whole, as: UTF8.self)
        case .windows1252:
            return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) ?? ""
        }
    }
}
