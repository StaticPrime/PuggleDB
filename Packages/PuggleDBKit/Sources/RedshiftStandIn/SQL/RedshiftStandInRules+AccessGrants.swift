import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    static let grantRole = RedshiftStandInRule(
        "access.grant-role",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html", "dg/r_GRANT-examples.html"],
        summary: "GRANT ROLE gives roles to users, WITH ADMIN OPTION too, and to other roles; REVOKE [ADMIN OPTION FOR] ROLE takes them back. Each is the server's role membership, every role and user named checked first: a membership already there is left as it is, one that isn't there is passed over, and a superuser's REVOKE takes it whoever granted it. A user who isn't a superuser grants and revokes the roles they hold WITH ADMIN OPTION. Tagged GRANT or REVOKE.")

    static let roleCycle = RedshiftStandInRule(
        "access.role-cycle",
        sources: ["dg/r_GRANT-examples.html", "dg/t_role_hierarchy.html"],
        summary: "A role can't be granted to itself, or to a role it's already granted to through others. The SQLSTATE is inferred.",
        code: "0LP01", message: "cannot grant this role, a circular dependency was detected between these roles", isDocumentedText: true)

    static let systemPrivilege = RedshiftStandInRule(
        "access.system-privilege",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html", "dg/r_roles-system-privileges.html", "dg/r_SVV_SYSTEM_PRIVILEGES.html"],
        summary: "GRANT and REVOKE of system permissions (the GRANT page's list, from CREATE USER to EXPLAIN MASKING, or ALL) TO and FROM ROLE r add them to the role's list or take them away, where SVV_SYSTEM_PRIVILEGES shows them; only roles take them. What they allow counts where the stand-in's own procedures check it. Tagged GRANT or REVOKE.")

    static let objectGrant = RedshiftStandInRule(
        "access.grant",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html", "dg/r_GRANT-usage-notes.html", "dg/r_GRANT-examples.html"],
        summary: "GRANT and REVOKE of privileges on tables and views (named, or ALL TABLES IN SCHEMA), databases, schemas, functions and procedures (named with their arguments, or ALL … IN SCHEMA) and the sql and plpgsql languages, to and from users (WITH GRANT OPTION too), ROLE r, GROUP g and PUBLIC, run as the server's, one grantee at a time, each checked first as the kind it's named as. REVOKE GRANT OPTION FOR takes only the option, and RESTRICT is the default. TEMP is TEMPORARY; a table's ALL, or all eight of its privileges named, includes DROP and ALTER; a database's ALL is CREATE and TEMP. Tagged GRANT or REVOKE.")

    static let columnGrant = RedshiftStandInRule(
        "access.column-grant",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html", "dg/r_GRANT-usage-notes.html"],
        summary: "Column privileges (SELECT and UPDATE, and ALL for both) on a table's or view's columns: granting one the grantee holds on the whole table does nothing, and revoking one on the whole table takes it from the columns too.")

    static let grantOption = RedshiftStandInRule(
        "access.grant-option",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html", "dg/r_ALTER_DEFAULT_PRIVILEGES.html"],
        summary: "WITH GRANT OPTION, and REVOKE GRANT OPTION FOR, go only to users: never a group, a role or PUBLIC. The words are PostgreSQL 8.0's.",
        code: "0LP01", message: "grant options can only be granted to individual users")

    static let columnGrantOption = RedshiftStandInRule(
        "access.column-grant-option",
        sources: ["dg/r_GRANT-usage-notes.html"],
        summary: "Column privileges take no grant option. The words are the stand-in's.",
        code: "0LP01", message: "WITH GRANT OPTION isn't supported for column-level privileges")

    static let columnConflict = RedshiftStandInRule(
        "access.column-conflict",
        sources: ["dg/r_GRANT-usage-notes.html"],
        summary: "A privilege held on some of a table's columns can't be granted on the whole table, and one held on the whole table can't be revoked from its columns. The words are the stand-in's, after the page's.",
        code: "0LP01", message: "the same privilege can't be held at both the table level and the column level")

    static let lateBindingColumns = RedshiftStandInRule(
        "access.late-binding-columns",
        sources: ["dg/r_GRANT-usage-notes.html"],
        summary: "Column privileges can't be granted on a late-binding view. The words are the stand-in's.",
        code: "0A000", message: "column-level privileges can't be granted on a late-binding view")

    static let unknownPrivilege = RedshiftStandInRule(
        "access.privilege",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html"],
        summary: "A privilege GRANT and REVOKE don't know is refused. The words are PostgreSQL 8.0's.",
        code: "42601", message: "unrecognized privilege type \"{privilege}\"")

    static let invalidPrivilege = RedshiftStandInRule(
        "access.invalid-privilege",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html", "dg/r_ALTER_DEFAULT_PRIVILEGES.html", "dg/r_GRANT-usage-notes.html"],
        summary: "A privilege the kind of object doesn't take (EXECUTE on a table, INSERT on a column, SELECT for schemas) is refused. The words are PostgreSQL 8.0's.",
        code: "0LP01", message: "invalid privilege type {privilege} for {kind}")

    static let builtinFunction = RedshiftStandInRule(
        "access.builtin-function",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html"],
        summary: "GRANT and REVOKE on the functions pg_catalog defines are refused. The words are the stand-in's.",
        code: "0A000", message: "GRANT and REVOKE aren't supported for built-in functions")

    static let schemaMissing = RedshiftStandInRule(
        "access.schema-missing",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html"],
        summary: "A schema a scoped permission names that isn't there is refused. The words are PostgreSQL 8.0's.",
        code: "3F000", message: "schema \"{name}\" does not exist")

    static let privilegeGap = RedshiftStandInRule(
        "access.privilege-gap",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html", "dg/r_ALTER_DEFAULT_PRIVILEGES.html"],
        summary: "Privileges the server has no form of are refused in the stand-in's words: DROP or ALTER on a table without all of the table's other privileges, USAGE, ALTER and DROP on a database, ALTER and DROP on a schema, RULE and TRIGGER, and a default DROP without a table's other privileges.",
        isGap: true)

    static let grantGap = RedshiftStandInRule(
        "access.grant-gap",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html", "dg/r_GRANT-usage-notes.html"],
        summary: "GRANT and REVOKE of what the stand-in doesn't have are refused in its words: ASSUMEROLE, CONNECT, DEBUG, machine learning models, COPY jobs, templates, workgroups, languages other than sql and plpgsql, external tables and schemas (after Redshift's own refusal inside a transaction block), SELECT for RLS and masking policies, roles granted to PUBLIC, and scoped permissions in another database.",
        isGap: true)

    static let scopedGrant = RedshiftStandInRule(
        "access.scoped",
        sources: ["dg/r_GRANT.html", "dg/r_REVOKE.html", "dg/t_scoped-permissions.html", "dg/r_SVV_SCHEMA_PRIVILEGES.html",
                  "dg/r_SVV_DATABASE_PRIVILEGES.html"],
        summary: "Scoped permissions (FOR SCHEMAS, TABLES, FUNCTIONS, PROCEDURES or LANGUAGES IN a schema or the current database) to and from users, WITH GRANT OPTION too, and roles are kept where SVV_SCHEMA_PRIVILEGES and SVV_DATABASE_PRIVILEGES show them, ALL as each of the scope's privileges. The stand-in keeps them but doesn't apply them to the objects, a deviation. Tagged GRANT or REVOKE.")

    static let defaultPrivileges = RedshiftStandInRule(
        "access.default-privileges",
        sources: ["dg/r_ALTER_DEFAULT_PRIVILEGES.html", "dg/r_SVV_DEFAULT_PRIVILEGES.html"],
        summary: "ALTER DEFAULT PRIVILEGES [FOR USER …] [IN SCHEMA …] GRANT or REVOKE on TABLES, FUNCTIONS and PROCEDURES run as the server's, each owner and grantee checked first, one grantee at a time. The server keeps procedures' defaults with functions', so SVV_DEFAULT_PRIVILEGES shows them as FUNCTION, a deviation. Tagged ALTER DEFAULT PRIVILEGES.")

    static let securityGap = RedshiftStandInRule(
        "access.security-gap",
        sources: ["dg/r_ALTER_TABLE.html", "dg/t_rls.html", "dg/t_ddm.html"],
        summary: "ALTER TABLE … ROW LEVEL SECURITY and ALTER TABLE … MASKING, which turn row-level security and dynamic data masking on and off, are refused in the stand-in's words.",
        isGap: true)

    static let grantRules: [RedshiftStandInRule] = [
        grantRole, roleCycle, systemPrivilege, objectGrant, columnGrant, grantOption, columnGrantOption, columnConflict, lateBindingColumns,
        unknownPrivilege, invalidPrivilege, builtinFunction, schemaMissing, privilegeGap, grantGap, scopedGrant, defaultPrivileges, securityGap,
    ]

    /// The system permissions GRANT gives to roles (dg/r_GRANT.html), in its order.
    static let systemPermissions: [String] = [
        "CREATE USER", "DROP USER", "ALTER USER", "CREATE SCHEMA", "DROP SCHEMA", "ALTER DEFAULT PRIVILEGES", "ACCESS CATALOG",
        "ACCESS SYSTEM TABLE", "CREATE TABLE", "DROP TABLE", "ALTER TABLE", "CREATE OR REPLACE FUNCTION", "CREATE OR REPLACE EXTERNAL FUNCTION",
        "DROP FUNCTION", "CREATE OR REPLACE PROCEDURE", "DROP PROCEDURE", "CREATE OR REPLACE VIEW", "DROP VIEW", "CREATE MODEL", "DROP MODEL",
        "CREATE DATASHARE", "ALTER DATASHARE", "DROP DATASHARE", "CREATE LIBRARY", "DROP LIBRARY", "CREATE ROLE", "DROP ROLE", "TRUNCATE TABLE",
        "VACUUM", "ANALYZE", "CANCEL", "IGNORE RLS", "EXPLAIN RLS", "EXPLAIN MASKING",
    ]

    /// Every privilege word GRANT and REVOKE know, TEMP as TEMPORARY.
    static let privilegeWords: Set<String> = [
        "SELECT", "INSERT", "UPDATE", "DELETE", "DROP", "REFERENCES", "ALTER", "TRUNCATE", "CREATE", "USAGE", "TEMPORARY", "EXECUTE", "SHARE",
        "RULE", "TRIGGER",
    ]

    /// The scopes of scoped permissions, as FOR names them.
    static let grantScopes: Set<String> = ["SCHEMAS", "TABLES", "FUNCTIONS", "PROCEDURES", "LANGUAGES", "COPY", "TEMPLATES"]
}

