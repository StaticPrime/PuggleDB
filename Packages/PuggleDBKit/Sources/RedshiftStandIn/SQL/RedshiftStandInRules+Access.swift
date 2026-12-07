import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    // MARK: Users

    static let createUser = RedshiftStandInRule(
        "access.create-user",
        sources: ["dg/r_CREATE_USER.html"],
        summary: "CREATE USER makes a role that signs in. CREATEDB, CREATEUSER (a superuser), VALID UNTIL and CONNECTION LIMIT go on the role, and IN GROUP makes it a member of its groups. Its password is kept only in the form Redshift keeps it, where the fronts read it at sign-in: MD5 of the password and the user's name for a password given in clear or as 'md5…', the digest and salt of 'sha256|digest|salt', a digest with a salt of the stand-in's for 'sha256|password', or disabled. SYSLOG ACCESS, SESSION TIMEOUT and EXTERNALID go among the stand-in's settings. Options come in any order, PASSWORD among them, as AWS's examples write them. One statement does it all, tagged CREATE USER; the client's password never reaches the server.")

    static let alterUser = RedshiftStandInRule(
        "access.alter-user",
        sources: ["dg/r_ALTER_USER.html"],
        summary: "ALTER USER changes the user's role (CREATEDB, CREATEUSER, VALID UNTIL, CONNECTION LIMIT, RENAME TO, NOLOGIN and LOGIN) and its settings (PASSWORD in Redshift's forms, SYSLOG ACCESS, SESSION TIMEOUT and RESET SESSION TIMEOUT, EXTERNALID), options separated by commas or spaces. RENAME TO disables an MD5 password, which the old name salted. A user who isn't a superuser changes only their own password, and not while it's disabled. Tagged ALTER USER.")

    static let dropUser = RedshiftStandInRule(
        "access.drop-user",
        sources: ["dg/r_DROP_USER.html"],
        summary: "DROP USER [IF EXISTS] drops each user named, unless it owns an object or holds a privilege in the current database or the cluster (Redshift checks only the current database), or is the user signed in. Its memberships go with it. Tagged DROP USER.")

    static let userSetting = RedshiftStandInRule(
        "access.user-setting",
        sources: ["dg/r_ALTER_USER.html", "dg/cm_chap_ConfigurationRef.html"],
        summary: "ALTER USER … SET parameter and RESET parameter keep a default for the user's later sessions: PostgreSQL's own for the parameters it keeps natively, the stand-in's pg_standin.<name> for the rest, values checked as SET checks them.")

    static let passwordLength = RedshiftStandInRule(
        "access.password-length",
        sources: ["dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html"],
        summary: "A password given in clear must be 8 to 64 characters long. The words are the stand-in's.",
        code: "22023", message: "password must be 8 to 64 characters long")

    static let passwordCharacters = RedshiftStandInRule(
        "access.password-characters",
        sources: ["dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html"],
        summary: "A password given in clear may use ASCII characters 33 to 126 except ', \", \\, / and @ (the page's list, though two of its examples use @). The words are the stand-in's.",
        code: "22023", message: "password must use only ASCII characters 33 to 126 other than ' \" \\ / and @")

    static let passwordClasses = RedshiftStandInRule(
        "access.password-classes",
        sources: ["dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html"],
        summary: "A password given in clear must have an uppercase letter, a lowercase letter and a number. The words are the stand-in's.",
        code: "22023", message: "password must contain at least one uppercase letter, one lowercase letter, and one number")

    static let passwordHash = RedshiftStandInRule(
        "access.password-hash",
        sources: ["dg/r_CREATE_USER.html"],
        summary: "A 'sha256|digest|salt' password needs a 64-digit hex digest and a salt in hex. The words are the stand-in's.",
        code: "22023", message: "invalid SHA-256 password digest or salt")

    static let passwordDisable = RedshiftStandInRule(
        "access.password-disable",
        sources: ["dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html"],
        summary: "A superuser's password can't be disabled, and CREATEUSER can't go with PASSWORD DISABLE. The words are the stand-in's.",
        code: "22023", message: "a superuser's password can't be disabled")

    static let sessionTimeoutRange = RedshiftStandInRule(
        "access.session-timeout",
        sources: ["dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html"],
        summary: "SESSION TIMEOUT takes 60 to 1,728,000 seconds. The words are the stand-in's.",
        code: "22023", message: "{value} is outside the valid range for SESSION TIMEOUT (60 .. 1728000)")

    static let externalID = RedshiftStandInRule(
        "access.externalid",
        sources: ["dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html"],
        summary: "EXTERNALID needs the user's password disabled, and CREATE USER can't combine it with FEDERATION. The words are the stand-in's.",
        code: "22023", message: "EXTERNALID needs the user's password disabled")

    static let conflictingOptions = RedshiftStandInRule(
        "access.conflicting-options",
        sources: ["dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html", "dg/r_ALTER_ROLE.html"],
        summary: "An option given twice is refused, in PostgreSQL's words.",
        code: "42601", message: "conflicting or redundant options")

    static let reservedName = RedshiftStandInRule(
        "access.reserved-name",
        sources: ["dg/r_CREATE_USER.html", "dg/r_CREATE_GROUP.html", "dg/r_CREATE_ROLE.html", "dg/r_roles-default.html"],
        summary: "PUBLIC can't name a user, group or role; group names that begin with two underscores are Redshift's own, and so are role names that begin with sys:. The words are PostgreSQL 8.0's.",
        code: "42939", message: "{kind} name \"{name}\" is reserved")

    static let userExists = RedshiftStandInRule(
        "access.user-exists",
        sources: ["dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html", "dg/r_CREATE_ROLE.html"],
        summary: "A user's name can't be taken by another user, or by a role. The words are PostgreSQL 8.0's.",
        code: "42710", message: "user \"{name}\" already exists")

    static let userMissing = RedshiftStandInRule(
        "access.user-missing",
        sources: ["dg/r_ALTER_USER.html", "dg/r_DROP_USER.html", "dg/r_GRANT.html", "dg/r_ALTER_GROUP.html"],
        summary: "A user that isn't there is refused. The words are PostgreSQL 8.0's.",
        code: "42704", message: "user \"{name}\" does not exist")

    static let rdsdb = RedshiftStandInRule(
        "access.rdsdb",
        sources: ["dg/r_ALTER_USER.html", "dg/r_DROP_USER.html"],
        summary: "The user rdsdb can't be altered or dropped. The words are the stand-in's.",
        code: "42501", message: "permission denied to {action} user \"rdsdb\"")

    static let userOwnsObject = RedshiftStandInRule(
        "access.drop-user-owner",
        sources: ["dg/r_DROP_USER.html"],
        summary: "DROP USER refuses a user that owns a schema, table, view or other object of the current database, or a database.",
        code: "55006", message: "user \"{name}\" can't be dropped because the user owns some object", isDocumentedText: true)

    static let userHasPrivilege = RedshiftStandInRule(
        "access.drop-user-privilege",
        sources: ["dg/r_DROP_USER.html"],
        summary: "DROP USER refuses a user that holds a privilege on an object of the current database, a scoped privilege, or a privilege on a database.",
        code: "55006", message: "user \"{name}\" can't be dropped because the user has a privilege on some object", isDocumentedText: true)

    static let currentUser = RedshiftStandInRule(
        "access.drop-current-user",
        sources: ["dg/r_DROP_USER.html"],
        summary: "The user signed in can't drop itself. The words are PostgreSQL 8.0's.",
        code: "55006", message: "current user cannot be dropped")

    static let skipped = RedshiftStandInRule(
        "access.if-exists",
        sources: ["dg/r_DROP_USER.html"],
        summary: "DROP USER IF EXISTS of a user that isn't there sends a notice and goes on. The words are the stand-in's.",
        message: "{kind} \"{name}\" does not exist, skipping")

    static let superuserOnly = RedshiftStandInRule(
        "access.superuser-only",
        sources: ["dg/r_CREATE_GROUP.html", "dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html"],
        summary: "What only a superuser may do is refused to others: creating a group, enabling or disabling a password, VALID UNTIL. The words are PostgreSQL 8.0's.",
        code: "42501", message: "permission denied")

    static let federationGap = RedshiftStandInRule(
        "access.federation-gap",
        sources: ["dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html"],
        summary: "FEDERATION and RESET FEDERATION, which tie a user to trusted identity propagation for IAM, are refused in the stand-in's words, after Redshift's own refusal inside a transaction block.",
        isGap: true)

    static let notSuperuserGap = RedshiftStandInRule(
        "access.not-superuser-gap",
        sources: ["dg/r_CREATE_USER.html", "dg/r_ALTER_USER.html", "dg/r_DROP_USER.html", "dg/r_ALTER_GROUP.html", "dg/r_DROP_GROUP.html",
                  "dg/r_CREATE_ROLE.html", "dg/r_ALTER_ROLE.html", "dg/r_DROP_ROLE.html", "dg/r_GRANT.html", "dg/r_REVOKE.html"],
        summary: "Users, groups, roles and their grants changed by a user who isn't a superuser (with a system privilege such as CREATE USER, or as a role's owner) are refused in the stand-in's words: its roles can't do that on the server.",
        isGap: true)

    static let longNameGap = RedshiftStandInRule(
        "access.long-name-gap",
        sources: ["dg/r_names.html"],
        summary: "User, group and role names longer than 63 bytes, which Redshift takes up to 127, are refused in the stand-in's words.",
        isGap: true)

    static let sharedNameGap = RedshiftStandInRule(
        "access.shared-name-gap",
        sources: ["dg/r_CREATE_GROUP.html", "dg/r_CREATE_USER.html", "dg/r_CREATE_ROLE.html"],
        summary: "A group can't share its name with a user or role on the stand-in, where Redshift keeps groups' names apart: refused in the stand-in's words when the statement runs.",
        isGap: true)

    static let elsewhereGap = RedshiftStandInRule(
        "access.elsewhere-gap",
        sources: ["dg/r_DROP_USER.html", "dg/r_DROP_GROUP.html", "dg/r_DROP_ROLE.html"],
        summary: "A user, group or role that owns objects or holds privileges only in another database, which Redshift drops anyway (giving the objects the owner 'unknown'), is refused in the stand-in's words when the statement runs.",
        isGap: true)

    static let userSettingGap = RedshiftStandInRule(
        "access.user-setting-gap",
        sources: ["dg/r_ALTER_USER.html", "dg/r_query_group.html", "dg/r_enable_case_sensitive_identifier.html"],
        summary: "ALTER USER … SET or RESET of query_group or enable_case_sensitive_identifier, whose value the front keeps for each session, and RESET ALL are refused in the stand-in's words.",
        isGap: true)

    // MARK: Groups

    static let createGroup = RedshiftStandInRule(
        "access.create-group",
        sources: ["dg/r_CREATE_GROUP.html"],
        summary: "CREATE GROUP makes a role that can't sign in, marked a group, with the users WITH USER names as its members. Tagged CREATE GROUP.")

    static let alterGroup = RedshiftStandInRule(
        "access.alter-group",
        sources: ["dg/r_ALTER_GROUP.html"],
        summary: "ALTER GROUP adds users to the group, drops them from it, or renames it. A user already in it, or not in it, is left as it is. Tagged ALTER GROUP.")

    static let dropGroup = RedshiftStandInRule(
        "access.drop-group",
        sources: ["dg/r_DROP_GROUP.html"],
        summary: "DROP GROUP drops the group, its members' memberships with it, unless it holds a privilege in the current database. Tagged DROP GROUP.")

    static let groupExists = RedshiftStandInRule(
        "access.group-exists",
        sources: ["dg/r_CREATE_GROUP.html", "dg/r_ALTER_GROUP.html"],
        summary: "A group's name can't be taken by another group. The words are PostgreSQL 8.0's.",
        code: "42710", message: "group \"{name}\" already exists")

    static let groupMissing = RedshiftStandInRule(
        "access.group-missing",
        sources: ["dg/r_ALTER_GROUP.html", "dg/r_DROP_GROUP.html", "dg/r_CREATE_USER.html", "dg/r_GRANT.html"],
        summary: "A group that isn't there is refused. The words are PostgreSQL 8.0's.",
        code: "42704", message: "group \"{name}\" does not exist")

    static let groupHasPrivilege = RedshiftStandInRule(
        "access.drop-group-privilege",
        sources: ["dg/r_DROP_GROUP.html"],
        summary: "DROP GROUP refuses a group that holds a privilege on an object. The SQLSTATE is DROP USER's, inferred.",
        code: "55006", message: "group \"{name}\" can't be dropped because the group has a privilege on some object", isDocumentedText: true)

    // MARK: Roles

    static let createRole = RedshiftStandInRule(
        "access.create-role",
        sources: ["dg/r_CREATE_ROLE.html", "dg/r_SVV_ROLES.html"],
        summary: "CREATE ROLE makes a role that can't sign in, marked a role, owned by the user who made it, with its EXTERNALID. Tagged CREATE ROLE.")

    static let alterRole = RedshiftStandInRule(
        "access.alter-role",
        sources: ["dg/r_ALTER_ROLE.html"],
        summary: "ALTER ROLE renames a role, gives it another owner (a user), or another EXTERNALID. Tagged ALTER ROLE.")

    static let dropRole = RedshiftStandInRule(
        "access.drop-role",
        sources: ["dg/r_DROP_ROLE.html"],
        summary: "DROP ROLE drops a role that's granted to no one and holds no other role; FORCE takes it from everyone first. Its privileges go with it. Tagged DROP ROLE.")

    static let roleExists = RedshiftStandInRule(
        "access.role-exists",
        sources: ["dg/r_CREATE_ROLE.html", "dg/r_ALTER_ROLE.html", "dg/r_CREATE_USER.html"],
        summary: "A role's name can't be taken by another role, or by a user. The words are the stand-in's.",
        code: "42710", message: "role \"{name}\" already exists")

    static let roleMissing = RedshiftStandInRule(
        "access.role-missing",
        sources: ["dg/r_ALTER_ROLE.html", "dg/r_DROP_ROLE.html", "dg/r_GRANT.html", "dg/r_REVOKE.html"],
        summary: "A role that isn't there is refused. The words are the stand-in's.",
        code: "42704", message: "role \"{name}\" does not exist")

    static let systemRole = RedshiftStandInRule(
        "access.system-role",
        sources: ["dg/r_roles-default.html"],
        summary: "Redshift's system-defined roles (sys:superuser, sys:secadmin, sys:dba, sys:operator, sys:monitor) can't be altered or dropped. The words are the stand-in's.",
        code: "42501", message: "cannot {action} system-defined role \"{name}\"")

    static let roleGrantedToUser = RedshiftStandInRule(
        "access.drop-role-user",
        sources: ["dg/r_DROP_ROLE.html"],
        summary: "DROP ROLE without FORCE refuses a role granted to a user. The SQLSTATE is inferred.",
        code: "2BP01", message: "cannot drop this role since it has been granted on a user", isDocumentedText: true)

    static let roleGrantedToRole = RedshiftStandInRule(
        "access.drop-role-granted",
        sources: ["dg/r_DROP_ROLE.html"],
        summary: "DROP ROLE without FORCE refuses a role granted to another role. The words follow the page's for a user, inferred.",
        code: "2BP01", message: "cannot drop this role since it has been granted on another role")

    static let roleDependsOnRole = RedshiftStandInRule(
        "access.drop-role-depends",
        sources: ["dg/r_DROP_ROLE.html"],
        summary: "DROP ROLE without FORCE refuses a role that holds another role. The SQLSTATE is inferred.",
        code: "2BP01", message: "cannot drop this role since it depends on another role", isDocumentedText: true)

    /// The rules of the access area: users, groups, roles and the grants between them, GRANT and REVOKE on objects,
    /// default privileges, and the table settings for row-level security and masking.
    static let accessRules: [RedshiftStandInRule] = [
        createUser, alterUser, dropUser, userSetting, passwordLength, passwordCharacters, passwordClasses, passwordHash, passwordDisable,
        sessionTimeoutRange, externalID, conflictingOptions, reservedName, userExists, userMissing, rdsdb, userOwnsObject, userHasPrivilege,
        currentUser, skipped, superuserOnly, federationGap, notSuperuserGap, longNameGap, sharedNameGap, elsewhereGap, userSettingGap,
        createGroup, alterGroup, dropGroup, groupExists, groupMissing, groupHasPrivilege,
        createRole, alterRole, dropRole, roleExists, roleMissing, systemRole, roleGrantedToUser, roleGrantedToRole, roleDependsOnRole,
    ] + grantRules
}

