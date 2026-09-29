import Foundation

/// Dialect-aware DDL builders for the Structure editor.
///
/// Every identifier emitted here passes through
/// ``SQLQuoting/quoteIdentifier(_:_:)``; values used as `DEFAULT` go through
/// ``SQLQuoting/quoteLiteral(_:_:)`` or a checked allowlist of bare SQL
/// expressions. The one *unquoted* interpolation is the column `data_type`
/// string, which is why ``validDataType(_:)`` exists and is strict.
///
/// This follows the same principle as ``validateDatabaseName(_:)`` — DDL
/// identifiers cannot be bind-parameterized, so a restrictive charset *is* the
/// injection guard.

/// One atomic structure mutation, mirrored by the Structure editor's form.
public enum AlterRequest: Sendable, Equatable {
    case addColumn(name: String, dataType: String, nullable: Bool, defaultValue: String?)
    case dropColumn(name: String)
    case renameColumn(oldName: String, newName: String)
    case createIndex(name: String, columns: [String], unique: Bool)
    case dropIndex(name: String)

    public var operationName: String {
        switch self {
        case .addColumn: "Add column"
        case .dropColumn: "Drop column"
        case .renameColumn: "Rename column"
        case .createIndex: "Create index"
        case .dropIndex: "Drop index"
        }
    }
}

public enum AlterBuilder {
    // MARK: - Identifier guards