// MARK: Planning

extension RedshiftStandInStatementPlanner {
    /// Whether the statement, a GRANT or REVOKE, names a datashare right after ON, TO or FROM: the sharing area's.
    var namesDatashare: Bool {
        var index = 1
        while index < statement.count {
            if statement.isPunctuation(index, "("), let close = statement.closing(index) {
                index = close + 1
                continue
            }
            if statement.isWord(index, oneOf: ["ON", "TO", "FROM"]), statement.isWord(index + 1, "DATASHARE") { return true }
            index += 1
        }
        return false
    }

    /// One grantee of GRANT or REVOKE, as it's written.
    struct Grantee {
        enum Kind {
            case user, group, role, `public`
        }

        var kind: Kind
        var name: String
        /// Where it starts.
        var at: Int
        /// Where WITH GRANT OPTION or WITH ADMIN OPTION after it starts, when it's there.
        var optionAt: Int?

        var withOption: Bool { optionAt != nil }

        /// The grantee as the server names it.
        var sql: String { kind == .public ? "PUBLIC" : RedshiftStandInAccessSQL.name(name) }

        /// Its OID as an expression: 0 for PUBLIC.
        var oid: String { kind == .public ? "0" : RedshiftStandInAccessSQL.oid(name) }
    }

    /// One privilege of GRANT or REVOKE as it's written: its words in upper case, the columns after it, where it starts.
    struct GrantPrivilege {
        var words: [String]
        var columns: [String]?
        var at: Int

        var name: String { words.joined(separator: " ") }
    }

    /// What GRANT or REVOKE names after ON.
    enum GrantTarget {
        case tables, allTables, database, schema, function, allFunctions, procedure, allProcedures, language

        /// The words the server's GRANT names the objects with.
        var sql: String {
            switch self {
            case .tables: "TABLE"
            case .allTables: "ALL TABLES IN SCHEMA"
            case .database: "DATABASE"
            case .schema: "SCHEMA"
            case .function: "FUNCTION"
            case .allFunctions: "ALL FUNCTIONS IN SCHEMA"
            case .procedure: "PROCEDURE"
            case .allProcedures: "ALL PROCEDURES IN SCHEMA"
            case .language: "LANGUAGE"
            }
        }

