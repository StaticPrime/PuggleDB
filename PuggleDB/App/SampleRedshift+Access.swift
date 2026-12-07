#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers for the Access area: users from PG_USER and SVV_USER_INFO, groups from PG_GROUP,
/// roles and what's granted to them from SVV_ROLES, SVV_USER_GRANTS, SVV_ROLE_GRANTS and SVV_SYSTEM_PRIVILEGES; who
/// holds what from SHOW GRANTS ON, SHOW COLUMN GRANTS, SHOW GRANTS FOR and the SVV privilege views; default privileges;
/// who may use which IAM role; what a user owns; and Redshift's refusals to make a user, group or role whose name is
/// taken, or to drop one that still owns or holds something, in its words. The answers come from the made-up users,
/// groups, roles and grants (`SampleRedshiftData.swift`) and the few facts below; other changes get their done tags
/// (`baseAnswer`) and change nothing, so SHOW GRANTS lists the same grants for the whole run. It answers no GRANT or
/// REVOKE, so those on a datashare (USAGE, and EXECUTE on a procedure) reach sharing's answer (`sharingAnswer`), as
/// SEAMS.md has it.
nonisolated extension SampleRedshiftData {
    /// Column grants on made-up tables: `(database, "schema.table", column, privilege, grantee)`.
    static let accessColumnGrants: [(database: String, table: String, column: String, privilege: String, grantee: Grantee)] = [
        ("dev", "public.customers", "email", "SELECT", .user("loader")),
    ]

    /// Grants on every object of a kind in a schema (`GRANT SELECT FOR TABLES IN SCHEMA sales TO ROLE reporting`).
    static let accessScopedGrants: [(database: String, schema: String, scope: String, privilege: String, grantee: Grantee)] = [
        ("dev", "sales", "TABLES", "SELECT", .role("reporting")),
    ]

    /// The system privileges the made-up roles hold.
    static let accessSystemPrivileges: [(role: String, privilege: String)] = [
        ("auditing", "ACCESS SYSTEM TABLE"),
    ]

    /// Default privileges: what objects an owner makes later get, in one schema ("" for every schema of the database).
    /// The object type is SVV_DEFAULT_PRIVILEGES's: RELATION, FUNCTION or PROCEDURE.
    static let accessDefaultPrivileges: [(database: String, owner: String, schema: String, objectType: String, privilege: String, grantee: Grantee)] = [
        ("dev", "puggle", "sales", "RELATION", "SELECT", .group("readers")),
        ("dev", "puggle", "", "FUNCTION", "EXECUTE", .role("reporting")),
    ]

    /// Who may have Redshift take on which IAM role, for which command: an ARN, or `default` for the cluster's default.
    static let accessIAMRoleGrants: [(arn: String, command: String, grantee: Grantee)] = [
        ("arn:aws:iam::123456789012:role/pugshop-loader", "COPY", .user("loader")),
        ("default", "UNLOAD", .role("reporting")),
    ]

    /// The answer to one of the area's statements; nil for any other.
    static func accessAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        if upper.hasPrefix("SELECT USENAME, USESYSID, USECREATEDB, USESUPER, USECATUPD, VALUNTIL FROM PG_CATALOG.PG_USER") { return catalogUsers() }
        if upper.hasPrefix("SELECT * FROM SVV_USER_INFO") { return userInfo(state: state) }
        if upper.hasPrefix("SELECT GRONAME, GROSYSID, GROLIST FROM PG_CATALOG.PG_GROUP") { return groupRows() }
        if upper.hasPrefix("SELECT * FROM SVV_ROLES") { return roleRows() }
        switch upper {
        case "SELECT * FROM SVV_USER_GRANTS": return userGrantRows()
        case "SELECT * FROM SVV_ROLE_GRANTS": return roleGrantRows()
        case "SELECT * FROM SVV_SYSTEM_PRIVILEGES": return systemPrivilegeRows()
        case "SELECT * FROM SVV_DEFAULT_PRIVILEGES": return defaultPrivilegeRows(in: state.database)
        case "SELECT * FROM SVV_IAM_PRIVILEGES": return iamRoleRows()
        default: break
        }
        for (prefix, answer) in [("SHOW GRANTS ON ", grantsOn), ("SHOW COLUMN GRANTS ON TABLE ", columnGrantsOn), ("SHOW GRANTS FOR ", grantsFor)]
            where upper.hasPrefix(prefix) {
            return answer(String(text.dropFirst(prefix.count)), state)
        }
        if upper.hasPrefix("SELECT "), let answer = privilegeViewAnswer(text, upper: upper, state: state) { return answer }
        if upper.hasPrefix("SELECT DATNAME FROM PG_CATALOG.PG_DATABASE WHERE DATDBA = ") { return ownedDatabases(text) }
        if upper.hasPrefix("SELECT 'SCHEMA' AS KIND") { return ownedRelations(text, state: state) }
        if upper.hasPrefix("SELECT CASE P.PROKIND") { return ownedRoutines(text, upper: upper, state: state) }
        let words = upper.split(whereSeparator: \.isWhitespace).map(String.init)
        let name = text.split(whereSeparator: \.isWhitespace).dropFirst(2).first.map { unquote(String($0)) } ?? ""
        switch words.prefix(2).joined(separator: " ") {
        case "CREATE USER", "CREATE GROUP", "CREATE ROLE": return created(words[1], name)
        case "DROP USER": return droppedUser(name, state: state)
        case "DROP GROUP": return droppedGroup(name)
        case "DROP ROLE": return droppedRole(name, force: words.last == "FORCE")
        default: return nil
        }
    }

    // MARK: Users, groups and roles

    private static func accessFlag(_ value: Bool) -> String { value ? "t" : "f" }

    private static func catalogUsers() -> [RelationalEvent] {
        rows([("usename", "name"), ("usesysid", "integer"), ("usecreatedb", "boolean"), ("usesuper", "boolean"), ("usecatupd", "boolean"),
              ("valuntil", "abstime")],
             users.sorted { $0.name < $1.name }.map { user in
                 [user.name, String(user.id), accessFlag(user.canCreateDatabases), accessFlag(user.isSuperuser), accessFlag(user.isSystem),
                  user.isSystem ? "infinity" : user.passwordExpires]
             })
    }

    /// SVV_USER_INFO: every user to a superuser, only their own row to others.
    private static func userInfo(state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let isSuperuser = users.first { $0.name == state.user }?.isSuperuser == true
        return rows([("user_name", "text"), ("user_id", "integer"), ("createdb", "boolean"), ("superuser", "boolean"), ("catalog_update", "boolean"),
                     ("connection_limit", "text"), ("syslog_access", "text"), ("last_ddl_timestamp", "timestamp without time zone"),
                     ("session_timeout", "integer"), ("external_user_id", "text")],
                    users.filter { isSuperuser || $0.name == state.user }.sorted { $0.name < $1.name }.map { user in
                        [user.name, String(user.id), accessFlag(user.canCreateDatabases), accessFlag(user.isSuperuser), accessFlag(user.isSystem),
                         user.connectionLimit, user.isSuperuser ? "UNRESTRICTED" : "RESTRICTED", "2026-11-30 10:00:00", String(user.sessionTimeout ?? 0), nil]
                    })
    }

    private static func groupRows() -> [RelationalEvent] {
        rows([("groname", "name"), ("grosysid", "integer"), ("grolist", "integer[]")],
             groups.sorted { $0.name < $1.name }.map { group in
                 let ids = group.members.compactMap { member in users.first { $0.name == member }.map { String($0.id) } }
                 return [group.name, String(group.id), "{" + ids.joined(separator: ",") + "}"]
             })
    }

    private static func roleRows() -> [RelationalEvent] {
        rows([("role_id", "integer"), ("role_name", "character varying"), ("role_owner", "character varying"), ("external_id", "character varying")],
             roles.sorted { $0.name < $1.name }.map { [String($0.id), $0.name, $0.owner, nil] })
    }

    private static func userGrantRows() -> [RelationalEvent] {
        rows([("user_id", "integer"), ("user_name", "character varying"), ("role_id", "integer"), ("role_name", "character varying"),
              ("admin_option", "boolean")],
             users.flatMap { user in user.roles.map { role in [String(user.id), user.name, identity(of: .role(role)).id, role, "f"] } })
    }

    /// SVV_ROLE_GRANTS: each role (`role_name`) and a role granted to it (`granted_role_name`).
    private static func roleGrantRows() -> [RelationalEvent] {
        rows([("role_id", "integer"), ("role_name", "character varying"), ("granted_role_id", "integer"), ("granted_role_name", "character varying")],
             roles.flatMap { role in role.grantedTo.map { holder in [identity(of: .role(holder)).id, holder, String(role.id), role.name] } })
    }

    private static func systemPrivilegeRows() -> [RelationalEvent] {
        rows([("system_privilege", "character varying"), ("identity_id", "integer"), ("identity_name", "character varying"),
              ("identity_type", "character varying")],
             accessSystemPrivileges.map { [$0.privilege, identity(of: .role($0.role)).id, $0.role, "role"] })
    }

    private static func defaultPrivilegeRows(in database: String) -> [RelationalEvent] {
        rows([("schema_name", "character varying"), ("object_type", "character varying"), ("owner_id", "integer"), ("owner_name", "character varying"),
              ("owner_type", "character varying"), ("privilege_type", "character varying"), ("grantee_id", "integer"),
              ("grantee_name", "character varying"), ("grantee_type", "character varying"), ("admin_option", "boolean")],
             accessDefaultPrivileges.filter { $0.database == database }.map { item in
                 let grantee = identity(of: item.grantee)
                 return [item.schema.isEmpty ? nil : item.schema, item.objectType, identity(of: .user(item.owner)).id, item.owner, "user",
                         item.privilege, grantee.id, grantee.name, grantee.type, "f"]
             })
    }

    private static func iamRoleRows() -> [RelationalEvent] {
        rows([("iam_arn", "character varying"), ("command_type", "character varying"), ("identity_id", "integer"),
              ("identity_name", "character varying"), ("identity_type", "character varying")],
             accessIAMRoleGrants.map { item in
                 let grantee = identity(of: item.grantee)
                 return [item.arn, item.command, grantee.id, grantee.name, grantee.type]
             })
    }

    /// A grantee as SHOW GRANTS and the SVV views name it: its ID, its name and its `identity_type`.
    private static func identity(of grantee: Grantee) -> (id: String, name: String, type: String) {
        switch grantee {
        case .user(let name): (users.first { $0.name == name }.map { String($0.id) } ?? "0", name, "user")
        case .group(let name): (groups.first { $0.name == name }.map { String($0.id) } ?? "0", name, "group")
        case .role(let name): (roles.first { $0.name == name }.map { String($0.id) } ?? "0", name, "role")
        case .everyone: ("0", "public", "public")
        }
    }

    // MARK: Who holds what

    /// One privilege held in a made-up database: on what (`kind`: DATABASE, SCHEMA, TABLE, VIEW, FUNCTION, PROCEDURE or
    /// COLUMN), named how (a routine without its arguments, which `arguments` has), with a column's name or a schema's
    /// scope ("TABLES"), to whom, with the grant option or not, and from whom.
    private typealias HeldPrivilege = (database: String, kind: String, schema: String, name: String, arguments: String?, column: String?,
                                       scope: String?, privilege: String, grantee: Grantee, grantOption: Bool, grantor: String)

    /// Every privilege held in the made-up databases.
    private static var heldPrivileges: [HeldPrivilege] {
        var held: [HeldPrivilege] = []
        for grant in grants {
            let parts = grant.object.split(separator: ".", maxSplits: 1).map(String.init)
            for privilege in grant.privileges {
                var item: HeldPrivilege = (grant.database, grant.objectKind.uppercased(), "", grant.object, nil, nil, nil, privilege, grant.grantee,
                                           grant.withGrantOption, grant.grantor)
                switch grant.objectKind {
                case "database":
                    break
                case "schema":
                    item.schema = grant.object
                case "function", "procedure":
                    let signature = parts.last ?? grant.object
                    let open = signature.firstIndex(of: "(") ?? signature.endIndex
                    item.schema = parts.count > 1 ? parts[0] : "public"
                    item.name = String(signature[..<open])
                    item.arguments = open < signature.endIndex ? String(signature[signature.index(after: open)...].dropLast()) : ""
                default:
                    item.schema = parts.first ?? ""
                    item.name = parts.last ?? grant.object
                    let table = tables.first { $0.database == grant.database && $0.schema == item.schema && $0.name == item.name }
                    item.kind = table?.isView == true ? "VIEW" : "TABLE"
                }
                held.append(item)
            }
        }
        for grant in accessColumnGrants {
            let parts = grant.table.split(separator: ".", maxSplits: 1).map(String.init)
            held.append((grant.database, "COLUMN", parts.first ?? "", parts.last ?? "", nil, grant.column, nil, grant.privilege, grant.grantee, false,
                         "puggle"))
        }
        for grant in accessScopedGrants {
            held.append((grant.database, "SCHEMA", grant.schema, grant.schema, nil, nil, grant.scope, grant.privilege, grant.grantee, false, "puggle"))
        }
        return held
    }

    /// A schema object's name as SHOW GRANTS ON writes it (`dev.public.orders`, `public.orders`, `orders`): its database,
    /// schema and name, the session's database and `public` where it leaves them out.
    private static func target(_ written: String, state: SampleRedshiftSessionState) -> (database: String, schema: String, name: String) {
        let parts = nameParts(written)
        return (parts.count > 2 ? parts[0] : state.database, parts.count > 1 ? parts[parts.count - 2] : "public", parts.last ?? "")
    }

    /// Whether SHOW GRANTS ON and SHOW COLUMN GRANTS show `user` a grant to `grantee`: a superuser sees every grant;
    /// anyone else sees those to itself, and to a role it owns or has (dg/r_SHOW_GRANTS.html, dg/r_SHOW_COLUMN_GRANTS.html,
    /// "Required permissions"). AWS's list leaves out grants to PUBLIC and to groups.
    private static func isVisible(_ grantee: Grantee, to user: String) -> Bool {
        if users.first(where: { $0.name == user })?.isSuperuser == true { return true }
        switch grantee {
        case .user(let name): return name == user
        case .role(let name): return roles.first { $0.name == name }?.owner == user || holders(for: .user(user)).contains(.role(name))
        case .group, .everyone: return false
        }
    }

    /// SHOW GRANTS ON DATABASE, SCHEMA, TABLE or FUNCTION, with each kind's columns, listing the grants the session's
    /// user may see.
    private static func grantsOn(_ rest: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let kind = upperCase(String(rest.prefix { !$0.isWhitespace }))
        var written = String(rest.dropFirst(kind.count)).trimmingCharacters(in: .whitespaces)
        if kind == "DATABASE" {
            let name = nameParts(written).last ?? ""
            let found = heldPrivileges.filter { $0.kind == "DATABASE" && $0.name == name && isVisible($0.grantee, to: state.user) }
            return rows([("database_name", "character varying"), ("privilege_type", "character varying"), ("identity_id", "integer"),
                         ("identity_name", "character varying"), ("identity_type", "character varying"), ("admin_option", "boolean"),
                         ("privilege_scope", "character varying"), ("grantor_name", "character varying")],
                        found.map { item in
                            let grantee = identity(of: item.grantee)
                            return [item.database, item.privilege, grantee.id, grantee.name, grantee.type, accessFlag(item.grantOption),
                                    item.scope ?? "DATABASE", item.grantor]
                        })
        }
        var arguments: String?
        if kind == "FUNCTION", let open = written.firstIndex(of: "(") {
            arguments = String(written[written.index(after: open)...].dropLast()).lowercased()
            written = String(written[..<open])
        }
        let found: [HeldPrivilege]
        switch kind {
        case "SCHEMA":
            let parts = nameParts(written)
            let database = parts.count > 1 ? parts[0] : state.database
            found = heldPrivileges.filter { $0.kind == "SCHEMA" && $0.database == database && $0.schema == parts.last }
        case "TABLE":
            let object = target(written, state: state)
            found = heldPrivileges.filter { ["TABLE", "VIEW"].contains($0.kind) && $0.database == object.database && $0.schema == object.schema
                && $0.name == object.name }
        case "FUNCTION":
            let object = target(written, state: state)
            found = heldPrivileges.filter { item in
                item.kind == "FUNCTION" && item.database == object.database && item.schema == object.schema && item.name == object.name
                    && (arguments == nil || item.arguments == arguments)
            }
        default:
            return [.message(syntaxError("SHOW GRANTS ON " + rest))]
        }
        return rows([("schema_name", "character varying"), ("object_name", "character varying"), ("object_type", "character varying"),
                     ("privilege_type", "character varying"), ("identity_id", "integer"), ("identity_name", "character varying"),
                     ("identity_type", "character varying"), ("admin_option", "boolean"), ("privilege_scope", "character varying"),
                     ("database_name", "character varying"), ("grantor_name", "character varying")],
                    found.filter { isVisible($0.grantee, to: state.user) }.map { item in
                        let grantee = identity(of: item.grantee)
                        return [item.schema, item.name, item.kind == "VIEW" ? "TABLE" : item.kind, item.privilege, grantee.id, grantee.name, grantee.type,
                                accessFlag(item.grantOption), item.scope ?? (item.kind == "VIEW" ? "TABLE" : item.kind), item.database, item.grantor]
                    })
    }

    /// SHOW COLUMN GRANTS ON TABLE, listing the grants the session's user may see.
    private static func columnGrantsOn(_ rest: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let object = target(rest.trimmingCharacters(in: .whitespaces), state: state)
        let found = heldPrivileges.filter { item in
            item.kind == "COLUMN" && item.database == object.database && item.schema == object.schema && item.name == object.name
                && isVisible(item.grantee, to: state.user)
        }
        return rows([("database_name", "character varying"), ("schema_name", "character varying"), ("table_name", "character varying"),
                     ("column_name", "character varying"), ("object_type", "character varying"), ("privilege_type", "character varying"),
                     ("identity_id", "integer"), ("identity_name", "character varying"), ("identity_type", "character varying"),
                     ("admin_option", "boolean"), ("privilege_scope", "character varying"), ("grantor_name", "character varying")],
                    found.map { item in
                        let grantee = identity(of: item.grantee)
                        return [item.database, item.schema, item.name, item.column, "COLUMN", item.privilege, grantee.id, grantee.name, grantee.type,
                                accessFlag(item.grantOption), "COLUMN", item.grantor]
                    })
    }

    /// Whose grants a user or role has: its own, PUBLIC's, and a user's groups', and the roles it has (and theirs).
    private static func holders(for grantee: Grantee) -> [Grantee] {
        var queue: [String]
        var groupNames: [String] = []
        switch grantee {
        case .user(let name):
            queue = users.first { $0.name == name }?.roles ?? []
            groupNames = users.first { $0.name == name }?.groups ?? []
        case .role(let name):
            queue = roles.filter { $0.grantedTo.contains(name) }.map(\.name)
        default:
            queue = []
        }
        var roleNames: [String] = []
        while let role = queue.popLast() {
            guard !roleNames.contains(role) else { continue }
            roleNames.append(role)
            queue += roles.filter { $0.grantedTo.contains(role) }.map(\.name)
        }
        return [grantee, .everyone] + groupNames.map { .group($0) } + roleNames.map { .role($0) }
    }

    /// SHOW GRANTS FOR jane and SHOW GRANTS FOR ROLE reporting, with FROM DATABASE: what it has in that database, each
    /// row naming the grantee it has it through. Column grants aren't listed: the answer has no column for their names.
    private static func grantsFor(_ rest: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        var written = rest.trimmingCharacters(in: .whitespaces)
        var database = state.database
        if let from = keywordRange(" FROM DATABASE ", in: upperCase(written)) {
            database = nameParts(String(written[from.upperBound...])).last ?? database
            written = String(written[..<from.lowerBound])
        }
        let isRole = upperCase(written).hasPrefix("ROLE ")
        let name = unquote(isRole ? String(written.dropFirst(5)) : written)
        let known = isRole ? roles.contains(where: { $0.name == name }) : users.contains(where: { $0.name == name })
        guard known else { return [.message(error("42704", "\(isRole ? "role" : "user") \"\(name)\" does not exist"))] }
        let through = holders(for: isRole ? .role(name) : .user(name))
        let found = heldPrivileges.filter { $0.kind != "COLUMN" && $0.database == database && through.contains($0.grantee) }
        return rows([("database_name", "character varying"), ("schema_name", "character varying"), ("object_name", "character varying"),
                     ("object_type", "character varying"), ("privilege_type", "character varying"), ("identity_id", "integer"),
                     ("identity_name", "character varying"), ("identity_type", "character varying"), ("privilege_scope", "character varying"),
                     ("grantor_name", "character varying")],
                    found.map { item in
                        let grantee = identity(of: item.grantee)
                        let objectName: String? = switch item.kind {
                        case "DATABASE": nil
                        case "SCHEMA": item.schema
                        default: item.arguments.map { item.name + "(" + $0 + ")" } ?? item.name
                        }
                        return [item.database, item.kind == "DATABASE" ? nil : item.schema, objectName, item.kind == "VIEW" ? "TABLE" : item.kind,
                                item.privilege, grantee.id, grantee.name, grantee.type, item.scope ?? (item.kind == "VIEW" ? "TABLE" : item.kind),
                                item.grantor]
                    })
    }

    // MARK: The SVV privilege views

    /// A SELECT of named columns from an SVV privilege view, with `column = 'value'` conditions joined by AND; nil for a
    /// SELECT from anything else.
    private static func privilegeViewAnswer(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent]? {
        guard let from = keywordRange(" FROM ", in: upper),
              let view = text[from.upperBound...].split(whereSeparator: \.isWhitespace).first.map({ $0.lowercased() }),
              view.hasPrefix("svv_"), view.hasSuffix("_privileges") else { return nil }
        let here = heldPrivileges.filter { $0.database == state.database }
        let all: [[String: String]]
        switch view {
        case "svv_database_privileges":
            all = heldPrivileges.filter { $0.kind == "DATABASE" }.map { viewRow($0, ["database_name": $0.name, "privilege_scope": $0.scope ?? "DATABASE"]) }
        case "svv_schema_privileges":
            all = here.filter { $0.kind == "SCHEMA" }.map { viewRow($0, ["namespace_name": $0.schema, "privilege_scope": $0.scope ?? "SCHEMA"]) }
        case "svv_relation_privileges":
            all = here.filter { ["TABLE", "VIEW"].contains($0.kind) }.map { viewRow($0, ["namespace_name": $0.schema, "relation_name": $0.name]) }
        case "svv_column_privileges":
            all = here.filter { $0.kind == "COLUMN" }.map {
                viewRow($0, ["namespace_name": $0.schema, "relation_name": $0.name, "column_name": $0.column ?? ""])
            }
        case "svv_function_privileges":
            all = here.filter { ["FUNCTION", "PROCEDURE"].contains($0.kind) }.map {
                viewRow($0, ["namespace_name": $0.schema, "function_name": $0.name, "argument_types": $0.arguments ?? ""])
            }
        case "svv_language_privileges", "svv_ml_model_privileges", "svv_datashare_privileges":
            all = []
        default:
            return nil
        }
        let columns = text[text.index(text.startIndex, offsetBy: 7)..<from.lowerBound].split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let conditions = (clause("WHERE", in: text, upper: upper) ?? "")
            .replacingOccurrences(of: #"\s+(?i:and)\s+"#, with: "\u{1}", options: .regularExpression)
            .split(separator: "\u{1}").compactMap { part -> (String, String)? in
                let sides = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                return sides.count == 2 ? (sides[0].lowercased(), unquote(sides[1])) : nil
            }
        let found = all.filter { row in conditions.allSatisfy { row[$0.0] == $0.1 } }
        return rows(columns.map { ($0, $0.hasSuffix("_id") ? "integer" : $0 == "admin_option" ? "boolean" : "character varying") },
                    found.map { row in columns.map { row[$0] } })
    }

    private static func viewRow(_ item: HeldPrivilege, _ names: [String: String]) -> [String: String] {
        let grantee = identity(of: item.grantee)
        return names.merging(["privilege_type": item.privilege, "identity_id": grantee.id, "identity_name": grantee.name, "identity_type": grantee.type,
                              "admin_option": accessFlag(item.grantOption)]) { mine, _ in mine }
    }

    // MARK: What a user owns

    /// The user a `usename = '…'` condition names.
    private static func ownerName(_ text: String) -> String {
        guard let range = text.range(of: "usename = '") else { return "" }
        return String(text[range.upperBound...].prefix { $0 != "'" })
    }

    private static func ownedDatabases(_ text: String) -> [RelationalEvent] {
        let owner = ownerName(text)
        return rows([("datname", "name")], databases.filter { $0.owner == owner }.map { [$0.name] })
    }

    /// The schemas, tables and views a user owns in the connection's database (external tables aren't in pg_class).
    private static func ownedRelations(_ text: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let owner = ownerName(text)
        let ownedSchemas = schemas(in: state.database).filter { $0.owner == owner && !$0.isSystem && $0.type != "shared" }
            .map { (kind: "schema", schema: $0.name, name: $0.name) }
        let ownedTables = tables.filter { $0.database == state.database && $0.owner == owner && $0.kind != .externalTable }
            .map { (kind: $0.isView ? "view" : "table", schema: $0.schema, name: $0.name) }
        let owned = (ownedSchemas + ownedTables).sorted { ($0.schema, $0.name) < ($1.schema, $1.name) }
        return rows([("kind", "character varying"), ("schema_name", "name"), ("object_name", "name")], owned.map { [$0.kind, $0.schema, $0.name] })
    }

    /// The functions and procedures a user owns in the connection's database, with their argument types when asked.
    private static func ownedRoutines(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let owner = ownerName(text)
        let withTypes = upper.contains("OIDVECTORTYPES")
        let columns: [(name: String, type: String)] = [("kind", "character varying"), ("schema_name", "name"), ("object_name", "name")]
            + (withTypes ? [("argument_types", "text")] : [])
        return rows(columns, routines.filter { $0.database == state.database && $0.owner == owner }.map { routine in
            [routine.isProcedure ? "procedure" : "function", routine.schema, routine.name]
                + (withTypes ? [RedshiftGrantObject.argumentTypes(routine.arguments)] : [])
        })
    }

    // MARK: Changes Redshift refuses

    /// CREATE USER, GROUP or ROLE with a name that's taken.
    private static func created(_ kind: String, _ name: String) -> [RelationalEvent]? {
        let taken = switch kind {
        case "USER": users.contains { $0.name == name }
        case "GROUP": groups.contains { $0.name == name }
        default: roles.contains { $0.name == name }
        }
        return taken ? [.message(error("42710", "\(kind.lowercased()) \"\(name)\" already exists"))] : nil
    }

    /// DROP USER: refused for a user that isn't there, is signed in, owns something or holds a privilege.
    private static func droppedUser(_ name: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        guard users.contains(where: { $0.name == name }) else { return [.message(error("42704", "user \"\(name)\" does not exist"))] }
        if name == state.user { return [.message(error("55006", "user \"\(name)\" cannot be dropped because the user is currently connected"))] }
        let owns = databases.contains { $0.owner == name } || schemas.contains { $0.owner == name && !$0.isSystem } || tables.contains { $0.owner == name }
            || routines.contains { $0.owner == name }
        if owns { return [.message(error("2BP01", "user \"\(name)\" can't be dropped because the user owns some object"))] }
        if heldPrivileges.contains(where: { $0.grantee == .user(name) }) {
            return [.message(error("2BP01", "user \"\(name)\" can't be dropped because the user has a privilege on some object"))]
        }
        return [done("DROP USER")]
    }

    private static func droppedGroup(_ name: String) -> [RelationalEvent] {
        guard groups.contains(where: { $0.name == name }) else { return [.message(error("42704", "group \"\(name)\" does not exist"))] }
        if heldPrivileges.contains(where: { $0.grantee == .group(name) }) {
            return [.message(error("2BP01", "group \"\(name)\" can't be dropped because the group has a privilege on some object"))]
        }
        return [done("DROP GROUP")]
    }

    /// DROP ROLE: without FORCE, refused for a role granted to a user, or to or from another role.
    private static func droppedRole(_ name: String, force: Bool) -> [RelationalEvent] {
        guard let role = roles.first(where: { $0.name == name }) else { return [.message(error("42704", "role \"\(name)\" does not exist"))] }
        if !force {
            if !role.users.isEmpty { return [.message(error("2BP01", "cannot drop this role since it has been granted on a user"))] }
            if !role.grantedTo.isEmpty || roles.contains(where: { $0.grantedTo.contains(name) }) {
                return [.message(error("2BP01", "cannot drop this role since it depends on another role"))]
            }
        }
        return [done("DROP ROLE")]
    }
}
#endif
