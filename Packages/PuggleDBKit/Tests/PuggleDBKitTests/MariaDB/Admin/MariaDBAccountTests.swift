import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB’s accounts, roles and privileges, from rows and statements as MariaDB 10.11 and 12.3 write them.
@Suite("MariaDB accounts")
struct MariaDBAccountTests {
    typealias Test = MariaDBAdminTest

    @Test("A mysql.global_priv row reads into an account: limits with MAX_STATEMENT_TIME, lifetime, lock, TLS, default role, and an expired password at 0: catches MariaDB’s JSON read as MySQL’s columns")
    func accountFromRow() {
        let user = MariaDBAccounts.account(from: Test.row([
            "user": "jane", "host": "%", "plugin": "mysql_native_password", "first_plugin": nil, "has_password": "1", "locked": "true",
            "password_changed": "1796363254", "lifetime": "30", "max_questions": "5", "max_user_connections": "2", "max_statement_time": "3.500000",
            "ssl_type": "1", "is_role": nil, "default_role": "editors",
        ]), server: Test.maria1011)
        #expect(user.plugin == .native && user.hasPassword && user.isLocked && !user.isPasswordExpired && !user.isRole)
        #expect(user.passwordOptions.lifetime == .days(30) && user.tls == .ssl)
        #expect(user.limits == MySQLResourceLimits(queriesPerHour: 5, userConnections: 2, statementSeconds: 3.5))
        #expect(user.defaultRoles == [MySQLAccountName(user: "editors", host: "")])

        let role = MariaDBAccounts.account(from: Test.row(["user": "editors", "host": "", "is_role": "true", "lifetime": nil]), server: Test.maria1011)
        #expect(role.isRole && !role.hasPassword && !role.isLocked && !role.isPasswordExpired && role.passwordOptions.lifetime == .serverDefault)
        #expect(role.name.description(on: Test.maria1011) == "editors" && role.name.sqlName(on: Test.maria1011) == "`editors`")

        let system = MariaDBAccounts.account(from: Test.row(["user": "mariadb.sys", "host": "localhost", "plugin": "mysql_native_password", "locked": "true",
                                                              "password_changed": "0", "lifetime": "-1"]), server: Test.maria1011)
        #expect(system.isPasswordExpired && system.reservation == .mariaDB && system.passwordOptions.lifetime == .serverDefault)
        let never = MariaDBAccounts.account(from: Test.row(["user": "a", "host": "%", "lifetime": "0"]), server: Test.maria1011)
        #expect(never.passwordOptions.lifetime == .never)
        let either = MariaDBAccounts.account(from: Test.row(["user": "b", "host": "localhost", "plugin": "mysql_native_password", "first_plugin": "ed25519",
                                                              "has_password": "1"]), server: Test.maria1011)
        #expect(either.plugin == .ed25519 && either.hasPassword)
    }

    @Test("Role grants come from mysql.roles_mapping: roles to users and to roles, members, the admin option: catches roles read with MySQL’s hosts")
    func roleEdges() {
        let accounts = [
            MariaDBAccounts.account(from: Test.row(["user": "jane", "host": "%"]), server: Test.maria1011),
            MariaDBAccounts.account(from: Test.row(["user": "editors", "host": "", "is_role": "true"]), server: Test.maria1011),
            MariaDBAccounts.account(from: Test.row(["user": "readers", "host": "", "is_role": "true"]), server: Test.maria1011),
        ]
        let edges = [
            Test.row(["User": "jane", "Host": "%", "Role": "editors", "Admin_option": "Y"]),
            Test.row(["User": "editors", "Host": "", "Role": "readers", "Admin_option": "N"]),
        ]
        let assembled = MariaDBAccounts.assemble(accounts, edges: edges)
        let jane = assembled.first { $0.name.user == "jane" }
        let editors = assembled.first { $0.name.user == "editors" }
        let readers = assembled.first { $0.name.user == "readers" }
        #expect(jane?.roles == [MySQLRoleGrant(role: MySQLAccountName(user: "editors", host: ""), withAdminOption: true)])
        #expect(editors?.roles == [MySQLRoleGrant(role: MySQLAccountName(user: "readers", host: ""))])
        #expect(editors?.members == [MySQLAccountName(user: "jane", host: "%")] && readers?.members == [MySQLAccountName(user: "editors", host: "")])
    }

