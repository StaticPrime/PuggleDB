import Foundation

/// MariaDB’s system variables: `information_schema.SYSTEM_VARIABLES`, which every account may read, has each one’s global
/// and session values, where the global value came from, its scope, type, limits, description and whether it can change
/// while the server runs (MariaDB has no `performance_schema.variables_info`). MariaDB has no SET PERSIST: SET GLOBAL
/// lasts until the server restarts, and a value kept for the next start goes in its option file.
enum MariaDBVariables {
    typealias Admin = MySQLServerAdmin

    static let variablesQuery = """
        SELECT VARIABLE_NAME AS name, GLOBAL_VALUE AS global_value, SESSION_VALUE AS session_value, GLOBAL_VALUE_ORIGIN AS origin,
        GLOBAL_VALUE_PATH AS path, NUMERIC_MIN_VALUE AS min_value, NUMERIC_MAX_VALUE AS max_value, VARIABLE_SCOPE AS scope,
        VARIABLE_TYPE AS data_type, VARIABLE_COMMENT AS documentation, READ_ONLY AS read_only
        FROM information_schema.SYSTEM_VARIABLES ORDER BY VARIABLE_NAME
        """

    static func variables(session: any MySQLSession) async throws -> [MySQLVariable] {
        try await Admin.rows(variablesQuery, session: session).map(variable(from:))
    }

    /// A variable from a row of `variablesQuery`: names in lower case as SHOW VARIABLES writes them, a global-only
    /// variable without a session value and a session-only one without a global value, its origin as a source.
    static func variable(from row: Admin.Row) -> MySQLVariable {
        let scope: String?
        switch row.string("scope").uppercased() {
        case "GLOBAL": scope = "GLOBAL"
        case "SESSION": scope = "SESSION"
        case "SESSION ONLY": scope = "SESSION_ONLY"
        default: scope = nil
        }
        let source: MySQLVariableSource?
        switch row.string("origin").uppercased() {
        case "COMPILE-TIME", "AUTO": source = .compiled
        case "CONFIG": source = .global
        case "COMMAND-LINE": source = .commandLine
        case "SQL": source = .dynamic
        default: source = nil
        }
        return MySQLVariable(name: row.string("name").lowercased(), globalValue: scope == "SESSION_ONLY" ? nil : row.text("global_value"),
                             sessionValue: scope == "GLOBAL" ? nil : row.text("session_value"), source: source, path: row.trimmed("path"),
                             minimum: row.text("min_value"), maximum: row.text("max_value"), scope: scope, dataType: row.trimmed("data_type"),
                             documentation: row.trimmed("documentation"), isReadOnly: row.optionalFlag("read_only"))
    }

    /// `SET GLOBAL` on MariaDB: its note says the value lasts until the server restarts; a refusal for want of a privilege
    /// names SUPER (or on Amazon RDS, the parameter group), and a setting that can’t change while the server runs says to
    /// set it in the option file.
    static func setGlobal(_ change: MySQLServerAdminChange, name: String, server: MySQLServerInfo, isAmazonRDS: Bool) -> MySQLServerAdminChange {
        var change = change
        change.notes = [MariaDBAdmin.setGlobalNote]
        change.privilegeAdvice = isAmazonRDS || server.isAmazonRDS ? MariaDBAdmin.rdsSettingAdvice(name) : MariaDBAdmin.setGlobalAdvice(name, server: server)
        change.errorAdvice[1238] = MariaDBAdmin.readOnlySettingAdvice(name, server: server)
        return change
    }

    /// SET PERSIST, SET PERSIST_ONLY and RESET PERSIST, refused before sending: MariaDB has none of them.
    static func refusingPersist(_ change: MySQLServerAdminChange, name: String?, server: MySQLServerInfo) -> MySQLServerAdminChange {
        var change = change
        change.refusal = MariaDBAdmin.persistRefusal(name, server: server)
        return change
    }
}
