import Foundation

// MARK: Variables

/// Where a system variable’s value came from (`performance_schema.variables_info.VARIABLE_SOURCE`).
public enum MySQLVariableSource: String, Hashable, Sendable, Codable, CaseIterable {
    /// MySQL’s built-in default.
    case compiled = "COMPILED"
    /// The global option file.
    case global = "GLOBAL"
    /// The server’s own option file in its data directory.
    case server = "SERVER"
    /// An option file named with `--defaults-file`.
    case explicit = "EXPLICIT"
    /// An option file named with `--defaults-extra-file`.
    case extra = "EXTRA"
    /// The user’s option file.
    case user = "USER"
    /// The login path file.
    case login = "LOGIN"
    /// The server’s command line.
    case commandLine = "COMMAND_LINE"
    /// `mysqld-auto.cnf`, written by SET PERSIST.
    case persisted = "PERSISTED"
    /// Changed while the server runs (SET GLOBAL).
    case dynamic = "DYNAMIC"

    /// What a list shows: “Default”, “Option file”, “Persisted”, “Changed at run time”.
    public var displayName: String {
        switch self {
        case .compiled: "Default"
        case .global, .server, .explicit, .extra, .user, .login: "Option file"
        case .commandLine: "Command line"
        case .persisted: "Persisted"
        case .dynamic: "Changed at run time"
        }
    }
}

/// The Amazon Aurora parameter group a setting lives in: Aurora’s master user can’t change global settings with SET
/// GLOBAL, so they change in the cluster’s or the instance’s parameter group in Amazon RDS.
public enum AuroraParameterGroupLevel: String, Hashable, Sendable, Codable, CaseIterable {
    /// The DB cluster parameter group: one value for every instance in the cluster (`binlog_format`, `time_zone`,
    /// `require_secure_transport`…).
    case cluster
    /// The instance’s DB parameter group (`max_connections`, `slow_query_log`, `long_query_time`…).
    case instance
    /// Aurora manages it itself (`innodb_read_only`, `aurora_version`); it can’t be changed.
    case managed

    /// “the DB cluster parameter group”, “the instance’s DB parameter group”.
    public var displayName: String {
        switch self {
        case .cluster: "the DB cluster parameter group"
        case .instance: "the instance’s DB parameter group"
        case .managed: "Amazon Aurora itself"
        }
    }
}

/// A system variable with its global and session values, where its value came from, and its limits.
public struct MySQLVariable: Hashable, Sendable, Identifiable {
    public var name: String
    /// The server-wide value; nil for a variable that exists only in sessions (`timestamp`, `pseudo_thread_id`).
    public var globalValue: String?
    /// The value in PuggleDB’s own session; nil for a global-only variable (on servers whose `variables_metadata` says
    /// which they are) or when it wasn’t read.
    public var sessionValue: String?
    /// Where the global value came from; nil without the Performance Schema.
    public var source: MySQLVariableSource?
    /// The option file it was read from, when it came from one.
    public var path: String?
    /// The smallest and largest values a number may take, as the server writes them.
    public var minimum: String?
    public var maximum: String?
    /// When and by whom it was last changed while the server ran.
    public var setTime: Date?
    public var setUser: String?
    public var setHost: String?
    /// The value SET PERSIST saved for the next start; nil when none is saved.
    public var persistedValue: String?
    /// Where it can be set, from `performance_schema.variables_metadata` (MySQL 9): “GLOBAL” (for the server only),
    /// “SESSION” (for the server and each session) or “SESSION_ONLY”; nil on servers without it.
    public var scope: String?
    /// “Integer”, “Boolean”, “Enumeration”, “String”… from `variables_metadata` (MySQL 9), or MariaDB’s type (“BIGINT
    /// UNSIGNED”, “ENUM”…); nil on servers without it.
    public var dataType: String?
    /// The server’s own description, from `variables_metadata` (MySQL 9) or MariaDB’s `SYSTEM_VARIABLES`; nil on servers
    /// without it.
    public var documentation: String?
    /// Whether it can’t change while the server runs, as MariaDB says; nil on MySQL, which doesn’t say.
    public var isReadOnly: Bool?

