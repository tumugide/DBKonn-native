import DBKonnCore
import Foundation

/// One entry in the completion list.
public struct SQLSuggestion: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case keyword, function, table, view, column, schema
    }

    public var kind: Kind
    /// What the list shows.
    public var label: String
    /// What replaces the partial word on accept, already dialect-quoted.
    public var insert: String
    public var detail: String
    public var score: Int

    public var id: String { "\(kind)|\(insert)|\(detail)" }

    public init(kind: Kind, label: String, insert: String, detail: String = "", score: Int = 0) {
        self.kind = kind
        self.label = label
        self.insert = insert
        self.detail = detail
        self.score = score
    }
}

/// A table whose columns are (or need to be) cached.
public struct SQLTableKey: Sendable, Hashable {
    public var schema: String
    public var name: String

    public init(schema: String, name: String) {
        self.schema = schema
        self.name = name
    }
}

/// The cached schema knowledge completion draws on. Anything absent is
/// reported back in ``SQLCompletionResult`` so the caller can fetch it.
public struct SQLCompletionMetadata: Sendable {
    public var engine: DbEngine
    /// The schema (MySQL: database) queries run against.
    public var selectedSchema: String?
    public var schemas: [String]
    /// Objects per schema name. Engines without schemas use the key `""`.
    public var tables: [String: [TableInfo]]
    public var columns: [SQLTableKey: [ColumnInfo]]

    public init(
        engine: DbEngine, selectedSchema: String? = nil, schemas: [String] = [],
        tables: [String: [TableInfo]] = [:], columns: [SQLTableKey: [ColumnInfo]] = [:]
    ) {
        self.engine = engine
        self.selectedSchema = selectedSchema
        self.schemas = schemas
        self.tables = tables
        self.columns = columns
    }

    /// The tables of `schema`, matched case-insensitively.
    func tableList(inSchema schema: String) -> (name: String, tables: [TableInfo])? {
        if let exact = tables[schema] { return (schema, exact) }
        guard let key = tables.keys.first(where: { $0.caseInsensitiveCompare(schema) == .orderedSame })
        else { return nil }
        return (key, tables[key] ?? [])
    }

    /// The key under which `selectedSchema`'s tables live.
    var selectedKey: String {
        if let selectedSchema, tables[selectedSchema] != nil { return selectedSchema }
        return selectedSchema ?? ""
    }
}

public struct SQLCompletionResult: Sendable, Equatable {
    public var suggestions: [SQLSuggestion]
    /// Tables whose columns would improve the answer but are not cached.
    public var missingColumns: [SQLTableKey]
    /// Schemas whose object lists would improve the answer but are not cached.
    public var missingSchemas: [String]
}

public enum SQLCompletionEngine {
    public static let maxSuggestions = 60

