import AuroraStandIn
import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the MySQL and Aurora suites; add to it rather than writing another.

/// Live tests against the local MySQL test servers (README.md, Tests, sets them up), gated by environment variables; a
/// server that isn’t named is skipped:
///
/// - `PUGGLEDB_LIVE_MYSQL80` and `PUGGLEDB_LIVE_MYSQL84`: `host:port` of MySQL 8.0 and 8.4 set up like Amazon Aurora
///   MySQL 3 and 8.4 (no binary log, the slow log to a table, `admin` with Aurora’s master-user privileges and no
///   SUPER, so `SET GLOBAL` fails with 1227; 8.0 with new accounts on `mysql_native_password` and `local_infile` on,
///   8.4 with TLS required and `local_infile` off);
/// - `PUGGLEDB_LIVE_MYSQL_COMMUNITY80`, `…84`, `…97` and `…2610`: MySQL 8.0, 8.4, 9.7 and 26.10 as a fresh install has
///   them (binary log on, `local_infile` off, the slow and general logs off and to files, TLS offered but optional,
///   `mysql_native_password` loaded on 8.0 only), with `admin` a full administrator (SET GLOBAL works there: put back
///   whatever you change);
/// - `PUGGLEDB_LIVE_MYSQL_USER` (`admin`) and `PUGGLEDB_LIVE_MYSQL_PASSWORD`: the account tests sign in as;
/// - `PUGGLEDB_LIVE_MYSQL_LIMITED_USER` (`puggledb_limited`, same password; community servers only): an ordinary
///   account with every privilege on `pugshop`.* and on the scratch databases, and nothing server-wide;
/// - `PUGGLEDB_LIVE_MYSQL_IAM_USER`: the account the Aurora stand-in passes IAM sign-ins on as (same password);
/// - `PUGGLEDB_LIVE_MYSQL_TLS_CA`: the test CA’s PEM file, which every server’s certificate (for localhost and
///   127.0.0.1) chains to;
/// - `PUGGLEDB_LIVE_AURORA_IDENTITY`: the stand-in’s PKCS #12 identity (password `puggledb`), whose certificate names
///   every fake endpoint.
///
/// **Live suites run on every server the run started**: suites are `.enabled(if: MySQLLive.isAvailable), .inTurns`, and tests take
/// `arguments: MySQLLive.Server.allCases` with `guard MySQLLive.isAvailable(server) else { return }` (or loop over
/// `MySQLLive.servers`). Where an expectation depends on how a server is set up, read its facts (`MySQLLive.facts(of:)`)
/// rather than its name.
///
/// The servers are shared by every suite: work in a scratch database of your own (`withScratchDatabase`), name accounts
/// and other server-level objects `puggledb_t_<name>_…` and remove them before the run ends, and never touch what you
/// didn’t make. Tests run as `admin` unless they test another account, never as root. A test that changes a server-wide
/// setting (only where `admin` may) uses one nothing else reads, holds `MySQLLive.serverSettings` while it does, and puts
/// the old value back in every case. The one exception, `local_infile` (`LiveMySQLLocalFilesTests`), runs with no other
/// live test beside it (`MySQLLiveTurns.alone`).
enum MySQLLive {
    /// The live servers a test can ask for.
    enum Server: String, CaseIterable, Sendable {
        /// MySQL 8.0, set up like Aurora MySQL 3.
        case mysql80
        /// MySQL 8.4, set up like Aurora MySQL 8.4.
        case mysql84
        /// MySQL 8.0 as a fresh install has it.
        case community80
        /// MySQL 8.4 as a fresh install has it.
        case community84
        /// MySQL 9.7 as a fresh install has it.
        case community97
        /// MySQL 26.10 (the innovation release of October 2026) as a fresh install has it.
        case community2610

        /// The variable that holds its `host:port`.
        var variable: String {
            switch self {
            case .mysql80: "PUGGLEDB_LIVE_MYSQL80"
            case .mysql84: "PUGGLEDB_LIVE_MYSQL84"
            case .community80: "PUGGLEDB_LIVE_MYSQL_COMMUNITY80"
            case .community84: "PUGGLEDB_LIVE_MYSQL_COMMUNITY84"
            case .community97: "PUGGLEDB_LIVE_MYSQL_COMMUNITY97"
            case .community2610: "PUGGLEDB_LIVE_MYSQL_COMMUNITY2610"
            }
        }

