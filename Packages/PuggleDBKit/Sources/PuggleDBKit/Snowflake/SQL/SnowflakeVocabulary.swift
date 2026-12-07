import Foundation

/// Snowflake's words: its reserved words, the keywords colored and capitalized, type names, the words a statement or a
/// clause starts with, and the column types structure forms offer.
enum SnowflakeVocabulary {
    /// The words Snowflake's documentation reserves (by ANSI and by Snowflake, and the ones it limits: not a column
    /// reference in an expression, not a column name, not an identifier in SHOW, not a table name or alias in FROM, not
    /// a column name in CREATE TABLE), in capitals: a name that is one is always quoted.
    static let reserved: Set<String> = [
        "ALL", "ALTER", "AND", "ANY", "AS", "BETWEEN", "BY", "CHECK", "COLUMN", "CONNECT", "CREATE", "CURRENT", "DELETE", "DISTINCT", "DROP",
        "ELSE", "EXISTS", "FOLLOWING", "FOR", "FROM", "GRANT", "GROUP", "HAVING", "IN", "INSERT", "INTERSECT", "INTO", "IS", "LIKE", "NOT",
        "NULL", "OF", "ON", "OR", "ORDER", "REVOKE", "ROW", "ROWS", "SAMPLE", "SELECT", "SET", "START", "TABLE", "TABLESAMPLE", "THEN", "TO",
        "TRIGGER", "UNION", "UNIQUE", "UPDATE", "VALUES", "WHENEVER", "WHERE", "WINDOW", "WITH",
        "ILIKE", "QUALIFY", "REGEXP", "RLIKE", "SOME", "INCREMENT", "MINUS",
        "CASE", "CAST", "FALSE", "TRUE", "TRY_CAST", "WHEN",
        "CURRENT_DATE", "CURRENT_TIME", "CURRENT_TIMESTAMP", "CURRENT_USER", "LOCALTIME", "LOCALTIMESTAMP",
        "ACCOUNT", "CONNECTION", "DATABASE", "GSCLUSTER", "ISSUE", "ORGANIZATION", "SCHEMA", "VIEW",
        "CROSS", "FULL", "INNER", "JOIN", "LATERAL", "LEFT", "NATURAL", "RIGHT", "USING",
        "CONSTRAINT",
    ]

    /// The words a colon after which starts a bind (`WHERE id = :id`, `LIMIT :n`, `INTO :total`) rather than a path into
    /// the value before it (`v:name`), in lower case: the reserved words, and the others an expression follows.
    static let bindPreceders: Set<String> = Set(reserved.map { $0.lowercased() }).union([
        "limit", "offset", "top", "fetch", "first", "next", "return", "default", "immediate", "escape", "if", "until", "while", "do", "elseif",
        "call", "over", "partition", "group", "using", "let", "yield", "match_condition", "exclude", "rename", "replace",
    ])

    /// The keywords colored and written in capitals, in lower case.
    static let keywords: Set<String> = [
        // Queries
        "select", "from", "where", "group", "by", "having", "qualify", "order", "limit", "offset", "fetch", "first", "next", "rows", "row", "only",
        "top", "distinct", "all", "as", "on", "using", "join", "inner", "left", "right", "full", "outer", "cross", "natural", "lateral", "asof",
        "match_condition", "union", "minus", "except", "intersect", "with", "recursive", "and", "or", "not", "is", "null", "true", "false", "in",
        "between", "like", "ilike", "rlike", "regexp", "escape", "exists", "any", "some", "case", "when", "then", "else", "end", "asc", "desc",
        "nulls", "last", "over", "partition", "window", "range", "unbounded", "preceding", "following", "current", "pivot", "unpivot", "sample",
        "tablesample", "bernoulli", "system", "block", "seed", "repeatable", "at", "before", "changes", "information", "append_only", "connect",
        "prior", "start", "match_recognize", "measures", "define", "pattern", "after", "match", "skip", "past", "per", "within", "ignore", "respect",
        "exclude", "cast", "try_cast", "current_date", "current_time", "current_timestamp", "current_user", "localtime",
        "localtimestamp", "interval",
        // Changing rows
        "insert", "overwrite", "into", "values", "update", "set", "delete", "merge", "matched", "truncate",
        // Structure
        "create", "replace", "alter", "drop", "undrop", "rename", "to", "add", "column", "table", "tables", "view", "views", "materialized",
        "secure", "temporary", "temp", "transient", "volatile", "local", "global", "if", "cascade", "restrict", "primary", "key", "foreign",
        "references", "unique", "constraint", "default", "autoincrement", "identity", "increment", "noorder", "comment", "collate",
        "cluster", "clone", "swap", "copy", "grants", "database", "databases", "schema", "schemas", "warehouse", "warehouses", "stage", "stages",
        "file", "format", "formats", "sequence", "sequences", "stream", "streams", "task", "tasks", "pipe", "pipes", "function", "functions",
        "procedure", "procedures", "alert", "alerts", "integration", "integrations", "share", "shares", "tag", "tags", "policy", "policies",
        "masking", "access", "network", "external", "dynamic", "hybrid", "iceberg", "event", "columns", "objects", "index", "indexes", "data",
        "retention_time_in_days", "change_tracking", "target_lag", "refresh_mode", "initialize", "schedule", "suspend", "resume",
        "suspended", "started",
        // Access
        "grant", "revoke", "role", "roles", "user", "users", "ownership", "privileges", "usage", "operate", "monitor", "modify", "future",
        "account", "organization", "connection", "secondary", "session", "unset", "owner",
        // Commands
        "show", "describe", "explain", "list", "ls", "use", "call", "execute", "immediate", "put", "get", "remove", "rm", "purge", "terse",
        "history", "result", "json", "tabular", "text",
        // Routines and Snowflake Scripting
        "returns", "return", "language", "strict", "immutable", "handler", "runtime_version", "packages", "imports", "caller",
        "declare", "begin", "transaction", "work", "commit", "rollback", "let", "cursor", "resultset", "exception", "raise", "elseif", "loop",
        "for", "while", "repeat", "until", "do", "break", "continue", "open", "close", "other", "statement_error", "expression_error",
        "statement", "name",
    ]

