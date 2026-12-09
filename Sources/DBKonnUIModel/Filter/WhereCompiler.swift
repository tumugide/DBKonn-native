import DBKonnCore
import Foundation

/// The filter bar's 14 operators.
public enum FilterOperator: String, CaseIterable, Codable, Sendable, Identifiable {
    case equal = "="
    case notEqual = "!="
    case less = "<"
    case lessOrEqual = "<="
    case greater = ">"
    case greaterOrEqual = ">="
    case like = "LIKE"
    case notLike = "NOT LIKE"
    case ilike = "ILIKE"
    case notILike = "NOT ILIKE"
    case isNull = "IS NULL"
    case isNotNull = "IS NOT NULL"
    case `in` = "IN"
    case notIn = "NOT IN"

    public var id: String { rawValue }

    /// Whether the operator takes no value.
    public var isNullary: Bool { self == .isNull || self == .isNotNull }
    public var isList: Bool { self == .in || self == .notIn }
    public var isPattern: Bool { [.like, .notLike, .ilike, .notILike].contains(self) }
}

public enum Conjunction: String, CaseIterable, Codable, Sendable {
    case and = "AND"
    case or = "OR"
}

/// One row of the filter bar.
public struct FilterRule: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var column: String
    public var op: FilterOperator
    public var value: String
    /// How this rule joins the *next* one.
    public var conjunction: Conjunction

    public init(
        id: UUID = UUID(), column: String, op: FilterOperator = .equal, value: String = "",
        conjunction: Conjunction = .and
    ) {
        self.id = id
        self.column = column
        self.op = op
        self.value = value
        self.conjunction = conjunction
    }
}

/// The search field above every table: type, and matching rows appear.
///
/// The rule builder below it speaks SQL (`LIKE`, `IS NULL`, `IN`); this
/// speaks the way people look for a row. It searches every column unless one
/// is picked, ignores case, and matches part of the value unless told
/// otherwise.
public struct QuickSearch: Codable, Equatable, Sendable {
    public enum Match: String, Codable, CaseIterable, Sendable, Identifiable {
        case contains, equals, startsWith, endsWith

        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .contains: "Contains"
            case .equals: "Equals"
            case .startsWith: "Starts with"
            case .endsWith: "Ends with"
            }
        }
    }

    public var text: String
    /// `nil` searches every column that has text to search.
    public var column: String?
    public var match: Match
    /// Searching every column skips ids and foreign keys unless this is on:
    /// nobody types half a UUID looking for a person. Picking such a column
    /// by name always searches it.
    public var includeKeys: Bool

    public init(text: String = "", column: String? = nil, match: Match = .contains, includeKeys: Bool = false) {
        self.text = text
        self.column = column
        self.match = match
        self.includeKeys = includeKeys
    }

    // Saved workspaces from before `includeKeys` existed still load.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        column = try c.decodeIfPresent(String.self, forKey: .column)
        match = try c.decode(Match.self, forKey: .match)
        includeKeys = try c.decodeIfPresent(Bool.self, forKey: .includeKeys) ?? false
    }

    public var term: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var isEmpty: Bool { term.isEmpty }
}

