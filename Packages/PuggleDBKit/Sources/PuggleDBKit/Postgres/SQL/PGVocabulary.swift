import Foundation

/// The words of PostgreSQL's SQL that the editor colors and completes: its keywords, common built-in functions and
/// built-in types.
enum PGVocabulary {
    /// PostgreSQL 17's unreserved keywords (`pg_get_keywords()`, category U): keywords that also serve as names.
    static let unreservedKeywords: Set<String> = [
        "abort", "absent", "absolute", "access", "action", "add", "admin", "after", "aggregate", "also", "alter", "always", "asensitive",
        "assertion", "assignment", "at", "atomic", "attach", "attribute", "backward", "before", "begin", "breadth", "by", "cache",
        "call", "called", "cascade", "cascaded", "catalog", "chain", "characteristics", "checkpoint", "class", "close", "cluster",
        "columns", "comment", "comments", "commit", "committed", "compression", "conditional", "configuration", "conflict", "connection",
        "constraints", "content", "continue", "conversion", "copy", "cost", "csv", "cube", "current", "cursor", "cycle", "data",
        "database", "day", "deallocate", "declare", "defaults", "deferred", "definer", "delete", "delimiter", "delimiters", "depends",
        "depth", "detach", "dictionary", "disable", "discard", "document", "domain", "double", "drop", "each", "empty", "enable",
        "encoding", "encrypted", "enum", "error", "escape", "event", "exclude", "excluding", "exclusive", "execute", "explain",
        "expression", "extension", "external", "family", "filter", "finalize", "first", "following", "force", "format", "forward",
        "function", "functions", "generated", "global", "granted", "groups", "handler", "header", "hold", "hour", "identity", "if",
        "immediate", "immutable", "implicit", "import", "include", "including", "increment", "indent", "index", "indexes", "inherit",
        "inherits", "inline", "input", "insensitive", "insert", "instead", "invoker", "isolation", "keep", "key", "keys", "label",
        "language", "large", "last", "leakproof", "level", "listen", "load", "local", "location", "lock", "locked", "logged", "mapping",
        "match", "matched", "materialized", "maxvalue", "merge", "method", "minute", "minvalue", "mode", "month", "move", "name",
        "names", "nested", "new", "next", "nfc", "nfd", "nfkc", "nfkd", "no", "normalized", "nothing", "notify", "nowait", "nulls",
        "object", "of", "off", "oids", "old", "omit", "operator", "option", "options", "ordinality", "others", "over", "overriding",
        "owned", "owner", "parallel", "parameter", "parser", "partial", "partition", "passing", "password", "path", "plan", "plans",
        "policy", "preceding", "prepare", "prepared", "preserve", "prior", "privileges", "procedural", "procedure", "procedures",
        "program", "publication", "quote", "quotes", "range", "read", "reassign", "recheck", "recursive", "ref", "referencing",
        "refresh", "reindex", "relative", "release", "rename", "repeatable", "replace", "replica", "reset", "restart", "restrict",
        "return", "returns", "revoke", "role", "rollback", "rollup", "routine", "routines", "rows", "rule", "savepoint", "scalar",
        "schema", "schemas", "scroll", "search", "second", "security", "sequence", "sequences", "serializable", "server", "session",
        "set", "sets", "share", "show", "simple", "skip", "snapshot", "source", "sql", "stable", "standalone", "start", "statement",
        "statistics", "stdin", "stdout", "storage", "stored", "strict", "string", "strip", "subscription", "support", "sysid", "system",
        "tables", "tablespace", "target", "temp", "template", "temporary", "text", "ties", "transaction", "transform", "trigger",
        "truncate", "trusted", "type", "types", "uescape", "unbounded", "uncommitted", "unconditional", "unencrypted", "unknown",
        "unlisten", "unlogged", "until", "update", "vacuum", "valid", "validate", "validator", "value", "varying", "version", "view",
        "views", "volatile", "whitespace", "within", "without", "work", "wrapper", "write", "xml", "year", "yes", "zone",
    ]