    @Test("Settings: max_password_errors at its default means no limit, ed25519 and parsec offered only when active, simple_password_check’s length: catches MySQL’s variables asked of MariaDB")
    func settings() {
        let plugins = [Test.row(["name": "mysql_native_password", "type": "AUTHENTICATION"]), Test.row(["name": "ed25519", "type": "AUTHENTICATION"]),
                       Test.row(["name": "simple_password_check", "type": "PASSWORD VALIDATION"])]
        let settings = MariaDBAccounts.settings(from: Test.row(["lifetime": "0", "max_password_errors": "4294967295"]), plugins: plugins,
                                                minimumLength: [Test.row(["Variable_name": "simple_password_check_minimal_length", "Value": "10"])])
        #expect(settings.maxPasswordErrors == nil && settings.defaultPlugin == .native && settings.validatesPasswords && settings.minimumPasswordLength == 10)
        #expect(MySQLAccounts.authenticationChoices(server: Test.maria1011, settings: settings) == [.native, .ed25519])
        #expect(MySQLAccounts.authenticationChoices(server: Test.rds) == [.native, .awsIAM])
        #expect(MySQLAccounts.hasNativePassword(server: Test.maria123))
        let limited = MariaDBAccounts.settings(from: Test.row(["lifetime": "90", "max_password_errors": "5"]), plugins: nil)
        #expect(limited.maxPasswordErrors == 5 && limited.defaultPasswordLifetime == 90 && limited.activePlugins == nil && !limited.validatesPasswords)
    }