    public init(name: String, globalValue: String? = nil, sessionValue: String? = nil, source: MySQLVariableSource? = nil, path: String? = nil, minimum: String? = nil,
                maximum: String? = nil, setTime: Date? = nil, setUser: String? = nil, setHost: String? = nil, persistedValue: String? = nil, scope: String? = nil,
                dataType: String? = nil, documentation: String? = nil, isReadOnly: Bool? = nil) {
        self.name = name
        self.globalValue = globalValue
        self.sessionValue = sessionValue
        self.source = source
        self.path = path
        self.minimum = minimum
        self.maximum = maximum
        self.setTime = setTime
        self.setUser = setUser
        self.setHost = setHost
        self.persistedValue = persistedValue
        self.scope = scope
        self.dataType = dataType
        self.documentation = documentation
        self.isReadOnly = isReadOnly
    }

    public var id: String { name }

    /// The session’s value differs from the server’s: PuggleDB’s profile or a SET changed it for the session.
    public var differsInSession: Bool {
        guard let globalValue, let sessionValue else { return false }
        return globalValue != sessionValue
    }
}

/// System variables: their global and session values with where each came from, and the statements that change them
/// (SET GLOBAL, SET PERSIST, SET PERSIST_ONLY, RESET PERSIST). Amazon Aurora’s master user can’t change global settings
/// (SET GLOBAL and SET PERSIST fail with 1227), so on Aurora the writers carry a refusal that names the parameter group
/// the setting lives in, and `editRefusal` says so before anything is offered. On Amazon RDS for MySQL (`isAmazonRDS`, as
/// `MySQLAmazonRDS.manages` finds) they name the instance’s DB parameter group once the server refuses.
public enum MySQLVariables {
    typealias Admin = MySQLServerAdmin

    // MARK: Reading

    /// Every system variable, in name order, with its global and session values, source, option file, limits, the
    /// last change while the server ran, and any persisted value; on MySQL 9 also its scope, type and description
    /// (`variables_metadata`, which 8.0 and 8.4 don’t have). Without the Performance Schema, or for an account that may
    /// not read it, the values come from SHOW VARIABLES without their sources.
    public static func variables(session: any MySQLSession) async throws -> [MySQLVariable] {
        let server = session.server
        if server.isMariaDB { return try await MariaDBVariables.variables(session: session) }
        func shown() async throws -> [MySQLVariable] {
            let global = try await Admin.rows("SHOW GLOBAL VARIABLES", session: session)
            let local = try await Admin.rows("SHOW SESSION VARIABLES", session: session)
            return merged(global: global, session: local)
        }
        guard server.performanceSchema else { return try await shown() }
        var metadata = server.isAtLeast(9, 0)
        while true {
            do {
                return try await Admin.rows(variablesQuery(metadata: metadata), session: session).map(variable(from:))
            } catch let error as any RelationalServerError where metadata && error.serverMessage.number == Admin.missingTableError {
                metadata = false
            } catch let error as any RelationalServerError where error.serverMessage.number.map(Admin.privilegeErrors.contains) == true {
                return try await shown()
            }
        }
    }

    /// The variables with their values, sources, persisted values and, when asked, `variables_metadata`’s scope, type
    /// and description.
    static func variablesQuery(metadata: Bool) -> String {
        """
            SELECT i.VARIABLE_NAME AS name, g.VARIABLE_VALUE AS global_value, s.VARIABLE_VALUE AS session_value, i.VARIABLE_SOURCE AS source,
            i.VARIABLE_PATH AS path, i.MIN_VALUE AS min_value, i.MAX_VALUE AS max_value, UNIX_TIMESTAMP(i.SET_TIME) AS set_time,
            i.SET_USER AS set_user, i.SET_HOST AS set_host, p.VARIABLE_VALUE AS persisted_value,
            \(metadata ? "m.VARIABLE_SCOPE" : "NULL") AS scope, \(metadata ? "m.DATA_TYPE" : "NULL") AS data_type, \(metadata ? "m.DOCUMENTATION" : "NULL") AS documentation
            FROM performance_schema.variables_info i
            LEFT JOIN performance_schema.global_variables g ON g.VARIABLE_NAME = i.VARIABLE_NAME
            LEFT JOIN performance_schema.session_variables s ON s.VARIABLE_NAME = i.VARIABLE_NAME
            LEFT JOIN performance_schema.persisted_variables p ON p.VARIABLE_NAME = i.VARIABLE_NAME
            \(metadata ? "LEFT JOIN performance_schema.variables_metadata m ON m.VARIABLE_NAME = i.VARIABLE_NAME" : "")
            ORDER BY i.VARIABLE_NAME
            """
    }