    /// Every keyword, reserved or not.
    static let keywords: Set<String> = unreservedKeywords.union(PostgresSQL.quotedKeywords)

    /// Keywords that are written like function calls: `COALESCE(…)`, `EXTRACT(… FROM …)`, `CAST(… AS …)`.
    static let functionKeywords: Set<String> = [
        "cast", "coalesce", "extract", "greatest", "grouping", "json_array", "json_arrayagg", "json_exists", "json_object",
        "json_objectagg", "json_query", "json_scalar", "json_serialize", "json_table", "json_value", "least", "merge_action",
        "normalize", "nullif", "overlay", "position", "substring", "treat", "trim", "xmlconcat", "xmlelement", "xmlexists",
        "xmlforest", "xmlparse", "xmlpi", "xmlroot", "xmlserialize", "xmltable",
    ]

    /// A built-in function for completions: its name and how it's called.
    struct Function: Sendable {
        var name: String
        var detail: String
    }

    /// Common built-in functions (aggregates, window functions, math, text, dates, JSON, arrays, ranges, full text
    /// search and the server's own), with their usual arguments.
    static let functions: [Function] = functionList.map { Function(name: $0.0, detail: $0.1) }

    private static let functionList: [(String, String)] = [
        // Aggregates
        ("count", "count(*) or count(expression) → bigint"), ("sum", "sum(expression)"), ("avg", "avg(expression)"),
        ("min", "min(expression)"), ("max", "max(expression)"), ("array_agg", "array_agg(expression) → array"),
        ("string_agg", "string_agg(value text, delimiter text) → text"), ("json_agg", "json_agg(expression) → json"),
        ("jsonb_agg", "jsonb_agg(expression) → jsonb"), ("json_object_agg", "json_object_agg(key, value) → json"),
        ("jsonb_object_agg", "jsonb_object_agg(key, value) → jsonb"), ("bool_and", "bool_and(boolean) → boolean"),
        ("bool_or", "bool_or(boolean) → boolean"), ("every", "every(boolean) → boolean"), ("bit_and", "bit_and(expression)"),
        ("bit_or", "bit_or(expression)"), ("bit_xor", "bit_xor(expression)"), ("stddev", "stddev(expression)"),
        ("stddev_pop", "stddev_pop(expression)"), ("stddev_samp", "stddev_samp(expression)"), ("variance", "variance(expression)"),
        ("var_pop", "var_pop(expression)"), ("var_samp", "var_samp(expression)"), ("corr", "corr(y, x) → double precision"),
        ("covar_pop", "covar_pop(y, x)"), ("covar_samp", "covar_samp(y, x)"), ("regr_slope", "regr_slope(y, x)"),
        ("regr_intercept", "regr_intercept(y, x)"), ("regr_count", "regr_count(y, x) → bigint"), ("regr_r2", "regr_r2(y, x)"),
        ("percentile_cont", "percentile_cont(fraction) WITHIN GROUP (ORDER BY expression)"),
        ("percentile_disc", "percentile_disc(fraction) WITHIN GROUP (ORDER BY expression)"),
        ("mode", "mode() WITHIN GROUP (ORDER BY expression)"), ("any_value", "any_value(expression)"),
        ("range_agg", "range_agg(range) → multirange"), ("range_intersect_agg", "range_intersect_agg(range)"), ("xmlagg", "xmlagg(xml) → xml"),
        // Window functions
        ("row_number", "row_number() OVER (…) → bigint"), ("rank", "rank() OVER (…) → bigint"), ("dense_rank", "dense_rank() OVER (…) → bigint"),
        ("percent_rank", "percent_rank() OVER (…)"), ("cume_dist", "cume_dist() OVER (…)"), ("ntile", "ntile(buckets integer) OVER (…)"),
        ("lag", "lag(value [, offset [, default]]) OVER (…)"), ("lead", "lead(value [, offset [, default]]) OVER (…)"),
        ("first_value", "first_value(value) OVER (…)"), ("last_value", "last_value(value) OVER (…)"),
        ("nth_value", "nth_value(value, n integer) OVER (…)"),
        // Math
        ("abs", "abs(number)"), ("ceil", "ceil(number)"), ("ceiling", "ceiling(number)"), ("floor", "floor(number)"),
        ("round", "round(number [, places integer])"), ("trunc", "trunc(number [, places integer])"), ("sign", "sign(number)"),
        ("sqrt", "sqrt(number)"), ("cbrt", "cbrt(double precision)"), ("power", "power(a, b)"), ("exp", "exp(number)"), ("ln", "ln(number)"),
        ("log", "log([base,] number)"), ("log10", "log10(number)"), ("mod", "mod(y, x)"), ("div", "div(y numeric, x numeric) → numeric"),
        ("pi", "pi() → double precision"), ("random", "random() → double precision"), ("random_normal", "random_normal([mean, stddev])"),
        ("setseed", "setseed(double precision)"), ("degrees", "degrees(radians)"), ("radians", "radians(degrees)"), ("sin", "sin(x)"),
        ("cos", "cos(x)"), ("tan", "tan(x)"), ("asin", "asin(x)"), ("acos", "acos(x)"), ("atan", "atan(x)"), ("atan2", "atan2(y, x)"),
        ("sinh", "sinh(x)"), ("cosh", "cosh(x)"), ("tanh", "tanh(x)"), ("gcd", "gcd(a, b)"), ("lcm", "lcm(a, b)"),
        ("factorial", "factorial(bigint) → numeric"), ("width_bucket", "width_bucket(operand, low, high, count)"),
        ("scale", "scale(numeric) → integer"), ("min_scale", "min_scale(numeric) → integer"), ("trim_scale", "trim_scale(numeric) → numeric"),
        // Text
        ("length", "length(text) → integer"), ("char_length", "char_length(text) → integer"),
        ("character_length", "character_length(text) → integer"), ("octet_length", "octet_length(text) → integer"),
        ("bit_length", "bit_length(text) → integer"), ("lower", "lower(text) → text"), ("upper", "upper(text) → text"),
        ("initcap", "initcap(text) → text"), ("concat", "concat(value, …) → text"), ("concat_ws", "concat_ws(separator, value, …) → text"),
        ("format", "format(formatstr text, value, …) → text"), ("left", "left(text, n integer) → text"),
        ("right", "right(text, n integer) → text"), ("lpad", "lpad(text, length integer [, fill text]) → text"),
        ("rpad", "rpad(text, length integer [, fill text]) → text"), ("ltrim", "ltrim(text [, characters text]) → text"),
        ("rtrim", "rtrim(text [, characters text]) → text"), ("btrim", "btrim(text [, characters text]) → text"),
        ("substr", "substr(text, start integer [, count integer]) → text"), ("strpos", "strpos(text, substring text) → integer"),
        ("replace", "replace(text, from text, to text) → text"), ("translate", "translate(text, from text, to text) → text"),
        ("reverse", "reverse(text) → text"), ("repeat", "repeat(text, n integer) → text"),
        ("split_part", "split_part(text, delimiter text, n integer) → text"),
        ("string_to_array", "string_to_array(text, delimiter text [, null_string text]) → text[]"),
        ("string_to_table", "string_to_table(text, delimiter text) → setof text"),
        ("array_to_string", "array_to_string(array, delimiter text [, null_string text]) → text"),
        ("regexp_match", "regexp_match(text, pattern text [, flags text]) → text[]"),
        ("regexp_matches", "regexp_matches(text, pattern text [, flags text]) → setof text[]"),
        ("regexp_replace", "regexp_replace(text, pattern text, replacement text [, flags text]) → text"),
        ("regexp_split_to_array", "regexp_split_to_array(text, pattern text [, flags text]) → text[]"),
        ("regexp_split_to_table", "regexp_split_to_table(text, pattern text [, flags text]) → setof text"),
        ("regexp_like", "regexp_like(text, pattern text [, flags text]) → boolean"),
        ("regexp_count", "regexp_count(text, pattern text) → integer"), ("regexp_instr", "regexp_instr(text, pattern text) → integer"),
        ("regexp_substr", "regexp_substr(text, pattern text) → text"), ("starts_with", "starts_with(text, prefix text) → boolean"),
        ("md5", "md5(text) → text"), ("sha256", "sha256(bytea) → bytea"), ("sha512", "sha512(bytea) → bytea"),
        ("encode", "encode(bytea, format text) → text"), ("decode", "decode(text, format text) → bytea"), ("to_hex", "to_hex(integer) → text"),
        ("ascii", "ascii(text) → integer"), ("chr", "chr(integer) → text"), ("quote_ident", "quote_ident(text) → text"),
        ("quote_literal", "quote_literal(text) → text"), ("quote_nullable", "quote_nullable(text) → text"), ("unistr", "unistr(text) → text"),
        ("to_char", "to_char(value, format text) → text"), ("to_number", "to_number(text, format text) → numeric"),
        ("to_date", "to_date(text, format text) → date"), ("to_timestamp", "to_timestamp(text, format text) → timestamp with time zone"),
        ("convert_from", "convert_from(bytea, encoding name) → text"), ("convert_to", "convert_to(text, encoding name) → bytea"),
        ("gen_random_uuid", "gen_random_uuid() → uuid"),
        // Dates and times
        ("now", "now() → timestamp with time zone"), ("clock_timestamp", "clock_timestamp() → timestamp with time zone"),
        ("statement_timestamp", "statement_timestamp() → timestamp with time zone"),
        ("transaction_timestamp", "transaction_timestamp() → timestamp with time zone"), ("timeofday", "timeofday() → text"),
        ("date_trunc", "date_trunc(field text, source [, time_zone text])"), ("date_part", "date_part(field text, source) → double precision"),
        ("age", "age(timestamp [, timestamp]) → interval"), ("make_date", "make_date(year, month, day) → date"),
        ("make_time", "make_time(hour, min, sec) → time"), ("make_timestamp", "make_timestamp(year, month, day, hour, min, sec)"),
        ("make_timestamptz", "make_timestamptz(year, month, day, hour, min, sec [, timezone])"),
        ("make_interval", "make_interval(years, months, weeks, days, hours, mins, secs) → interval"),
        ("justify_days", "justify_days(interval) → interval"), ("justify_hours", "justify_hours(interval) → interval"),
        ("justify_interval", "justify_interval(interval) → interval"), ("isfinite", "isfinite(date or timestamp) → boolean"),
        ("date_bin", "date_bin(stride interval, source, origin)"), ("timezone", "timezone(zone, timestamp)"),
        ("date_add", "date_add(timestamp with time zone, interval [, time_zone text])"),
        ("date_subtract", "date_subtract(timestamp with time zone, interval [, time_zone text])"),
        ("generate_series", "generate_series(start, stop [, step])"),
        // JSON
        ("to_json", "to_json(value) → json"), ("to_jsonb", "to_jsonb(value) → jsonb"), ("row_to_json", "row_to_json(record) → json"),
        ("array_to_json", "array_to_json(array) → json"), ("json_build_object", "json_build_object(key, value, …) → json"),
        ("jsonb_build_object", "jsonb_build_object(key, value, …) → jsonb"), ("json_build_array", "json_build_array(value, …) → json"),
        ("jsonb_build_array", "jsonb_build_array(value, …) → jsonb"), ("jsonb_object", "jsonb_object(text[]) → jsonb"),
        ("json_array_elements", "json_array_elements(json) → setof json"), ("jsonb_array_elements", "jsonb_array_elements(jsonb) → setof jsonb"),
        ("json_array_elements_text", "json_array_elements_text(json) → setof text"),
        ("jsonb_array_elements_text", "jsonb_array_elements_text(jsonb) → setof text"),
        ("json_array_length", "json_array_length(json) → integer"), ("jsonb_array_length", "jsonb_array_length(jsonb) → integer"),
        ("json_each", "json_each(json) → setof (key, value)"), ("jsonb_each", "jsonb_each(jsonb) → setof (key, value)"),
        ("json_each_text", "json_each_text(json) → setof (key, value)"), ("jsonb_each_text", "jsonb_each_text(jsonb) → setof (key, value)"),
        ("json_extract_path", "json_extract_path(json, path, …) → json"), ("jsonb_extract_path", "jsonb_extract_path(jsonb, path, …) → jsonb"),
        ("json_extract_path_text", "json_extract_path_text(json, path, …) → text"),
        ("jsonb_extract_path_text", "jsonb_extract_path_text(jsonb, path, …) → text"),
        ("json_object_keys", "json_object_keys(json) → setof text"), ("jsonb_object_keys", "jsonb_object_keys(jsonb) → setof text"),
        ("json_populate_record", "json_populate_record(base, json)"), ("jsonb_populate_record", "jsonb_populate_record(base, jsonb)"),
        ("json_populate_recordset", "json_populate_recordset(base, json)"), ("jsonb_populate_recordset", "jsonb_populate_recordset(base, jsonb)"),
        ("json_to_record", "json_to_record(json) AS x(column type, …)"), ("jsonb_to_record", "jsonb_to_record(jsonb) AS x(column type, …)"),
        ("json_to_recordset", "json_to_recordset(json) AS x(column type, …)"),
        ("jsonb_to_recordset", "jsonb_to_recordset(jsonb) AS x(column type, …)"), ("json_typeof", "json_typeof(json) → text"),
        ("jsonb_typeof", "jsonb_typeof(jsonb) → text"), ("json_strip_nulls", "json_strip_nulls(json) → json"),
        ("jsonb_strip_nulls", "jsonb_strip_nulls(jsonb) → jsonb"),
        ("jsonb_set", "jsonb_set(target jsonb, path text[], new_value jsonb [, create_if_missing boolean]) → jsonb"),
        ("jsonb_set_lax", "jsonb_set_lax(target jsonb, path text[], new_value jsonb [, create_if_missing, null_value_treatment])"),
        ("jsonb_insert", "jsonb_insert(target jsonb, path text[], new_value jsonb [, insert_after boolean]) → jsonb"),
        ("jsonb_pretty", "jsonb_pretty(jsonb) → text"), ("jsonb_path_query", "jsonb_path_query(target jsonb, path jsonpath) → setof jsonb"),
        ("jsonb_path_query_array", "jsonb_path_query_array(target jsonb, path jsonpath) → jsonb"),
        ("jsonb_path_query_first", "jsonb_path_query_first(target jsonb, path jsonpath) → jsonb"),
        ("jsonb_path_exists", "jsonb_path_exists(target jsonb, path jsonpath) → boolean"),
        ("jsonb_path_match", "jsonb_path_match(target jsonb, path jsonpath) → boolean"),
        // Arrays
        ("array_append", "array_append(array, element) → array"), ("array_prepend", "array_prepend(element, array) → array"),
        ("array_cat", "array_cat(array, array) → array"), ("array_length", "array_length(array, dimension integer) → integer"),
        ("array_lower", "array_lower(array, dimension integer) → integer"), ("array_upper", "array_upper(array, dimension integer) → integer"),
        ("array_ndims", "array_ndims(array) → integer"), ("array_dims", "array_dims(array) → text"),
        ("array_position", "array_position(array, element [, start integer]) → integer"),
        ("array_positions", "array_positions(array, element) → integer[]"), ("array_remove", "array_remove(array, element) → array"),
        ("array_replace", "array_replace(array, from, to) → array"), ("array_fill", "array_fill(value, dimensions integer[]) → array"),
        ("cardinality", "cardinality(array) → integer"), ("unnest", "unnest(array, …) → setof element"),
        ("trim_array", "trim_array(array, n integer) → array"), ("array_sample", "array_sample(array, n integer) → array"),
        ("array_shuffle", "array_shuffle(array) → array"), ("generate_subscripts", "generate_subscripts(array, dimension integer)"),
        // Ranges
        ("isempty", "isempty(range) → boolean"), ("lower_inc", "lower_inc(range) → boolean"), ("upper_inc", "upper_inc(range) → boolean"),
        ("lower_inf", "lower_inf(range) → boolean"), ("upper_inf", "upper_inf(range) → boolean"), ("range_merge", "range_merge(range, range)"),
        ("int4range", "int4range(lower, upper [, bounds text])"), ("int8range", "int8range(lower, upper [, bounds text])"),
        ("numrange", "numrange(lower, upper [, bounds text])"), ("tsrange", "tsrange(lower, upper [, bounds text])"),
        ("tstzrange", "tstzrange(lower, upper [, bounds text])"), ("daterange", "daterange(lower, upper [, bounds text])"),
        ("multirange", "multirange(range) → multirange"),
        // Network addresses
        ("host", "host(inet) → text"), ("masklen", "masklen(inet) → integer"), ("network", "network(inet) → cidr"),
        ("broadcast", "broadcast(inet) → inet"), ("netmask", "netmask(inet) → inet"), ("inet_merge", "inet_merge(inet, inet) → cidr"),
        // Full text search
        ("to_tsvector", "to_tsvector([config,] text) → tsvector"), ("to_tsquery", "to_tsquery([config,] text) → tsquery"),
        ("plainto_tsquery", "plainto_tsquery([config,] text) → tsquery"), ("phraseto_tsquery", "phraseto_tsquery([config,] text) → tsquery"),
        ("websearch_to_tsquery", "websearch_to_tsquery([config,] text) → tsquery"), ("ts_rank", "ts_rank(tsvector, tsquery) → real"),
        ("ts_rank_cd", "ts_rank_cd(tsvector, tsquery) → real"), ("ts_headline", "ts_headline([config,] document text, query tsquery) → text"),
        ("setweight", "setweight(tsvector, weight \"char\") → tsvector"), ("ts_debug", "ts_debug([config,] document text)"),
        ("numnode", "numnode(tsquery) → integer"), ("querytree", "querytree(tsquery) → text"), ("strip", "strip(tsvector) → tsvector"),
        // The server and the session
        ("current_database", "current_database() → name"), ("current_schemas", "current_schemas(include_implicit boolean) → name[]"),
        ("version", "version() → text"), ("pg_backend_pid", "pg_backend_pid() → integer"), ("pg_typeof", "pg_typeof(value) → regtype"),
        ("pg_size_pretty", "pg_size_pretty(bigint) → text"), ("pg_relation_size", "pg_relation_size(regclass) → bigint"),
        ("pg_total_relation_size", "pg_total_relation_size(regclass) → bigint"), ("pg_table_size", "pg_table_size(regclass) → bigint"),
        ("pg_indexes_size", "pg_indexes_size(regclass) → bigint"), ("pg_database_size", "pg_database_size(name) → bigint"),
        ("pg_column_size", "pg_column_size(value) → integer"), ("pg_get_viewdef", "pg_get_viewdef(view regclass [, pretty]) → text"),
        ("pg_get_functiondef", "pg_get_functiondef(func oid) → text"), ("pg_get_constraintdef", "pg_get_constraintdef(constraint oid) → text"),
        ("pg_get_indexdef", "pg_get_indexdef(index oid) → text"), ("pg_get_triggerdef", "pg_get_triggerdef(trigger oid) → text"),
        ("pg_get_expr", "pg_get_expr(expr pg_node_tree, relation oid) → text"),
        ("pg_get_serial_sequence", "pg_get_serial_sequence(table text, column text) → text"),
        ("pg_cancel_backend", "pg_cancel_backend(pid integer) → boolean"),
        ("pg_terminate_backend", "pg_terminate_backend(pid integer [, timeout bigint]) → boolean"),
        ("pg_sleep", "pg_sleep(seconds double precision)"), ("pg_sleep_for", "pg_sleep_for(interval)"),
        ("pg_sleep_until", "pg_sleep_until(timestamp with time zone)"), ("pg_reload_conf", "pg_reload_conf() → boolean"),
        ("pg_is_in_recovery", "pg_is_in_recovery() → boolean"), ("pg_postmaster_start_time", "pg_postmaster_start_time() → timestamp with time zone"),
        ("pg_blocking_pids", "pg_blocking_pids(pid integer) → integer[]"),
        ("has_table_privilege", "has_table_privilege([user,] table, privilege) → boolean"),
        ("has_schema_privilege", "has_schema_privilege([user,] schema, privilege) → boolean"),
        ("has_database_privilege", "has_database_privilege([user,] database, privilege) → boolean"),
        ("has_column_privilege", "has_column_privilege([user,] table, column, privilege) → boolean"),
        ("obj_description", "obj_description(object oid, catalog name) → text"),
        ("col_description", "col_description(table oid, column integer) → text"), ("format_type", "format_type(type oid, typemod integer) → text"),
        ("current_setting", "current_setting(setting_name text [, missing_ok boolean]) → text"),
        ("set_config", "set_config(setting_name text, new_value text, is_local boolean) → text"),
        ("txid_current", "txid_current() → bigint"), ("pg_current_xact_id", "pg_current_xact_id() → xid8"),
        ("nextval", "nextval(regclass) → bigint"), ("currval", "currval(regclass) → bigint"),
        ("setval", "setval(regclass, value bigint [, is_called boolean]) → bigint"), ("lastval", "lastval() → bigint"),
        ("pg_advisory_lock", "pg_advisory_lock(key bigint)"), ("pg_advisory_unlock", "pg_advisory_unlock(key bigint) → boolean"),
        ("pg_try_advisory_lock", "pg_try_advisory_lock(key bigint) → boolean"), ("pg_advisory_xact_lock", "pg_advisory_xact_lock(key bigint)"),
        ("pg_notify", "pg_notify(channel text, payload text)"), ("inet_client_addr", "inet_client_addr() → inet"),
        ("inet_server_addr", "inet_server_addr() → inet"), ("pg_input_is_valid", "pg_input_is_valid(string text, type text) → boolean"),
    ]

