import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    static let version = RedshiftStandInRule(
        "function.version",
        sources: ["dg/r_VERSION.html"],
        summary: "VERSION() answers Redshift's banner, from pg_standin.version().")

    static let currentSetting = RedshiftStandInRule(
        "function.current-setting",
        sources: ["dg/r_CURRENT_SETTING.html"],
        summary: "CURRENT_SETTING reads Redshift's parameters as SHOW does, through pg_standin.current_setting.")

    static let timestampFunctions = RedshiftStandInRule(
        "function.sysdate",
        sources: ["dg/r_SYSDATE.html", "dg/r_GETDATE.html"],
        summary: "SYSDATE (without parentheses) and GETDATE() give a TIMESTAMP in a column named timestamp.")

    static let currentUserID = RedshiftStandInRule(
        "function.current-user-id",
        sources: ["dg/r_CURRENT_USER_ID.html"],
        summary: "CURRENT_USER_ID (without parentheses) gives the user's ID.")

    static let currentNamespace = RedshiftStandInRule(
        "function.current-namespace",
        sources: ["dg/r_CURRENT_NAMESPACE.html"],
        summary: "CURRENT_NAMESPACE (without parentheses) gives the cluster's or workgroup's namespace GUID, from pg_standin.current_namespace().")

    static let sessionIDs = RedshiftStandInRule(
        "function.session-ids",
        sources: ["dg/PG_LAST_QUERY_ID.html", "dg/LAST_USER_QUERY_ID.html", "dg/PG_LAST_COPY_ID.html", "dg/PG_LAST_COPY_COUNT.html",
                  "dg/PG_LAST_UNLOAD_ID.html", "dg/PG_LAST_UNLOAD_COUNT.html"],
        summary: "PG_LAST_QUERY_ID(), LAST_USER_QUERY_ID(), PG_LAST_COPY_ID(), PG_LAST_COPY_COUNT(), PG_LAST_UNLOAD_ID() and PG_LAST_UNLOAD_COUNT() give the session's values, which the front keeps.")

    static let nvl = RedshiftStandInRule(
        "function.nvl",
        sources: ["dg/r_NVL_function.html"],
        summary: "NVL is COALESCE, in a column named coalesce.")

    static let nvl2 = RedshiftStandInRule(
        "function.nvl2",
        sources: ["dg/r_NVL2.html"],
        summary: "NVL2(expression, not_null_value, null_value) is CASE WHEN expression IS NOT NULL THEN not_null_value ELSE null_value END.")

    static let decode = RedshiftStandInRule(
        "function.decode",
        sources: ["dg/r_DECODE_expression.html"],
        summary: "DECODE(expression, search, result, …, default) is a CASE whose searches match a NULL expression to a NULL search, in a column named case.")

    static let decodeArguments = RedshiftStandInRule(
        "function.decode-arguments",
        sources: ["dg/r_DECODE_expression.html"],
        summary: "DECODE needs at least one search and result; with two arguments it's refused.",
        code: "42883", message: "function decode({types}) does not exist")

    static let listagg = RedshiftStandInRule(
        "function.listagg",
        sources: ["dg/r_LISTAGG.html"],
        summary: "LISTAGG(expression, delimiter) WITHIN GROUP (ORDER BY …) orders inside the call, as PostgreSQL writes an ordered aggregate.")

    static let orderedWindowGap = RedshiftStandInRule(
        "function.ordered-window-gap",
        sources: ["dg/r_WF_LISTAGG.html", "dg/r_WF_PERCENTILE_CONT.html", "dg/r_WF_PERCENTILE_DISC.html"],
        summary: "LISTAGG, PERCENTILE_CONT and PERCENTILE_DISC with WITHIN GROUP as window functions are refused in the stand-in's words.",
        isGap: true)

    static let datePart = RedshiftStandInRule(
        "function.date-part",
        sources: ["dg/r_DATEADD_function.html", "dg/r_DATEDIFF_function.html", "dg/r_DATE_PART_function.html",
                  "dg/r_Dateparts_for_datetime_functions.html"],
        summary: "A date part DATEADD, DATEDIFF or DATE_PART takes as a bare word goes to the backend as a string, and DATE_PART is the stand-in's pgdate_part, whose column Redshift names so.")

    static let average = RedshiftStandInRule(
        "function.avg",
        sources: ["dg/r_AVG.html"],
        summary: "AVG of integers gives a BIGINT and of a DECIMAL the argument's scale, the fraction past it dropped, through pg_standin.avg.")

    static let regexpReplace = RedshiftStandInRule(
        "function.regexp-replace",
        sources: ["dg/REGEXP_REPLACE.html"],
        summary: "REGEXP_REPLACE takes Redshift's arguments (position and parameters), through pg_standin.regexp_replace.")

    static let superArray = RedshiftStandInRule(
        "function.array",
        sources: ["dg/r_array.html"],
        summary: "ARRAY(value, …) makes a SUPER array in a column named array, through pg_standin.\"array\", each value made SUPER by pg_standin.super_value so values of different types mix; ARRAY() is an empty array.")

    static let convert = RedshiftStandInRule(
        "function.convert",
        sources: ["dg/r_CONVERT_function.html"],
        summary: "CONVERT(type, expression) is CAST(expression AS type).")

    static let leaderNodeFunction = RedshiftStandInRule(
        "function.leader-node",
        sources: ["dg/c_sql-functions-leader-node.html", "dg/c_SQL_functions_leader_node_only.html", "dg/c_unsupported-postgresql-functions.html"],
        summary: "A query that reads user tables or STL, STV, SVL, SVV or SYS tables and calls a leader-node-only function (NOW, CURRENT_TIMESTAMP and the other deprecated date functions among them), or a PostgreSQL function Redshift doesn't support, is refused: one INFO per function, then the error. The pages name user tables and the STL, STV, SVL and SVV views; SYS views count with them, inferred.",
        code: "0A000", message: "Specified types or functions (one per INFO message) not supported on Redshift tables.", isDocumentedText: true)

    static let leaderNodeNotice = RedshiftStandInRule(
        "function.leader-node-notice",
        sources: ["dg/c_sql-functions-leader-node.html"],
        summary: "The INFO before the leader-node error names each function with its argument types.",
        message: "Function \"{signature}\" not supported.", isDocumentedText: true)

    static let substr = RedshiftStandInRule(
        "function.substr",
        sources: ["dg/c_sql-functions-leader-node.html"],
        summary: "SUBSTR in a query that reads user or system tables is refused; SUBSTRING runs there.",
        code: "0A000", message: "SUBSTR() function is not supported (Hint: use SUBSTRING instead)", isDocumentedText: true)

    static let distinctFrom = RedshiftStandInRule(
        "function.is-distinct-from",
        sources: ["dg/c_unsupported-postgresql-functions.html"],
        summary: "IS [NOT] DISTINCT FROM in a query that reads user or system tables is refused.",
        code: "0A000", message: "IS DISTINCT FROM is not supported")

    /// The rules of the function area.
    static let functionRules: [RedshiftStandInRule] = [
        version, currentSetting, timestampFunctions, currentUserID, currentNamespace, sessionIDs, nvl, nvl2, decode, decodeArguments, listagg,
        orderedWindowGap, datePart, average, regexpReplace, superArray, convert, leaderNodeFunction, leaderNodeNotice, substr, distinctFrom,
    ]

    static let quotedNames = RedshiftStandInRule(
        "syntax.quoted-names",
        sources: ["dg/r_names.html", "dg/r_enable_case_sensitive_identifier.html"],
        summary: "Unless enable_case_sensitive_identifier is on, a quoted name folds to lower case as an unquoted one does; user and group names keep the case they're quoted in.")

    static let tempNames = RedshiftStandInRule(
        "syntax.temp-names",
        sources: ["dg/r_CREATE_TABLE_NEW.html"],
        summary: "A table name that starts with # names a temporary table: pg_temp.<name>.")

    static let top = RedshiftStandInRule(
        "syntax.top",
        sources: ["dg/r_SELECT_list.html"],
        summary: "SELECT TOP n is the query with LIMIT n.")

    static let topGap = RedshiftStandInRule(
        "syntax.top-gap",
        sources: ["dg/r_SELECT_list.html"],
        summary: "TOP in a subquery, beside UNION, INTERSECT, EXCEPT or MINUS, or with LIMIT is refused in the stand-in's words.",
        isGap: true)

    static let minus = RedshiftStandInRule(
        "syntax.minus",
        sources: ["dg/r_UNION.html"],
        summary: "MINUS is EXCEPT.")

    static let escapeString = RedshiftStandInRule(
        "syntax.escape-string",
        sources: ["dg/r_Literals.html", "dg/r_QUOTE_LITERAL.html", "dg/r_patternmatching_condition_like.html"],
        summary: "Redshift's pages describe no E'…' strings: a backslash escapes in an ordinary string already (QUOTE_LITERAL doubles backslashes, and LIKE's default escape is written '\\\\'). Strict while unsure, the stand-in refuses E'…' as a syntax error, in words a live round confirms.",
        code: "42601", message: "syntax error at or near \"{token}\"")

    static let postgresClause = RedshiftStandInRule(
        "syntax.postgresql-clause",
        sources: ["dg/r_INSERT_30.html", "dg/r_UPDATE.html", "dg/r_DELETE.html", "dg/r_SELECT_synopsis.html",
                  "dg/c_unsupported-postgresql-features.html"],
        summary: "RETURNING, ON CONFLICT, an aggregate's FILTER (WHERE …) and VALUES lists outside INSERT, alone or in a query (\"VALUES list used as constant tables\"), aren't Redshift's; they're refused as syntax errors.",
        code: "42601", message: "syntax error at or near \"{token}\"")

    /// The rules of the syntax area.
    static let syntaxRules: [RedshiftStandInRule] = [quotedNames, tempNames, top, topGap, minus, escapeString, postgresClause]

    static let provisionedOnlyView = RedshiftStandInRule(
        "system.provisioned-only",
        sources: ["dg/cm_chap_system-tables.html", "dg/c_intro_system_views.html", "dg/r_SVV_DISKUSAGE.html", "dg/r_SVV_QUERY_INFLIGHT.html",
                  "dg/r_SVV_QUERY_STATE.html", "dg/r_SVV_SCHEMA_QUOTA_STATE.html", "dg/r_SVV_VACUUM_PROGRESS.html", "dg/r_SVV_VACUUM_SUMMARY.html"],
        summary: "On a Serverless workgroup, the views that only store data from provisioned clusters (every STL, STV, SVCS and SVL view, and the SVV views whose page says they're only available when querying provisioned clusters), named without a schema or in pg_catalog, don't exist; the error's words are inferred.",
        code: "42P01", message: "relation \"{name}\" does not exist")

    /// The rules of the system-view area.
    static let systemRules: [RedshiftStandInRule] = [provisionedOnlyView]

    /// The families of system views that only store data from provisioned clusters
    /// (https://docs.aws.amazon.com/redshift/latest/dg/cm_chap_system-tables.html).
    static let provisionedOnlyPrefixes = ["stl_", "stv_", "svcs_", "svl_"]

    /// The SVV views whose pages say "This view is only available when querying provisioned clusters."
    static let provisionedOnlySVVViews: Set<String> = [
        "svv_diskusage", "svv_query_inflight", "svv_query_state", "svv_schema_quota_state", "svv_vacuum_progress", "svv_vacuum_summary",
    ]

    /// Whether `name` (a relation's own name, in lower case) is a view Serverless doesn't have.
    static func isProvisionedOnly(_ name: String) -> Bool {
        provisionedOnlySVVViews.contains(name) || provisionedOnlyPrefixes.contains(where: name.hasPrefix)
    }

    // MARK: Functions Redshift runs only on the leader node

    /// Leader-node-only functions (https://docs.aws.amazon.com/redshift/latest/dg/c_SQL_functions_leader_node_only.html)
    /// with the signature the INFO names for each number of arguments.
    static let leaderNodeFunctions: [String: [Int: String]] = [
        "current_schema": [0: "current_schema()"],
        "current_schemas": [1: "current_schemas(boolean)"],
        "has_database_privilege": [2: "has_database_privilege(text,text)", 3: "has_database_privilege(name,text,text)"],
        "has_schema_privilege": [2: "has_schema_privilege(text,text)", 3: "has_schema_privilege(name,text,text)"],
        "has_table_privilege": [2: "has_table_privilege(text,text)", 3: "has_table_privilege(name,text,text)"],
        "factorial": [1: "factorial(bigint)"],
        "log": [1: "log(double precision)", 2: "log(numeric,numeric)"],
        "age": [1: "age(timestamp without time zone)", 2: "age(timestamp without time zone,timestamp without time zone)"],
        "now": [0: "now()"],
        "isfinite": [1: "isfinite(timestamp without time zone)"],
        "getbit": [2: "get_bit(bytea,integer)"],
        "get_bit": [2: "get_bit(bytea,integer)"],
        "get_byte": [2: "get_byte(bytea,integer)"],
        "set_bit": [3: "set_bit(bytea,integer,integer)"],
        "set_byte": [3: "set_byte(bytea,integer,integer)"],
        "to_ascii": [1: "to_ascii(text)", 2: "to_ascii(text,text)"],
    ]

    /// The deprecated leader-node-only date functions written without parentheses, and the function each one is.
    static let leaderNodeKeywords: [String: String] = ["CURRENT_TIMESTAMP": "now()", "CURRENT_TIME": "now()", "LOCALTIME": "now()"]

    /// PostgreSQL functions Redshift doesn't support (https://docs.aws.amazon.com/redshift/latest/dg/c_unsupported-postgresql-functions.html),
    /// by the page's groups. They may run on the leader node; in a query on the compute nodes they're refused as the
    /// leader-node-only functions are.
    static let unsupportedFunctions: Set<String> = [
        // Access privilege inquiry (the three Redshift runs on the leader node are above)
        "has_any_column_privilege", "has_column_privilege", "has_foreign_data_wrapper_privilege", "has_function_privilege",
        "has_language_privilege", "has_parameter_privilege", "has_sequence_privilege", "has_server_privilege", "has_tablespace_privilege",
        "has_type_privilege", "pg_has_role", "row_security_active",
        // Advisory locks
        "pg_advisory_lock", "pg_advisory_lock_shared", "pg_advisory_unlock", "pg_advisory_unlock_all", "pg_advisory_unlock_shared",
        "pg_advisory_xact_lock", "pg_advisory_xact_lock_shared", "pg_try_advisory_lock", "pg_try_advisory_lock_shared",
        "pg_try_advisory_xact_lock", "pg_try_advisory_xact_lock_shared",
        // Aggregates
        "string_agg", "array_agg", "every", "xml_agg", "xmlagg", "corr", "covar_pop", "covar_samp", "regr_avgx", "regr_avgy", "regr_count",
        "regr_intercept", "regr_r2", "regr_slope", "regr_sxx", "regr_sxy", "regr_syy",
        // Arrays
        "array_append", "array_cat", "array_dims", "array_fill", "array_length", "array_lower", "array_ndims", "array_prepend", "array_remove",
        "array_replace", "array_to_string", "array_upper", "cardinality", "string_to_array", "unnest", "trim_array", "array_sample",
        "array_shuffle",
        // Backup control
        "pg_backup_start", "pg_backup_stop", "pg_start_backup", "pg_stop_backup", "pg_create_restore_point", "pg_switch_wal", "pg_switch_xlog",
        "pg_current_wal_lsn", "pg_current_xlog_location", "pg_walfile_name",
        // Comment information
        "col_description", "obj_description", "shobj_description",
        // Database object location and size
        "pg_relation_filenode", "pg_relation_filepath", "pg_filenode_relation", "pg_column_size", "pg_database_size", "pg_indexes_size",
        "pg_relation_size", "pg_size_bytes", "pg_size_pretty", "pg_table_size", "pg_tablespace_size", "pg_total_relation_size",
        // Date and time
        "clock_timestamp", "justify_days", "justify_hours", "justify_interval", "pg_sleep", "pg_sleep_for", "pg_sleep_until",
        "transaction_timestamp",
        // Enums
        "enum_first", "enum_last", "enum_range",
        // Geometry
        "area", "center", "diameter", "height", "isclosed", "isopen", "npoints", "pclose", "popen", "radius", "width", "box", "circle", "lseg",
        "path", "point", "polygon", "bound_box", "diagonal",
        // Generic file access
        "pg_ls_dir", "pg_read_file", "pg_read_binary_file", "pg_stat_file", "pg_ls_logdir", "pg_ls_waldir", "pg_ls_tmpdir",
        // Network addresses
        "abbrev", "broadcast", "family", "host", "hostmask", "inet_merge", "inet_same_family", "masklen", "netmask", "network", "set_masklen",
        // Mathematics
        "div", "setseed", "width_bucket",
        // Set-returning
        "generate_series", "generate_subscripts",
        // Ranges
        "isempty", "lower_inc", "upper_inc", "lower_inf", "upper_inf", "range_merge", "int4range", "int8range", "numrange", "tsrange",
        "tstzrange", "daterange",
        // Recovery control and information
        "pg_is_wal_replay_paused", "pg_wal_replay_pause", "pg_wal_replay_resume", "pg_promote", "pg_is_in_recovery",
        "pg_last_wal_receive_lsn", "pg_last_wal_replay_lsn", "pg_last_xact_replay_timestamp",
        // Schema visibility
        "pg_table_is_visible", "pg_type_is_visible", "pg_function_is_visible", "pg_opclass_is_visible", "pg_operator_is_visible",
        "pg_conversion_is_visible", "pg_collation_is_visible", "pg_opfamily_is_visible", "pg_statistics_obj_is_visible",
        "pg_ts_config_is_visible", "pg_ts_dict_is_visible", "pg_ts_parser_is_visible", "pg_ts_template_is_visible",
        // Server signaling (Redshift has PG_CANCEL_BACKEND and PG_TERMINATE_BACKEND of its own)
        "pg_reload_conf", "pg_rotate_logfile", "pg_log_backend_memory_contexts",
        // Snapshot synchronization and sequences
        "pg_export_snapshot", "currval", "lastval", "nextval", "setval",
        // Strings
        "bit_length", "overlay", "convert", "convert_from", "convert_to", "encode", "format", "quote_nullable", "regexp_matches",
        "regexp_split_to_array", "regexp_split_to_table",
        // System catalog information
        "format_type", "pg_get_constraintdef", "pg_get_expr", "pg_get_functiondef", "pg_get_function_arguments",
        "pg_get_function_identity_arguments", "pg_get_function_result", "pg_get_indexdef", "pg_get_keywords", "pg_get_ruledef",
        "pg_get_serial_sequence", "pg_get_triggerdef", "pg_get_userbyid", "pg_get_viewdef", "pg_options_to_table", "pg_tablespace_databases",
        "pg_tablespace_location", "pg_typeof", "collation_for", "to_regclass", "to_regnamespace", "to_regproc", "to_regprocedure", "to_regrole",
        "to_regtype", "pg_describe_object", "pg_identify_object",
        // System information
        "current_query", "inet_client_addr", "inet_client_port", "inet_server_addr", "inet_server_port", "pg_conf_load_time",
        "pg_is_other_temp_schema", "pg_listening_channels", "pg_my_temp_schema", "pg_postmaster_start_time", "pg_trigger_depth",
        "pg_blocking_pids", "pg_current_logfile", "pg_jit_available", "pg_notification_queue_usage",
        // Text search
        "to_tsvector", "to_tsquery", "plainto_tsquery", "phraseto_tsquery", "websearch_to_tsquery", "ts_rank", "ts_rank_cd", "ts_headline",
        "setweight", "strip", "numnode", "querytree", "ts_rewrite", "ts_debug", "ts_lexize", "ts_parse", "ts_token_type", "ts_stat",
        "tsvector_to_array", "array_to_tsvector", "get_current_ts_config", "ts_delete", "ts_filter",
        // Transaction IDs and snapshots
        "txid_current", "txid_current_if_assigned", "txid_current_snapshot", "txid_snapshot_xip", "txid_snapshot_xmax", "txid_snapshot_xmin",
        "txid_visible_in_snapshot", "txid_status", "pg_current_xact_id", "pg_current_snapshot", "pg_xact_status", "pg_xact_commit_timestamp",
        "pg_last_committed_xact",
        // Triggers
        "suppress_redundant_updates_trigger", "tsvector_update_trigger", "tsvector_update_trigger_column",
        // XML
        "xmlcomment", "xmlconcat", "xmlelement", "xmlforest", "xmlpi", "xmlroot", "xmlexists", "xml_is_well_formed",
        "xml_is_well_formed_document", "xml_is_well_formed_content", "xpath", "xpath_exists", "xmlparse", "xmlserialize", "xmltable",
        "query_to_xml", "table_to_xml", "cursor_to_xml", "schema_to_xml", "database_to_xml",
    ]
}

