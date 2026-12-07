import Foundation

/// Amazon Redshift's words: the ones a name must be quoted to use, the keywords colored and capitalized, type names, the
/// words statements and clauses start with, session settings, column encodings and the system views.
enum RedshiftSQLVocabulary {
    /// The words a name is quoted to use, in lower case: Redshift's reserved words (its SQL reference's list), the words
    /// its parser takes as types or functions where a name would go (`time`, `position`, `left`), START and CONNECT,
    /// which Redshift asks to quote as column aliases, and the words of clauses newer than that list (QUALIFY). Quoting a
    /// lower-case name changes nothing about the name, so the list errs on the side of quoting.
    static let quotedWords: Set<String> = [
        // Reserved
        "aes128", "aes256", "all", "allowoverwrite", "analyse", "analyze", "and", "any", "array", "as", "asc", "authorization", "az64",
        "backup", "between", "binary", "blanksasnull", "both", "bytedict", "bzip2", "case", "cast", "check", "collate", "column",
        "constraint", "create", "credentials", "cross", "current_date", "current_time", "current_timestamp", "current_user",
        "current_user_id", "default", "deferrable", "deflate", "defrag", "delta", "delta32k", "desc", "disable", "distinct", "do", "else",
        "emptyasnull", "enable", "encode", "encrypt", "encryption", "end", "except", "explicit", "false", "for", "foreign", "freeze", "from",
        "full", "globaldict256", "globaldict64k", "grant", "group", "gzip", "having", "identity", "ignore", "ilike", "in", "initially",
        "inner", "intersect", "interval", "into", "is", "isnull", "join", "leading", "left", "like", "limit", "localtime", "localtimestamp",
        "lun", "luns", "lzo", "lzop", "minus", "mostly16", "mostly32", "mostly8", "natural", "new", "not", "notnull", "null", "nulls", "off",
        "offline", "offset", "oid", "old", "on", "only", "open", "or", "order", "outer", "overlaps", "parallel", "partition", "percent",
        "permissions", "pivot", "placing", "primary", "raw", "readratio", "recover", "references", "rejectlog", "resort", "respect",
        "restore", "right", "select", "session_user", "similar", "snapshot", "some", "sysdate", "system", "table", "tag", "tdes", "text255",
        "text32k", "then", "timestamp", "to", "top", "trailing", "true", "truncatecolumns", "union", "unique", "unnest", "unpivot", "user",
        "using", "verbose", "wallet", "when", "where", "with", "without",
        // Types and functions where a name goes
        "asymmetric", "bigint", "bit", "boolean", "char", "character", "coalesce", "convert", "dec", "decimal", "exists", "extract", "float",
        "inout", "int", "integer", "national", "nchar", "none", "nullif", "numeric", "out", "overlay", "position", "precision", "real", "row",
        "setof", "smallint", "substring", "symmetric", "time", "treat", "trim", "varchar",
        // Quoted as aliases
        "start", "connect",
        // Words of newer clauses, quoted to be safe
        "qualify", "current_role", "lateral", "window", "returning", "variadic", "fetch",
    ]

