import Foundation

/// The words of T-SQL that the editor colors, completes and explains: keywords, built-in types, functions and system
/// procedures with their parameters, catalog views and `@@` globals.
enum TSQLVocabulary {
    // MARK: Keywords

    /// SQL Server’s reserved keywords: a name that is one must be quoted (`[order]`).
    static let reservedKeywords: Set<String> = [
        "add", "all", "alter", "and", "any", "as", "asc", "authorization", "backup", "begin", "between", "break", "browse", "bulk", "by",
        "cascade", "case", "check", "checkpoint", "close", "clustered", "coalesce", "collate", "column", "commit", "compute", "constraint",
        "contains", "containstable", "continue", "convert", "create", "cross", "current", "current_date", "current_time", "current_timestamp",
        "current_user", "cursor", "database", "dbcc", "deallocate", "declare", "default", "delete", "deny", "desc", "disk", "distinct",
        "distributed", "double", "drop", "dump", "else", "end", "errlvl", "escape", "except", "exec", "execute", "exists", "exit", "external",
        "fetch", "file", "fillfactor", "for", "foreign", "freetext", "freetexttable", "from", "full", "function", "goto", "grant", "group",
        "having", "holdlock", "identity", "identity_insert", "identitycol", "if", "in", "index", "inner", "insert", "intersect", "into", "is",
        "join", "key", "kill", "left", "like", "lineno", "load", "merge", "national", "nocheck", "nonclustered", "not", "null", "nullif", "of",
        "off", "offsets", "on", "open", "opendatasource", "openquery", "openrowset", "openxml", "option", "or", "order", "outer", "over",
        "percent", "pivot", "plan", "precision", "primary", "print", "proc", "procedure", "public", "raiserror", "read", "readtext",
        "reconfigure", "references", "replication", "restore", "restrict", "return", "revert", "revoke", "right", "rollback", "rowcount",
        "rowguidcol", "rule", "save", "schema", "securityaudit", "select", "semantickeyphrasetable", "semanticsimilaritydetailstable",
        "semanticsimilaritytable", "session_user", "set", "setuser", "shutdown", "some", "statistics", "system_user", "table", "tablesample",
        "textsize", "then", "to", "top", "tran", "transaction", "trigger", "truncate", "try_convert", "tsequal", "union", "unique", "unpivot",
        "update", "updatetext", "use", "user", "values", "varying", "view", "waitfor", "when", "where", "while", "with", "writetext",
    ]

    /// Words that are keywords where T-SQL uses them, but may also be names: options, hints, clauses and object kinds.
    static let otherKeywords: Set<String> = [
        "absent", "absolute", "action", "activation", "after", "aggregate", "algorithm", "allow_page_locks", "allow_row_locks",
        "allow_snapshot_isolation", "always", "ansi_defaults", "ansi_null_dflt_off", "ansi_null_dflt_on", "ansi_nulls", "ansi_padding",
        "ansi_warnings", "append_only", "application", "apply", "arithabort", "arithignore", "array", "assembly", "asymmetric", "at", "atomic",
        "audit", "auto", "auto_close", "auto_create_statistics", "auto_shrink", "auto_update_statistics", "availability", "base64", "before",
        "binary", "both", "broker", "buckets", "bulk_logged", "cache", "called", "caller", "catalog", "catch", "certificate", "change_tracking",
        "check_expiration", "check_policy", "cleanup", "collection", "columns", "columnstore", "committed", "compatibility_level",
        "compression", "concat", "concat_null_yields_null", "contained", "content", "context_info", "continue_after_error", "contract",
        "conversation", "copy_only", "count_rows", "credential", "cube", "cursor_close_on_commit", "cycle", "data", "data_compression",
        "data_source", "date_correlation_optimization", "datefirst", "dateformat", "days", "deadlock_priority", "decryption", "default_database",
        "default_language", "default_schema", "delay", "delayed_durability", "deleted", "dependents", "description", "dialog", "disable",
        "disabled", "document", "drop_existing", "durability", "dynamic", "edge", "elements", "emergency", "enable", "enabled", "encryption",
        "endpoint", "event", "expand", "expiredate", "explicit", "fast", "fast_forward", "filegroup", "filegrowth", "filename",
        "filestream", "filestream_on", "filetable", "filter", "first", "fmtonly", "following", "force", "forced", "forceplan", "forceseek",
        "forcescan", "format", "forward_only", "fulltext", "generated", "get", "global", "go", "governor", "grouping", "hash",
        "hidden", "high", "history_table", "hours", "ignore", "ignore_dup_key", "immediate", "implicit_transactions", "include",
        "include_null_values", "increment", "infinite", "init", "inline", "inserted", "insensitive", "instead", "io", "isolation", "json",
        "keep", "keepfixed", "keyset", "language", "last", "ledger", "level", "list", "local", "location", "lock_escalation", "lock_timeout",
        "log", "login", "loop", "low", "manual", "mark", "masked", "master", "matched", "max", "maxdop", "maxrecursion", "maxsize", "maxvalue",
        "member", "memory_optimized", "message", "minutes", "minvalue", "mirror", "modify", "move", "multi_user", "name", "native_compilation",
        "next", "no", "noexec", "noexpand", "nolock", "none", "norecompute", "norecovery", "normal", "nounload", "nowait", "nocount",
        "numeric_roundabort", "object", "offline", "offset", "online", "only", "openjson", "operation_mode", "optimistic", "optimize",
        "out", "output", "owner", "pad_index", "page", "paglock", "parameterization", "parseonly", "partial", "partition", "password", "path",
        "pause", "period", "persisted", "policy", "population", "preceding", "prior", "priority", "privileges", "procedure_name",
        "profile", "property", "provider", "query_store", "queue", "quoted_identifier", "range", "raw", "read_committed_snapshot", "read_only",
        "read_write", "readcommitted", "readonly", "readpast", "readuncommitted", "rebuild", "receive", "recompile", "recovery", "recursive",
        "relative", "remove", "reorganize", "repeatable", "repeatableread", "replace", "replica", "resample", "resource", "restart",
        "restricted_user", "result", "resumable", "resume", "retention", "returns", "role", "rollup", "root", "route", "row", "rowlock", "rows",
        "schemabinding", "schema_and_data", "schema_only", "scheme", "scroll", "scroll_locks", "search", "security", "self", "send", "sequence",
        "serializable", "server", "service", "session", "sets", "showplan_all", "showplan_text", "showplan_xml", "simple", "single_user", "size",
        "snapshot", "sort_in_tempdb", "source", "sparse", "specification", "start", "state", "static", "statistics_norecompute", "stats",
        "status", "stop", "stopat", "stoplist", "supported", "switch", "symmetric", "synonym", "system", "system_time", "system_versioning",
        "tablock", "tablockx", "target", "ties", "time", "timeout", "trustworthy", "try", "type", "type_warning", "unbounded", "uncommitted",
        "unlimited", "unknown", "updlock", "user_db", "using", "value", "verbose", "view_metadata", "windows", "within", "without",
        "without_array_wrapper", "work", "xact_abort", "xlock", "xml", "xmlnamespaces", "xmlschema", "zone", "throw",
    ]

    /// Every keyword, reserved or not.
    static let keywords: Set<String> = reservedKeywords.union(otherKeywords)

