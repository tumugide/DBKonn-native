import DBKonnCore
import Foundation

/// Writes the SQL that would turn a diff's target into its source. The script
/// is for a person to read and run; nothing here executes it.
public enum SchemaMigration {
    /// `nil` when the two sides are different engines: their types and DDL do
    /// not translate.
    ///
    /// Statements that destroy data (`DROP TABLE`, `DROP COLUMN`) are
    /// commented out unless `includeDrops` is set.
    public static func script(_ diff: SchemaDiff, includeDrops: Bool = false) -> String? {
        let engine = diff.target.engine
        guard diff.source.engine == engine else { return nil }
        var w = Writer(engine: engine, source: diff.source, target: diff.target)
        let sources = Dictionary(diff.source.tables.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let targets = Dictionary(diff.target.tables.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })

        for item in diff.items {
            if item.details == ["view"] {
                w.notes.append(item.kind == .added
                    ? "-- View \(item.table) is missing; copy its CREATE VIEW from the source."
                    : "-- View \(item.table) exists only in the target.")
                continue
            }
            switch item.kind {
            case .added:
                if let table = sources[item.table] { w.create(table) }
            case .removed:
                w.dropTables.append("DROP TABLE \(w.qualified(item.table));")
            case .changed:
                if let a = sources[item.table], let b = targets[item.table] { w.alter(a, b) }
            }
        }

        let destructive = { (lines: [String]) in
            includeDrops ? lines : lines.map { "-- " + $0.replacingOccurrences(of: "\n", with: "\n-- ") }
        }
        let sections: [(String, [String])] = [
            ("Drop foreign keys", w.dropKeys),
            ("New tables", w.createTables),
            ("New columns", w.addColumns),
            ("Changed columns", w.alterColumns),
            ("Drop indexes", w.dropIndexes),
            ("New indexes", w.createIndexes),
            ("New foreign keys", w.addKeys),
            (includeDrops ? "Drop columns" : "Drop columns (commented out: loses data)", destructive(w.dropColumns)),
            (includeDrops ? "Drop tables" : "Drop tables (commented out: loses data)", destructive(w.dropTables)),
            ("Needs a person", w.notes),
        ]
        let body = sections.filter { !$0.1.isEmpty }
            .map { "-- \($0.0)\n" + $0.1.joined(separator: "\n") }
            .joined(separator: "\n\n")
        return body.isEmpty ? "-- Nothing to change.\n" : body + "\n"
    }

    private struct Writer {
        let engine: DbEngine
        let source: SchemaSnapshot
        let target: SchemaSnapshot
        var dropKeys: [String] = [], createTables: [String] = [], addColumns: [String] = []
        var alterColumns: [String] = [], dropIndexes: [String] = [], createIndexes: [String] = []
        var addKeys: [String] = [], dropColumns: [String] = [], dropTables: [String] = [], notes: [String] = []

        func q(_ name: String) -> String { SQLQuoting.quoteIdentifier(engine, name) }

        /// MySQL and SQLite run against the connection's own database, so only
        /// Postgres and SQL Server name the schema.
        func qualified(_ table: String, schema: String? = nil) -> String {
            let schema = schema ?? target.schema
            guard engine == .postgres || engine == .mssql, let schema, !schema.isEmpty else { return q(table) }
            return "\(q(schema)).\(q(table))"
        }

        func list(_ columns: [String]) -> String { columns.map(q).joined(separator: ", ") }

        func defaultClause(_ column: ColumnInfo) -> String? {
            guard var value = SchemaDiff.normalizedDefault(column.defaultValue, schema: source.schema) else { return nil }
            if engine == .mysql {
                // information_schema reports string defaults without quotes.
                let upper = value.uppercased()
                let literal = Double(value) == nil && !value.hasPrefix("'") && !value.hasPrefix("(")
                    && !upper.hasPrefix("CURRENT_TIMESTAMP") && upper != "NULL" && !value.hasPrefix("b'")
                if literal { value = SQLQuoting.quoteLiteral(engine, value) }
            }
            return value
        }