    /// A variable from a row of `variablesQuery`: with metadata, a global-only variable has no session value and a
    /// session-only one no global value; without it, a session-only variable has no global row.
    static func variable(from row: Admin.Row) -> MySQLVariable {
        let scope = row.text("scope")
        var global = row.text("global_value")
        var local = row.text("session_value")
        if scope == "SESSION_ONLY" { global = nil }
        if scope == "GLOBAL" { local = nil }
        return MySQLVariable(name: row.string("name"), globalValue: global, sessionValue: local, source: row.text("source").flatMap(MySQLVariableSource.init),
                             path: row.trimmed("path"), minimum: row.text("min_value"), maximum: row.text("max_value"), setTime: row.date("set_time"),
                             setUser: row.trimmed("set_user"), setHost: row.trimmed("set_host"), persistedValue: row.text("persisted_value"), scope: scope,
                             dataType: row.text("data_type"), documentation: row.trimmed("documentation"))
    }

    /// The variables from SHOW GLOBAL VARIABLES and SHOW SESSION VARIABLES, in name order.
    static func merged(global: [Admin.Row], session: [Admin.Row]) -> [MySQLVariable] {
        var byName: [String: MySQLVariable] = [:]
        for row in global {
            let name = row.string("Variable_name")
            byName[name] = MySQLVariable(name: name, globalValue: row.text("Value"))
        }
        for row in session {
            let name = row.string("Variable_name")
            byName[name, default: MySQLVariable(name: name)].sessionValue = row.text("Value")
        }
        return byName.values.sorted { $0.name < $1.name }
    }

    /// The session variables of a connection of its own (a console’s), in name order, as `SHOW SESSION VARIABLES`
    /// gives them there: each with its `sessionValue` only.
    public static func sessionVariables(on connection: any RelationalConnection) async throws -> [MySQLVariable] {
        let result = try await connection.query("SHOW SESSION VARIABLES")
        return Admin.Rows(result).all.map { MySQLVariable(name: $0.string("Variable_name"), sessionValue: $0.text("Value")) }.sorted { $0.name < $1.name }
    }

    // MARK: Amazon Aurora

    /// Where a setting lives on Amazon Aurora: the DB cluster parameter group (one value for every instance), the
    /// instance’s DB parameter group, or Aurora itself (it can’t be changed). From Aurora’s parameter reference as
    /// researched for Aurora MySQL 3 and 8.4; a name it doesn’t list is taken to be an instance parameter.
    public static func parameterGroup(for name: String) -> AuroraParameterGroupLevel {
        let name = name.lowercased().replacingOccurrences(of: "-", with: "_")
        if auroraManaged.contains(name) { return .managed }
        if auroraClusterParameters.contains(name) { return .cluster }
        if auroraClusterPrefixes.contains(where: name.hasPrefix) { return .cluster }
        return .instance
    }

    /// Why a global setting can’t be changed here, or nil when it can: on Amazon Aurora, always, with the parameter
    /// group it lives in.
    public static func editRefusal(for name: String, server: MySQLServerInfo) -> String? {
        guard server.isAurora else { return nil }
        return auroraRefusal(for: name)
    }

    /// The sentence for a setting Amazon Aurora won’t let its master user change: where to change it instead.
    static func auroraRefusal(for name: String) -> String {
        switch parameterGroup(for: name) {
        case .managed:
            return "Amazon Aurora manages \(name) itself; it can’t be changed."
        case .cluster:
            return "Amazon Aurora doesn’t let its master user change global settings with SET GLOBAL or SET PERSIST. Change \(name) in the DB cluster parameter group in Amazon RDS; it applies to every instance in the cluster, and settings that aren’t dynamic take effect after a reboot."
        case .instance:
            return "Amazon Aurora doesn’t let its master user change global settings with SET GLOBAL or SET PERSIST. Change \(name) in the instance’s DB parameter group in Amazon RDS; settings that aren’t dynamic take effect after the instance reboots."
        }
    }

    /// Settings Aurora manages itself.
    static let auroraManaged: Set<String> = [
        "aurora_version", "aurora_server_id", "innodb_read_only", "version", "version_comment", "version_compile_machine", "version_compile_os",
        "datadir", "basedir", "hostname", "port", "socket", "pid_file", "innodb_data_home_dir", "innodb_page_size", "innodb_log_file_size",
        "innodb_redo_log_capacity", "default_authentication_plugin", "lower_case_table_names",
    ]

