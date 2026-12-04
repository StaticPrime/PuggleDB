import Foundation

/// MariaDB’s privileges: its own list, which differs from MySQL’s (no dynamic privileges, no CREATE ROLE or DROP ROLE;
/// BINLOG MONITOR, DELETE HISTORY, CONNECTION ADMIN and the rest instead), the bits `mysql.global_priv` keeps them in, and
/// the levels each applies to. SHOW CREATE ROUTINE is MariaDB 11.3’s.
enum MariaDBPrivileges {
    /// The privileges on the whole server, each with its bit in `mysql.global_priv`’s `access` (bit 10 is the grant
    /// option), in that order, which is also SHOW GRANTS’.
    static let bits: [(privilege: String, bit: Int)] = [
        ("SELECT", 0), ("INSERT", 1), ("UPDATE", 2), ("DELETE", 3), ("CREATE", 4), ("DROP", 5), ("RELOAD", 6), ("SHUTDOWN", 7), ("PROCESS", 8),
        ("FILE", 9), ("REFERENCES", 11), ("INDEX", 12), ("ALTER", 13), ("SHOW DATABASES", 14), ("SUPER", 15), ("CREATE TEMPORARY TABLES", 16),
        ("LOCK TABLES", 17), ("EXECUTE", 18), ("REPLICATION SLAVE", 19), ("BINLOG MONITOR", 20), ("CREATE VIEW", 21), ("SHOW VIEW", 22),
        ("CREATE ROUTINE", 23), ("ALTER ROUTINE", 24), ("CREATE USER", 25), ("EVENT", 26), ("TRIGGER", 27), ("CREATE TABLESPACE", 28),
        ("DELETE HISTORY", 29), ("SET USER", 30), ("FEDERATED ADMIN", 31), ("CONNECTION ADMIN", 32), ("READ_ONLY ADMIN", 33),
        ("REPLICATION SLAVE ADMIN", 34), ("REPLICATION MASTER ADMIN", 35), ("BINLOG ADMIN", 36), ("BINLOG REPLAY", 37), ("SLAVE MONITOR", 38),
        ("SHOW CREATE ROUTINE", 39),
    ]

    /// `access`’ bit for the grant option.
    static let grantOptionBit = 10

    /// Whether the server has SHOW CREATE ROUTINE: MariaDB 11.3 and later.
    static func hasShowCreateRoutine(_ server: MySQLServerInfo) -> Bool { MariaDBAdmin.isAtLeast(server, 11, 3) }

    /// The privileges on the whole server, in MariaDB’s order.
    static func global(_ server: MySQLServerInfo) -> [String] {
        bits.map(\.privilege).filter { $0 != "SHOW CREATE ROUTINE" || hasShowCreateRoutine(server) }
    }

    /// The privileges a database-level grant can have.
    static func database(_ server: MySQLServerInfo) -> [String] {
        let names: Set<String> = [
            "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "REFERENCES", "INDEX", "ALTER", "CREATE TEMPORARY TABLES", "LOCK TABLES", "EXECUTE",
            "CREATE VIEW", "SHOW VIEW", "CREATE ROUTINE", "ALTER ROUTINE", "EVENT", "TRIGGER", "DELETE HISTORY", "SHOW CREATE ROUTINE",
        ]
        return global(server).filter(names.contains)
    }

    /// The privileges a table-level grant can have.
    static let table: [String] = [
        "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "REFERENCES", "INDEX", "ALTER", "CREATE VIEW", "SHOW VIEW", "TRIGGER", "DELETE HISTORY",
    ]

    /// The privileges a routine can have.
    static func routine(_ server: MySQLServerInfo) -> [String] {
        ["EXECUTE", "ALTER ROUTINE"] + (hasShowCreateRoutine(server) ? ["SHOW CREATE ROUTINE"] : [])
    }

    /// The privileges a level offers.
    static func privileges(for kind: MySQLPrivilegeLevel.Kind, server: MySQLServerInfo) -> [String] {
        switch kind {
        case .global: global(server)
        case .database: database(server)
        case .table: table
        case .column: MySQLPrivileges.columnPrivileges
        case .routine: routine(server)
        }
    }

    /// A privilege by the name MariaDB lists it under: the other names it takes (REPLICA for SLAVE, REPLICATION CLIENT for
    /// BINLOG MONITOR) and the privilege tables’ words (`Delete versioning rows`) read as SHOW GRANTS writes them.
    static func canonical(_ privilege: String) -> String {
        let name = privilege.trimmingCharacters(in: .whitespaces).uppercased()
        switch name {
        case "DELETE VERSIONING ROWS": return "DELETE HISTORY"
        case "REPLICATION CLIENT": return "BINLOG MONITOR"
        case "REPLICATION REPLICA": return "REPLICATION SLAVE"
        case "REPLICA MONITOR": return "SLAVE MONITOR"
        case "REPLICATION REPLICA ADMIN": return "REPLICATION SLAVE ADMIN"
        case "ALL": return "ALL PRIVILEGES"
        default: return name
        }
    }

