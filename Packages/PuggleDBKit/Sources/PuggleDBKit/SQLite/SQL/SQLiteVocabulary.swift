import Foundation

/// SQLite's words: its keywords, the ones it never takes for a name, its PRAGMAs and the column types structure offers.
enum SQLiteVocabulary {
    /// Every keyword SQLite has (its documentation lists 147).
    static let keywords: Set<String> = [
        "abort", "action", "add", "after", "all", "alter", "always", "analyze", "and", "as", "asc", "attach", "autoincrement", "before", "begin",
        "between", "by", "cascade", "case", "cast", "check", "collate", "column", "commit", "conflict", "constraint", "create", "cross", "current",
        "current_date", "current_time", "current_timestamp", "database", "default", "deferrable", "deferred", "delete", "desc", "detach", "distinct",
        "do", "drop", "each", "else", "end", "escape", "except", "exclude", "exclusive", "exists", "explain", "fail", "filter", "first", "following",
        "for", "foreign", "from", "full", "generated", "glob", "group", "groups", "having", "if", "ignore", "immediate", "in", "index", "indexed",
        "initially", "inner", "insert", "instead", "intersect", "into", "is", "isnull", "join", "key", "last", "left", "like", "limit", "match",
        "materialized", "natural", "no", "not", "nothing", "notnull", "null", "nulls", "of", "offset", "on", "or", "order", "others", "outer", "over",
        "partition", "plan", "pragma", "preceding", "primary", "query", "raise", "range", "recursive", "references", "regexp", "reindex", "release",
        "rename", "replace", "restrict", "returning", "right", "rollback", "row", "rows", "savepoint", "select", "set", "table", "temp", "temporary",
        "then", "ties", "to", "transaction", "trigger", "unbounded", "union", "unique", "update", "using", "vacuum", "values", "view", "virtual",
        "when", "where", "window", "with", "without",
    ]

    /// The keywords SQLite never takes for a bare name: the rest fall back to names where a name fits.
    static let reserved: Set<String> = [
        "add", "all", "alter", "and", "as", "autoincrement", "between", "case", "check", "collate", "commit", "constraint", "create", "default",
        "deferrable", "delete", "distinct", "drop", "else", "escape", "except", "exists", "foreign", "from", "group", "having", "in", "index", "insert",
        "intersect", "into", "is", "isnull", "join", "limit", "not", "nothing", "notnull", "null", "on", "or", "order", "primary", "references",
        "returning", "select", "set", "table", "then", "to", "transaction", "union", "unique", "update", "using", "values", "when", "where",
        "cross", "full", "inner", "left", "natural", "outer", "right",
    ]

    /// The words a statement starts with, for completions at its start.
    static let statementStarts = [
        "SELECT", "INSERT INTO", "UPDATE", "DELETE FROM", "REPLACE INTO", "WITH", "VALUES", "CREATE TABLE", "CREATE VIEW", "CREATE INDEX",
        "CREATE UNIQUE INDEX", "CREATE TRIGGER", "CREATE VIRTUAL TABLE", "CREATE TEMP TABLE", "ALTER TABLE", "DROP TABLE", "DROP VIEW", "DROP INDEX",
        "DROP TRIGGER", "BEGIN", "BEGIN IMMEDIATE", "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE", "PRAGMA", "EXPLAIN QUERY PLAN", "EXPLAIN",
        "ANALYZE", "VACUUM", "REINDEX", "ATTACH DATABASE", "DETACH DATABASE",
    ]

    /// Words an expression or clause goes on with, for completions inside a statement.
    static let clauseWords = [
        "FROM", "WHERE", "AND", "OR", "NOT", "NULL", "IS", "IS NOT", "IN", "BETWEEN", "LIKE", "GLOB", "ESCAPE", "EXISTS", "CASE", "WHEN", "THEN",
        "ELSE", "END", "AS", "ON", "USING", "JOIN", "LEFT JOIN", "INNER JOIN", "CROSS JOIN", "FULL JOIN", "RIGHT JOIN", "NATURAL JOIN", "GROUP BY",
        "HAVING", "ORDER BY", "ASC", "DESC", "NULLS FIRST", "NULLS LAST", "LIMIT", "OFFSET", "UNION", "UNION ALL", "INTERSECT", "EXCEPT",
        "DISTINCT", "SET", "VALUES", "DEFAULT VALUES", "RETURNING", "ON CONFLICT", "DO NOTHING", "DO UPDATE SET", "OVER", "PARTITION BY",
        "FILTER", "WINDOW", "COLLATE", "CAST", "TRUE", "FALSE", "CURRENT_DATE", "CURRENT_TIME", "CURRENT_TIMESTAMP", "PRIMARY KEY", "NOT NULL",
        "UNIQUE", "CHECK", "REFERENCES", "GENERATED ALWAYS AS", "STORED", "VIRTUAL", "WITHOUT ROWID", "STRICT", "AUTOINCREMENT",
    ]

    /// The column types structure offers: SQLite's own five, ANY (for STRICT tables), and names whose affinity and
    /// category say more.
    static let columnTypes = ["INTEGER", "TEXT", "REAL", "BLOB", "NUMERIC", "ANY", "BOOLEAN", "DATE", "DATETIME", "TIMESTAMP", "JSON", "JSONB",
                              "VARCHAR(255)", "DECIMAL(10,2)", "UUID"]