/// Compiles filter rules into a ``RowFilter``.
///
/// The Rust/TypeScript compiler quoted every value into the SQL text. This
/// one **binds** every value: the fragment contains only quoted identifiers,
/// operators, and placeholders, so no user-typed value is ever part of the SQL
/// — and the result still passes the `WHERE` guard, as a second layer.
public enum WhereCompiler {
    public static func compile(
        _ rules: [FilterRule], engine: DbEngine, columnTypes: [String: String] = [:],
        search: QuickSearch? = nil, columns: [ColumnInfo] = [],
        keyColumns: Set<String> = []
    ) -> RowFilter? {
        var parts: [(sql: String, conjunction: Conjunction)] = []
        var binds: [RowValue] = []

        func bind(_ value: RowValue) -> String {
            binds.append(value)
            return TableQueryBuilder.placeholder(engine: engine, index: binds.count)
        }

        let searchClause = search.flatMap { quickSearch($0, columns: columns, keyColumns: keyColumns, engine: engine, bind: bind) }

        for rule in rules where !rule.column.isEmpty {
            let column = SQLQuoting.quoteIdentifier(engine, rule.column)
            let type = columnTypes[rule.column]
            let sql: String
            if rule.op.isNullary {
                sql = "\(column) \(rule.op.rawValue)"
            } else if rule.op.isList {
                let items = rule.value.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                guard !items.isEmpty else { continue }
                let list = items.map { bind(typedValue($0, columnType: type)) }.joined(separator: ", ")
                sql = "\(column) \(rule.op.rawValue) (\(list))"
            } else if rule.op.isPattern {
                let term = rule.value.trimmingCharacters(in: .whitespaces)
                guard !term.isEmpty else { continue }
                // The filter's LIKE is a substring search: the user's text is
                // literal, so escape LIKE's own metacharacters.
                let escaped = term.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%")
                    .replacingOccurrences(of: "_", with: "\\_")
                let pattern = bind(.text("%\(escaped)%"))
                // MySQL treats `\` as a string escape, so the escape character
                // itself must be written doubled there.
                let escapeClause = engine == .mysql ? " ESCAPE '\\\\'" : " ESCAPE '\\'"
                let caseInsensitive = rule.op == .ilike || rule.op == .notILike
                let negated = rule.op == .notLike || rule.op == .notILike
                // uuid, enum and number columns need casting before LIKE.
                let subject = type.map(isPlainText) ?? true ? column : castToText(column, engine: engine)
                if caseInsensitive && engine != .postgres {
                    sql = "LOWER(\(subject)) \(negated ? "NOT LIKE" : "LIKE") LOWER(\(pattern))\(escapeClause)"
                } else {
                    sql = "\(subject) \(rule.op.rawValue) \(pattern)\(escapeClause)"
                }
            } else {
                let term = rule.value.trimmingCharacters(in: .whitespaces)
                guard !term.isEmpty else { continue }
                sql = "\(column) \(rule.op.rawValue) \(bind(typedValue(term, columnType: type)))"
            }
            parts.append((sql, rule.conjunction))
        }

        var clause = ""
        for (i, part) in parts.enumerated() {
            clause += part.sql
            if i < parts.count - 1 { clause += " \(part.conjunction.rawValue) " }
        }
        switch (searchClause, clause.isEmpty) {
        case (nil, true): return nil
        case (nil, false): return RowFilter(clause, binds: binds)
        case (let search?, true): return RowFilter(search, binds: binds)
        case (let search?, false): return RowFilter("\(search) AND (\(clause))", binds: binds)
        }
    }