    /// Pseudo-columns written with a `$`: MERGE’s action, a table’s identity and row GUID, partitions and graph columns.
    static let pseudoColumns: Set<String> = [
        "$action", "$identity", "$rowguid", "$partition", "$node_id", "$edge_id", "$from_id", "$to_id", "$graph_id",
    ]

    /// Keywords that stand for a value without parentheses: `CURRENT_TIMESTAMP`, `CURRENT_USER`…
    static let valueKeywords: Set<String> = [
        "current_timestamp", "current_user", "session_user", "system_user", "user", "current_date",
    ]

    // MARK: Types

    /// SQL Server’s built-in types.
    static let types: [(name: String, detail: String)] = [
        ("bigint", "−2⁶³ to 2⁶³−1"), ("int", "−2³¹ to 2³¹−1"), ("smallint", "−32,768 to 32,767"), ("tinyint", "0 to 255"), ("bit", "0, 1 or NULL"),
        ("decimal", "decimal(precision, scale)"), ("numeric", "numeric(precision, scale)"), ("money", "eight bytes, four decimal places"),
        ("smallmoney", "four bytes, four decimal places"), ("float", "float(n): binary floating point"), ("real", "float(24)"),
        ("date", "a day"), ("time", "time(precision): a time of day"), ("datetime2", "datetime2(precision): a date and time"),
        ("datetimeoffset", "datetimeoffset(precision): a date and time with an offset"), ("datetime", "a date and time to 1/300 s"),
        ("smalldatetime", "a date and time to the minute"), ("char", "char(n): fixed-length text"), ("varchar", "varchar(n | max): text"),
        ("text", "old large text: use varchar(max)"), ("nchar", "nchar(n): fixed-length Unicode text"),
        ("nvarchar", "nvarchar(n | max): Unicode text"), ("ntext", "old large Unicode text: use nvarchar(max)"),
        ("binary", "binary(n): fixed-length bytes"), ("varbinary", "varbinary(n | max): bytes"), ("image", "old large bytes: use varbinary(max)"),
        ("uniqueidentifier", "a GUID"), ("xml", "an XML document or fragment"), ("json", "a JSON document (SQL Server 2025)"),
        ("vector", "vector(dimensions): numbers for similarity search (SQL Server 2025)"), ("sql_variant", "a value of most other types"),
        ("hierarchyid", "a position in a tree"), ("geometry", "planar spatial data"), ("geography", "round-earth spatial data"),
        ("rowversion", "a number the server bumps on every change"), ("timestamp", "old name of rowversion"), ("sysname", "nvarchar(128) NOT NULL"),
        ("cursor", "a cursor variable"), ("table", "a table variable"),
    ]

    /// The built-in types’ names, for lookups.
    static let typeNames: Set<String> = Set(types.map(\.name))

    // MARK: Functions

    /// A built-in function or a system procedure: how it’s called, what it returns, and what it does.
    struct Routine: Sendable {
        /// Its name as written: `DATEADD`, `sp_help`.
        var name: String
        /// Its parameters in order: optional ones in brackets (`[style]`), a repeating one ending in `…`.
        var parameters: [String]
        /// What it returns, empty for procedures.
        var returns: String
        /// One sentence about what it does.
        var summary: String
        /// It returns a table (FROM and APPLY take it).
        var isTableValued = false
        /// The first version that has it (SQL Server’s major version: 14 is 2017), when it’s newer than 2017.
        var since: Int?
    }

    /// Reads the compact form the lists below are written in: parameters separated by `;`.
    private static func routine(_ name: String, _ parameters: String, _ returns: String, _ summary: String, table: Bool = false, since: Int? = nil) -> Routine {
        Routine(name: name, parameters: parameters.isEmpty ? [] : parameters.components(separatedBy: "; "), returns: returns, summary: summary,
                isTableValued: table, since: since)
    }

