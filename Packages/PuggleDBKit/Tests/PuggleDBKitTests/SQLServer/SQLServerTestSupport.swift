import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the SQL Server suites; add to it rather than writing another.

/// Live tests against real SQL Servers, gated by environment variables (each suite:
/// `.enabled(if: SQLServerLive.isAvailable), .oneAtATime`). They need these variables, naming servers the tests can reach,
/// and the `sa` login’s password (the README describes setting the servers up in Docker); a suite whose server isn’t named
/// skips:
///
/// - `PUGGLEDB_LIVE_SQLSERVER`: `host:port` of SQL Server 2022, encrypted with its own self-signed certificate;
/// - `PUGGLEDB_LIVE_SQLSERVER_2025`: `host:port` of SQL Server 2025, likewise;
/// - `PUGGLEDB_LIVE_SQLSERVER_TLS`: `host:port` of a server that forces encryption, with a certificate from a test CA;
/// - `PUGGLEDB_LIVE_SQLSERVER_STRICT`: `host:port` of a server that takes only strict encryption (TDS 8.0);
/// - `PUGGLEDB_LIVE_SQLSERVER_TLS_CA`: the test CA’s PEM file, for the last two;
/// - `PUGGLEDB_LIVE_SQLSERVER_USER` (`sa` when unset) and `PUGGLEDB_LIVE_SQLSERVER_PASSWORD`.
///
/// The servers are shared by every suite: work in a scratch database of your own (`withScratchDatabase`), name anything
/// server-level you make `puggledb_t_…` and remove it, put server settings back, and never touch what you didn’t make.
enum SQLServerLive {
    /// The live servers a test can ask for.
    enum Server: String, CaseIterable, Sendable {
        /// SQL Server 2022, self-signed certificate.
        case sql2022
        /// SQL Server 2025, self-signed certificate.
        case sql2025
        /// Forced encryption, with the test CA’s certificate.
        case tls
        /// Strict encryption only (TDS 8.0), with the test CA’s certificate.
        case strict

        /// The variable that holds its `host:port`.
        var variable: String {
            switch self {
            case .sql2022: "PUGGLEDB_LIVE_SQLSERVER"
            case .sql2025: "PUGGLEDB_LIVE_SQLSERVER_2025"
            case .tls: "PUGGLEDB_LIVE_SQLSERVER_TLS"
            case .strict: "PUGGLEDB_LIVE_SQLSERVER_STRICT"
            }
        }
    }

    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    /// The login every live server takes.
    static var user: String { environment["PUGGLEDB_LIVE_SQLSERVER_USER"] ?? "sa" }
    static var password: String? { environment["PUGGLEDB_LIVE_SQLSERVER_PASSWORD"] }
    /// The test CA’s certificate file, for the TLS and strict servers.
    static var caPath: String? { environment["PUGGLEDB_LIVE_SQLSERVER_TLS_CA"] }