// MARK: The backend's PL/pgSQL

/// What an access statement runs as on the server: one DO block, so the client's statement stays one statement with
/// Redshift's tag, its checks raising Redshift's errors before the steps they guard.
struct RedshiftStandInAccessBlock {
    private var declarations: [String] = []
    private var lines: [String] = []

    /// A variable of the block: `name type`.
    mutating func declare(_ line: String) {
        if !declarations.contains(line) { declarations.append(line) }
    }

    /// A PL/pgSQL statement, with its `;`.
    mutating func add(_ line: String) {
        lines.append(line)
    }

    /// Raises `rule`'s error, in its words, when `condition` holds.
    mutating func raise(_ rule: RedshiftStandInRule, _ values: [String: String] = [:], when condition: String) {
        add("IF \(condition) THEN \(Self.raise(rule, values)) END IF;")
    }

    /// Raises the stand-in's own sentence for what it can't play, when `condition` holds.
    mutating func gap(_ what: String, when condition: String) {
        add("IF \(condition) THEN \(Self.gap(what)) END IF;")
    }

    static func raise(_ rule: RedshiftStandInRule, _ values: [String: String] = [:]) -> String {
        "RAISE EXCEPTION USING ERRCODE = '\(rule.code ?? RedshiftStandInRules.gapCode)', MESSAGE = \(RedshiftStandInAccessSQL.text(rule.message(values)));"
    }

