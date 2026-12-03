import Foundation
import Testing
@testable import PuggleDBKit

/// Privileges: the catalog by level, reading the privilege tables into grants, SHOW GRANTS’ statements read into the
/// same grants, and the GRANT and REVOKE statements between two sets.
@Suite("MySQL privileges", .timeLimit(.minutes(1)))
struct MySQLPrivilegeTests {
    static let app = MySQLAccountName(user: "app")

    // MARK: The catalog

    @Test("Each level offers only the privileges MySQL lets it have, and dynamic ones only the server: catches PROCESS offered on a database")
    func catalog() {
        #expect(MySQLPrivileges.applies("PROCESS", to: .global) && !MySQLPrivileges.applies("PROCESS", to: .database))
        #expect(MySQLPrivileges.applies("EXECUTE", to: .routine) && !MySQLPrivileges.applies("EXECUTE", to: .table))
        #expect(MySQLPrivileges.applies("select", to: .column) && !MySQLPrivileges.applies("DELETE", to: .column))
        #expect(MySQLPrivileges.applies("BACKUP_ADMIN", to: .global) && !MySQLPrivileges.applies("BACKUP_ADMIN", to: .database))
        #expect(MySQLPrivileges.isDynamic("CONNECTION_ADMIN") && !MySQLPrivileges.isDynamic("ALTER ROUTINE") && !MySQLPrivileges.isDynamic("USAGE"))
        #expect(MySQLPrivileges.privileges(for: .global, dynamic: ["ROLE_ADMIN", "BACKUP_ADMIN"]).suffix(2) == ["BACKUP_ADMIN", "ROLE_ADMIN"])
        #expect(MySQLPrivileges.ordered(["UPDATE", "XA_RECOVER_ADMIN", "select", "BACKUP_ADMIN"]) == ["SELECT", "UPDATE", "BACKUP_ADMIN", "XA_RECOVER_ADMIN"])
        #expect(MySQLPrivileges.summary(of: "Process") == "See every session’s statements and InnoDB’s status.")
        #expect(MySQLPrivileges.auroraMasterPrivileges(majorLine: 3).contains("SET_USER_ID"))
        #expect(!MySQLPrivileges.auroraMasterPrivileges(majorLine: 8).contains("SET_USER_ID"))
        #expect(MySQLPrivileges.auroraMasterPrivileges(majorLine: 8).contains("SET_ANY_DEFINER"))
        #expect(!MySQLPrivileges.auroraMasterPrivileges(majorLine: 3).contains("SUPER"))
    }

    @Test("A database level written exactly escapes wildcards unless partial_revokes is on, and shows the plain name: catches GRANT ON my_db.* also granting myXdb")
    func databaseLevels() {
        let exact = MySQLPrivilegeLevel.database(exactly: "my_db%", partialRevokes: false)
        #expect(exact == .database("my\\_db\\%") && !exact.isPattern && exact.displayName == "my_db%" && exact.database == "my_db%")
        #expect(exact.onTarget == "`my\\_db\\%`.*")
        #expect(MySQLPrivilegeLevel.database(exactly: "my_db", partialRevokes: true) == .database("my_db"))
        #expect(MySQLPrivilegeLevel.database("shop%").isPattern)
        #expect(MySQLPrivilegeLevel.procedure(database: "shop", name: "p").onTarget == "PROCEDURE `shop`.`p`")
        #expect(MySQLPrivilegeLevel.column(database: "shop", table: "t", column: "c").displayName == "shop.t (c)")
    }

    // MARK: Reading the tables