    /// The keywords colored and written in capitals, in lower case. Words people often give columns (`name`, `type`,
    /// `owner`, `region`…) aren't among them unless Redshift reserves them.
    static let keywords: Set<String> = [
        // Queries
        "select", "from", "where", "group", "by", "having", "qualify", "order", "limit", "offset", "top", "distinct", "all", "as", "on", "using",
        "join", "inner", "left", "right", "full", "outer", "cross", "natural", "union", "minus", "except", "intersect", "with", "recursive",
        "and", "or", "not", "is", "isnull", "notnull", "null", "true", "false", "unknown", "in", "between", "symmetric", "asymmetric", "like",
        "ilike", "similar", "escape", "exists", "any", "some", "case", "when", "then", "else", "end", "asc", "desc", "nulls", "first", "last",
        "over", "partition", "rows", "unbounded", "preceding", "following", "current", "row", "pivot", "unpivot", "include", "within",
        "ignore", "respect", "approximate", "cast", "convert", "extract", "interval", "at", "zone", "current_date", "current_time",
        "current_timestamp", "current_user", "current_user_id", "session_user", "user", "localtime", "localtimestamp", "sysdate", "grouping",
        "sets", "rollup", "cube", "only", "both", "leading", "trailing", "placing", "overlaps", "collate", "array", "unnest", "of",
        // Changing rows
        "insert", "into", "values", "default", "update", "set", "delete", "merge", "matched", "truncate",
        // Loading and unloading
        "copy", "unload", "credentials", "iam_role", "manifest", "delimiter", "csv", "parquet", "orc", "avro", "gzip", "bzip2", "lzop", "zstd",
        "ignoreheader", "dateformat", "timeformat", "acceptinvchars", "acceptanydate", "blanksasnull", "emptyasnull", "fillrecord",
        "ignoreblanklines", "maxerror", "removequotes", "roundec", "trimblanks", "truncatecolumns", "explicit_ids", "compupdate", "statupdate",
        "noload", "encrypted", "allowoverwrite", "cleanpath", "maxfilesize", "rowgroupsize", "addquotes", "parallel", "fixedwidth", "readratio",
        "kms_key_id", "job",
        // Structure
        "create", "replace", "alter", "drop", "rename", "to", "add", "column", "table", "tables", "view", "views", "materialized", "temporary",
        "temp", "local", "if", "cascade", "restrict", "primary", "key", "foreign", "references", "unique", "constraint", "check", "identity",
        "generated", "schema", "schemas", "database", "databases", "function", "functions", "procedure", "procedures", "external", "library",
        "model", "datashare", "datashares", "diststyle", "distkey", "sortkey", "compound", "interleaved", "encode", "backup", "even", "auto",
        "including", "excluding", "defaults", "append", "ignoreextra", "binding", "authorization", "quota", "unlimited", "createdb",
        "nocreatedb", "createuser", "nocreateuser", "syslog", "unrestricted", "masking", "rls", "policy", "attach", "detach", "returns",
        "return", "language", "stable", "volatile", "immutable", "nonatomic", "definer", "invoker", "lambda", "sagemaker",
        "template", "templates", "deferrable", "initially", "freeze", "raw", "az64", "bytedict", "delta", "delta32k", "lzo", "mostly8",
        "mostly16", "mostly32", "runlength", "text255", "text32k",
        // Commands
        "show", "explain", "verbose", "vacuum", "sort", "reindex", "recluster", "boost", "percent", "analyze", "analyse", "compression",
        "comprows", "predicate", "columns", "cancel", "lock", "call", "execute", "prepare", "deallocate", "declare", "cursor", "fetch", "next",
        "forward", "close", "begin", "start", "transaction", "work", "commit", "rollback", "abort", "isolation", "serializable", "snapshot",
        "read", "write", "committed", "uncommitted", "repeatable", "reset", "use", "grant", "revoke", "privileges", "usage", "option",
        "public", "refresh", "grants", "parameters", "constraints", "for",
    ]

    /// Type names, in lower case: colored as types where a type goes.
    static let typeNames: Set<String> = [
        "smallint", "int2", "integer", "int", "int4", "bigint", "int8", "decimal", "numeric", "real", "float4", "double", "float8", "float",
        "boolean", "bool", "char", "character", "nchar", "bpchar", "varchar", "nvarchar", "text", "date", "time", "timetz", "timestamp",
        "timestamptz", "interval", "super", "varbyte", "varbinary", "binary", "geometry", "geography", "hllsketch",
    ]

    /// The words that go on a type's name after its first word (`DOUBLE PRECISION`, `CHARACTER VARYING`, `TIMESTAMP WITH
    /// TIME ZONE`, `INTERVAL DAY TO SECOND`), in lower case.
    static let typeFollowers: Set<String> = [
        "precision", "varying", "with", "without", "time", "zone", "year", "month", "day", "hour", "minute", "second", "to",
    ]