    static func gap(_ what: String) -> String {
        "RAISE EXCEPTION USING ERRCODE = '\(RedshiftStandInRules.gapCode)', MESSAGE = \(RedshiftStandInAccessSQL.text(RedshiftStandInRules.gapSentence(what)));"
    }

    var sql: String {
        var body = ""
        if !declarations.isEmpty {
            body += "DECLARE " + declarations.map { $0 + "; " }.joined()
        }
        body += "BEGIN " + lines.joined(separator: " ") + " END"
        return "DO " + RedshiftStandInSQLText.dollarQuoted(body)
    }
}

/// Pieces of the access statements' SQL.
enum RedshiftStandInAccessSQL {
    /// A text value.
    static func text(_ value: String) -> String {
        RedshiftStandInSQLText.dollarQuoted(value)
    }

    /// A role's name as an identifier.
    static func name(_ value: String) -> String {
        RedshiftStandInSQLText.quotedName(value)
    }

    /// Whether a role named `name` is there that Redshift would call a `kind` (user, group or role): never rdsdb, nor one
    /// of the server's own roles. Any role of the name at all when `kind` is nil.
    static func exists(_ name: String, kind: String? = nil) -> String {
        var condition = "EXISTS (SELECT FROM pg_catalog.pg_roles r WHERE r.rolname = \(text(name))"
        if let kind {
            condition += " AND r.rolname <> 'rdsdb' AND NOT pg_standin.is_hidden_role(r.rolname::text) AND pg_standin.principal_kind(r.oid) = '\(kind)'"
        }
        return condition + ")"
    }

    /// The OID of the role named `name`.
    static func oid(_ name: String) -> String {
        "(SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname = \(text(name)))"
    }

    /// Whether `member` has `role` directly, with the admin option when `admin`.
    static func isMember(_ member: String, of role: String, admin: Bool = false) -> String {
        "EXISTS (SELECT FROM pg_catalog.pg_auth_members m WHERE m.roleid = \(oid(role)) AND m.member = \(oid(member))"
            + (admin ? " AND m.admin_option" : "") + ")"
    }

    /// Whether the role `name` owns (`o`) or holds a privilege (`a`) on an object of the current database, or on a
    /// database or another object of the whole cluster.
    static func depends(_ name: String, type: Character) -> String {
        "EXISTS (SELECT FROM pg_catalog.pg_shdepend d WHERE d.refclassid = 'pg_catalog.pg_authid'::regclass AND d.refobjid = \(oid(name))"
            + " AND d.deptype = '\(type)' AND d.dbid IN (0, (SELECT db.oid FROM pg_catalog.pg_database db WHERE db.datname = current_database())))"
    }

    /// Whether the role `name` holds one of Redshift's scoped privileges in the current database.
    static func holdsScoped(_ name: String) -> String {
        "EXISTS (SELECT FROM pg_standin.scoped_privileges p WHERE p.grantee = \(oid(name)))"
    }
}

// MARK: Planning

extension RedshiftStandInStatementPlanner {
    /// Plans the statements of the access area: CREATE, ALTER and DROP of users, groups and roles; GRANT and REVOKE but
    /// those that name a datashare after ON, TO or FROM (rs-rw-sharing's); ALTER DEFAULT PRIVILEGES; and ALTER TABLE's
    /// ROW LEVEL SECURITY and MASKING. False, with nothing planned, for any other statement.
    mutating func planAccess(context: inout RedshiftStandInRewriteContext) -> Bool {
        let first = statement.keyword(0)
        switch first {
        case "CREATE":
            switch statement.keyword(1) {
            case "USER": planCreateUser(context: context)
            case "GROUP": planCreateGroup()
            case "ROLE": planCreateRole()
            default: return false
            }
        case "ALTER":
            switch statement.keyword(1) {
            case "USER": planAlterUser(context: context)
            case "GROUP": planAlterGroup()
            case "ROLE": planAlterRole()
            case "DEFAULT": planDefaultPrivileges()
            case "TABLE":
                guard planTableSecurity() else { return false }
            default: return false
            }
        case "DROP":
            switch statement.keyword(1) {
            case "USER": planDropUser()
            case "GROUP": planDropGroup()
            case "ROLE": planDropRole()
            default: return false
            }
        case "GRANT", "REVOKE":
            guard !namesDatashare else { return false }
            planGrant(isGrant: first == "GRANT", context: context)
        default:
            return false
        }
        context.hasWorkInTransaction = true
        return true
    }

    // MARK: Names

    /// A user, group or role name at `index` and the index after it: a word, a quoted name (whose case is kept, as
    /// Redshift keeps a user name's in quotes), or a name with a namespace written bare (`myco_aad:bob`, `sys:dba`).
    func principalName(at index: Int) -> (name: String, end: Int)? {
        guard statement.isName(index), var name = statement.name(index, caseSensitive: caseSensitive, keepCase: true) else { return nil }
        var end = index + 1
        while statement.isPunctuation(end, ":"), statement.isName(end + 1), touches(end - 1, end), touches(end, end + 1),
              let part = statement.name(end + 1, caseSensitive: caseSensitive, keepCase: true) {
            name += ":" + part
            end += 2
        }
        return (name, end)
    }