    @Test("CREATE USER writes MariaDB’s clauses in its order and each role in a GRANT of its own; CREATE ROLE names the role alone: catches MySQL’s IDENTIFIED WITH and role lists")
    func create() {
        var draft = MySQLAccountDraft(name: MySQLAccountName(user: "jane", host: "%"), authentication: .password(.ed25519), password: "Pw'1")
        draft.tls = .ssl
        draft.limits = MySQLResourceLimits(queriesPerHour: 5, statementSeconds: 3.5)
        draft.isLocked = true
        draft.passwordOptions.lifetime = .days(30)
        draft.roles = [MySQLRoleGrant(role: MySQLAccountName(user: "readers", host: "")), MySQLRoleGrant(role: MySQLAccountName(user: "editors", host: ""), withAdminOption: true)]
        draft.defaultRoles = [MySQLAccountName(user: "readers", host: "")]
        let change = MySQLAccounts.create(draft, server: Test.maria1011)
        #expect(change.statements == [
            "CREATE USER `jane`@`%` IDENTIFIED VIA ed25519 USING PASSWORD('Pw''1') REQUIRE SSL WITH MAX_QUERIES_PER_HOUR 5 MAX_STATEMENT_TIME 3.5 ACCOUNT LOCK PASSWORD EXPIRE INTERVAL 30 DAY",
            "GRANT `editors` TO `jane`@`%` WITH ADMIN OPTION",
            "GRANT `readers` TO `jane`@`%`",
            "SET DEFAULT ROLE `readers` FOR `jane`@`%`",
        ])
        #expect(change.secrets == ["'Pw''1'"] && change.refusal == nil)
        let role = MySQLAccounts.create(MySQLAccountDraft(kind: .role, name: MySQLAccountName(user: "auditors"), authentication: .none), server: Test.maria123)
        #expect(role.statements == ["CREATE ROLE `auditors`"] && !role.notes.isEmpty)
    }

    @Test("ALTER USER changes only what changed, a new password names its plug-in, roles lose the admin option on their own, a role can’t be renamed: catches MySQL’s REPLACE, RETAIN and role revokes")
    func alter() {
        let account = MySQLAccount(name: MySQLAccountName(user: "jane", host: "%"), plugin: .native,
                                   roles: [MySQLRoleGrant(role: MySQLAccountName(user: "editors", host: ""), withAdminOption: true),
                                           MySQLRoleGrant(role: MySQLAccountName(user: "readers", host: ""))],
                                   defaultRoles: [MySQLAccountName(user: "readers", host: "")])
        var draft = MySQLAccountDraft(account)
        draft.password = "secret"
        draft.limits.statementSeconds = 10
        draft.passwordOptions.lifetime = .never
        draft.roles = [MySQLRoleGrant(role: MySQLAccountName(user: "editors", host: ""))]
        draft.defaultRoles = []
        let change = MySQLAccounts.alter(account, to: draft, server: Test.maria1011)
        #expect(change.statements == [
            "ALTER USER `jane`@`%` IDENTIFIED VIA mysql_native_password USING PASSWORD('secret') WITH MAX_STATEMENT_TIME 10 PASSWORD EXPIRE NEVER",
            "REVOKE `readers` FROM `jane`@`%`",
            "REVOKE ADMIN OPTION FOR `editors` FROM `jane`@`%`",
            "SET DEFAULT ROLE NONE FOR `jane`@`%`",
        ])
        let role = MySQLAccount(name: MySQLAccountName(user: "editors", host: ""), isRole: true, plugin: .other(""), hasPassword: false)
        var renamed = MySQLAccountDraft(role)
        renamed.name.user = "writers"
        #expect(MySQLAccounts.alter(role, to: renamed, server: Test.maria1011).refusal == MariaDBAccounts.renameRoleRefusal)
        #expect(MySQLAccounts.problems(renamed, existing: role, server: Test.maria1011).contains(MariaDBAccounts.renameRoleRefusal))
        #expect(MySQLAccounts.drop(role, server: Test.maria1011).statements == ["DROP ROLE `editors`"])
        #expect(MySQLAccounts.drop(account, server: Test.maria1011).statements == ["DROP USER `jane`@`%`"])
    }

    @Test("Problems name what MariaDB has no per-account rule for, a second default role, MariaDB’s own role words and its account: catches MySQL’s version sentences on MariaDB")
    func problems() {
        var draft = MySQLAccountDraft(name: MySQLAccountName(user: "jane", host: "%"), authentication: .password(.native), password: "x")
        draft.passwordOptions.history = 3
        draft.passwordOptions.failedLoginAttempts = 3
        draft.comment = "hi"
        draft.retainsCurrentPassword = true
        draft.roles = [MySQLRoleGrant(role: MySQLAccountName(user: "a", host: "")), MySQLRoleGrant(role: MySQLAccountName(user: "b", host: ""))]
        draft.defaultRoles = [MySQLAccountName(user: "a", host: ""), MySQLAccountName(user: "b", host: "")]
        let problems = MySQLAccounts.problems(draft, server: Test.maria1011)
        #expect(problems.count == 5)
        #expect(problems.allSatisfy { !$0.contains("MySQL 8") })
        #expect(MySQLAccounts.problems(MySQLAccountDraft(kind: .role, name: MySQLAccountName(user: "PUBLIC"), authentication: .none), server: Test.maria1011).count == 1)
        let system = MySQLAccountDraft(name: MySQLAccountName(user: "mariadb.sys", host: "localhost"), authentication: .password(.native), password: "x")
        #expect(MySQLAccounts.problems(system, server: Test.maria1011) == [MySQLAccountReservation.mariaDB.explanation(for: system.name)])
        let parsec = MySQLAccountDraft(name: MySQLAccountName(user: "p", host: "%"), authentication: .password(.parsec), password: "x")
        #expect(MySQLAccounts.problems(parsec, server: Test.maria1011, settings: MySQLAccountSettings(activePlugins: ["mysql_native_password"])).count == 1)
        #expect(MySQLAccounts.problems(parsec, server: Test.maria123, settings: MySQLAccountSettings(activePlugins: ["parsec"])).isEmpty)
    }

    @Test("SHOW GRANTS’ lines read into grants: ALL PRIVILEGES as MariaDB’s list, roles by their name alone, the grant option after IDENTIFIED and limits, SET DEFAULT ROLE skipped: catches MySQL’s reading of MariaDB’s lines")
    func parseShowGrants() {
        let parsed = MySQLAccounts.parseGrants([
            "GRANT ALL PRIVILEGES ON *.* TO `admin`@`%` IDENTIFIED BY PASSWORD '*F1CC513D6DD26BBB87B98AC33F1801E3DE3F06FF' WITH GRANT OPTION",
            "GRANT `puggledb_t_rr` TO `puggledb_t_ru`@`%` WITH ADMIN OPTION",
            "GRANT RELOAD, CONNECTION ADMIN, SLAVE MONITOR ON *.* TO `puggledb_t_ru`@`%` IDENTIFIED BY PASSWORD '*572E' REQUIRE SSL WITH GRANT OPTION MAX_QUERIES_PER_HOUR 5",
            "GRANT INSERT, DELETE HISTORY ON `shop`.`o` TO `puggledb_t_ru`@`%` WITH GRANT OPTION",
            "GRANT SELECT (`name`), UPDATE (`name`) ON `shop`.`c` TO `puggledb_t_ru`@`%`",
            "GRANT PROCESS, BINLOG MONITOR ON *.* TO `puggledb_t_rr`",
            "SET DEFAULT ROLE `puggledb_t_rr` FOR `puggledb_t_ru`@`%`",
        ], server: Test.maria1011)
        #expect(parsed.unread.isEmpty)
        let admin = parsed.grants.first { $0.grantee.user == "admin" }
        #expect(admin?.privileges == MariaDBPrivileges.global(Test.maria1011) && admin?.withGrantOption == true && admin?.privileges.count == 38)
        let role = MySQLAccountName(user: "puggledb_t_rr", host: "")
        let user = MySQLAccountName(user: "puggledb_t_ru", host: "%")
        #expect(parsed.roles.map(\.grant) == [MySQLRoleGrant(role: role, withAdminOption: true)] && parsed.roles.first?.grantee == user)
        #expect(parsed.grants.contains(MySQLGrant(grantee: user, level: .global, privileges: ["RELOAD", "CONNECTION ADMIN", "SLAVE MONITOR"], withGrantOption: true)))
        #expect(parsed.grants.contains(MySQLGrant(grantee: user, level: .table(database: "shop", table: "o"), privileges: ["INSERT", "DELETE HISTORY"], withGrantOption: true)))
        #expect(parsed.grants.contains(MySQLGrant(grantee: role, level: .global, privileges: ["PROCESS", "BINLOG MONITOR"])))
        #expect(parsed.grants.contains(MySQLGrant(grantee: user, level: .column(database: "shop", table: "c", column: "name"), privileges: ["SELECT", "UPDATE"])))
        let routine = MySQLAccounts.parseGrants(["GRANT ALL PRIVILEGES ON PROCEDURE `shop`.`p` TO `a`@`%`"], server: Test.maria123)
        #expect(routine.grants.first?.privileges == ["EXECUTE", "ALTER ROUTINE", "SHOW CREATE ROUTINE"])
    }

    @Test("A SHOW GRANTS line shown loses what it says of the password and keeps the rest: catches password hashes shown")
    func withoutPassword() {
        #expect(MariaDBAccounts.withoutPassword("GRANT USAGE ON *.* TO `a`@`%` IDENTIFIED BY PASSWORD '*572E' REQUIRE SSL WITH GRANT OPTION")
            == "GRANT USAGE ON *.* TO `a`@`%` REQUIRE SSL WITH GRANT OPTION")
        #expect(MariaDBAccounts.withoutPassword("GRANT USAGE ON *.* TO `b`@`localhost` IDENTIFIED VIA ed25519 USING 'zpw' OR mysql_native_password USING '*9CD'")
            == "GRANT USAGE ON *.* TO `b`@`localhost`")
        #expect(MariaDBAccounts.withoutPassword("GRANT SELECT ON `x identified by`.* TO `c`@`%`") == "GRANT SELECT ON `x identified by`.* TO `c`@`%`")
    }

    @Test("Privileges read from mysql.global_priv’s bits, mysql.db’s MariaDB columns and tables_priv’s words: catches MySQL’s mysql.user columns and global_grants asked of MariaDB")
    func readPrivileges() {
        let global = MariaDBAccounts.grants(from: [Test.row(["User": "u", "Host": "%", "access": "279172874304"]),
                                                   Test.row(["User": "root", "Host": "localhost", "access": "18446744073709551615"]),
                                                   Test.row(["User": "none", "Host": "%", "access": "0"])],
                                            source: .user, server: Test.maria1011)
        #expect(global.count == 2 && global[0].privileges == ["RELOAD", "CONNECTION ADMIN", "SLAVE MONITOR"] && !global[0].withGrantOption)
        #expect(global[1].privileges.count == 38 && global[1].withGrantOption)
        #expect(MariaDBPrivileges.privileges(fromAccess: 1 << 39, server: Test.maria123).privileges == ["SHOW CREATE ROUTINE"])
        let database = MariaDBAccounts.grants(from: [Test.row(["User": "u", "Host": "%", "Db": "shop", "Select_priv": "Y", "Delete_history_priv": "Y", "Grant_priv": "N"])],
                                              source: .database, server: Test.maria1011)
        #expect(database == [MySQLGrant(grantee: MySQLAccountName(user: "u", host: "%"), level: .database("shop"), privileges: ["SELECT", "DELETE HISTORY"])])
        let table = MariaDBAccounts.grants(from: [Test.row(["User": "r", "Host": "", "Db": "shop", "Table_name": "o", "Grantor": "admin@%",
                                                             "Table_priv": "Insert,Grant,Delete versioning rows"])], source: .table, server: Test.maria1011)
        #expect(table.first?.privileges == ["INSERT", "DELETE HISTORY"] && table.first?.withGrantOption == true && table.first?.grantee.host == "")
        let queries = MariaDBAccounts.grantQueries(.account(MySQLAccountName(user: "r", host: "")), server: Test.maria123).map(\.sql)
        #expect(queries.first == "SELECT User, Host, JSON_VALUE(Priv, '$.access') AS access FROM mysql.global_priv WHERE User = 'r' AND Host = '' ORDER BY User, Host")
        #expect(queries.contains { $0.contains("Show_create_routine_priv") } && !queries.contains { $0.contains("global_grants") })
        #expect(!MariaDBAccounts.grantQueries(.all, server: Test.maria1011).map(\.sql).contains { $0.contains("Show_create_routine_priv") })
    }

    @Test("GRANT and REVOKE for a role name it alone, keep MariaDB’s privileges together, and give a level only the option with USAGE: catches MySQL’s dynamic privileges and GRANT GRANT OPTION")
    func grantChanges() {
        let role = MySQLAccountName(user: "editors", host: "")
        let old = [MySQLGrant(grantee: role, level: .global, privileges: ["PROCESS", "BINLOG MONITOR"])]
        let new = [MySQLGrant(grantee: role, level: .global, privileges: ["PROCESS", "CONNECTION ADMIN"]),
                   MySQLGrant(grantee: role, level: .database("shop"), privileges: [], withGrantOption: true),
                   MySQLGrant(grantee: role, level: .table(database: "shop", table: "o"), privileges: ["DELETE HISTORY"])]
        let change = MySQLAccounts.grantChanges(for: role, from: old, to: new, server: Test.maria1011)
        #expect(change.statements == [
            "REVOKE BINLOG MONITOR ON *.* FROM `editors`",
            "GRANT CONNECTION ADMIN ON *.* TO `editors`",
            "GRANT DELETE HISTORY ON `shop`.`o` TO `editors`",
            "GRANT USAGE ON `shop`.* TO `editors` WITH GRANT OPTION",
        ])
        let misplaced = [MySQLGrant(grantee: role, level: .database("shop"), privileges: ["PROCESS", "CREATE ROLE"])]
        #expect(MySQLAccounts.grantProblems(for: role, from: [], to: misplaced, server: Test.maria1011).count == 1)
        #expect(MySQLAccounts.grantProblems(for: role, from: [], to: [MySQLGrant(grantee: role, level: .global, privileges: ["SUPER"])], server: Test.rds).count == 1)
    }

    @Test("MariaDB’s privilege lists by level and version, and MySQL’s unchanged: catches CREATE ROLE offered on MariaDB or SHOW CREATE ROUTINE before 11.3")
    func privilegeLists() {
        #expect(!MySQLPrivileges.privileges(for: .global, server: Test.maria1011).contains("CREATE ROLE"))
        #expect(!MySQLPrivileges.privileges(for: .routine, server: Test.maria1011).contains("SHOW CREATE ROUTINE"))
        #expect(MySQLPrivileges.privileges(for: .database, server: Test.maria123).last == "SHOW CREATE ROUTINE")
        #expect(MySQLPrivileges.applies("delete history", to: .table, server: Test.maria1011) && !MySQLPrivileges.applies("DELETE HISTORY", to: .column, server: Test.maria1011))
        #expect(MySQLPrivileges.applies("REPLICATION CLIENT", to: .global, server: Test.maria1011))
        #expect(MySQLPrivileges.summary(of: "SLAVE MONITOR", server: Test.maria1011) != nil)
        #expect(MySQLPrivileges.privileges(for: .global, server: MySQLServerAdminTest.mysql80, dynamic: []) == MySQLPrivileges.staticPrivileges)
        #expect(MySQLPrivileges.reservation(of: MySQLAccountName(user: "rdsadmin", host: "localhost"), server: Test.rds) == .amazonRDS)
        #expect(MySQLPrivileges.reservation(of: MySQLAccountName(user: "rdsadmin", host: "localhost"), server: Test.maria1011) == nil)
    }

    @Test("After a drop made elsewhere, what’s left of a user whose name isn’t ASCII is removed with a note that says MariaDB, and a role’s isn’t touched; MySQL’s note stays: catches MySQL in a MariaDB note")
    func dropCleanup() throws {
        let user = MySQLAccountName(user: "adé", host: "%")
        let cleanup = try #require(MySQLAccounts.routinePrivilegesCleanup(afterDropping: user, isRole: false, accounts: [], server: Test.maria1011))
        #expect(cleanup.statement.hasPrefix("DROP USER IF EXISTS ") && cleanup.note.hasPrefix("MariaDB keeps adé@%’s privileges on routines"), "\(cleanup)")
        #expect(MySQLAccounts.routinePrivilegesCleanup(afterDropping: MySQLAccountName(user: "rôle", host: ""), isRole: true, accounts: [], server: Test.maria123) == nil)
        #expect(MySQLAccounts.routinePrivilegesCleanup(afterDropping: user, isRole: false, accounts: [])?.note.hasPrefix("MySQL keeps adé@%’s") == true)
        #expect(MySQLAccounts.routinePrivilegesCleanup(afterDropping: user, isRole: false, accounts: [], server: MySQLServerAdminTest.mysql80)?.note.hasPrefix("MySQL keeps") == true)
    }
}
