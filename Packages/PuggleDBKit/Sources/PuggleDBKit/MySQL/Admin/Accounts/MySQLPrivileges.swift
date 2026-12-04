import Foundation

/// MySQL’s privileges: which apply at each level, their order, what each allows, and which the server added as
/// dynamic privileges. Static privileges are MySQL’s built-in ones (`SELECT`, `ALTER ROUTINE`…); dynamic ones are named
/// in capitals with underscores (`BACKUP_ADMIN`) and apply only to the whole server.
public enum MySQLPrivileges {
    // MARK: The catalog

    /// The static privileges in the order MySQL lists them (`mysql.user`’s columns, which SHOW GRANTS follows).
    public static let staticPrivileges: [String] = [
        "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "RELOAD", "SHUTDOWN", "PROCESS", "FILE", "REFERENCES", "INDEX", "ALTER",
        "SHOW DATABASES", "SUPER", "CREATE TEMPORARY TABLES", "LOCK TABLES", "EXECUTE", "REPLICATION SLAVE", "REPLICATION CLIENT", "CREATE VIEW",
        "SHOW VIEW", "CREATE ROUTINE", "ALTER ROUTINE", "CREATE USER", "EVENT", "TRIGGER", "CREATE TABLESPACE", "CREATE ROLE", "DROP ROLE",
    ]

    /// The static privileges a database-level grant can have.
    public static let databasePrivileges: [String] = [
        "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "REFERENCES", "INDEX", "ALTER", "CREATE TEMPORARY TABLES", "LOCK TABLES", "EXECUTE",
        "CREATE VIEW", "SHOW VIEW", "CREATE ROUTINE", "ALTER ROUTINE", "EVENT", "TRIGGER",
    ]

    /// The privileges a table-level grant can have.
    public static let tablePrivileges: [String] = [
        "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "REFERENCES", "INDEX", "ALTER", "CREATE VIEW", "SHOW VIEW", "TRIGGER",
    ]

    /// The privileges a column can have.
    public static let columnPrivileges: [String] = ["SELECT", "INSERT", "UPDATE", "REFERENCES"]

    /// The privileges a procedure or function can have.
    public static let routinePrivileges: [String] = ["EXECUTE", "ALTER ROUTINE"]

    /// The dynamic privileges of MySQL 8.0 and 8.4 that PuggleDB knows, in name order, for when the server’s own list
    /// (`dynamicPrivileges(session:)`) can’t be read. `SET_USER_ID` is 8.0’s; 8.2 replaced it with `SET_ANY_DEFINER` and
    /// `ALLOW_NONEXISTENT_DEFINER`.
    public static let knownDynamicPrivileges: [String] = [
        "ALLOW_NONEXISTENT_DEFINER", "APPLICATION_PASSWORD_ADMIN", "AUDIT_ABORT_EXEMPT", "AUDIT_ADMIN", "AUTHENTICATION_POLICY_ADMIN", "BACKUP_ADMIN",
        "BINLOG_ADMIN", "BINLOG_ENCRYPTION_ADMIN", "CLONE_ADMIN", "CONNECTION_ADMIN", "ENCRYPTION_KEY_ADMIN", "FIREWALL_EXEMPT", "FLUSH_OPTIMIZER_COSTS",
        "FLUSH_PRIVILEGES", "FLUSH_STATUS", "FLUSH_TABLES", "FLUSH_USER_RESOURCES", "GROUP_REPLICATION_ADMIN", "GROUP_REPLICATION_STREAM",
        "INNODB_REDO_LOG_ARCHIVE", "INNODB_REDO_LOG_ENABLE", "OPTIMIZE_LOCAL_TABLE", "PASSWORDLESS_USER_ADMIN", "PERSIST_RO_VARIABLES_ADMIN",
        "REPLICATION_APPLIER", "REPLICATION_SLAVE_ADMIN", "RESOURCE_GROUP_ADMIN", "RESOURCE_GROUP_USER", "ROLE_ADMIN", "SENSITIVE_VARIABLES_OBSERVER",
        "SERVICE_CONNECTION_ADMIN", "SESSION_VARIABLES_ADMIN", "SET_ANY_DEFINER", "SET_USER_ID", "SHOW_ROUTINE", "SKIP_QUERY_REWRITE", "SYSTEM_USER",
        "SYSTEM_VARIABLES_ADMIN", "TABLE_ENCRYPTION_ADMIN", "TELEMETRY_LOG_ADMIN", "TRANSACTION_GTID_TAG", "XA_RECOVER_ADMIN",
    ]