    /// Whether token `index` ends where token `next` starts.
    func touches(_ index: Int, _ next: Int) -> Bool {
        guard let token = statement.token(index), let following = statement.token(next) else { return false }
        return token.range.upperBound == following.range.lowerBound
    }

    /// Names separated by commas from `index`, each a principal name, and the index after the last; nil (a syntax
    /// error planned) when one isn't a name. With `prefix`, each may have that word before it (`ROLE a, ROLE b`).
    mutating func principalNames(from index: Int, prefix: String? = nil) -> (names: [String], end: Int)? {
        var names: [String] = []
        var next = index
        while true {
            if let prefix, !names.isEmpty, statement.isWord(next, prefix) { next += 1 }
            guard let name = principalName(at: next) else {
                refuseSyntax(at: next)
                return nil
            }
            names.append(name.name)
            next = name.end
            guard statement.isPunctuation(next, ",") else { return (names, next) }
            next += 1
        }
    }

    /// Refuses a new name Redshift reserves, or one longer than the server takes; true when it's refused.
    mutating func refusesNewName(_ name: String, kind: String, at index: Int) -> Bool {
        let lower = name.lowercased()
        if lower == "public" || (kind == "group" && name.hasPrefix("__")) || (kind == "role" && lower.hasPrefix("sys:")) {
            refuse(Rules.reservedName, ["kind": kind, "name": name], at: index)
            return true
        }
        return refusesLongName(name, at: index)
    }

    /// Refuses a name longer than the 63 bytes the server keeps; true when it's refused.
    mutating func refusesLongName(_ name: String, at index: Int) -> Bool {
        guard name.utf8.count > 63 else { return false }
        gap("names of users, groups and roles longer than 63 bytes", rule: Rules.longNameGap, at: index)
        return true
    }

    /// Refuses a statement only a superuser can run here; true when it's refused.
    mutating func refusesNonSuperuser(_ command: String) -> Bool {
        guard !session.isSuperuser else { return false }
        gap("\(command) by a user who isn't a superuser", rule: Rules.notSuperuserGap, at: 0)
        return true
    }

    /// Checks, in `block`, that `name` is free for a new `kind` (user, group or role): a user and a role can't share a
    /// name, and a group can't share one with either on the server.
    func checkFree(_ name: String, for kind: String, in block: inout RedshiftStandInAccessBlock) {
        typealias SQL = RedshiftStandInAccessSQL
        if kind == "group" {
            block.raise(Rules.groupExists, ["name": name], when: SQL.exists(name, kind: "group"))
            block.gap("a group with the name of a user or role", when: SQL.exists(name))
            return
        }
        block.gap("a \(kind) with the name of a group", when: SQL.exists(name, kind: "group"))
        block.raise(Rules.roleExists, ["name": name], when: SQL.exists(name, kind: "role"))
        block.raise(Rules.userExists, ["name": name], when: SQL.exists(name))
    }

    /// The finished block as the statement's SQL, with Redshift's tag.
    mutating func run(_ block: RedshiftStandInAccessBlock, tag: String) {
        plan.action = .replace(block.sql)
        plan.commandTag = tag
    }

    // MARK: Passwords

    /// A PASSWORD clause's value.
    enum UserPassword {
        /// A password in clear or one of Redshift's hashed forms, and the index of its string.
        case text(String, at: Int)
        case disable(at: Int)
    }

    /// The form the stand-in keeps a user's password in (`RedshiftStandInPasswordVerifier.storedForm`), or nil after
    /// refusing it: an MD5 form as given, a SHA-256 digest and salt as given, a password in clear checked against
    /// Redshift's rules and kept as MD5 of it and the user's name, or after 'sha256|' as SHA-256 with a salt of the
    /// stand-in's.
    mutating func passwordForm(_ password: UserPassword, user: String) -> String? {
        switch password {
        case .disable:
            return "disabled"
        case .text(let value, let index):
            if value.utf8.count == 35, value.hasPrefix("md5"), RedshiftStandInDigest.bytes(hex: String(value.dropFirst(3))) != nil {
                return value.lowercased()
            }
            if value.hasPrefix("sha256|") {
                let parts = value.split(separator: "|", omittingEmptySubsequences: false)
                if parts.count == 3, parts[1].utf8.count == 64, RedshiftStandInDigest.bytes(hex: String(parts[1])) != nil {
                    guard let salt = RedshiftStandInDigest.bytes(hex: String(parts[2])), !salt.isEmpty else {
                        refuse(Rules.passwordHash, at: index)
                        return nil
                    }
                    return value.lowercased()
                }
                let clear = String(value.dropFirst("sha256|".count))
                guard checksPassword(clear, at: index) else { return nil }
                return RedshiftStandInPasswordVerifier.sha256(password: clear).storedForm
            }
            guard checksPassword(value, at: index) else { return nil }
            return RedshiftStandInPasswordVerifier.md5(password: value, user: user).storedForm
        }
    }

    /// Checks a password given in clear against CREATE USER's constraints; false after refusing it.
    mutating func checksPassword(_ password: String, at index: Int) -> Bool {
        let scalars = Array(password.unicodeScalars)
        guard (8...64).contains(scalars.count) else {
            refuse(Rules.passwordLength, at: index)
            return false
        }
        let excluded: Set<Unicode.Scalar> = ["'", "\"", "\\", "/", "@"]
        guard scalars.allSatisfy({ (33...126).contains($0.value) && !excluded.contains($0) }) else {
            refuse(Rules.passwordCharacters, at: index)
            return false
        }
        guard scalars.contains(where: { ("A"..."Z").contains($0) }), scalars.contains(where: { ("a"..."z").contains($0) }),
              scalars.contains(where: { ("0"..."9").contains($0) }) else {
            refuse(Rules.passwordClasses, at: index)
            return false
        }
        return true
    }

    // MARK: User options

    /// One option of CREATE USER or ALTER USER.
    enum UserOption {
        case password(UserPassword)
        case validUntil(String)
        case createDatabase(Bool)
        case createUser(Bool)
        case syslogAccess(String)
        case inGroup([String])
        /// -1 for UNLIMITED.
        case connectionLimit(Int)
        /// Nil for RESET SESSION TIMEOUT.
        case sessionTimeout(Int?)
        case externalID(String)
        case federation
        case resetFederation
        case rename(String)
        case setParameter(name: String, at: Int, value: Range<Int>)
        case resetParameter(name: String, at: Int)
        case noLogin
        case login(UserPassword)

        /// Options that can't be given twice share a key.
        var key: String {
            switch self {
            case .password, .login: "password"
            case .validUntil: "valid"
            case .createDatabase: "createdb"
            case .createUser: "createuser"
            case .syslogAccess: "syslog"
            case .inGroup: "group"
            case .connectionLimit: "connection"
            case .sessionTimeout: "timeout"
            case .externalID: "externalid"
            case .federation, .resetFederation: "federation"
            case .rename: "rename"
            case .setParameter, .resetParameter: "parameter"
            case .noLogin: "nologin"
            }
        }
    }

    /// A whole number at `index` and the index after it, or nil (a syntax error planned).
    mutating func wholeNumber(at index: Int) -> (value: Int, end: Int)? {
        guard statement.token(index)?.kind == .number, let value = Int(statement.text(index)) else {
            refuseSyntax(at: index)
            return nil
        }
        return (value, index + 1)
    }

