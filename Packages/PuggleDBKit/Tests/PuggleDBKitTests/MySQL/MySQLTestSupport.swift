import AuroraStandIn
import Foundation
@testable import PuggleDBKit

// Shared by the MySQL and Aurora suites; add to it rather than writing another.

/// Live tests against the local MySQL test servers, which are set up like Aurora, gated by environment variables (each
/// suite: `.enabled(if: MySQLLive.isAvailable)`). `live-run.sh` starts the servers and sets these; a suite whose server
/// isn’t named skips:
///
/// - `PUGGLEDB_LIVE_MYSQL80`: `host:port` of MySQL 8.0, set up like Aurora MySQL 3 (TLS offered but optional, new
///   accounts on `mysql_native_password`, `local_infile` on);
/// - `PUGGLEDB_LIVE_MYSQL84`: `host:port` of MySQL 8.4, set up like Aurora MySQL 8.4 (TLS 1.2 or 1.3 required,
///   `caching_sha2_password`, `local_infile` off);
/// - `PUGGLEDB_LIVE_MYSQL_USER` (`admin`) and `PUGGLEDB_LIVE_MYSQL_PASSWORD`: the account with Aurora’s master-user
///   privileges, so `SET GLOBAL` fails with 1227 as it does on Aurora;
/// - `PUGGLEDB_LIVE_MYSQL_IAM_USER`: the account the Aurora stand-in passes IAM sign-ins on as (same password);
/// - `PUGGLEDB_LIVE_MYSQL_TLS_CA`: the test CA’s PEM file, which both servers’ certificates (for localhost and
///   127.0.0.1) chain to;
/// - `PUGGLEDB_LIVE_AURORA_IDENTITY`: the stand-in’s PKCS #12 identity (password `puggledb`), whose certificate names
///   every fake endpoint.
///
/// The servers are shared by every suite: work in a scratch database of your own (`withScratchDatabase`), name accounts
/// and other server-level objects `puggledb_t_<name>_…` and remove them before the run ends, and never touch what you
/// didn’t make. Tests run as `admin` unless they test another account, never as root. The helpers call the real client,
/// so until it’s built only live suites (which skip without the variables) may use them.
enum MySQLLive {
    /// The live servers a test can ask for.
    enum Server: String, CaseIterable, Sendable {
        /// MySQL 8.0, like Aurora MySQL 3.
        case mysql80
        /// MySQL 8.4, like Aurora MySQL 8.4.
        case mysql84

        /// The variable that holds its `host:port`.
        var variable: String {
            switch self {
            case .mysql80: "PUGGLEDB_LIVE_MYSQL80"
            case .mysql84: "PUGGLEDB_LIVE_MYSQL84"
            }
        }
    }

    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    /// The account every live server takes: Aurora’s master user.
    static var user: String { environment["PUGGLEDB_LIVE_MYSQL_USER"].flatMap { $0.isEmpty ? nil : $0 } ?? "admin" }
    static var password: String? { environment["PUGGLEDB_LIVE_MYSQL_PASSWORD"].flatMap { $0.isEmpty ? nil : $0 } }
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

    static var isAvailable: Bool { isAvailable(.mysql80) }
    static var is84Available: Bool { isAvailable(.mysql84) }
    /// Whether the Aurora stand-in can run: the 8.0 server, the IAM account and the identity are known.
    static var isStandInAvailable: Bool { isAvailable && iamUser != nil && identityPath != nil }

    // MARK: Profiles and sessions

    /// The profile that reaches a live server as a MySQL connection, opening `database` (none when empty), as `user`
    /// (the master user when nil): TLS that verifies the identity against the test CA when it’s known (else preferred,
    /// or required on 8.4).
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

    /// A session to a live server, opening `database` (none when empty).
    static func session(for server: Server = .mysql80, database: String = "") async throws -> any MySQLSession {
        guard isAvailable(server) else { throw DatabaseError.configuration(message: "\(server.variable) and PUGGLEDB_LIVE_MYSQL_PASSWORD aren’t set.") }
        return try await MySQLConnector(appVersion: "test").connect(profile(for: server, database: database), secrets: secrets)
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