    /// Charset guard for *new* identifiers (added columns, renamed columns, new
    /// indexes). DDL identifiers cannot be bind-parameterized, and SQL Server's
    /// `sp_rename` takes a plain dotted string rather than a bracket-escaped
    /// identifier — a clean, restrictive charset is the only safe option.
    public static func validateDDLIdentifier(_ name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            throw DBKonnError.query("Identifier cannot be empty")
        }
        if name.count > 63 {
            throw DBKonnError.query("Identifier is too long (max 63 characters)")
        }
        if !name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) || $0 == "_" }) {
            throw DBKonnError.query(
                "Identifiers may only contain letters, numbers, and underscores"
            )
        }
        if let first = name.first, first.isNumber {
            throw DBKonnError.query("Identifiers cannot start with a number")
        }
    }

    /// Validates a user-supplied *database* name before it is interpolated into
    /// a `CREATE DATABASE` statement. Same reasoning as
    /// ``validateDDLIdentifier(_:)`` — this charset is the injection guard, not
    /// just UX.
    public static func validateDatabaseName(_ name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            throw DBKonnError.driver("Database name cannot be empty")
        }
        if name.count > 63 {
            throw DBKonnError.driver("Database name is too long (max 63 characters)")
        }
        if !name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) || $0 == "_" }) {
            throw DBKonnError.driver(
                "Database name may only contain letters, numbers, and underscores"
            )
        }
        if let first = name.first, first.isNumber {
            throw DBKonnError.driver("Database name cannot start with a number")
        }
    }

    /// The type string in `ADD COLUMN` is interpolated *unquoted*, so it must
    /// never let quotes, semicolons, comment markers, or backslashes through.
    /// Enum-style `('a','b')` payloads still pass.
    public static func validDataType(_ type: String) -> Bool {
        let t = type.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.count > 64 { return false }
        for forbidden in ["--", "/*", "*/", ";", "\\", "`", "\""] where t.contains(forbidden) {
            return false
        }
        let allowed: Set<Character> = [
            "_", " ", "(", ")", ",", ".", "[", "]", "'",
        ]
        return t.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) || allowed.contains($0) }
    }

    /// Bare SQL expressions allowed as an *unquoted* `DEFAULT`. Everything else
    /// is treated as a string literal.
    private static let rawDefaults: Set<String> = [
        "CURRENT_TIMESTAMP", "CURRENT_DATE", "CURRENT_TIME", "LOCALTIMESTAMP",
        "LOCALTIME", "CURRENT_USER", "SESSION_USER", "SYSTEM_USER", "CURRENT_ROLE",
        "TRUE", "FALSE", "NOW", "NOW()", "SYSDATE", "GETDATE", "GETDATE()",
        "SYS_GUID()", "UUID", "UUID()", "GEN_RANDOM_UUID()", "NEWID", "NEWID()",
        "RANDOM()", "RAND()",
    ]

    private static func renderDefault(_ engine: DbEngine, _ value: String) -> String {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.uppercased() == "NULL" { return "" }
        let upper = v.uppercased()
        let isPlain = upper.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber) || "_() ".contains($0)
        }
        if isPlain, rawDefaults.contains(upper) || upper.contains("CURRENT_") {
            return v
        }
        return SQLQuoting.quoteLiteral(engine, v)
    }

    private static func qualified(_ engine: DbEngine, _ schema: String?, _ table: String) -> String {
        guard let schema, !schema.isEmpty else {
            return SQLQuoting.quoteIdentifier(engine, table)
        }
        return
            "\(SQLQuoting.quoteIdentifier(engine, schema)).\(SQLQuoting.quoteIdentifier(engine, table))"
    }

    // MARK: - Statement building

    /// Assemble the `ALTER` statement for `request` against `engine`.
    ///
    /// - Returns: the SQL to run. The driver returns it to the UI as the
    ///   confirmation message, so it doubles as transparency about what changed.
    public static func buildAlterSQL(
        engine: DbEngine,
        schema: String?,
        table: String,
        request: AlterRequest
    ) throws -> String {
        if table.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DBKonnError.query("Table name cannot be empty")
        }
        let tbl = qualified(engine, schema, table)

        switch request {
        case .addColumn(let name, let dataType, let nullable, let defaultValue):
            try validateDDLIdentifier(name)
            let type = dataType.trimmingCharacters(in: .whitespacesAndNewlines)
            guard validDataType(type) else {
                throw DBKonnError.query(
                    """
                    Data type may only contain letters, numbers, spaces, commas, \
                    parentheses, and dots (e.g. VARCHAR(255), NUMERIC(10,2))
                    """
                )
            }
            let nameQ = SQLQuoting.quoteIdentifier(engine, name)
            var sql =
                engine == .mssql
                ? "ALTER TABLE \(tbl) ADD \(nameQ) \(type)"
                : "ALTER TABLE \(tbl) ADD COLUMN \(nameQ) \(type)"
            if let defaultValue {
                let rendered = renderDefault(engine, defaultValue)
                if !rendered.isEmpty {
                    sql += " DEFAULT \(rendered)"
                }
            }
            sql += nullable ? " NULL" : " NOT NULL"
            return sql

        case .dropColumn(let name):
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw DBKonnError.query("Column name cannot be empty")
            }
            return "ALTER TABLE \(tbl) DROP COLUMN \(SQLQuoting.quoteIdentifier(engine, name))"

        case .renameColumn(let oldName, let newName):
            try validateDDLIdentifier(newName)
            if oldName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw DBKonnError.query("Old column name cannot be empty")
            }
            switch engine {
            case .mssql:
                // `sp_rename` takes a dotted *string*, not bracket-escaped
                // identifiers — only doubling the literal quotes is needed.
                let path: String
                if let schema, !schema.isEmpty {
                    path = "\(schema).\(table).\(oldName)"
                } else {
                    path = "\(table).\(oldName)"
                }
                let obj = path.replacingOccurrences(of: "'", with: "''")
                let new = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "'", with: "''")
                return "EXEC sp_rename N'\(obj)', N'\(new)', 'COLUMN'"
            case .postgres, .mysql, .sqlite:
                return
                    "ALTER TABLE \(tbl) RENAME COLUMN \(SQLQuoting.quoteIdentifier(engine, oldName)) TO \(SQLQuoting.quoteIdentifier(engine, newName))"
            }

        case .createIndex(let name, let columns, let unique):
            try validateDDLIdentifier(name)
            guard !columns.isEmpty else {
                throw DBKonnError.query("An index needs at least one column")
            }
            let cols = try columns.map { c -> String in
                let c = c.trimmingCharacters(in: .whitespacesAndNewlines)
                if c.isEmpty { throw DBKonnError.query("Index column cannot be empty") }
                return SQLQuoting.quoteIdentifier(engine, c)
            }.joined(separator: ", ")
            let u = unique ? "UNIQUE " : ""
            return
                "CREATE \(u)INDEX \(SQLQuoting.quoteIdentifier(engine, name)) ON \(tbl) (\(cols))"

        case .dropIndex(let name):
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw DBKonnError.query("Index name cannot be empty")
            }
            let nameQ = SQLQuoting.quoteIdentifier(engine, name)
            switch engine {
            case .mysql:
                return "ALTER TABLE \(tbl) DROP INDEX \(nameQ)"
            case .mssql:
                return "DROP INDEX \(nameQ) ON \(tbl)"
            case .postgres:
                guard let schema, !schema.isEmpty else { return "DROP INDEX \(nameQ)" }
                return
                    "DROP INDEX \(SQLQuoting.quoteIdentifier(engine, schema)).\(nameQ)"
            case .sqlite:
                return "DROP INDEX \(nameQ)"
            }
        }
    }
}

/// Parse MySQL `COLUMN_TYPE` values like `enum('a','b')` or `enum('a''quote')`.
public enum MySQLEnumParser {
    public static func parseEnumType(_ columnType: String) -> [String]? {
        let trimmed = columnType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("enum(") else { return nil }

        guard let open = trimmed.firstIndex(of: "("),
              let close = trimmed.lastIndex(of: ")")
        else { return nil }
        guard close > open else { return nil }

        let inner = trimmed[trimmed.index(after: open)..<close]
        var values: [String] = []
        let chars = Array(inner)
        var i = 0

        while i < chars.count {
            while i < chars.count, chars[i] == " " || chars[i] == "," || chars[i] == "\t" {
                i += 1
            }
            guard i < chars.count, chars[i] == "'" else { break }
            i += 1

            var value = ""
            while i < chars.count {
                let c = chars[i]
                if c == "'" {
                    if i + 1 < chars.count, chars[i + 1] == "'" {
                        value.append("'")
                        i += 2
                    } else {
                        i += 1
                        break
                    }
                } else {
                    value.append(c)
                    i += 1
                }
            }
            values.append(value)
        }

        return values.isEmpty ? nil : values
    }
}