    /// Type names, in lower case: colored as types where a type goes.
    static let typeNames: Set<String> = [
        "number", "decimal", "numeric", "int", "integer", "bigint", "smallint", "tinyint", "byteint", "float", "float4", "float8", "double",
        "precision", "real", "varchar", "char", "character", "nchar", "nvarchar", "nvarchar2", "string", "text", "binary", "varbinary", "boolean",
        "date", "datetime", "time", "timestamp", "timestamp_ltz", "timestamp_ntz", "timestamp_tz", "variant", "object", "array", "map",
        "geography", "geometry", "vector", "varying",
    ]

    /// The words a statement starts with, for completions at its start.
    static let statementStarts = [
        "SELECT", "WITH", "INSERT INTO", "INSERT OVERWRITE INTO", "INSERT ALL", "UPDATE", "DELETE FROM", "MERGE INTO", "TRUNCATE TABLE",
        "CREATE TABLE", "CREATE OR REPLACE TABLE", "CREATE TRANSIENT TABLE", "CREATE TEMPORARY TABLE", "CREATE VIEW",
        "CREATE OR REPLACE VIEW", "CREATE SECURE VIEW", "CREATE MATERIALIZED VIEW", "CREATE DYNAMIC TABLE", "CREATE SCHEMA", "CREATE DATABASE",
        "CREATE WAREHOUSE", "CREATE STAGE", "CREATE FILE FORMAT", "CREATE SEQUENCE", "CREATE STREAM", "CREATE TASK", "CREATE PIPE",
        "CREATE FUNCTION", "CREATE PROCEDURE", "CREATE ROLE", "CREATE USER", "ALTER TABLE", "ALTER VIEW", "ALTER WAREHOUSE", "ALTER SESSION SET",
        "ALTER USER", "ALTER TASK", "DROP TABLE", "DROP VIEW", "DROP SCHEMA", "DROP DATABASE", "UNDROP TABLE", "SHOW TABLES", "SHOW VIEWS",
        "SHOW SCHEMAS", "SHOW DATABASES", "SHOW WAREHOUSES", "SHOW COLUMNS", "SHOW GRANTS", "SHOW ROLES", "SHOW USERS", "SHOW STAGES",
        "SHOW TASKS", "SHOW PARAMETERS", "DESCRIBE TABLE", "DESCRIBE VIEW", "EXPLAIN", "EXPLAIN USING JSON", "USE DATABASE", "USE SCHEMA",
        "USE WAREHOUSE", "USE ROLE", "USE SECONDARY ROLES", "SET", "UNSET", "BEGIN TRANSACTION", "COMMIT", "ROLLBACK", "CALL",
        "EXECUTE IMMEDIATE", "EXECUTE TASK", "DECLARE", "BEGIN", "GRANT", "REVOKE", "COMMENT ON", "COPY INTO", "PUT", "GET", "LIST", "REMOVE",
    ]

    /// Words an expression or clause goes on with, for completions inside a statement.
    static let clauseWords = [
        "FROM", "WHERE", "AND", "OR", "NOT", "NULL", "IS", "IS NOT", "IS DISTINCT FROM", "IS NOT DISTINCT FROM", "IN", "BETWEEN", "LIKE", "ILIKE",
        "RLIKE", "REGEXP", "LIKE ANY", "ILIKE ANY", "ESCAPE", "EXISTS", "CASE", "WHEN", "THEN", "ELSE", "END", "AS", "ON", "USING", "JOIN",
        "INNER JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN", "CROSS JOIN", "NATURAL JOIN", "ASOF JOIN", "MATCH_CONDITION", "LATERAL",
        "LATERAL FLATTEN", "GROUP BY", "GROUP BY ALL", "HAVING", "QUALIFY", "ORDER BY", "ASC", "DESC", "NULLS FIRST", "NULLS LAST", "LIMIT",
        "OFFSET", "FETCH", "TOP", "UNION", "UNION ALL", "MINUS", "EXCEPT", "INTERSECT", "DISTINCT", "OVER", "PARTITION BY", "ROWS BETWEEN",
        "UNBOUNDED PRECEDING", "CURRENT ROW", "PIVOT", "UNPIVOT", "SAMPLE", "AT", "BEFORE", "CHANGES", "CONNECT BY", "START WITH", "TRUE",
        "FALSE",
    ]

    /// The column types structure forms suggest, as SQL writes them.
    static let columnTypes = [
        "NUMBER(38,0)", "NUMBER(10,2)", "FLOAT", "VARCHAR", "VARCHAR(255)", "BOOLEAN", "DATE", "TIME", "TIMESTAMP_NTZ", "TIMESTAMP_LTZ",
        "TIMESTAMP_TZ", "BINARY", "VARIANT", "OBJECT", "ARRAY", "GEOGRAPHY", "GEOMETRY", "VECTOR(FLOAT, 768)",
    ]
}