// MARK: The expression pass

/// The expression rules over one statement: Redshift's functions, names and clauses rewritten for the backend, and what
/// Redshift refuses in a query that runs on its compute nodes.
///
/// `analyze()` reads the statement once: the relations it reads or writes, the leader-node-only and unsupported
/// functions it calls, and syntax that isn't Redshift's. `rewriteStatement()` then writes the edits; a rewrite that
/// restructures a call (NVL2, DECODE, LISTAGG … WITHIN GROUP, CONVERT) rewrites its arguments first and composes one
/// edit from them, which covers theirs.
struct RedshiftStandInExpressionPass {
    typealias Rules = RedshiftStandInRules

    let statement: RedshiftStandInStatementTokens
    let session: RedshiftStandInSQLSession
    let caseSensitive: Bool
    let logText: String
    let foldsQuotedNames: Bool

    private(set) var edits: [RedshiftStandInEdit] = []
    private(set) var rules: [String] = []
    /// A refusal of the statement when it runs.
    var refusal: RedshiftStandInRefusal?
    /// A syntax error, which refuses the whole text.
    private(set) var textRefusal: RedshiftStandInRefusal?
    private(set) var readsQueryLog = false
    /// Whether the statement reads or writes user tables or STL, STV, SVL, SVV or SYS tables: it runs on the compute
    /// nodes.
    private(set) var readsComputeTables = false
    /// The relations the statement reads, by their name's parts (common table expressions left out), as `analyze()`
    /// finds them.
    private(set) var relations: [[Int]] = []
    /// The first relation the session's deployment doesn't have, with the index of its first part.
    private var missingRelation: (name: String, index: Int)?

