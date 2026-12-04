import Foundation
import Testing
@testable import PuggleDBKit

/// The live MariaDB servers a run started (`maria-run.sh`): MariaDB 10.11 with the test CA’s certificate, and 12.3 with
/// the self-signed certificate MariaDB makes for itself. Live tests skip unless their server’s variable is set.
enum MariaDBClientLive {
    enum Server: String, CaseIterable, Sendable, CustomStringConvertible {
        case maria1011, maria123

        var variable: String {
            switch self {
            case .maria1011: "PUGGLEDB_LIVE_MARIADB1011"
            case .maria123: "PUGGLEDB_LIVE_MARIADB123"
            }
        }

        /// Its certificate is the test CA’s (10.11); 12.3’s is the one it made for itself.
        var hasTestCertificate: Bool { self == .maria1011 }
        /// The parsec account exists only on 12.3.
        var hasParsec: Bool { self == .maria123 }
        var description: String { rawValue }
    }

    static let environment = ProcessInfo.processInfo.environment

    private static func value(_ name: String) -> String? {
        environment[name].flatMap { $0.isEmpty ? nil : $0 }
    }

    static var servers: [Server] { Server.allCases.filter { address($0) != nil } }
    static var hasServers: Bool { !servers.isEmpty }

    static func address(_ server: Server) -> HostAddress? {
        value(server.variable).flatMap { HostAddress(hostPort: $0) }
    }

    static var user: String { value("PUGGLEDB_LIVE_MARIADB_USER") ?? "admin" }
    static var password: String { value("PUGGLEDB_LIVE_MARIADB_PASSWORD") ?? "" }
    static var rootPassword: String { value("PUGGLEDB_LIVE_MARIADB_ROOT_PASSWORD") ?? "" }
    static var limitedUser: String { value("PUGGLEDB_LIVE_MARIADB_LIMITED_USER") ?? "puggledb_limited" }
    static var ed25519User: String { value("PUGGLEDB_LIVE_MARIADB_ED25519_USER") ?? "puggledb_ed25519" }
    static var parsecUser: String { value("PUGGLEDB_LIVE_MARIADB_PARSEC_USER") ?? "puggledb_parsec" }
    static var testCA: CACertificate? { value("PUGGLEDB_LIVE_MARIADB_TLS_CA").flatMap { try? Live.pem(at: $0) } }

    static var secrets: ConnectionSecrets { ConnectionSecrets(password: password) }
    static let connector = MySQLConnector(appVersion: "test")

    /// A MariaDB connection to `server` as `user` (the admin account by default) with `tlsMode` (Preferred by default),
    /// checking certificates against `authorities` (the Mac’s by default).
    static func profile(_ server: Server, user: String? = nil, tlsMode: MySQLTLSMode = .preferred, kind: DatabaseKind = .mariaDB,
                        authorities: MySQLCertificateAuthorities = .system, isReadOnly: Bool = false) -> MySQLProfile {
        let address = address(server) ?? HostAddress(host: "127.0.0.1", port: MySQLProfile.defaultPort)
        return MySQLProfile(name: "Live \(server)", kind: kind, host: address.host, port: address.port, authentication: .password(user: user ?? Self.user),
                            tlsMode: tlsMode, certificateAuthorities: authorities, isReadOnly: isReadOnly)
    }

    /// `puggledb_t_client_<suite>_<8 hex>`: a scratch database’s name, with the time it was made.
    static func scratchName(_ suite: String) -> String {
        "puggledb_t_client_\(suite)_" + String(format: "%08x", UInt32(Date().timeIntervalSince1970))
    }

    /// Runs `body` with a scratch database made on `server` with the admin account, dropped again after, as are any
    /// these suites left behind (live runs take turns, so none is in use).
    static func withScratchDatabase(_ suite: String, on server: Server, _ body: (any MySQLSession, String) async throws -> Void) async throws {
        let session = try await Self.session(server)
        func drop(_ name: String) async throws {
            _ = try await session.execute("SET STATEMENT lock_wait_timeout = 30 FOR DROP DATABASE IF EXISTS `\(name)`", in: "")
        }
        for row in try await session.query(#"SHOW DATABASES LIKE 'puggledb\_t\_client\_%'"#, in: "").rows {
            if let name = row.first ?? nil { try await drop(name) }
        }
        let database = scratchName(suite)
        do {
            _ = try await session.execute("CREATE DATABASE \(database)", in: "")
            try await body(session, database)
        } catch {
            try? await drop(database)
            await session.disconnect()
            throw error
        }
        try await drop(database)
        await session.disconnect()
    }

    /// A signed-in MariaDB session to `server`.
    static func session(_ server: Server, user: String? = nil, tlsMode: MySQLTLSMode = .preferred) async throws -> any MySQLSession {
        try await connector.connect(profile(server, user: user, tlsMode: tlsMode), secrets: secrets)
    }

    /// The sentence a connect fails with, or nil when it connects (the session is closed again).
    static func refusal(_ profile: MySQLProfile, password: String? = nil) async -> String? {
        do {
            let session = try await connector.connect(profile, secrets: ConnectionSecrets(password: password ?? Self.password))
            await session.disconnect()
            return nil
        } catch let error as DatabaseError {
            return error.errorDescription ?? "\(error)"
        } catch {
            return "\(error)"
        }
    }
}