        /// What PostgreSQL 8.0's errors call the kind of object.
        var kind: String {
            switch self {
            case .tables, .allTables: "table"
            case .database: "database"
            case .schema: "schema"
            case .function, .allFunctions: "function"
            case .procedure, .allProcedures: "procedure"
            case .language: "language"
            }
        }

        /// The privileges GRANT takes on the kind, ALL aside.
        var privileges: Set<String> {
            switch self {
            case .tables, .allTables: ["SELECT", "INSERT", "UPDATE", "DELETE", "DROP", "REFERENCES", "ALTER", "TRUNCATE"]
            case .database: ["CREATE", "USAGE", "TEMPORARY", "ALTER", "DROP"]
            case .schema: ["CREATE", "USAGE", "ALTER", "DROP"]
            case .function, .allFunctions, .procedure, .allProcedures: ["EXECUTE"]
            case .language: ["USAGE"]
            }
        }
    }

    // MARK: Parsing

    /// The privileges from `start` up to `end`, split at commas, each with the columns in brackets after it; nil after
    /// a syntax error.
    mutating func grantPrivileges(from start: Int, before end: Int) -> [GrantPrivilege]? {
        let pieces = statement.commaSeparated(from: start, before: end)
        guard !pieces.isEmpty else {
            refuseSyntax(at: start)
            return nil
        }
        var privileges: [GrantPrivilege] = []
        for piece in pieces {
            var words: [String] = []
            var index = piece.lowerBound
            while index < piece.upperBound, statement.token(index)?.kind == .word {
                words.append(statement.keyword(index))
                index += 1
            }
            guard !words.isEmpty else {
                refuseSyntax(at: index)
                return nil
            }
            var columns: [String]?
            if index < piece.upperBound, statement.isPunctuation(index, "("), let close = statement.closing(index), close < piece.upperBound {
                var names: [String] = []
                for column in statement.commaSeparated(from: index + 1, before: close) {
                    guard column.count == 1, statement.isName(column.lowerBound), let name = statement.name(column.lowerBound, caseSensitive: caseSensitive) else {
                        refuseSyntax(at: column.lowerBound)
                        return nil
                    }
                    names.append(name)
                }
                guard !names.isEmpty else {
                    refuseSyntax(at: close)
                    return nil
                }
                columns = names
                index = close + 1
            }
            guard index == piece.upperBound else {
                refuseSyntax(at: index)
                return nil
            }
            privileges.append(GrantPrivilege(words: words, columns: columns, at: piece.lowerBound))
        }
        return privileges
    }

    /// A privilege of one word, or ALL [PRIVILEGES], in upper case with TEMP as TEMPORARY; nil after refusing it.
    mutating func singlePrivilege(_ privilege: GrantPrivilege) -> String? {
        if privilege.words == ["ALL"] || privilege.words == ["ALL", "PRIVILEGES"] { return "ALL" }
        guard privilege.words.count == 1 else {
            refuseSyntax(at: privilege.at + 1)
            return nil
        }
        let name = privilege.words[0] == "TEMP" ? "TEMPORARY" : privilege.words[0]
        guard Rules.privilegeWords.contains(name) else {
            refuse(Rules.unknownPrivilege, ["privilege": privilege.words[0].lowercased()], at: privilege.at)
            return nil
        }
        return name
    }

    /// The grantees from `index` to where they end, separated by commas; nil after a syntax error. A grantee's own
    /// option is WITH `option` OPTION (GRANT or ADMIN) after it.
    mutating func grantees(from index: Int, option: String?) -> (grantees: [Grantee], end: Int)? {
        var grantees: [Grantee] = []
        var next = index
        while true {
            let at = next
            var grantee: Grantee
            switch statement.keyword(next) {
            case "PUBLIC":
                grantee = Grantee(kind: .public, name: "public", at: at)
                next += 1
            case "GROUP", "ROLE":
                guard let name = principalName(at: next + 1) else {
                    refuseSyntax(at: next + 1)
                    return nil
                }
                grantee = Grantee(kind: statement.isWord(next, "GROUP") ? .group : .role, name: name.name, at: at)
                next = name.end
            default:
                guard let name = principalName(at: next) else {
                    refuseSyntax(at: next)
                    return nil
                }
                grantee = Grantee(kind: .user, name: name.name, at: at)
                next = name.end
            }
            if let option, statement.isWord(next, "WITH"), statement.isWord(next + 1, option), statement.isWord(next + 2, "OPTION") {
                grantee.optionAt = next
                next += 3
            }
            grantees.append(grantee)
            guard statement.isPunctuation(next, ",") else { return (grantees, next) }
            next += 1
        }
    }

    /// Checks, in `block`, that each grantee is there as the kind it's named as.
    func checkGrantees(_ grantees: [Grantee], in block: inout RedshiftStandInAccessBlock) {
        typealias SQL = RedshiftStandInAccessSQL
        for grantee in grantees {
            switch grantee.kind {
            case .user: block.raise(Rules.userMissing, ["name": grantee.name], when: "NOT " + SQL.exists(grantee.name, kind: "user"))
            case .group: block.raise(Rules.groupMissing, ["name": grantee.name], when: "NOT " + SQL.exists(grantee.name, kind: "group"))
            case .role: block.raise(Rules.roleMissing, ["name": grantee.name], when: "NOT " + SQL.exists(grantee.name, kind: "role"))
            case .public: break
            }
        }
    }

    /// Refuses a grant option for a grantee that isn't a user: WITH GRANT OPTION after it, or REVOKE GRANT OPTION FOR
    /// (`optionOnly`); true when it's refused.
    mutating func refusesGrantOption(_ grantees: [Grantee], optionOnly: Bool) -> Bool {
        guard let grantee = grantees.first(where: { $0.kind != .user && ($0.withOption || optionOnly) }) else { return false }
        refuse(Rules.grantOption, at: grantee.optionAt ?? grantee.at)
        return true
    }

    /// The name of an object whose parts are at `parts`, as the server reads it: each part folded as Redshift folds
    /// names, quoted; a table name that starts with # is a temporary table's.
    func objectName(_ parts: [Int]) -> String {
        var names = parts.map { statement.name($0, caseSensitive: caseSensitive) ?? statement.text($0) }
        if names.count == 1, names[0].hasPrefix("#") { names = ["pg_temp", String(names[0].dropFirst())] }
        return names.map(RedshiftStandInSQLText.quotedName).joined(separator: ".")
    }