    /// An identity provider's ID: a quoted name as it's written, a word folded, or a string.
    func externalIDValue(at index: Int) -> String? {
        if statement.isString(index) { return statement.stringValue(index) }
        guard statement.isName(index) else { return nil }
        return statement.name(index, caseSensitive: true, keepCase: true)
    }

    /// The option of CREATE USER (`isAlter` false) or ALTER USER at `index` and the index after it, or nil (a refusal
    /// planned).
    mutating func userOption(at index: Int, isAlter: Bool) -> (option: UserOption, end: Int)? {
        func expect(_ word: String, at position: Int) -> Bool {
            if statement.isWord(position, word) { return true }
            refuseSyntax(at: position)
            return false
        }
        switch statement.keyword(index) {
        case "PASSWORD":
            if statement.isWord(index + 1, "DISABLE") { return (.password(.disable(at: index + 1)), index + 2) }
            guard statement.isString(index + 1), let value = statement.stringValue(index + 1) else {
                refuseSyntax(at: index + 1)
                return nil
            }
            return (.password(.text(value, at: index + 1)), index + 2)
        case "VALID":
            guard expect("UNTIL", at: index + 1) else { return nil }
            guard statement.isString(index + 2), let value = statement.stringValue(index + 2) else {
                refuseSyntax(at: index + 2)
                return nil
            }
            return (.validUntil(value), index + 3)
        case "CREATEDB":
            return (.createDatabase(true), index + 1)
        case "NOCREATEDB":
            return (.createDatabase(false), index + 1)
        case "CREATEUSER":
            return (.createUser(true), index + 1)
        case "NOCREATEUSER":
            return (.createUser(false), index + 1)
        case "SYSLOG":
            guard expect("ACCESS", at: index + 1) else { return nil }
            guard statement.isWord(index + 2, oneOf: ["RESTRICTED", "UNRESTRICTED"]) else {
                refuseSyntax(at: index + 2)
                return nil
            }
            return (.syslogAccess(statement.keyword(index + 2).lowercased()), index + 3)
        case "IN" where !isAlter:
            guard expect("GROUP", at: index + 1), let groups = principalNames(from: index + 2) else { return nil }
            return (.inGroup(groups.names), groups.end)
        case "CONNECTION":
            guard expect("LIMIT", at: index + 1) else { return nil }
            if statement.isWord(index + 2, "UNLIMITED") { return (.connectionLimit(-1), index + 3) }
            guard let limit = wholeNumber(at: index + 2) else { return nil }
            return (.connectionLimit(limit.value), limit.end)
        case "SESSION":
            guard expect("TIMEOUT", at: index + 1), let timeout = wholeNumber(at: index + 2) else { return nil }
            guard (60...1_728_000).contains(timeout.value) else {
                refuse(Rules.sessionTimeoutRange, ["value": String(timeout.value)], at: index + 2)
                return nil
            }
            return (.sessionTimeout(timeout.value), timeout.end)
        case "EXTERNALID":
            var valueIndex = index + 1
            if isAlter, statement.isWord(valueIndex, "TO") { valueIndex += 1 }
            guard let value = externalIDValue(at: valueIndex) else {
                refuseSyntax(at: valueIndex)
                return nil
            }
            return (.externalID(value), valueIndex + 1)
        case "FEDERATION":
            guard statement.isWord(index + 1, oneOf: ["WITH", "WITHOUT"]), expect("GROUPS", at: index + 2) else {
                if !statement.isWord(index + 1, oneOf: ["WITH", "WITHOUT"]) { refuseSyntax(at: index + 1) }
                return nil
            }
            return (.federation, index + 3)
        case "RESET" where isAlter:
            if statement.isWord(index + 1, "SESSION"), statement.isWord(index + 2, "TIMEOUT") { return (.sessionTimeout(nil), index + 3) }
            if statement.isWord(index + 1, "FEDERATION") { return (.resetFederation, index + 2) }
            guard let name = settingName(at: index + 1) else {
                refuseSyntax(at: index + 1)
                return nil
            }
            return (.resetParameter(name: name.name, at: index + 1), name.end)
        case "SET" where isAlter:
            guard let name = settingName(at: index + 1) else {
                refuseSyntax(at: index + 1)
                return nil
            }
            guard statement.isWord(name.end, "TO") || statement.isOperator(name.end, "=") else {
                refuseSyntax(at: name.end)
                return nil
            }
            guard name.end + 1 < statement.count else {
                refuseSyntax(at: name.end + 1)
                return nil
            }
            // The value runs to the end: SET is an ALTER USER of its own.
            return (.setParameter(name: name.name, at: index + 1, value: (name.end + 1)..<statement.count), statement.count)
        case "RENAME" where isAlter:
            guard expect("TO", at: index + 1) else { return nil }
            guard let name = principalName(at: index + 2) else {
                refuseSyntax(at: index + 2)
                return nil
            }
            return (.rename(name.name), name.end)
        case "NOLOGIN" where isAlter:
            return (.noLogin, index + 1)
        case "LOGIN" where isAlter:
            guard expect("PASSWORD", at: index + 1) else { return nil }
            guard statement.isString(index + 2), let value = statement.stringValue(index + 2) else {
                refuseSyntax(at: index + 2)
                return nil
            }
            return (.login(.text(value, at: index + 2)), index + 3)
        default:
            refuseSyntax(at: index)
            return nil
        }
    }

    /// The options of CREATE USER or ALTER USER from `index` to the end, each with the index it starts at; nil after a
    /// refusal. ALTER USER's may be separated by commas.
    mutating func userOptions(from index: Int, isAlter: Bool) -> [(option: UserOption, at: Int)]? {
        var options: [(option: UserOption, at: Int)] = []
        var keys: Set<String> = []
        var next = index
        while next < statement.count {
            if isAlter, !options.isEmpty, statement.isPunctuation(next, ",") {
                next += 1
            }
            guard let parsed = userOption(at: next, isAlter: isAlter) else { return nil }
            guard keys.insert(parsed.option.key).inserted else {
                refuse(Rules.conflictingOptions, at: next)
                return nil
            }
            options.append((parsed.option, next))
            next = parsed.end
        }
        return options
    }

    // MARK: CREATE USER

