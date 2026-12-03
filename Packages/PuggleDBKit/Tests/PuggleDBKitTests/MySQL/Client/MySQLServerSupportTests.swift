import Foundation
import Testing
@testable import PuggleDBKit

/// Which servers MySQL connections work with: MySQL 8.0 and later, 26.10’s year.month numbers included, and Amazon
/// Aurora MySQL 3 and 8.4. MariaDB and servers older than MySQL 8.0 (Aurora MySQL version 2 among them) are refused
/// right after their greeting, before anything is sent to them.
@Suite("MySQL supported servers", .timeLimit(.minutes(1)))
struct MySQLServerSupportTests {
    static let mariaDBSentence = "This server is MariaDB 10.11.6, which PuggleDB doesn’t support yet. PuggleDB’s MySQL connections work with MySQL 8.0 and "
        + "later and with Amazon Aurora MySQL."

    @Test("Versions read from every greeting style and compare by number, so 26.10 is newer than 9.7 and the version gates hold on it: catches 26 read as older than 9, or MariaDB’s 5.5.5- prefix read as its version",
          arguments: [("8.0.42-log", MySQLVersion(major: 8, minor: 0, patch: 42)), ("9.7.4", MySQLVersion(major: 9, minor: 7, patch: 4)),
                      ("26.10.0", MySQLVersion(major: 26, minor: 10, patch: 0)), ("26.10.0.1", MySQLVersion(major: 26, minor: 10, patch: 0)),
                      ("5.5.5-10.11.6-MariaDB-log", MySQLVersion(major: 10, minor: 11, patch: 6)), ("11.4.2-MariaDB", MySQLVersion(major: 11, minor: 4, patch: 2))])
    func versions(text: String, version: MySQLVersion) {
        #expect(MySQLVersion(text) == version)
    }

    @Test("A server is asked whether it’s Aurora in a way that can’t fail on one that isn’t: catches a failed statement among a plain MySQL connection’s own",
          arguments: [nil, "3.10.2"])
    func aurora(version: String?) async throws {
        let server = try await ScriptedMySQLServer.start { $0.auroraVersion = version }
        defer { server.stop() }
        let session = try await server.session()
        #expect(session.server.flavor == version.map(MySQLFlavor.auroraMySQL) ?? .mysql)
        #expect(server.queries.filter { $0.contains("aurora_version") }.prefix(1) == ["SHOW VARIABLES LIKE 'aurora_version'"])
        #expect(version != nil || !server.queries.contains { $0.contains("@@aurora_version") })
        await session.disconnect()
    }

