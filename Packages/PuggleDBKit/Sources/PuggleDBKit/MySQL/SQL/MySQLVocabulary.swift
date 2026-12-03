import Foundation

/// MySQL’s words, as MySQL 8.0, 8.4, 9.7 and 26.10 (and so Amazon Aurora MySQL 3 and 8.4) have them: keywords (the
/// reserved ones can’t be bare names), built-in functions with their arguments, data types, character sets, system
/// variables, optimizer hints, and the words that start statements. Everything is in lower case, except where a list is shown as
/// written.
enum MySQLVocabulary {
    // MARK: Keywords

    /// The reserved words of every version PuggleDB works with: a name spelled like one must be quoted (`` `order` ``).
    /// MySQL 8.4 adds MANUAL, PARALLEL, QUALIFY and TABLESAMPLE, and 9.x EXTERNAL and LIBRARY (while MANUAL, PARALLEL
    /// and the old MASTER_ words are no longer reserved there); every one is quoted everywhere, which is harmless where
    /// a version doesn’t reserve it.
    static let reservedKeywords: Set<String> = [
        "accessible", "add", "all", "alter", "analyze", "and", "as", "asc", "asensitive", "before", "between", "bigint", "binary", "blob", "both",
        "by", "call", "cascade", "case", "change", "char", "character", "check", "collate", "column", "condition", "constraint", "continue",
        "convert", "create", "cross", "cube", "cume_dist", "current_date", "current_time", "current_timestamp", "current_user", "cursor", "database",
        "databases", "day_hour", "day_microsecond", "day_minute", "day_second", "dec", "decimal", "declare", "default", "delayed", "delete",
        "dense_rank", "desc", "describe", "deterministic", "distinct", "distinctrow", "div", "double", "drop", "dual", "each", "else", "elseif",
        "empty", "enclosed", "escaped", "except", "exists", "exit", "explain", "external", "false", "fetch", "first_value", "float", "float4",
        "float8", "for", "force", "foreign", "from", "fulltext", "function", "generated", "get", "grant", "group", "grouping", "groups", "having",
        "high_priority", "hour_microsecond", "hour_minute", "hour_second", "if", "ignore", "in", "index", "infile", "inner", "inout", "insensitive",
        "insert", "int", "int1", "int2", "int3", "int4", "int8", "integer", "intersect", "interval", "into", "io_after_gtids", "io_before_gtids",
        "is", "iterate", "join", "json_table", "key", "keys", "kill", "lag", "last_value", "lateral", "lead", "leading", "leave", "left", "library",
        "like", "limit", "linear", "lines", "load", "localtime", "localtimestamp", "lock", "long", "longblob", "longtext", "loop", "low_priority",
        "manual", "master_bind", "master_ssl_verify_server_cert", "match", "maxvalue", "mediumblob", "mediumint", "mediumtext", "middleint",
        "minute_microsecond", "minute_second", "mod", "modifies", "natural", "not", "no_write_to_binlog", "nth_value", "ntile", "null", "numeric",
        "of", "on", "optimize", "optimizer_costs", "option", "optionally", "or", "order", "out", "outer", "outfile", "over", "parallel", "partition",
        "percent_rank", "precision", "primary", "procedure", "purge", "qualify", "range", "rank", "read", "reads", "read_write", "real", "recursive",
        "references", "regexp", "release", "rename", "repeat", "replace", "require", "resignal", "restrict", "return", "revoke", "right", "rlike",
        "row", "rows", "row_number", "schema", "schemas", "second_microsecond", "select", "sensitive", "separator", "set", "show", "signal",
        "smallint", "spatial", "specific", "sql", "sqlexception", "sqlstate", "sqlwarning", "sql_big_result", "sql_calc_found_rows",
        "sql_small_result", "ssl", "starting", "stored", "straight_join", "system", "table", "tablesample", "terminated", "then", "tinyblob",
        "tinyint", "tinytext", "to", "trailing", "trigger", "true", "undo", "union", "unique", "unlock", "unsigned", "update", "usage", "use",
        "using", "utc_date", "utc_time", "utc_timestamp", "values", "varbinary", "varchar", "varcharacter", "varying", "virtual", "when", "where",
        "while", "window", "with", "write", "xor", "year_month", "zerofill",
    ]

