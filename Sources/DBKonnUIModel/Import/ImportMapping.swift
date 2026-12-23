import DBKonnCore
import Foundation

/// How a file's columns map onto a table's: each file column goes to one
/// table column, or is skipped.
public struct ImportMapping: Sendable, Equatable {
    /// For each file column, the table column it is written to; `nil` skips it.
    public var targets: [String?]

    public init(targets: [String?]) { self.targets = targets }

    /// Match by name: exactly (ignoring case), then ignoring punctuation and
    /// spacing (`First Name` to `first_name`). A table column takes the first
    /// file column that matches it; later ones are skipped.
    public static func auto(source: [String], table: [String]) -> ImportMapping {
        var taken = Set<String>()
        var result = [String?](repeating: nil, count: source.count)
        for pass in 0..<2 {
            for (index, name) in source.enumerated() where result[index] == nil {
                let key = pass == 0 ? name.lowercased() : normalized(name)
                guard !key.isEmpty,
                    let match = table.first(where: {
                        !taken.contains($0) && (pass == 0 ? $0.lowercased() : normalized($0)) == key
                    })
                else { continue }
                taken.insert(match)
                result[index] = match
            }
        }
        return ImportMapping(targets: result)
    }

    private static func normalized(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// The mapped columns, as `(file column index, table column)`.
    public var pairs: [(source: Int, target: String)] {
        targets.enumerated().compactMap { index, target in target.map { (index, $0) } }
    }

    /// Table columns that more than one file column is mapped to.
    public var duplicateTargets: [String] {
        let mapped = targets.compactMap { $0 }
        return Array(Set(mapped.filter { name in mapped.filter { $0 == name }.count > 1 })).sorted()
    }

    /// Why this mapping cannot be run, or `nil`.
    public var problem: String? {
        if pairs.isEmpty { return "Map at least one column." }
        if !duplicateTargets.isEmpty {
            return "More than one file column maps to \(duplicateTargets.joined(separator: ", "))."
        }
        return nil
    }
}

/// One cell that will not load, found while checking rows against the target.
public struct ImportRowIssue: Sendable, Equatable {
    /// 1-based row number in the file's data rows.
    public var row: Int
    public var column: String
    public var message: String

    public init(row: Int, column: String, message: String) {
        self.row = row
        self.column = column
        self.message = message
    }
}

/// The outcome of converting one row.
public enum RowConversion: Sendable {
    case converted([RowValue])
    case rejected([ImportCellError])
}

/// Rows read from a file, converted to the target columns in mapping order.
public struct ImportRowConverter: Sendable {
    public let sourceIndexes: [Int]
    public let targets: [ImportTarget]

    public init(sourceIndexes: [Int], targets: [ImportTarget]) {
        self.sourceIndexes = sourceIndexes
        self.targets = targets
    }

    /// The row's cells for the target columns, or every problem found in it.
    public func convert(_ row: [RowValue]) -> RowConversion {
        var cells: [RowValue] = []
        var errors: [ImportCellError] = []
        cells.reserveCapacity(targets.count)
        for (position, target) in targets.enumerated() {
            let index = sourceIndexes[position]
            switch ImportValueConverter.convert(index < row.count ? row[index] : .null, to: target) {
            case .success(let value): cells.append(value)
            case .failure(let error): errors.append(error)
            }
        }
        return errors.isEmpty ? .converted(cells) : .rejected(errors)
    }

    /// Every problem in `rows` (numbered from `firstRow`), at most `limit`.
    public func issues(in rows: [[RowValue]], firstRow: Int = 1, limit: Int = 200) -> [ImportRowIssue] {
        var out: [ImportRowIssue] = []
        for (offset, row) in rows.enumerated() {
            if case .rejected(let errors) = convert(row) {
                for e in errors {
                    out.append(ImportRowIssue(row: firstRow + offset, column: e.column, message: e.message))
                }
                if out.count >= limit { break }
            }
        }
        return out
    }
}

/// A column of a table to create.
public struct NewTableColumn: Sendable, Equatable, Identifiable {
    public var id: Int { sourceIndex }
    public var sourceIndex: Int
    public var name: String
    public var sqlType: String
    public var nullable: Bool
    public var isPrimaryKey: Bool
    /// Skipped columns are neither created nor loaded.
    public var include: Bool

    private let defaultType: String
    private let defaultCategory: ColumnCategory

    public init(
        sourceIndex: Int, name: String, inferred: InferredType, engine: DbEngine,
        nullable: Bool = true, isPrimaryKey: Bool = false
    ) {
        self.sourceIndex = sourceIndex
        self.name = name
        self.nullable = nullable
        self.isPrimaryKey = isPrimaryKey
        include = true
        sqlType = ImportTypeMapper.sqlType(inferred, engine: engine)
        defaultType = sqlType
        defaultCategory = Self.category(of: inferred)
    }

    private static func category(of type: InferredType) -> ColumnCategory {
        switch type {
        case .boolean: .boolean
        case .integer, .bigint: .integer
        case .double: .float
        case .date: .date
        case .timestamp: .timestamp
        case .json: .json
        case .text: .text
        }
    }

    /// How values are checked: by what was inferred, until the user picks
    /// another type.
    public var target: ImportTarget {
        let category = sqlType == defaultType ? defaultCategory : ColumnCategory.classify(sqlType)
        return ImportTarget(
            name: name, typeName: sqlType, category: category, nullable: nullable && !isPrimaryKey,
            isOptionalOnInsert: false, maxLength: category == .text ? Self.declaredLength(sqlType) : nil)
    }

    /// The `n` in `varchar(n)`.
    static func declaredLength(_ type: String) -> Int64? {
        guard let open = type.firstIndex(of: "("), let close = type.firstIndex(of: ")"), open < close else { return nil }
        return Int64(type[type.index(after: open)..<close])
    }
}

/// A table the import creates first.
public struct NewTableSpec: Sendable, Equatable {
    public var schema: String?
    public var name: String
    public var columns: [NewTableColumn]

    public init(schema: String?, name: String, columns: [NewTableColumn]) {
        self.schema = schema
        self.name = name
        self.columns = columns
    }

    public var included: [NewTableColumn] { columns.filter(\.include) }

    /// Why the table cannot be created, or `nil`.
    public var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Name the new table." }
        let used = included
        if used.isEmpty { return "Include at least one column." }
        if used.contains(where: { $0.name.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return "Every column needs a name."
        }
        let names = used.map { $0.name.lowercased() }
        if Set(names).count != names.count { return "Column names must be unique." }
        if used.contains(where: { $0.sqlType.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return "Every column needs a type."
        }
        return nil
    }

    /// Column names for a file's headers: lowercase, unique, usable unquoted.
    public static func columnNames(from headers: [String]) -> [String] {
        var used = Set<String>()
        return headers.enumerated().map { index, header in
            let base = ImportTypeMapper.columnName(from: header, position: index)
            var name = base
            var n = 2
            while !used.insert(name).inserted {
                name = "\(base)_\(n)"
                n += 1
            }
            return name
        }
    }

    /// Columns for `headers`, typed from `rows`.
    public static func inferColumns(headers: [String], rows: [[RowValue]], engine: DbEngine) -> [NewTableColumn] {
        let names = columnNames(from: headers)
        return headers.indices.map { index in
            var profile = ColumnProfile()
            for row in rows where index < row.count { profile.observe(row[index]) }
            return NewTableColumn(sourceIndex: index, name: names[index], inferred: profile.inferred, engine: engine)
        }
    }
}