    /// Cluster-level parameters, by name.
    static let auroraClusterParameters: Set<String> = [
        "require_secure_transport", "tls_version", "ssl_cipher", "time_zone", "event_scheduler", "authentication_policy", "auto_increment_increment",
        "auto_increment_offset", "completion_type", "default_storage_engine", "enforce_gtid_consistency", "gtid_mode", "innodb_autoinc_lock_mode",
        "innodb_checksums", "innodb_cmp_per_index_enabled", "innodb_commit_concurrency", "innodb_default_row_format", "innodb_file_per_table",
        "innodb_flush_log_at_trx_commit", "innodb_online_alter_log_max_size", "innodb_optimize_fulltext_only", "innodb_print_all_deadlocks",
        "innodb_purge_batch_size", "innodb_purge_threads", "innodb_rollback_on_timeout", "innodb_rollback_segments", "innodb_spin_wait_delay",
        "innodb_strict_mode", "innodb_support_xa", "innodb_sync_array_size", "innodb_sync_spin_loops", "innodb_table_locks", "innodb_undo_directory",
        "innodb_undo_logs", "innodb_undo_tablespaces", "lc_time_names", "master_verify_checksum", "source_verify_checksum", "server_id",
        "skip_character_set_client_handshake", "skip_name_resolve", "sync_frm", "replica_preserve_commit_order", "replica_transaction_retries",
        "slave_preserve_commit_order", "slave_transaction_retries", "aurora_load_from_s3_role", "aurora_select_into_s3_role", "aurora_parallel_query",
        "aurora_enhanced_binlog", "aurora_enable_repl_bin_log_filtering", "aurora_enable_replica_log_compression", "aurora_disable_hash_join",
        "aurora_read_replica_read_committed", "aurora_binlog_read_buffer_size", "aurora_binlog_replication_max_yield_seconds",
        "aurora_binlog_use_large_read_buffer", "aurora_mask_password_hashes_type", "aurora_enable_staggered_replica_restart",
    ]

    /// Prefixes of cluster-level parameters: the binary log’s, character sets and collations, the audit plug-in’s,
    /// replication filters, full-text tokens and AWS roles.
    static let auroraClusterPrefixes = [
        "binlog_", "character_set_", "collation_", "server_audit_", "replicate_", "innodb_ft_", "aws_default_",
    ]

    // MARK: Writing

    /// `SET GLOBAL name = value`, which lasts until the server restarts. Refused before sending on Amazon Aurora, with
    /// the parameter group to change instead; elsewhere it needs SYSTEM_VARIABLES_ADMIN (or SUPER).
    public static func setGlobal(_ name: String, to value: String, server: MySQLServerInfo, isAmazonRDS: Bool = false) -> MySQLServerAdminChange {
        let change = change("SET GLOBAL \(identifier(name)) = \(valueLiteral(value, server: server))", name: name, value: value, server: server,
                            isAmazonRDS: isAmazonRDS, notes: ["The new value lasts until the server restarts; SET PERSIST also keeps it for the next start."])
        return server.isMariaDB ? MariaDBVariables.setGlobal(change, name: name, server: server, isAmazonRDS: isAmazonRDS) : change
    }

    /// `SET PERSIST name = value`: changed now and kept for the next start (in `mysqld-auto.cnf`).
    public static func setPersist(_ name: String, to value: String, server: MySQLServerInfo, isAmazonRDS: Bool = false) -> MySQLServerAdminChange {
        let change = change("SET PERSIST \(identifier(name)) = \(valueLiteral(value, server: server))", name: name, value: value, server: server,
                            isAmazonRDS: isAmazonRDS, notes: ["The new value applies now and after the server restarts."])
        return server.isMariaDB ? MariaDBVariables.refusingPersist(change, name: name, server: server) : change
    }