    init(statement: RedshiftStandInStatementTokens, session: RedshiftStandInSQLSession, caseSensitive: Bool, logText: String,
         foldsQuotedNames: Bool = true) {
        self.statement = statement
        self.session = session
        self.caseSensitive = caseSensitive
        self.logText = logText
        self.foldsQuotedNames = foldsQuotedNames
    }

    mutating func note(_ rule: RedshiftStandInRule) {
        if !rules.contains(rule.id) { rules.append(rule.id) }
    }

    // MARK: Reading the statement

    private struct Level {
        /// A SELECT, UPDATE or DELETE runs at this level, so a FROM here lists relations.
        var hasQuery = false
        /// Inside the FROM list (a comma starts another relation).
        var inFrom = false
        /// The next name is a relation.
        var expectsRelation = false
    }

    /// Reads the statement: its relations, the functions a compute-node query refuses, and syntax Redshift doesn't have.
    mutating func analyze() {
        let first = statement.keyword(0)
        let commonTables = commonTableNames()
        var levels = [Level()]
        var calls: [String] = []
        var substrAt: Int?
        var distinctAt: Int?
        switch first {
        case "INSERT", "MERGE":
            levels[0].hasQuery = true
            levels[0].inFrom = first == "MERGE"
            if statement.isWord(1, "INTO"), let target = statement.qualifiedName(at: 2) { noteRelation(target.parts, commonTables, isTarget: true) }
        case "UPDATE":
            levels[0].hasQuery = true
            if let target = statement.qualifiedName(at: 1) { noteRelation(target.parts, commonTables, isTarget: true) }
        case "DELETE":
            levels[0].hasQuery = true
        case "TRUNCATE":
            if let target = statement.qualifiedName(at: statement.isWord(1, "TABLE") ? 2 : 1) { noteRelation(target.parts, commonTables, isTarget: true) }
        case "CREATE":
            if Rules.isCreateTableAs(statement) { readsComputeTables = true }
        default:
            break
        }
        var index = 0
        while index < statement.count, textRefusal == nil {
            guard let token = statement.token(index) else { break }
            let top = levels.count - 1
            if token.kind == .word || token.kind == .quotedName {
                if let name = statement.name(index, caseSensitive: caseSensitive), RedshiftStandInRewriter.queryLogViews.contains(name) {
                    readsQueryLog = true
                }
                if levels[top].expectsRelation {
                    if statement.isWord(index, "ONLY") || statement.isWord(index, "LATERAL") {
                        index += 1
                        continue
                    }
                    levels[top].expectsRelation = false
                    if let name = statement.qualifiedName(at: index), !statement.isPunctuation(name.end, "(") {
                        noteRelation(name.parts, commonTables)
                        index = name.end
                        continue
                    }
                }
            } else if levels[top].expectsRelation, !statement.isPunctuation(index, "(") {
                levels[top].expectsRelation = false
            }
            switch token.kind {
            case .punctuation:
                if statement.isPunctuation(index, "(") {
                    var level = Level()
                    if levels[top].expectsRelation {
                        levels[top].expectsRelation = false
                        if !statement.isWord(index + 1, oneOf: ["SELECT", "WITH", "VALUES"]) {
                            level = Level(hasQuery: true, inFrom: true, expectsRelation: true)
                        }
                    }
                    levels.append(level)
                } else if statement.isPunctuation(index, ")") {
                    if levels.count > 1 { levels.removeLast() }
                } else if statement.isPunctuation(index, ","), levels[top].inFrom {
                    levels[top].expectsRelation = true
                }
            case .escapeString:
                let text = statement.text(index)
                textRefusal = Rules.escapeString.refusal(["token": String(text.dropFirst())], position: statement.position(index).map { $0 + 1 },
                                                         logText: logText)
            case .word:
                let word = statement.keyword(index)
                switch word {
                case "SELECT":
                    levels[top].hasQuery = true
                    levels[top].inFrom = false
                case "FROM":
                    if levels[top].hasQuery, !statement.isWord(index - 1, "DISTINCT") {
                        levels[top].inFrom = true
                        levels[top].expectsRelation = true
                    }
                case "JOIN":
                    if levels[top].inFrom { levels[top].expectsRelation = true }
                case "USING":
                    if levels[top].inFrom, !statement.isPunctuation(index + 1, "(") { levels[top].expectsRelation = true }
                case "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "OFFSET", "UNION", "INTERSECT", "EXCEPT", "MINUS", "WINDOW", "QUALIFY", "FOR",
                     "SET", "WHEN":
                    levels[top].inFrom = false
                case "INTO":
                    // SELECT … INTO makes a table.
                    if levels.count == 1, levels[top].hasQuery, !statement.isWord(index - 1, oneOf: ["INSERT", "MERGE"]) {
                        var target = index + 1
                        while statement.isWord(target, oneOf: ["TEMP", "TEMPORARY", "UNLOGGED", "TABLE"]) { target += 1 }
                        if let name = statement.qualifiedName(at: target) {
                            noteRelation(name.parts, commonTables, isTarget: true)
                            index = name.end
                            continue
                        }
                    }
                case "IS":
                    if statement.isWord(index + 1, "DISTINCT") || (statement.isWord(index + 1, "NOT") && statement.isWord(index + 2, "DISTINCT")) {
                        distinctAt = distinctAt ?? index
                    }
                case "RETURNING":
                    if levels.count == 1, first == "INSERT" || first == "UPDATE" || first == "DELETE" { refuseClause(at: index) }
                case "ON":
                    if first == "INSERT", statement.isWord(index + 1, "CONFLICT") { refuseClause(at: index) }
                case "FILTER":
                    if statement.isPunctuation(index - 1, ")"), statement.isPunctuation(index + 1, "("), statement.isWord(index + 2, "WHERE") {
                        refuseClause(at: index)
                    }
                case "VALUES":
                    // Redshift takes VALUES only as the rows of INSERT (and of MERGE's INSERT).
                    let inserts = first == "INSERT" || first == "MERGE"
                    let allowed = statement.isWord(index - 1, oneOf: ["DEFAULT", "INSERT"])
                        || (inserts && levels.count == 1 && (statement.isPunctuation(index - 1, ")") || statement.isName(index - 1)))
                    if !allowed { refuseClause(at: index) }
                default:
                    if let signature = Rules.leaderNodeKeywords[word], !statement.isPunctuation(index - 1, ".") {
                        calls.append(signature)
                    } else if statement.isPunctuation(index + 1, "("), let name = calledName(index) {
                        if name == "substr" {
                            substrAt = substrAt ?? index
                        } else if let signature = leaderNodeSignature(name, at: index) {
                            calls.append(signature)
                        }
                    }
                }
            default:
                break
            }
            index += 1
        }
        guard textRefusal == nil else { return }
        if let missingRelation {
            note(Rules.provisionedOnlyView)
            refusal = Rules.provisionedOnlyView.refusal(["name": missingRelation.name], position: statement.position(missingRelation.index),
                                                        logText: logText)
            return
        }
        guard readsComputeTables else { return }
        if let substrAt {
            note(Rules.substr)
            refusal = Rules.substr.refusal(position: statement.position(substrAt), logText: logText)
        } else if !calls.isEmpty {
            var signatures: [String] = []
            for call in calls where !signatures.contains(call) { signatures.append(call) }
            note(Rules.leaderNodeFunction)
            let notices = signatures.map { RedshiftStandInNotice(message: Rules.leaderNodeNotice.message(["signature": $0])) }
            refusal = Rules.leaderNodeFunction.refusal(notices: notices, logText: logText)
        } else if let distinctAt {
            note(Rules.distinctFrom)
            refusal = Rules.distinctFrom.refusal(position: statement.position(distinctAt), logText: logText)
        }
    }