    /// The types a STRICT table's columns may have.
    static let strictTypes: Set<String> = ["int", "integer", "real", "text", "blob", "any"]

    /// The type names coloring takes for types.
    static let typeNames: Set<String> = [
        "integer", "int", "tinyint", "smallint", "mediumint", "bigint", "int2", "int8", "unsigned", "text", "clob", "char", "varchar", "nchar",
        "nvarchar", "character", "varying", "native", "real", "double", "float", "precision", "blob", "numeric", "decimal", "boolean", "date",
        "datetime", "timestamp", "json", "jsonb", "uuid", "any",
    ]

    /// SQLite's PRAGMAs, with a few words about each.
    static let pragmas: [(name: String, detail: String)] = [
        ("analysis_limit", "Rows ANALYZE reads per index"), ("application_id", "The file's application number"),
        ("auto_vacuum", "Whether free pages go back to the system"), ("automatic_index", "Whether queries may make temporary indexes"),
        ("busy_timeout", "How long to wait for a lock, in milliseconds"), ("cache_size", "Pages kept in memory (negative: KiB)"),
        ("cache_spill", "Whether a big transaction may write pages early"), ("case_sensitive_like", "Whether LIKE minds case"),
        ("cell_size_check", "Extra checks while reading pages"), ("checkpoint_fullfsync", "F_FULLFSYNC at checkpoints"),
        ("collation_list", "The collations"), ("compile_options", "The options SQLite was built with"),
        ("data_version", "Changes when another connection commits"), ("database_list", "The databases: main, temp and attached ones"),
        ("defer_foreign_keys", "Check foreign keys at COMMIT"), ("encoding", "The text encoding"),
        ("foreign_key_check", "Rows whose foreign keys point nowhere"), ("foreign_key_list", "A table's foreign keys"),
        ("foreign_keys", "Whether foreign keys are enforced"), ("freelist_count", "Unused pages in the file"),
        ("fullfsync", "F_FULLFSYNC on every sync"), ("function_list", "The SQL functions"),
        ("hard_heap_limit", "The most memory SQLite may use"), ("ignore_check_constraints", "Whether CHECK constraints are skipped"),
        ("incremental_vacuum", "Frees pages with incremental auto-vacuum"), ("index_info", "An index's columns"),
        ("index_list", "A table's indexes"), ("index_xinfo", "An index's columns, its hidden ones included"),
        ("integrity_check", "Checks the whole database"), ("journal_mode", "DELETE, TRUNCATE, PERSIST, MEMORY, WAL or OFF"),
        ("journal_size_limit", "The most a journal keeps after a transaction"), ("legacy_alter_table", "ALTER TABLE as before 3.26"),
        ("locking_mode", "NORMAL or EXCLUSIVE"), ("max_page_count", "The most pages the file may have"),
        ("mmap_size", "Bytes read through memory mapping"), ("module_list", "The virtual table modules"),
        ("optimize", "Runs ANALYZE where it helps"), ("page_count", "Pages in the file"), ("page_size", "Bytes in a page"),
        ("pragma_list", "The PRAGMAs"), ("query_only", "Whether the connection only reads"),
        ("quick_check", "A faster integrity check"), ("read_uncommitted", "Reads in shared-cache mode"),
        ("recursive_triggers", "Whether triggers fire triggers"), ("reverse_unordered_selects", "Rows without ORDER BY come in reverse"),
        ("schema_version", "Changes with every structure change"), ("secure_delete", "Overwrite deleted content with zeros"),
        ("shrink_memory", "Frees memory it can"), ("soft_heap_limit", "The memory SQLite tries to stay under"),
        ("synchronous", "OFF, NORMAL, FULL or EXTRA"), ("table_info", "A table's columns"),
        ("table_list", "The tables and views"), ("table_xinfo", "A table's columns, its hidden ones included"),
        ("temp_store", "Where temporary tables go: DEFAULT, FILE or MEMORY"), ("threads", "Helper threads for sorting"),
        ("trusted_schema", "Whether the schema's functions may run"), ("user_version", "A number for the application to keep"),
        ("wal_autocheckpoint", "Pages in the WAL before a checkpoint"), ("wal_checkpoint", "Copies the WAL into the database"),
        ("writable_schema", "Whether sqlite_schema may be written"),
    ]

    /// PRAGMAs that change the database file when they're given a value (or run): what a read-only connection refuses.
    static let writingPragmas: Set<String> = [
        "application_id", "user_version", "schema_version", "journal_mode", "auto_vacuum", "page_size", "encoding", "incremental_vacuum",
        "wal_checkpoint", "optimize", "writable_schema", "query_only", "legacy_file_format", "max_page_count",
    ]

    /// PRAGMAs that read what their argument names (a table, an index) rather than setting anything.
    static let readingPragmas: Set<String> = [
        "table_info", "table_xinfo", "index_info", "index_xinfo", "index_list", "foreign_key_list", "foreign_key_check", "integrity_check",
        "quick_check", "table_list",
    ]

    /// Whether a bare name needs quotes: it isn't letters, digits and `_` (not starting with a digit) in ASCII, or it's a
    /// keyword.
    static func needsQuotes(_ name: String) -> Bool {
        guard let first = name.utf16.first, SQLiteSource.isNameStart(first), first < 0x80 else { return true }
        for unit in name.utf16 where unit >= 0x80 || !SQLiteSource.isNameUnit(unit) || unit == 36 { return true }
        return keywords.contains(name.lowercased())
    }
}
