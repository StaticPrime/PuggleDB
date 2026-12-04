import Foundation

/// What MariaDB’s administration shares: its own version gates (`MySQLServerInfo.version` is MariaDB’s own number, so
/// MySQL’s gates never hold for it), how it writes role names, and the sentences for what it keeps elsewhere than MySQL
/// does. Amazon RDS for MariaDB (`MySQLServerInfo.isAmazonRDS`) changes global settings in the instance’s DB parameter
/// group, and its master user has no SUPER.
enum MariaDBAdmin {
    typealias Admin = MySQLServerAdmin

    /// Whether the server is MariaDB at least this version.
    static func isAtLeast(_ server: MySQLServerInfo, _ major: Int, _ minor: Int, _ patch: Int = 0) -> Bool {
        server.isMariaDB && server.version >= MySQLVersion(major: major, minor: minor, patch: patch)
    }

    /// An account as MariaDB’s statements name it: a role (an account without a host) by its name alone, `` `editors` ``;
    /// a user as `` `jane`@`%` ``.
    static func sqlName(_ name: MySQLAccountName) -> String {
        name.host.isEmpty ? Admin.quote(name.user) : name.sqlName
    }

    /// An account as a list shows it: a role by its name alone, a user as `jane@%`.
    static func description(_ name: MySQLAccountName) -> String {
        name.host.isEmpty ? name.user : name.description
    }

    /// Why a Performance Schema feature can’t be read on MariaDB with the Performance Schema off (MariaDB’s default): it
    /// turns on only as the server starts.
    static func performanceSchemaOff(_ what: String, server: MySQLServerInfo) -> String {
        if server.isAmazonRDS {
            return "The Performance Schema is off on this instance, so \(what) can’t be read. Turn performance_schema on in \(MySQLAmazonRDS.parameterGroup) "
                + "in Amazon RDS, then reboot the instance."
        }
        return "The Performance Schema is off on this server, so \(what) can’t be read. MariaDB starts with it off: set performance_schema=ON in the "
            + "server’s option file, then restart the server."
    }

    /// The sentence for a global setting nobody can change with SET GLOBAL on Amazon RDS for MariaDB.
    static func rdsSettingAdvice(_ name: String) -> String {
        "Amazon RDS doesn’t let anyone change global settings with SET GLOBAL. Change \(name) in \(MySQLAmazonRDS.parameterGroup) in Amazon RDS; "
            + "settings that aren’t dynamic take effect after the instance reboots."
    }

    /// The sentence for a SET GLOBAL the server refuses for want of a privilege: MariaDB checks SUPER for most settings,
    /// and a privilege of their own for some (BINLOG ADMIN for the binary log’s, CONNECTION ADMIN for connections’…).
    static func setGlobalAdvice(_ name: String, server: MySQLServerInfo) -> String {
        if server.isAmazonRDS { return rdsSettingAdvice(name) }
        return "Changing global settings needs SUPER (or, for some settings, a privilege of their own such as BINLOG ADMIN or CONNECTION ADMIN), "
            + "which this account doesn’t have. An administrator can grant it" + MySQLAdvice.grant("SUPER", to: server.currentUser)
            + ", or change \(name) themselves."
    }

    /// The sentence for a setting that can’t change while MariaDB runs.
    static func readOnlySettingAdvice(_ name: String, server: MySQLServerInfo) -> String {
        if server.isAmazonRDS {
            return "\(name) can’t change while the server runs. Change it in \(MySQLAmazonRDS.parameterGroup) in Amazon RDS, then reboot the instance."
        }
        return "\(name) can’t change while the server runs. Set it in the server’s option file, then restart the server."
    }

    /// Why MariaDB can’t save a setting for the next start: it has no SET PERSIST.
    static func persistRefusal(_ name: String?, server: MySQLServerInfo) -> String {
        if server.isAmazonRDS { return rdsSettingAdvice(name ?? "the setting") }
        return "MariaDB has no SET PERSIST: SET GLOBAL changes \(name ?? "a setting") until the server restarts. To keep a value for the next start, set it "
            + "in the server’s option file."
    }

    /// The note a SET GLOBAL carries on MariaDB.
    static let setGlobalNote = "The new value lasts until the server restarts; to keep it, set it in the server’s option file too."
}
