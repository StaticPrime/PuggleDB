import Foundation
import Testing
@testable import PuggleDBKit

/// Amazon RDS for MySQL: how it’s told from other servers, and where its settings and logs change.
@Suite("MySQL on Amazon RDS", .timeLimit(.minutes(1)))
struct MySQLAmazonRDSTests {
    static let host = "shop.c0ffee123abc.eu-west-1.rds.amazonaws.com"

    @Test("A server is Amazon RDS’s by its host’s name, or by RDS’s own account where the host’s name is hidden, and an account that can’t read accounts isn’t told it is: catches a tunnel to RDS taken for a server of one’s own")
    func manages() async throws {
        let named = MySQLServerAdminTestSession(host: Self.host) { _, _ in MySQLServerAdminTest.ok }
        #expect(try await MySQLAmazonRDS.manages(session: named))
        #expect(named.sentSQL.isEmpty)
        let hidden = MySQLServerAdminTestSession(host: "127.0.0.1", replies: [("User = 'rdsadmin'", MySQLServerAdminTest.rows(["found"], [["1"]]))])
        #expect(try await MySQLAmazonRDS.manages(session: hidden))
        let own = MySQLServerAdminTestSession(host: "db.example.com", replies: [("User = 'rdsadmin'", MySQLServerAdminTest.rows(["found"], []))])
        #expect(try await !MySQLAmazonRDS.manages(session: own))
        let ordinary = MySQLServerAdminTestSession(host: "db.example.com", replies: [
            ("User = 'rdsadmin'", MySQLServerAdminTest.refused("SELECT command denied to user 'app'@'%' for table 'user'", number: 1142, sqlState: "42000")),
        ])
        #expect(try await !MySQLAmazonRDS.manages(session: ordinary))
        let aurora = MySQLServerAdminTestSession(server: MySQLServerAdminTest.aurora3, host: Self.host) { _, _ in MySQLServerAdminTest.ok }
        #expect(try await !MySQLAmazonRDS.manages(session: aurora))
    }

    @Test("RDS’s own accounts are flagged on a server connected to by its Amazon RDS name, and Aurora’s roles and other servers’ names aren’t: catches Lock… offered for rdsadmin, which RDS refuses")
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
        #expect(hint(1227, "Access denied; you need (at least one of) the SUPER or CONNECTION_ADMIN privilege(s) for this operation")
            == "The account lacks CONNECTION_ADMIN, which this statement needs. An administrator can grant it with GRANT CONNECTION_ADMIN ON *.* TO `admin`@`%`.")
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
}