    /// The words a statement starts with, for completions at its start.
    static let statementStarts = [
        "SELECT", "WITH", "INSERT INTO", "UPDATE", "DELETE FROM", "MERGE INTO", "TRUNCATE", "TRUNCATE TABLE", "COPY", "UNLOAD", "VACUUM",
        "VACUUM FULL", "VACUUM SORT ONLY", "VACUUM DELETE ONLY", "VACUUM REINDEX", "VACUUM RECLUSTER", "ANALYZE", "ANALYZE COMPRESSION",
        "CREATE TABLE", "CREATE TEMP TABLE", "CREATE VIEW", "CREATE OR REPLACE VIEW", "CREATE MATERIALIZED VIEW", "CREATE SCHEMA",
        "CREATE EXTERNAL SCHEMA", "CREATE EXTERNAL TABLE", "CREATE DATABASE", "CREATE FUNCTION", "CREATE OR REPLACE FUNCTION",
        "CREATE PROCEDURE", "CREATE OR REPLACE PROCEDURE", "CREATE USER", "CREATE GROUP", "CREATE ROLE", "CREATE DATASHARE", "CREATE LIBRARY",
        "CREATE MODEL", "CREATE MASKING POLICY", "CREATE RLS POLICY", "ALTER TABLE", "ALTER MATERIALIZED VIEW", "ALTER SCHEMA",
        "ALTER DATABASE", "ALTER USER", "ALTER GROUP", "ALTER ROLE", "ALTER DATASHARE", "ALTER DEFAULT PRIVILEGES", "ALTER FUNCTION",
        "ALTER PROCEDURE", "DROP TABLE", "DROP VIEW", "DROP MATERIALIZED VIEW", "DROP SCHEMA", "DROP DATABASE", "DROP FUNCTION",
        "DROP PROCEDURE", "DROP USER", "DROP GROUP", "DROP ROLE", "DROP DATASHARE", "DROP LIBRARY", "DROP MODEL", "GRANT", "REVOKE",
        "COMMENT ON", "REFRESH MATERIALIZED VIEW", "ATTACH MASKING POLICY", "DETACH MASKING POLICY", "ATTACH RLS POLICY",
        "DETACH RLS POLICY", "SHOW DATABASES", "SHOW SCHEMAS FROM DATABASE", "SHOW TABLES FROM SCHEMA", "SHOW COLUMNS FROM TABLE",
        "SHOW CONSTRAINTS PRIMARY KEYS FROM TABLE", "SHOW CONSTRAINTS FOREIGN KEYS FROM TABLE", "SHOW GRANTS ON TABLE", "SHOW GRANTS FOR",
        "SHOW COLUMN GRANTS ON TABLE", "SHOW FUNCTIONS FROM SCHEMA", "SHOW PROCEDURES FROM SCHEMA", "SHOW PARAMETERS OF FUNCTION",
        "SHOW PARAMETERS OF PROCEDURE", "SHOW TABLE", "SHOW VIEW", "SHOW PROCEDURE", "SHOW EXTERNAL TABLE", "SHOW DATASHARES", "SHOW MODEL",
        "SHOW ALL", "DESC DATASHARE", "DESC IDENTITY PROVIDER", "EXPLAIN", "EXPLAIN VERBOSE", "BEGIN", "BEGIN READ ONLY", "START TRANSACTION",
        "COMMIT", "END", "ROLLBACK", "ABORT", "SET", "SET SESSION AUTHORIZATION", "RESET", "CALL", "PREPARE", "EXECUTE", "DEALLOCATE",
        "DECLARE", "FETCH", "CLOSE", "LOCK", "CANCEL", "USE",
    ]

    /// Words an expression or clause goes on with, for completions inside a statement.
    static let clauseWords = [
        "FROM", "WHERE", "AND", "OR", "NOT", "NULL", "IS NULL", "IS NOT NULL", "IN", "BETWEEN", "LIKE", "ILIKE", "SIMILAR TO", "ESCAPE",
        "EXISTS", "CASE", "WHEN", "THEN", "ELSE", "END", "AS", "ON", "USING", "JOIN", "INNER JOIN", "LEFT JOIN", "LEFT OUTER JOIN",
        "RIGHT JOIN", "FULL JOIN", "CROSS JOIN", "NATURAL JOIN", "GROUP BY", "HAVING", "QUALIFY", "ORDER BY", "ASC", "DESC", "NULLS FIRST",
        "NULLS LAST", "LIMIT", "OFFSET", "TOP", "UNION", "UNION ALL", "MINUS", "EXCEPT", "INTERSECT", "DISTINCT", "OVER", "PARTITION BY",
        "ROWS BETWEEN", "UNBOUNDED PRECEDING", "UNBOUNDED FOLLOWING", "CURRENT ROW", "WITHIN GROUP", "PIVOT", "UNPIVOT", "AT TIME ZONE",
        "GROUPING SETS", "ROLLUP", "CUBE", "TRUE", "FALSE", "CURRENT_DATE", "SYSDATE", "CURRENT_USER",
    ]