    /// The keywords that aren’t reserved: they’re keywords where the grammar puts them and may be names elsewhere
    /// (`status`, `name`, `date`, `end`).
    static let unreservedKeywords: Set<String> = [
        "account", "action", "active", "admin", "after", "against", "aggregate", "algorithm", "always", "any", "array", "ascii", "at", "attribute",
        "authentication", "auto_increment", "autoextend_size", "avg_row_length", "backup", "begin", "binlog", "bit", "block", "bool", "boolean",
        "btree", "buckets", "bulk", "cache", "cascaded", "chain", "changed", "channel", "charset", "checksum", "cipher", "client", "clone", "close",
        "coalesce", "code", "collation", "columns", "column_format", "comment", "commit", "committed", "compact", "completion", "component",
        "compressed", "compression", "concurrent", "connection", "consistent", "contains", "context", "cpu", "current", "data", "datafile", "date",
        "datetime", "day", "deallocate", "default_auth", "definer", "definition", "delay_key_write", "description", "diagnostics", "directory",
        "disable", "discard", "disk", "do", "dumpfile", "duplicate", "dynamic", "enable", "encryption", "end", "ends", "enforced", "engine",
        "engines", "enum", "error", "errors", "escape", "event", "events", "every", "exchange", "exclude", "execute", "expansion", "expire",
        "export", "extended", "extent_size", "failed_login_attempts", "fast", "faults", "fields", "file", "file_block_size", "filter", "first",
        "fixed", "flush", "following", "follows", "format", "found", "full", "general", "geometry", "geometrycollection", "get_format", "global",
        "grants", "group_replication", "handler", "hash", "help", "histogram", "history", "host", "hosts", "hour", "identified", "ignore_server_ids",
        "import", "inactive", "indexes", "initial_size", "insert_method", "install", "instance", "invisible", "invoker", "io", "io_thread", "ipc",
        "isolation", "issuer", "json", "json_value", "key_block_size", "language", "last", "leaves", "less", "level", "linestring", "list", "local",
        "locked", "locks", "logfile", "logs", "master", "max_connections_per_hour", "max_queries_per_hour", "max_rows", "max_size",
        "max_updates_per_hour", "max_user_connections", "medium", "member", "memory", "merge", "message_text", "microsecond", "migrate", "minute",
        "min_rows", "mode", "modify", "month", "multilinestring", "multipoint", "multipolygon", "mutex", "mysql_errno", "name", "names", "national",
        "nchar", "nested", "never", "new", "next", "no", "nodegroup", "none", "nowait", "nulls", "number", "nvarchar", "off", "offset", "oj", "old",
        "one", "only", "open", "optional", "options", "ordinality", "organization", "others", "owner", "pack_keys", "page", "parser", "partial",
        "partitioning", "partitions", "password", "password_lock_time", "path", "persist", "persist_only", "phase", "plugin", "plugins",
        "plugin_dir", "point", "polygon", "port", "precedes", "preceding", "prepare", "preserve", "prev", "privileges", "privilege_checks_user",
        "process", "processlist", "profile", "profiles", "proxy", "quarter", "query", "quick", "random", "read_only", "rebuild", "recover",
        "redundant", "reference", "relay", "relaylog", "reload", "remove", "reorganize", "repair", "repeatable", "replica", "replicas",
        "replication", "require_row_format", "reset", "resource", "respect", "restart", "restore", "resume", "retain", "returned_sqlstate",
        "returning", "returns", "reuse", "reverse", "role", "rollback", "rollup", "rotate", "routine", "row_count", "row_format", "rtree",
        "savepoint", "schedule", "schema_name", "second", "secondary", "security", "serial", "serializable", "server", "session", "share", "shared",
        "shutdown", "signed", "simple", "skip", "slave", "slow", "snapshot", "socket", "some", "soname", "sounds", "source", "sql_after_gtids",
        "sql_before_gtids", "sql_buffer_result", "sql_no_cache", "sql_thread", "srid", "stacked", "start", "starts", "stats_auto_recalc",
        "stats_persistent", "stats_sample_pages", "status", "stop", "storage", "stream", "string", "subclass_origin", "subject", "subpartition",
        "subpartitions", "super", "suspend", "swaps", "switches", "tables", "tablespace", "temporary", "temptable", "text", "than", "thread_priority",
        "ties", "time", "timestamp", "timestampadd", "timestampdiff", "tls", "transaction", "triggers", "truncate", "type", "types", "unbounded",
        "uncommitted", "undefined", "undofile", "undo_buffer_size", "unicode", "uninstall", "unknown", "until", "upgrade", "user", "user_resources",
        "validation", "value", "variables", "vcpu", "view", "visible", "wait", "warnings", "week", "weight_string", "without", "work", "wrapper",
        "x509", "xa", "xid", "xml", "year", "zone",
    ]

    /// Every keyword, reserved or not.
    static let keywords: Set<String> = reservedKeywords.union(unreservedKeywords)

    // MARK: Statements

    /// The words a statement can start with.
    static let statementWords: Set<String> = [
        "select", "insert", "update", "delete", "replace", "with", "values", "table", "create", "alter", "drop", "rename", "truncate", "call", "do",
        "handler", "load", "import", "show", "describe", "desc", "explain", "analyze", "check", "checksum", "optimize", "repair", "use", "set",
        "start", "begin", "commit", "rollback", "savepoint", "release", "lock", "unlock", "xa", "prepare", "execute", "deallocate", "grant",
        "revoke", "flush", "kill", "reset", "purge", "change", "stop", "install", "uninstall", "clone", "shutdown", "restart", "help", "cache",
        "binlog", "signal", "resignal", "get",
    ]

    /// What completions offer at the start of a statement, as written.
    static let statementStarts: [String] = [
        "SELECT", "INSERT INTO", "UPDATE", "DELETE FROM", "REPLACE INTO", "WITH", "VALUES", "TABLE", "CREATE", "ALTER", "DROP", "TRUNCATE TABLE",
        "RENAME TABLE", "SHOW", "DESCRIBE", "EXPLAIN", "EXPLAIN ANALYZE", "USE", "CALL", "SET", "START TRANSACTION", "BEGIN", "COMMIT", "ROLLBACK",
        "SAVEPOINT", "LOCK TABLES", "UNLOCK TABLES", "GRANT", "REVOKE", "ANALYZE TABLE", "CHECK TABLE", "CHECKSUM TABLE", "OPTIMIZE TABLE", "KILL",
        "DO", "HELP", "PREPARE", "EXECUTE", "DEALLOCATE PREPARE", "FLUSH", "LOAD DATA", "DELIMITER",
    ]

    /// What completions offer after CREATE, as written.
    static let createKinds: [String] = [
        "TABLE", "TEMPORARY TABLE", "VIEW", "OR REPLACE VIEW", "INDEX", "UNIQUE INDEX", "FULLTEXT INDEX", "SPATIAL INDEX", "DATABASE", "SCHEMA",
        "PROCEDURE", "FUNCTION", "TRIGGER", "EVENT", "USER", "ROLE", "DEFINER", "ALGORITHM", "TABLESPACE", "SERVER", "RESOURCE GROUP",
        "SPATIAL REFERENCE SYSTEM",
    ]

    /// What completions offer after ALTER, as written.
    static let alterKinds: [String] = [
        "TABLE", "VIEW", "DATABASE", "SCHEMA", "PROCEDURE", "FUNCTION", "EVENT", "USER", "INSTANCE", "TABLESPACE", "UNDO TABLESPACE", "SERVER",
        "RESOURCE GROUP", "DEFINER", "ALGORITHM",
    ]

    /// What completions offer after DROP, as written.
    static let dropKinds: [String] = [
        "TABLE", "TEMPORARY TABLE", "VIEW", "INDEX", "DATABASE", "SCHEMA", "PROCEDURE", "FUNCTION", "TRIGGER", "EVENT", "USER", "ROLE",
        "TABLESPACE", "SERVER", "RESOURCE GROUP", "SPATIAL REFERENCE SYSTEM", "PREPARE",
    ]