    // MARK: GRANT and REVOKE

    mutating func planGrant(isGrant: Bool, context: RedshiftStandInRewriteContext) {
        let command = isGrant ? "GRANT" : "REVOKE"
        var index = 1
        var optionFor: String?
        if !isGrant, statement.isWord(1, oneOf: ["GRANT", "ADMIN"]), statement.isWord(2, "OPTION") {
            optionFor = statement.keyword(1)
            // The scoped forms write REVOKE GRANT OPTION without FOR.
            index = statement.isWord(3, "FOR") ? 4 : 3
        }
        if statement.isWord(index, "ROLE"), optionFor != "GRANT" {
            planRoleGrant(isGrant: isGrant, from: index, adminOnly: optionFor == "ADMIN")
            return
        }
        if optionFor == "ADMIN" {
            refuseSyntax(at: index)
            return
        }
        // The privileges end at ON, at FOR before a scope, or at TO or FROM.
        let target = isGrant ? "TO" : "FROM"
        var split = index
        while split < statement.count {
            if statement.isPunctuation(split, "("), let close = statement.closing(split) {
                split = close + 1
                continue
            }
            if statement.isWord(split, "ON") || statement.isWord(split, target) { break }
            if statement.isWord(split, "FOR"), statement.isWord(split + 1, oneOf: Rules.grantScopes) { break }
            split += 1
        }
        guard split < statement.count, split > index else {
            refuseSyntax(at: split)
            return
        }
        guard let privileges = grantPrivileges(from: index, before: split) else { return }
        if let special = privileges.first(where: { ["ASSUMEROLE", "CONNECT", "DEBUG"].contains($0.words[0]) }) {
            plan.apply(Rules.grantGap)
            gap("\(command) \(special.words[0])", rule: Rules.grantGap, at: special.at)
            return
        }
        switch statement.keyword(split) {
        case "ON":
            planObjectGrant(isGrant: isGrant, privileges: privileges, on: split, optionOnly: optionFor != nil, context: context)
        case "FOR":
            planScopedGrant(isGrant: isGrant, privileges: privileges, at: split, optionOnly: optionFor != nil)
        default:
            guard optionFor == nil else {
                refuseSyntax(at: 1)
                return
            }
            planSystemGrant(isGrant: isGrant, privileges: privileges, at: split)
        }
    }

    // MARK: Roles

    /// GRANT ROLE r [, …] TO users and roles; REVOKE [ADMIN OPTION FOR] ROLE r [, …] FROM them.
    mutating func planRoleGrant(isGrant: Bool, from start: Int, adminOnly: Bool) {
        typealias SQL = RedshiftStandInAccessSQL
        let command = isGrant ? "GRANT" : "REVOKE"
        plan.apply(Rules.grantRole)
        var roles: [String] = []
        var index = start
        while true {
            if statement.isWord(index, "ROLE") {
                index += 1
            } else if roles.isEmpty {
                refuseSyntax(at: index)
                return
            }
            guard let role = principalName(at: index) else {
                refuseSyntax(at: index)
                return
            }
            roles.append(role.name)
            index = role.end
            guard statement.isPunctuation(index, ",") else { break }
            index += 1
        }
        guard statement.isWord(index, isGrant ? "TO" : "FROM") else {
            refuseSyntax(at: index)
            return
        }
        guard let parsed = grantees(from: index + 1, option: isGrant ? "ADMIN" : nil) else { return }
        guard parsed.end == statement.count else {
            refuseSyntax(at: parsed.end)
            return
        }
        for grantee in parsed.grantees {
            switch grantee.kind {
            case .group:
                refuseSyntax(at: grantee.at)
                return
            case .public:
                plan.apply(Rules.grantGap)
                gap("\(command) ROLE … \(isGrant ? "TO" : "FROM") PUBLIC", rule: Rules.grantGap, at: grantee.at)
                return
            case .role where grantee.withOption || adminOnly:
                refuseSyntax(at: grantee.optionAt ?? grantee.at)
                return
            default:
                break
            }
        }
        var block = RedshiftStandInAccessBlock()
        for role in roles {
            block.raise(Rules.roleMissing, ["name": role], when: "NOT " + SQL.exists(role, kind: "role"))
        }
        checkGrantees(parsed.grantees, in: &block)
        if !session.isSuperuser {
            // The server lets a member WITH ADMIN OPTION grant a role; Redshift lets its owner too.
            for role in roles {
                let admin = "pg_catalog.pg_has_role(current_user, \(SQL.oid(role)), 'MEMBER WITH ADMIN OPTION')"
                block.gap("\(command) ROLE by the role's owner, who doesn't hold it WITH ADMIN OPTION",
                          when: "NOT \(admin) AND coalesce(pg_standin.role_setting(\(SQL.oid(role)), 'owner') = current_user::text, false)")
                block.raise(Rules.superuserOnly, when: "NOT " + admin)
            }
        }
        if isGrant {
            for role in roles {
                for grantee in parsed.grantees where grantee.kind == .role {
                    block.raise(Rules.roleCycle, when: "\(SQL.text(role)) = \(SQL.text(grantee.name)) OR pg_catalog.pg_has_role(\(SQL.oid(role)), \(SQL.oid(grantee.name)), 'MEMBER')")
                }
            }
        }
        for role in roles {
            for grantee in parsed.grantees {
                if isGrant {
                    block.add("IF NOT \(SQL.isMember(grantee.name, of: role, admin: grantee.withOption)) THEN GRANT \(SQL.name(role)) TO \(SQL.name(grantee.name))"
                        + (grantee.withOption ? " WITH ADMIN OPTION" : "") + "; END IF;")
                } else if session.isSuperuser {
                    // Whoever granted it.
                    block.declare("grantor_name text")
                    block.add("FOR grantor_name IN SELECT g.rolname FROM pg_catalog.pg_auth_members m JOIN pg_catalog.pg_roles g ON g.oid = m.grantor"
                        + " WHERE m.roleid = \(SQL.oid(role)) AND m.member = \(SQL.oid(grantee.name))" + (adminOnly ? " AND m.admin_option" : "")
                        + " LOOP EXECUTE pg_catalog.format('REVOKE \(adminOnly ? "ADMIN OPTION FOR " : "")%I FROM %I GRANTED BY %I', "
                        + "\(SQL.text(role)), \(SQL.text(grantee.name)), grantor_name); END LOOP;")
                } else {
                    block.add("IF \(SQL.isMember(grantee.name, of: role, admin: adminOnly)) THEN REVOKE \(adminOnly ? "ADMIN OPTION FOR " : "")"
                        + "\(SQL.name(role)) FROM \(SQL.name(grantee.name)); END IF;")
                }
            }
        }
        run(block, tag: command)
    }