    private mutating func refuseClause(at index: Int) {
        textRefusal = Rules.postgresClause.refusal(["token": statement.text(index)], position: statement.position(index), logText: logText)
    }

    /// The names WITH gives its common table expressions.
    private func commonTableNames() -> Set<String> {
        var names: Set<String> = []
        for index in 0..<statement.count where statement.isName(index) {
            guard statement.isWord(index - 1, oneOf: ["WITH", "RECURSIVE"]) || statement.isPunctuation(index - 1, ",") else { continue }
            var next = index + 1
            if statement.isPunctuation(next, "("), let close = statement.closing(next) { next = close + 1 }
            if statement.isWord(next, "AS"), statement.isPunctuation(next + 1, "("), let name = statement.name(index, caseSensitive: caseSensitive) {
                names.insert(name)
            }
        }
        return names
    }

    /// Notes a relation the statement reads (or, as `isTarget`, writes): whether it makes the query run on the compute
    /// nodes, and whether it's a view of the query log.
    private mutating func noteRelation(_ parts: [Int], _ commonTables: Set<String>, isTarget: Bool = false) {
        let names = parts.map { statement.name($0, caseSensitive: caseSensitive) ?? "" }
        guard let table = names.last, let first = parts.first else { return }
        if RedshiftStandInRewriter.queryLogViews.contains(table) { readsQueryLog = true }
        // System views live in pg_catalog, which a name without a schema finds first.
        let namesCatalog = names.count == 1 || names[names.count - 2] == "pg_catalog"
        if session.deployment == .serverless, missingRelation == nil, namesCatalog, Rules.isProvisionedOnly(table) {
            missingRelation = (names.joined(separator: "."), first)
        }
        if isTarget {
            readsComputeTables = true
            return
        }
        if names.count == 1, commonTables.contains(table) { return }
        relations.append(parts)
        if ["stl_", "stv_", "svl_", "svv_", "sys_"].contains(where: table.hasPrefix) {
            readsComputeTables = true
            return
        }
        if names.count >= 2 {
            let schema = names[names.count - 2]
            if schema == "pg_catalog" || schema == "information_schema" { return }
        } else if table.hasPrefix("pg_") {
            return
        }
        readsComputeTables = true
    }