    /// The session settings SET, RESET and SHOW take, from Redshift's configuration reference.
    static let settings = [
        "analyze_threshold_percent", "cast_super_null_on_error", "datashare_break_glass_session_var", "datestyle",
        "default_array_search_null_handling", "default_geometry_encoding", "describe_field_name_in_uppercase", "downcase_delimited_identifier",
        "enable_case_sensitive_identifier", "enable_case_sensitive_super_attribute", "enable_numeric_rounding", "enable_result_cache_for_session",
        "enable_spectrum_oid", "enable_vacuum_boost", "error_on_nondeterministic_update", "extra_float_digits",
        "interval_forbid_composite_literals", "json_serialization_enable", "json_serialization_parse_nested_strings",
        "max_concurrency_scaling_clusters", "max_cursor_result_set_size", "mv_enable_aqmv_for_session", "navigate_super_null_on_error",
        "parse_super_null_on_error", "pg_federation_repeatable_read", "query_group", "search_path", "spectrum_enable_pseudo_columns",
        "spectrum_query_maxerror", "statement_timeout", "stored_proc_log_min_messages", "timezone", "use_fips_ssl", "wlm_query_slot_count",
    ]

    /// The compression encodings a column takes (`ENCODE …`).
    static let encodings = [
        "AZ64", "BYTEDICT", "DELTA", "DELTA32K", "LZO", "MOSTLY8", "MOSTLY16", "MOSTLY32", "RAW", "RUNLENGTH", "TEXT255", "TEXT32K", "ZSTD",
    ]

    /// Type names for completions where a type goes, as SQL writes them.
    static let completionTypes = [
        "SMALLINT", "INTEGER", "BIGINT", "DECIMAL", "NUMERIC", "REAL", "DOUBLE PRECISION", "BOOLEAN", "CHAR", "VARCHAR", "VARCHAR(MAX)",
        "CHARACTER VARYING", "TEXT", "DATE", "TIME", "TIMETZ", "TIMESTAMP", "TIMESTAMPTZ", "INTERVAL", "INTERVAL YEAR TO MONTH",
        "INTERVAL DAY TO SECOND", "SUPER", "VARBYTE", "GEOMETRY", "GEOGRAPHY", "HLLSKETCH",
    ]