    // MARK: System permissions

    /// GRANT { permission [, …] | ALL } TO ROLE r [, …], and REVOKE … FROM ROLE r.
    mutating func planSystemGrant(isGrant: Bool, privileges: [GrantPrivilege], at split: Int) {
        typealias SQL = RedshiftStandInAccessSQL
        let command = isGrant ? "GRANT" : "REVOKE"
        plan.apply(Rules.systemPrivilege)
        var names: [String] = []
        for privilege in privileges {
            guard privilege.columns == nil else {
                refuseSyntax(at: privilege.at + privilege.words.count)
                return
            }
            if privilege.words == ["ALL"] || privilege.words == ["ALL", "PRIVILEGES"], privileges.count == 1 {
                names = Rules.systemPermissions
                break
            }
            guard Rules.systemPermissions.contains(privilege.name) else {
                // A privilege on an object without its ON.
                let isObjectPrivilege = privilege.words.count == 1 && Rules.privilegeWords.contains(privilege.words[0] == "TEMP" ? "TEMPORARY" : privilege.words[0])
                refuseSyntax(at: isObjectPrivilege ? split : privilege.at)
                return
            }
            if !names.contains(privilege.name) { names.append(privilege.name) }
        }
        guard let parsed = grantees(from: split + 1, option: isGrant ? "GRANT" : nil) else { return }
        var end = parsed.end
        if !isGrant, statement.isWord(end, "RESTRICT") { end += 1 }
        guard end == statement.count else {
            refuseSyntax(at: end)
            return
        }
        // CREATE MODEL alone also goes to users, groups and PUBLIC, as a machine learning permission.
        if names == ["CREATE MODEL"], parsed.grantees.contains(where: { $0.kind != .role || $0.withOption }) {
            plan.apply(Rules.grantGap)
            gap("\(command) CREATE MODEL for machine learning models", rule: Rules.grantGap, at: privileges[0].at)
            return
        }
        for grantee in parsed.grantees where grantee.kind != .role || grantee.withOption {
            refuseSyntax(at: grantee.kind != .role ? grantee.at : grantee.optionAt ?? grantee.at)
            return
        }
        var block = RedshiftStandInAccessBlock()
        checkGrantees(parsed.grantees, in: &block)
        for grantee in parsed.grantees {
            for name in names {
                block.add("PERFORM pg_standin.set_system_privilege(\(SQL.text(grantee.name)), \(SQL.text(name)), \(isGrant));")
            }
        }
        run(block, tag: command)
    }

    // MARK: Objects