    /// The name of the function called at `index` (whose `(` follows), when it's one of the built-in functions: not
    /// another schema's (pg_catalog's is), and not the name a CREATE FUNCTION or PROCEDURE gives.
    private func calledName(_ index: Int) -> String? {
        if statement.isPunctuation(index - 1, ".") {
            guard statement.isWord(index - 2, "PG_CATALOG"), !statement.isPunctuation(index - 3, ".") else { return nil }
        }
        let start = statement.isPunctuation(index - 1, ".") ? index - 2 : index
        if statement.isWord(start - 1, oneOf: ["FUNCTION", "PROCEDURE"]) { return nil }
        return statement.name(index, caseSensitive: false)
    }

    /// The INFO signature for a call to `name` at `index` when a compute-node query refuses it, or nil when it runs
    /// there.
    private func leaderNodeSignature(_ name: String, at index: Int) -> String? {
        guard let close = statement.closing(index + 1) else { return nil }
        let arguments = statement.commaSeparated(from: index + 2, before: close).filter { !$0.isEmpty }
        if let known = Rules.leaderNodeFunctions[name] {
            return known[arguments.count] ?? guessedSignature(name, arguments)
        }
        guard Rules.unsupportedFunctions.contains(name) else { return nil }
        // Redshift's own CONVERT(type, expression) runs anywhere; PostgreSQL's takes three arguments.
        if name == "convert", arguments.count == 2 { return nil }
        return guessedSignature(name, arguments)
    }