    /// Built-in functions, with their usual parameters.
    static let functions: [Routine] = [
        // Aggregates
        routine("AVG", "[ALL | DISTINCT] expression", "numeric", "The average of the values, NULLs left out."),
        routine("CHECKSUM_AGG", "[ALL | DISTINCT] expression", "int", "A checksum of the values in a group."),
        routine("COUNT", "* | [ALL | DISTINCT] expression", "int", "The number of rows, or of values that aren’t NULL."),
        routine("COUNT_BIG", "* | [ALL | DISTINCT] expression", "bigint", "COUNT as a bigint."),
        routine("GROUPING", "column", "tinyint", "1 for a row ROLLUP, CUBE or GROUPING SETS added for the column, else 0."),
        routine("GROUPING_ID", "column…", "int", "The bits of GROUPING for each column, as a number."),
        routine("MAX", "expression", "the expression’s type", "The largest value."),
        routine("MIN", "expression", "the expression’s type", "The smallest value."),
        routine("SUM", "[ALL | DISTINCT] expression", "numeric", "The sum of the values."),
        routine("STDEV", "[ALL | DISTINCT] expression", "float", "The sample standard deviation."),
        routine("STDEVP", "[ALL | DISTINCT] expression", "float", "The population standard deviation."),
        routine("VAR", "[ALL | DISTINCT] expression", "float", "The sample variance."),
        routine("VARP", "[ALL | DISTINCT] expression", "float", "The population variance."),
        routine("STRING_AGG", "expression; separator", "nvarchar or varchar", "The values joined by the separator; WITHIN GROUP (ORDER BY …) orders them."),
        routine("APPROX_COUNT_DISTINCT", "expression", "bigint", "About how many distinct values there are, using little memory."),
        routine("APPROX_PERCENTILE_CONT", "percentile", "float", "An approximate interpolated percentile; WITHIN GROUP (ORDER BY …) follows.", since: 16),
        routine("APPROX_PERCENTILE_DISC", "percentile", "the ordering’s type", "An approximate percentile from the values; WITHIN GROUP (ORDER BY …) follows.", since: 16),
        routine("PRODUCT", "[ALL | DISTINCT] expression", "float", "The product of the values.", since: 17),
        // Ranking and window functions
        routine("ROW_NUMBER", "", "bigint", "Numbers the rows of each partition from 1, in the OVER clause’s order."),
        routine("RANK", "", "bigint", "Each row’s rank, ties sharing a rank and leaving gaps."),
        routine("DENSE_RANK", "", "bigint", "Each row’s rank, ties sharing a rank without gaps."),
        routine("NTILE", "groups", "bigint", "Which of so many groups of about equal size each row falls in."),
        routine("LAG", "expression; [offset]; [default]", "the expression’s type", "A value from a row before this one in the partition."),
        routine("LEAD", "expression; [offset]; [default]", "the expression’s type", "A value from a row after this one in the partition."),
        routine("FIRST_VALUE", "expression", "the expression’s type", "The value in the window frame’s first row."),
        routine("LAST_VALUE", "expression", "the expression’s type", "The value in the window frame’s last row."),
        routine("CUME_DIST", "", "float", "The share of rows up to and including this one."),
        routine("PERCENT_RANK", "", "float", "The row’s relative rank, from 0 to 1."),
        routine("PERCENTILE_CONT", "percentile", "float", "An interpolated percentile; WITHIN GROUP (ORDER BY …) follows."),
        routine("PERCENTILE_DISC", "percentile", "the ordering’s type", "A percentile taken from the values; WITHIN GROUP (ORDER BY …) follows."),
        // Text
        routine("ASCII", "character_expression", "int", "The code of the first character."),
        routine("CHAR", "integer_expression", "char(1)", "The character with that code."),
        routine("CHARINDEX", "expression_to_find; expression_to_search; [start_location]", "int", "Where the text is first found, from 1; 0 when it isn’t."),
        routine("CONCAT", "value; value…", "nvarchar or varchar", "The values joined, NULLs taken as empty."),
        routine("CONCAT_WS", "separator; value; value…", "nvarchar or varchar", "The values joined by the separator, NULLs left out."),
        routine("DATALENGTH", "expression", "int", "The bytes a value takes."),
        routine("DIFFERENCE", "character_expression; character_expression", "int", "How alike two SOUNDEX codes are, from 0 to 4."),
        routine("FORMAT", "value; format; [culture]", "nvarchar", "A value laid out with a .NET format string."),
        routine("LEFT", "character_expression; length", "nvarchar or varchar", "The first characters."),
        routine("LEN", "string_expression", "int", "The number of characters, trailing spaces left out."),
        routine("LOWER", "character_expression", "nvarchar or varchar", "The text in lower case."),
        routine("LTRIM", "character_expression; [characters]", "nvarchar or varchar", "The text without leading spaces (or characters)."),
        routine("NCHAR", "integer_expression", "nchar(1)", "The Unicode character with that code."),
        routine("PATINDEX", "pattern; expression", "int", "Where a LIKE pattern is first found, from 1; 0 when it isn’t."),
        routine("QUOTENAME", "character_string; [quote_character]", "nvarchar(258)", "The text as a quoted name: [Order Lines]."),
        routine("REPLACE", "string_expression; string_pattern; string_replacement", "nvarchar or varchar", "The text with each match replaced."),
        routine("REPLICATE", "string_expression; count", "nvarchar or varchar", "The text repeated."),
        routine("REVERSE", "string_expression", "nvarchar or varchar", "The text backwards."),
        routine("RIGHT", "character_expression; length", "nvarchar or varchar", "The last characters."),
        routine("RTRIM", "character_expression; [characters]", "nvarchar or varchar", "The text without trailing spaces (or characters)."),
        routine("SOUNDEX", "character_expression", "varchar(4)", "A four-character code for how the text sounds."),
        routine("SPACE", "count", "varchar", "That many spaces."),
        routine("STR", "float_expression; [length]; [decimal]", "varchar", "A number as right-aligned text."),
        routine("STRING_ESCAPE", "text; type", "nvarchar(max)", "The text with characters escaped for JSON."),
        routine("STRING_SPLIT", "string; separator; [enable_ordinal]", "table (value, ordinal)", "The text split at a one-character separator.", table: true),
        routine("STUFF", "character_expression; start; length; replace_with_expression", "nvarchar or varchar", "The text with a stretch replaced."),
        routine("SUBSTRING", "expression; start; length", "nvarchar, varchar or varbinary", "Part of the text, from start (counting from 1)."),
        routine("TRANSLATE", "input_string; characters; translations", "nvarchar or varchar", "The text with each character replaced by the one in its place."),
        routine("TRIM", "[LEADING | TRAILING | BOTH] [characters FROM] string", "nvarchar or varchar", "The text without leading and trailing spaces (or characters)."),
        routine("UNICODE", "ncharacter_expression", "int", "The Unicode code of the first character."),
        routine("UPPER", "character_expression", "nvarchar or varchar", "The text in capitals."),
        routine("UNISTR", "character_expression; [unicode_escape_character]", "nvarchar", "The text with \\XXXX escapes made characters.", since: 17),
        routine("REGEXP_LIKE", "string_expression; pattern_expression; [flags]", "bit", "Whether the text matches a regular expression.", since: 17),
        routine("REGEXP_REPLACE", "string_expression; pattern_expression; [string_replacement]; [start]; [occurrence]; [flags]", "nvarchar or varchar",
                "The text with regular expression matches replaced.", since: 17),
        routine("REGEXP_SUBSTR", "string_expression; pattern_expression; [start]; [occurrence]; [flags]; [group]", "nvarchar or varchar",
                "The text a regular expression matches.", since: 17),
        routine("REGEXP_INSTR", "string_expression; pattern_expression; [start]; [occurrence]; [return_option]; [flags]; [group]", "int",
                "Where a regular expression matches.", since: 17),
        routine("REGEXP_COUNT", "string_expression; pattern_expression; [start]; [flags]", "int", "How many times a regular expression matches.", since: 17),
        routine("REGEXP_MATCHES", "string_expression; pattern_expression; [flags]", "table", "Every match of a regular expression, as rows.", table: true, since: 17),
        routine("REGEXP_SPLIT_TO_TABLE", "string_expression; pattern_expression; [flags]", "table", "The text split where a regular expression matches.", table: true, since: 17),
        // Dates and times
        routine("GETDATE", "", "datetime", "The server’s date and time now."),
        routine("GETUTCDATE", "", "datetime", "The date and time now in UTC."),
        routine("SYSDATETIME", "", "datetime2(7)", "The server’s date and time now, to 100 ns."),
        routine("SYSUTCDATETIME", "", "datetime2(7)", "The date and time now in UTC, to 100 ns."),
        routine("SYSDATETIMEOFFSET", "", "datetimeoffset(7)", "The date and time now with the server’s offset."),
        routine("DATEADD", "datepart; number; date", "the date’s type", "The date with a number of dateparts added."),
        routine("DATEDIFF", "datepart; startdate; enddate", "int", "How many datepart boundaries lie between two dates."),
        routine("DATEDIFF_BIG", "datepart; startdate; enddate", "bigint", "DATEDIFF as a bigint."),
        routine("DATENAME", "datepart; date", "nvarchar", "A part of a date as text: “March”, “Friday”."),
        routine("DATEPART", "datepart; date", "int", "A part of a date as a number."),
        routine("DATE_BUCKET", "datepart; number; date; [origin]", "the date’s type", "The start of the bucket of that size the date falls in.", since: 16),
        routine("DATETRUNC", "datepart; date", "the date’s type", "The date cut down to the datepart.", since: 16),
        routine("DAY", "date", "int", "The day of the month."),
        routine("MONTH", "date", "int", "The month, from 1."),
        routine("YEAR", "date", "int", "The year."),
        routine("EOMONTH", "start_date; [month_to_add]", "date", "The last day of the month."),
        routine("DATEFROMPARTS", "year; month; day", "date", "A date from its parts."),
        routine("DATETIME2FROMPARTS", "year; month; day; hour; minute; seconds; fractions; precision", "datetime2", "A datetime2 from its parts."),
        routine("DATETIMEFROMPARTS", "year; month; day; hour; minute; seconds; milliseconds", "datetime", "A datetime from its parts."),
        routine("DATETIMEOFFSETFROMPARTS", "year; month; day; hour; minute; seconds; fractions; hour_offset; minute_offset; precision", "datetimeoffset",
                "A datetimeoffset from its parts."),
        routine("SMALLDATETIMEFROMPARTS", "year; month; day; hour; minute", "smalldatetime", "A smalldatetime from its parts."),
        routine("TIMEFROMPARTS", "hour; minute; seconds; fractions; precision", "time", "A time from its parts."),
        routine("ISDATE", "expression", "int", "1 when the text reads as a datetime, else 0."),
        routine("SWITCHOFFSET", "datetimeoffset_expression; time_zone", "datetimeoffset", "The same instant with another offset."),
        routine("TODATETIMEOFFSET", "datetime_expression; time_zone", "datetimeoffset", "A date and time given an offset."),
        routine("CURRENT_TIMEZONE", "", "nvarchar", "The server’s time zone."),
        routine("CURRENT_TIMEZONE_ID", "", "nvarchar", "The server’s time zone’s ID."),
        // Mathematics
        routine("ABS", "numeric_expression", "the expression’s type", "The value without its sign."),
        routine("ACOS", "float_expression", "float", "The arccosine, in radians."),
        routine("ASIN", "float_expression", "float", "The arcsine, in radians."),
        routine("ATAN", "float_expression", "float", "The arctangent, in radians."),
        routine("ATN2", "float_expression; float_expression", "float", "The angle of a point (y, x), in radians."),
        routine("CEILING", "numeric_expression", "the expression’s type", "The smallest whole number not below the value."),
        routine("COS", "float_expression", "float", "The cosine of an angle in radians."),
        routine("COT", "float_expression", "float", "The cotangent of an angle in radians."),
        routine("DEGREES", "numeric_expression", "the expression’s type", "Radians in degrees."),
        routine("EXP", "float_expression", "float", "e to the power of the value."),
        routine("FLOOR", "numeric_expression", "the expression’s type", "The largest whole number not above the value."),
        routine("LOG", "float_expression; [base]", "float", "The natural logarithm, or one in another base."),
        routine("LOG10", "float_expression", "float", "The base-10 logarithm."),
        routine("PI", "", "float", "π."),
        routine("POWER", "float_expression; y", "the expression’s type", "The value to the power of y."),
        routine("RADIANS", "numeric_expression", "the expression’s type", "Degrees in radians."),
        routine("RAND", "[seed]", "float", "A random number from 0 up to 1."),
        routine("ROUND", "numeric_expression; length; [function]", "the expression’s type", "The value rounded (or cut, with a function other than 0) to length places."),
        routine("SIGN", "numeric_expression", "the expression’s type", "−1, 0 or 1."),
        routine("SIN", "float_expression", "float", "The sine of an angle in radians."),
        routine("SQRT", "float_expression", "float", "The square root."),
        routine("SQUARE", "float_expression", "float", "The value squared."),
        routine("TAN", "float_expression", "float", "The tangent of an angle in radians."),
        routine("GREATEST", "expression; expression…", "the arguments’ type", "The largest of the values.", since: 16),
        routine("LEAST", "expression; expression…", "the arguments’ type", "The smallest of the values.", since: 16),
        routine("LEFT_SHIFT", "expression; shift_amount", "the expression’s type", "The bits shifted left.", since: 16),
        routine("RIGHT_SHIFT", "expression; shift_amount", "the expression’s type", "The bits shifted right.", since: 16),
        routine("BIT_COUNT", "expression", "the expression’s type", "How many bits are 1.", since: 16),
        routine("GET_BIT", "expression; bit_offset", "bit", "One bit of the value.", since: 16),
        routine("SET_BIT", "expression; bit_offset; [bit_value]", "the expression’s type", "The value with one bit set.", since: 16),
        // Conversions
        routine("CAST", "expression AS data_type", "data_type", "The value converted to a type."),
        routine("CONVERT", "data_type; expression; [style]", "data_type", "The value converted to a type, dates and numbers in a style."),
        routine("PARSE", "string_value AS data_type [USING culture]", "data_type", "Text read as a date or number in a culture."),
        routine("TRY_CAST", "expression AS data_type", "data_type", "CAST, or NULL when the value doesn’t convert."),
        routine("TRY_CONVERT", "data_type; expression; [style]", "data_type", "CONVERT, or NULL when the value doesn’t convert."),
        routine("TRY_PARSE", "string_value AS data_type [USING culture]", "data_type", "PARSE, or NULL when the text doesn’t read."),
        // Choices and NULLs
        routine("CHOOSE", "index; value; value…", "the values’ type", "The value at a position, from 1."),
        routine("IIF", "boolean_expression; true_value; false_value", "the values’ type", "One value or the other."),
        routine("COALESCE", "expression; expression…", "the arguments’ type", "The first value that isn’t NULL."),
        routine("NULLIF", "expression; expression", "the first’s type", "NULL when both are equal, else the first."),
        routine("ISNULL", "check_expression; replacement_value", "the first’s type", "The replacement when the value is NULL."),
        // JSON
        routine("ISJSON", "expression; [json_type_constraint]", "bit", "Whether the text is valid JSON."),
        routine("JSON_VALUE", "expression; path", "nvarchar(4000)", "A scalar from JSON text."),
        routine("JSON_QUERY", "expression; [path]", "nvarchar(max)", "An object or array from JSON text."),
        routine("JSON_MODIFY", "expression; path; new_value", "nvarchar(max)", "JSON text with one value changed."),
        routine("JSON_OBJECT", "[key : value…]", "nvarchar(max)", "A JSON object from keys and values.", since: 16),
        routine("JSON_ARRAY", "[value…]", "nvarchar(max)", "A JSON array from values.", since: 16),
        routine("JSON_PATH_EXISTS", "value_expression; sql_json_path", "bit", "Whether a path is in JSON text.", since: 16),
        routine("JSON_OBJECTAGG", "key : value", "json", "A JSON object of a group’s keys and values.", since: 17),
        routine("JSON_ARRAYAGG", "value_expression", "json", "A JSON array of a group’s values.", since: 17),
        routine("JSON_CONTAINS", "target_expression; search_value_expression; [path_expression]; [search_mode]", "int",
                "Whether JSON holds a value.", since: 17),
        routine("OPENJSON", "json_expression; [path]", "table", "JSON as rows; WITH (…) names their columns.", table: true),
        // The server and the session
        routine("NEWID", "", "uniqueidentifier", "A new random GUID."),
        routine("NEWSEQUENTIALID", "", "uniqueidentifier", "A GUID larger than the last on this computer (column defaults only)."),
        routine("SCOPE_IDENTITY", "", "numeric(38,0)", "The last identity value made in this scope."),
        routine("IDENT_CURRENT", "table_or_view", "numeric(38,0)", "The last identity value made for a table, in any session."),
        routine("IDENT_INCR", "table_or_view", "numeric", "A table’s identity step."),
        routine("IDENT_SEED", "table_or_view", "numeric", "A table’s identity seed."),
        routine("ISNUMERIC", "expression", "int", "1 when the value reads as some kind of number."),
        routine("ERROR_LINE", "", "int", "In CATCH: the line of the error."),
        routine("ERROR_MESSAGE", "", "nvarchar(4000)", "In CATCH: the error’s text."),
        routine("ERROR_NUMBER", "", "int", "In CATCH: the error’s number."),
        routine("ERROR_PROCEDURE", "", "nvarchar(128)", "In CATCH: the procedure or trigger it came from."),
        routine("ERROR_SEVERITY", "", "int", "In CATCH: the error’s severity."),
        routine("ERROR_STATE", "", "int", "In CATCH: the error’s state."),
        routine("XACT_STATE", "", "smallint", "1 in a transaction that can commit, −1 in one that can only roll back, 0 outside one."),
        routine("HOST_NAME", "", "nvarchar(128)", "The client computer’s name."),
        routine("APP_NAME", "", "nvarchar(128)", "The application name the session gave."),
        routine("SESSION_CONTEXT", "key", "sql_variant", "A value sp_set_session_context stored for the session."),
        routine("CONTEXT_INFO", "", "varbinary(128)", "The session’s CONTEXT_INFO."),
        routine("FORMATMESSAGE", "msg_number_or_string; [param_value…]", "nvarchar", "A message with its placeholders filled in."),
        routine("BINARY_CHECKSUM", "* | expression…", "int", "A checksum of a row or values, case-sensitive."),
        routine("CHECKSUM", "* | expression…", "int", "A hash of a row or values."),
        routine("HASHBYTES", "algorithm; input", "varbinary(8000)", "A hash: 'SHA2_256' or 'SHA2_512'."),
        routine("COMPRESS", "expression", "varbinary(max)", "The value compressed with GZIP."),
        routine("DECOMPRESS", "expression", "varbinary(max)", "A GZIP value uncompressed."),
        routine("CONNECTIONPROPERTY", "property", "sql_variant", "A fact about this connection."),
        routine("CURRENT_REQUEST_ID", "", "smallint", "This request’s ID in the session."),
        routine("CURRENT_TRANSACTION_ID", "", "bigint", "This transaction’s ID."),
        routine("MIN_ACTIVE_ROWVERSION", "", "binary(8)", "The lowest rowversion still in a transaction."),
        routine("ROWCOUNT_BIG", "", "bigint", "The rows the last statement touched."),
        routine("GETANSINULL", "[database]", "int", "The database’s default nullability for new columns."),
        routine("CURSOR_STATUS", "scope; cursor_name", "smallint", "Whether a cursor is open and has rows."),
        routine("COLUMNS_UPDATED", "", "varbinary", "In a trigger: a bit for each column the statement changed."),
        routine("TRIGGER_NESTLEVEL", "[object_id]; [trigger_type]; [trigger_event_category]", "int", "How deeply triggers are nested."),
        routine("EVENTDATA", "", "xml", "In a DDL or logon trigger: what happened."),
        routine("GENERATE_SERIES", "start; stop; [step]", "table (value)", "Numbers from start to stop.", table: true, since: 16),
        routine("PARSENAME", "object_name; object_piece", "nchar", "One part of a dotted name: 1 is the object, 4 the server."),
        // Metadata
        routine("OBJECT_ID", "object_name; [object_type]", "int", "An object’s ID, NULL when there’s none."),
        routine("OBJECT_NAME", "object_id; [database_id]", "sysname", "An object’s name."),
        routine("OBJECT_SCHEMA_NAME", "object_id; [database_id]", "sysname", "The schema an object is in."),
        routine("OBJECT_DEFINITION", "object_id", "nvarchar(max)", "The text that defines a module."),
        routine("OBJECTPROPERTY", "id; property", "int", "A fact about an object."),
        routine("OBJECTPROPERTYEX", "id; property", "sql_variant", "A fact about an object."),
        routine("COL_NAME", "table_id; column_id", "sysname", "A column’s name."),
        routine("COL_LENGTH", "table; column", "smallint", "A column’s length in bytes."),
        routine("COLUMNPROPERTY", "id; column; property", "int", "A fact about a column or parameter."),
        routine("DB_ID", "[database_name]", "int", "A database’s ID."),
        routine("DB_NAME", "[database_id]", "nvarchar(128)", "A database’s name, the current one’s without an ID."),
        routine("SCHEMA_ID", "[schema_name]", "int", "A schema’s ID."),
        routine("SCHEMA_NAME", "[schema_id]", "sysname", "A schema’s name, the default one’s without an ID."),
        routine("TYPE_ID", "type_name", "int", "A type’s ID."),
        routine("TYPE_NAME", "type_id", "sysname", "A type’s name."),
        routine("TYPEPROPERTY", "type; property", "int", "A fact about a type."),
        routine("INDEX_COL", "table_or_view_name; index_id; key_id", "nvarchar(128)", "The name of an index’s key column."),
        routine("INDEXKEY_PROPERTY", "object_id; index_id; key_id; property", "int", "A fact about an index key."),
        routine("INDEXPROPERTY", "object_id; index_or_statistics_name; property", "int", "A fact about an index or statistics."),
        routine("DATABASEPROPERTYEX", "database; property", "sql_variant", "A fact about a database."),
        routine("SERVERPROPERTY", "property", "sql_variant", "A fact about the server: 'ProductVersion', 'Edition'…"),
        routine("FILE_IDEX", "file_name", "int", "A database file’s ID."),
        routine("FILE_NAME", "file_id", "nvarchar(128)", "A database file’s name."),
        routine("FILEGROUP_ID", "filegroup_name", "int", "A filegroup’s ID."),
        routine("FILEGROUP_NAME", "filegroup_id", "nvarchar(128)", "A filegroup’s name."),
        routine("FILEPROPERTY", "file_name; property", "int", "A fact about a database file: 'SpaceUsed'…"),
        routine("FULLTEXTCATALOGPROPERTY", "catalog_name; property", "int", "A fact about a full-text catalog."),
        routine("STATS_DATE", "object_id; stats_id", "datetime", "When statistics were last updated."),
        routine("APPLOCK_MODE", "database_principal; resource_name; lock_owner", "nvarchar(32)", "The application lock a session holds."),
        routine("APPLOCK_TEST", "database_principal; resource_name; lock_mode; lock_owner", "smallint", "Whether an application lock could be had."),
        // Security
        routine("USER_NAME", "[id]", "nvarchar(128)", "A database user’s name, the current one’s without an ID."),
        routine("SUSER_NAME", "[server_user_id]", "nvarchar(128)", "A login’s name."),
        routine("SUSER_SNAME", "[server_user_sid]", "nvarchar(128)", "A login’s name from its SID, the current one’s without."),
        routine("SUSER_ID", "[login]", "int", "A login’s ID."),
        routine("SUSER_SID", "[login]; [param2]", "varbinary(85)", "A login’s SID."),
        routine("ORIGINAL_LOGIN", "", "sysname", "The login that connected, before any EXECUTE AS."),
        routine("IS_MEMBER", "group_or_role", "int", "Whether the user is in a Windows group or database role."),
        routine("IS_ROLEMEMBER", "role; [database_principal]", "int", "Whether a principal is in a database role."),
        routine("IS_SRVROLEMEMBER", "role; [login]", "int", "Whether a login is in a server role."),
        routine("HAS_PERMS_BY_NAME", "securable; securable_class; permission; [sub_securable]; [sub_securable_class]", "int",
                "Whether the user has a permission."),
        routine("HAS_DBACCESS", "database_name", "int", "Whether the user may use a database."),
        routine("LOGINPROPERTY", "login_name; property_name", "sql_variant", "A fact about a SQL login’s password policy."),
        routine("PWDCOMPARE", "clear_text_password; password_hash; [version]", "int", "Whether a password matches a hash."),
        routine("DATABASE_PRINCIPAL_ID", "[principal_name]", "int", "A database principal’s ID."),
        routine("SESSIONPROPERTY", "option", "sql_variant", "A SET option’s value for the session."),
        // Encryption
        routine("ENCRYPTBYKEY", "key_guid; cleartext; [add_authenticator]; [authenticator]", "varbinary(8000)", "Text encrypted with an open symmetric key."),
        routine("DECRYPTBYKEY", "ciphertext; [add_authenticator]; [authenticator]", "varbinary(8000)", "Text decrypted with an open symmetric key."),
        routine("ENCRYPTBYPASSPHRASE", "passphrase; cleartext; [add_authenticator]; [authenticator]", "varbinary(8000)", "Text encrypted with a passphrase."),
        routine("DECRYPTBYPASSPHRASE", "passphrase; ciphertext; [add_authenticator]; [authenticator]", "varbinary(8000)", "Text decrypted with a passphrase."),
        routine("KEY_GUID", "key_name", "uniqueidentifier", "A symmetric key’s GUID."),
        routine("KEY_ID", "key_name", "int", "A symmetric key’s ID."),
        routine("CERT_ID", "cert_name", "int", "A certificate’s ID."),
        routine("ENCRYPTBYCERT", "certificate_id; cleartext", "varbinary(8000)", "Text encrypted with a certificate."),
        routine("DECRYPTBYCERT", "certificate_id; ciphertext; [cert_password]", "varbinary(8000)", "Text decrypted with a certificate."),
        // Rowsets and searches
        routine("OPENROWSET", "provider_or_bulk_options…", "table", "Rows from a file or another data source.", table: true),
        routine("OPENQUERY", "linked_server; query", "table", "Rows from a query run on a linked server.", table: true),
        routine("OPENDATASOURCE", "provider_name; init_string", "a data source", "Another server, reached without a linked server."),
        routine("OPENXML", "idoc; rowpattern; [flags]", "table", "Rows from an XML document sp_xml_preparedocument read.", table: true),
        routine("CONTAINSTABLE", "table; column; contains_search_condition; [language]; [top_n]", "table (KEY, RANK)",
                "Full-text matches with their rank.", table: true),
        routine("FREETEXTTABLE", "table; column; freetext_string; [language]; [top_n]", "table (KEY, RANK)",
                "Full-text matches by meaning, with their rank.", table: true),
        routine("CONTAINS", "column; contains_search_condition", "a condition", "Whether a full-text column matches words or phrases."),
        routine("FREETEXT", "column; freetext_string", "a condition", "Whether a full-text column matches by meaning."),
        // Vectors and graphs
        routine("VECTOR_DISTANCE", "distance_metric; vector1; vector2", "float", "How far apart two vectors are: 'cosine', 'euclidean' or 'dot'.", since: 17),
        routine("VECTOR_NORM", "vector; norm_type", "float", "A vector’s length.", since: 17),
        routine("VECTOR_NORMALIZE", "vector; norm_type", "vector", "A vector scaled to length 1.", since: 17),
        routine("VECTORPROPERTY", "vector; property", "sql_variant", "A fact about a vector: 'Dimensions', 'BaseType'.", since: 17),
        routine("NODE_ID_FROM_PARTS", "object_id; graph_id", "nvarchar(1000)", "A graph node’s $node_id from its parts."),
        routine("EDGE_ID_FROM_PARTS", "object_id; graph_id; from_object_id; from_graph_id; to_object_id; to_graph_id", "nvarchar(1000)",
                "A graph edge’s $edge_id from its parts."),
        routine("OBJECT_ID_FROM_NODE_ID", "node_id", "int", "The node table a $node_id belongs to."),
        routine("GRAPH_ID_FROM_NODE_ID", "node_id", "bigint", "A node’s graph ID."),
    ]