    /// GRANT and REVOKE … ON tables, databases, schemas, functions, procedures and languages.
    mutating func planObjectGrant(isGrant: Bool, privileges: [GrantPrivilege], on: Int, optionOnly: Bool, context: RedshiftStandInRewriteContext) {
        typealias SQL = RedshiftStandInAccessSQL
        let command = isGrant ? "GRANT" : "REVOKE"
        plan.apply(Rules.objectGrant)
        var index = on + 1
        let target: GrantTarget
        switch statement.keyword(index) {
        case "TABLE":
            target = .tables
            index += 1
        case "ALL":
            guard statement.isWord(index + 1, oneOf: ["TABLES", "FUNCTIONS", "PROCEDURES"]) else {
                refuseSyntax(at: index + 1)
                return
            }
            for (offset, word) in ["IN", "SCHEMA"].enumerated() where !statement.isWord(index + 2 + offset, word) {
                refuseSyntax(at: index + 2 + offset)
                return
            }
            switch statement.keyword(index + 1) {
            case "TABLES": target = .allTables
            case "FUNCTIONS": target = .allFunctions
            default: target = .allProcedures
            }
            index += 4
        case "DATABASE":
            target = .database
            index += 1
        case "SCHEMA":
            target = .schema
            index += 1
        case "FUNCTION":
            target = .function
            index += 1
        case "PROCEDURE":
            target = .procedure
            index += 1
        case "LANGUAGE":
            target = .language
            index += 1
        case "EXTERNAL":
            plan.apply(Rules.grantGap)
            if context.isInBlock {
                refuse(Rules.runAlone, ["command": command], at: 0)
            } else {
                gap("\(command) on external tables and schemas", rule: Rules.grantGap, at: index)
            }
            return
        case "COPY", "TEMPLATE", "MODEL", "WORKGROUP":
            let what = ["COPY": "COPY jobs", "TEMPLATE": "templates", "MODEL": "machine learning models", "WORKGROUP": "workgroups"][statement.keyword(index)] ?? ""
            plan.apply(Rules.grantGap)
            gap("\(command) on \(what)", rule: Rules.grantGap, at: index)
            return
        default:
            target = .tables
        }
        guard let end = statement.firstWord(isGrant ? "TO" : "FROM", from: index) else {
            refuseSyntax(at: statement.count)
            return
        }
        // The objects.
        var objects: [String] = []
        let pieces = statement.commaSeparated(from: index, before: end)
        guard !pieces.isEmpty else {
            refuseSyntax(at: index)
            return
        }
        for piece in pieces {
            guard let name = statement.qualifiedName(at: piece.lowerBound) else {
                refuseSyntax(at: piece.lowerBound)
                return
            }
            var object = objectName(name.parts)
            var next = name.end
            if target == .function || target == .procedure, statement.isPunctuation(next, "("), let close = statement.closing(next) {
                object += "(" + (close > next + 1 ? statement.text(next + 1, through: close - 1) : "") + ")"
                next = close + 1
            }
            guard next == piece.upperBound else {
                refuseSyntax(at: next)
                return
            }
            if target == .language {
                let language = statement.name(name.parts[0], caseSensitive: caseSensitive) ?? ""
                guard name.parts.count == 1, ["sql", "plpgsql"].contains(language) else {
                    plan.apply(Rules.grantGap)
                    gap("\(command) on languages other than sql and plpgsql", rule: Rules.grantGap, at: piece.lowerBound)
                    return
                }
            }
            objects.append(object)
        }
        if statement.isWord(end + 1, oneOf: ["RLS", "MASKING"]), statement.isWord(end + 2, "POLICY") {
            plan.apply(Rules.grantGap)
            gap("\(command) SELECT for RLS and masking policies", rule: Rules.grantGap, at: end + 1)
            return
        }
        guard let parsed = grantees(from: end + 1, option: isGrant ? "GRANT" : nil) else { return }
        var last = parsed.end
        if !isGrant, statement.isWord(last, "RESTRICT") { last += 1 }
        guard last == statement.count else {
            refuseSyntax(at: last)
            return
        }

        // The privileges, as the server has them.
        var named: [String] = []
        var columnPrivileges: [(privilege: String, columns: [String])] = []
        var hasAll = false
        for privilege in privileges {
            guard let name = singlePrivilege(privilege) else { return }
            if let columns = privilege.columns {
                guard target == .tables else {
                    refuseSyntax(at: privilege.at + privilege.words.count)
                    return
                }
                guard ["SELECT", "UPDATE", "ALL"].contains(name) else {
                    refuse(Rules.invalidPrivilege, ["privilege": name, "kind": "column"], at: privilege.at)
                    return
                }
                plan.apply(Rules.columnGrant)
                for each in name == "ALL" ? ["SELECT", "UPDATE"] : [name] {
                    columnPrivileges.append((each, columns))
                }
                continue
            }
            if name == "ALL" {
                hasAll = true
                continue
            }
            guard target.privileges.contains(name) else {
                if name == "RULE" || name == "TRIGGER", target == .tables || target == .allTables {
                    gap("GRANT and REVOKE of RULE and TRIGGER", rule: Rules.privilegeGap, at: privilege.at)
                } else {
                    refuse(Rules.invalidPrivilege, ["privilege": name, "kind": target.kind], at: privilege.at)
                }
                return
            }
            if !named.contains(name) { named.append(name) }
        }
        let serverPrivileges: [String]
        switch target {
        case .tables, .allTables:
            if hasAll || Set(named).isSuperset(of: target.privileges) {
                serverPrivileges = ["ALL"]
            } else if let refused = named.first(where: { $0 == "DROP" || $0 == "ALTER" }) {
                gap("\(refused) on a table without all of the table's other privileges", rule: Rules.privilegeGap,
                    at: privileges.first { $0.words == [refused] }?.at)
                return
            } else {
                serverPrivileges = named
            }
        case .database:
            if let refused = named.first(where: { ["USAGE", "ALTER", "DROP"].contains($0) }) {
                gap("\(refused) on a database", rule: Rules.privilegeGap, at: privileges.first { $0.words == [refused] }?.at)
                return
            }
            // A database's ALL is CREATE and TEMP: the server's CONNECT, which Redshift doesn't have, stays.
            serverPrivileges = hasAll ? ["CREATE", "TEMPORARY"] : named
        case .schema:
            if let refused = named.first(where: { ["ALTER", "DROP"].contains($0) }) {
                gap("\(refused) on a schema", rule: Rules.privilegeGap, at: privileges.first { $0.words == [refused] }?.at)
                return
            }
            serverPrivileges = hasAll ? ["ALL"] : named
        case .function, .allFunctions, .procedure, .allProcedures:
            serverPrivileges = hasAll || !named.isEmpty ? ["EXECUTE"] : []
        case .language:
            serverPrivileges = hasAll || !named.isEmpty ? ["USAGE"] : []
        }

        // Who may have what.
        if refusesGrantOption(parsed.grantees, optionOnly: optionOnly) { return }
        if !columnPrivileges.isEmpty, let grantee = parsed.grantees.first(where: { $0.withOption }) ?? (optionOnly ? parsed.grantees.first : nil) {
            refuse(Rules.columnGrantOption, at: grantee.optionAt ?? 1)
            return
        }

        var block = RedshiftStandInAccessBlock()
        checkGrantees(parsed.grantees, in: &block)
        if target == .function {
            for object in objects {
                block.raise(Rules.builtinFunction, when: "EXISTS (SELECT FROM pg_catalog.pg_proc p WHERE p.oid = pg_catalog.to_regprocedure(\(SQL.text(object)))"
                    + " AND p.pronamespace = 'pg_catalog'::regnamespace)")
            }
        }
        let tableLevel = serverPrivileges.contains("ALL") ? ["SELECT", "UPDATE"] : serverPrivileges.filter { $0 == "SELECT" || $0 == "UPDATE" }
        for grantee in parsed.grantees where target == .tables {
            for table in objects {
                if isGrant {
                    for privilege in tableLevel {
                        block.raise(Rules.columnConflict, when: Self.holdsOnColumns(grantee, privilege, table))
                    }
                    if !columnPrivileges.isEmpty {
                        block.raise(Rules.lateBindingColumns, when: "EXISTS (SELECT FROM pg_standin.view_attributes v WHERE v.reloid = pg_catalog.to_regclass(\(SQL.text(table))) AND v.late_binding)")
                    }
                } else {
                    for privilege in Set(columnPrivileges.map(\.privilege)).sorted() {
                        block.raise(Rules.columnConflict, when: Self.holdsOnTable(grantee, privilege, table))
                    }
                }
            }
        }
        let objectList = target.sql + " " + objects.joined(separator: ", ")
        for grantee in parsed.grantees {
            if !serverPrivileges.isEmpty {
                let list = serverPrivileges.joined(separator: ", ")
                block.add(isGrant ? "GRANT \(list) ON \(objectList) TO \(grantee.sql)" + (grantee.withOption ? " WITH GRANT OPTION;" : ";")
                    : "REVOKE " + (optionOnly ? "GRANT OPTION FOR " : "") + "\(list) ON \(objectList) FROM \(grantee.sql);")
            }
            for (privilege, columns) in columnPrivileges {
                let names = columns.map(SQL.name).joined(separator: ", ")
                for table in objects {
                    if isGrant {
                        // One held on the whole table already covers the columns.
                        block.add("IF NOT \(Self.holdsOnTable(grantee, privilege, table)) THEN GRANT \(privilege) (\(names)) ON TABLE \(table) TO \(grantee.sql); END IF;")
                    } else {
                        block.add("REVOKE \(privilege) (\(names)) ON TABLE \(table) FROM \(grantee.sql);")
                    }
                }
            }
        }
        run(block, tag: command)
    }