        func definition(_ column: ColumnInfo) -> String {
            var type = SchemaDiff.type(column)
            var def = defaultClause(column)
            // A serial column's sequence doesn't exist on the other side.
            if engine == .postgres, def?.hasPrefix("nextval(") == true {
                let serial = ["smallint": "smallserial", "integer": "serial", "bigint": "bigserial"]
                if let replacement = serial[type] { type = replacement; def = nil }
            }
            var sql = "\(q(column.name)) \(type)"
            if !column.nullable { sql += " NOT NULL" }
            if let def { sql += " DEFAULT \(def)" }
            return sql
        }

        func references(_ key: ForeignKeyInfo) -> String {
            // A key into the source's own schema points into the target's.
            let own = key.foreignSchema.isEmpty || key.foreignSchema == source.schema
            return "FOREIGN KEY (\(list(key.localColumns))) REFERENCES "
                + "\(qualified(key.foreignTable, schema: own ? nil : key.foreignSchema)) (\(list(key.foreignColumns)))"
        }

        mutating func create(_ table: SchemaSnapshot.Table) {
            var lines = table.columns.map { "  " + definition($0) }
            let pk = table.columns.filter(\.isPrimaryKey).map(\.name)
            if !pk.isEmpty { lines.append("  PRIMARY KEY (\(list(pk)))") }
            // SQLite can only declare foreign keys inside CREATE TABLE.
            if engine == .sqlite { lines += table.foreignKeys.map { "  " + references($0) } }
            createTables.append("CREATE TABLE \(qualified(table.name)) (\n\(lines.joined(separator: ",\n"))\n);")
            for index in table.indexes where !index.isPrimary { createIndex(index, on: table.name) }
            if engine != .sqlite { for key in table.foreignKeys { addKey(key, on: table.name) } }
        }

        mutating func createIndex(_ index: IndexInfo, on table: String) {
            // SQLite refuses its reserved autoindex names.
            let name = index.name.hasPrefix("sqlite_")
                ? "\(table)_\(index.columns.joined(separator: "_"))_key" : index.name
            createIndexes.append(
                "CREATE \(index.isUnique ? "UNIQUE " : "")INDEX \(q(name)) ON \(qualified(table)) (\(list(index.columns)));")
        }

        mutating func addKey(_ key: ForeignKeyInfo, on table: String) {
            addKeys.append("ALTER TABLE \(qualified(table)) ADD CONSTRAINT \(q(key.name)) \(references(key));")
        }

