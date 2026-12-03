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
    /// before that, what the saved connection says it is. Aurora's own parts (the cluster, failover, the badge) show
    /// only when it is.
    var isAurora: Bool { mySQLServerInfo?.isAurora ?? (kind == .auroraMySQL) }

    /// Whether it's saved as a MySQL connection (as saved now), which has no AWS settings or Aurora sign-ins: on an
    /// Aurora server, Aurora's actions that need AWS keys or Aurora's sign-ins say so and offer to make it an Amazon
    /// Aurora MySQL connection (`AuroraConnectionSettings`); the badge and the topology need neither.
    var isSavedAsMySQL: Bool { currentMySQLProfile?.kind == .mySQL }

    /// The connection's AWS settings (region, keys, the cluster it was made from) as saved now, for AWS's own actions;
    /// nil for a MySQL connection, which has none. While the settings saved now are for another host than the one it
    /// connected with (Edit Connection chose another cluster), they're that host's, with the keys as saved now, so Fail
    /// Over… and Reboot Instance… act on the cluster the window shows.
    var awsSettings: MySQLAWSSettings? {
        guard let current = currentMySQLProfile, let aws = current.aws else { return nil }
        guard let connected = mySQLProfile, var kept = connected.aws, connected.host.caseInsensitiveCompare(current.host) != .orderedSame else { return aws }
        kept.credentials = aws.credentials
        return kept
    }

    /// The AWS keys the connection's settings say to use, from the keychain or the environment: for the cluster's
    /// actions (its details, a failover, a reboot). Throws a sentence saying what's missing; for a MySQL connection,
    /// that it's one, and to make it an Amazon Aurora MySQL connection.
    func awsCredentials() async throws -> (credentials: AWSCredentials, region: String) {
        guard let aws = awsSettings else {
            if isSavedAsMySQL { throw DatabaseError.configuration(message: AuroraConnectionSettings.noKeysSentence(name)) }
            throw DatabaseError.configuration(message: "“\(name)” has no AWS settings. Add its region and AWS keys in its connection settings.")
        }
        let secrets = try await workspace?.app?.library.secrets(for: id) ?? ConnectionSecrets()
        return (try aws.resolveCredentials(secrets: secrets), aws.region)
    }
}