    public static func suggest(
        _ context: SQLCompletionContext, metadata: SQLCompletionMetadata
    ) -> SQLCompletionResult {
        var out: [SQLSuggestion] = []
        var missingColumns: [SQLTableKey] = []
        var missingSchemas: [String] = []
        let engine = metadata.engine

        func quoted(_ name: String) -> String {
            identifierText(name, engine: engine, forceQuote: context.isQuoted)
        }

        func addColumns(of key: SQLTableKey, qualifier: String?, prefixWithQualifier: Bool) {
            guard let columns = metadata.columns[key] else {
                if !missingColumns.contains(key) { missingColumns.append(key) }
                return
            }
            for column in columns {
                let text = quoted(column.name)
                out.append(SQLSuggestion(
                    kind: .column, label: column.name,
                    insert: prefixWithQualifier && qualifier != nil ? "\(qualifier!).\(text)" : text,
                    detail: [column.dataType, qualifier].compactMap { $0 }.joined(separator: " · ")))
            }
        }

        func addTables(inSchema schema: String, qualify: Bool) {
            guard let list = metadata.tableList(inSchema: schema) else {
                if !missingSchemas.contains(schema) { missingSchemas.append(schema) }
                return
            }
            for table in list.tables {
                let isView = table.tableType.contains("view")
                guard table.isBrowsable || isView else { continue }
                let name = quoted(table.name)
                let insert = qualify ? "\(quoted(list.name)).\(name)" : name
                out.append(SQLSuggestion(
                    kind: isView ? .view : .table, label: table.name, insert: insert,
                    detail: qualify ? "\(isView ? "view" : "table") · \(list.name)" : (isView ? "view" : "table")))
            }
        }

        switch context.kind {
        case .none:
            break

        case .keyword:
            out += keywordSuggestions(engine: engine)

        case .tableName:
            addTables(inSchema: metadata.selectedKey, qualify: false)
            if engine != .sqlite {
                for schema in metadata.schemas where schema.caseInsensitiveCompare(metadata.selectedKey) != .orderedSame {
                    out.append(SQLSuggestion(
                        kind: .schema, label: schema, insert: quoted(schema) + ".", detail: "schema"))
                }
                // Other schemas already fetched: offer their objects qualified.
                for key in metadata.tables.keys.sorted()
                where key.caseInsensitiveCompare(metadata.selectedKey) != .orderedSame && !key.isEmpty {
                    addTables(inSchema: key, qualify: true)
                }
            }

        case .expression:
            for ref in context.tables {
                guard let key = resolve(ref, in: metadata, missingSchemas: &missingSchemas) else { continue }
                addColumns(of: key, qualifier: ref.qualifier, prefixWithQualifier: false)
            }
            // A column name two tables share is inserted qualified.
            out = qualifyAmbiguousColumns(out, engine: engine, isQuoted: context.isQuoted)
            out += functionSuggestions(engine: engine)
            out += keywordSuggestions(engine: engine)

        case .qualified(let path):
            if path.count >= 2 {
                let schema = path[path.count - 2]
                let name = path[path.count - 1]
                if let key = tableKey(named: name, inSchema: schema, metadata: metadata, missingSchemas: &missingSchemas) {
                    addColumns(of: key, qualifier: name, prefixWithQualifier: false)
                }
            } else if let q = path.first {
                let ref = context.tables.first(where: { $0.alias?.caseInsensitiveCompare(q) == .orderedSame })
                    ?? context.tables.first(where: {
                        $0.alias == nil && $0.name.caseInsensitiveCompare(q) == .orderedSame })
                if let ref, let key = resolve(ref, in: metadata, missingSchemas: &missingSchemas) {
                    addColumns(of: key, qualifier: ref.qualifier, prefixWithQualifier: false)
                } else if engine != .sqlite,
                    let schema = metadata.schemas.first(where: { $0.caseInsensitiveCompare(q) == .orderedSame })
                {
                    // `FROM audit.` — the reference parsed as a table named
                    // `audit`, which is really the schema being typed.
                    addTables(inSchema: schema, qualify: false)
                } else if let key = tableKey(named: q, inSchema: nil, metadata: metadata, missingSchemas: &missingSchemas) {
                    addColumns(of: key, qualifier: q, prefixWithQualifier: false)
                }
            }
        }

        let ranked = rank(out, prefix: context.prefix, kind: context.kind)
        return SQLCompletionResult(
            suggestions: ranked, missingColumns: missingColumns, missingSchemas: missingSchemas)
    }

    // MARK: - Resolution

    /// Find the table behind a reference. Unqualified names are looked up in
    /// the selected schema first, then in every other cached schema.
    static func resolve(
        _ ref: SQLTableReference, in metadata: SQLCompletionMetadata, missingSchemas: inout [String]
    ) -> SQLTableKey? {
        tableKey(named: ref.name, inSchema: ref.schema, metadata: metadata, missingSchemas: &missingSchemas)
    }

    static func tableKey(
        named name: String, inSchema schema: String?, metadata: SQLCompletionMetadata,
        missingSchemas: inout [String]
    ) -> SQLTableKey? {
        func find(in list: (name: String, tables: [TableInfo])) -> SQLTableKey? {
            guard let table = list.tables.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
            else { return nil }
            return SQLTableKey(schema: table.schema.isEmpty ? list.name : table.schema, name: table.name)
        }
        if let schema {
            guard let list = metadata.tableList(inSchema: schema) else {
                if !missingSchemas.contains(schema) { missingSchemas.append(schema) }
                return nil
            }
            return find(in: list)
        }
        if let list = metadata.tableList(inSchema: metadata.selectedKey), let key = find(in: list) { return key }
        for key in metadata.tables.keys.sorted() {
            if let list = metadata.tableList(inSchema: key), let found = find(in: list) { return found }
        }
        return nil
    }

    // MARK: - Ranking and matching