    /// A server’s `host:port`, when it’s running.
    static func address(of server: Server) -> String? {
        environment[server.variable].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether a server is running and the password is known (the TLS and strict servers also need the CA).
    static func isAvailable(_ server: Server) -> Bool {
        guard address(of: server) != nil, password != nil else { return false }
        return server == .sql2022 || server == .sql2025 || caPath != nil
    }

    static var isAvailable: Bool { isAvailable(.sql2022) }
    static var is2025Available: Bool { isAvailable(.sql2025) }
    static var isTLSAvailable: Bool { isAvailable(.tls) }
    static var isStrictAvailable: Bool { isAvailable(.strict) }

    /// The profile that reaches a live server, opening `database` (the login’s default when empty).
    static func profile(for server: Server = .sql2022, database: String = "") -> SQLServerProfile {
        let (host, port) = hostAndPort(address(of: server) ?? "127.0.0.1:1433")
        var profile = SQLServerProfile(name: "Live \(server.rawValue)", host: host, port: port, database: database, authentication: .sqlLogin(user: user))
        switch server {
        case .sql2022, .sql2025:
            profile.encryption = .mandatory
            profile.trustServerCertificate = true
        case .tls, .strict:
            profile.encryption = server == .strict ? .strict : .mandatory
            if let caPath, let pem = try? String(contentsOfFile: caPath, encoding: .utf8) {
                profile.tls.caCertificate = CACertificate(fileName: URL(fileURLWithPath: caPath).lastPathComponent, pem: pem)
            }
        }
        return profile
    }

    /// The secrets the live servers' login needs.
    static var secrets: ConnectionSecrets { ConnectionSecrets(password: password) }

    /// A session to a live server, opening `database` (the login’s default when empty).
    static func session(for server: Server = .sql2022, database: String = "") async throws -> any SQLServerSession {
        guard isAvailable(server) else { throw DatabaseError.configuration(message: "\(server.variable) and PUGGLEDB_LIVE_SQLSERVER_PASSWORD aren’t set.") }
        return try await SQLServerConnector(appVersion: "test").connect(profile(for: server, database: database), secrets: secrets)
    }

    /// Runs `body` with a database of its own, `puggledb_t_<suite>_<8 hex>`, made for it and always dropped afterwards
    /// (other connections to it closed first with SINGLE_USER WITH ROLLBACK IMMEDIATE). No other database is touched.
    static func withScratchDatabase(_ suite: String, on server: Server = .sql2022,
                                    _ body: (any SQLServerSession, String) async throws -> Void) async throws {
        let name = scratchName(suite)
        let admin = try await session(for: server, database: "master")
        _ = try await admin.execute("CREATE DATABASE [\(name)]", in: "master")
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

    /// Drops scratch databases (`puggledb_t_…`) made more than six hours ago, which a crashed run left behind.
    static func sweepLeftovers(on server: Server = .sql2022) async throws {
        let admin = try await session(for: server, database: "master")
        let result = try await admin.query("""
            SELECT name FROM sys.databases
            WHERE name LIKE N'puggledb[_]t[_]%' AND create_date < DATEADD(hour, -6, SYSDATETIME())
            """, in: "master")
        for row in result.rows {
            guard let name = row.first ?? nil, isScratchName(name) else { continue }
            try? await drop(name, with: admin)
        }
        await admin.disconnect()
    }

    // MARK: Names

    /// `puggledb_t_<suite>_<8 hex>`, the suite’s name in lower case with anything but letters, digits and underscores
    /// made underscores.
    static func scratchName(_ suite: String) -> String {
        let cleaned = String(suite.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        return "puggledb_t_" + cleaned.prefix(40) + "_" + hex
    }

    /// Whether a name is a scratch database’s, so nothing else is ever dropped.
    static func isScratchName(_ name: String) -> Bool {
        name.hasPrefix("puggledb_t_") && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    private static func drop(_ name: String, with admin: any SQLServerSession) async throws {
        guard isScratchName(name) else { return }
        // Other suites make and drop databases at the same time, so the drop can be a deadlock’s victim; the server says
        // to run it again, and running it again is harmless.
        try await SQLServerDeadlockRetry.retrying("", repeatable: true) {
            _ = try await admin.execute("""
                IF DB_ID(N'\(name)') IS NOT NULL
                BEGIN
                    ALTER DATABASE [\(name)] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
                    DROP DATABASE [\(name)];
                END
                """, in: "master")
        }
    }

    /// `host:port` (or `[ipv6]:port`) split; a missing port is 1433.
    static func hostAndPort(_ address: String) -> (host: String, port: Int) {
        if address.hasPrefix("["), let close = address.firstIndex(of: "]") {
            let host = String(address[address.index(after: address.startIndex)..<close])
            let rest = address[address.index(after: close)...]
            return (host, rest.hasPrefix(":") ? Int(rest.dropFirst()) ?? SQLServerProfile.defaultPort : SQLServerProfile.defaultPort)
        }
        guard let colon = address.lastIndex(of: ":") else { return (address, SQLServerProfile.defaultPort) }
        return (String(address[..<colon]), Int(address[address.index(after: colon)...]) ?? SQLServerProfile.defaultPort)
    }
}

// MARK: - Turns

/// SQL Server’s live tests run one at a time, whichever suite they’re in: they share what belongs to the whole server
/// (event sessions, the error log, Agent’s history, the plan cache, the session numbers of connections that ended), so
/// beside one another they fail each other. The suites’ time limits leave room for the wait.
struct SQLServerLiveTurns: SuiteTrait, TestTrait, TestScoping {
    private static let gate = AsyncGate()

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

extension Trait where Self == SQLServerLiveTurns {
    /// The suite’s tests run one at a time, and not beside those of any other suite that says so.
    static var oneAtATime: Self { Self() }
}
