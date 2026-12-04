import Foundation
import Testing
@testable import PuggleDBKit

/// Amazon RDS for MySQL: how it’s told from other servers, and where its settings and logs change.
@Suite("MySQL on Amazon RDS", .timeLimit(.minutes(1)))
struct MySQLAmazonRDSTests {
    static let host = "shop.c0ffee123abc.eu-west-1.rds.amazonaws.com"

    @Test("A server is Amazon RDS’s by its host’s name, or by what it said of itself as PuggleDB signed in, and nothing is asked to find out: catches a tunnel to RDS taken for a server of one’s own, and a question about RDS’s accounts that fails for an account that can’t read them")
    func manages() {
        var hiddenRDS = MySQLServerAdminTest.mysql84
        hiddenRDS.isAmazonRDS = true
        let named = MySQLServerAdminTestSession(host: Self.host) { _, _ in MySQLServerAdminTest.ok }
        let hidden = MySQLServerAdminTestSession(server: hiddenRDS, host: "127.0.0.1") { _, _ in MySQLServerAdminTest.rows(["found"], []) }
        let own = MySQLServerAdminTestSession(host: "db.example.com") { _, _ in MySQLServerAdminTest.rows(["found"], [["1"]]) }
        let aurora = MySQLServerAdminTestSession(server: MySQLServerAdminTest.aurora3, host: Self.host) { _, _ in MySQLServerAdminTest.ok }
        #expect(MySQLAmazonRDS.manages(session: named))
        #expect(MySQLAmazonRDS.manages(session: hidden))
        #expect(!MySQLAmazonRDS.manages(session: own))
        #expect(!MySQLAmazonRDS.manages(session: aurora))
        let sent = [named, hidden, own, aurora].flatMap(\.sentSQL)
        #expect(sent.isEmpty, "\(sent)")
    }