        /// Set up like Amazon Aurora MySQL, rather than as a fresh install.
        var isAuroraLike: Bool { self == .mysql80 || self == .mysql84 }
    }

    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    /// The account tests sign in as: Aurora’s master user on the Aurora-like servers, a full administrator on the
    /// community ones.
    static var user: String { environment["PUGGLEDB_LIVE_MYSQL_USER"].flatMap { $0.isEmpty ? nil : $0 } ?? "admin" }
    static var password: String? { environment["PUGGLEDB_LIVE_MYSQL_PASSWORD"].flatMap { $0.isEmpty ? nil : $0 } }
    /// The ordinary account of the community servers (every privilege on `pugshop`.* and the scratch databases, nothing
    /// server-wide); its password is `password`.
    static var limitedUser: String? { environment["PUGGLEDB_LIVE_MYSQL_LIMITED_USER"].flatMap { $0.isEmpty ? nil : $0 } }
    /// The account the stand-in passes IAM sign-ins on as; its password is `password`.
    static var iamUser: String? { environment["PUGGLEDB_LIVE_MYSQL_IAM_USER"].flatMap { $0.isEmpty ? nil : $0 } }
    /// The test CA’s certificate file.
    static var caPath: String? { environment["PUGGLEDB_LIVE_MYSQL_TLS_CA"].flatMap { $0.isEmpty ? nil : $0 } }
    /// The test CA’s certificate, read from `caPath`.
    static var caPEM: String? { caPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } }
    /// The stand-in’s identity file.
    static var identityPath: String? { environment["PUGGLEDB_LIVE_AURORA_IDENTITY"].flatMap { $0.isEmpty ? nil : $0 } }
    /// The test identities’ password.
    static let identityPassword = "puggledb"

    /// A server’s `host:port`, when it’s running.
    static func address(of server: Server) -> String? {
        environment[server.variable].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether a server is running and the password is known.
    static func isAvailable(_ server: Server) -> Bool {
        address(of: server) != nil && password != nil
    }

    /// The servers the run started, in `Server`’s order: live tests run on each of them.
    static var servers: [Server] { Server.allCases.filter(isAvailable) }
    /// Whether the run started any server: the trait of every live suite.
    static var isAvailable: Bool { !servers.isEmpty }
    /// Whether the Aurora stand-in can run: the Aurora-like 8.0 server, the IAM account and the identity are known.
    static var isStandInAvailable: Bool { isAvailable(.mysql80) && iamUser != nil && identityPath != nil }

    // MARK: Profiles and sessions

    /// The profile that reaches a live server as a MySQL connection, opening `database` (none when empty), as `user`
    /// (`admin` when nil): TLS that verifies the identity against the test CA when it’s known (else preferred, or
    /// required on the Aurora-like 8.4, which takes only TLS).
    static func profile(for server: Server = .mysql80, database: String = "", user: String? = nil) -> MySQLProfile {
        let (host, port) = hostAndPort(address(of: server) ?? "127.0.0.1:3306")
        var profile = MySQLProfile(name: "Live \(server.rawValue)", host: host, port: port, database: database,
                                   authentication: .password(user: user ?? Self.user))
        if let caPEM, let caPath {
            profile.tlsMode = .verifyIdentity
            profile.certificateAuthorities = .custom(CACertificate(fileName: URL(fileURLWithPath: caPath).lastPathComponent, pem: caPEM))
        } else {
            profile.tlsMode = server == .mysql84 ? .required : .preferred
        }
        return profile
    }

    /// The secrets the live servers’ accounts need.
    static var secrets: ConnectionSecrets { ConnectionSecrets(password: password) }

    /// A session to a live server, opening `database` (none when empty), as `user` (`admin` when nil).
    static func session(for server: Server = .mysql80, database: String = "", user: String? = nil) async throws -> any MySQLSession {
        guard isAvailable(server) else { throw DatabaseError.configuration(message: "\(server.variable) and PUGGLEDB_LIVE_MYSQL_PASSWORD aren’t set.") }
        return try await MySQLConnector(appVersion: "test").connect(profile(for: server, database: database, user: user), secrets: secrets)
    }

    /// A session as the ordinary account (`puggledb_limited`), on a server that has it (the community ones); nil
    /// elsewhere, or when the run doesn’t name the account.
    static func limitedSession(for server: Server, database: String = "") async throws -> (any MySQLSession)? {
        guard !server.isAuroraLike, let limitedUser else { return nil }
        return try await session(for: server, database: database, user: limitedUser)
    }

    // MARK: The servers’ facts

    /// How a live server is set up, as it says itself: what tests expect where servers differ.
    struct Facts: Sendable {
        var version: MySQLVersion
        /// `@@log_bin`: on in a fresh install, off on Aurora (and the Aurora-like servers).
        var logBin: Bool
        /// `@@log_bin_trust_function_creators`: functions may be made without SUPER while the binary log is on.
        var trustsFunctionCreators: Bool
        /// `@@local_infile`.
        var localInfile: Bool
        /// `@@slow_query_log`, `@@general_log` and `@@log_output`.
        var slowLog: Bool
        var generalLog: Bool
        var logOutput: String
        /// `@@require_secure_transport`.
        var requiresSecureTransport: Bool
        /// `mysql_native_password` is loaded and active (8.0 only, in a fresh install).
        var nativePasswordIsActive: Bool
        /// The authentication plug-ins that are active, by name.
        var activePlugins: Set<String>
        /// `admin` holds SYSTEM_VARIABLES_ADMIN or SUPER (on the community servers), so SET GLOBAL works for it.
        var adminChangesGlobals: Bool
        /// The plug-in new accounts get: `default_authentication_plugin` before 8.4, `authentication_policy`’s first
        /// factor from 8.4 (`*` read as caching_sha2_password).
        var defaultPlugin: String

        /// The slow log goes to `mysql.slow_log`, where PuggleDB reads it.
        var slowLogInTable: Bool { slowLog && logOutput.uppercased().contains("TABLE") }
        /// The VECTOR type (MySQL 9.0 and later).
        var hasVector: Bool { version >= MySQLVersion(major: 9) }
        /// Making a stored function needs SUPER here (the binary log is on and its creators aren’t trusted).
        var functionsNeedSuper: Bool { logBin && !trustsFunctionCreators }
    }

    /// A server’s facts, read once per test process.
    static func facts(of server: Server) async throws -> Facts {
        try await FactsCache.shared.facts(of: server)
    }

    /// Reads each server’s facts once; tests that start at the same time wait for the same read.
    private actor FactsCache {
        static let shared = FactsCache()
        private var reads: [Server: Task<Facts, any Error>] = [:]

        func facts(of server: Server) async throws -> Facts {
            if let read = reads[server] { return try await read.value }
            let read = Task { try await MySQLLive.readFacts(of: server) }
            reads[server] = read
            return try await read.value
        }
    }

    private static func readFacts(of server: Server) async throws -> Facts {
        let admin = try await session(for: server)
        do {
            let version = admin.server.version
            let policy = version >= MySQLVersion(major: 8, minor: 4) ? "@@authentication_policy" : "@@default_authentication_plugin"
            let row = try await admin.query("""
                SELECT @@log_bin, @@log_bin_trust_function_creators, @@local_infile, @@slow_query_log, @@general_log, @@log_output,
                @@require_secure_transport, \(policy)
                """, in: "").rows.first ?? []
            func flag(_ index: Int) -> Bool { index < row.count && (row[index] == "1" || row[index]?.uppercased() == "ON") }
            let plugins = try await admin.query("""
                SELECT PLUGIN_NAME FROM information_schema.PLUGINS WHERE PLUGIN_TYPE = 'AUTHENTICATION' AND PLUGIN_STATUS = 'ACTIVE'
                """, in: "").rows.compactMap { $0.first ?? nil }
            let privileges = try await admin.query("""
                SELECT COUNT(*) FROM information_schema.USER_PRIVILEGES
                WHERE GRANTEE = CONCAT('''', SUBSTRING_INDEX(CURRENT_USER(), '@', 1), '''@''', SUBSTRING_INDEX(CURRENT_USER(), '@', -1), '''')
                AND PRIVILEGE_TYPE IN ('SUPER', 'SYSTEM_VARIABLES_ADMIN')
                """, in: "").rows.first?.first ?? nil
            var plugin = (row.count > 7 ? row[7] : nil) ?? ""
            if let first = plugin.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) {
                plugin = first.hasPrefix("*:") ? String(first.dropFirst(2)) : first
            }
            if plugin.isEmpty || plugin == "*" { plugin = "caching_sha2_password" }
            let facts = Facts(version: version, logBin: flag(0), trustsFunctionCreators: flag(1), localInfile: flag(2), slowLog: flag(3),
                              generalLog: flag(4), logOutput: (row.count > 5 ? row[5] : nil) ?? "", requiresSecureTransport: flag(6),
                              nativePasswordIsActive: plugins.contains("mysql_native_password"), activePlugins: Set(plugins),
                              adminChangesGlobals: (Int(privileges ?? "0") ?? 0) > 0, defaultPlugin: plugin)
            await admin.disconnect()
            return facts
        } catch {
            await admin.disconnect()
            throw error
        }
    }

    /// Held by a test while it changes a server-wide setting (on a server whose `admin` may), so two such tests in one
    /// process never overlap. Change only settings nothing else reads, and put the old value back however the test ends.
    static let serverSettings = AsyncGate()

    /// Runs `body` holding `serverSettings`.
    static func changingServerSettings<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        await serverSettings.enter()
        do {
            let result = try await body()
            await serverSettings.leave()
            return result
        } catch {
            await serverSettings.leave()
            throw error
        }
    }

    /// Runs `body` with a database of its own, `puggledb_t_<suite>_<8 hex>`, made for it and always dropped afterwards.
    /// No other database is touched, but the first scratch database a test process makes on a server waits for that
    /// server's leftovers to be swept (`sweepLeftovers`). Server-level statements run with no database (`in: ""`).
    static func withScratchDatabase(_ suite: String, on server: Server = .mysql80, _ body: (any MySQLSession, String) async throws -> Void) async throws {
        await LeftoverSweep.shared.once(on: server)
        let admin = try await session(for: server)
        let name: String
        do {
            name = try await createScratchDatabase(suite, with: admin)
        } catch {
            await admin.disconnect()
            throw error
        }
        do {
            let session = try await session(for: server, database: name)
            do {
                try await body(session, name)
            } catch {
                await session.disconnect()
                throw error
            }
            await session.disconnect()
        } catch {
            try? await drop(name, with: admin)
            await admin.disconnect()
            throw error
        }
        try await drop(name, with: admin)
        await admin.disconnect()
    }

    /// Drops scratch databases (`puggledb_t_…`) made more than six hours ago, which a crashed run left behind. Their
    /// names say when they were made, so nothing made since, and nothing named otherwise, is touched.
    static func sweepLeftovers(on server: Server = .mysql80) async throws {
        let admin = try await session(for: server)
        do {
            let result = try await admin.query("SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'puggledb%'", in: "")
            let cutoff = Date().addingTimeInterval(-6 * 3600)
            for row in result.rows {
                guard let name = row.first ?? nil, let made = scratchDate(name), made < cutoff else { continue }
                try? await drop(name, with: admin)
            }
        } catch {
            await admin.disconnect()
            throw error
        }
        await admin.disconnect()
    }

    /// Sweeps each server's leftovers once per test process, before its first scratch database; suites that start at
    /// the same time wait for the same sweep.
    private actor LeftoverSweep {
        static let shared = LeftoverSweep()
        private var sweeps: [Server: Task<Void, Never>] = [:]

        func once(on server: Server) async {
            if let sweep = sweeps[server] { return await sweep.value }
            let sweep = Task<Void, Never> { _ = try? await MySQLLive.sweepLeftovers(on: server) }
            sweeps[server] = sweep
            await sweep.value
        }
    }

    // MARK: The Aurora stand-in

    /// The stand-in’s configuration for the live servers: `puggledb-test` over MySQL 8.0, and `puggledb-test-84` (when
    /// asked for) over MySQL 8.4; nil unless `isStandInAvailable`.
    static func standInConfiguration(clusters: [AuroraStandInConfiguration.Cluster] = [.puggleDBTest]) -> AuroraStandInConfiguration? {
        guard isStandInAvailable, let password, let iamUser, let identityPath, let address80 = address(of: .mysql80) else { return nil }
        func backend(_ address: String) -> AuroraStandInConfiguration.Backend {
            let (host, port) = hostAndPort(address)
            return AuroraStandInConfiguration.Backend(host: host, port: port, adminUser: user, adminPassword: password, iamUser: iamUser,
                                                      iamPassword: password)
        }
        var clusters = clusters
        for index in clusters.indices where clusters[index].identifier == AuroraStandInConfiguration.Cluster.puggleDBTest84.identifier {
            if let address84 = address(of: .mysql84) { clusters[index].backend = backend(address84) }
        }
        return AuroraStandInConfiguration(backend: backend(address80), identity: .init(pkcs12Path: identityPath, password: identityPassword),
                                          clusters: clusters)
    }

    /// An Aurora profile for one of the stand-in’s endpoint names, trusting the stand-in’s CA, with AWS settings for its
    /// test keys. The host map (`AWSTestHooks.withOverrides(aws:hosts:)` with the stand-in’s endpoints) sends it to the
    /// stand-in.
    static func auroraProfile(host: String, authentication: MySQLAuthentication, caPEM: String,
                              configuration: AuroraStandInConfiguration) -> MySQLProfile {
        var profile = MySQLProfile(name: "Stand-in", kind: .auroraMySQL, host: host, authentication: authentication,
                                   certificateAuthorities: .custom(CACertificate(fileName: "standin-ca.pem", pem: caPEM)))
        profile.aws = MySQLAWSSettings(region: configuration.region, credentials: .accessKey(accessKeyID: configuration.accessKeyID))
        return profile
    }

    /// The secrets a stand-in profile needs: the master user’s password and the test secret access key.
    static func standInSecrets(_ configuration: AuroraStandInConfiguration) -> ConnectionSecrets {
        ConnectionSecrets(password: configuration.backend.adminPassword, awsSecretAccessKey: configuration.secretAccessKey)
    }

    // MARK: Names

    /// `puggledb_t_<suite>_<8 hex>`: the suite’s name in lower case with anything but letters, digits and underscores
    /// made underscores, and the time it was made, in whole seconds since 1970 as eight hex digits, so a sweep knows its
    /// age without asking the server.
    static func scratchName(_ suite: String, at date: Date = Date()) -> String {
        let cleaned = String(suite.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })
        let seconds = UInt32(clamping: Int(date.timeIntervalSince1970))
        return "puggledb_t_" + cleaned.prefix(40) + "_" + String(format: "%08x", seconds)
    }

    /// Whether a name is a scratch database’s, so nothing else is ever dropped.
    static func isScratchName(_ name: String) -> Bool {
        scratchDate(name) != nil
    }

    /// When a scratch database was made, from its name; nil for any other name, or one dated in the future.
    static func scratchDate(_ name: String) -> Date? {
        guard name.hasPrefix("puggledb_t_"), name.count > 20, name.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_") }) else {
            return nil
        }
        let hex = name.suffix(8)
        guard name.dropLast(8).hasSuffix("_"), let seconds = UInt32(hex, radix: 16) else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        return date <= Date().addingTimeInterval(60) ? date : nil
    }

    /// Makes a scratch database, a second later in its name each time the name is taken (1007: another test of the suite
    /// made one in the same second).
    private static func createScratchDatabase(_ suite: String, with admin: any MySQLSession) async throws -> String {
        var date = Date()
        for _ in 0..<30 {
            let name = scratchName(suite, at: date)
            do {
                _ = try await admin.execute("CREATE DATABASE `\(name)`", in: "")
                return name
            } catch let error as any RelationalServerError where error.serverMessage.number == 1007 {
                date.addTimeInterval(1)
            }
        }
        throw DatabaseError.configuration(message: "No scratch database name was free for \(suite).")
    }

    private static func drop(_ name: String, with admin: any MySQLSession) async throws {
        guard isScratchName(name) else { return }
        _ = try await admin.execute("DROP DATABASE IF EXISTS `\(name)`", in: "")
    }

    /// `host:port` (or `[ipv6]:port`) split; a missing port is 3306.
    static func hostAndPort(_ address: String) -> (host: String, port: Int) {
        if address.hasPrefix("["), let close = address.firstIndex(of: "]") {
            let host = String(address[address.index(after: address.startIndex)..<close])
            let rest = address[address.index(after: close)...]
            return (host, rest.hasPrefix(":") ? Int(rest.dropFirst()) ?? MySQLProfile.defaultPort : MySQLProfile.defaultPort)
        }
        guard let colon = address.lastIndex(of: ":") else { return (address, MySQLProfile.defaultPort) }
        return (String(address[..<colon]), Int(address[address.index(after: colon)...]) ?? MySQLProfile.defaultPort)
    }
}

// MARK: - Turns

/// MySQL’s live tests run a few at a time, whichever suite they’re in: all at once they ask a server for more connections
/// than it lets in (`max_connections`, 151 unless set), and refuse one another. The suites’ time limits leave room for the wait.
struct MySQLLiveTurns: SuiteTrait, TestTrait, TestScoping {
    private static let places = 3
    private static let gate = AsyncGate(places: places)

    /// Runs `body` holding every place, so no other live test runs beside it: for a test outside `.inTurns` that changes
    /// a server-wide setting other tests read. The places are asked for together, so tests that ask after it wait.
    static func alone<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<places { group.addTask { await gate.enter() } }
        }
        do {
            let result = try await body()
            for _ in 0..<places { await gate.leave() }
            return result
        } catch {
            for _ in 0..<places { await gate.leave() }
            throw error
        }
    }

    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        await Self.gate.enter()
        do {
            try await function()
        } catch {
            await Self.gate.leave()
            throw error
        }
        await Self.gate.leave()
    }
}

extension Trait where Self == MySQLLiveTurns {
    /// The suite’s tests run a few at a time, with those of every other suite that says so.
    static var inTurns: Self { Self() }
}
