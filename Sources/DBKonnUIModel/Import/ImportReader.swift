import DBKonnCore
import Foundation

/// Reads the rows of a delimited, JSON, or NDJSON file a batch at a time.
///
/// A few hundred records are read ahead on open, to settle the column list;
/// after that the file streams, so memory use does not grow with its size.
/// Not thread-safe: use one reader from one task.
public final class ImportReader {
    public let url: URL
    public let format: ImportFormat
    public let options: ImportParseOptions
    /// The columns, in order: header names, or `column1…` without a header,
    /// or the JSON keys in first-seen order.
    public private(set) var columns: [String]
    /// Rows handed out so far (and so the number of the last one).
    public private(set) var rowsRead = 0
    /// Records with more fields than there are columns; the extras were dropped.
    public private(set) var overflowRecords = 0

    private let source: RecordSource
    private var lookahead: [Record] = []
    private let width: Int
    private var jsonIndex: [String: Int] = [:]

    enum Record {
        case fields([String])
        case object(JSONRecord)
    }

    /// - Throws: if the file cannot be read, holds no records, or is not
    ///   the format it is read as.
    public init(url: URL, format: ImportFormat, options: ImportParseOptions) throws {
        precondition(format.isTabular, "A SQL script has no rows")
        self.url = url
        self.format = format
        self.options = options
        let reader = try TextChunkReader(url: url, encoding: options.encoding)
        switch format {
        case .delimited:
            source = DelimitedSource(reader: reader, options: options.delimited)
        default:
            source = JSONSource(reader: reader)
        }
        var ahead: [Record] = []
        while ahead.count < ImportLimits.lookaheadRows + 1, let record = try source.next() { ahead.append(record) }
        guard !ahead.isEmpty else {
            throw DBKonnError.query("\(url.lastPathComponent) has no records to import.")
        }

        if format == .delimited {
            let rows = ahead.map { record -> [String] in
                if case .fields(let f) = record { f } else { [] }
            }
            let widest = rows.map(\.count).max() ?? 0
            if options.delimited.hasHeader {
                let header = rows[0].map { $0.trimmingCharacters(in: .whitespaces) }
                columns = Self.fillNames(header, count: max(widest, header.count))
                lookahead = Array(ahead.dropFirst())
            } else {
                columns = (1...max(widest, 1)).map { "column\($0)" }
                lookahead = ahead
            }
            width = columns.count
        } else {
            var keys: [String] = []
            var seen = Set<String>()
            for case .object(let record) in ahead {
                for pair in record.pairs where seen.insert(pair.key).inserted { keys.append(pair.key) }
            }
            guard !keys.isEmpty else {
                throw DBKonnError.query("The JSON objects in \(url.lastPathComponent) have no keys.")
            }
            columns = keys
            width = keys.count
            lookahead = ahead
            jsonIndex = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($1, $0) })
        }
    }

    /// Fraction of the file read so far, 0...1.
    public var fractionRead: Double { source.fraction }

    /// Up to `max` more rows, each as wide as ``columns``. Empty at the end.
    public func read(max: Int) throws -> [[RowValue]] {
        var out: [[RowValue]] = []
        out.reserveCapacity(max)
        while out.count < max {
            let record: Record
            if !lookahead.isEmpty {
                record = lookahead.removeFirst()
            } else if let next = try source.next() {
                record = next
            } else {
                break
            }
            out.append(row(from: record))
        }
        rowsRead += out.count
        return out
    }

    private func row(from record: Record) -> [RowValue] {
        switch record {
        case .fields(let fields):
            if fields.count > width { overflowRecords += 1 }
            return (0..<width).map { index in
                guard index < fields.count else { return .null }
                return cell(fields[index])
            }
        case .object(let object):
            var row = [RowValue](repeating: .null, count: width)
            for pair in object.pairs {
                if let index = jsonIndex[pair.key] { row[index] = pair.value } else { overflowRecords += 1 }
            }
            return row
        }
    }

    private func cell(_ field: String) -> RowValue {
        if options.emptyAsNull && field.isEmpty { return .null }
        if !options.nullToken.isEmpty && field == options.nullToken { return .null }
        return .text(field)
    }

    /// Fill blank header names and keep each name unique.
    private static func fillNames(_ header: [String], count: Int) -> [String] {
        var names: [String] = []
        var used = Set<String>()
        for index in 0..<count {
            var name = index < header.count ? header[index] : ""
            if name.isEmpty { name = "column\(index + 1)" }
            var candidate = name
            var n = 2
            while !used.insert(candidate.lowercased()).inserted {
                candidate = "\(name)_\(n)"
                n += 1
            }
            names.append(candidate)
        }
        return names
    }
}

// MARK: - Record sources

protocol RecordSource: AnyObject {
    func next() throws -> ImportReader.Record?
    var fraction: Double { get }
}

private final class DelimitedSource: RecordSource {
    private let reader: TextChunkReader
    private var parser: DelimitedRowParser
    private var queue: [[String]] = []
    private var head = 0
    private var finished = false

    init(reader: TextChunkReader, options: DelimitedOptions) {
        self.reader = reader
        parser = DelimitedRowParser(delimiter: options.delimiter, quote: options.quote)
    }

    var fraction: Double { reader.fraction }

    func next() throws -> ImportReader.Record? {
        while head >= queue.count {
            queue.removeAll(keepingCapacity: true)
            head = 0
            if finished { return nil }
            if let chunk = try reader.next() {
                parser.feed(chunk) { queue.append($0) }
            } else {
                parser.finish { queue.append($0) }
                finished = true
            }
        }
        defer { head += 1 }
        return .fields(queue[head])
    }
}

private final class JSONSource: RecordSource {
    private let reader: TextChunkReader
    private var splitter = JSONObjectSplitter()
    private var queue: [String] = []
    private var head = 0
    private var finished = false

    init(reader: TextChunkReader) { self.reader = reader }

    var fraction: Double { reader.fraction }

    func next() throws -> ImportReader.Record? {
        while head >= queue.count {
            queue.removeAll(keepingCapacity: true)
            head = 0
            if finished { return nil }
            if let chunk = try reader.next() {
                try splitter.feed(chunk) { queue.append($0) }
            } else {
                try splitter.finish()
                finished = true
            }
        }
        defer { head += 1 }
        return .object(try JSONRecordParser.parse(queue[head]))
    }
}