    /// Redshift's system tables and views, in lower case: SYS (provisioned and Serverless), SVV, STL, STV and SVL
    /// (provisioned clusters), and its own catalog tables. Each is in `pg_catalog`, so a bare name finds it.
    static let systemViews: [String] = [
        // SYS
        "sys_analyze_compression_history", "sys_analyze_history", "sys_auto_table_optimization", "sys_automatic_optimization",
        "sys_child_query_text", "sys_connection_log", "sys_copy_job", "sys_datashare_change_log", "sys_datashare_usage_consumer",
        "sys_datashare_usage_producer", "sys_external_query_detail", "sys_external_query_error", "sys_load_detail", "sys_load_error_detail",
        "sys_load_history", "sys_mv_refresh_history", "sys_mv_state", "sys_query_detail", "sys_query_explain", "sys_query_history",
        "sys_query_text", "sys_restore_log", "sys_restore_state", "sys_serverless_usage", "sys_session_history", "sys_spectrum_scan_error",
        "sys_transaction_history", "sys_udf_log", "sys_unload_detail", "sys_unload_history", "sys_userlog", "sys_vacuum_history",
        // SVV
        "svv_all_columns", "svv_all_schemas", "svv_all_tables", "svv_alter_table_recommendations", "svv_attached_masking_policy",
        "svv_column_privileges", "svv_columns", "svv_database_privileges", "svv_datashare_consumers", "svv_datashare_objects",
        "svv_datashare_privileges", "svv_datashares", "svv_default_privileges", "svv_diskusage", "svv_external_columns",
        "svv_external_databases", "svv_external_partitions", "svv_external_schemas", "svv_external_tables", "svv_function_privileges",
        "svv_geography_columns", "svv_geometry_columns", "svv_iam_privileges", "svv_identity_providers", "svv_interleaved_columns",
        "svv_language_privileges", "svv_masking_policy", "svv_ml_model_info", "svv_ml_model_privileges", "svv_mv_dependency", "svv_mv_info",
        "svv_query_inflight", "svv_query_state", "svv_redshift_columns", "svv_redshift_databases", "svv_redshift_functions",
        "svv_redshift_schema_quota", "svv_redshift_schemas", "svv_redshift_tables", "svv_relation_privileges", "svv_rls_applied_policy",
        "svv_rls_attached_policy", "svv_rls_policy", "svv_rls_relation", "svv_role_grants", "svv_roles", "svv_schema_privileges",
        "svv_schema_quota_state", "svv_system_privileges", "svv_table_info", "svv_tables", "svv_transactions", "svv_user_grants",
        "svv_user_info", "svv_vacuum_progress", "svv_vacuum_summary",
        // STL
        "stl_aggr", "stl_alert_event_log", "stl_analyze", "stl_analyze_compression", "stl_bcast", "stl_commit_stats", "stl_connection_log",
        "stl_ddltext", "stl_delete", "stl_disk_full_diag", "stl_dist", "stl_error", "stl_explain", "stl_file_scan", "stl_hash",
        "stl_hashjoin", "stl_insert", "stl_limit", "stl_load_commits", "stl_load_errors", "stl_loaderror_detail", "stl_merge",
        "stl_mergejoin", "stl_mv_state", "stl_nestloop", "stl_parse", "stl_plan_info", "stl_project", "stl_query", "stl_query_metrics",
        "stl_querytext", "stl_replacements", "stl_restarted_sessions", "stl_return", "stl_s3client", "stl_s3client_error", "stl_save",
        "stl_scan", "stl_schema_quota_violations", "stl_sessions", "stl_sort", "stl_sshclient_error", "stl_stream_segs", "stl_tr_conflict",
        "stl_undone", "stl_unique", "stl_unload_log", "stl_usage_control", "stl_userlog", "stl_utilitytext", "stl_vacuum", "stl_window",
        "stl_wlm_error", "stl_wlm_query", "stl_wlm_rule_action",
        // STV
        "stv_active_cursors", "stv_blocklist", "stv_db_isolation_level", "stv_exec_state", "stv_inflight", "stv_load_state", "stv_locks",
        "stv_ml_model_info", "stv_mv_deps", "stv_mv_info", "stv_node_storage_capacity", "stv_partitions", "stv_query_metrics", "stv_recents",
        "stv_sessions", "stv_slices", "stv_startup_recovery_state", "stv_tbl_perm", "stv_tbl_trans", "stv_wlm_query_queue_state",
        "stv_wlm_query_state", "stv_wlm_query_task_state", "stv_wlm_service_class_config", "stv_wlm_service_class_state",
        // SVL
        "svl_auto_worker_action", "svl_compile", "svl_datashare_change_log", "svl_datashare_usage_consumer", "svl_datashare_usage_producer",
        "svl_federated_query", "svl_multi_statement_violations", "svl_mv_refresh_status", "svl_qerror", "svl_qlog", "svl_query_metrics",
        "svl_query_metrics_summary", "svl_query_queue_info", "svl_query_report", "svl_query_summary", "svl_s3list", "svl_s3log",
        "svl_s3partition", "svl_s3partition_summary", "svl_s3query", "svl_s3query_summary", "svl_s3retries", "svl_spatial_simplify",
        "svl_spectrum_scan_error", "svl_statementtext", "svl_stored_proc_call", "svl_stored_proc_messages", "svl_terminate", "svl_udf_log",
        "svl_user_info", "svl_vacuum_percentage",
        // Catalog tables
        "pg_table_def", "pg_class_info", "pg_database_info", "pg_user_info", "pg_attribute_info", "pg_proc_info", "pg_default_acl",
        "pg_statistic_indicator", "pg_external_schema", "pg_library", "pg_class", "pg_namespace", "pg_attribute", "pg_proc", "pg_database",
        "pg_user", "pg_group", "pg_views", "pg_tables", "pg_type", "pg_description", "pg_constraint", "pg_settings",
    ]

    /// The views in `information_schema`, in lower case.
    static let informationSchemaViews = [
        "columns", "schemata", "tables", "views", "routines", "parameters", "table_privileges", "column_privileges", "table_constraints",
        "key_column_usage", "referential_constraints",
    ]
}