    @Test("A host and port nothing listens on is refused in the sentence Test Connection’s advice is for: catches the advice missing after a change of the sentence")
    func nothingListening() async {
        let profile = MySQLProfile(name: "none", kind: .mySQL, host: "127.0.0.1", port: 1, authentication: .password(user: "admin"))
        await #expect(throws: DatabaseError.connection(message: "Couldn’t reach 127.0.0.1:1: connection refused.")) {
            _ = try await MySQLConnector(appVersion: "9.9.9").connect(profile, secrets: ConnectionSecrets(password: "x"), progress: nil)
        }
    }

    @Test("26.10 is MySQL 26.10.0 and passes every version gate; 9.7 too: catches a gate that compares versions as text")
    func newVersionsPassTheGates() {
        for text in ["9.7.4", "26.10.0"] {
            let server = MySQLServerInfo(versionString: text)
            #expect(server.serverDescription == "MySQL \(text)")
            #expect(server.version > MySQLVersion(major: 8, minor: 4, patch: 99) && server.isAtLeast(9, 0) && server.isAtLeast(8, 3))
            #expect(server.supportsCheckConstraints && server.supportsExplainAnalyze && server.supportsInvisibleColumns && server.supportsFunctionalIndexes
                && server.supportsInstantAddDropAnywhere && server.usesReplicaTerminology && server.supportsErrorLogTable && server.supportsJSONExplainV2)
        }
        #expect(MySQLVersion("26.10.0")! > MySQLVersion("9.7.4")!)
        #expect(MySQLServerSupport.refusal(server: MySQLServerInfo(versionString: "26.10.0"), kind: .mySQL) == nil)
    }

    @Test("The refusal names the server and what PuggleDB works with: MariaDB, MySQL before 8.0, and on an Aurora connection Aurora MySQL version 2: catches a raw failure later on",
          arguments: [("5.5.5-10.11.6-MariaDB-log", DatabaseKind.mySQL, Self.mariaDBSentence),
                      ("11.4.2-MariaDB", .mySQL, "This server is MariaDB 11.4.2, which PuggleDB doesn’t support yet. PuggleDB’s MySQL connections work with MySQL 8.0 and later and with Amazon Aurora MySQL."),
                      ("5.7.44-log", .mySQL, "This server is MySQL 5.7.44, which PuggleDB doesn’t support. PuggleDB’s MySQL connections work with MySQL 8.0 and later and with Amazon Aurora MySQL version 3 and 8.4."),
                      ("5.6.51", .mySQL, "This server is MySQL 5.6.51, which PuggleDB doesn’t support. PuggleDB’s MySQL connections work with MySQL 8.0 and later and with Amazon Aurora MySQL version 3 and 8.4."),
                      ("5.7.12", .auroraMySQL, "This server is Amazon Aurora MySQL version 2 (compatible with MySQL 5.7.12), which PuggleDB doesn’t support. PuggleDB works with Aurora MySQL version 3 and 8.4; upgrade the cluster to one of them to connect.")])
    func sentences(version: String, kind: DatabaseKind, sentence: String) {
        #expect(MySQLServerSupport.refusal(greetingVersion: version, kind: kind) == sentence)
    }

    @Test("Servers PuggleDB works with aren’t refused, whatever their greeting adds to the version: catches a supported server refused",
          arguments: ["8.0.11", "8.0.46", "8.4.13", "9.7.4", "26.10.0", "8.0.32-log", "8.0.36-28", "not a version", ""])
    func supported(version: String) {
        #expect(MySQLServerSupport.refusal(greetingVersion: version, kind: .mySQL) == nil)
        #expect(MySQLServerSupport.refusal(greetingVersion: version, kind: .auroraMySQL) == nil)
    }

    @Test("A server whose facts say it’s MariaDB or too old is refused even when its greeting didn’t say so (behind a proxy), Aurora MySQL version 2 by its own version: catches a proxy hiding MariaDB")
    func factsRefusals() {
        #expect(MySQLServerSupport.refusal(server: MySQLServerInfo(versionString: "10.11.6-MariaDB", flavor: .mariaDB), kind: .mySQL) == Self.mariaDBSentence)
        let aurora2 = MySQLServerInfo(versionString: "5.7.12", flavor: .auroraMySQL(auroraVersion: "2.11.2"))
        #expect(MySQLServerSupport.refusal(server: aurora2, kind: .auroraMySQL)
            == "This server is Amazon Aurora MySQL version 2 (2.11.2, compatible with MySQL 5.7.12), which PuggleDB doesn’t support. PuggleDB works with Aurora MySQL version 3 and 8.4; upgrade the cluster to one of them to connect.")
        #expect(MySQLServerSupport.refusal(server: MySQLServerInfo(versionString: "8.0.39", flavor: .auroraMySQL(auroraVersion: "3.10.2")), kind: .auroraMySQL) == nil)
        #expect(MySQLServerSupport.refusal(server: MySQLServerInfo(versionString: "8.4.7", flavor: .auroraMySQL(auroraVersion: "8.4.7.1")), kind: .auroraMySQL) == nil)
        #expect(MySQLServerSupport.refusal(server: MySQLServerInfo(versionString: "5.7.44"), kind: .mySQL)?.hasPrefix("This server is MySQL 5.7.44") == true)
    }

    @Test("Connecting to MariaDB or MySQL 5.7 fails on Test Connection’s Connecting step, right after the greeting: no SSLRequest, no sign-in, nothing sent, even with TLS required: catches a refusal that comes after a TLS error or a sign-in",
          arguments: [("5.5.5-10.11.6-MariaDB-log", Self.mariaDBSentence),
                      ("11.4.2-MariaDB", "This server is MariaDB 11.4.2, which PuggleDB doesn’t support yet. PuggleDB’s MySQL connections work with MySQL 8.0 and later and with Amazon Aurora MySQL."),
                      ("5.7.44-log", "This server is MySQL 5.7.44, which PuggleDB doesn’t support. PuggleDB’s MySQL connections work with MySQL 8.0 and later and with Amazon Aurora MySQL version 3 and 8.4.")])
    func refusedOnTheConnectingStep(version: String, sentence: String) async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.version = version
            settings.offersTLS = true
        }
        defer { server.stop() }
        // Verify Identity against the Mac’s authorities would refuse the fixture’s certificate: the refusal comes first.
        let profile = server.profile(host: "localhost", tlsMode: .verifyIdentity)
        let steps = MySQLStepRecorder()
        await #expect(throws: DatabaseError.configuration(message: sentence)) {
            _ = try await MySQLConnector(appVersion: "test").test(profile, secrets: server.secrets, progress: steps.progress)
        }
        #expect(steps.last(.connecting) == ConnectionTestStep(kind: .connecting, outcome: .failed, detail: sentence))
        #expect(steps.last(.authenticating) == nil && steps.last(.serverVersion) == nil)
        #expect(!server.events.contains(.sslRequest))
        #expect(!server.events.contains { if case .signIn = $0 { true } else { false } })
        await #expect(throws: DatabaseError.configuration(message: sentence)) {
            _ = try await MySQLConnector(appVersion: "test").connect(server.profile(), secrets: server.secrets)
        }
    }

    @Test("An Aurora connection to a MySQL 5.7 greeting is refused as Aurora MySQL version 2: catches an Aurora version 2 cluster told it’s plain MySQL")
    func auroraVersion2() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.version = "5.7.12"
        }
        defer { server.stop() }
        let profile = server.profile { profile in
            profile.kind = .auroraMySQL
            profile.aws = MySQLAWSSettings(endpoint: .writer)
        }
        await #expect(throws: DatabaseError.configuration(message: MySQLServerSupport.refusal(greetingVersion: "5.7.12", kind: .auroraMySQL) ?? "")) {
            _ = try await MySQLConnector(appVersion: "test").connect(profile, secrets: server.secrets)
        }
        #expect(!server.events.contains { if case .signIn = $0 { true } else { false } })
    }

    @Test("MariaDB whose greeting looks like MySQL’s (a proxy in front) is refused on the Server Version step once its facts say MariaDB: catches MariaDB let through by a proxy",
          arguments: [["version": "10.11.6-MariaDB"], ["version": "10.11.6", "version_comment": "mariadb.org binary distribution"]])
    func refusedOnTheServerVersionStep(variables: [String: String]) async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.version = "8.0.42"
            settings.variables = variables
        }
        defer { server.stop() }
        let steps = MySQLStepRecorder()
        await #expect(throws: DatabaseError.configuration(message: Self.mariaDBSentence)) {
            _ = try await MySQLConnector(appVersion: "test").test(server.profile(), secrets: server.secrets, progress: steps.progress)
        }
        #expect(steps.last(.connecting)?.outcome == .succeeded && steps.last(.authenticating)?.outcome == .succeeded)
        #expect(steps.last(.serverVersion) == ConnectionTestStep(kind: .serverVersion, outcome: .failed, detail: Self.mariaDBSentence))
        #expect(steps.last(.listingDatabases) == nil)
    }

    @Test("MySQL 9.7 and 26.10 connect and describe themselves by their own numbers: catches 26.10 refused as too old or read as 2.6")
    func newVersionsConnect() async throws {
        for version in ["9.7.4", "26.10.0"] {
            let server = try await ScriptedMySQLServer.start { settings in
                settings.version = version
            }
            let result = try await MySQLConnector(appVersion: "test").test(server.profile(), secrets: server.secrets, progress: { _ in })
            #expect(result.serverDescription == "MySQL \(version)")
            server.stop()
        }
    }
}