    /// `name(type,type…)`, each argument's type guessed from how it's written.
    private func guessedSignature(_ name: String, _ arguments: [Range<Int>]) -> String {
        name + "(" + arguments.map { guessedType($0, unknownStrings: false) }.joined(separator: ",") + ")"
    }

    /// The type of the argument in `range` as PostgreSQL would resolve it from how it's written: numbers, strings
    /// (`unknown` until a function's signature decides, when `unknownStrings`), booleans, casts; text otherwise.
    func guessedType(_ range: Range<Int>, unknownStrings: Bool) -> String {
        if range.count == 1, let token = statement.token(range.lowerBound) {
            switch token.kind {
            case .number:
                let text = statement.text(range.lowerBound)
                if text.contains(".") || text.contains("e") || text.contains("E") { return "numeric" }
                return Int32(text) != nil ? "integer" : Int64(text) != nil ? "bigint" : "numeric"
            case .string, .escapeString, .dollarString:
                return unknownStrings ? "unknown" : "text"
            case .word:
                if statement.isWord(range.lowerBound, "TRUE") || statement.isWord(range.lowerBound, "FALSE") { return "boolean" }
            default:
                break
            }
        }
        if range.count >= 3, statement.isCast(range.upperBound - 2), let type = statement.name(range.upperBound - 1, caseSensitive: false) {
            switch type {
            case "int", "int4", "integer": return "integer"
            case "int8", "bigint": return "bigint"
            case "int2", "smallint": return "smallint"
            case "float8", "float": return "double precision"
            case "float4", "real": return "real"
            case "varchar": return "character varying"
            case "char", "bpchar", "character": return "character"
            case "timestamp": return "timestamp without time zone"
            case "timestamptz": return "timestamp with time zone"
            case "bool": return "boolean"
            default: return type
            }
        }
        return "text"
    }

    // MARK: Rewriting

    /// Writes the statement's edits, after `analyze()`.
    mutating func rewriteStatement() {
        guard refusal == nil, textRefusal == nil else { return }
        rewriteTop()
        guard refusal == nil else { return }
        rewrite(from: 0, to: statement.count)
    }