    /// Whether `grantee` holds `privilege` on the whole of `table` (a name as the server reads it).
    static func holdsOnTable(_ grantee: Grantee, _ privilege: String, _ table: String) -> String {
        "EXISTS (SELECT FROM pg_catalog.pg_class c CROSS JOIN LATERAL pg_catalog.aclexplode(c.relacl) e"
            + " WHERE c.oid = pg_catalog.to_regclass(\(RedshiftStandInAccessSQL.text(table))) AND e.grantee = \(grantee.oid) AND e.privilege_type = '\(privilege)')"
    }

    /// Whether `grantee` holds `privilege` on one of `table`'s columns.
    static func holdsOnColumns(_ grantee: Grantee, _ privilege: String, _ table: String) -> String {
        "EXISTS (SELECT FROM pg_catalog.pg_attribute a CROSS JOIN LATERAL pg_catalog.aclexplode(a.attacl) e"
            + " WHERE a.attrelid = pg_catalog.to_regclass(\(RedshiftStandInAccessSQL.text(table))) AND a.attnum > 0 AND NOT a.attisdropped"
            + " AND e.grantee = \(grantee.oid) AND e.privilege_type = '\(privilege)')"
    }

    // MARK: Scoped permissions

    /// GRANT … FOR { SCHEMAS | TABLES | FUNCTIONS | PROCEDURES | LANGUAGES } IN { SCHEMA s [DATABASE d] | DATABASE d } TO
    /// users and roles, and REVOKE … FROM them.
    mutating func planScopedGrant(isGrant: Bool, privileges: [GrantPrivilege], at forIndex: Int, optionOnly: Bool) {
        typealias SQL = RedshiftStandInAccessSQL
        let command = isGrant ? "GRANT" : "REVOKE"
        plan.apply(Rules.scopedGrant)
        var index = forIndex + 1
        let scope = statement.keyword(index)
        if scope == "COPY" || scope == "TEMPLATES" {
            plan.apply(Rules.grantGap)
            gap("\(command) for \(scope == "COPY" ? "COPY jobs" : "templates")", rule: Rules.grantGap, at: index)
            return
        }
        index += 1
        guard statement.isWord(index, "IN") else {
            refuseSyntax(at: index)
            return
        }
        index += 1
        var schema: String?
        var database: String?
        if statement.isWord(index, "SCHEMA"), ["TABLES", "FUNCTIONS", "PROCEDURES"].contains(scope) {
            guard let name = statement.qualifiedName(at: index + 1), name.parts.count <= 2 else {
                refuseSyntax(at: index + 1)
                return
            }
            let parts = name.parts.map { statement.name($0, caseSensitive: caseSensitive) ?? "" }
            schema = parts[parts.count - 1]
            database = parts.count == 2 ? parts[0] : nil
            index = name.end
            if database == nil, statement.isWord(index, "DATABASE") {
                guard statement.isName(index + 1), let name = statement.name(index + 1, caseSensitive: caseSensitive) else {
                    refuseSyntax(at: index + 1)
                    return
                }
                database = name
                index += 2
            }
        } else if statement.isWord(index, "DATABASE") {
            guard statement.isName(index + 1), let name = statement.name(index + 1, caseSensitive: caseSensitive) else {
                refuseSyntax(at: index + 1)
                return
            }
            database = name
            index += 2
        } else {
            refuseSyntax(at: index)
            return
        }
        guard statement.isWord(index, isGrant ? "TO" : "FROM") else {
            refuseSyntax(at: index)
            return
        }
        guard let parsed = grantees(from: index + 1, option: isGrant ? "GRANT" : nil) else { return }
        guard parsed.end == statement.count else {
            refuseSyntax(at: parsed.end)
            return
        }
        for grantee in parsed.grantees where grantee.kind == .group || grantee.kind == .public {
            refuseSyntax(at: grantee.at)
            return
        }
        let allowed: [String] = switch scope {
        case "SCHEMAS": ["CREATE", "USAGE", "ALTER", "DROP"]
        case "TABLES": ["SELECT", "INSERT", "UPDATE", "DELETE", "DROP", "ALTER", "TRUNCATE", "REFERENCES"]
        case "LANGUAGES": ["USAGE"]
        default: ["EXECUTE"]
        }
        var names: [String] = []
        for privilege in privileges {
            guard privilege.columns == nil else {
                refuseSyntax(at: privilege.at + privilege.words.count)
                return
            }
            guard let name = singlePrivilege(privilege) else { return }
            if name == "ALL" {
                names = allowed
                continue
            }
            guard allowed.contains(name) else {
                refuse(Rules.invalidPrivilege, ["privilege": name, "kind": scope.lowercased()], at: privilege.at)
                return
            }
            if !names.contains(name) { names.append(name) }
        }
        if refusesGrantOption(parsed.grantees, optionOnly: optionOnly) || refusesNonSuperuser("\(command) of scoped permissions") { return }

        var block = RedshiftStandInAccessBlock()
        if let database {
            block.gap("scoped permissions in another database", when: "\(SQL.text(database)) <> current_database()")
        }
        if let schema {
            block.raise(Rules.schemaMissing, ["name": schema], when: "NOT EXISTS (SELECT FROM pg_catalog.pg_namespace n WHERE n.nspname = \(SQL.text(schema)))")
        }
        checkGrantees(parsed.grantees, in: &block)
        let place = "'\(schema == nil ? "DATABASE" : "SCHEMA")', \(SQL.text(schema ?? "")), '\(scope)'"
        let match = "p.scope = '\(schema == nil ? "DATABASE" : "SCHEMA")' AND p.schema_name = \(SQL.text(schema ?? "")) AND p.object_type = '\(scope)'"
            + " AND p.privilege = ANY (ARRAY[\(names.map { "'\($0)'" }.joined(separator: ", "))])"
        for grantee in parsed.grantees {
            if isGrant {
                for name in names {
                    block.add("INSERT INTO pg_standin.scoped_privileges AS p (scope, schema_name, object_type, privilege, grantee, admin_option)"
                        + " VALUES (\(place), '\(name)', \(grantee.oid), \(grantee.withOption))"
                        + " ON CONFLICT (scope, schema_name, object_type, privilege, grantee) DO UPDATE SET admin_option = p.admin_option OR excluded.admin_option;")
                }
            } else if optionOnly {
                block.add("UPDATE pg_standin.scoped_privileges p SET admin_option = false WHERE \(match) AND p.grantee = \(grantee.oid);")
            } else {
                block.add("DELETE FROM pg_standin.scoped_privileges p WHERE \(match) AND p.grantee = \(grantee.oid);")
            }
        }
        run(block, tag: command)
    }

