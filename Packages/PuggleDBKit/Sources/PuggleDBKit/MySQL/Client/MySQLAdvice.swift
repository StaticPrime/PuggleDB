import Foundation

/// The advice PuggleDB gives with the errors people get stuck on, worded for the server: Amazon Aurora’s ways (its
/// parameter groups, `mysql.rds_kill`) only when the server is Aurora, the instance’s DB parameter group where Amazon RDS
/// for MySQL lets nobody change global settings (`MySQLAmazonRDS`), MySQL’s own statements on any other server. On MariaDB
/// connections (`isMariaDB`) it names MariaDB and Amazon RDS for MariaDB, and MariaDB’s statements and privileges.
enum MySQLAdvice {
    /// “Amazon RDS for MySQL”, or on a MariaDB connection “Amazon RDS for MariaDB”.
    static func amazonRDS(isMariaDB: Bool) -> String {
        isMariaDB ? "Amazon RDS for MariaDB" : "Amazon RDS for MySQL"
    }

    // MARK: Local files

    /// `LOAD DATA LOCAL INFILE` refused because the server’s `local_infile` is off (1148, 3948): off by default on
    /// MySQL, where an administrator turns it on with SET PERSIST; on Aurora and Amazon RDS, in the instance’s DB parameter
    /// group.
    static func localFilesOff(isAurora: Bool, isAmazonRDS: Bool = false, isMariaDB: Bool = false) -> String {
        if isMariaDB, !isAurora, !isAmazonRDS {
            return "The server doesn’t take LOAD DATA LOCAL INFILE: its local_infile setting is off. An administrator can turn it on with "
                + "SET GLOBAL local_infile = ON, and in the server’s configuration file to keep it on after a restart."
        }
        return isAurora || isAmazonRDS
            ? "The server doesn’t take LOAD DATA LOCAL INFILE: its local_infile setting is off. On Amazon \(isAurora ? "Aurora" : "RDS"), turn it on in "
                + MySQLAmazonRDS.parameterGroup + "."
            : "The server doesn’t take LOAD DATA LOCAL INFILE: its local_infile setting is off, as it is by default. An administrator can turn it on with "
                + turnOnLocalFiles + "."
    }

    /// How an administrator turns local files on for a MySQL server.
    static let turnOnLocalFiles = "SET PERSIST local_infile = ON (which needs SYSTEM_VARIABLES_ADMIN)"

    /// `LOAD DATA LOCAL INFILE` refused because the connection doesn’t send local files.
    static let localFilesNotAllowed = "The connection’s settings don’t allow local files. Allow them in the connection’s settings, or load the file another way."

    // MARK: Privileges

    /// A statement refused for want of a privilege (1227): on MySQL, the privilege the server’s message names and how an
    /// administrator grants it to the account (as `CURRENT_USER()` names it); on Aurora, where even the master user has no
    /// SUPER, its parameter groups and `mysql.rds_kill`; on Amazon RDS for MySQL, for what no account there can have, its
    /// parameter group, and for CONNECTION_ADMIN `mysql.rds_kill` and `mysql.rds_kill_query` too.
    static func missingPrivilege(_ message: String, account: String, isAurora: Bool, isAmazonRDS: Bool = false, isMariaDB: Bool = false) -> String {
        if isAurora {
            return "The account lacks the privilege. On Amazon Aurora even the master user has no SUPER: global settings change in its DB cluster or instance parameter group, and sessions end with CALL mysql.rds_kill(id)."
        }
        // WITH ADMIN is an option of a role’s grant, not a privilege.
        var names = privileges(in: message).filter { $0 != "WITH ADMIN" }
        if isAmazonRDS {
            let granted = names.filter { !MySQLAmazonRDS.neverGranted.contains($0) }
            if !names.isEmpty, granted.isEmpty {
                let stopping = names.contains("CONNECTION_ADMIN")
                    ? "another account’s connections and statements stop with CALL mysql.rds_kill(id) and CALL mysql.rds_kill_query(id), and " : ""
                return "The account lacks \(names.joined(separator: " or ")), which no account on \(amazonRDS(isMariaDB: isMariaDB)) has or can be granted: \(stopping)"
                    + "global settings change in " + MySQLAmazonRDS.parameterGroup + "."
            }
            names = granted
        }
        guard let wanted = names.first(where: { $0 != "SUPER" }) ?? names.first else {
            return "The account lacks a privilege this statement needs, which the server’s message names. An administrator can grant it."
        }
        let others = names.filter { $0 != wanted }
        let alternatives = others.isEmpty ? "" : " (or " + others.joined(separator: " or ") + ")"
        return "The account lacks \(wanted)\(alternatives), which this statement needs. An administrator can grant it\(grant(wanted, to: account))."
    }