    /// The text of tokens `from` through `through` with the edits inside them applied.
    func render(_ from: Int, through: Int) -> String {
        guard from <= through else { return "" }
        let bytes = statement.byteRange(from, through: through)
        var text = ""
        var offset = bytes.lowerBound
        let inside = edits.filter { $0.range.lowerBound >= bytes.lowerBound && $0.range.upperBound <= bytes.upperBound }
            .sorted { $0.range.lowerBound != $1.range.lowerBound ? $0.range.lowerBound < $1.range.lowerBound : $0.range.upperBound > $1.range.upperBound }
        for edit in inside where edit.range.lowerBound >= offset {
            text += statement.tokens.text(offset..<edit.range.lowerBound) + edit.text
            offset = edit.range.upperBound
        }
        return text + statement.tokens.text(offset..<bytes.upperBound)
    }

    private func render(_ range: Range<Int>) -> String {
        render(range.lowerBound, through: range.upperBound - 1)
    }

    mutating func replace(_ from: Int, through: Int, with text: String) {
        edits.append(RedshiftStandInEdit(statement.byteRange(from, through: through), text))
    }

    /// Rewrites the tokens from `start` up to `end` (exclusive).
    mutating func rewrite(from start: Int, to end: Int) {
        var index = start
        while index < end, refusal == nil {
            guard let token = statement.token(index) else { break }
            switch token.kind {
            case .quotedName:
                foldQuotedName(index)
                index += 1
            case .word:
                index = rewriteWord(index)
            default:
                index += 1
            }
        }
    }

    /// Folds a quoted name to lower case, as Redshift does unless enable_case_sensitive_identifier is on.
    private mutating func foldQuotedName(_ index: Int) {
        guard foldsQuotedNames, !caseSensitive, let token = statement.token(index) else { return }
        let bytes = statement.tokens.bytes[token.range]
        guard bytes.contains(where: { $0 >= 0x41 && $0 <= 0x5A }) else { return }
        // An owner's name keeps its case.
        if statement.isWord(index - 1, "AUTHORIZATION") || (statement.isWord(index - 2, "OWNER") && statement.isWord(index - 1, "TO")) { return }
        replace(index, through: index, with: String(decoding: bytes.map(RedshiftStandInTokens.lowercased), as: UTF8.self))
        note(Rules.quotedNames)
    }

    /// Rewrites the word at `index` and returns the index to go on from.
    private mutating func rewriteWord(_ index: Int) -> Int {
        guard let token = statement.token(index) else { return index + 1 }
        let afterDot = statement.isPunctuation(index - 1, ".")
        if statement.tokens.bytes[token.range.lowerBound] == UInt8(ascii: "#") {
            if !afterDot, let name = statement.name(index, caseSensitive: false) {
                replace(index, through: index, with: "pg_temp." + name.dropFirst())
                note(Rules.tempNames)
            }
            return index + 1
        }
        let qualifiedByCatalog = afterDot && statement.isWord(index - 2, "PG_CATALOG") && !statement.isPunctuation(index - 3, ".")
        if afterDot, !qualifiedByCatalog { return index + 1 }
        let start = qualifiedByCatalog ? index - 2 : index
        if statement.isWord(start - 1, oneOf: ["FUNCTION", "PROCEDURE"]) { return index + 1 }
        let open = index + 1
        guard statement.isPunctuation(open, "("), let close = statement.closing(open) else {
            rewriteBareWord(index, qualifiedByCatalog: qualifiedByCatalog)
            return index + 1
        }
        switch statement.keyword(index) {
        case "VERSION":
            replace(start, through: index, with: "pg_standin.version")
            note(Rules.version)
        case "CURRENT_SETTING":
            replace(start, through: index, with: "pg_standin.current_setting")
            note(Rules.currentSetting)
        case "NVL":
            replace(start, through: index, with: "coalesce")
            note(Rules.nvl)
        case "AVG":
            replace(start, through: index, with: "pg_standin.avg")
            note(Rules.average)
        case "REGEXP_REPLACE":
            replace(start, through: index, with: "pg_standin.regexp_replace")
            note(Rules.regexpReplace)
        case "ARRAY":
            let arguments = statement.commaSeparated(from: open + 1, before: close)
            guard !qualifiedByCatalog, !statement.isWord(open + 1, oneOf: ["SELECT", "WITH", "VALUES"]), arguments.allSatisfy({ !$0.isEmpty }) else {
                break
            }
            rewrite(from: open + 1, to: close)
            let values = arguments.map { "pg_standin.super_value(\(render($0)))" }.joined(separator: ", ")
            replace(index, through: close, with: "pg_standin.\"array\"(\(values))")
            note(Rules.superArray)
            return close + 1
        case "GETDATE":
            if close == open + 1 {
                // A call named after the type casts to it and names the column after it, as Redshift does.
                replace(start, through: close, with: "pg_catalog.\"timestamp\"(pg_catalog.getdate())")
                note(Rules.timestampFunctions)
                return close + 1
            }
        case "PG_LAST_QUERY_ID", "LAST_USER_QUERY_ID", "PG_LAST_COPY_ID", "PG_LAST_COPY_COUNT", "PG_LAST_UNLOAD_ID", "PG_LAST_UNLOAD_COUNT":
            if close == open + 1 {
                let value: Int64 = switch statement.keyword(index) {
                case "PG_LAST_QUERY_ID": session.lastQueryID
                case "LAST_USER_QUERY_ID": session.lastUserQueryID
                case "PG_LAST_COPY_ID": session.lastCopyID
                case "PG_LAST_COPY_COUNT": session.lastCopyCount
                case "PG_LAST_UNLOAD_ID": session.lastUnloadID
                default: session.lastUnloadCount
                }
                replace(open, through: close, with: "(\(value))")
                note(Rules.sessionIDs)
                return close + 1
            }
        case "DATEADD", "DATEDIFF", "DATE_PART":
            if statement.isWord(index, "DATE_PART") {
                replace(start, through: index, with: "pg_catalog.pgdate_part")
                note(Rules.datePart)
            }
            if let part = statement.commaSeparated(from: open + 1, before: close).first, part.count == 1,
               statement.token(part.lowerBound)?.kind == .word, let name = statement.name(part.lowerBound, caseSensitive: false) {
                replace(part.lowerBound, through: part.lowerBound, with: "'\(name)'")
                note(Rules.datePart)
                return part.upperBound
            }
        case "NVL2":
            let arguments = statement.commaSeparated(from: open + 1, before: close)
            guard arguments.count == 3, arguments.allSatisfy({ !$0.isEmpty }) else { break }
            rewrite(from: open + 1, to: close)
            replace(start, through: close, with: "CASE WHEN (\(render(arguments[0]))) IS NOT NULL THEN (\(render(arguments[1]))) ELSE (\(render(arguments[2]))) END")
            note(Rules.nvl2)
            return close + 1
        case "DECODE":
            let arguments = statement.commaSeparated(from: open + 1, before: close)
            if arguments.count == 2 {
                note(Rules.decodeArguments)
                let types = arguments.map { guessedType($0, unknownStrings: true) }.joined(separator: ", ")
                refusal = Rules.decodeArguments.refusal(["types": types], position: statement.position(index), logText: logText)
                return close + 1
            }
            guard arguments.count >= 3, arguments.allSatisfy({ !$0.isEmpty }) else { break }
            rewrite(from: open + 1, to: close)
            let expression = render(arguments[0])
            var text = "CASE"
            var search = 1
            while search + 1 < arguments.count {
                text += " WHEN (\(expression)) IS NOT DISTINCT FROM (\(render(arguments[search]))) THEN (\(render(arguments[search + 1])))"
                search += 2
            }
            if search < arguments.count { text += " ELSE (\(render(arguments[search])))" }
            replace(start, through: close, with: text + " END")
            note(Rules.decode)
            return close + 1
        case "LISTAGG", "PERCENTILE_CONT", "PERCENTILE_DISC":
            guard statement.isWord(close + 1, "WITHIN"), statement.isWord(close + 2, "GROUP"), statement.isPunctuation(close + 3, "("),
                  let groupClose = statement.closing(close + 3) else { break }
            if statement.isWord(groupClose + 1, "OVER") {
                refusal = Rules.gap("\(statement.keyword(index)) with WITHIN GROUP as a window function", rule: Rules.orderedWindowGap,
                                    position: statement.position(index), logText: logText)
                note(Rules.orderedWindowGap)
                return close + 1
            }
            guard statement.isWord(index, "LISTAGG"), statement.isWord(close + 4, "ORDER"), statement.isWord(close + 5, "BY") else { break }
            rewrite(from: open + 1, to: close)
            rewrite(from: close + 4, to: groupClose)
            replace(start, through: groupClose, with: "listagg(\(render(open + 1, through: close - 1)) \(render(close + 4, through: groupClose - 1)))")
            note(Rules.listagg)
            return groupClose + 1
        case "CONVERT":
            let arguments = statement.commaSeparated(from: open + 1, before: close)
            guard arguments.count == 2, arguments.allSatisfy({ !$0.isEmpty }) else { break }
            rewrite(from: open + 1, to: close)
            replace(start, through: close, with: "CAST((\(render(arguments[1]))) AS \(render(arguments[0])))")
            note(Rules.convert)
            return close + 1
        case "PG_CANCEL_BACKEND", "PG_TERMINATE_BACKEND", "PG_BACKEND_PID":
            return rewriteOpsCall(index, start: start, open: open, close: close)
        default:
            break
        }
        return index + 1
    }

