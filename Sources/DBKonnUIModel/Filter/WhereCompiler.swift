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

/// Compiles filter rules into a ``RowFilter``.
///
/// The Rust/TypeScript compiler quoted every value into the SQL text. This
/// one **binds** every value: the fragment contains only quoted identifiers,
/// operators, and placeholders, so no user-typed value is ever part of the SQL
/// — and the result still passes the `WHERE` guard, as a second layer.
public enum WhereCompiler {
    public static func compile(
        _ rules: [FilterRule], engine: DbEngine, columnTypes: [String: String] = [:]
    ) -> RowFilter? {
        var parts: [(sql: String, conjunction: Conjunction)] = []
        var binds: [RowValue] = []

        func bind(_ value: RowValue) -> String {
            binds.append(value)
            return TableQueryBuilder.placeholder(engine: engine, index: binds.count)
        }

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
                if caseInsensitive && engine != .postgres {
                    sql = "LOWER(\(column)) \(negated ? "NOT LIKE" : "LIKE") LOWER(\(pattern))\(escapeClause)"
                } else {
                    sql = "\(column) \(rule.op.rawValue) \(pattern)\(escapeClause)"
                }
            } else {
                let term = rule.value.trimmingCharacters(in: .whitespaces)
                guard !term.isEmpty else { continue }
                sql = "\(column) \(rule.op.rawValue) \(bind(typedValue(term, columnType: type)))"
            }
            parts.append((sql, rule.conjunction))
        }

        guard !parts.isEmpty else { return nil }
        var clause = ""
        for (i, part) in parts.enumerated() {
            clause += part.sql
            if i < parts.count - 1 { clause += " \(part.conjunction.rawValue) " }
        }
        return RowFilter(clause, binds: binds)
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
