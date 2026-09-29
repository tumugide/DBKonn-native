import Foundation

/// Per-dialect reserved-word sets.
///
/// The tokenizer needs these for syntax highlighting; the parser needs them to
/// tell a keyword from an identifier. The union is deliberately generous — a
/// word being classified as a keyword only prevents it being used as a bare
/// identifier, and all four engines reject reserved words as unquoted
/// identifiers anyway.
enum SQLKeywords {
    /// Words reserved in every dialect DBKonn supports.
    static let common: Set<String> = [
        "all", "alter", "and", "any", "as", "asc", "begin", "between", "by", "call",
        "case", "cast", "check", "collate", "column", "commit", "constraint", "create",
        "cross", "current", "database", "default", "delete", "desc", "describe",
        "distinct", "drop", "else", "end", "except", "exists", "explain", "false",
        "fetch", "for", "foreign", "from", "full", "grant", "group", "having", "if",
        "in", "index", "inner", "insert", "intersect", "into", "is", "join", "key",
        "left", "like", "limit", "merge", "natural", "not", "null", "offset", "on",
        "only", "or", "order", "outer", "over", "partition", "primary", "references",
        "replace", "right", "rollback", "row", "rows", "savepoint", "select", "set",
        "some", "table", "then", "to", "transaction", "truncate", "true", "union",
        "unique", "unknown", "update", "using", "values", "view", "when", "where",
        "window", "with",
    ]

    /// Postgres-only reserved words.
    static let postgres: Set<String> = [
        "analyze", "array", "asymmetric", "both", "by", "collation", "concurrently",
        "current_catalog", "current_role", "current_schema", "current_user",
        "deallocate", "do", "ilike", "initially", "lateral", "limit", "localtime",
        "localtimestamp", "offset", "placing", "returning", "session_user", "symmetric",
        "variadic", "verbose",
    ]

    /// MySQL / MariaDB-only reserved words.
    static let mysql: Set<String> = [
        "analyze", "asensitive", "binary", "blob", "call", "cascade", "condition",
        "continue", "convert", "cursor", "database", "databases", "day_hour",
        "day_microsecond", "day_minute", "day_second", "dec", "decimal", "declare",
        "delayed", "deterministic", "distinctrow", "div", "double", "dual", "else",
        "elseif", "enclosed", "escaped", "exit", "explain", "float", "float4",
        "float8", "force", "fulltext", "generated", "get", "high_priority", "hour_microsecond",
        "hour_minute", "hour_second", "ignore", "index", "infile", "inout", "insensitive",
        "int", "int1", "int2", "int3", "int4", "int8", "integer", "interval", "io_after_gtids",
        "io_before_gtids", "iterate", "keys", "kill", "leave", "lines", "linear", "load",
        "localtime", "localtimestamp", "lock", "long", "longblob", "longtext", "loop",
        "low_priority", "master_bind", "master_ssl_verify_server_cert", "match",
        "maxvalue", "mediumblob", "mediumint", "mediumtext", "middleint", "minute_microsecond",
        "minute_second", "mod", "modifies", "no_write_to_binlog", "numeric", "optimize",
        "optimizer_costs", "option", "optionally", "out", "outfile", "purge", "range",
        "read", "reads", "read_write", "real", "regexp", "release", "rename", "repeat",
        "replace", "require", "resignal", "restrict", "return", "rlike", "second_microsecond",
        "sensitive", "separator", "show", "signal", "smallint", "spatial", "specific",
        "sql", "sqlexception", "sqlstate", "sqlwarning", "sql_big_result",
        "sql_calc_found_rows", "sql_small_result", "ssl", "starting", "stored",
        "straight_join", "terminated", "tinyblob", "tinyint", "tinytext", "trailing",
        "undo", "unlock", "unsigned", "use", "utc_date", "utc_time", "utc_timestamp",
        "varbinary", "varchar", "varcharacter", "varying", "while", "write", "xor",
        "year_month", "zerofill",
    ]

    /// SQLite-only reserved words.
    static let sqlite: Set<String> = [
        "abort", "action", "add", "after", "attach", "auto_increment", "before",
        "begin", "conflict", "database", "deferrable", "deferred", "detach", "each",
        "exclusive", "fail", "glob", "if", "ignore", "immediate", "index", "indexed",
        "initially", "instead", "key", "kill", "match", "natural", "no", "not", "of",
        "offset", "plan", "pragma", "query", "raise", "recursive", "regexp", "reindex",
        "rename", "replace", "restrict", "rollback", "row", "savepoint", "temp",
        "temporary", "trigger", "vacuum", "view", "virtual", "without",
    ]

    /// SQL Server-only reserved words.
    static let mssql: Set<String> = [
        "backup", "begin", "break", "bulk", "catch", "checkpoint", "clustered",
        "computed", "containstable", "cursor", "database", "dbcc", "deny", "disk",
        "distributed", "double", "dump", "else", "errlvl", "every", "exit", "file",
        "fillfactor", "freetext", "goto", "holdlock", "identity", "identity_insert",
        "index", "kill", "lineno", "load", "merge", "nocheck", "nonclustered",
        "offset", "opendatasource", "openquery", "openrowset", "openxml", "option",
        "percent", "pivot", "plan", "precision", "primary", "print", "proc",
        "procedure", "public", "raiserror", "read", "readtext", "reconfigure", "repivot",
        "replication", "restore", "restrict", "revert", "row", "rowcount",
        "rowguidcol", "rule", "save", "securityaudit", "select", "semantickeyphrasetable",
        "session_user", "setuser", "shutdown", "statistics", "table", "tablesample",
        "textsize", "throw", "tprecision", "transaction", "trigger", "truncate", "tsequal",
        "unpivot", "updatetext", "use", "waitfor", "writetext",
    ]

    /// The full reserved-word set for a dialect.
    static func keywords(for engine: DbEngine) -> Set<String> {
        var set = common
        switch engine {
        case .postgres: set.formUnion(postgres)
        case .mysql: set.formUnion(mysql)
        case .sqlite: set.formUnion(sqlite)
        case .mssql: set.formUnion(mssql)
        }
        return set
    }
}