    /// The privileges a level offers, in MySQL’s order: every static privilege for the server, then its dynamic ones
    /// (`dynamic`, the server’s own list, else `knownDynamicPrivileges`); fewer for a database, table, column or routine.
    public static func privileges(for kind: MySQLPrivilegeLevel.Kind, dynamic: [String]? = nil) -> [String] {
        switch kind {
        case .global: staticPrivileges + (dynamic ?? knownDynamicPrivileges).sorted()
        case .database: databasePrivileges
        case .table: tablePrivileges
        case .column: columnPrivileges
        case .routine: routinePrivileges
        }
    }

    /// Whether a privilege is a dynamic one (any name that isn’t one of MySQL’s static privileges, `USAGE`, `PROXY` or
    /// `GRANT OPTION`).
    public static func isDynamic(_ privilege: String) -> Bool {
        let name = privilege.uppercased()
        return !staticSet.contains(name) && name != "USAGE" && name != "PROXY" && name != "GRANT OPTION" && name != "ALL" && name != "ALL PRIVILEGES"
    }

    /// Whether a privilege can be granted at a level: `PROCESS` only for the server, `EXECUTE` for a routine but not a
    /// table, and so on. Dynamic privileges apply only to the server.
    public static func applies(_ privilege: String, to kind: MySQLPrivilegeLevel.Kind) -> Bool {
        let name = privilege.uppercased()
        if isDynamic(name) { return kind == .global }
        return privileges(for: kind, dynamic: []).contains(name)
    }

    /// What a static privilege allows, in a sentence; nil for dynamic ones, whose descriptions come from the server
    /// (`SHOW PRIVILEGES`).
    public static func summary(of privilege: String) -> String? {
        summaries[privilege.uppercased()]
    }

    /// Privileges in MySQL’s order: static ones as `staticPrivileges` lists them, then dynamic ones by name, each once.
    public static func ordered(_ privileges: some Sequence<String>) -> [String] {
        let names = Set(privileges.map { $0.uppercased() })
        return staticPrivileges.filter(names.contains) + names.filter { !staticSet.contains($0) }.sorted()
    }

    // MARK: Amazon Aurora

    /// The privileges Amazon Aurora’s master user holds through `rds_superuser_role` (research for Aurora MySQL 3 and
    /// 8.4): the only ones it can grant. `SET_USER_ID` is Aurora MySQL 3’s; 8.4 has `ALLOW_NONEXISTENT_DEFINER`,
    /// `FLUSH_PRIVILEGES`, `OPTIMIZE_LOCAL_TABLE` and `SET_ANY_DEFINER` instead.
    public static func auroraMasterPrivileges(majorLine: Int) -> Set<String> {
        var privileges: Set<String> = [
            "ALTER", "ALTER ROUTINE", "CREATE", "CREATE ROUTINE", "CREATE TEMPORARY TABLES", "CREATE VIEW", "DROP", "EVENT", "INDEX", "REFERENCES",
            "TRIGGER", "DELETE", "EXECUTE", "INSERT", "LOCK TABLES", "SELECT", "SHOW DATABASES", "SHOW VIEW", "UPDATE", "CREATE USER", "CREATE ROLE",
            "DROP ROLE", "ROLE_ADMIN", "APPLICATION_PASSWORD_ADMIN", "CONNECTION_ADMIN", "PROCESS", "RELOAD", "REPLICATION CLIENT", "REPLICATION SLAVE",
            "XA_RECOVER_ADMIN", "SHOW_ROUTINE", "FLUSH_OPTIMIZER_COSTS", "FLUSH_STATUS", "FLUSH_TABLES", "FLUSH_USER_RESOURCES",
        ]
        if majorLine >= 8 {
            privileges.formUnion(["ALLOW_NONEXISTENT_DEFINER", "FLUSH_PRIVILEGES", "OPTIMIZE_LOCAL_TABLE", "SET_ANY_DEFINER"])
        } else {
            privileges.insert("SET_USER_ID")
        }
        return privileges
    }

