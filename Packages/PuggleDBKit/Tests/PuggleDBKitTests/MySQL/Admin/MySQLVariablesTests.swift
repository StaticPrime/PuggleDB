import Foundation
import Testing
@testable import PuggleDBKit

/// Settings: reading them with their sources (with or without the Performance Schema and its metadata), the parameter
/// group each lives in on Amazon Aurora, and SET GLOBAL, SET PERSIST and RESET PERSIST, refused on Aurora before
/// sending.
@Suite("MySQL variables", .timeLimit(.minutes(1)))
struct MySQLVariablesTests {
    static let columns = ["name", "global_value", "session_value", "source", "path", "min_value", "max_value", "set_time", "set_user", "set_host",
                          "persisted_value", "scope", "data_type", "documentation"]

    @Test("Settings read their values, source, option file, limits, last change and persisted value: catches a setting’s source or persisted value lost")
    func reading() async throws {
        let session = MySQLServerAdminTestSession(replies: [("variables_info", MySQLServerAdminTest.rows(Self.columns, [
            ["max_connections", "200", "200", "PERSISTED", "/var/lib/mysql/mysqld-auto.cnf", "1", "100000", "1764590400", "admin", "10.0.1.5", "200", nil, nil, nil],
            ["sql_mode", "STRICT_TRANS_TABLES", "ANSI_QUOTES", "COMPILED", "", "0", "0", nil, "", "", nil, nil, nil, nil],
            ["timestamp", nil, "1764590400.000000", "COMPILED", "", "1", "2147483647", nil, nil, nil, nil, nil, nil, nil],
        ]))])
        let variables = try await MySQLVariables.variables(session: session)
        #expect(!session.sentSQL[0].contains("variables_metadata"), "MySQL 8.0 has no variables_metadata.")
        let maxConnections = variables[0]
        #expect(maxConnections.source == .persisted && maxConnections.source?.displayName == "Persisted" && maxConnections.persistedValue == "200")
        #expect(maxConnections.path == "/var/lib/mysql/mysqld-auto.cnf" && maxConnections.minimum == "1" && maxConnections.maximum == "100000")
        #expect(maxConnections.setTime == Date(timeIntervalSince1970: 1_764_590_400) && maxConnections.setUser == "admin" && maxConnections.setHost == "10.0.1.5")
        #expect(variables[1].differsInSession && variables[1].path == nil && variables[1].source == .compiled)
        #expect(variables[2].globalValue == nil && variables[2].sessionValue != nil)
    }

    @Test("On MySQL 9 settings read variables_metadata’s scope, type and description, and fall back when the table isn’t there: catches 8.4 failing on a table it lacks")
    func metadata() async throws {
        let mysql9 = MySQLServerInfo(versionString: "9.1.0", sqlMode: "", currentUser: "admin@%")
        let session = MySQLServerAdminTestSession(server: mysql9) { sql, _ in
            if sql.contains("variables_metadata") {
                return MySQLServerAdminTest.rows(Self.columns, [
                    ["max_connections", "151", "151", "COMPILED", "", "1", "100000", nil, nil, nil, nil, "GLOBAL", "Integer", "The maximum number of connections."],
                    ["pseudo_thread_id", nil, "8", "COMPILED", "", "0", "2147483647", nil, nil, nil, nil, "SESSION_ONLY", "Integer", nil],
                ])
            }
            return MySQLServerAdminTest.rows(Self.columns, [])
        }
        let variables = try await MySQLVariables.variables(session: session)
        #expect(variables[0].scope == "GLOBAL" && variables[0].sessionValue == nil && variables[0].dataType == "Integer")
        #expect(variables[0].documentation == "The maximum number of connections.")
        #expect(variables[1].globalValue == nil && variables[1].sessionValue == "8")
        let missing = MySQLServerAdminTestSession(server: mysql9) { sql, _ in
            sql.contains("variables_metadata") ? MySQLServerAdminTest.refused("Table 'performance_schema.variables_metadata' doesn't exist", number: 1146, sqlState: "42S02")
                : MySQLServerAdminTest.rows(Self.columns, [["autocommit", "ON", "ON", "COMPILED", "", "0", "0", nil, nil, nil, nil, nil, nil, nil]])
        }
        #expect(try await MySQLVariables.variables(session: missing).map(\.name) == ["autocommit"])
        #expect(missing.sentSQL.count == 2)
    }