    /// Privileges in MariaDB’s order, each once; names it doesn’t know last, by name.
    static func ordered(_ privileges: some Sequence<String>) -> [String] {
        let names = Set(privileges.map(canonical))
        let known = bits.map(\.privilege)
        return known.filter(names.contains) + names.filter { !known.contains($0) }.sorted()
    }

    /// The privileges an `access` value of `mysql.global_priv` holds, and whether it has the grant option.
    static func privileges(fromAccess access: UInt64, server: MySQLServerInfo) -> (privileges: [String], grantOption: Bool) {
        let names = Set(global(server))
        let held = bits.filter { names.contains($0.privilege) && access & (1 << UInt64($0.bit)) != 0 }.map(\.privilege)
        return (held, access & (1 << UInt64(grantOptionBit)) != 0)
    }

    /// The `mysql.db` columns that hold privileges on this server, and the privilege each holds.
    static func databaseColumns(_ server: MySQLServerInfo) -> [(column: String, privilege: String)] {
        MySQLAccountStatements.databaseColumns + [("Delete_history_priv", "DELETE HISTORY")]
            + (hasShowCreateRoutine(server) ? [("Show_create_routine_priv", "SHOW CREATE ROUTINE")] : [])
    }

    /// What a privilege allows on MariaDB, in a sentence; nil for a name it doesn’t have.
    static func summary(of privilege: String) -> String? {
        let name = canonical(privilege)
        return summaries[name] ?? MySQLPrivileges.summary(of: name)
    }

    private static let summaries: [String: String] = [
        "SUPER": "Do the administration other privileges don’t cover: SET GLOBAL for most settings, CHANGE MASTER, and more.",
        "BINLOG MONITOR": "See the binary log’s status and events (SHOW BINLOG STATUS, SHOW BINLOG EVENTS).",
        "DELETE HISTORY": "Delete the history rows of system-versioned tables.",
        "SET USER": "Make views, routines, triggers and events with another account as their DEFINER.",
        "FEDERATED ADMIN": "Create, change and drop the servers FEDERATED tables connect to (CREATE SERVER).",
        "CONNECTION ADMIN": "Connect beyond the connection limits, and end other accounts’ connections and statements.",
        "READ_ONLY ADMIN": "Write while the server is read-only.",
        "REPLICATION SLAVE ADMIN": "Start, stop and set up replication on a replica (START REPLICA, CHANGE MASTER).",
        "REPLICATION MASTER ADMIN": "See the replicas connected to this server (SHOW REPLICA HOSTS).",
        "BINLOG ADMIN": "Purge binary logs and change the binary log’s settings.",
        "BINLOG REPLAY": "Apply binary log events sent as BINLOG statements.",
        "SLAVE MONITOR": "See replication’s status (SHOW REPLICA STATUS) and the relay log’s events.",
        "SHOW CREATE ROUTINE": "Read routines’ definitions (SHOW CREATE PROCEDURE and FUNCTION) without other privileges on them.",
    ]
}

extension MySQLPrivileges {
    /// The privileges a level offers on this server: MariaDB’s own list on MariaDB, otherwise `privileges(for:dynamic:)`.
    public static func privileges(for kind: MySQLPrivilegeLevel.Kind, server: MySQLServerInfo, dynamic: [String]? = nil) -> [String] {
        server.isMariaDB ? MariaDBPrivileges.privileges(for: kind, server: server) : privileges(for: kind, dynamic: dynamic)
    }

    /// Whether a privilege can be granted at a level on this server (`applies(_:to:)` on MySQL).
    public static func applies(_ privilege: String, to kind: MySQLPrivilegeLevel.Kind, server: MySQLServerInfo) -> Bool {
        guard server.isMariaDB else { return applies(privilege, to: kind) }
        return MariaDBPrivileges.privileges(for: kind, server: server).contains(MariaDBPrivileges.canonical(privilege))
    }

    /// What a privilege allows on this server, in a sentence (`summary(of:)` on MySQL).
    public static func summary(of privilege: String, server: MySQLServerInfo) -> String? {
        server.isMariaDB ? MariaDBPrivileges.summary(of: privilege) : summary(of: privilege)
    }

    /// Privileges in this server’s order (`ordered(_:)` on MySQL).
    public static func ordered(_ privileges: some Sequence<String>, server: MySQLServerInfo) -> [String] {
        server.isMariaDB ? MariaDBPrivileges.ordered(privileges) : ordered(privileges)
    }
}