    /// The account names Amazon RDS keeps for itself, on Amazon Aurora and Amazon RDS for MySQL alike, compared without
    /// regard to case.
    static let rdsReservedNames: [String] = ["rdsadmin", "rdsproxyadmin", "rdsrepladmin", "rdsrepladmin_priv_checks_user", "rds_superuser_role"]

    /// The Amazon Aurora account names reserved for the platform (research §9), compared without regard to case.
    public static let auroraReservedNames: [String] = rdsReservedNames + [
        "AWS_COMPREHEND_ACCESS", "AWS_LAMBDA_ACCESS", "AWS_LOAD_S3_ACCESS", "AWS_SAGEMAKER_ACCESS", "AWS_SELECT_S3_ACCESS", "AWS_BEDROCK_ACCESS",
    ]

    /// MySQL’s own accounts, which the server makes locked and uses itself.
    public static let mysqlReservedNames: [String] = ["mysql.sys", "mysql.session", "mysql.infoschema"]

    /// Whether an account belongs to MySQL, or to the platform on Amazon Aurora and Amazon RDS for MySQL; nil for accounts
    /// people made.
    public static func reservation(of name: MySQLAccountName, server: MySQLServerInfo, isAmazonRDS: Bool = false) -> MySQLAccountReservation? {
        if server.isMariaDB { return MariaDBAccounts.reservation(of: name, isAmazonRDS: isAmazonRDS || server.isAmazonRDS) }
        if mysqlReservedNames.contains(name.user), name.host == "localhost" { return .mysql }
        func isOne(of names: [String]) -> Bool { names.contains { $0.caseInsensitiveCompare(name.user) == .orderedSame } }
        if server.isAurora { return isOne(of: auroraReservedNames) ? .aurora : nil }
        return isAmazonRDS && isOne(of: rdsReservedNames) ? .amazonRDS : nil
    }

    // MARK: Storage

    /// The `mysql.user` and `mysql.db` columns that hold static privileges, and the privilege each holds. `Grant_priv`
    /// holds the level’s grant option.
    static let privilegeColumns: [(column: String, privilege: String)] = [
        ("Select_priv", "SELECT"), ("Insert_priv", "INSERT"), ("Update_priv", "UPDATE"), ("Delete_priv", "DELETE"), ("Create_priv", "CREATE"),
        ("Drop_priv", "DROP"), ("Reload_priv", "RELOAD"), ("Shutdown_priv", "SHUTDOWN"), ("Process_priv", "PROCESS"), ("File_priv", "FILE"),
        ("References_priv", "REFERENCES"), ("Index_priv", "INDEX"), ("Alter_priv", "ALTER"), ("Show_db_priv", "SHOW DATABASES"), ("Super_priv", "SUPER"),
        ("Create_tmp_table_priv", "CREATE TEMPORARY TABLES"), ("Lock_tables_priv", "LOCK TABLES"), ("Execute_priv", "EXECUTE"),
        ("Repl_slave_priv", "REPLICATION SLAVE"), ("Repl_client_priv", "REPLICATION CLIENT"), ("Create_view_priv", "CREATE VIEW"),
        ("Show_view_priv", "SHOW VIEW"), ("Create_routine_priv", "CREATE ROUTINE"), ("Alter_routine_priv", "ALTER ROUTINE"),
        ("Create_user_priv", "CREATE USER"), ("Event_priv", "EVENT"), ("Trigger_priv", "TRIGGER"), ("Create_tablespace_priv", "CREATE TABLESPACE"),
        ("Create_role_priv", "CREATE ROLE"), ("Drop_role_priv", "DROP ROLE"),
    ]