    mutating func planCreateUser(context: RedshiftStandInRewriteContext) {
        typealias SQL = RedshiftStandInAccessSQL
        plan.apply(Rules.createUser)
        guard let user = principalName(at: 2) else {
            refuseSyntax(at: 2)
            return
        }
        var index = user.end
        if statement.isWord(index, "WITH") { index += 1 }
        guard let options = userOptions(from: index, isAlter: false) else { return }
        // FEDERATION comes last, and not with EXTERNALID.
        if let federation = options.firstIndex(where: { if case .federation = $0.option { true } else { false } }) {
            if federation != options.count - 1 {
                refuseSyntax(at: options[federation + 1].at)
                return
            }
            if options.contains(where: { if case .externalID = $0.option { true } else { false } }) {
                refuse(Rules.externalID, at: options[federation].at)
                return
            }
        }
        guard let password = options.first(where: { if case .password = $0.option { true } else { false } }), case .password(let value) = password.option else {
            refuseSyntax(at: statement.count)
            return
        }
        if options.contains(where: { if case .federation = $0.option { true } else { false } }) {
            if context.isInBlock {
                refuse(Rules.runAlone, ["command": "CREATE USER"], at: 0)
            } else {
                gap("FEDERATION", rule: Rules.federationGap, at: options[options.count - 1].at)
            }
            return
        }
        if refusesNewName(user.name, kind: "user", at: 2) || refusesNonSuperuser("CREATE USER") { return }
        let isSuperuser = options.contains { if case .createUser(true) = $0.option { true } else { false } }
        if case .disable(let at) = value, isSuperuser {
            refuse(Rules.passwordDisable, at: at)
            return
        }
        if let externalID = options.first(where: { if case .externalID = $0.option { true } else { false } }) {
            guard case .disable = value else {
                refuse(Rules.externalID, at: externalID.at)
                return
            }
        }
        guard let form = passwordForm(value, user: user.name) else { return }

        var role = "CREATE ROLE \(SQL.name(user.name)) LOGIN" + (isSuperuser ? " SUPERUSER" : " NOSUPERUSER")
        var settings: [String: Any?] = ["password": form]
        var groups: [String] = []
        for (option, _) in options {
            switch option {
            case .createDatabase(let allowed): role += allowed ? " CREATEDB" : " NOCREATEDB"
            case .validUntil(let time): role += " VALID UNTIL \(SQL.text(time))"
            case .connectionLimit(let limit): role += " CONNECTION LIMIT \(limit)"
            case .syslogAccess(let access): settings["syslog_access"] = access
            case .sessionTimeout(let seconds): settings["session_timeout"] = seconds
            case .externalID(let id): settings["external_id"] = id
            case .inGroup(let names): groups += names
            default: break
            }
        }
        var block = RedshiftStandInAccessBlock()
        checkFree(user.name, for: "user", in: &block)
        block.add(role + ";")
        for group in groups {
            block.raise(Rules.groupMissing, ["name": group], when: "NOT " + SQL.exists(group, kind: "group"))
            block.add("IF NOT \(SQL.isMember(user.name, of: group)) THEN GRANT \(SQL.name(group)) TO \(SQL.name(user.name)); END IF;")
        }
        block.add("PERFORM pg_standin.set_user_settings(\(SQL.text(user.name)), \(SQL.text(RedshiftStandInSQLText.json(settings))));")
        run(block, tag: "CREATE USER")
    }

    // MARK: ALTER USER

    mutating func planAlterUser(context: RedshiftStandInRewriteContext) {
        typealias SQL = RedshiftStandInAccessSQL
        plan.apply(Rules.alterUser)
        guard let user = principalName(at: 2) else {
            refuseSyntax(at: 2)
            return
        }
        var index = user.end
        let standalone = statement.isWord(index, "FEDERATION") || (statement.isWord(index, "RESET") && statement.isWord(index + 1, "FEDERATION"))
        if statement.isWord(index, "WITH"), !standalone { index += 1 }
        guard index < statement.count else {
            refuseSyntax(at: index)
            return
        }
        guard let options = userOptions(from: index, isAlter: true) else { return }
        // FEDERATION and RESET FEDERATION stand alone, and so do SET and RESET of a parameter and RENAME.
        for (position, option) in options.enumerated() {
            switch option.option {
            case .federation, .resetFederation, .setParameter, .resetParameter, .rename:
                if options.count > 1 {
                    refuseSyntax(at: options[position == 0 ? 1 : position].at)
                    return
                }
            default:
                break
            }
        }
        switch options[0].option {
        case .federation, .resetFederation:
            if context.isInBlock {
                refuse(Rules.runAlone, ["command": "ALTER USER"], at: 0)
            } else {
                gap("FEDERATION", rule: Rules.federationGap, at: options[0].at)
            }
            return
        default:
            break
        }
        if user.name == "rdsdb" {
            refuse(Rules.rdsdb, ["action": "alter"], at: 2)
            return
        }
        let disables = options.contains { if case .password(.disable) = $0.option { true } else { false } }
        if let creates = options.first(where: { if case .createUser(true) = $0.option { true } else { false } }), disables {
            refuse(Rules.passwordDisable, at: creates.at)
            return
        }
        if !session.isSuperuser {
            planOwnPassword(user.name, options: options)
            return
        }

        var block = RedshiftStandInAccessBlock()
        block.raise(Rules.userMissing, ["name": user.name], when: "NOT " + SQL.exists(user.name, kind: "user"))
        var settings: [String: Any?] = [:]
        var name = user.name
        let role = SQL.name(user.name)
        for (option, at) in options {
            switch option {
            case .createDatabase(let allowed):
                block.add("ALTER ROLE \(role) \(allowed ? "CREATEDB" : "NOCREATEDB");")
            case .createUser(let allowed):
                block.add("ALTER ROLE \(role) \(allowed ? "SUPERUSER" : "NOSUPERUSER");")
            case .syslogAccess(let access):
                settings["syslog_access"] = access
            case .password(let password), .login(let password):
                if case .login = option { block.add("ALTER ROLE \(role) LOGIN;") }
                if case .disable = password {
                    let demotes = options.contains { if case .createUser(false) = $0.option { true } else { false } }
                    if !demotes {
                        block.raise(Rules.passwordDisable, when: "(SELECT r.rolsuper FROM pg_catalog.pg_roles r WHERE r.rolname = \(SQL.text(user.name)))")
                    }
                }
                guard let form = passwordForm(password, user: user.name) else { return }
                settings["password"] = form
            case .validUntil(let time):
                block.add("ALTER ROLE \(role) VALID UNTIL \(SQL.text(time));")
            case .connectionLimit(let limit):
                block.add("ALTER ROLE \(role) CONNECTION LIMIT \(limit);")
            case .sessionTimeout(let seconds):
                settings.updateValue(seconds, forKey: "session_timeout")
            case .externalID(let id):
                if !disables {
                    block.raise(Rules.externalID, when: "coalesce(pg_standin.role_setting(\(SQL.oid(user.name)), 'password'), '') <> 'disabled'")
                }
                settings["external_id"] = id
            case .rename(let newName):
                if refusesLongName(newName, at: at + 2) { return }
                checkFree(newName, for: "user", in: &block)
                block.add("ALTER ROLE \(role) RENAME TO \(SQL.name(newName));")
                settings["renamed"] = true
                name = newName
            case .setParameter(let parameter, let position, let value):
                guard let sql = userSettingSQL(parameter, at: position, value: value, role: role) else { return }
                block.add(sql)
            case .resetParameter(let parameter, let position):
                guard let sql = userSettingSQL(parameter, at: position, value: nil, role: role) else { return }
                block.add(sql)
            case .noLogin:
                block.add("ALTER ROLE \(role) NOLOGIN;")
            case .inGroup, .federation, .resetFederation:
                break
            }
        }
        // The settings call also marks the role a user, so one that can't sign in still shows as one.
        block.add("PERFORM pg_standin.set_user_settings(\(SQL.text(name)), \(SQL.text(RedshiftStandInSQLText.json(settings))));")
        run(block, tag: "ALTER USER")
    }

    /// ALTER USER by a user who isn't a superuser: their own password, while it isn't disabled.
    mutating func planOwnPassword(_ user: String, options: [(option: UserOption, at: Int)]) {
        typealias SQL = RedshiftStandInAccessSQL
        guard user == session.user, options.count == 1, case .password(let password) = options[0].option else {
            if user == session.user, let refused = options.first(where: { option in
                switch option.option {
                case .password(.disable), .validUntil: true
                default: false
                }
            }) {
                refuse(Rules.superuserOnly, at: refused.at)
            } else {
                gap("ALTER USER by a user who isn't a superuser, but for their own password", rule: Rules.notSuperuserGap, at: 0)
            }
            return
        }
        guard case .text = password else {
            refuse(Rules.superuserOnly, at: options[0].at)
            return
        }
        guard let form = passwordForm(password, user: user) else { return }
        var block = RedshiftStandInAccessBlock()
        block.raise(Rules.superuserOnly, when: "pg_standin.role_setting(\(SQL.oid(user)), 'password') = 'disabled'")
        block.add("PERFORM pg_standin.set_user_settings(\(SQL.text(user)), \(SQL.text(RedshiftStandInSQLText.json(["password": form]))));")
        run(block, tag: "ALTER USER")
    }