    /// The keywords completions offer inside a statement, as written.
    static let expressionKeywords: [String] = [
        "FROM", "WHERE", "AND", "OR", "NOT", "IN", "IS NULL", "IS NOT NULL", "LIKE", "REGEXP", "BETWEEN", "EXISTS", "AS", "ON", "USING", "JOIN",
        "INNER JOIN", "LEFT JOIN", "RIGHT JOIN", "CROSS JOIN", "STRAIGHT_JOIN", "NATURAL JOIN", "GROUP BY", "WITH ROLLUP", "HAVING", "ORDER BY",
        "ASC", "DESC", "LIMIT", "OFFSET", "UNION", "UNION ALL", "INTERSECT", "EXCEPT", "DISTINCT", "CASE", "WHEN", "THEN", "ELSE", "END", "NULL",
        "TRUE", "FALSE", "INTERVAL", "DIV", "MOD", "XOR", "COLLATE", "BINARY", "OVER", "PARTITION BY", "WINDOW", "FOR UPDATE", "FOR SHARE",
        "SKIP LOCKED", "NOWAIT", "INTO", "VALUES", "SET", "DEFAULT", "ON DUPLICATE KEY UPDATE", "IGNORE", "LATERAL", "RECURSIVE", "ALL", "ANY",
        "SOME", "MEMBER OF", "SOUNDS LIKE", "ESCAPE",
    ]

    // MARK: Functions

    /// A built-in function: its name as MySQL writes it, and its arguments for completions.
    struct Function: Hashable, Sendable {
        var name: String
        var detail: String
    }