    @Test("Without the Performance Schema, settings come from SHOW VARIABLES without sources: catches the settings list failing where performance_schema is off")
    func withoutPerformanceSchema() async throws {
        let session = MySQLServerAdminTestSession(server: MySQLServerAdminTest.noPerformanceSchema, replies: [
            ("SHOW GLOBAL VARIABLES", MySQLServerAdminTest.rows(["Variable_name", "Value"], [["max_connections", "151"], ["autocommit", "ON"]])),
            ("SHOW SESSION VARIABLES", MySQLServerAdminTest.rows(["Variable_name", "Value"], [["autocommit", "OFF"], ["timestamp", "1"]])),
        ])
        let variables = try await MySQLVariables.variables(session: session)
        #expect(variables.map(\.name) == ["autocommit", "max_connections", "timestamp"])
        #expect(variables[0].differsInSession && variables[0].source == nil && variables[2].globalValue == nil)
    }

    @Test("Each setting lives in the cluster’s or the instance’s parameter group, or Aurora manages it: catches binlog_format sent to an instance parameter group")
    func parameterGroups() {
        #expect(MySQLVariables.parameterGroup(for: "binlog_format") == .cluster)
        #expect(MySQLVariables.parameterGroup(for: "character_set_server") == .cluster)
        #expect(MySQLVariables.parameterGroup(for: "require_secure_transport") == .cluster)
        #expect(MySQLVariables.parameterGroup(for: "server_audit_events") == .cluster)
        #expect(MySQLVariables.parameterGroup(for: "max_connections") == .instance)
        #expect(MySQLVariables.parameterGroup(for: "slow_query_log") == .instance)
        #expect(MySQLVariables.parameterGroup(for: "long_query_time") == .instance)
        #expect(MySQLVariables.parameterGroup(for: "innodb_read_only") == .managed)
        #expect(MySQLVariables.parameterGroup(for: "Event-Scheduler") == .cluster)
    }

    @Test("SET GLOBAL on Aurora is refused before sending, naming the parameter group, and elsewhere says what 1227 means: catches Aurora sent a SET GLOBAL it always refuses")
    func setGlobal() async throws {
        let cluster = MySQLVariables.setGlobal("binlog_format", to: "ROW", server: MySQLServerAdminTest.aurora3)
        #expect(cluster.statements == ["SET GLOBAL binlog_format = 'ROW'"])
        #expect(cluster.refusal == "Amazon Aurora doesn’t let its master user change global settings with SET GLOBAL or SET PERSIST. Change binlog_format in the DB cluster parameter group in Amazon RDS; it applies to every instance in the cluster, and settings that aren’t dynamic take effect after a reboot.")
        let instance = MySQLVariables.setPersist("max_connections", to: "500", server: MySQLServerAdminTest.aurora84)
        #expect(instance.statements == ["SET PERSIST max_connections = 500"])
        #expect(instance.refusal?.contains("in the instance’s DB parameter group in Amazon RDS") == true)
        #expect(MySQLVariables.editRefusal(for: "innodb_read_only", server: MySQLServerAdminTest.aurora3) == "Amazon Aurora manages innodb_read_only itself; it can’t be changed.")
        #expect(MySQLVariables.editRefusal(for: "max_connections", server: MySQLServerAdminTest.mysql80) == nil)

        let session = MySQLServerAdminTestSession(server: MySQLServerAdminTest.aurora3) { _, _ in MySQLServerAdminTest.ok }
        await #expect(throws: DatabaseError.self) { try await cluster.apply(session: session) }
        #expect(session.sentSQL.isEmpty)

        let mysql = MySQLServerAdminTestSession { _, _ in MySQLServerAdminTest.setGlobalRefusal }
        do {
            try await MySQLVariables.setGlobal("max_connections", to: "500", server: MySQLServerAdminTest.mysql80).apply(session: mysql)
            Issue.record("The change should have failed.")
        } catch let error as MySQLServerAdminChangeError {
            #expect(error.errorDescription == "Changing global settings needs SYSTEM_VARIABLES_ADMIN (or SUPER), which this account doesn’t have. An administrator can grant it with GRANT SYSTEM_VARIABLES_ADMIN ON *.* TO `admin`@`%`, or change max_connections themselves.")
        }
    }