    /// The PL/pgSQL for ALTER USER … SET (`value` the value's tokens) or RESET (nil) of a parameter, or nil after a
    /// refusal.
    mutating func userSettingSQL(_ name: String, at index: Int, value: Range<Int>?, role: String) -> String? {
        plan.apply(Rules.userSetting)
        if name == "all", value == nil {
            gap("ALTER USER … RESET ALL", rule: Rules.userSettingGap, at: index)
            return nil
        }
        guard let parameter = Rules.parameters[name] else {
            if name.hasPrefix("pg_standin.") {
                gap("settings named pg_standin.*", rule: Rules.hiddenParameter, at: index)
            } else {
                refuse(Rules.unknownParameter, ["name": name], at: index)
            }
            return nil
        }
        if Rules.frontParameters.contains(name) {
            gap("ALTER USER … \(value == nil ? "RESET" : "SET") \(name)", rule: Rules.userSettingGap, at: index)
            return nil
        }
        guard let value else {
            return parameter.isNative ? "ALTER ROLE \(role) RESET \(name);" : "ALTER ROLE \(role) RESET pg_standin.\(name);"
        }
        if parameter.isNative {
            return "ALTER ROLE \(role) SET \(name) TO " + statement.text(value.lowerBound, through: value.upperBound - 1) + ";"
        }
        let values = statement.commaSeparated(from: value.lowerBound, before: value.upperBound)
        guard values.count == 1 else {
            refuse(Rules.oneValue, ["name": name], at: value.lowerBound)
            return nil
        }
        guard let setting = settingValue(values[0]) else {
            refuseSyntax(at: values[0].count <= 1 ? value.lowerBound : values[0].lowerBound + 1)
            return nil
        }
        switch setting {
        case .defaultValue:
            return "ALTER ROLE \(role) RESET pg_standin.\(name);"
        case .value(let text):
            guard let normalized = normalizedValue(text, for: parameter, at: value.lowerBound) else { return nil }
            return "ALTER ROLE \(role) SET pg_standin.\(name) = \(RedshiftStandInAccessSQL.text(normalized));"
        }
    }

    // MARK: DROP USER

    mutating func planDropUser() {
        typealias SQL = RedshiftStandInAccessSQL
        plan.apply(Rules.dropUser)
        var index = 2
        let ifExists = statement.isWord(index, "IF") && statement.isWord(index + 1, "EXISTS")
        if ifExists { index += 2 }
        guard let users = principalNames(from: index) else { return }
        guard users.end == statement.count else {
            refuseSyntax(at: users.end)
            return
        }
        if let rdsdb = users.names.firstIndex(of: "rdsdb") {
            refuse(Rules.rdsdb, ["action": "drop"], at: index + rdsdb * 2)
            return
        }
        if refusesNonSuperuser("DROP USER") { return }
        var block = RedshiftStandInAccessBlock()
        for user in users.names {
            let missing = "NOT " + SQL.exists(user, kind: "user")
            if ifExists {
                block.add("IF \(missing) THEN RAISE INFO USING MESSAGE = \(SQL.text(Rules.skipped.message(["kind": "user", "name": user]))); ELSE")
            } else {
                block.raise(Rules.userMissing, ["name": user], when: missing)
            }
            dropRole(user, kind: "user", in: &block)
            if ifExists { block.add("END IF;") }
        }
        run(block, tag: "DROP USER")
    }

    /// The checks and steps that drop a user or group named `name` in `block`: refused while it's the user signed in, or
    /// owns or holds something in the current database (or the cluster); a dependency only another database has stops
    /// the server's DROP ROLE, which the stand-in can't play.
    func dropRole(_ name: String, kind: String, in block: inout RedshiftStandInAccessBlock) {
        typealias SQL = RedshiftStandInAccessSQL
        if kind == "user" {
            block.raise(Rules.currentUser, when: "\(SQL.text(name)) IN (current_user, session_user)")
            block.raise(Rules.userOwnsObject, ["name": name], when: SQL.depends(name, type: "o"))
            block.raise(Rules.userHasPrivilege, ["name": name], when: SQL.depends(name, type: "a") + " OR " + SQL.holdsScoped(name))
        } else {
            block.raise(Rules.groupHasPrivilege, ["name": name], when: SQL.depends(name, type: "a") + " OR " + SQL.depends(name, type: "o"))
        }
        block.add("BEGIN DROP ROLE \(SQL.name(name)); EXCEPTION WHEN dependent_objects_still_exist THEN "
            + RedshiftStandInAccessBlock.gap("DROP \(kind.uppercased()) of a \(kind) with objects or privileges in another database") + " END;")
    }

    // MARK: Groups

    mutating func planCreateGroup() {
        typealias SQL = RedshiftStandInAccessSQL
        plan.apply(Rules.createGroup)
        guard let group = principalName(at: 2) else {
            refuseSyntax(at: 2)
            return
        }
        var index = group.end
        if statement.isWord(index, "WITH") { index += 1 }
        var members: [String] = []
        if statement.isWord(index, "USER") {
            guard let users = principalNames(from: index + 1, prefix: "USER") else { return }
            members = users.names
            index = users.end
        }
        guard index == statement.count else {
            refuseSyntax(at: index)
            return
        }
        if refusesNewName(group.name, kind: "group", at: 2) { return }
        if !session.isSuperuser {
            refuse(Rules.superuserOnly, at: 0)
            return
        }
        var block = RedshiftStandInAccessBlock()
        checkFree(group.name, for: "group", in: &block)
        block.add("CREATE ROLE \(SQL.name(group.name)) NOLOGIN;")
        block.add("PERFORM pg_standin.set_principal(\(SQL.text(group.name)), \(SQL.text(RedshiftStandInSQLText.json(["kind": "group"]))));")
        for user in members {
            block.raise(Rules.userMissing, ["name": user], when: "NOT " + SQL.exists(user, kind: "user"))
            block.add("IF NOT \(SQL.isMember(user, of: group.name)) THEN GRANT \(SQL.name(group.name)) TO \(SQL.name(user)); END IF;")
        }
        run(block, tag: "CREATE GROUP")
    }

    mutating func planAlterGroup() {
        typealias SQL = RedshiftStandInAccessSQL
        plan.apply(Rules.alterGroup)
        guard let group = principalName(at: 2) else {
            refuseSyntax(at: 2)
            return
        }
        let index = group.end
        var block = RedshiftStandInAccessBlock()
        block.raise(Rules.groupMissing, ["name": group.name], when: "NOT " + SQL.exists(group.name, kind: "group"))
        switch statement.keyword(index) {
        case "ADD", "DROP":
            let adds = statement.isWord(index, "ADD")
            guard statement.isWord(index + 1, "USER") else {
                refuseSyntax(at: index + 1)
                return
            }
            guard let users = principalNames(from: index + 2, prefix: "USER") else { return }
            guard users.end == statement.count else {
                refuseSyntax(at: users.end)
                return
            }
            if refusesNonSuperuser("ALTER GROUP") { return }
            for user in users.names {
                block.raise(Rules.userMissing, ["name": user], when: "NOT " + SQL.exists(user, kind: "user"))
                if adds {
                    block.add("IF NOT \(SQL.isMember(user, of: group.name)) THEN GRANT \(SQL.name(group.name)) TO \(SQL.name(user)); END IF;")
                } else {
                    block.add("IF \(SQL.isMember(user, of: group.name)) THEN REVOKE \(SQL.name(group.name)) FROM \(SQL.name(user)); END IF;")
                }
            }
        case "RENAME":
            guard statement.isWord(index + 1, "TO") else {
                refuseSyntax(at: index + 1)
                return
            }
            guard let newName = principalName(at: index + 2) else {
                refuseSyntax(at: index + 2)
                return
            }
            guard newName.end == statement.count else {
                refuseSyntax(at: newName.end)
                return
            }
            if refusesNewName(newName.name, kind: "group", at: index + 2) || refusesNonSuperuser("ALTER GROUP") { return }
            checkFree(newName.name, for: "group", in: &block)
            block.add("ALTER ROLE \(SQL.name(group.name)) RENAME TO \(SQL.name(newName.name));")
        default:
            refuseSyntax(at: index)
            return
        }
        run(block, tag: "ALTER GROUP")
    }

