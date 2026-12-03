import Foundation

/// Amazon RDS for MySQL: a MySQL server that Amazon RDS manages (Amazon Aurora, which it manages too, is
/// `MySQLServerInfo.isAurora`). No account on it has SUPER or SYSTEM_VARIABLES_ADMIN, or can be granted them: its global
/// settings change in the instance’s DB parameter group, and its log tables rotate with RDS’s own procedures.
public enum MySQLAmazonRDS {
    typealias Admin = MySQLServerAdmin

    /// Whether the server is Amazon RDS for MySQL: the host connected to is an Amazon RDS name, or the server has RDS’s own
    /// account, `rdsadmin` (which shows it behind a tunnel or a name of one’s own, to an account that may read accounts).
    /// False for Amazon Aurora.
    public static func manages(session: any MySQLSession) async throws -> Bool {
        if session.server.isAurora { return false }
        if isHost(session.profile.host) { return true }
        do {
            return try await !Admin.rows("SELECT 1 AS found FROM mysql.user WHERE User = 'rdsadmin' LIMIT 1", session: session).isEmpty
        } catch let error as any RelationalServerError where error.serverMessage.number.map(Admin.privilegeErrors.contains) == true {
            return false
        }
    }

    /// Where an instance’s global settings change.
    static let parameterGroup = "the instance’s DB parameter group"

    /// The privileges no account has or can be granted there.
    static let neverGranted: Set<String> = ["SUPER", "SYSTEM_VARIABLES_ADMIN"]

    /// Whether a host’s name is Amazon RDS’s.
    static func isHost(_ host: String) -> Bool { RDSAuthToken.region(fromHost: host) != nil }

    /// The sentence for a global setting that can’t be changed with SET on Amazon RDS: where to change it instead.
    static func settingAdvice(_ name: String) -> String {
        "Amazon RDS doesn’t let anyone change global settings with SET GLOBAL or SET PERSIST. Change \(name) in \(parameterGroup) in Amazon RDS; settings that aren’t dynamic take effect after the instance reboots."
    }
}
