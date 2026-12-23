import Foundation

/// What a file to import holds.
public enum ImportFormat: String, Sendable, CaseIterable, Identifiable {
    /// Delimited text: comma, tab, semicolon, pipe.
    case delimited
    /// A JSON array of objects.
    case jsonArray
    /// One JSON object per line.
    case ndjson
    /// A SQL script, run statement by statement.
    case sqlScript

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .delimited: "CSV / TSV"
        case .jsonArray: "JSON array"
        case .ndjson: "NDJSON"
        case .sqlScript: "SQL script"
        }
    }

    /// Whether the file yields rows that can be mapped onto a table.
    public var isTabular: Bool { self != .sqlScript }

    /// A guess from the file name alone. JSON is refined by ``detect(url:)``.
    public static func guess(fileExtension: String) -> ImportFormat {
        switch fileExtension.lowercased() {
        case "json": .jsonArray
        case "ndjson", "jsonl": .ndjson
        case "sql": .sqlScript
        default: .delimited
        }
    }

    /// The format of the file at `url`: by extension, and for `.json` /
    /// `.jsonl` by whether the first record is an array or a bare object.
    public static func detect(url: URL) -> ImportFormat {
        let guessed = guess(fileExtension: url.pathExtension)
        guard guessed == .jsonArray || guessed == .ndjson,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return guessed }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        let first = head.first { ![0x20, 0x09, 0x0A, 0x0D, 0xEF, 0xBB, 0xBF].contains($0) }
        if first == UInt8(ascii: "[") { return .jsonArray }
        if first == UInt8(ascii: "{") { return .ndjson }
        return guessed
    }
}

/// How the bytes of a text file decode.
public enum ImportEncoding: String, Sendable, CaseIterable, Identifiable {
    case utf8
    case utf16
    case windows1252

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .utf8: "UTF-8"
        case .utf16: "UTF-16"
        case .windows1252: "Windows-1252 / Latin-1"
        }
    }

    /// The encoding of a file from its first bytes: a byte-order mark, else
    /// UTF-8 if the sample is valid UTF-8 (a multi-byte character cut off at
    /// the end of the sample is allowed), else Windows-1252.
    public static func detect(sample: Data) -> ImportEncoding {
        if sample.starts(with: [0xFF, 0xFE]) || sample.starts(with: [0xFE, 0xFF]) { return .utf16 }
        if sample.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8 }
        if String(data: truncatedSequenceRemoved(sample), encoding: .utf8) != nil { return .utf8 }
        return .windows1252
    }

    /// `data` without a UTF-8 sequence cut short at its end, so a sample taken
    /// mid-character is not mistaken for invalid text.
    private static func truncatedSequenceRemoved(_ data: Data) -> Data {
        let bytes = Array(data)
        for back in 1...min(3, bytes.count) {
            let byte = bytes[bytes.count - back]
            if byte & 0xC0 == 0x80 { continue }  // a continuation byte; keep looking for its lead
            let needed = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            return needed > back ? Data(bytes.dropLast(back)) : data
        }
        return data
    }
}

/// How a delimited file is split into fields.
public struct DelimitedOptions: Sendable, Equatable {
    public var delimiter: Unicode.Scalar
    /// The quote character, or `nil` when fields are never quoted.
    public var quote: Unicode.Scalar?
    public var hasHeader: Bool

    public init(delimiter: Unicode.Scalar = ",", quote: Unicode.Scalar? = "\"", hasHeader: Bool = true) {
        self.delimiter = delimiter
        self.quote = quote
        self.hasHeader = hasHeader
    }

    public static let delimiterChoices: [(label: String, scalar: Unicode.Scalar)] = [
        ("Comma", ","), ("Tab", "\t"), ("Semicolon", ";"), ("Pipe", "|"),
    ]

    /// Pick the delimiter that splits the first lines into the same number
    /// (above one) of fields most consistently. Quotes are honoured, so a
    /// comma inside `"a, b"` does not count. Falls back to a comma.
    public static func detectDelimiter(sample: String, quote: Unicode.Scalar? = "\"") -> Unicode.Scalar {
        var best: (scalar: Unicode.Scalar, score: Int) = (",", 0)
        for (_, candidate) in delimiterChoices {
            var parser = DelimitedRowParser(delimiter: candidate, quote: quote)
            var rows: [[String]] = []
            parser.feed(sample) { rows.append($0) }
            // The last row may be cut off by the sample; it does not vote.
            let voters = rows.dropLast().prefix(50)
            let counts = voters.map(\.count).filter { $0 > 1 }
            guard let modal = Dictionary(grouping: counts, by: { $0 }).max(by: { $0.value.count < $1.value.count })
            else { continue }
            // Consistency first, then more fields.
            let score = modal.value.count * 1000 + modal.key
            if score > best.score { best = (candidate, score) }
        }
        return best.scalar
    }
}

/// How cells are read from the file.
public struct ImportParseOptions: Sendable, Equatable {
    public var encoding: ImportEncoding
    public var delimited: DelimitedOptions
    /// Empty fields become `NULL`.
    public var emptyAsNull: Bool
    /// A field that is exactly this text becomes `NULL` (`NULL`, `\N`, …).
    /// Empty means none.
    public var nullToken: String

    public init(
        encoding: ImportEncoding = .utf8, delimited: DelimitedOptions = DelimitedOptions(),
        emptyAsNull: Bool = true, nullToken: String = ""
    ) {
        self.encoding = encoding
        self.delimited = delimited
        self.emptyAsNull = emptyAsNull
        self.nullToken = nullToken
    }
}

/// Limits that keep an import from running away.
public enum ImportLimits {
    /// Most rows one import reads.
    public static let maxRows = 5_000_000
    /// Largest SQL script run through the script path, which holds it in memory.
    public static let maxScriptBytes = 64 * 1024 * 1024
    /// How many records are read ahead to settle the columns and preview.
    public static let lookaheadRows = 500
    /// Rows shown in the preview grid.
    public static let previewRows = 8
}