    mutating func planDropGroup() {
        typealias SQL = RedshiftStandInAccessSQL
        plan.apply(Rules.dropGroup)
        guard let group = principalName(at: 2) else {
            refuseSyntax(at: 2)
            return
        }
        guard group.end == statement.count else {
            refuseSyntax(at: group.end)
            return
        }
        if refusesNonSuperuser("DROP GROUP") { return }
        var block = RedshiftStandInAccessBlock()
        block.raise(Rules.groupMissing, ["name": group.name], when: "NOT " + SQL.exists(group.name, kind: "group"))
        dropRole(group.name, kind: "group", in: &block)
        run(block, tag: "DROP GROUP")
    }

    // MARK: Roles

    mutating func planCreateRole() {
        typealias SQL = RedshiftStandInAccessSQL
        plan.apply(Rules.createRole)
        guard let role = principalName(at: 2) else {
            refuseSyntax(at: 2)
            return
        }
        var attributes: [String: Any?] = ["kind": "role", "owner": session.user]
        var index = role.end
        if statement.isWord(index, "EXTERNALID") {
            guard let id = externalIDValue(at: index + 1) else {
                refuseSyntax(at: index + 1)
                return
            }
            attributes["external_id"] = id
            index += 2
        }
        guard index == statement.count else {
            refuseSyntax(at: index)
            return
        }
        if refusesNewName(role.name, kind: "role", at: 2) || refusesNonSuperuser("CREATE ROLE") { return }
        var block = RedshiftStandInAccessBlock()
        checkFree(role.name, for: "role", in: &block)
        block.add("CREATE ROLE \(SQL.name(role.name)) NOLOGIN;")
        block.add("PERFORM pg_standin.set_principal(\(SQL.text(role.name)), \(SQL.text(RedshiftStandInSQLText.json(attributes))));")
        run(block, tag: "CREATE ROLE")
    }

    /// Refuses ALTER or DROP of one of Redshift's system-defined roles; true when it's refused.
    mutating func refusesSystemRole(_ name: String, action: String, at index: Int) -> Bool {
        guard name.lowercased().hasPrefix("sys:") else { return false }
        refuse(Rules.systemRole, ["action": action, "name": name], at: index)
        return true
    }

    mutating func planAlterRole() {
        typealias SQL = RedshiftStandInAccessSQL
        plan.apply(Rules.alterRole)
        guard let role = principalName(at: 2) else {
            refuseSyntax(at: 2)
            return
        }
        var index = role.end
        if statement.isWord(index, "WITH") { index += 1 }
        var newName: (name: String, at: Int)?
        var attributes: [String: Any?] = [:]
        var seen: Set<String> = []
        var actions = 0
        while index < statement.count {
            if actions > 0, statement.isPunctuation(index, ",") { index += 1 }
            let word = statement.keyword(index)
            let target: Int
            switch word {
            case "RENAME", "OWNER", "EXTERNALID":
                guard statement.isWord(index + 1, "TO") else {
                    refuseSyntax(at: index + 1)
                    return
                }
                target = index + 2
            default:
                refuseSyntax(at: index)
                return
            }
            guard seen.insert(word).inserted else {
                refuse(Rules.conflictingOptions, at: index)
                return
            }
            switch word {
            case "RENAME":
                guard let name = principalName(at: target) else {
                    refuseSyntax(at: target)
                    return
                }
                newName = (name.name, target)
                index = name.end
            case "OWNER":
                guard let owner = principalName(at: target) else {
                    refuseSyntax(at: target)
                    return
                }
                attributes["owner"] = owner.name
                index = owner.end
            default:
                guard let id = externalIDValue(at: target) else {
                    refuseSyntax(at: target)
                    return
                }
                attributes["external_id"] = id
                index = target + 1
            }
            actions += 1
        }
        guard actions > 0 else {
            refuseSyntax(at: index)
            return
        }
        if refusesSystemRole(role.name, action: "alter", at: 2) { return }
        if let newName, refusesNewName(newName.name, kind: "role", at: newName.at) { return }
        if refusesNonSuperuser("ALTER ROLE") { return }
        var block = RedshiftStandInAccessBlock()
        block.raise(Rules.roleMissing, ["name": role.name], when: "NOT " + SQL.exists(role.name, kind: "role"))
        if let owner = attributes["owner"] as? String {
            block.raise(Rules.userMissing, ["name": owner], when: "NOT " + SQL.exists(owner, kind: "user"))
        }
        if !attributes.isEmpty {
            block.add("PERFORM pg_standin.set_principal(\(SQL.text(role.name)), \(SQL.text(RedshiftStandInSQLText.json(attributes))));")
        }
        if let newName {
            checkFree(newName.name, for: "role", in: &block)
            block.add("ALTER ROLE \(SQL.name(role.name)) RENAME TO \(SQL.name(newName.name));")
        }
        run(block, tag: "ALTER ROLE")
    }

    mutating func planDropRole() {
        typealias SQL = RedshiftStandInAccessSQL
        plan.apply(Rules.dropRole)
        guard let role = principalName(at: 2) else {
            refuseSyntax(at: 2)
            return
        }
        var index = role.end
        let force = statement.isWord(index, "FORCE")
        if force || statement.isWord(index, "RESTRICT") { index += 1 }
        guard index == statement.count else {
            refuseSyntax(at: index)
            return
        }
        if refusesSystemRole(role.name, action: "drop", at: 2) || refusesNonSuperuser("DROP ROLE") { return }
        var block = RedshiftStandInAccessBlock()
        block.raise(Rules.roleMissing, ["name": role.name], when: "NOT " + SQL.exists(role.name, kind: "role"))
        if !force {
            let members = "EXISTS (SELECT FROM pg_catalog.pg_auth_members m WHERE m.roleid = \(SQL.oid(role.name))"
                + " AND pg_standin.principal_kind(m.member) = '%@')"
            block.raise(Rules.roleGrantedToUser, when: members.replacingOccurrences(of: "%@", with: "user"))
            block.raise(Rules.roleGrantedToRole, when: members.replacingOccurrences(of: "%@", with: "role"))
            block.raise(Rules.roleDependsOnRole, when: "EXISTS (SELECT FROM pg_catalog.pg_auth_members m WHERE m.member = \(SQL.oid(role.name))"
                + " AND pg_standin.principal_kind(m.roleid) = 'role')")
        }
        // The role's privileges go with it, its scoped ones too; its memberships go with the server's role.
        block.add("DELETE FROM pg_standin.scoped_privileges p WHERE p.grantee = \(SQL.oid(role.name));")
        block.add("DROP OWNED BY \(SQL.name(role.name));")
        block.add("BEGIN DROP ROLE \(SQL.name(role.name)); EXCEPTION WHEN dependent_objects_still_exist THEN "
            + RedshiftStandInAccessBlock.gap("DROP ROLE of a role with privileges in another database") + " END;")
        run(block, tag: "DROP ROLE")
    }
}