    /// The names of `functions` and `functionKeywords`: a word before `(` that's one of these is colored as a function.
    static let functionNames: Set<String> = Set(functions.map(\.name)).union(functionKeywords)

    /// PostgreSQL's functions that change data or the server's state when a SELECT calls them, many of them in a read-only
    /// transaction too: sequences, settings, sessions, notifications, large objects, indexes, statistics, backups,
    /// replication and the write-ahead log (under their older names as well).
    static let changingFunctions: Set<String> = [
        "nextval", "setval", "set_config", "pg_terminate_backend", "pg_cancel_backend", "pg_reload_conf", "pg_rotate_logfile", "pg_notify",
        "pg_switch_wal", "pg_switch_xlog", "pg_create_restore_point", "pg_promote", "pg_logical_emit_message", "pg_log_standby_snapshot",
        "pg_wal_replay_pause", "pg_wal_replay_resume", "pg_xlog_replay_pause", "pg_xlog_replay_resume", "pg_backup_start", "pg_backup_stop",
        "pg_start_backup", "pg_stop_backup", "pg_stat_reset", "pg_stat_reset_shared", "pg_stat_reset_single_table_counters",
        "pg_stat_reset_single_function_counters", "pg_stat_reset_slru", "pg_stat_reset_replication_slot", "pg_stat_reset_subscription_stats",
        "pg_stat_reset_backend_stats", "pg_restore_relation_stats", "pg_clear_relation_stats", "pg_restore_attribute_stats",
        "pg_clear_attribute_stats", "pg_drop_replication_slot", "pg_create_physical_replication_slot", "pg_create_logical_replication_slot",
        "pg_copy_physical_replication_slot", "pg_copy_logical_replication_slot", "pg_replication_slot_advance", "pg_sync_replication_slots",
        "pg_logical_slot_get_changes", "pg_logical_slot_get_binary_changes", "pg_replication_origin_create", "pg_replication_origin_drop",
        "pg_replication_origin_advance", "pg_replication_origin_session_setup", "pg_replication_origin_session_reset",
        "pg_replication_origin_xact_setup", "pg_replication_origin_xact_reset", "pg_import_system_collations", "gin_clean_pending_list",
        "brin_summarize_new_values", "brin_summarize_range", "brin_desummarize_range", "lo_unlink", "lo_import", "lo_export", "lo_create",
        "lo_creat", "lo_put", "lo_from_bytea", "lo_truncate", "lo_truncate64", "lowrite",
    ]

