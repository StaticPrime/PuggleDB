import Foundation

/// Amazon RDS for MySQL: a MySQL server that Amazon RDS manages (Amazon Aurora, which it manages too, is
/// `MySQLServerInfo.isAurora`). No account on it has SUPER, SYSTEM_VARIABLES_ADMIN or CONNECTION_ADMIN, or can be granted
/// them: its global settings change in the instance’s DB parameter group, and other accounts’ connections end and its log
/// tables rotate with RDS’s own procedures.
public enum MySQLAmazonRDS {
    /// Whether the server is Amazon RDS for MySQL: the host connected to is an Amazon RDS name, or the server said so as
    /// PuggleDB signed in (`MySQLServerInfo.isAmazonRDS`, which also finds it behind a tunnel or a name of one’s own). False
    /// for Amazon Aurora. Asks the server nothing.
    public static func manages(session: any MySQLSession) -> Bool {
        !session.server.isAurora && (session.server.isAmazonRDS || isHost(session.profile.host))
    }

    /// Whether a server says it’s Amazon RDS’s by where it keeps its data (`@@datadir`, on RDS’s data volume, `/rdsdbdata/`)
    /// or its programs (`@@basedir`, under `/rdsdbbin/`): variables every account may read, which the facts read as it
    /// signs in. Aurora keeps them there too, so its own facts come first.
    static func reportsItself(dataDirectory: String?, baseDirectory: String?) -> Bool {
        dataDirectory?.hasPrefix("/rdsdbdata/") == true || baseDirectory?.hasPrefix("/rdsdbbin/") == true
    }

    /// Where an instance’s global settings change.
    static let parameterGroup = "the instance’s DB parameter group"

    /// The privileges no account has or can be granted there.
    static let neverGranted: Set<String> = ["SUPER", "SYSTEM_VARIABLES_ADMIN", "CONNECTION_ADMIN"]

    /// Whether a host’s name is Amazon RDS’s.
    static func isHost(_ host: String) -> Bool { RDSAuthToken.region(fromHost: host) != nil }

    /// The sentence for a global setting that can’t be changed with SET on Amazon RDS: where to change it instead.
    static func settingAdvice(_ name: String) -> String {
        "Amazon RDS doesn’t let anyone change global settings with SET GLOBAL or SET PERSIST. Change \(name) in \(parameterGroup) in Amazon RDS; settings that aren’t dynamic take effect after the instance reboots."
    }
}
