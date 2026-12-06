import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB connections: which servers they refuse, the identity a stop checks, their session settings and TLS, and
/// Amazon RDS for MariaDB’s sign-in.
@Suite("MariaDB connections", .timeLimit(.minutes(1)))
struct MariaDBConnectionTests {
    static let tooOld = "This server is MariaDB 10.6.18, which PuggleDB doesn’t support: PuggleDB works with MariaDB 10.11 and later."

    @Test("Each server a MariaDB connection doesn’t work with is refused in one sentence naming the kind to choose, and MariaDB on MySQL or Aurora connections names MariaDB: catches a refusal that leaves the user guessing")
    func refusals() {
        #expect(MySQLServerSupport.refusal(greetingVersion: "5.5.5-10.6.18-MariaDB-log", kind: .mariaDB) == Self.tooOld)
        #expect(MySQLServerSupport.refusal(greetingVersion: "5.5.5-10.11.0-MariaDB", kind: .mariaDB) == nil)
        #expect(MySQLServerSupport.refusal(greetingVersion: "12.3.4-MariaDB-ubu2404", kind: .mariaDB) == nil)
        #expect(MySQLServerSupport.refusal(greetingVersion: "8.4.7", kind: .mariaDB) == nil, "a greeting that doesn’t say MariaDB waits for the facts")
        func facts(_ version: String, _ flavor: MySQLFlavor) -> String? {
            MySQLServerSupport.refusal(server: MySQLServerInfo(versionString: version, flavor: flavor), kind: .mariaDB)
        }
        #expect(facts("12.3.4-MariaDB", .mariaDB) == nil && facts("10.11.20-MariaDB", .mariaDB) == nil)
        #expect(facts("10.6.18-MariaDB", .mariaDB) == Self.tooOld)
        #expect(facts("8.4.7", .mysql) == "This server is MySQL 8.4.7, which a MariaDB connection doesn’t work with: choose MySQL in New Connection to connect to it.")
        #expect(facts("5.7.44", .mysql)
            == "This server is MySQL 5.7.44, which PuggleDB doesn’t support: PuggleDB works with MySQL 8.0 and later and with MariaDB 10.11 and later.")
        #expect(facts("8.0.39", .auroraMySQL(auroraVersion: "3.08.0"))?.hasSuffix(
            "which a MariaDB connection doesn’t work with: choose Amazon Aurora MySQL in New Connection to connect to it.") == true)
        #expect(MySQLServerSupport.refusal(greetingVersion: "5.5.5-11.4.2-MariaDB", kind: .mySQL)
            == "This server is MariaDB 11.4.2, which a MySQL connection doesn’t work with: choose MariaDB in New Connection to connect to it.")
        #expect(MySQLServerSupport.refusal(greetingVersion: "5.5.5-11.4.2-MariaDB", kind: .auroraMySQL)
            == "This server is MariaDB 11.4.2, which an Amazon Aurora MySQL connection doesn’t work with: choose MariaDB in New Connection to connect to it.")
        for sentence in [Self.tooOld, facts("8.4.7", .mysql) ?? "", facts("5.7.44", .mysql) ?? ""] {
            #expect(sentence.hasSuffix(".") && !sentence.dropLast().contains(". "), "one sentence: \(sentence)")
        }
    }

    @Test("A MariaDB connection says which server it reached by ID, host name, port and start time (MariaDB has no server UUID), then its connection’s number: catches a stop that can’t check its server")
    func identity() {
        let sql = MySQLConnectionFactory.identityQuery(aurora: false, mariaDB: true)
        #expect(!sql.contains("@@server_uuid") && !sql.contains("aurora"))
        #expect(sql.contains("CONCAT_WS(' ', @@server_id, @@hostname, @@port) AS server_uuid"))
        #expect(sql.contains("information_schema.GLOBAL_STATUS") && sql.hasSuffix("CONNECTION_ID() AS connection_id"))
        #expect(MySQLConnectionFactory.identityQuery(aurora: false) == "SELECT @@server_uuid AS server_uuid, CONNECTION_ID() AS connection_id")
        let row: RelationalRow = ["1 maria 3306", "1733270400", "42"]
        let identity = MySQLConnectionFactory.identity(from: row, connectionID: 42)
        #expect(identity?.server == "1 maria 3306 1733270400" && identity?.keepsNumbers == true)
        #expect(MySQLConnectionFactory.identity(from: row, connectionID: 43)?.keepsNumbers == false)
    }

    @Test("A MariaDB session starts with the server’s own collation and, read-only, with a read-only transaction setting every version has: catches MySQL’s collation or variable refused by MariaDB")
    func sessionSettings() {
        let start = "SET NAMES utf8mb4, autocommit = 1, session_track_schema = ON"
        #expect(MySQLConnectionFactory.setupStatements(MySQLProfile(kind: .mariaDB)) == [start])
        let readOnly = MySQLConnectionFactory.setupStatements(MySQLProfile(kind: .mariaDB, isReadOnly: true))
        #expect(readOnly.first == start && readOnly.contains("SET SESSION TRANSACTION READ ONLY"))
        #expect(!readOnly.joined().contains("0900") && !readOnly.joined().contains("transaction_read_only"))
    }

    @Test("A time limit is MariaDB’s max_statement_time, in seconds, for a MariaDB session, and max_execution_time, in milliseconds, for MySQL’s: catches MySQL’s variable sent to MariaDB, which has none")
    func timeLimit() {
        let options = MySQLSessionOptions(maxExecutionTimeMs: 2_050)
        #expect(options.setStatements(backslashEscapes: true, mariaDB: true).contains("SET max_statement_time = 2.050"))
        #expect(!options.setStatements(backslashEscapes: true, mariaDB: true).contains { $0.contains("max_execution_time") })
        #expect(options.setStatements(backslashEscapes: true) == options.setStatements && options.setStatements.contains("SET max_execution_time = 2050"))
        #expect(MySQLSessionOptions.mariaDBTimeLimit(-3) == "SET max_statement_time = 0.000" && MySQLSessionOptions.mariaDBTimeLimit(7) == "SET max_statement_time = 0.007")
        #expect(MySQLSessionOptions.mariaDBTimeLimit(30_000) == "SET max_statement_time = 30.000")
    }

    @Test("Only a MariaDB connection that checks the certificate against the Mac’s authorities waits for the password’s proof; Amazon RDS’s bundle and other kinds check as before: catches a certificate let through by the proof where an authority was chosen")
    func certificateProofPlan() throws {
        func proves(_ kind: DatabaseKind, _ mode: MySQLTLSMode, _ authorities: MySQLCertificateAuthorities = .system) throws -> Bool {
            try MySQLTLSPlan(profile: MySQLProfile(kind: kind, tlsMode: mode, certificateAuthorities: authorities), secrets: ConnectionSecrets())
                .provesWithPassword
        }
        #expect(try proves(.mariaDB, .verifyIdentity) && proves(.mariaDB, .verifyCA))
        #expect(try !proves(.mariaDB, .required) && !proves(.mariaDB, .preferred) && !proves(.mariaDB, .disabled))
        #expect(try !proves(.mariaDB, .verifyIdentity, .amazonRDS))
        #expect(try !proves(.mySQL, .verifyIdentity) && !proves(.auroraMySQL, .verifyIdentity, .amazonRDS))
    }

    @Test("The certificate’s proof is SHA-256 of what the server keeps of the password, the greeting’s scramble and SHA-256 of the certificate, in hex after 0x01: catches a proof that passes for another certificate or password")
    func certificateProof() {
        let hash = MariaDBAuthPlugin.nativePasswordHash("secret")
        let scramble = Array(UInt8(1)...UInt8(20))
        let certificate: [UInt8] = Array("certificate".utf8)
        var hasher = SHA256()
        hasher.update(data: hash + scramble + Array(SHA256.hash(data: certificate)))
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        #expect(MariaDBCertificateProof.expected(passwordHash: hash, scramble: scramble + [0, 0], certificate: certificate) == hex)
        #expect(MariaDBCertificateProof.proves(info: "\u{1}" + hex, passwordHash: hash, scramble: scramble, certificate: certificate))
        #expect(MariaDBCertificateProof.proves(info: "\u{1}" + hex.uppercased(), passwordHash: hash, scramble: scramble, certificate: certificate))
        #expect(!MariaDBCertificateProof.proves(info: hex, passwordHash: hash, scramble: scramble, certificate: certificate), "no 0x01")
        #expect(!MariaDBCertificateProof.proves(info: "\u{1}" + hex, passwordHash: MariaDBAuthPlugin.nativePasswordHash("other"), scramble: scramble,
                                                certificate: certificate))
        #expect(!MariaDBCertificateProof.proves(info: "\u{1}" + hex, passwordHash: hash, scramble: scramble, certificate: certificate + [0]))
        #expect(!MariaDBCertificateProof.proves(info: "", passwordHash: hash, scramble: scramble, certificate: certificate))
    }

    @Test("A read-only MariaDB connection refuses a write inside /*M! … */, which MariaDB runs, while MySQL connections check as before: catches a write that gets past a read-only MariaDB connection")
    func readOnlyMariaDBComments() async throws {
        func check(_ kind: DatabaseKind) async throws -> @Sendable (String, String) -> String? {
            let profile = MySQLProfile(kind: kind, host: "127.0.0.1", authentication: .password(user: "jane"), isReadOnly: true)
            let made = try await MySQLConnector(appVersion: "test").makeFactory(profile, secrets: ConnectionSecrets(), steps: StepReporter(nil), progress: nil)
            return try #require(made.factory.readOnlyRefusal)
        }
        let mariaDB = try await check(.mariaDB)
        for hidden in ["/*M! DELETE FROM orders */", "SELECT 1; /*M!100500 UPDATE orders SET n = 1 */"] {
            #expect(mariaDB(hidden, "") != nil, "\(hidden)")
            #expect(mariaDB(hidden, "") == MySQLStatementSafety.refusal(forStatement: hidden, sqlMode: "", isMariaDB: true))
        }
        #expect(mariaDB("DELETE FROM orders", "") != nil && mariaDB("SELECT 1 /* DELETE FROM orders */", "") == nil)
        let mySQL = try await check(.mySQL)
        #expect(mySQL("/*M! DELETE FROM orders */", "") == MySQLStatementSafety.refusal(forStatement: "/*M! DELETE FROM orders */", sqlMode: ""))
    }

    @Test("Errors’ advice on MariaDB connections names MariaDB, Amazon RDS for MariaDB, SET GLOBAL and CONNECTION ADMIN, and MySQL’s reads as before: catches MySQL’s statements offered to MariaDB")
    func advice() {
        func hint(_ code: Int, _ message: String = "x", isAmazonRDS: Bool = false, isMariaDB: Bool = true) -> String {
            MySQLRunOperation.explained(MySQLErrorPacket(code: code, sqlState: "42000", message: message), allowsLocalFiles: true, account: "jane@%",
                                        isAurora: false, isAmazonRDS: isAmazonRDS, isMariaDB: isMariaDB).hint ?? ""
        }
        let superNeeded = "Access denied; you need (at least one of) the SUPER privilege(s) for this operation"
        #expect(hint(1227, superNeeded, isAmazonRDS: true).contains("which no account on Amazon RDS for MariaDB has or can be granted"))
        #expect(hint(1095, isAmazonRDS: true).contains("needs CONNECTION ADMIN, which not even the master user of Amazon RDS for MariaDB has"))
        #expect(hint(1095) == "Stopping another account’s connection or statement needs CONNECTION ADMIN (or SUPER), which this account doesn’t have. "
            + "An administrator can grant it with GRANT CONNECTION ADMIN ON *.* TO `jane`@`%`.")
        #expect(hint(1419, "You do not have the SUPER privilege and binary logging is enabled", isAmazonRDS: true).contains("Amazon RDS for MariaDB"))
        for code in [3948, 1418, 1419] {
            #expect(hint(code).contains("SET GLOBAL") && !hint(code).contains("PERSIST") && !hint(code).contains("MySQL"), "\(code)")
        }
        #expect(MySQLAdvice.raisePacketLimit(isAurora: false, isMariaDB: true).contains("SET GLOBAL max_allowed_packet = 1073741824"))
        #expect(hint(1095, isAmazonRDS: true, isMariaDB: false) == "Stopping another account’s connection or statement needs CONNECTION_ADMIN, which not even "
            + "the master user of Amazon RDS for MySQL has: stop them with CALL mysql.rds_kill(id) and CALL mysql.rds_kill_query(id).")
        #expect(hint(1418, isMariaDB: false).hasSuffix("SET PERSIST log_bin_trust_function_creators = ON."))
        #expect(MySQLPasswordPolicy.usualAdvice(isMariaDB: true).contains("MariaDB’s usual one")
            && MySQLPasswordPolicy.usualAdvice(isMariaDB: false) == MySQLPasswordPolicy.usualAdvice)
    }

    @Test("An IAM token (Amazon RDS for MariaDB) on a MariaDB connection without TLS is refused before anything is sent: catches the token sent in the clear")
    func iamNeedsTLS() async {
        let profile = MySQLProfile(name: "RDS", kind: .mariaDB, host: "maria.abc123.us-east-1.rds.amazonaws.com", authentication: .awsIAM(user: "jane"),
                                   tlsMode: .disabled)
        await #expect(throws: DatabaseError.configuration(message: "An IAM token goes only over TLS. Choose a TLS mode other than Disabled.")) {
            _ = try await MySQLConnector(appVersion: "test").connect(profile, secrets: ConnectionSecrets())
        }
    }
}