    /// MySQL’s built-in functions.
    static let functions: [Function] = [
        // Aggregates and windows.
        Function(name: "AVG", detail: "AVG([DISTINCT] expr)"), Function(name: "BIT_AND", detail: "BIT_AND(expr)"),
        Function(name: "BIT_OR", detail: "BIT_OR(expr)"), Function(name: "BIT_XOR", detail: "BIT_XOR(expr)"),
        Function(name: "COUNT", detail: "COUNT([DISTINCT] expr)"), Function(name: "GROUP_CONCAT", detail: "GROUP_CONCAT(expr ORDER BY … SEPARATOR str)"),
        Function(name: "JSON_ARRAYAGG", detail: "JSON_ARRAYAGG(expr)"), Function(name: "JSON_OBJECTAGG", detail: "JSON_OBJECTAGG(key, value)"),
        Function(name: "MAX", detail: "MAX([DISTINCT] expr)"), Function(name: "MIN", detail: "MIN([DISTINCT] expr)"),
        Function(name: "STD", detail: "STD(expr)"), Function(name: "STDDEV", detail: "STDDEV(expr)"),
        Function(name: "STDDEV_POP", detail: "STDDEV_POP(expr)"), Function(name: "STDDEV_SAMP", detail: "STDDEV_SAMP(expr)"),
        Function(name: "SUM", detail: "SUM([DISTINCT] expr)"), Function(name: "VAR_POP", detail: "VAR_POP(expr)"),
        Function(name: "VAR_SAMP", detail: "VAR_SAMP(expr)"), Function(name: "VARIANCE", detail: "VARIANCE(expr)"),
        Function(name: "CUME_DIST", detail: "CUME_DIST() OVER (…)"), Function(name: "DENSE_RANK", detail: "DENSE_RANK() OVER (…)"),
        Function(name: "FIRST_VALUE", detail: "FIRST_VALUE(expr) OVER (…)"), Function(name: "LAG", detail: "LAG(expr [, n [, default]]) OVER (…)"),
        Function(name: "LAST_VALUE", detail: "LAST_VALUE(expr) OVER (…)"), Function(name: "LEAD", detail: "LEAD(expr [, n [, default]]) OVER (…)"),
        Function(name: "NTH_VALUE", detail: "NTH_VALUE(expr, n) OVER (…)"), Function(name: "NTILE", detail: "NTILE(n) OVER (…)"),
        Function(name: "PERCENT_RANK", detail: "PERCENT_RANK() OVER (…)"), Function(name: "RANK", detail: "RANK() OVER (…)"),
        Function(name: "ROW_NUMBER", detail: "ROW_NUMBER() OVER (…)"), Function(name: "GROUPING", detail: "GROUPING(expr, …)"),
        Function(name: "ANY_VALUE", detail: "ANY_VALUE(expr)"),
        // Control flow and comparison.
        Function(name: "COALESCE", detail: "COALESCE(value, …)"), Function(name: "GREATEST", detail: "GREATEST(value, …)"),
        Function(name: "IF", detail: "IF(condition, then, else)"), Function(name: "IFNULL", detail: "IFNULL(expr, otherwise)"),
        Function(name: "INTERVAL", detail: "INTERVAL(n, n1, n2, …)"), Function(name: "ISNULL", detail: "ISNULL(expr)"),
        Function(name: "LEAST", detail: "LEAST(value, …)"), Function(name: "NULLIF", detail: "NULLIF(expr1, expr2)"),
        Function(name: "STRCMP", detail: "STRCMP(str1, str2)"),
        // Strings.
        Function(name: "ASCII", detail: "ASCII(str)"), Function(name: "BIN", detail: "BIN(n)"), Function(name: "BIT_LENGTH", detail: "BIT_LENGTH(str)"),
        Function(name: "CHAR", detail: "CHAR(n, … [USING charset])"), Function(name: "CHAR_LENGTH", detail: "CHAR_LENGTH(str)"),
        Function(name: "CHARACTER_LENGTH", detail: "CHARACTER_LENGTH(str)"), Function(name: "CONCAT", detail: "CONCAT(str1, str2, …)"),
        Function(name: "CONCAT_WS", detail: "CONCAT_WS(separator, str1, str2, …)"), Function(name: "ELT", detail: "ELT(n, str1, str2, …)"),
        Function(name: "EXPORT_SET", detail: "EXPORT_SET(bits, on, off [, separator [, count]])"), Function(name: "FIELD", detail: "FIELD(str, str1, str2, …)"),
        Function(name: "FIND_IN_SET", detail: "FIND_IN_SET(str, list)"), Function(name: "FORMAT", detail: "FORMAT(n, decimals [, locale])"),
        Function(name: "FROM_BASE64", detail: "FROM_BASE64(str)"), Function(name: "HEX", detail: "HEX(str_or_n)"),
        Function(name: "INSERT", detail: "INSERT(str, pos, len, newstr)"), Function(name: "INSTR", detail: "INSTR(str, substr)"),
        Function(name: "LCASE", detail: "LCASE(str)"), Function(name: "LEFT", detail: "LEFT(str, len)"), Function(name: "LENGTH", detail: "LENGTH(str)"),
        Function(name: "LOAD_FILE", detail: "LOAD_FILE(path)"), Function(name: "LOCATE", detail: "LOCATE(substr, str [, pos])"),
        Function(name: "LOWER", detail: "LOWER(str)"), Function(name: "LPAD", detail: "LPAD(str, len, padstr)"), Function(name: "LTRIM", detail: "LTRIM(str)"),
        Function(name: "MAKE_SET", detail: "MAKE_SET(bits, str1, str2, …)"), Function(name: "MID", detail: "MID(str, pos, len)"),
        Function(name: "OCT", detail: "OCT(n)"), Function(name: "OCTET_LENGTH", detail: "OCTET_LENGTH(str)"), Function(name: "ORD", detail: "ORD(str)"),
        Function(name: "POSITION", detail: "POSITION(substr IN str)"), Function(name: "QUOTE", detail: "QUOTE(str)"),
        Function(name: "REGEXP_INSTR", detail: "REGEXP_INSTR(expr, pattern [, pos [, occurrence [, option [, type]]]])"),
        Function(name: "REGEXP_LIKE", detail: "REGEXP_LIKE(expr, pattern [, type])"),
        Function(name: "REGEXP_REPLACE", detail: "REGEXP_REPLACE(expr, pattern, replacement [, pos [, occurrence [, type]]])"),
        Function(name: "REGEXP_SUBSTR", detail: "REGEXP_SUBSTR(expr, pattern [, pos [, occurrence [, type]]])"),
        Function(name: "REPEAT", detail: "REPEAT(str, count)"), Function(name: "REPLACE", detail: "REPLACE(str, from, to)"),
        Function(name: "REVERSE", detail: "REVERSE(str)"), Function(name: "RIGHT", detail: "RIGHT(str, len)"), Function(name: "RPAD", detail: "RPAD(str, len, padstr)"),
        Function(name: "RTRIM", detail: "RTRIM(str)"), Function(name: "SOUNDEX", detail: "SOUNDEX(str)"), Function(name: "SPACE", detail: "SPACE(n)"),
        Function(name: "SUBSTR", detail: "SUBSTR(str, pos [, len])"), Function(name: "SUBSTRING", detail: "SUBSTRING(str, pos [, len])"),
        Function(name: "SUBSTRING_INDEX", detail: "SUBSTRING_INDEX(str, delimiter, count)"), Function(name: "TO_BASE64", detail: "TO_BASE64(str)"),
        Function(name: "TRIM", detail: "TRIM([BOTH | LEADING | TRAILING] [remstr FROM] str)"), Function(name: "UCASE", detail: "UCASE(str)"),
        Function(name: "UNHEX", detail: "UNHEX(str)"), Function(name: "UPPER", detail: "UPPER(str)"),
        Function(name: "WEIGHT_STRING", detail: "WEIGHT_STRING(str [AS {CHAR | BINARY}(n)])"),
        // Numbers.
        Function(name: "ABS", detail: "ABS(x)"), Function(name: "ACOS", detail: "ACOS(x)"), Function(name: "ASIN", detail: "ASIN(x)"),
        Function(name: "ATAN", detail: "ATAN(x [, y])"), Function(name: "ATAN2", detail: "ATAN2(y, x)"), Function(name: "CEIL", detail: "CEIL(x)"),
        Function(name: "CEILING", detail: "CEILING(x)"), Function(name: "CONV", detail: "CONV(n, from_base, to_base)"), Function(name: "COS", detail: "COS(x)"),
        Function(name: "COT", detail: "COT(x)"), Function(name: "CRC32", detail: "CRC32(expr)"), Function(name: "DEGREES", detail: "DEGREES(x)"),
        Function(name: "EXP", detail: "EXP(x)"), Function(name: "FLOOR", detail: "FLOOR(x)"), Function(name: "LN", detail: "LN(x)"),
        Function(name: "LOG", detail: "LOG([base,] x)"), Function(name: "LOG10", detail: "LOG10(x)"), Function(name: "LOG2", detail: "LOG2(x)"),
        Function(name: "MOD", detail: "MOD(n, m)"), Function(name: "PI", detail: "PI()"), Function(name: "POW", detail: "POW(x, y)"),
        Function(name: "POWER", detail: "POWER(x, y)"), Function(name: "RADIANS", detail: "RADIANS(x)"), Function(name: "RAND", detail: "RAND([seed])"),
        Function(name: "ROUND", detail: "ROUND(x [, d])"), Function(name: "SIGN", detail: "SIGN(x)"), Function(name: "SIN", detail: "SIN(x)"),
        Function(name: "SQRT", detail: "SQRT(x)"), Function(name: "TAN", detail: "TAN(x)"), Function(name: "TRUNCATE", detail: "TRUNCATE(x, d)"),
        // Dates and times.
        Function(name: "ADDDATE", detail: "ADDDATE(date, INTERVAL expr unit)"), Function(name: "ADDTIME", detail: "ADDTIME(expr1, expr2)"),
        Function(name: "CONVERT_TZ", detail: "CONVERT_TZ(dt, from_tz, to_tz)"), Function(name: "CURDATE", detail: "CURDATE()"),
        Function(name: "CURRENT_DATE", detail: "CURRENT_DATE()"), Function(name: "CURRENT_TIME", detail: "CURRENT_TIME([fsp])"),
        Function(name: "CURRENT_TIMESTAMP", detail: "CURRENT_TIMESTAMP([fsp])"), Function(name: "CURTIME", detail: "CURTIME([fsp])"),
        Function(name: "DATE", detail: "DATE(expr)"), Function(name: "DATE_ADD", detail: "DATE_ADD(date, INTERVAL expr unit)"),
        Function(name: "DATE_FORMAT", detail: "DATE_FORMAT(date, format)"), Function(name: "DATE_SUB", detail: "DATE_SUB(date, INTERVAL expr unit)"),
        Function(name: "DATEDIFF", detail: "DATEDIFF(expr1, expr2)"), Function(name: "DAY", detail: "DAY(date)"), Function(name: "DAYNAME", detail: "DAYNAME(date)"),
        Function(name: "DAYOFMONTH", detail: "DAYOFMONTH(date)"), Function(name: "DAYOFWEEK", detail: "DAYOFWEEK(date)"),
        Function(name: "DAYOFYEAR", detail: "DAYOFYEAR(date)"), Function(name: "EXTRACT", detail: "EXTRACT(unit FROM date)"),
        Function(name: "FROM_DAYS", detail: "FROM_DAYS(n)"), Function(name: "FROM_UNIXTIME", detail: "FROM_UNIXTIME(seconds [, format])"),
        Function(name: "GET_FORMAT", detail: "GET_FORMAT({DATE | TIME | DATETIME}, locale)"), Function(name: "HOUR", detail: "HOUR(time)"),
        Function(name: "LAST_DAY", detail: "LAST_DAY(date)"), Function(name: "LOCALTIME", detail: "LOCALTIME([fsp])"),
        Function(name: "LOCALTIMESTAMP", detail: "LOCALTIMESTAMP([fsp])"), Function(name: "MAKEDATE", detail: "MAKEDATE(year, dayofyear)"),
        Function(name: "MAKETIME", detail: "MAKETIME(hour, minute, second)"), Function(name: "MICROSECOND", detail: "MICROSECOND(expr)"),
        Function(name: "MINUTE", detail: "MINUTE(time)"), Function(name: "MONTH", detail: "MONTH(date)"), Function(name: "MONTHNAME", detail: "MONTHNAME(date)"),
        Function(name: "NOW", detail: "NOW([fsp])"), Function(name: "PERIOD_ADD", detail: "PERIOD_ADD(period, months)"),
        Function(name: "PERIOD_DIFF", detail: "PERIOD_DIFF(period1, period2)"), Function(name: "QUARTER", detail: "QUARTER(date)"),
        Function(name: "SEC_TO_TIME", detail: "SEC_TO_TIME(seconds)"), Function(name: "SECOND", detail: "SECOND(time)"),
        Function(name: "STR_TO_DATE", detail: "STR_TO_DATE(str, format)"), Function(name: "SUBDATE", detail: "SUBDATE(date, INTERVAL expr unit)"),
        Function(name: "SUBTIME", detail: "SUBTIME(expr1, expr2)"), Function(name: "SYSDATE", detail: "SYSDATE([fsp])"), Function(name: "TIME", detail: "TIME(expr)"),
        Function(name: "TIME_FORMAT", detail: "TIME_FORMAT(time, format)"), Function(name: "TIME_TO_SEC", detail: "TIME_TO_SEC(time)"),
        Function(name: "TIMEDIFF", detail: "TIMEDIFF(expr1, expr2)"), Function(name: "TIMESTAMP", detail: "TIMESTAMP(expr [, time])"),
        Function(name: "TIMESTAMPADD", detail: "TIMESTAMPADD(unit, n, datetime)"), Function(name: "TIMESTAMPDIFF", detail: "TIMESTAMPDIFF(unit, from, to)"),
        Function(name: "TO_DAYS", detail: "TO_DAYS(date)"), Function(name: "TO_SECONDS", detail: "TO_SECONDS(expr)"),
        Function(name: "UNIX_TIMESTAMP", detail: "UNIX_TIMESTAMP([date])"), Function(name: "UTC_DATE", detail: "UTC_DATE()"),
        Function(name: "UTC_TIME", detail: "UTC_TIME([fsp])"), Function(name: "UTC_TIMESTAMP", detail: "UTC_TIMESTAMP([fsp])"),
        Function(name: "WEEK", detail: "WEEK(date [, mode])"), Function(name: "WEEKDAY", detail: "WEEKDAY(date)"),
        Function(name: "WEEKOFYEAR", detail: "WEEKOFYEAR(date)"), Function(name: "YEAR", detail: "YEAR(date)"),
        Function(name: "YEARWEEK", detail: "YEARWEEK(date [, mode])"),
        // Casts and character sets.
        Function(name: "CAST", detail: "CAST(expr AS type)"), Function(name: "CONVERT", detail: "CONVERT(expr, type) | CONVERT(expr USING charset)"),
        Function(name: "CHARSET", detail: "CHARSET(str)"), Function(name: "COERCIBILITY", detail: "COERCIBILITY(str)"),
        Function(name: "COLLATION", detail: "COLLATION(str)"),
        // JSON.
        Function(name: "JSON_ARRAY", detail: "JSON_ARRAY(value, …)"), Function(name: "JSON_ARRAY_APPEND", detail: "JSON_ARRAY_APPEND(doc, path, value, …)"),
        Function(name: "JSON_ARRAY_INSERT", detail: "JSON_ARRAY_INSERT(doc, path, value, …)"), Function(name: "JSON_CONTAINS", detail: "JSON_CONTAINS(target, candidate [, path])"),
        Function(name: "JSON_CONTAINS_PATH", detail: "JSON_CONTAINS_PATH(doc, 'one' | 'all', path, …)"), Function(name: "JSON_DEPTH", detail: "JSON_DEPTH(doc)"),
        Function(name: "JSON_EXTRACT", detail: "JSON_EXTRACT(doc, path, …)"), Function(name: "JSON_INSERT", detail: "JSON_INSERT(doc, path, value, …)"),
        Function(name: "JSON_KEYS", detail: "JSON_KEYS(doc [, path])"), Function(name: "JSON_LENGTH", detail: "JSON_LENGTH(doc [, path])"),
        Function(name: "JSON_MERGE_PATCH", detail: "JSON_MERGE_PATCH(doc, doc, …)"), Function(name: "JSON_MERGE_PRESERVE", detail: "JSON_MERGE_PRESERVE(doc, doc, …)"),
        Function(name: "JSON_OBJECT", detail: "JSON_OBJECT(key, value, …)"), Function(name: "JSON_OVERLAPS", detail: "JSON_OVERLAPS(doc1, doc2)"),
        Function(name: "JSON_PRETTY", detail: "JSON_PRETTY(doc)"), Function(name: "JSON_QUOTE", detail: "JSON_QUOTE(str)"),
        Function(name: "JSON_REMOVE", detail: "JSON_REMOVE(doc, path, …)"), Function(name: "JSON_REPLACE", detail: "JSON_REPLACE(doc, path, value, …)"),
        Function(name: "JSON_SCHEMA_VALID", detail: "JSON_SCHEMA_VALID(schema, doc)"),
        Function(name: "JSON_SCHEMA_VALIDATION_REPORT", detail: "JSON_SCHEMA_VALIDATION_REPORT(schema, doc)"),
        Function(name: "JSON_SEARCH", detail: "JSON_SEARCH(doc, 'one' | 'all', str [, escape [, path]])"), Function(name: "JSON_SET", detail: "JSON_SET(doc, path, value, …)"),
        Function(name: "JSON_STORAGE_FREE", detail: "JSON_STORAGE_FREE(doc)"), Function(name: "JSON_STORAGE_SIZE", detail: "JSON_STORAGE_SIZE(doc)"),
        Function(name: "JSON_TABLE", detail: "JSON_TABLE(doc, path COLUMNS (…)) AS alias"), Function(name: "JSON_TYPE", detail: "JSON_TYPE(doc)"),
        Function(name: "JSON_UNQUOTE", detail: "JSON_UNQUOTE(doc)"), Function(name: "JSON_VALID", detail: "JSON_VALID(value)"),
        Function(name: "JSON_VALUE", detail: "JSON_VALUE(doc, path [RETURNING type])"),
        // Information and the session.
        Function(name: "BENCHMARK", detail: "BENCHMARK(count, expr)"), Function(name: "CONNECTION_ID", detail: "CONNECTION_ID()"),
        Function(name: "CURRENT_ROLE", detail: "CURRENT_ROLE()"), Function(name: "CURRENT_USER", detail: "CURRENT_USER()"),
        Function(name: "DATABASE", detail: "DATABASE()"), Function(name: "FOUND_ROWS", detail: "FOUND_ROWS()"),
        Function(name: "ICU_VERSION", detail: "ICU_VERSION()"), Function(name: "LAST_INSERT_ID", detail: "LAST_INSERT_ID([expr])"),
        Function(name: "ROLES_GRAPHML", detail: "ROLES_GRAPHML()"), Function(name: "ROW_COUNT", detail: "ROW_COUNT()"),
        Function(name: "SCHEMA", detail: "SCHEMA()"), Function(name: "SESSION_USER", detail: "SESSION_USER()"),
        Function(name: "SYSTEM_USER", detail: "SYSTEM_USER()"), Function(name: "USER", detail: "USER()"), Function(name: "VERSION", detail: "VERSION()"),
        // Locks, encryption, UUIDs and the rest.
        Function(name: "GET_LOCK", detail: "GET_LOCK(name, timeout)"), Function(name: "IS_FREE_LOCK", detail: "IS_FREE_LOCK(name)"),
        Function(name: "IS_USED_LOCK", detail: "IS_USED_LOCK(name)"), Function(name: "RELEASE_ALL_LOCKS", detail: "RELEASE_ALL_LOCKS()"),
        Function(name: "RELEASE_LOCK", detail: "RELEASE_LOCK(name)"), Function(name: "SLEEP", detail: "SLEEP(seconds)"),
        Function(name: "AES_DECRYPT", detail: "AES_DECRYPT(crypt, key [, iv])"), Function(name: "AES_ENCRYPT", detail: "AES_ENCRYPT(str, key [, iv])"),
        Function(name: "COMPRESS", detail: "COMPRESS(str)"), Function(name: "MD5", detail: "MD5(str)"), Function(name: "RANDOM_BYTES", detail: "RANDOM_BYTES(len)"),
        Function(name: "SHA1", detail: "SHA1(str)"), Function(name: "SHA2", detail: "SHA2(str, bits)"),
        Function(name: "STATEMENT_DIGEST", detail: "STATEMENT_DIGEST(statement)"), Function(name: "STATEMENT_DIGEST_TEXT", detail: "STATEMENT_DIGEST_TEXT(statement)"),
        Function(name: "UNCOMPRESS", detail: "UNCOMPRESS(str)"), Function(name: "UNCOMPRESSED_LENGTH", detail: "UNCOMPRESSED_LENGTH(str)"),
        Function(name: "BIN_TO_UUID", detail: "BIN_TO_UUID(bin [, swap])"), Function(name: "IS_UUID", detail: "IS_UUID(str)"),
        Function(name: "UUID", detail: "UUID()"), Function(name: "UUID_SHORT", detail: "UUID_SHORT()"), Function(name: "UUID_TO_BIN", detail: "UUID_TO_BIN(uuid [, swap])"),
        Function(name: "INET_ATON", detail: "INET_ATON(ip)"), Function(name: "INET_NTOA", detail: "INET_NTOA(n)"),
        Function(name: "INET6_ATON", detail: "INET6_ATON(ip)"), Function(name: "INET6_NTOA", detail: "INET6_NTOA(bin)"),
        Function(name: "IS_IPV4", detail: "IS_IPV4(str)"), Function(name: "IS_IPV6", detail: "IS_IPV6(str)"), Function(name: "MATCH", detail: "MATCH(columns) AGAINST (str [modifier])"),
        Function(name: "NAME_CONST", detail: "NAME_CONST(name, value)"),
        Function(name: "FORMAT_BYTES", detail: "FORMAT_BYTES(count)"), Function(name: "FORMAT_PICO_TIME", detail: "FORMAT_PICO_TIME(picoseconds)"),
        Function(name: "PS_CURRENT_THREAD_ID", detail: "PS_CURRENT_THREAD_ID()"), Function(name: "PS_THREAD_ID", detail: "PS_THREAD_ID(connection_id)"),
        Function(name: "EXTRACTVALUE", detail: "EXTRACTVALUE(xml, xpath)"), Function(name: "UPDATEXML", detail: "UPDATEXML(xml, xpath, new)"),
        Function(name: "WAIT_FOR_EXECUTED_GTID_SET", detail: "WAIT_FOR_EXECUTED_GTID_SET(gtid_set [, timeout])"),
        // Spatial.
        Function(name: "ST_AREA", detail: "ST_Area(polygon)"), Function(name: "ST_ASBINARY", detail: "ST_AsBinary(g [, options])"),
        Function(name: "ST_ASGEOJSON", detail: "ST_AsGeoJSON(g [, digits [, options]])"), Function(name: "ST_ASTEXT", detail: "ST_AsText(g [, options])"),
        Function(name: "ST_BUFFER", detail: "ST_Buffer(g, d)"), Function(name: "ST_CENTROID", detail: "ST_Centroid(g)"),
        Function(name: "ST_CONTAINS", detail: "ST_Contains(g1, g2)"), Function(name: "ST_DISTANCE", detail: "ST_Distance(g1, g2 [, unit])"),
        Function(name: "ST_DISTANCE_SPHERE", detail: "ST_Distance_Sphere(g1, g2 [, radius])"), Function(name: "ST_GEOMFROMGEOJSON", detail: "ST_GeomFromGeoJSON(str [, options [, srid]])"),
        Function(name: "ST_GEOMFROMTEXT", detail: "ST_GeomFromText(wkt [, srid [, options]])"), Function(name: "ST_GEOMFROMWKB", detail: "ST_GeomFromWKB(wkb [, srid [, options]])"),
        Function(name: "ST_INTERSECTS", detail: "ST_Intersects(g1, g2)"), Function(name: "ST_ISVALID", detail: "ST_IsValid(g)"),
        Function(name: "ST_LATITUDE", detail: "ST_Latitude(point)"), Function(name: "ST_LENGTH", detail: "ST_Length(g [, unit])"),
        Function(name: "ST_LONGITUDE", detail: "ST_Longitude(point)"), Function(name: "ST_SRID", detail: "ST_SRID(g [, srid])"),
        Function(name: "ST_TRANSFORM", detail: "ST_Transform(g, srid)"), Function(name: "ST_WITHIN", detail: "ST_Within(g1, g2)"),
        Function(name: "ST_X", detail: "ST_X(point)"), Function(name: "ST_Y", detail: "ST_Y(point)"),
        Function(name: "POINT", detail: "POINT(x, y)"),
    ]

