import DBKonnCore
import Foundation

/// A look at the start of a file under the current parse options: the
/// columns, the first rows, and the guesses behind them.
public struct ImportPreview: Sendable {
    public var columns: [String]
    /// Rows read ahead (up to ``ImportLimits/lookaheadRows``), for type checks.
    public var sample: [[RowValue]]
    public var fileSize: Int64
    /// Fields past the last column in the sample, dropped.
    public var droppedFields: Int

    /// The rows shown in the preview grid.
    public var shown: ArraySlice<[RowValue]> { sample.prefix(ImportLimits.previewRows) }
}

/// What was guessed about a file before the user changes anything.
public struct ImportDetection: Sendable, Equatable {
    public var format: ImportFormat
    public var options: ImportParseOptions

    /// Format by extension and content, encoding by byte-order mark and
    /// validity, delimiter by how consistently it splits the first lines.
    public static func detect(url: URL) throws -> ImportDetection {
        let format = ImportFormat.detect(url: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 64 * 1024) ?? Data()
        var options = ImportParseOptions(encoding: ImportEncoding.detect(sample: head))
        if format == .delimited {
            let sample: String
            switch options.encoding {
            case .utf8: sample = String(decoding: head, as: UTF8.self)
            case .utf16: sample = String(data: head, encoding: .utf16) ?? ""
            case .windows1252: sample = String(data: head, encoding: .isoLatin1) ?? ""
            }
            options.delimited.delimiter = url.pathExtension.lowercased() == "tsv"
                ? "\t" : DelimitedOptions.detectDelimiter(sample: sample, quote: options.delimited.quote)
        }
        return ImportDetection(format: format, options: options)
    }
}

extension ImportReader {
    /// Open `url` and read its preview. Runs synchronously; call it off the
    /// main thread.
    public static func preview(url: URL, format: ImportFormat, options: ImportParseOptions) throws -> ImportPreview {
        let reader = try ImportReader(url: url, format: format, options: options)
        let sample = try reader.read(max: ImportLimits.lookaheadRows)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return ImportPreview(
            columns: reader.columns, sample: sample, fileSize: size, droppedFields: reader.overflowRecords)
    }
}