    @Test("Values for SET are numbers and DEFAULT as they are and anything else quoted, and odd names go in backticks: catches a quoted number MySQL refuses")
    func values() {
        let server = MySQLServerAdminTest.mysql80
        #expect(MySQLVariables.valueLiteral("500", server: server) == "500")
        #expect(MySQLVariables.valueLiteral("0.5", server: server) == "0.5")
        #expect(MySQLVariables.valueLiteral("18446744073709551615", server: server) == "18446744073709551615")
        #expect(MySQLVariables.valueLiteral("default", server: server) == "DEFAULT")
        #expect(MySQLVariables.valueLiteral("ON", server: server) == "ON" && MySQLVariables.valueLiteral("off", server: server) == "OFF")
        #expect(MySQLVariables.valueLiteral("TABLE", server: server) == "'TABLE'")
        #expect(MySQLVariables.setPersist("slow_query_log", to: "ON", server: server).statements == ["SET PERSIST slow_query_log = ON"])
        #expect(MySQLVariables.setPersist("log_output", to: "TABLE", server: server).statements == ["SET PERSIST log_output = 'TABLE'"])
        #expect(MySQLVariables.valueLiteral("STRICT_TRANS_TABLES,NO_ZERO_DATE", server: server) == "'STRICT_TRANS_TABLES,NO_ZERO_DATE'")
        #expect(MySQLVariables.valueLiteral("1e5", server: server) == "'1e5'")
        #expect(MySQLVariables.valueLiteral("it's", server: server) == "'it''s'")
        #expect(MySQLVariables.identifier("validate_password.length") == "validate_password.length")
        #expect(MySQLVariables.identifier("odd name") == "`odd name`")
    }

    @Test("SET PERSIST_ONLY and RESET PERSIST write their statements, with sentences for a read-only setting and the privileges they need (SET PERSIST_ONLY refuses with 3630): catches RESET PERSIST of every setting by mistake, or the server’s own words for 3630")
    func persistence() async throws {
        let refusing = MySQLServerAdminTestSession { _, _ in
            MySQLServerAdminTest.refused("Access denied; you need SYSTEM_VARIABLES_ADMIN and PERSIST_RO_VARIABLES_ADMIN privileges for this operation", number: 3630,
                                         sqlState: "42000")
        }
        do {
            try await MySQLVariables.setPersistOnly("innodb_log_buffer_size", to: "67108864", server: MySQLServerAdminTest.mysql84).apply(session: refusing)
            Issue.record("The change should have failed.")
        } catch let error as MySQLServerAdminChangeError {
            #expect(error.errorDescription
                == "Saving a setting for the next start needs SYSTEM_VARIABLES_ADMIN and PERSIST_RO_VARIABLES_ADMIN, which this account doesn’t have.")
            // SET GLOBAL may still work for it.
            #expect(error.isPrivilegeError && !error.isServerPrivilegeError)
        }
        let only = MySQLVariables.setPersistOnly("innodb_log_buffer_size", to: "67108864", server: MySQLServerAdminTest.mysql84)
        #expect(only.statements == ["SET PERSIST_ONLY innodb_log_buffer_size = 67108864"] && only.privilegeAdvice?.contains("PERSIST_RO_VARIABLES_ADMIN") == true)
        #expect(MySQLVariables.resetPersist("max_connections", server: MySQLServerAdminTest.mysql80).statements == ["RESET PERSIST IF EXISTS max_connections"])
        #expect(MySQLVariables.resetPersist(nil, server: MySQLServerAdminTest.mysql80).statements == ["RESET PERSIST"])
        #expect(MySQLVariables.resetPersist("max_connections", server: MySQLServerAdminTest.aurora3).refusal != nil)
        let global = MySQLVariables.setGlobal("innodb_buffer_pool_instances", to: "4", server: MySQLServerAdminTest.mysql80)
        #expect(global.errorAdvice[1238] == "innodb_buffer_pool_instances can’t change while the server runs. Save it with SET PERSIST_ONLY, then restart the server.")
        #expect(global.errorAdvice[1193] == "The server has no setting called innodb_buffer_pool_instances.")
    }
}