    /// The functions by their name in lower case.
    static let functionsByName: [String: Routine] = Dictionary(functions.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })

    /// Built-in functions whose name is also a keyword, which take parentheses after them: `COALESCE(…)`, `LEFT(…)`.
    static let functionKeywords: Set<String> = [
        "coalesce", "convert", "nullif", "try_convert", "left", "right", "openquery", "openrowset", "opendatasource", "openxml", "contains",
        "containstable", "freetext", "freetexttable", "identity", "user",
    ]

    // MARK: System procedures

    /// SQL Server’s own procedures people call often, with their parameters (msdb’s live in msdb).
    static let systemProcedures: [Routine] = [
        routine("sp_help", "[@objname]", "", "Describes an object, or lists every object without a name."),
        routine("sp_helptext", "@objname; [@columnname]", "", "Prints the text of a module, a computed column or a check."),
        routine("sp_helpindex", "@objname", "", "Lists a table’s or view’s indexes."),
        routine("sp_helpconstraint", "@objname; [@nomsg]", "", "Lists a table’s constraints."),
        routine("sp_helptrigger", "@tabname; [@triggertype]", "", "Lists a table’s DML triggers."),
        routine("sp_helpstats", "@objname; [@results]", "", "Lists a table’s statistics."),
        routine("sp_helpdb", "[@dbname]", "", "Describes one database, or every database."),
        routine("sp_helpfile", "[@filename]", "", "Lists the current database’s files."),
        routine("sp_helpfilegroup", "[@filegroupname]", "", "Lists the current database’s filegroups."),
        routine("sp_helpuser", "[@name_in_db]", "", "Lists database users and roles."),
        routine("sp_helprole", "[@rolename]", "", "Lists database roles."),
        routine("sp_helprolemember", "[@rolename]", "", "Lists the members of database roles."),
        routine("sp_helplogins", "[@LoginNamePattern]", "", "Lists logins and the users they map to."),
        routine("sp_helpsrvrole", "[@srvrolename]", "", "Lists the fixed server roles."),
        routine("sp_helpsrvrolemember", "[@srvrolename]", "", "Lists the members of server roles."),
        routine("sp_helprotect", "[@name]; [@username]; [@grantorname]; [@permissionarea]", "", "Lists permissions."),
        routine("sp_helpserver", "[@server]; [@optname]; [@show_topology]", "", "Lists linked and remote servers."),
        routine("sp_helplanguage", "[@language]", "", "Lists the server’s languages."),
        routine("sp_helpsort", "", "", "Describes the server’s default collation."),
        routine("sp_who", "[@loginame]", "", "Lists sessions and what they’re doing; 'active' for busy ones."),
        routine("sp_who2", "[@loginame]", "", "Lists sessions with their CPU, reads and blocking."),
        routine("sp_lock", "[@spid1]; [@spid2]", "", "Lists locks."),
        routine("sp_spaceused", "[@objname]; [@updateusage]; [@mode]; [@oneresultset]; [@include_total_xtp_storage]", "",
                "Shows the space a table or the database uses."),
        routine("sp_executesql", "@stmt; [@params]; [@param1…]", "", "Runs a statement with parameters."),
        routine("sp_describe_first_result_set", "@tsql; [@params]; [@browse_information_mode]", "", "Describes the columns a batch would return."),
        routine("sp_describe_undeclared_parameters", "@tsql; [@params]", "", "Describes the parameters a batch uses without declaring."),
        routine("sp_rename", "@objname; @newname; [@objtype]", "", "Renames an object, a column, an index or a statistic."),
        routine("sp_configure", "[@configname]; [@configvalue]", "", "Shows or changes a server setting (RECONFIGURE applies it)."),
        routine("sp_columns", "@table_name; [@table_owner]; [@table_qualifier]; [@column_name]; [@ODBCVer]", "", "Lists a table’s columns."),
        routine("sp_tables", "[@table_name]; [@table_owner]; [@table_qualifier]; [@table_type]; [@fUsePattern]", "", "Lists tables and views."),
        routine("sp_server_info", "[@attribute_id]", "", "Lists facts about the server."),
        routine("sp_databases", "", "", "Lists databases."),
        routine("sp_depends", "@objname", "", "Lists what an object uses and what uses it."),
        routine("sp_fkeys", "[@pktable_name]; [@pktable_owner]; [@pktable_qualifier]; [@fktable_name]; [@fktable_owner]; [@fktable_qualifier]", "",
                "Lists foreign keys."),
        routine("sp_pkeys", "@table_name; [@table_owner]; [@table_qualifier]", "", "Lists a table’s primary key."),
        routine("sp_stored_procedures", "[@sp_name]; [@sp_owner]; [@sp_qualifier]; [@fUsePattern]", "", "Lists procedures."),
        routine("sp_statistics", "@table_name; [@table_owner]; [@table_qualifier]; [@index_name]; [@is_unique]; [@accuracy]", "",
                "Lists a table’s indexes and statistics."),
        routine("sp_readerrorlog", "[@p1]; [@p2]; [@p3]; [@p4]", "", "Reads an error log: its number, 1 for the server or 2 for the Agent, and words to find."),
        routine("sp_addextendedproperty", "@name; [@value]; [@level0type]; [@level0name]; [@level1type]; [@level1name]; [@level2type]; [@level2name]", "",
                "Adds an extended property, such as MS_Description."),
        routine("sp_updateextendedproperty", "@name; [@value]; [@level0type]; [@level0name]; [@level1type]; [@level1name]; [@level2type]; [@level2name]", "",
                "Changes an extended property."),
        routine("sp_dropextendedproperty", "@name; [@level0type]; [@level0name]; [@level1type]; [@level1name]; [@level2type]; [@level2name]", "",
                "Removes an extended property."),
        routine("sp_set_session_context", "@key; @value; [@read_only]", "", "Stores a value SESSION_CONTEXT reads."),
        routine("sp_getapplock", "@Resource; @LockMode; [@LockOwner]; [@LockTimeout]; [@DbPrincipal]", "", "Takes an application lock."),
        routine("sp_releaseapplock", "@Resource; [@LockOwner]; [@DbPrincipal]", "", "Releases an application lock."),
        routine("sp_refreshview", "@viewname", "", "Updates a view’s metadata after its tables changed."),
        routine("sp_refreshsqlmodule", "@name; [@namespace]", "", "Updates a module’s metadata after what it uses changed."),
        routine("sp_recompile", "@objname", "", "Makes procedures and triggers compile again on their next run."),
        routine("sp_addrolemember", "@rolename; @membername", "", "Adds a member to a database role (ALTER ROLE … ADD MEMBER is newer)."),
        routine("sp_droprolemember", "@rolename; @membername", "", "Removes a member from a database role."),
        routine("sp_addsrvrolemember", "@loginame; @rolename", "", "Adds a login to a server role."),
        routine("sp_dropsrvrolemember", "@loginame; @rolename", "", "Removes a login from a server role."),
        routine("sp_linkedservers", "", "", "Lists linked servers."),
        routine("sp_testlinkedserver", "@servername", "", "Checks that a linked server answers."),
        routine("sp_addlinkedserver", "@server; [@srvproduct]; [@provider]; [@datasrc]; [@location]; [@provstr]; [@catalog]", "", "Adds a linked server."),
        routine("sp_procoption", "@ProcName; @OptionName; @OptionValue", "", "Makes a procedure run when the server starts."),
        routine("sp_settriggerorder", "@triggername; @order; @stmttype; [@namespace]", "", "Makes a trigger fire first or last."),
        routine("sp_estimate_data_compression_savings", "@schema_name; @object_name; @index_id; @partition_number; @data_compression; [@xml_compression]", "",
                "Estimates the space compression would save."),
        routine("sp_updatestats", "[@resample]", "", "Updates statistics on every table that needs it."),
        routine("sp_cycle_errorlog", "", "", "Starts a new error log."),
        routine("sp_query_store_force_plan", "@query_id; @plan_id; [@disable_optimized_plan_forcing]; [@replica_group_id]", "",
                "Makes Query Store use one plan for a query."),
        routine("sp_query_store_unforce_plan", "@query_id; @plan_id; [@replica_group_id]", "", "Stops forcing a plan."),
        routine("sp_query_store_remove_query", "@query_id", "", "Removes a query and its plans from Query Store."),
        routine("sp_query_store_remove_plan", "@plan_id", "", "Removes a plan from Query Store."),
        routine("sp_query_store_reset_exec_stats", "@plan_id", "", "Clears a plan’s statistics in Query Store."),
        routine("sp_query_store_flush_db", "", "", "Writes Query Store’s data to disk."),
        routine("sp_xml_preparedocument", "@hdoc OUTPUT; [@xmltext]; [@xpath_namespaces]", "", "Reads an XML document for OPENXML."),
        routine("sp_xml_removedocument", "@hdoc", "", "Frees a document sp_xml_preparedocument read."),
        routine("xp_readerrorlog", "[log_number]; [log_type]; [search1]; [search2]; [start]; [end]; [order]", "",
                "Reads an error log, newest first with 'DESC'."),
        routine("xp_cmdshell", "command_string; [NO_OUTPUT]", "", "Runs a command on the server’s computer (off unless turned on)."),
        // msdb
        routine("sp_start_job", "[@job_name]; [@job_id]; [@error_flag]; [@server_name]; [@step_name]; [@output_flag]", "", "Starts a SQL Server Agent job."),
        routine("sp_stop_job", "[@job_name]; [@job_id]; [@originating_server]; [@server_name]", "", "Stops a running SQL Server Agent job."),
        routine("sp_help_job", "[@job_id]; [@job_name]; [@job_aspect]", "", "Describes SQL Server Agent jobs."),
        routine("sp_help_jobhistory", "[@job_id]; [@job_name]; [@step_id]", "", "Lists SQL Server Agent job runs."),
        routine("sp_send_dbmail", "[@profile_name]; [@recipients]; [@copy_recipients]; [@blind_copy_recipients]; [@subject]; [@body]; [@body_format]; [@importance]; [@sensitivity]; [@file_attachments]; [@query]; [@execute_query_database]; [@attach_query_result_as_file]; [@query_attachment_filename]", "",
                "Sends an email with Database Mail."),
    ]

    /// The system procedures by their name in lower case.
    static let systemProceduresByName: [String: Routine] = Dictionary(systemProcedures.map { ($0.name.lowercased(), $0) },
                                                                      uniquingKeysWith: { first, _ in first })

    /// The system procedures that live in msdb.
    static let msdbProcedures: Set<String> = ["sp_start_job", "sp_stop_job", "sp_help_job", "sp_help_jobhistory", "sp_send_dbmail"]

    // MARK: Catalog views

    /// The catalog views and dynamic management views people read most, in the `sys` schema; the ones marked as
    /// functions take arguments.
    static let systemViews: [(name: String, isFunction: Bool)] = {
        let views = """
        all_columns all_objects all_parameters all_sql_modules all_views allocation_units assemblies availability_groups availability_replicas
        check_constraints columns computed_columns configurations data_spaces database_files database_permissions database_principals
        database_query_store_options database_role_members database_scoped_configurations databases default_constraints dm_db_file_space_usage
        dm_db_index_usage_stats dm_db_log_space_usage dm_db_missing_index_details dm_db_missing_index_group_stats dm_db_missing_index_groups
        dm_db_partition_stats dm_db_session_space_usage dm_db_task_space_usage dm_exec_cached_plans dm_exec_connections dm_exec_function_stats
        dm_exec_procedure_stats dm_exec_query_memory_grants dm_exec_query_profiles dm_exec_query_stats dm_exec_requests dm_exec_sessions
        dm_exec_trigger_stats dm_hadr_availability_replica_states dm_hadr_database_replica_states dm_os_host_info dm_os_memory_clerks
        dm_os_performance_counters dm_os_schedulers dm_os_sys_info dm_os_sys_memory dm_os_wait_stats dm_os_waiting_tasks dm_server_services
        dm_tran_active_transactions dm_tran_database_transactions dm_tran_locks dm_tran_session_transactions dm_xe_session_targets dm_xe_sessions
        event_notifications extended_properties filegroups foreign_key_columns foreign_keys fulltext_catalogs fulltext_indexes identity_columns
        index_columns indexes key_constraints master_files objects parameters partition_functions partition_schemes partitions periods procedures
        query_store_plan query_store_query query_store_query_text query_store_runtime_stats query_store_runtime_stats_interval
        query_store_wait_stats schemas security_policies sequences server_event_sessions server_permissions server_principals
        server_role_members servers sql_expression_dependencies sql_logins sql_modules stats stats_columns synonyms system_views table_types
        tables trigger_events triggers types views xml_schema_collections
        """
        let functions = """
        dm_db_index_operational_stats dm_db_index_physical_stats dm_db_log_info dm_db_stats_histogram dm_db_stats_properties
        dm_exec_input_buffer dm_exec_query_plan dm_exec_query_statistics_xml dm_exec_sql_text dm_exec_text_query_plan
        dm_io_virtual_file_stats dm_os_volume_stats dm_sql_referenced_entities dm_sql_referencing_entities fn_get_audit_file fn_my_permissions
        fn_xe_file_target_read_file
        """
        let split = { (text: String) in text.split(whereSeparator: \.isWhitespace).map(String.init) }
        return (split(views).map { ($0, false) } + split(functions).map { ($0, true) }).sorted { $0.0 < $1.0 }
    }()

    /// The views in `INFORMATION_SCHEMA`.
    static let informationSchemaViews: [String] = [
        "CHECK_CONSTRAINTS", "COLUMN_DOMAIN_USAGE", "COLUMN_PRIVILEGES", "COLUMNS", "CONSTRAINT_COLUMN_USAGE", "CONSTRAINT_TABLE_USAGE",
        "DOMAIN_CONSTRAINTS", "DOMAINS", "KEY_COLUMN_USAGE", "PARAMETERS", "REFERENTIAL_CONSTRAINTS", "ROUTINE_COLUMNS", "ROUTINES",
        "SCHEMATA", "SEQUENCES", "TABLE_CONSTRAINTS", "TABLE_PRIVILEGES", "TABLES", "VIEW_COLUMN_USAGE", "VIEW_TABLE_USAGE", "VIEWS",
    ]

    // MARK: Globals

    /// The `@@` functions, with what each says.
    static let globals: [(name: String, detail: String)] = [
        ("@@CONNECTIONS", "connection attempts since the server started"), ("@@CPU_BUSY", "ticks the CPU worked since the server started"),
        ("@@CURSOR_ROWS", "rows in the last cursor opened"), ("@@DATEFIRST", "the first day of the week"), ("@@DBTS", "the database’s last rowversion"),
        ("@@ERROR", "the last statement’s error number, 0 for none"), ("@@FETCH_STATUS", "0 when the last FETCH found a row"),
        ("@@IDENTITY", "the last identity value made, in any scope"), ("@@IDLE", "ticks the server was idle"), ("@@IO_BUSY", "ticks spent on I/O"),
        ("@@LANGID", "the session language’s ID"), ("@@LANGUAGE", "the session’s language"), ("@@LOCK_TIMEOUT", "the lock timeout in ms, −1 to wait"),
        ("@@MAX_CONNECTIONS", "the most connections allowed"), ("@@MAX_PRECISION", "the largest decimal precision"),
        ("@@NESTLEVEL", "how deeply procedures are nested"), ("@@OPTIONS", "the session’s SET options as bits"),
        ("@@PACK_RECEIVED", "packets read"), ("@@PACK_SENT", "packets written"), ("@@PACKET_ERRORS", "packet errors"),
        ("@@PROCID", "the running module’s object ID"), ("@@REMSERVER", "the remote server that called"), ("@@ROWCOUNT", "rows the last statement touched"),
        ("@@SERVERNAME", "the server’s name"), ("@@SERVICENAME", "the instance’s service name"), ("@@SPID", "this session’s ID"),
        ("@@TEXTSIZE", "the session’s TEXTSIZE"), ("@@TIMETICKS", "microseconds per tick"), ("@@TOTAL_ERRORS", "disk write errors"),
        ("@@TOTAL_READ", "disk reads"), ("@@TOTAL_WRITE", "disk writes"), ("@@TRANCOUNT", "open transactions in the session"),
        ("@@VERSION", "the server’s version and build"),
    ]

    // MARK: Statement keywords

    /// The keywords a statement can start with, for completions at the start of a statement.
    static let statementKeywords: [String] = [
        "SELECT", "INSERT INTO", "UPDATE", "DELETE FROM", "MERGE INTO", "WITH", "DECLARE", "SET", "IF", "ELSE", "WHILE", "BEGIN", "END",
        "BEGIN TRY", "BEGIN CATCH", "BEGIN TRANSACTION", "COMMIT", "ROLLBACK", "SAVE TRANSACTION", "EXEC", "EXECUTE AS", "REVERT", "PRINT",
        "RAISERROR", "THROW", "RETURN", "BREAK", "CONTINUE", "GOTO", "WAITFOR DELAY", "USE", "CREATE TABLE", "CREATE VIEW", "CREATE PROCEDURE",
        "CREATE FUNCTION", "CREATE TRIGGER", "CREATE INDEX", "CREATE OR ALTER", "ALTER TABLE", "ALTER PROCEDURE", "ALTER VIEW", "ALTER FUNCTION",
        "ALTER INDEX", "ALTER DATABASE", "DROP TABLE", "DROP VIEW", "DROP PROCEDURE", "DROP FUNCTION", "DROP INDEX", "TRUNCATE TABLE",
        "GRANT", "DENY", "REVOKE", "OPEN", "FETCH NEXT FROM", "CLOSE", "DEALLOCATE", "DBCC", "BACKUP DATABASE", "RESTORE DATABASE", "KILL",
        "CHECKPOINT", "BULK INSERT", "UPDATE STATISTICS",
    ]

    /// The kinds of object CREATE, ALTER and DROP name, for completions after them.
    static let objectKinds: [String] = [
        "TABLE", "VIEW", "PROCEDURE", "FUNCTION", "TRIGGER", "INDEX", "UNIQUE INDEX", "CLUSTERED INDEX", "NONCLUSTERED INDEX",
        "COLUMNSTORE INDEX", "SCHEMA", "SEQUENCE", "SYNONYM", "TYPE", "STATISTICS", "DATABASE", "LOGIN", "USER", "ROLE", "SERVER ROLE",
        "APPLICATION ROLE", "ASSEMBLY", "DEFAULT", "RULE", "PARTITION FUNCTION", "PARTITION SCHEME", "FULLTEXT INDEX", "FULLTEXT CATALOG",
        "XML SCHEMA COLLECTION", "EVENT SESSION", "CERTIFICATE", "MASTER KEY", "SYMMETRIC KEY", "ASYMMETRIC KEY", "CREDENTIAL",
        "SECURITY POLICY", "EXTERNAL TABLE", "EXTERNAL DATA SOURCE", "QUEUE", "SERVICE", "OR ALTER",
    ]
}