    /// The built-in functions by name, in lower case.
    static let functionsByName: [String: Function] = Dictionary(functions.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })

    /// Keywords MySQL reads as functions before `(`, besides the list above (`CHAR(`, `EXISTS (`, `IN (`).
    static let functionLikeKeywords: Set<String> = ["exists", "in", "over", "using", "values", "row", "array", "against"]

    // MARK: Types

    /// A data type: its name as MySQL writes it, and a note for completions.
    struct TypeName: Hashable, Sendable {
        var name: String
        var detail: String
    }

    /// MySQL’s data types.
    static let types: [TypeName] = [
        TypeName(name: "TINYINT", detail: "−128 to 127, or 0 to 255 UNSIGNED"), TypeName(name: "SMALLINT", detail: "−32,768 to 32,767"),
        TypeName(name: "MEDIUMINT", detail: "−8,388,608 to 8,388,607"), TypeName(name: "INT", detail: "−2,147,483,648 to 2,147,483,647"),
        TypeName(name: "INTEGER", detail: "the same as INT"), TypeName(name: "BIGINT", detail: "64-bit whole numbers"),
        TypeName(name: "DECIMAL", detail: "DECIMAL(precision, scale): exact"), TypeName(name: "NUMERIC", detail: "the same as DECIMAL"),
        TypeName(name: "FLOAT", detail: "4-byte floating point"), TypeName(name: "DOUBLE", detail: "8-byte floating point"),
        TypeName(name: "REAL", detail: "DOUBLE (FLOAT with REAL_AS_FLOAT)"), TypeName(name: "BIT", detail: "BIT(n): 1 to 64 bits"),
        TypeName(name: "BOOLEAN", detail: "TINYINT(1)"), TypeName(name: "BOOL", detail: "TINYINT(1)"),
        TypeName(name: "SERIAL", detail: "BIGINT UNSIGNED NOT NULL AUTO_INCREMENT UNIQUE"),
        TypeName(name: "DATE", detail: "'YYYY-MM-DD'"), TypeName(name: "DATETIME", detail: "DATETIME(fsp): date and time"),
        TypeName(name: "TIMESTAMP", detail: "TIMESTAMP(fsp): stored in UTC"), TypeName(name: "TIME", detail: "TIME(fsp): −838:59:59 to 838:59:59"),
        TypeName(name: "YEAR", detail: "1901 to 2155"), TypeName(name: "CHAR", detail: "CHAR(n): fixed length"),
        TypeName(name: "VARCHAR", detail: "VARCHAR(n): variable length"), TypeName(name: "BINARY", detail: "BINARY(n): fixed-length bytes"),
        TypeName(name: "VARBINARY", detail: "VARBINARY(n): variable-length bytes"), TypeName(name: "TINYTEXT", detail: "up to 255 bytes"),
        TypeName(name: "TEXT", detail: "up to 64 KB"), TypeName(name: "MEDIUMTEXT", detail: "up to 16 MB"), TypeName(name: "LONGTEXT", detail: "up to 4 GB"),
        TypeName(name: "TINYBLOB", detail: "up to 255 bytes"), TypeName(name: "BLOB", detail: "up to 64 KB"), TypeName(name: "MEDIUMBLOB", detail: "up to 16 MB"),
        TypeName(name: "LONGBLOB", detail: "up to 4 GB"), TypeName(name: "ENUM", detail: "ENUM('a', 'b', …): one label"),
        TypeName(name: "SET", detail: "SET('a', 'b', …): several labels"), TypeName(name: "JSON", detail: "JSON documents"),
        TypeName(name: "GEOMETRY", detail: "any spatial value"), TypeName(name: "POINT", detail: "a point"), TypeName(name: "LINESTRING", detail: "a line"),
        TypeName(name: "POLYGON", detail: "a polygon"), TypeName(name: "MULTIPOINT", detail: "points"), TypeName(name: "MULTILINESTRING", detail: "lines"),
        TypeName(name: "MULTIPOLYGON", detail: "polygons"), TypeName(name: "GEOMETRYCOLLECTION", detail: "spatial values"),
        TypeName(name: "SIGNED", detail: "CAST(… AS SIGNED): a signed whole number"), TypeName(name: "UNSIGNED", detail: "CAST(… AS UNSIGNED)"),
        TypeName(name: "NCHAR", detail: "CHAR in utf8mb3"), TypeName(name: "NVARCHAR", detail: "VARCHAR in utf8mb3"),
    ]

    /// The data types’ names, with their other spellings, in lower case.
    static let typeNames: Set<String> = Set(types.map { $0.name.lowercased() }).union([
        "dec", "fixed", "int1", "int2", "int3", "int4", "int8", "middleint", "float4", "float8", "geomcollection", "national", "varcharacter", "long",
        "character",
    ])

    // MARK: Character sets, variables and hints

    /// The character sets an introducer may name (`_utf8mb4'…'`).
    static let characterSets: Set<String> = [
        "armscii8", "ascii", "big5", "binary", "cp1250", "cp1251", "cp1256", "cp1257", "cp850", "cp852", "cp866", "cp932", "dec8", "eucjpms", "euckr",
        "filename", "gb18030", "gb2312", "gbk", "geostd8", "greek", "hebrew", "hp8", "keybcs2", "koi8r", "koi8u", "latin1", "latin2", "latin5", "latin7",
        "macce", "macroman", "sjis", "swe7", "tis620", "ucs2", "ujis", "utf16", "utf16le", "utf32", "utf8", "utf8mb3", "utf8mb4",
    ]

    /// System variables completions offer after `@@`, with what each is. Aurora’s own come only when the server is Aurora.
    static let systemVariables: [(name: String, detail: String)] = [
        ("autocommit", "commit after every statement"), ("auto_increment_increment", "AUTO_INCREMENT step"),
        ("auto_increment_offset", "AUTO_INCREMENT start"), ("character_set_client", "the client’s character set"),
        ("character_set_connection", "literals’ character set"), ("character_set_database", "the database’s character set"),
        ("character_set_results", "results’ character set"), ("character_set_server", "the server’s character set"),
        ("collation_connection", "literals’ collation"), ("collation_database", "the database’s collation"), ("collation_server", "the server’s collation"),
        ("connect_timeout", "seconds to wait for a sign-in"), ("default_storage_engine", "the engine new tables use"),
        ("div_precision_increment", "digits DIV and / add"), ("error_count", "errors of the last statement"), ("event_scheduler", "events run"),
        ("foreign_key_checks", "foreign keys are checked"), ("group_concat_max_len", "GROUP_CONCAT’s longest result"), ("hostname", "the server’s host"),
        ("innodb_buffer_pool_size", "InnoDB’s cache, in bytes"), ("innodb_lock_wait_timeout", "seconds to wait for a row lock"),
        ("innodb_read_only", "InnoDB takes no writes"), ("interactive_timeout", "idle seconds before closing"),
        ("last_insert_id", "the last AUTO_INCREMENT value"), ("local_infile", "LOAD DATA LOCAL is allowed"),
        ("lock_wait_timeout", "seconds to wait for a metadata lock"), ("long_query_time", "seconds that make a query slow"),
        ("lower_case_table_names", "how names’ case is kept"), ("max_allowed_packet", "the largest packet, in bytes"),
        ("max_connections", "connections at once"), ("max_execution_time", "milliseconds a SELECT may run"),
        ("net_read_timeout", "seconds to wait for data"), ("net_write_timeout", "seconds to wait to send"), ("performance_schema", "it’s collecting"),
        ("port", "the server’s port"), ("read_only", "only privileged accounts write"), ("require_secure_transport", "TLS is required"),
        ("server_id", "the server’s ID"), ("sql_mode", "the SQL mode"), ("sql_safe_updates", "UPDATE and DELETE need a key"),
        ("sql_select_limit", "the most rows a SELECT returns"), ("super_read_only", "no account writes"),
        ("system_time_zone", "the server’s time zone"), ("time_zone", "the session’s time zone"), ("transaction_isolation", "the isolation level"),
        ("transaction_read_only", "transactions only read"), ("unique_checks", "unique keys are checked"), ("version", "the server’s version"),
        ("version_comment", "the server’s build"), ("wait_timeout", "idle seconds before closing"), ("warning_count", "warnings of the last statement"),
    ]

    /// Amazon Aurora MySQL’s own system variables.
    static let auroraSystemVariables: [(name: String, detail: String)] = [
        ("aurora_version", "the Aurora MySQL version"), ("aurora_server_id", "the instance’s identifier"),
    ]

    /// The scopes a system variable may name (`@@global.`).
    static let variableScopes: Set<String> = ["global", "session", "local", "persist", "persist_only"]

    /// Optimizer hints’ names.
    static let hintNames: Set<String> = [
        "bka", "no_bka", "bnl", "no_bnl", "derived_condition_pushdown", "no_derived_condition_pushdown", "group_index", "no_group_index", "hash_join",
        "no_hash_join", "index", "no_index", "index_merge", "no_index_merge", "join_fixed_order", "join_order", "join_prefix", "join_suffix",
        "join_index", "no_join_index", "merge", "no_merge", "mrr", "no_mrr", "no_icp", "no_range_optimization", "order_index", "no_order_index",
        "qb_name", "resource_group", "semijoin", "no_semijoin", "skip_scan", "no_skip_scan", "set_var", "subquery", "max_execution_time",
    ]
}