        mutating func alter(_ a: SchemaSnapshot.Table, _ b: SchemaSnapshot.Table) {
            let table = qualified(a.name)
            let theirs = Dictionary(b.columns.map { ($0.name, $0) }, uniquingKeysWith: { x, _ in x })
            for column in a.columns {
                guard let old = theirs[column.name] else {
                    let add = engine == .mssql ? "ADD" : "ADD COLUMN"
                    addColumns.append("ALTER TABLE \(table) \(add) \(definition(column));")
                    if !column.nullable, column.defaultValue == nil {
                        notes.append("-- \(a.name).\(column.name) is NOT NULL with no default: adding it fails if the table has rows.")
                    }
                    continue
                }
                let changes = SchemaDiff.columnChanges(
                    column, old, sourceSchema: source.schema, targetSchema: target.schema)
                if !changes.isEmpty { alter(column, from: old, in: a.name, changes: changes) }
            }
            let ours = Set(a.columns.map(\.name))
            for column in b.columns where !ours.contains(column.name) {
                dropColumns.append("ALTER TABLE \(table) DROP COLUMN \(q(column.name));")
            }
            if a.columns.filter(\.isPrimaryKey).map(\.name) != b.columns.filter(\.isPrimaryKey).map(\.name) {
                notes.append("-- \(a.name): the primary key differs. Change it by hand.")
            }

            let wanted = a.indexes.filter { !$0.isPrimary }, have = b.indexes.filter { !$0.isPrimary }
            let wantedSignatures = Set(wanted.map(SchemaDiff.signature))
            let haveSignatures = Set(have.map(SchemaDiff.signature))
            for index in have where !wantedSignatures.contains(SchemaDiff.signature(index)) {
                switch engine {
                case .mysql, .mssql: dropIndexes.append("DROP INDEX \(q(index.name)) ON \(table);")
                case .postgres, .sqlite:
                    // If it backs a UNIQUE constraint, drop the constraint instead.
                    dropIndexes.append("DROP INDEX \(qualified(index.name));")
                }
            }
            for index in wanted where !haveSignatures.contains(SchemaDiff.signature(index)) {
                createIndex(index, on: a.name)
            }

            let wantedKeys = Set(a.foreignKeys.map { SchemaDiff.signature($0, schema: source.schema) })
            let haveKeys = Set(b.foreignKeys.map { SchemaDiff.signature($0, schema: target.schema) })
            let missing = a.foreignKeys.filter { !haveKeys.contains(SchemaDiff.signature($0, schema: source.schema)) }
            let extra = b.foreignKeys.filter { !wantedKeys.contains(SchemaDiff.signature($0, schema: target.schema)) }
            if engine == .sqlite {
                if !missing.isEmpty || !extra.isEmpty {
                    notes.append("-- \(a.name): foreign keys differ. SQLite needs the table rebuilt for that.")
                }
                return
            }
            for key in extra {
                let drop = engine == .mysql ? "DROP FOREIGN KEY" : "DROP CONSTRAINT"
                dropKeys.append("ALTER TABLE \(table) \(drop) \(q(key.name));")
            }
            for key in missing { addKey(key, on: a.name) }
        }

        mutating func alter(_ new: ColumnInfo, from old: ColumnInfo, in name: String, changes: [String]) {
            let table = qualified(name), column = q(new.name)
            let typeChanged = SchemaDiff.type(new).lowercased() != SchemaDiff.type(old).lowercased()
            let newDefault = SchemaDiff.normalizedDefault(new.defaultValue, schema: source.schema)
            let defaultChanged = newDefault != SchemaDiff.normalizedDefault(old.defaultValue, schema: target.schema)
            switch engine {
            case .postgres:
                let prefix = "ALTER TABLE \(table) ALTER COLUMN \(column)"
                if typeChanged {
                    alterColumns.append("\(prefix) TYPE \(SchemaDiff.type(new)) USING \(column)::\(SchemaDiff.type(new));")
                }
                if new.nullable != old.nullable { alterColumns.append("\(prefix) \(new.nullable ? "DROP" : "SET") NOT NULL;") }
                if defaultChanged {
                    alterColumns.append("\(prefix) \(defaultClause(new).map { "SET DEFAULT \($0)" } ?? "DROP DEFAULT");")
                }
            case .mysql:
                alterColumns.append("ALTER TABLE \(table) MODIFY COLUMN \(definition(new));")
            case .mssql:
                if typeChanged || new.nullable != old.nullable {
                    alterColumns.append(
                        "ALTER TABLE \(table) ALTER COLUMN \(column) \(SchemaDiff.type(new)) \(new.nullable ? "NULL" : "NOT NULL");")
                }
                if defaultChanged {
                    notes.append("-- \(name).\(new.name): default should be \(newDefault ?? "none"). SQL Server defaults are named constraints; change it by hand.")
                }
            case .sqlite:
                notes.append("-- \(name).\(new.name): \(changes.joined(separator: ", ")). SQLite needs the table rebuilt for that.")
            }
            if new.enumValues != old.enumValues, engine == .postgres {
                notes.append("-- \(name).\(new.name): enum values differ. Change the type with ALTER TYPE.")
            }
        }
    }
}
