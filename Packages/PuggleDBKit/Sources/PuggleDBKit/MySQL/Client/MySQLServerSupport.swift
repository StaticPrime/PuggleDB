import Foundation

/// Which servers PuggleDB’s MySQL connections work with: MySQL 8.0 and later, and Amazon Aurora MySQL version 3 and 8.4.
/// MariaDB and servers older than MySQL 8.0 (Aurora MySQL version 2 among them) are refused right after their
/// greeting, before PuggleDB signs in, with a sentence that names the server; Test Connection shows it on its
/// Connecting step. A server that hides what it is in its greeting (behind a proxy) is refused once its facts are read,
/// on the Server Version step.
public enum MySQLServerSupport {
    /// The oldest MySQL PuggleDB works with.
    static let oldestVersion = MySQLVersion(major: 8)

    /// The sentence that refuses a server from its greeting’s version text (“5.5.5-10.11.6-MariaDB-log”, “5.7.44-log”),
    /// worded for a connection of `kind`; nil for a server PuggleDB works with, or a version it can’t read.
    public static func refusal(greetingVersion text: String, kind: DatabaseKind) -> String? {
        if text.localizedCaseInsensitiveContains("mariadb") {
            return mariaDB(MySQLVersion(text))
        }
        guard let version = MySQLVersion(text), version < oldestVersion else { return nil }
        return tooOld(version, auroraVersion: nil, isAurora: kind == .auroraMySQL)
    }

    /// The sentence that refuses a server from its facts, read after signing in; nil for a server PuggleDB works with.
    static func refusal(server: MySQLServerInfo, kind: DatabaseKind) -> String? {
        if server.isMariaDB { return mariaDB(server.version) }
        if let major = server.auroraMajorVersion, major < 3 {
            return tooOld(server.version, auroraVersion: server.auroraVersion, isAurora: true)
        }
        guard server.version.major > 0, server.version < oldestVersion else { return nil }
        return tooOld(server.version, auroraVersion: nil, isAurora: server.isAurora || kind == .auroraMySQL)
    }

    /// “This server is MariaDB 11.4.2, which PuggleDB doesn’t support yet. …”
    static func mariaDB(_ version: MySQLVersion?) -> String {
        "This server is MariaDB\(version.map { " \($0)" } ?? ""), which PuggleDB doesn’t support yet. PuggleDB’s MySQL connections work with MySQL 8.0 "
            + "and later and with Amazon Aurora MySQL."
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

/// A server PuggleDB doesn’t work with, found in its greeting before anything was sent; the connection words it for the
/// profile (`MySQLServerSupport.refusal(greetingVersion:kind:)`).
struct MySQLUnsupportedServer: Error, Sendable {
    /// The greeting’s version text: “5.5.5-10.11.6-MariaDB-log”.
    var versionText: String
}