    /// How an administrator gives an account a privilege on the whole server, for the end of a sentence: “ with GRANT PROCESS
    /// ON *.* TO `jane`@`%`”. Empty while the account (as `CURRENT_USER()` names it) isn’t known.
    static func grant(_ privilege: String, to account: String) -> String {
        MySQLAccountName(currentUser: account).map { " with GRANT \(privilege) ON *.* TO \($0.sqlName)" } ?? ""
    }

    /// The privileges a refusal’s message names: “SUPER” and “SYSTEM_VARIABLES_ADMIN” in “Access denied; you need (at
    /// least one of) the SUPER or SYSTEM_VARIABLES_ADMIN privilege(s) for this operation”, “SUPER” in “You do not have
    /// the SUPER privilege and binary logging is enabled”.
    static func privileges(in message: String) -> [String] {
        guard let the = message.range(of: " the "),
              let end = message.range(of: " privilege", options: .caseInsensitive, range: the.upperBound..<message.endIndex) else { return [] }
        return message[the.upperBound..<end.lowerBound].replacingOccurrences(of: " or ", with: ",").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { name in !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_" || $0 == " ") } }
    }

    /// Stopping another account’s connection or statement refused (1095, “You are not owner of thread”): on Amazon RDS for
    /// MySQL, where not even the master user has CONNECTION_ADMIN, with its procedures.
    static func notOwner(account: String, isAurora: Bool, isAmazonRDS: Bool = false, isMariaDB: Bool = false) -> String {
        if isAurora {
            return "Stopping another account’s connection or statement needs CONNECTION_ADMIN. On Amazon Aurora, the master user stops them with CALL mysql.rds_kill(id) and CALL mysql.rds_kill_query(id)."
        }
        // MariaDB writes the privilege with a space.
        let privilege = isMariaDB ? "CONNECTION ADMIN" : "CONNECTION_ADMIN"
        if isAmazonRDS {
            return "Stopping another account’s connection or statement needs \(privilege), which not even the master user of \(amazonRDS(isMariaDB: isMariaDB)) has: "
                + "stop them with CALL mysql.rds_kill(id) and CALL mysql.rds_kill_query(id)."
        }
        return "Stopping another account’s connection or statement needs \(privilege) (or SUPER), which this account doesn’t have. "
            + "An administrator can grant it\(grant(privilege, to: account))."
    }

    // MARK: The binary log

    /// A stored function or trigger refused while the binary log is on, for an account without the privilege the
    /// server names (1419, “You do not have the SUPER privilege and binary logging is enabled”): granting it, or
    /// trusting function creators, which also lifts the rule that functions say how they use data.
    static func binaryLogCreator(_ message: String, isAurora: Bool, isAmazonRDS: Bool = false, isMariaDB: Bool = false) -> String {
        let privilege = privileges(in: message).first ?? "SUPER"
        if isAmazonRDS, !isAurora {
            return "The binary log is on, so making or changing a stored function or trigger needs \(privilege), which no account on \(amazonRDS(isMariaDB: isMariaDB)) has. "
                + "Turn on log_bin_trust_function_creators in \(MySQLAmazonRDS.parameterGroup) to let accounts make them."
        }
        if isAurora {
            return "The binary log is on, so making or changing a stored function or trigger needs \(privilege), which Amazon Aurora’s master user doesn’t have. "
                + "Turn on log_bin_trust_function_creators in \(MySQLVariables.parameterGroup(for: "log_bin_trust_function_creators").displayName) to let it make them."
        }
        return "The binary log is on, so making or changing a stored function or trigger needs \(privilege), which this account doesn’t have. "
            + "An administrator can grant it (a function must then also be declared DETERMINISTIC, NO SQL or READS SQL DATA), or trust every account that "
            + "makes them with SET \(isMariaDB ? "GLOBAL" : "PERSIST") log_bin_trust_function_creators = ON."
    }

    /// A stored function refused while the binary log is on because it doesn’t say how it uses data (1418).
    static func unsafeFunction(isAurora: Bool, isAmazonRDS: Bool = false, isMariaDB: Bool = false) -> String {
        let rule = "With the binary log on, a stored function must say how it uses data: declare it DETERMINISTIC, NO SQL or READS SQL DATA. "
        if isAurora {
            return rule + "Or turn on log_bin_trust_function_creators in \(MySQLVariables.parameterGroup(for: "log_bin_trust_function_creators").displayName)."
        }
        return rule + (isAmazonRDS ? "Or turn on log_bin_trust_function_creators in \(MySQLAmazonRDS.parameterGroup)."
            : "Or an administrator can lift the rule with SET \(isMariaDB ? "GLOBAL" : "PERSIST") log_bin_trust_function_creators = ON.")
    }

    // MARK: Sign-in plug-ins

    /// The plug-in a “Plugin 'name' is not loaded” message (1524) names, or nil.
    static func plugin(in message: String) -> String? {
        guard let open = message.firstIndex(of: "'"), let close = message[message.index(after: open)...].firstIndex(of: "'") else { return nil }
        let name = String(message[message.index(after: open)..<close])
        return name.isEmpty ? nil : name
    }

    /// A statement naming a plug-in the server doesn’t load (1524): `mysql_native_password`, off by default from MySQL
    /// 8.4 and gone from 9.0, or another.
    static func pluginNotLoaded(_ message: String) -> String {
        let plugin = plugin(in: message)
        if plugin == "mysql_native_password" {
            return "This server doesn’t load mysql_native_password: MySQL 8.4 turns it off by default, and MySQL 9.0 removed it. "
                + "Use caching_sha2_password instead (IDENTIFIED WITH caching_sha2_password BY '…')."
        }
        return "The server doesn’t have the plug-in \(plugin ?? "the statement names") loaded. An administrator can install it, or choose another."
    }

    // MARK: Expired passwords

    /// A statement refused because the account’s password has expired (1820), on a server that lets it in all the same:
    /// connecting again asks for a new password.
    static let passwordExpired = "The account’s password has expired. Disconnect, then connect again to choose a new one."

    // MARK: Read-only servers

    /// A write refused as read-only (1290 for the read-only option, 1792, 1836): on Aurora, a reader or the old writer
    /// after a failover (`MySQLServerError.readOnlyAdvice`); on MySQL, a server set read-only, such as a replica, or a
    /// read-only transaction.
    static func readOnly(isAurora: Bool) -> String {
        isAurora
            ? MySQLServerError.readOnlyAdvice
            : "The server or the transaction takes only reads (read_only or super_read_only is on, as on a replica, or the transaction is read-only), so it "
                + "refused the change. Connect to the server that takes writes, or use a transaction that may write, to change data."
    }

    // MARK: Sizes

    /// How to let the server take bigger statements (`max_allowed_packet`).
    static func raisePacketLimit(isAurora: Bool, isAmazonRDS: Bool = false, isMariaDB: Bool = false) -> String {
        if isAurora { return "Raise max_allowed_packet in \(MySQLVariables.parameterGroup(for: "max_allowed_packet").displayName)." }
        return isAmazonRDS ? "Raise max_allowed_packet in \(MySQLAmazonRDS.parameterGroup)."
            : "An administrator can raise max_allowed_packet with SET \(isMariaDB ? "GLOBAL" : "PERSIST") max_allowed_packet = 1073741824 (1 GB, the most it takes)."
    }
}
