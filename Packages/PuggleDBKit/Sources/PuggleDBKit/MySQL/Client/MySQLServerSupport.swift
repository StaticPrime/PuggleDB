import Foundation

/// Which servers PuggleDB’s MySQL connections work with: MySQL 8.0 and later, and Amazon Aurora MySQL version 3 and 8.4;
/// MariaDB connections work with MariaDB 10.11 and later. MariaDB on a MySQL or Aurora connection, servers older than
/// MySQL 8.0 (Aurora MySQL version 2 among them) and MariaDB older than 10.11 are refused right after their greeting,
/// before PuggleDB signs in, with a sentence that names the server (and the kind of connection to choose in New
/// Connection, when another kind works with it); Test Connection shows it on its Connecting step. A server that hides
/// what it is in its greeting (behind a proxy), and a MySQL server on a MariaDB connection, are refused once its facts
/// are read, on the Server Version step.
public enum MySQLServerSupport {
    /// The oldest MySQL PuggleDB works with.
    static let oldestVersion = MySQLVersion(major: 8)

    /// The sentence that refuses a server from its greeting’s version text (“5.5.5-10.11.6-MariaDB-log”, “5.7.44-log”),
    /// worded for a connection of `kind`; nil for a server PuggleDB works with, or a version it can’t read.
    public static func refusal(greetingVersion text: String, kind: DatabaseKind) -> String? {
        if kind == .mariaDB { return mariaDBConnectionRefusal(greetingVersion: text) }
        if text.localizedCaseInsensitiveContains("mariadb") {
            return mariaDB(MySQLVersion(text), kind: kind)
        }
        guard let version = MySQLVersion(text), version < oldestVersion else { return nil }
        return tooOld(version, auroraVersion: nil, isAurora: kind == .auroraMySQL)
    }

    /// The sentence that refuses a server from its facts, read after signing in; nil for a server PuggleDB works with.
    static func refusal(server: MySQLServerInfo, kind: DatabaseKind) -> String? {
        if kind == .mariaDB { return mariaDBConnectionRefusal(server: server) }
        if server.isMariaDB { return mariaDB(server.version, kind: kind) }
        if let major = server.auroraMajorVersion, major < 3 {
            return tooOld(server.version, auroraVersion: server.auroraVersion, isAurora: true)
        }
        guard server.version.major > 0, server.version < oldestVersion else { return nil }
        return tooOld(server.version, auroraVersion: nil, isAurora: server.isAurora || kind == .auroraMySQL)
    }

    /// “This server is MariaDB 11.4.2, which a MySQL connection doesn’t work with: choose MariaDB in New Connection to connect
    /// to it.”, or for MariaDB older than 10.11 the sentence that says PuggleDB doesn’t support it.
    static func mariaDB(_ version: MySQLVersion?, kind: DatabaseKind) -> String {
        if let version, version.major > 0, version < oldestMariaDBVersion { return mariaDBTooOld(version) }
        let connection = kind == .auroraMySQL ? "an Amazon Aurora MySQL connection" : "a MySQL connection"
        return "This server is MariaDB\(version.map { " \($0)" } ?? ""), which \(connection) doesn’t work with: choose MariaDB in New Connection to connect to it."
    }

    /// “This server is MySQL 5.7.44, which PuggleDB doesn’t support. …”; on an Aurora connection, the Aurora MySQL version
    /// it is (version 2 for MySQL 5.7) and the versions PuggleDB works with.
    static func tooOld(_ version: MySQLVersion, auroraVersion: String?, isAurora: Bool) -> String {
        guard isAurora else {
            return "This server is MySQL \(version), which PuggleDB doesn’t support. PuggleDB’s MySQL connections work with MySQL 8.0 and later and with "
                + "Amazon Aurora MySQL version 3 and 8.4."
        }
        let line = auroraVersion.flatMap { Int($0.prefix { $0.isNumber }) } ?? (version.minor >= 7 ? 2 : 1)
        let detail = auroraVersion.map { "\($0), compatible with MySQL \(version)" } ?? "compatible with MySQL \(version)"
        return "This server is Amazon Aurora MySQL version \(line) (\(detail)), which PuggleDB doesn’t support. PuggleDB works with Aurora MySQL version 3 "
            + "and 8.4; upgrade the cluster to one of them to connect."
    }
}

// MARK: MariaDB connections

extension MySQLServerSupport {
    /// The oldest MariaDB PuggleDB works with.
    static let oldestMariaDBVersion = MySQLVersion(major: 10, minor: 11)

    /// A MariaDB connection’s refusal from the greeting: only MariaDB older than 10.11. A greeting that doesn’t say
    /// MariaDB may be a proxy’s, so the server’s facts decide (`mariaDBConnectionRefusal(server:)`).
    static func mariaDBConnectionRefusal(greetingVersion text: String) -> String? {
        guard text.localizedCaseInsensitiveContains("mariadb"), let version = MySQLVersion(text), version < oldestMariaDBVersion else { return nil }
        return mariaDBTooOld(version)
    }

    /// A MariaDB connection’s refusal from the server’s facts: MariaDB older than 10.11, or a server that isn’t MariaDB
    /// (named with the kind of connection to choose for it); nil when its version can’t be read.
    static func mariaDBConnectionRefusal(server: MySQLServerInfo) -> String? {
        if server.isMariaDB { return server.version < oldestMariaDBVersion ? mariaDBTooOld(server.version) : nil }
        if server.isAurora {
            return "This server is \(server.serverDescription), which a MariaDB connection doesn’t work with: choose Amazon Aurora MySQL in New Connection to connect to it."
        }
        guard server.version.major > 0 else { return nil }
        guard server.version >= oldestVersion else {
            return "This server is MySQL \(server.version), which PuggleDB doesn’t support: PuggleDB works with MySQL 8.0 and later and with MariaDB 10.11 and later."
        }
        return "This server is MySQL \(server.version), which a MariaDB connection doesn’t work with: choose MySQL in New Connection to connect to it."
    }

    /// “This server is MariaDB 10.6.18, which PuggleDB doesn’t support: PuggleDB works with MariaDB 10.11 and later.”
    static func mariaDBTooOld(_ version: MySQLVersion) -> String {
        "This server is MariaDB \(version), which PuggleDB doesn’t support: PuggleDB works with MariaDB 10.11 and later."
    }
}

/// A server PuggleDB doesn’t work with, found in its greeting before anything was sent; the connection words it for the
/// profile (`MySQLServerSupport.refusal(greetingVersion:kind:)`).
struct MySQLUnsupportedServer: Error, Sendable {
    /// The greeting’s version text: “5.5.5-10.11.6-MariaDB-log”.
    var versionText: String
}