    /// The privileges in a `SET` column of `mysql.tables_priv`, `columns_priv` or `procs_priv` (“Select,Show view”),
    /// in GRANT’s words, and whether `Grant` was among them.
    static func privileges(fromSet text: String?) -> (privileges: [String], grantOption: Bool) {
        var privileges: [String] = []
        var grantOption = false
        for item in (text ?? "").split(separator: ",") {
            let name = item.trimmingCharacters(in: .whitespaces).uppercased()
            if name == "GRANT" {
                grantOption = true
            } else if !name.isEmpty {
                privileges.append(name)
            }
        }
        return (ordered(privileges), grantOption)
    }

    private static let staticSet = Set(staticPrivileges)

    private static let summaries: [String: String] = [
        "SELECT": "Read rows.",
        "INSERT": "Add rows.",
        "UPDATE": "Change rows.",
        "DELETE": "Delete rows.",
        "CREATE": "Create databases and tables.",
        "DROP": "Drop databases, tables and views, and empty tables with TRUNCATE.",
        "RELOAD": "Flush the server’s caches and logs.",
        "SHUTDOWN": "Shut the server down.",
        "PROCESS": "See every session’s statements and InnoDB’s status.",
        "FILE": "Read and write files on the server’s machine.",
        "REFERENCES": "Create foreign keys.",
        "INDEX": "Create and drop indexes.",
        "ALTER": "Change tables’ structure.",
        "SHOW DATABASES": "See every database’s name.",
        "SUPER": "Do most administration (MySQL deprecates it in favor of dynamic privileges).",
        "CREATE TEMPORARY TABLES": "Create temporary tables.",
        "LOCK TABLES": "Lock tables it may read.",
        "EXECUTE": "Run stored procedures and functions.",
        "REPLICATION SLAVE": "Read the binary log, as a replica does.",
        "REPLICATION CLIENT": "See replication and binary log status.",
        "CREATE VIEW": "Create views.",
        "SHOW VIEW": "See views’ definitions.",
        "CREATE ROUTINE": "Create stored procedures and functions.",
        "ALTER ROUTINE": "Change and drop stored procedures and functions.",
        "CREATE USER": "Create, change, rename and drop accounts.",
        "EVENT": "Create, change and drop scheduled events.",
        "TRIGGER": "Create and drop triggers.",
        "CREATE TABLESPACE": "Create, change and drop tablespaces.",
        "CREATE ROLE": "Create roles.",
        "DROP ROLE": "Drop roles.",
    ]
}

/// A dynamic privilege the server has, with what it allows in the server’s words.
public struct MySQLDynamicPrivilege: Hashable, Sendable, Identifiable {
    /// “BACKUP_ADMIN”.
    public var name: String
    /// The server’s description (`SHOW PRIVILEGES`’ comment); may be empty.
    public var summary: String

    public init(name: String, summary: String = "") {
        self.name = name
        self.summary = summary
    }

    public var id: String { name }
}

// MARK: Reading statements

/// Reads the names and words of account statements (`SHOW GRANTS`’ lines, account names people type): MySQL’s
/// quoting with backticks, single and double quotes, keywords without regard to case, and `user@host` names. It reads one
/// Unicode scalar at a time, as the server does: to Swift a quote and the mark after it are one character.
struct MySQLGrantScanner {
    private let scalars: [Unicode.Scalar]
    private var index = 0
    /// The host of a name written without one: `%` as MySQL reads it; empty for MariaDB, whose roles are named alone.
    var bareNameHost = "%"

    init(_ text: String) {
        scalars = Array(text.unicodeScalars)
    }

    /// Whether nothing but spaces is left.
    var isAtEnd: Bool {
        mutating get {
            skipSpaces()
            return index >= scalars.count
        }
    }

    mutating func skipSpaces() {
        while index < scalars.count, scalars[index].properties.isWhitespace { index += 1 }
    }