    static func rank(_ items: [SQLSuggestion], prefix: String, kind: SQLCompletionKind) -> [SQLSuggestion] {
        let lowered = prefix.lowercased()
        var scored: [SQLSuggestion] = []
        var seen = Set<String>()
        for var item in items {
            guard let match = matchScore(lowered, item.label) else { continue }
            // Offering exactly what is already typed is noise.
            if !lowered.isEmpty, item.label.lowercased() == lowered, item.kind != .column { continue }
            let group: Int
            switch item.kind {
            case .column: group = 40
            case .table, .view: group = 40
            case .schema: group = 20
            case .function: group = 10
            case .keyword: group = 0
            }
            item.score = match + group
            item.insert = adaptCase(item, prefix: prefix)
            guard seen.insert(item.id).inserted else { continue }
            scored.append(item)
        }
        scored.sort {
            $0.score != $1.score ? $0.score > $1.score
                : $0.label.caseInsensitiveCompare($1.label) == .orderedAscending
        }
        return Array(scored.prefix(maxSuggestions))
    }

    /// Prefix beats word-start beats substring. `nil` when it does not match.
    static func matchScore(_ prefix: String, _ candidate: String) -> Int? {
        if prefix.isEmpty { return 0 }
        let c = candidate.lowercased()
        if c.hasPrefix(prefix) { return 100 - min(c.count - prefix.count, 50) }
        // After an underscore or a space: `user_id` matches `id`.
        for separator in ["_", " "] where c.contains(separator + prefix) { return 60 }
        if c.contains(prefix) { return 30 }
        return nil
    }

    /// Keywords and functions take the case the user is typing in.
    private static func adaptCase(_ item: SQLSuggestion, prefix: String) -> String {
        switch item.kind {
        case .keyword:
            return !prefix.isEmpty && prefix == prefix.lowercased() ? item.insert.lowercased() : item.insert
        case .function:
            return !prefix.isEmpty && prefix != prefix.lowercased() ? item.insert.uppercased() : item.insert.lowercased()
        default:
            return item.insert
        }
    }

    private static func qualifyAmbiguousColumns(
        _ items: [SQLSuggestion], engine: DbEngine, isQuoted: Bool
    ) -> [SQLSuggestion] {
        var counts: [String: Int] = [:]
        for item in items where item.kind == .column { counts[item.label.lowercased(), default: 0] += 1 }
        return items.map { item in
            guard item.kind == .column, counts[item.label.lowercased(), default: 0] > 1,
                  let qualifier = item.detail.split(separator: "·").last.map({ $0.trimmingCharacters(in: .whitespaces) }),
                  !qualifier.isEmpty
            else { return item }
            var copy = item
            copy.insert = identifierText(qualifier, engine: engine, forceQuote: false) + "." + item.insert
            return copy
        }
    }

    // MARK: - Identifier quoting

    /// `name` as it should be typed: bare when it can be, quoted with the
    /// dialect's delimiters when it contains odd characters, is a reserved
    /// word, or (Postgres) has upper-case letters the server would fold.
    public static func identifierText(_ name: String, engine: DbEngine, forceQuote: Bool) -> String {
        if forceQuote || needsQuoting(name, engine: engine) {
            return SQLQuoting.quoteIdentifier(engine, name)
        }
        return name
    }

    public static func needsQuoting(_ name: String, engine: DbEngine) -> Bool {
        guard let first = name.unicodeScalars.first,
              first.isASCII, first.properties.isAlphabetic || first == "_"
        else { return true }
        for scalar in name.unicodeScalars {
            let ok = scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(Character(scalar))
                || scalar == "_" || scalar == "$")
            if !ok { return true }
        }
        if engine == .postgres, name != name.lowercased() { return true }
        // A reserved word does not tokenize as a plain identifier.
        let tokens = SQLTokenizer(dialect: engine).tokenize(name).filter { $0.kind != .endOfInput }
        return !(tokens.count == 1 && tokens[0].kind == .identifier)
    }

    // MARK: - Catalogs

    static func keywordSuggestions(engine: DbEngine) -> [SQLSuggestion] {
        SQLCompletionCatalog.keywords(for: engine).map {
            SQLSuggestion(kind: .keyword, label: $0, insert: $0, detail: "keyword")
        }
    }

    static func functionSuggestions(engine: DbEngine) -> [SQLSuggestion] {
        SQLCompletionCatalog.functions(for: engine).map {
            SQLSuggestion(kind: .function, label: $0, insert: $0 + "(", detail: "function")
        }
    }
}