    /// Rewrites Redshift's functions written without parentheses, and MINUS.
    private mutating func rewriteBareWord(_ index: Int, qualifiedByCatalog: Bool) {
        guard !qualifiedByCatalog, !statement.isPunctuation(index + 1, "."), !statement.isWord(index - 1, "AS") else { return }
        switch statement.keyword(index) {
        case "SYSDATE":
            replace(index, through: index, with: "pg_catalog.\"timestamp\"(pg_catalog.sysdate())")
            note(Rules.timestampFunctions)
        case "CURRENT_USER_ID":
            replace(index, through: index, with: "pg_catalog.current_user_id()")
            note(Rules.currentUserID)
        case "CURRENT_NAMESPACE":
            replace(index, through: index, with: "pg_standin.current_namespace()")
            note(Rules.currentNamespace)
        case "MINUS":
            if statement.isWord(index + 1, oneOf: ["SELECT", "ALL", "DISTINCT"]) || statement.isPunctuation(index + 1, "(") {
                replace(index, through: index, with: "EXCEPT")
                note(Rules.minus)
            }
        default:
            break
        }
    }

    /// SELECT TOP n: the query with LIMIT n, when the SELECT is the statement's own and nothing else limits it.
    private mutating func rewriteTop() {
        var depth = 0
        var tops: [(index: Int, depth: Int)] = []
        var limited = false
        for index in 0..<statement.count {
            if statement.isPunctuation(index, "(") {
                depth += 1
            } else if statement.isPunctuation(index, ")") {
                depth -= 1
            } else if statement.isWord(index, "TOP"), statement.isWord(index - 1, "SELECT"),
                      let count = statement.token(index + 1), count.kind == .number || count.kind == .parameter {
                tops.append((index, depth))
            } else if depth == 0, statement.isWord(index, oneOf: ["UNION", "INTERSECT", "EXCEPT", "MINUS", "LIMIT", "OFFSET", "FETCH"]) {
                limited = true
            }
        }
        guard let first = tops.first else { return }
        guard tops.count == 1, first.depth == 0, !limited else {
            let at = tops.first { $0.depth > 0 }?.index ?? first.index
            refusal = Rules.gap("TOP in a subquery, beside a set operation or with LIMIT", rule: Rules.topGap, position: statement.position(at),
                                logText: logText)
            note(Rules.topGap)
            return
        }
        replace(first.index, through: first.index + 1, with: "")
        let end = statement.byteRange.upperBound
        edits.append(RedshiftStandInEdit(end..<end, " LIMIT " + statement.text(first.index + 1)))
        note(Rules.top)
    }
}