    /// Takes `scalar` (after spaces) when it’s next.
    mutating func take(_ scalar: Unicode.Scalar) -> Bool {
        skipSpaces()
        guard index < scalars.count, scalars[index] == scalar else { return false }
        index += 1
        return true
    }

    /// What’s next after spaces, without taking it.
    mutating func peek() -> Unicode.Scalar? {
        skipSpaces()
        return index < scalars.count ? scalars[index] : nil
    }

    /// The next bare word (letters, digits, `_`, `$`, `.` inside names like `mysql.sys` aren’t included), upper-cased
    /// for keywords; nil when a word isn’t next.
    mutating func word() -> String? {
        skipSpaces()
        return run { $0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "_" || $0 == "$" }
    }

    /// Takes the keyword when it’s next (without regard to case); leaves everything as it was otherwise.
    mutating func keyword(_ expected: String) -> Bool {
        let saved = index
        if let found = word(), found.uppercased() == expected { return true }
        index = saved
        return false
    }

    /// Whether the next word is `expected`, without taking it.
    mutating func isNext(_ expected: String) -> Bool {
        let saved = index
        defer { index = saved }
        return word()?.uppercased() == expected
    }

    /// A quoted name or string: backticks (with doubled backticks), single or double quotes (with doubled quotes and
    /// backslash escapes). Nil when no quote is next or it isn’t closed.
    mutating func quoted() -> String? {
        skipSpaces()
        guard index < scalars.count else { return nil }
        let quote = scalars[index]
        guard quote == "`" || quote == "'" || quote == "\"" else { return nil }
        var text = String.UnicodeScalarView()
        var position = index + 1
        while position < scalars.count {
            let scalar = scalars[position]
            if scalar == quote {
                if position + 1 < scalars.count, scalars[position + 1] == quote {
                    text.append(quote)
                    position += 2
                    continue
                }
                index = position + 1
                return String(text)
            }
            if scalar == "\\", quote != "`", position + 1 < scalars.count {
                let next = scalars[position + 1]
                switch next {
                case "n": text.append("\n")
                case "t": text.append("\t")
                case "0": text.append("\0")
                default: text.append(next)
                }
                position += 2
                continue
            }
            text.append(scalar)
            position += 1
        }
        return nil
    }

    /// One part of an account name: quoted, or bare up to `@`, a space, a comma or a parenthesis (a bare host may hold
    /// `.`, `%`, `:` and `/`).
    mutating func namePart() -> String? {
        if let text = quoted() { return text }
        skipSpaces()
        return run { !$0.properties.isWhitespace && !"@,()`'\"".unicodeScalars.contains($0) }
    }

    /// One part of a dotted name in an ON clause: quoted, or bare up to `.`, a space, a comma or a parenthesis.
    mutating func namePartBeforeDot() -> String? {
        if let text = quoted() { return text }
        skipSpaces()
        return run { !$0.properties.isWhitespace && !".@,()`'\"*".unicodeScalars.contains($0) }
    }

    /// What’s next while `belongs` holds, taken; nil when nothing is.
    private mutating func run(while belongs: (Unicode.Scalar) -> Bool) -> String? {
        var text = String.UnicodeScalarView()
        while index < scalars.count, belongs(scalars[index]) {
            text.append(scalars[index])
            index += 1
        }
        return text.isEmpty ? nil : String(text)
    }

    /// `user@host` in any of MySQL’s quotings; a name without `@host` has the host `%`. Nil for an empty user name
    /// (MySQL’s anonymous account is written `''@'host'`, which this reads as an empty user, so it’s allowed when
    /// quoted).
    mutating func accountName() -> MySQLAccountName? {
        skipSpaces()
        let wasQuoted = peek() == "`" || peek() == "'" || peek() == "\""
        guard let user = namePart() else { return nil }
        guard !user.isEmpty || wasQuoted else { return nil }
        if take("@") {
            guard let host = namePart() else { return nil }
            return MySQLAccountName(user: user, host: host)
        }
        return MySQLAccountName(user: user, host: bareNameHost)
    }
}