    @Test("The privilege tables read into grants: Y columns, dynamic privileges split by grant option, SET columns with Grant as the option: catches a table’s grant option lost")
    func readingTables() async throws {
        let userColumns = ["User", "Host"] + MySQLPrivileges.privilegeColumns.map(\.column) + ["Grant_priv"]
        func userRow(_ user: String, yes: Set<String>, grant: Bool) -> RelationalRow {
            [user, "%"] + MySQLPrivileges.privilegeColumns.map { yes.contains($0.column) ? "Y" : "N" } + [grant ? "Y" : "N"]
        }
        let databaseColumns = ["User", "Host", "Db"] + MySQLAccountStatements.databaseColumns.map(\.column) + ["Grant_priv"]
        let databaseRow: RelationalRow = ["app", "%", "shop\\_1"] + MySQLAccountStatements.databaseColumns.map { $0.column == "Select_priv" || $0.column == "Event_priv" ? "Y" : "N" } + ["Y"]
        let session = MySQLServerAdminTestSession(replies: [
            ("FROM mysql.user", MySQLServerAdminTest.rows(userColumns, [userRow("app", yes: ["Process_priv", "Show_db_priv"], grant: false),
                                                                    userRow("nobody", yes: [], grant: false), userRow("granter", yes: [], grant: true)])),
            ("FROM mysql.global_grants", MySQLServerAdminTest.rows(["USER", "HOST", "PRIV", "WITH_GRANT_OPTION"],
                                                            [["app", "%", "ROLE_ADMIN", "Y"], ["app", "%", "BACKUP_ADMIN", "N"], ["app", "%", "XA_RECOVER_ADMIN", "N"]])),
            ("FROM mysql.db", MySQLServerAdminTest.rows(databaseColumns, [databaseRow])),
            ("FROM mysql.tables_priv", MySQLServerAdminTest.rows(["User", "Host", "Db", "Table_name", "Grantor", "Table_priv"],
                                                          [["app", "%", "shop", "orders", "admin@%", "Select,Show view,Grant"], ["app", "%", "shop", "items", "admin@%", "Grant"]])),
            ("FROM mysql.columns_priv", MySQLServerAdminTest.rows(["User", "Host", "Db", "Table_name", "Column_name", "Column_priv"],
                                                           [["app", "%", "shop", "items", "price", "Select,Update"]])),
            ("FROM mysql.procs_priv", MySQLServerAdminTest.rows(["User", "Host", "Db", "Routine_name", "Routine_type", "Grantor", "Proc_priv"],
                                                         [["app", "%", "shop", "total", "FUNCTION", "admin@%", "Execute,Alter Routine"]])),
        ])
        let grants = try await MySQLAccounts.allGrants(session: session)
        #expect(grants.contains(MySQLGrant(grantee: Self.app, level: .global, privileges: ["PROCESS", "SHOW DATABASES"])))
        #expect(grants.contains(MySQLGrant(grantee: MySQLAccountName(user: "granter"), level: .global, privileges: [], withGrantOption: true)))
        #expect(!grants.contains { $0.grantee.user == "nobody" })
        #expect(grants.contains(MySQLGrant(grantee: Self.app, level: .global, privileges: ["ROLE_ADMIN"], withGrantOption: true)))
        #expect(grants.contains(MySQLGrant(grantee: Self.app, level: .global, privileges: ["BACKUP_ADMIN", "XA_RECOVER_ADMIN"])))
        #expect(grants.contains(MySQLGrant(grantee: Self.app, level: .database("shop\\_1"), privileges: ["SELECT", "EVENT"], withGrantOption: true)))
        #expect(grants.contains(MySQLGrant(grantee: Self.app, level: .table(database: "shop", table: "orders"), privileges: ["SELECT", "SHOW VIEW"],
                                           withGrantOption: true, grantor: "admin@%")))
        #expect(grants.contains(MySQLGrant(grantee: Self.app, level: .table(database: "shop", table: "items"), privileges: [], withGrantOption: true,
                                           grantor: "admin@%")))
        #expect(grants.contains(MySQLGrant(grantee: Self.app, level: .column(database: "shop", table: "items", column: "price"), privileges: ["SELECT", "UPDATE"])))
        #expect(grants.contains(MySQLGrant(grantee: Self.app, level: .function(database: "shop", name: "total"), privileges: ["EXECUTE", "ALTER ROUTINE"],
                                           grantor: "admin@%")))
        #expect(session.sentSQL.count == 6 && !session.sentSQL.contains { $0.contains("authentication_string") })
    }

    @Test("Reading one account’s or one level’s grants asks only for them: catches every account’s privileges read to show one table’s")
    func filteredReads() {
        let account = MySQLAccountStatements.grantQueries(.account(Self.app), server: MySQLServerAdminTest.mysql80)
        #expect(account.count == 6 && account.allSatisfy { $0.sql.contains("= 'app'") && $0.sql.contains("= '%'") })
        let table = MySQLAccountStatements.grantQueries(.level(.table(database: "shop", table: "o'k")), server: MySQLServerAdminTest.mysql80)
        #expect(table.map(\.source) == [.table, .column])
        #expect(table[0].sql.contains("Db = 'shop' AND Table_name = 'o''k'"))
        let database = MySQLAccountStatements.grantQueries(.level(.database("shop")), server: MySQLServerAdminTest.mysql80)
        #expect(database.map(\.source) == [.database] && database[0].sql.contains("Db = 'shop'"))
        let routine = MySQLAccountStatements.grantQueries(.level(.procedure(database: "shop", name: "p")), server: MySQLServerAdminTest.mysql80)
        #expect(routine.map(\.source) == [.routine] && routine[0].sql.contains("Routine_type = 'PROCEDURE'"))
        #expect(MySQLAccountStatements.grantQueries(.level(.global), server: MySQLServerAdminTest.mysql80).map(\.source) == [.user, .globalGrants])
    }

    @Test("A routine’s privileges are asked for and read by the names MySQL means, which it writes in procs_priv as if they were latin1: catches a grant on café shown on cafÃ©, or never found, and lost when the routine is edited")
    func routineNamesOutsideASCII() async throws {
        func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }
        #expect(scalars(MySQLAccountStatements.routineTableName("café")) == scalars("caf\u{C3}\u{A9}"))
        #expect(scalars(MySQLAccountStatements.routineTableName("p\u{301}")) == scalars("p\u{CC}\u{81}"))
        for name in ["plain_1", "café", "prix_été", "日本語", "p\u{301}`\u{301}", "x€‚ƒ„…†‡", "😀", ""] {
            let written = MySQLAccountStatements.routineTableName(name)
            #expect(scalars(MySQLAccountStatements.name(fromRoutineTable: written)) == scalars(name), "\(name)")
        }
        // Names that aren’t written that way stay as they are.
        for name in ["café", "日本語", "naïve"] { #expect(scalars(MySQLAccountStatements.name(fromRoutineTable: name)) == scalars(name), "\(name)") }

        let server = MySQLServerAdminTest.mysql80
        let routine = MySQLAccountStatements.grantQueries(.level(.procedure(database: "café", name: "prix_été")), server: server)
        #expect(routine.count == 1 && routine[0].sql.contains("Db IN ('café', 'cafÃ©') AND Routine_name IN ('prix_été', 'prix_Ã©tÃ©') AND Routine_type = 'PROCEDURE'"),
                "\(routine)")
        let account = MySQLAccountName(user: "zoé")
        let ofAccount = MySQLAccountStatements.grantQueries(.account(account), server: server)
        #expect(ofAccount.last?.sql.contains("User IN ('zoé', 'zoÃ©') AND Host = '%'") == true && ofAccount.dropLast().allSatisfy { $0.sql.contains("= 'zoé'") })

        let session = MySQLServerAdminTestSession(replies: [
            ("FROM mysql.procs_priv", MySQLServerAdminTest.rows(["User", "Host", "Db", "Routine_name", "Routine_type", "Grantor", "Proc_priv"],
                                                                [["zoÃ©", "%", "cafÃ©", "prix_Ã©tÃ©", "PROCEDURE", "rÃ©my@%", "Execute,Grant"]])),
        ])
        let level = MySQLPrivilegeLevel.procedure(database: "café", name: "prix_été")
        let read = try await MySQLAccounts.grants(on: level, session: session)
        #expect(read == [MySQLGrant(grantee: account, level: level, privileges: ["EXECUTE"], withGrantOption: true, grantor: "rémy@%")], "\(read)")

        // Names too long for their columns once they’re written that way are cut there, and known by what was asked for.
        let long = MySQLPrivilegeLevel.function(database: "été", name: String(repeating: "é", count: 40))
        let cut = String(repeating: "Ã©", count: 32)
        #expect(MySQLAccountStatements.grantQueries(.level(long), server: server)[0].sql.contains("Routine_name IN ('\(String(repeating: "é", count: 40))', '\(cut)')"))
        let longUser = MySQLAccountName(user: String(repeating: "é", count: 20)), cutUser = String(repeating: "Ã©", count: 16)
        #expect(MySQLAccountStatements.grantQueries(.account(longUser), server: server).last?.sql.contains("User IN ('\(longUser.user)', '\(cutUser)')") == true)
        let cutRows = MySQLServerAdminTestSession(replies: [
            ("FROM mysql.procs_priv", MySQLServerAdminTest.rows(["User", "Host", "Db", "Routine_name", "Routine_type", "Grantor", "Proc_priv"],
                                                                [["app", "%", "Ã©tÃ©", cut, "FUNCTION", "", "Execute"]])),
        ])
        #expect(try await MySQLAccounts.grants(on: long, session: cutRows) == [MySQLGrant(grantee: Self.app, level: long, privileges: ["EXECUTE"])])

        // Granting one says that MySQL forgets it; taking it away, or granting one with plain names, doesn’t.
        func warnings(_ grants: [MySQLGrant], from old: [MySQLGrant] = [], for grantee: MySQLAccountName) -> [String] {
            MySQLAccounts.grantChanges(for: grantee, from: old, to: grants, server: server).warnings.filter { $0.contains("outside ASCII") }
        }
        let plain = MySQLPrivilegeLevel.procedure(database: "shop", name: "p")
        #expect(warnings(read, for: account).count == 1)
        #expect(warnings([MySQLGrant(grantee: Self.app, level: level, privileges: ["EXECUTE"])], for: Self.app).count == 1)
        #expect(warnings([MySQLGrant(grantee: account, level: plain, privileges: ["EXECUTE"])], for: account).count == 1)
        #expect(warnings([MySQLGrant(grantee: Self.app, level: plain, privileges: ["EXECUTE"])], for: Self.app).isEmpty)
        #expect(warnings([MySQLGrant(grantee: account, level: .table(database: "café", table: "t"), privileges: ["SELECT"])], for: account).isEmpty)
        #expect(warnings([], from: read, for: account).isEmpty && warnings(read, from: read, for: account).isEmpty)
    }

    // MARK: SHOW GRANTS

    @Test("SHOW GRANTS’ statements read into the same grants the tables give, with roles, PROXY and partial revokes: catches column privileges read as the table’s")
    func parsingShowGrants() {
        let parsed = MySQLAccounts.parseGrants([
            "GRANT PROCESS, SHOW DATABASES ON *.* TO `app`@`%`",
            "GRANT BACKUP_ADMIN,XA_RECOVER_ADMIN ON *.* TO `app`@`%`",
            "GRANT ROLE_ADMIN ON *.* TO `app`@`%` WITH GRANT OPTION",
            "GRANT ALL PRIVILEGES ON `shop\\_1`.* TO `app`@`%`",
            "GRANT SELECT (`price`, `qty`), UPDATE (`price`), INSERT ON `shop`.`items` TO `app`@`%` WITH GRANT OPTION",
            "GRANT EXECUTE, ALTER ROUTINE ON FUNCTION `shop`.`total` TO `app`@`%`",
            "GRANT `reader`@`%`,`ops`@`10.0.%` TO `app`@`%` WITH ADMIN OPTION",
            "GRANT PROXY ON ``@`` TO `app`@`%` WITH GRANT OPTION",
            "REVOKE SELECT, PROCESS ON `pugshop`.* FROM `app`@`%`",
            "REVOKE DELETE ON `Odd \"name\" ``x`.* FROM `app`@`%`",
            "REVOKE INSERT ON `mysql`.* FROM `app`@`%`",
            "REVOKE INSERT ON `mysql`.`user` FROM `app`@`%`",
            "GRANT USAGE ON *.* TO `app`@`%`",
            "SOMETHING ELSE",
        ])
        let app = Self.app
        #expect(parsed.grants.contains(MySQLGrant(grantee: app, level: .global, privileges: ["PROCESS", "SHOW DATABASES"])))
        #expect(parsed.grants.contains(MySQLGrant(grantee: app, level: .global, privileges: ["BACKUP_ADMIN", "XA_RECOVER_ADMIN"])))
        #expect(parsed.grants.contains(MySQLGrant(grantee: app, level: .global, privileges: ["ROLE_ADMIN"], withGrantOption: true)))
        #expect(parsed.grants.contains(MySQLGrant(grantee: app, level: .database("shop\\_1"), privileges: MySQLPrivileges.databasePrivileges)))
        #expect(parsed.grants.contains(MySQLGrant(grantee: app, level: .table(database: "shop", table: "items"), privileges: ["INSERT"], withGrantOption: true)))
        #expect(parsed.grants.contains(MySQLGrant(grantee: app, level: .column(database: "shop", table: "items", column: "price"), privileges: ["SELECT", "UPDATE"])))
        #expect(parsed.grants.contains(MySQLGrant(grantee: app, level: .column(database: "shop", table: "items", column: "qty"), privileges: ["SELECT"])))
        #expect(parsed.grants.contains(MySQLGrant(grantee: app, level: .function(database: "shop", name: "total"), privileges: ["EXECUTE", "ALTER ROUTINE"])))
        #expect(parsed.roles.map(\.grant) == [MySQLRoleGrant(role: MySQLAccountName(user: "reader"), withAdminOption: true),
                                              MySQLRoleGrant(role: MySQLAccountName(user: "ops", host: "10.0.%"), withAdminOption: true)])
        #expect(parsed.proxies == [MySQLProxyGrant(grantee: app, proxiedAccount: MySQLAccountName(user: "", host: ""), withGrantOption: true)])
        #expect(parsed.partialRevokes == [MySQLPartialRevoke(account: app, database: "mysql", privileges: ["INSERT"]),
                                          MySQLPartialRevoke(account: app, database: "Odd \"name\" `x", privileges: ["DELETE"]),
                                          MySQLPartialRevoke(account: app, database: "pugshop", privileges: ["SELECT", "PROCESS"])])
        #expect(parsed.unread == ["REVOKE INSERT ON `mysql`.`user` FROM `app`@`%`", "SOMETHING ELSE"])
        #expect(parsed.grants.count == 8)
    }

    // MARK: Writing grants

    @Test("GRANT and REVOKE take an account from one set to another, revoking first and leaving kept privileges alone: catches every privilege revoked and granted again")
    func grantChanges() {
        let old = [
            MySQLGrant(grantee: Self.app, level: .global, privileges: ["PROCESS"]),
            MySQLGrant(grantee: Self.app, level: .database("shop"), privileges: ["SELECT", "INSERT"], withGrantOption: true),
            MySQLGrant(grantee: Self.app, level: .column(database: "shop", table: "items", column: "price"), privileges: ["SELECT", "UPDATE"]),
            MySQLGrant(grantee: MySQLAccountName(user: "other"), level: .global, privileges: ["SUPER"]),
        ]
        let new = [
            MySQLGrant(grantee: Self.app, level: .global, privileges: ["PROCESS", "RELOAD"]),
            MySQLGrant(grantee: Self.app, level: .database("shop"), privileges: ["SELECT"]),
            MySQLGrant(grantee: Self.app, level: .column(database: "shop", table: "items", column: "price"), privileges: ["SELECT"]),
            MySQLGrant(grantee: Self.app, level: .column(database: "shop", table: "items", column: "qty"), privileges: ["SELECT", "INSERT"]),
            MySQLGrant(grantee: Self.app, level: .procedure(database: "shop", name: "p"), privileges: ["EXECUTE"], withGrantOption: true),
        ]
        let change = MySQLAccounts.grantChanges(for: Self.app, from: old, to: new, server: MySQLServerAdminTest.mysql80)
        #expect(change.statements == [
            "REVOKE INSERT ON `shop`.* FROM `app`@`%`",
            "REVOKE UPDATE (`price`) ON `shop`.`items` FROM `app`@`%`",
            "REVOKE GRANT OPTION ON `shop`.* FROM `app`@`%`",
            "GRANT RELOAD ON *.* TO `app`@`%`",
            "GRANT EXECUTE ON PROCEDURE `shop`.`p` TO `app`@`%` WITH GRANT OPTION",
            "GRANT SELECT (`qty`), INSERT (`qty`) ON `shop`.`items` TO `app`@`%`",
        ])
        #expect(MySQLAccounts.grantChanges(for: Self.app, from: old, to: old, server: MySQLServerAdminTest.mysql80).isEmpty)
    }

    @Test("A change warns of each partial revoke MySQL drops with it, and of no other: catches a database opened again by a grant nobody meant that way")
    func partialRevokeWarnings() {
        let server = MySQLServerAdminTest.mysql80
        let app = Self.app
        let revokes = [
            MySQLPartialRevoke(account: app, database: "mysql", privileges: ["INSERT", "UPDATE"]),
            MySQLPartialRevoke(account: app, database: "my_db", privileges: ["DELETE"]),
            MySQLPartialRevoke(account: app, database: "old_db", privileges: ["DELETE"]),
            MySQLPartialRevoke(account: MySQLAccountName(user: "other"), database: "shop", privileges: ["SELECT"]),
        ]
        let old = [
            MySQLGrant(grantee: app, level: .global, privileges: ["SELECT", "INSERT", "UPDATE", "DELETE"]),
            MySQLGrant(grantee: app, level: .global, privileges: ["BACKUP_ADMIN"]),
            MySQLGrant(grantee: app, level: .database("shop"), privileges: ["SELECT"]),
        ]
        func warnings(_ new: [MySQLGrant], server: MySQLServerInfo = server) -> [String] {
            MySQLAccounts.grantChanges(for: app, from: old, to: new, server: server, partialRevokes: revokes).warnings
        }
        func global(_ privileges: [String], option: Bool = false) -> MySQLGrant {
            MySQLGrant(grantee: app, level: .global, privileges: privileges, withGrantOption: option)
        }
        let all = global(["SELECT", "INSERT", "UPDATE", "DELETE"])

        // Taken away on the whole server: its partial revokes go too.
        #expect(warnings([global(["SELECT", "INSERT", "UPDATE"])] + old.dropFirst()) == [
            "Taking DELETE away on the whole server also drops its partial revokes in my_db and old_db: granting it on the whole server again would cover those databases too.",
        ])
        #expect(warnings([global(["SELECT", "DELETE"])] + old.dropFirst()) == [
            "Taking INSERT and UPDATE away on the whole server also drops their partial revoke in mysql: granting them on the whole server again would cover that database too.",
        ])
        #expect(warnings([global(["SELECT", "UPDATE"])] + old.dropFirst()).count == 2, "INSERT’s in mysql, DELETE’s in two databases")

        // Granted on the database: the partial revoke there ends.
        #expect(warnings(old + [MySQLGrant(grantee: app, level: .database("mysql"), privileges: ["INSERT", "SELECT"])]) == [
            "Granting INSERT on mysql ends its partial revoke there: INSERT on the whole server covers mysql again, and MySQL adds no grant on mysql itself.",
        ])
        #expect(warnings(old + [MySQLGrant(grantee: app, level: .database("mysql"), privileges: ["INSERT", "UPDATE"])]) == [
            "Granting INSERT and UPDATE on mysql ends their partial revoke there: INSERT and UPDATE on the whole server cover mysql again, and MySQL adds no grants on mysql itself.",
        ])
        // Both at once: the privilege is no longer on the whole server, so the grant on the database is its own.
        #expect(warnings([global(["SELECT", "UPDATE", "DELETE"])] + old.dropFirst() + [MySQLGrant(grantee: app, level: .database("mysql"), privileges: ["INSERT"])])
            == ["Taking INSERT away on the whole server also drops its partial revoke in mysql: granting it on the whole server again would cover that database too."])

        // What leaves them as they are: other privileges and databases, grant options, tables, columns and dynamic privileges.
        #expect(warnings(old).isEmpty)
        #expect(warnings([global(["SELECT", "INSERT", "UPDATE", "DELETE", "RELOAD"], option: true)] + old.dropFirst()).isEmpty)
        #expect(warnings([all]).isEmpty, "BACKUP_ADMIN and the grant on shop go; no partial revoke is of theirs")
        #expect(warnings(old + [MySQLGrant(grantee: app, level: .database("shop"), privileges: ["SELECT", "INSERT", "DELETE"], withGrantOption: true),
                                MySQLGrant(grantee: app, level: .database("mysql"), privileges: ["SELECT", "DELETE"]),
                                MySQLGrant(grantee: app, level: .database("MySQL"), privileges: ["INSERT"]),
                                MySQLGrant(grantee: app, level: .table(database: "mysql", table: "user"), privileges: ["INSERT"]),
                                MySQLGrant(grantee: app, level: .column(database: "mysql", table: "user", column: "Host"), privileges: ["UPDATE"]),
                                MySQLGrant(grantee: app, level: .procedure(database: "mysql", name: "p"), privileges: ["EXECUTE"])]).isEmpty)
        // A server that keeps names without their case (as on Windows and macOS) sees MySQL and mysql as one database.
        let folding = MySQLServerInfo(versionString: "8.0.42", lowerCaseTableNames: 1)
        #expect(warnings(old + [MySQLGrant(grantee: app, level: .database("MySQL"), privileges: ["INSERT"])], server: folding).count == 1)
        // Without the account’s partial revokes nothing is known of them, and the statements are the same either way.
        let change = MySQLAccounts.grantChanges(for: app, from: old, to: [global(["SELECT"])], server: server)
        #expect(change.warnings.isEmpty)
        #expect(change.statements == MySQLAccounts.grantChanges(for: app, from: old, to: [global(["SELECT"])], server: server, partialRevokes: revokes).statements)
    }

    @Test("A dynamic privilege losing its grant option is revoked and granted again, and gaining it is granted with it: catches the option left on")
    func dynamicGrantOptions() {
        let old = [MySQLGrant(grantee: Self.app, level: .global, privileges: ["BACKUP_ADMIN", "ROLE_ADMIN"], withGrantOption: true),
                   MySQLGrant(grantee: Self.app, level: .global, privileges: ["XA_RECOVER_ADMIN"])]
        let new = [MySQLGrant(grantee: Self.app, level: .global, privileges: ["BACKUP_ADMIN"]),
                   MySQLGrant(grantee: Self.app, level: .global, privileges: ["XA_RECOVER_ADMIN", "ROLE_ADMIN"], withGrantOption: true)]
        let change = MySQLAccounts.grantChanges(for: Self.app, from: old, to: new, server: MySQLServerAdminTest.mysql80)
        #expect(change.statements == [
            "REVOKE BACKUP_ADMIN ON *.* FROM `app`@`%`",
            "GRANT BACKUP_ADMIN ON *.* TO `app`@`%`",
            "GRANT XA_RECOVER_ADMIN ON *.* TO `app`@`%` WITH GRANT OPTION",
        ])
    }

    @Test("A grant option alone at a level is granted as GRANT OPTION, and taking the server’s option away keeps dynamic privileges’ own: catches a lost dynamic option")
    func grantOptionAlone() {
        let old = [MySQLGrant(grantee: Self.app, level: .global, privileges: ["SELECT"], withGrantOption: true),
                   MySQLGrant(grantee: Self.app, level: .global, privileges: ["ROLE_ADMIN"], withGrantOption: true)]
        let new = [MySQLGrant(grantee: Self.app, level: .global, privileges: ["SELECT"]),
                   MySQLGrant(grantee: Self.app, level: .global, privileges: ["ROLE_ADMIN"], withGrantOption: true),
                   MySQLGrant(grantee: Self.app, level: .table(database: "shop", table: "t"), privileges: [], withGrantOption: true)]
        let change = MySQLAccounts.grantChanges(for: Self.app, from: old, to: new, server: MySQLServerAdminTest.mysql80)
        #expect(change.statements == [
            "REVOKE GRANT OPTION ON *.* FROM `app`@`%`",
            "GRANT GRANT OPTION ON `shop`.`t` TO `app`@`%`",
            "GRANT ROLE_ADMIN ON *.* TO `app`@`%` WITH GRANT OPTION",
        ])
    }

    @Test("Grant problems name privileges at the wrong level, and on Aurora those the master user can’t grant: catches a GRANT SUPER sent to Aurora")
    func grantProblems() {
        let misplaced = [MySQLGrant(grantee: Self.app, level: .database("shop"), privileges: ["SELECT", "PROCESS"])]
        #expect(MySQLAccounts.grantProblems(for: Self.app, from: [], to: misplaced, server: MySQLServerAdminTest.mysql80) == ["PROCESS can’t be granted on a database."])
        let aurora = [MySQLGrant(grantee: Self.app, level: .global, privileges: ["SELECT", "SUPER", "FILE", "SYSTEM_VARIABLES_ADMIN"])]
        #expect(MySQLAccounts.grantProblems(for: Self.app, from: [], to: aurora, server: MySQLServerAdminTest.aurora3)
            == ["Amazon Aurora doesn’t let its master user grant FILE, SUPER or SYSTEM_VARIABLES_ADMIN: it can grant only the privileges rds_superuser_role has."])
        #expect(MySQLAccounts.grantProblems(for: Self.app, from: aurora, to: aurora, server: MySQLServerAdminTest.aurora3).isEmpty)
        #expect(MySQLAccounts.grantChanges(for: Self.app, from: [], to: aurora, server: MySQLServerAdminTest.aurora3).privilegeAdvice?.contains("rds_superuser_role") == true)
    }

    @Test("Role changes revoke a role losing its admin option and grant it again, and set default roles only when they change: catches an admin option that can’t be taken away")
    func roleChanges() {
        let reader = MySQLAccountName(user: "reader")
        let ops = MySQLAccountName(user: "ops")
        let change = MySQLAccounts.roleChanges(for: Self.app, from: [MySQLRoleGrant(role: reader, withAdminOption: true)],
                                               to: [MySQLRoleGrant(role: reader), MySQLRoleGrant(role: ops, withAdminOption: true)],
                                               defaultRoles: [reader], to: [reader], server: MySQLServerAdminTest.mysql80)
        #expect(change.statements == ["REVOKE `reader`@`%` FROM `app`@`%`", "GRANT `reader`@`%` TO `app`@`%`", "GRANT `ops`@`%` TO `app`@`%` WITH ADMIN OPTION"])
        let defaults = MySQLAccounts.roleChanges(for: Self.app, from: [MySQLRoleGrant(role: reader)], to: [MySQLRoleGrant(role: reader)], defaultRoles: [],
                                                 to: [reader], server: MySQLServerAdminTest.mysql80)
        #expect(defaults.statements == ["SET DEFAULT ROLE `reader`@`%` TO `app`@`%`"])
        let roles = MySQLAccounts.roleChanges(for: reader, from: [], to: [], defaultRoles: [], to: [ops], isRole: true, server: MySQLServerAdminTest.mysql80)
        #expect(roles.isEmpty)
    }
}