    // MARK: ALTER DEFAULT PRIVILEGES

    mutating func planDefaultPrivileges() {
        typealias SQL = RedshiftStandInAccessSQL
        plan.apply(Rules.defaultPrivileges)
        guard statement.isWord(2, "PRIVILEGES") else {
            refuseSyntax(at: 2)
            return
        }
        var index = 3
        var owners: [String] = []
        var schemas: [String] = []
        while statement.isWord(index, oneOf: ["FOR", "IN"]) {
            if statement.isWord(index, "FOR") {
                guard owners.isEmpty, statement.isWord(index + 1, "USER") else {
                    refuseSyntax(at: index + 1)
                    return
                }
                guard let names = principalNames(from: index + 2) else { return }
                owners = names.names
                index = names.end
            } else {
                guard schemas.isEmpty, statement.isWord(index + 1, "SCHEMA") else {
                    refuseSyntax(at: index + 1)
                    return
                }
                var next = index + 2
                while true {
                    guard statement.isName(next), let name = statement.name(next, caseSensitive: caseSensitive) else {
                        refuseSyntax(at: next)
                        return
                    }
                    schemas.append(name)
                    next += 1
                    guard statement.isPunctuation(next, ",") else { break }
                    next += 1
                }
                index = next
            }
        }
        let isGrant = statement.isWord(index, "GRANT")
        guard isGrant || statement.isWord(index, "REVOKE") else {
            refuseSyntax(at: index)
            return
        }
        var start = index + 1
        let optionOnly = !isGrant && statement.isWord(start, "GRANT") && statement.isWord(start + 1, "OPTION") && statement.isWord(start + 2, "FOR")
        if optionOnly { start += 3 }
        guard let on = statement.firstWord("ON", from: start) else {
            refuseSyntax(at: statement.count)
            return
        }
        guard let privileges = grantPrivileges(from: start, before: on) else { return }
        let kind = statement.keyword(on + 1)
        guard ["TABLES", "FUNCTIONS", "PROCEDURES"].contains(kind) else {
            refuseSyntax(at: on + 1)
            return
        }
        guard statement.isWord(on + 2, isGrant ? "TO" : "FROM") else {
            refuseSyntax(at: on + 2)
            return
        }
        guard let parsed = grantees(from: on + 3, option: isGrant ? "GRANT" : nil) else { return }
        var end = parsed.end
        if !isGrant, statement.isWord(end, "RESTRICT") { end += 1 }
        guard end == statement.count else {
            refuseSyntax(at: end)
            return
        }
        let allowed: Set<String> = kind == "TABLES" ? ["SELECT", "INSERT", "UPDATE", "DELETE", "DROP", "REFERENCES", "TRUNCATE"] : ["EXECUTE"]
        var names: [String] = []
        var hasAll = false
        for privilege in privileges {
            guard privilege.columns == nil else {
                refuseSyntax(at: privilege.at + privilege.words.count)
                return
            }
            guard let name = singlePrivilege(privilege) else { return }
            if name == "ALL" {
                hasAll = true
                continue
            }
            guard allowed.contains(name) else {
                refuse(Rules.invalidPrivilege, ["privilege": name, "kind": kind == "TABLES" ? "table" : "function"], at: privilege.at)
                return
            }
            if !names.contains(name) { names.append(name) }
        }
        if kind == "TABLES" {
            if hasAll || Set(names).isSuperset(of: allowed) {
                names = ["ALL"]
            } else if names.contains("DROP") {
                gap("a default DROP without a table's other privileges", rule: Rules.privilegeGap, at: privileges.first { $0.words == ["DROP"] }?.at)
                return
            }
        } else {
            names = ["EXECUTE"]
        }
        if refusesGrantOption(parsed.grantees, optionOnly: optionOnly) { return }
        if !session.isSuperuser, owners.contains(where: { $0 != session.user }) {
            gap("ALTER DEFAULT PRIVILEGES for another user by a user who isn't a superuser", rule: Rules.notSuperuserGap, at: 3)
            return
        }

        var block = RedshiftStandInAccessBlock()
        for owner in owners {
            block.raise(Rules.userMissing, ["name": owner], when: "NOT " + SQL.exists(owner, kind: "user"))
        }
        checkGrantees(parsed.grantees, in: &block)
        let prefix = "ALTER DEFAULT PRIVILEGES" + (owners.isEmpty ? "" : " FOR ROLE " + owners.map(SQL.name).joined(separator: ", "))
            + (schemas.isEmpty ? "" : " IN SCHEMA " + schemas.map(SQL.name).joined(separator: ", "))
        // The server keeps procedures' defaults with functions'.
        let objects = kind == "TABLES" ? "TABLES" : "FUNCTIONS"
        let list = names.joined(separator: ", ")
        for grantee in parsed.grantees {
            block.add(prefix + (isGrant ? " GRANT \(list) ON \(objects) TO \(grantee.sql)" + (grantee.withOption ? " WITH GRANT OPTION;" : ";")
                : " REVOKE " + (optionOnly ? "GRANT OPTION FOR " : "") + "\(list) ON \(objects) FROM \(grantee.sql);"))
        }
        run(block, tag: "ALTER DEFAULT PRIVILEGES")
    }

    // MARK: Row-level security and masking

    /// ALTER TABLE t ROW LEVEL SECURITY … and ALTER TABLE t MASKING …: refused as a gap. False, with nothing planned, for
    /// any other ALTER TABLE.
    mutating func planTableSecurity() -> Bool {
        guard let name = statement.qualifiedName(at: 2) else { return false }
        let at = name.end
        let rowLevel = statement.isWord(at, "ROW") && statement.isWord(at + 1, "LEVEL") && statement.isWord(at + 2, "SECURITY")
        guard rowLevel || statement.isWord(at, "MASKING") else { return false }
        plan.apply(Rules.securityGap)
        gap(rowLevel ? "ALTER TABLE … ROW LEVEL SECURITY" : "ALTER TABLE … MASKING", rule: Rules.securityGap, at: at)
        return true
    }
}