    /// Functions of PostgreSQL's own extensions that do, in whatever schema they were made: what another server runs for
    /// this one (which its read-only transaction doesn't reach), files, statistics, caches and repairs.
    static let changingExtensionFunctions: Set<String> = [
        "dblink", "dblink_exec", "dblink_send_query", "pg_stat_statements_reset", "pg_file_write", "pg_file_sync", "pg_file_rename", "pg_file_unlink",
        "pg_truncate_visibility_map", "heap_force_kill", "heap_force_freeze", "pg_buffercache_evict", "pg_buffercache_evict_relation",
        "pg_buffercache_evict_all",
    ]

    /// Built-in types, as completions offer them after `::` and in CAST.
    static let typeNames: [String] = [
        "bigint", "bigserial", "bit", "bit varying", "boolean", "box", "bytea", "char", "character", "character varying", "cidr", "circle",
        "date", "daterange", "datemultirange", "decimal", "double precision", "float4", "float8", "inet", "int", "int2", "int4", "int8",
        "int4range", "int8range", "int4multirange", "int8multirange", "integer", "interval", "json", "jsonb", "jsonpath", "line", "lseg",
        "macaddr", "macaddr8", "money", "name", "numeric", "numrange", "nummultirange", "oid", "path", "pg_lsn", "point", "polygon",
        "real", "record", "regclass", "regconfig", "regnamespace", "regproc", "regprocedure", "regrole", "regtype", "serial", "smallint",
        "smallserial", "text", "time", "time with time zone", "time without time zone", "timestamp", "timestamp with time zone",
        "timestamp without time zone", "timestamptz", "timetz", "tsmultirange", "tsquery", "tsrange", "tstzmultirange", "tstzrange",
        "tsvector", "uuid", "varbit", "varchar", "void", "xid8", "xml",
    ]

    /// The words built-in type names start with, for coloring a type written without `::` (`DATE '2024-03-01'`).
    static let typeWords: Set<String> = Set(typeNames.compactMap { $0.split(separator: " ").first.map(String.init) })
        .union(["float", "bool", "dec", "serial2", "serial4", "serial8", "nchar", "national", "trigger", "anyelement", "anyarray",
                "anynonarray", "anyenum", "anyrange", "anymultirange", "anycompatible", "anycompatiblearray", "cstring", "internal",
                "event_trigger", "unknown", "xid", "cid", "tid", "regoper", "regoperator", "regdictionary", "regcollation", "txid_snapshot",
                "pg_snapshot", "refcursor", "aclitem", "pg_node_tree"])

    /// Words that start a table constraint in a column list, rather than a column's name.
    static let tableConstraintWords: Set<String> = ["constraint", "primary", "unique", "check", "foreign", "exclude", "like"]
}