    /// `SET PERSIST_ONLY name = value`: kept for the next start without changing it now, for settings that can’t change
    /// while the server runs. Needs PERSIST_RO_VARIABLES_ADMIN too.
    public static func setPersistOnly(_ name: String, to value: String, server: MySQLServerInfo, isAmazonRDS: Bool = false) -> MySQLServerAdminChange {
        var change = change("SET PERSIST_ONLY \(identifier(name)) = \(valueLiteral(value, server: server))", name: name, value: value, server: server,
                            isAmazonRDS: isAmazonRDS, notes: ["The new value applies after the server restarts."])
        if !server.isAurora, !isAmazonRDS {
            change.privilegeAdvice = "Saving a setting for the next start needs SYSTEM_VARIABLES_ADMIN and PERSIST_RO_VARIABLES_ADMIN, which this account doesn’t have."
        }
        return server.isMariaDB ? MariaDBVariables.refusingPersist(change, name: name, server: server) : change
    }

    /// `RESET PERSIST IF EXISTS name` (or `RESET PERSIST` for every saved setting when `name` is nil): the saved value
    /// is forgotten, and the setting keeps its current value until the server restarts.
    public static func resetPersist(_ name: String?, server: MySQLServerInfo, isAmazonRDS: Bool = false) -> MySQLServerAdminChange {
        let statement = name.map { "RESET PERSIST IF EXISTS \(identifier($0))" } ?? "RESET PERSIST"
        var change = MySQLServerAdminChange(statements: [statement],
                                      notes: ["The setting keeps its current value until the server restarts, then starts from its option file or default."],
                                      privilegeAdvice: privilegeAdvice(name ?? "settings", server: server, isAmazonRDS: isAmazonRDS))
        if server.isAurora { change.refusal = name.map(auroraRefusal(for:)) ?? auroraRefusal(for: "the setting") }
        return server.isMariaDB ? MariaDBVariables.refusingPersist(change, name: name, server: server) : change
    }

    /// A SET for one variable, with Aurora’s refusal and the sentences for the errors a SET can meet.
    private static func change(_ statement: String, name: String, value: String, server: MySQLServerInfo, isAmazonRDS: Bool,
                               notes: [String]) -> MySQLServerAdminChange {
        var change = MySQLServerAdminChange(statements: [statement], notes: notes, privilegeAdvice: privilegeAdvice(name, server: server, isAmazonRDS: isAmazonRDS),
                                      errorAdvice: [
                                          1193: "The server has no setting called \(name).",
                                          1228: "\(name) is a session setting; it can’t be set for the whole server.",
                                          1232: "\(name) takes a number, and \(value) isn’t one.",
                                          1238: "\(name) can’t change while the server runs. Save it with SET PERSIST_ONLY, then restart the server.",
                                      ])
        if server.isAurora { change.refusal = auroraRefusal(for: name) }
        return change
    }

    /// The sentence for a SET the server refuses for want of a privilege (1227): on MySQL the privilege it needs and how
    /// an administrator grants it; on Amazon Aurora and Amazon RDS, where nobody can, the parameter group the setting
    /// lives in.
    static func privilegeAdvice(_ name: String, server: MySQLServerInfo, isAmazonRDS: Bool = false) -> String {
        if server.isAurora { return auroraRefusal(for: name) }
        if isAmazonRDS { return MySQLAmazonRDS.settingAdvice(name) }
        return "Changing global settings needs SYSTEM_VARIABLES_ADMIN (or SUPER), which this account doesn’t have. An administrator can grant it"
            + MySQLAdvice.grant("SYSTEM_VARIABLES_ADMIN", to: server.currentUser) + ", or change \(name) themselves."
    }

    /// A variable’s name for SET: plain when it’s a plain name (`max_connections`, `validate_password.length`), else in
    /// backticks.
    static func identifier(_ name: String) -> String {
        let plain = !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }
        if plain { return name }
        return MySQLServerAdmin.quote(name)
    }

    /// A value for SET: numbers, ON, OFF and DEFAULT as they are (`slow_query_log = ON`), anything else as a string
    /// literal (`log_output = 'TABLE'`; MySQL takes enumeration names quoted, but refuses quoted numbers).
    static func valueLiteral(_ value: String, server: MySQLServerInfo) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if ["DEFAULT", "ON", "OFF"].contains(trimmed.uppercased()) { return trimmed.uppercased() }
        let isNumber = !trimmed.isEmpty && (Int64(trimmed) != nil || UInt64(trimmed) != nil
            || (Double(trimmed) != nil && trimmed.allSatisfy { $0.isNumber || $0 == "." || $0 == "-" || $0 == "+" }))
        if isNumber { return trimmed }
        return Admin.literal(value, server: server)
    }
}
