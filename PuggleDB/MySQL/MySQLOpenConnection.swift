import Foundation
import PuggleDBKit

/// MySQL's facts about a connection in a MySQL window, for MySQL's own areas: the session as MySQL's, the saved
/// settings, what the server said about itself, and whether it's Amazon Aurora.
extension RelationalOpenConnection {
    /// The session, as MySQL's (with its server's facts, Aurora's, and its own kind of connection); nil until connected,
    /// and for other kinds.
    var mySQLSession: (any MySQLSession)? { session as? any MySQLSession }

    /// The saved Amazon Aurora MySQL or MySQL settings; nil for other kinds.
    var mySQLProfile: MySQLProfile? { saved.mySQL }

    /// What the server said about itself once connected: its version, flavor, user and flags.
    var mySQLServerInfo: MySQLServerInfo? { mySQLSession?.server }

    /// Whether the server is Amazon Aurora MySQL: once connected, what the server says (`@@aurora_version` answers);
    /// before that, what the saved connection says it is. Aurora's own parts (the cluster, failover, the badge) show
    /// only when it is.
    var isAurora: Bool { mySQLServerInfo?.isAurora ?? (kind == .auroraMySQL) }

    /// The connection's AWS settings (region, keys, the cluster it was made from), for AWS's own actions; nil for a MySQL
    /// connection without them.
    var awsSettings: MySQLAWSSettings? { mySQLProfile?.aws }

    /// The AWS keys the connection's settings say to use, from the keychain or the environment: for the cluster's
    /// actions (its details, a failover, a reboot). Throws a sentence saying what's missing.
    func awsCredentials() async throws -> (credentials: AWSCredentials, region: String) {
        guard let aws = awsSettings else {
            throw DatabaseError.configuration(message: "“\(name)” has no AWS settings. Add its region and AWS keys in its connection settings.")
        }
        let secrets = try await workspace?.app?.library.secrets(for: id) ?? ConnectionSecrets()
        return (try aws.resolveCredentials(secrets: secrets), aws.region)
    }
}