    /// One predicate per searched column, OR-ed together.
    ///
    /// Non-text columns are cast to text, so "2024" finds a date and "42"
    /// finds an id inside a longer number. An exact match on a numeric
    /// column compares numbers instead, which can use an index. Binary
    /// columns are never searched.
    static func quickSearch(
        _ search: QuickSearch, columns: [ColumnInfo], keyColumns: Set<String> = [],
        engine: DbEngine, bind: (RowValue) -> String
    ) -> String? {
        let term = search.term
        guard !term.isEmpty else { return nil }
        var targets = columns.filter { column in
            if let only = search.column { return column.name == only }
            return ColumnTypeClass(column.dataType) != .binary
        }
        if search.column == nil, !search.includeKeys {
            let searchable = targets.filter { !isKey($0, keyColumns) }
            // A table of nothing but keys still searches them.
            if !searchable.isEmpty { targets = searchable }
        }
        let numeric: RowValue? = Int64(term).map(RowValue.integer)
            ?? (term.contains(".") ? Double(term).map(RowValue.float) : nil)
        // The user's text is literal: escape LIKE's own metacharacters. MySQL
        // treats `\` as a string escape, so the escape character is doubled.
        let escapeClause = engine == .mysql ? #" ESCAPE '\\'"# : #" ESCAPE '\'"#
        let escaped = term.replacingOccurrences(of: #"\"#, with: #"\\"#)
            .replacingOccurrences(of: "%", with: #"\%"#)
            .replacingOccurrences(of: "_", with: #"\_"#)
        let pattern: String? = switch search.match {
        case .contains: "%\(escaped)%"
        case .startsWith: "\(escaped)%"
        case .endsWith: "%\(escaped)"
        case .equals: nil
        }

        // One bind per predicate: MySQL and SQLite number `?` by position,
        // so a placeholder cannot be shared.
        var predicates: [String] = []
        for column in targets {
            let quoted = SQLQuoting.quoteIdentifier(engine, column.name)
            let kind = ColumnTypeClass(column.dataType)
            if search.match == .equals, kind == .numeric {
                guard let numeric else { continue }  // "abc" never equals a number
                predicates.append("\(quoted) = \(bind(numeric))")
                continue
            }
            let text = isPlainText(column.dataType) ? quoted : castToText(quoted, engine: engine)
            if let pattern {
                predicates.append(engine == .postgres
                    ? "\(text) ILIKE \(bind(.text(pattern)))\(escapeClause)"
                    : "LOWER(\(text)) LIKE LOWER(\(bind(.text(pattern))))\(escapeClause)")
            } else {
                predicates.append("LOWER(\(text)) = LOWER(\(bind(.text(term))))")
            }
        }
        guard !predicates.isEmpty else { return "1 = 0" }
        return predicates.count == 1 ? predicates[0] : "(\(predicates.joined(separator: " OR ")))"
    }

    /// Primary keys, foreign keys, and columns named like one (`id`,
    /// `user_id`) even where the database has no constraint to say so.
    static func isKey(_ column: ColumnInfo, _ foreignKeys: Set<String>) -> Bool {
        let name = column.name.lowercased()
        return column.isPrimaryKey || foreignKeys.contains(column.name)
            || name == "id" || name.hasSuffix("_id") || name.hasSuffix("id") && column.name.last?.isUppercase == true
    }

    /// Columns the database can compare to a string as they are. UUIDs and
    /// enums look like text but are their own types: Postgres refuses
    /// `uuid ILIKE text`, so those are cast like numbers and dates.
    static func isPlainText(_ declared: String) -> Bool {
        let t = declared.lowercased()
        if t.hasPrefix("enum") || t.contains("uuid") || t.contains("[]") || t.hasPrefix("_") { return false }
        return t.contains("char") || t.contains("text") || t == "name"
    }

    /// The column's value as text, for searching numbers, dates, UUIDs and
    /// JSON by what they look like.
    static func castToText(_ quoted: String, engine: DbEngine) -> String {
        switch engine {
        case .postgres, .sqlite: "CAST(\(quoted) AS TEXT)"
        case .mysql: "CAST(\(quoted) AS CHAR)"
        case .mssql: "CAST(\(quoted) AS NVARCHAR(MAX))"
        }
    }

    /// Numbers stay numbers for numeric columns — SQL Server in particular
    /// compares `int_col = '10'` by converting, but ordering needs a real
    /// number. Text columns keep text, so `"0123"` matches a varchar.
    static func typedValue(_ text: String, columnType: String?) -> RowValue {
        guard let type = columnType, ColumnTypeClass(type) == .numeric else { return .text(text) }
        if let integer = Int64(text) { return .integer(integer) }
        if let double = Double(text), text.contains(".") { return .float(double) }
        return .text(text)
    }
}

/// A coarse classification of a column's declared type, shared by the filter
/// compiler and the record editor.
public enum ColumnTypeClass: Sendable, Equatable {
    case numeric, boolean, date, time, dateTime, json, binary, text, other

    public init(_ declared: String) {
        let t = declared.lowercased()
        func has(_ words: String...) -> Bool { words.contains { t.contains($0) } }
        if has("interval", "point", "polygon", "range") {
            self = .other
        } else if t.hasPrefix("enum") || has("char", "text", "uuid", "citext", "xml", "name") {
            self = .text
        } else if has("bool", "bit(1)") || t == "bit" {
            self = .boolean
        } else if has("json") {
            self = .json
        } else if has("bytea", "blob", "binary", "image") {
            self = .binary
        } else if has("timestamp", "datetime") {
            self = .dateTime
        } else if t == "date" {
            self = .date
        } else if t.hasPrefix("time") {
            self = .time
        } else if has("int", "serial", "numeric", "decimal", "real", "double", "float", "money", "number") {
            self = .numeric
        } else {
            self = .other
        }
    }
}