    @Test("A server that keeps its data and programs where Amazon RDS does is Amazon RDS for MySQL however it’s reached, in its facts and its errors’ advice; Aurora there isn’t, nor a server of one’s own: catches RDS behind a tunnel or a name of one’s own given plain MySQL’s advice")
    func byWhereItKeepsItsData() async throws {
        let refusal = "Access denied; you need (at least one of) the SUPER or SYSTEM_VARIABLES_ADMIN privilege(s) for this operation"
        let cases: [(datadir: String, basedir: String, auroraVersion: String?, isAmazonRDS: Bool)] = [
            ("/rdsdbdata/db/", "/rdsdbbin/mysql-8.4.7.R1/", nil, true),
            ("/rdsdbdata/db/", "/usr/", nil, true),
            ("/var/lib/mysql/", "/rdsdbbin/mysql/", nil, true),
            ("/rdsdbdata/db/", "/rdsdbbin/oscar/", "3.08.0", false),
            ("/var/lib/mysql/", "/usr/", nil, false),
            ("/srv/rdsdbdata/db/", "/opt/rdsdbbin/", nil, false),
        ]
        for item in cases {
            let server = try await ScriptedMySQLServer.start { settings in
                settings.auroraVersion = item.auroraVersion
                settings.variables["datadir"] = item.datadir
                settings.variables["basedir"] = item.basedir
                settings.respond = { request in
                    request.sql.hasPrefix("SET GLOBAL") ? .error(ScriptedMySQLError(code: 1227, message: refusal)) : .ok()
                }
            }
            defer { server.stop() }
            let session = try await MySQLConnector(appVersion: "9.9.9").connect(server.profile(), secrets: ConnectionSecrets(password: ScriptedMySQLServer.password))
            #expect(session.server.isAmazonRDS == item.isAmazonRDS, "\(item)")
            #expect(MySQLAmazonRDS.manages(session: session) == item.isAmazonRDS, "\(item)")
            let refused = await #expect(throws: RelationalStatementError.self) { _ = try await session.execute("SET GLOBAL max_connections = 500", in: "") }
            let hint = refused?.serverMessage.hint ?? ""
            #expect(hint.contains(item.auroraVersion != nil ? "On Amazon Aurora" : item.isAmazonRDS ? "no account on Amazon RDS for MySQL" : "GRANT SYSTEM_VARIABLES_ADMIN"),
                    "\(item): \(hint)")
            await session.disconnect()
        }
    }

    @Test("RDS’s own accounts are flagged on a server connected to by its Amazon RDS name, or that said it’s RDS as PuggleDB signed in, and Aurora’s roles and other servers’ names aren’t: catches Lock… offered for rdsadmin, which RDS refuses")
    func accounts() async throws {
        let rows = [MySQLAccountTests.accountRow("rdsadmin", host: "localhost"), MySQLAccountTests.accountRow("rds_superuser_role", hasPassword: "0", locked: "Y", expired: "Y"),
                    MySQLAccountTests.accountRow("mysql.sys", host: "localhost", locked: "Y"), MySQLAccountTests.accountRow("AWS_LOAD_S3_ACCESS"),
                    MySQLAccountTests.accountRow("app")]
        func reservations(_ host: String, server: MySQLServerInfo = MySQLServerAdminTest.mysql84) async throws -> [String: MySQLAccountReservation] {
            let session = MySQLServerAdminTestSession(server: server, host: host, replies: MySQLAccountTests.replies(accounts: rows))
            return Dictionary(uniqueKeysWithValues: try await MySQLAccounts.accounts(session: session).compactMap { account in
                account.reservation.map { (account.name.user, $0) }
            })
        }
        #expect(try await reservations(Self.host) == ["rdsadmin": .amazonRDS, "rds_superuser_role": .amazonRDS, "mysql.sys": .mysql])
        #expect(try await reservations("db.example.com") == ["mysql.sys": .mysql])
        var hiddenRDS = MySQLServerAdminTest.mysql84
        hiddenRDS.isAmazonRDS = true
        #expect(try await reservations("127.0.0.1", server: hiddenRDS) == ["rdsadmin": .amazonRDS, "rds_superuser_role": .amazonRDS, "mysql.sys": .mysql])
        #expect(try await reservations(Self.host, server: MySQLServerAdminTest.aurora84)
            == ["rdsadmin": .aurora, "rds_superuser_role": .aurora, "AWS_LOAD_S3_ACCESS": .aurora, "mysql.sys": .mysql])
        #expect(MySQLAccountReservation.amazonRDS.explanation(for: MySQLAccountName(user: "rdsadmin", host: "localhost"))
            == "rdsadmin belongs to Amazon RDS, which doesn’t let anyone change it.")
    }

    @Test("A refused SET on Amazon RDS names the instance’s DB parameter group: catches advice to grant SYSTEM_VARIABLES_ADMIN, which nobody can on RDS")
    func settings() async throws {
        let server = MySQLServerAdminTest.mysql84
        let advice = "Amazon RDS doesn’t let anyone change global settings with SET GLOBAL or SET PERSIST. Change max_connections in the instance’s DB parameter group in Amazon RDS; settings that aren’t dynamic take effect after the instance reboots."
        let changes = [MySQLVariables.setGlobal("max_connections", to: "500", server: server, isAmazonRDS: true),
                       MySQLVariables.setPersist("max_connections", to: "500", server: server, isAmazonRDS: true),
                       MySQLVariables.setPersistOnly("max_connections", to: "500", server: server, isAmazonRDS: true),
                       MySQLVariables.resetPersist("max_connections", server: server, isAmazonRDS: true)]
        #expect(changes.allSatisfy { $0.privilegeAdvice == advice && $0.refusal == nil }, "\(changes.map(\.privilegeAdvice))")
        let session = MySQLServerAdminTestSession(server: server) { _, _ in MySQLServerAdminTest.setGlobalRefusal }
        do {
            try await changes[0].apply(session: session)
            Issue.record("The change should have failed.")
        } catch let error as MySQLServerAdminChangeError {
            #expect(error.errorDescription == advice && error.isServerPrivilegeError)
        }
        #expect(MySQLVariables.setGlobal("max_connections", to: "500", server: server).privilegeAdvice?.contains("GRANT SYSTEM_VARIABLES_ADMIN") == true)
    }

    @Test("What an Amazon RDS server refuses elsewhere names the instance’s DB parameter group too: local files, functions and triggers under the binary log, a statement too big, and a privilege nobody has there; one it grants is still a GRANT: catches SET PERSIST, or a GRANT of SUPER, advised where RDS takes neither")
    func adviceElsewhere() {
        func hint(_ code: Int, _ message: String) -> String {
            MySQLRunOperation.explained(MySQLErrorPacket(code: code, sqlState: "HY000", message: message), allowsLocalFiles: true, account: "admin@%", isAurora: false,
                                        isAmazonRDS: true).hint ?? ""
        }
        let words = [
            hint(3948, "Loading local data is disabled; this must be enabled on both the client and server sides"),
            hint(1418, "This function has none of DETERMINISTIC, NO SQL, or READS SQL DATA in its declaration and binary logging is enabled"),
            hint(1419, "You do not have the SUPER privilege and binary logging is enabled (you *might* want to use the less safe log_bin_trust_function_creators variable)"),
            hint(1227, "Access denied; you need (at least one of) the SUPER or SYSTEM_VARIABLES_ADMIN privilege(s) for this operation"),
            MySQLAdvice.raisePacketLimit(isAurora: false, isAmazonRDS: true),
            MySQLLoadFacts.localFilesOffSentence(server: MySQLServerInfo(versionString: "8.4.7", isAmazonRDS: true)),
            MySQLLoadNotes.sentences([.init(loaded: 0, inserted: 4, reasons: [.localFilesOff], isManagedByAWS: true)]).joined(),
            MySQLStoredProgramRules(restrictsCreators: true, hasSuper: false, isAmazonRDS: true).creatorRefusal(of: .function) ?? "",
            MySQLStoredProgramRules(restrictsCreators: true, hasSuper: false, isAmazonRDS: true)
                .characteristicsRefusal(of: MySQLRoutineDraft(database: "shop", name: "f", kind: .function, dataAccess: "CONTAINS SQL", body: "RETURN 1")) ?? "",
        ]
        for word in words {
            #expect(word.contains("the instance’s DB parameter group") && !word.contains("SET PERSIST") && !word.contains("GRANT") && !word.contains("Aurora"), "\(word)")
        }
        #expect(words[0].contains("On Amazon RDS") && words[3].hasPrefix("The account lacks SUPER or SYSTEM_VARIABLES_ADMIN, which no account on Amazon RDS for MySQL has"))
        #expect(hint(1227, "Access denied; you need (at least one of) the PROCESS privilege(s) for this operation")
            == "The account lacks PROCESS, which this statement needs. An administrator can grant it with GRANT PROCESS ON *.* TO `admin`@`%`.")
    }

    @Test("A privilege refusal on Amazon RDS for MySQL that names CONNECTION_ADMIN, which nobody has there, says how another account’s connections and statements stop there, never to grant it; elsewhere it’s still a GRANT: catches GRANT CONNECTION_ADMIN advised where nobody can run it")
    func connectionAdminAdvice() {
        func hint(_ message: String, isAmazonRDS: Bool) -> String {
            MySQLRunOperation.explained(MySQLErrorPacket(code: 1227, sqlState: "42000", message: message), allowsLocalFiles: true, account: "admin@%", isAurora: false,
                                        isAmazonRDS: isAmazonRDS).hint ?? ""
        }
        let refusal = "Access denied; you need (at least one of) the SUPER or CONNECTION_ADMIN privilege(s) for this operation"
        #expect(hint(refusal, isAmazonRDS: true) == "The account lacks SUPER or CONNECTION_ADMIN, which no account on Amazon RDS for MySQL has or can be granted: "
            + "another account’s connections and statements stop with CALL mysql.rds_kill(id) and CALL mysql.rds_kill_query(id), and global settings change in "
            + "the instance’s DB parameter group.")
        let alone = hint("Access denied; you need (at least one of) the CONNECTION_ADMIN privilege(s) for this operation", isAmazonRDS: true)
        #expect(alone.contains("CALL mysql.rds_kill(id)") && !alone.contains("GRANT"), "\(alone)")
        #expect(hint(refusal, isAmazonRDS: false)
            == "The account lacks CONNECTION_ADMIN (or SUPER), which this statement needs. An administrator can grant it with GRANT CONNECTION_ADMIN ON *.* TO `admin`@`%`.")
    }

    @Test("A server connected to by its Amazon RDS name is Amazon RDS for MySQL in its facts and its errors’ advice; Aurora, or a server of another name, isn’t: catches RDS taken for a server of one’s own")
    func byName() async throws {
        let refusal = "Access denied; you need (at least one of) the SUPER or SYSTEM_VARIABLES_ADMIN privilege(s) for this operation"
        for (host, auroraVersion) in [(Self.host, nil), (Self.host, "3.08.0"), ("localhost", nil)] as [(String, String?)] {
            let server = try await ScriptedMySQLServer.start { settings in
                settings.auroraVersion = auroraVersion
                settings.respond = { request in
                    request.sql.hasPrefix("SET GLOBAL") ? .error(ScriptedMySQLError(code: 1227, message: refusal)) : .ok()
                }
            }
            defer { server.stop() }
            try await AWSTestHooks.withOverrides(hosts: [Self.host: ("127.0.0.1", Int(server.port))]) {
                var profile = server.profile()
                profile.host = host
                let session = try await MySQLConnector(appVersion: "9.9.9").connect(profile, secrets: ConnectionSecrets(password: ScriptedMySQLServer.password))
                #expect(session.server.isAmazonRDS == (host == Self.host && auroraVersion == nil), "\(host) \(auroraVersion ?? "")")
                let refused = await #expect(throws: RelationalStatementError.self) { _ = try await session.execute("SET GLOBAL max_connections = 500", in: "") }
                let hint = refused?.serverMessage.hint ?? ""
                #expect(hint.contains(auroraVersion != nil ? "On Amazon Aurora" : host == Self.host ? "no account on Amazon RDS for MySQL" : "GRANT SYSTEM_VARIABLES_ADMIN"), "\(hint)")
                await session.disconnect()
            }
        }
    }

    @Test("A log that can’t be read on Amazon RDS names the parameter group, and its rows move with RDS’s rotate procedures: catches SET PERSIST or TRUNCATE advised there, which RDS refuses")
    func logs() async throws {
        let server = MySQLServerAdminTest.mysql80
        let off = MySQLLogSettings(output: ["FILE"])
        #expect(MySQLLogs.slowLogUnavailableReason(settings: off, server: server, isAmazonRDS: true)
            == "The slow query log is off. Turn on slow_query_log and set log_output to TABLE in the instance’s DB parameter group in Amazon RDS to read it here.")
        #expect(MySQLLogs.generalLogUnavailableReason(settings: MySQLLogSettings(output: ["TABLE"]), server: server, isAmazonRDS: true)
            == "The general query log is off. Turn on general_log in the instance’s DB parameter group in Amazon RDS to read it here.")
        #expect(MySQLLogs.tableLogging(slowLog: true, settings: off, server: server, isAmazonRDS: true).privilegeAdvice?.contains("DB parameter group") == true)
        let rotate = MySQLLogs.rotateSlowLog(server: server, isAmazonRDS: true)
        #expect(rotate.statements == ["CALL mysql.rds_rotate_slow_log"])
        #expect(rotate.notes == ["Amazon RDS moves the log’s rows to mysql.slow_log_backup, replacing what it held; rotating twice frees their space."])
        #expect(MySQLLogs.rotateGeneralLog(server: server, isAmazonRDS: true).statements == ["CALL mysql.rds_rotate_general_log"])
        let session = MySQLServerAdminTestSession(replies: [("mysql.slow_log_backup", MySQLServerAdminTest.rows(["sql_text"], [["SELECT 1"]]))])
        #expect(try await MySQLLogs.slowLog(fromBackup: true, isAmazonRDS: true, session: session).map(\.sql) == ["SELECT 1"])
    }

    @Test("On Amazon RDS for MySQL, Kill Connection and Kill Query go through mysql.rds_kill and mysql.rds_kill_query, and a console’s KILL refused for another account’s connection says to use them: catches KILL, which RDS’s master user can’t send for another account’s connection, and advice to grant CONNECTION_ADMIN, which no account there has")
    func stoppingConnections() {
        var rds = MySQLServerAdminTest.mysql84
        rds.isAmazonRDS = true
        let kill = MySQLServerActivity.kill(42, server: rds), killQuery = MySQLServerActivity.killQuery(42, server: rds)
        #expect(kill.statements == ["CALL mysql.rds_kill(42)"] && killQuery.statements == ["CALL mysql.rds_kill_query(42)"])
        for change in [kill, killQuery] {
            #expect(change.notes.contains { $0.contains("Amazon RDS") } && !change.notes.joined().contains("Aurora"), "\(change.notes)")
            let advice = change.privilegeAdvice ?? ""
            #expect(advice.contains("mysql.rds_kill") && !advice.contains("Aurora"), "\(advice)")
        }
        #expect(MySQLServerActivity.kill(42, server: MySQLServerAdminTest.mysql84).statements == ["KILL 42"])
        let notOwner = MySQLErrorPacket(code: 1095, sqlState: "HY000", message: "You are not owner of thread 42")
        let hint = MySQLRunOperation.explained(notOwner, allowsLocalFiles: false, account: "admin@%", isAurora: false, isAmazonRDS: true).hint ?? ""
        #expect(hint.contains("CALL mysql.rds_kill(id)") && !hint.contains("GRANT CONNECTION_ADMIN") && !hint.contains("Aurora"), "\(hint)")
    }

    @Test("On Amazon RDS for MySQL 8.0.32 and earlier, a connection of a user whose name is longer than 16 characters, which mysql.rds_kill and mysql.rds_kill_query can’t stop there, is refused before anything is sent, saying so and how that user can stop it; later versions, shorter names, Aurora and MySQL elsewhere aren’t: catches a kill that fails with the procedure’s own error")
    func longUserNames() async throws {
        let rds = MySQLServerInfo(versionString: "8.0.32", isAmazonRDS: true)
        let long = MySQLProcess(id: 42, user: "reporting_service_01", host: "10.0.0.9:51234", command: "Query", statement: "SELECT SLEEP(60)")
        let short = MySQLProcess(id: 43, user: "reporting", host: "10.0.0.9:51235", command: "Query", statement: "SELECT SLEEP(60)")
        let refusal = try #require(MySQLServerActivity.killRefusal(for: long, server: rds))
        #expect(refusal == "Amazon RDS for MySQL 8.0.32 and earlier can’t stop a connection of a user whose name is longer than 16 characters with mysql.rds_kill, "
            + "and connection 42’s user, reporting_service_01, has 20. Only that user can stop it, with KILL 42 in a console signed in as reporting_service_01.")
        let queryRefusal = MySQLServerActivity.killQueryRefusal(for: long, server: rds) ?? ""
        #expect(queryRefusal.contains("a statement") && queryRefusal.contains("mysql.rds_kill_query") && queryRefusal.contains("KILL QUERY 42"), "\(queryRefusal)")
        #expect(MySQLServerActivity.killRefusal(for: short, server: rds) == nil && MySQLServerActivity.killQueryRefusal(for: short, server: rds) == nil)
        let others = [MySQLServerInfo(versionString: "8.0.33", isAmazonRDS: true), MySQLServerInfo(versionString: "8.4.7", isAmazonRDS: true),
                      MySQLServerAdminTest.mysql80, MySQLServerAdminTest.aurora3]
        #expect(others.map { MySQLServerActivity.killRefusal(for: long, server: $0) } == [nil, nil, nil, nil])
        #expect(MySQLServerActivity.killRefusal(for: long, server: nil) == nil)
        // Nothing is sent for it, and a shorter name still goes through mysql.rds_kill.
        let session = MySQLServerAdminTestSession(server: rds) { _, _ in MySQLServerAdminTest.ok }
        await #expect(throws: DatabaseError.configuration(message: refusal)) { try await MySQLServerActivity.stop(long, session: session) }
        await #expect(throws: DatabaseError.configuration(message: queryRefusal)) { try await MySQLServerActivity.stopQuery(long, session: session) }
        #expect(session.sentSQL.isEmpty)
        try await MySQLServerActivity.stop(short, session: session)
        #expect(session.sentSQL == ["CALL mysql.rds_kill(43)"])
    }
}
