import Foundation
import PuggleDBKit

/// MySQL's facts about a connection in a MySQL window, for MySQL's own areas: the session as MySQL's, the saved
/// settings, what the server said about itself, and whether it's Amazon Aurora.
extension RelationalOpenConnection {
    /// The session, as MySQL's (with its server's facts, Aurora's, and its own kind of connection); nil until connected,
    /// and for other kinds.
    var mySQLSession: (any MySQLSession)? { session as? any MySQLSession }

    /// The saved Amazon Aurora MySQL or MySQL settings it connected with; nil for other kinds.
    var mySQLProfile: MySQLProfile? { saved.mySQL }

    /// The settings as saved now: the library's, which Edit Connection may have changed since it connected (AWS keys
    /// added, a MySQL connection made an Amazon Aurora MySQL one), else those it connected with. Aurora's AWS actions go
    /// by these; the session keeps what it connected with.
    var currentMySQLProfile: MySQLProfile? { workspace?.app?.library[id]?.mySQL ?? mySQLProfile }

    /// What the server said about itself once connected: its version, flavor, user and flags.
    var mySQLServerInfo: MySQLServerInfo? { mySQLSession?.server }

    /// Whether the server is Amazon Aurora MySQL: once connected, what the server says (`@@aurora_version` answers);
    /// before that, what the saved connection says it is, or, while a lost connection connects again, what its server
    /// said last (a MySQL connection whose server is Aurora stays Aurora's, so the window follows it through a failover
    /// and keeps Aurora's commands). Aurora's own parts (the cluster, failover, the badge) show only when it is.
    var isAurora: Bool { mySQLServerInfo?.isAurora ?? (lastMySQLServer.wasAurora || kind == .auroraMySQL) }

    /// Whether the connection is a MariaDB one: once connected, what the server says; before that, what the saved
    /// connection says it is (a MariaDB connection reaches only MariaDB, and MariaDB only through one).
    var isMariaDB: Bool { mySQLServerInfo?.isMariaDB ?? (kind == .mariaDB) }

    /// The server's name for sentences: "MariaDB" for a MariaDB connection, else "MySQL" (Aurora's say MySQL too).
    var mySQLServerName: String { isMariaDB ? "MariaDB" : "MySQL" }

    /// Remembers what the server said it is, for the time the connection is lost (the window's follower tells it each
    /// time the connection connects). It's let go of when the connection disconnects or its settings change.
    func noteMySQLServer(_ server: MySQLServerInfo) {
        lastMySQLServer.wasAurora = server.isAurora
    }

    /// What the server said it is when the connection last connected.
    private var lastMySQLServer: MySQLLastServer { areaState("mysql.lastServer") { MySQLLastServer() } }

    /// Whether it's saved as a MySQL connection (as saved now), which has no AWS settings or Aurora sign-ins: on an
    /// Aurora server, Aurora's actions that need AWS keys or Aurora's sign-ins say so and offer to make it an Amazon
    /// Aurora MySQL connection (`AuroraConnectionSettings`); the badge and the topology need neither.
    var isSavedAsMySQL: Bool { currentMySQLProfile?.kind == .mySQL }

    /// The connection's AWS settings (region, keys, the cluster it was made from) as saved now, for AWS's own actions;
    /// nil for a MySQL connection, which has none. While the settings saved now are for another host than the one it
    /// connected with (Edit Connection chose another cluster), they're that host's, with the keys as saved now, so Fail
    /// Over… and Reboot Instance… act on the cluster the window shows.
    var awsSettings: MySQLAWSSettings? { awsSettings(savedNow: currentMySQLProfile) }

    /// `awsSettings`, with `current` as the settings saved now.
    private func awsSettings(savedNow current: MySQLProfile?) -> MySQLAWSSettings? {
        guard let current, let aws = current.aws else { return nil }
        guard let connected = mySQLProfile, var kept = connected.aws, connected.host.caseInsensitiveCompare(current.host) != .orderedSame else { return aws }
        kept.credentials = aws.credentials
        return kept
    }

    /// The AWS keys the connection's settings say to use, from the keychain or the environment: for the cluster's
    /// actions (its details, a failover, a reboot). The settings and the keychain's secrets are read together, a save
    /// under way waited for, so an access key ID never goes with another's secret. Throws a sentence saying what's
    /// missing; for a MySQL connection, that it's one, and to make it an Amazon Aurora MySQL connection.
    func awsCredentials() async throws -> (credentials: AWSCredentials, region: String) {
        var aws = awsSettings
        var secrets = ConnectionSecrets()
        if aws != nil, let library = workspace?.app?.library {
            let now = try await library.settingsAndSecrets(for: id)
            (aws, secrets) = (awsSettings(savedNow: now.saved?.mySQL ?? mySQLProfile), now.secrets)
        }
        guard let aws else {
            if isSavedAsMySQL { throw DatabaseError.configuration(message: AuroraConnectionSettings.noKeysSentence(name)) }
            throw DatabaseError.configuration(message: "“\(name)” has no AWS settings. Add its region and AWS keys in its connection settings.")
        }
        return (try aws.resolveCredentials(secrets: secrets), aws.region)
    }
}

/// What a MySQL connection's server said it is when the connection last connected, kept with the connection while it's
/// open (`RelationalOpenConnection.areaState`).
final class MySQLLastServer {
    /// Its server said it's Amazon Aurora MySQL.
    var wasAurora = false
}