public enum SQLCompletionCatalog {
    public static func keywords(for engine: DbEngine) -> [String] {
        let common = [
            "SELECT", "FROM", "WHERE", "GROUP BY", "ORDER BY", "HAVING", "LIMIT", "OFFSET", "JOIN",
            "LEFT JOIN", "RIGHT JOIN", "INNER JOIN", "CROSS JOIN", "FULL JOIN", "ON", "USING", "AND", "OR",
            "NOT", "NULL", "IS NULL", "IS NOT NULL", "INSERT INTO", "VALUES", "UPDATE", "SET", "DELETE FROM",
            "CREATE TABLE", "ALTER TABLE", "DROP TABLE", "CREATE INDEX", "DISTINCT", "AS", "IN", "LIKE",
            "BETWEEN", "CASE", "WHEN", "THEN", "ELSE", "END", "UNION", "UNION ALL", "EXISTS", "WITH",
            "ASC", "DESC", "BEGIN", "COMMIT", "ROLLBACK", "EXPLAIN", "TRUE", "FALSE", "ALL", "ANY",
        ]
        switch engine {
        case .postgres:
            return common + ["ILIKE", "RETURNING", "ON CONFLICT", "DO NOTHING", "DO UPDATE SET", "LATERAL",
                             "FETCH FIRST", "TRUNCATE", "ANALYZE", "VACUUM"]
        case .mysql:
            return common + ["SHOW TABLES", "SHOW DATABASES", "DESCRIBE", "USE", "ON DUPLICATE KEY UPDATE",
                             "REPLACE INTO", "STRAIGHT_JOIN", "TRUNCATE"]
        case .sqlite:
            return common + ["PRAGMA", "GLOB", "INSERT OR REPLACE INTO", "VACUUM", "WITHOUT ROWID", "AUTOINCREMENT"]
        case .mssql:
            return common + ["TOP", "OUTPUT", "CROSS APPLY", "OUTER APPLY", "OFFSET ROWS", "FETCH NEXT",
                             "ROWS ONLY", "EXEC", "GO", "USE", "TRUNCATE TABLE"]
        }
    }

    public static func functions(for engine: DbEngine) -> [String] {
        let common = [
            "COUNT", "SUM", "AVG", "MIN", "MAX", "COALESCE", "NULLIF", "CAST", "LOWER", "UPPER", "LENGTH",
            "SUBSTRING", "TRIM", "LTRIM", "RTRIM", "REPLACE", "ROUND", "ABS", "CEIL", "FLOOR", "CONCAT",
            "ROW_NUMBER", "RANK", "DENSE_RANK", "LAG", "LEAD", "FIRST_VALUE", "LAST_VALUE",
        ]
        switch engine {
        case .postgres:
            return common + ["NOW", "CURRENT_DATE", "CURRENT_TIMESTAMP", "DATE_TRUNC", "EXTRACT", "TO_CHAR",
                             "TO_DATE", "TO_TIMESTAMP", "AGE", "ARRAY_AGG", "STRING_AGG", "UNNEST",
                             "GENERATE_SERIES", "JSONB_BUILD_OBJECT", "JSONB_AGG", "JSON_AGG", "JSONB_EXTRACT_PATH_TEXT",
                             "REGEXP_REPLACE", "SPLIT_PART", "POSITION", "GREATEST", "LEAST", "RANDOM",
                             "GEN_RANDOM_UUID", "PG_SIZE_PRETTY", "PG_TOTAL_RELATION_SIZE"]
        case .mysql:
            return common + ["NOW", "CURDATE", "CURRENT_TIMESTAMP", "IFNULL", "IF", "DATE_FORMAT", "DATE_ADD",
                             "DATE_SUB", "DATEDIFF", "TIMESTAMPDIFF", "GROUP_CONCAT", "CONCAT_WS", "JSON_EXTRACT",
                             "JSON_OBJECT", "JSON_ARRAYAGG", "FIND_IN_SET", "UUID", "RAND", "GREATEST", "LEAST"]
        case .sqlite:
            return common + ["IFNULL", "IIF", "DATE", "TIME", "DATETIME", "STRFTIME", "JULIANDAY", "SUBSTR",
                             "INSTR", "GROUP_CONCAT", "JSON_EXTRACT", "JSON_OBJECT", "RANDOM", "TYPEOF",
                             "TOTAL", "CURRENT_TIMESTAMP"]
        case .mssql:
            return common + ["GETDATE", "SYSDATETIME", "ISNULL", "LEN", "DATEADD", "DATEDIFF", "DATEPART",
                             "FORMAT", "CONVERT", "TRY_CONVERT", "STRING_AGG", "STRING_SPLIT", "NEWID", "IIF",
                             "CHARINDEX", "STUFF", "OBJECT_ID", "SCOPE_IDENTITY"]
        }
    }
}
