import Foundation

// MARK: Roles

/// A role, as SVV_ROLES lists it: privileges and other roles held together, granted to users and to roles, and the only
/// kind of grantee system privileges go to. A role can't share a user's name (dg/r_CREATE_ROLE.html).
public struct RedshiftRole: Hashable, Sendable, Identifiable {
    public var name: String
    public var roleID: Int?
    /// The user who owns it; empty for Redshift's own roles.
    public var owner: String
    /// Its ID at an identity provider; empty for none.
    public var externalID: String

    public init(name: String, roleID: Int? = nil, owner: String = "", externalID: String = "") {
        self.name = name
        self.roleID = roleID
        self.owner = owner
        self.externalID = externalID
    }

    public var id: String { name }

    public var grantee: RedshiftGrantee { .role(name) }

    /// One of Redshift's own roles (`sys:dba`, `sys:monitor`…) or a datashare's (`ds:salesshare`), which can't be
    /// changed or dropped.
    public var isSystem: Bool { grantee.isSystemRole }

    /// What one of Redshift's own roles may do, in a sentence; nil for the rest.
    public var systemDescription: String? { RedshiftSystemRole(rawValue: name.lowercased())?.summary }

    init?(_ row: RedshiftAccessRow) {
        guard let name = row["role_name"]?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        self.init(name: name, roleID: row.int("role_id"), owner: row.text("role_owner") ?? "", externalID: row.text("external_id") ?? "")
    }
}

/// Redshift's own roles, which every cluster and workgroup has (dg/r_roles-default.html).
public enum RedshiftSystemRole: String, Hashable, Sendable, CaseIterable, Identifiable {
    case monitor = "sys:monitor"
    case `operator` = "sys:operator"
    case dba = "sys:dba"
    case superuser = "sys:superuser"
    case secadmin = "sys:secadmin"

    public var id: Self { self }

    /// What it may do, in AWS's terms.
    public var summary: String {
        switch self {
        case .monitor: "Reads the catalog and the system tables."
        case .operator: "Reads the catalog and the system tables, and runs ANALYZE, VACUUM and CANCEL."
        case .dba: "Creates and drops schemas, tables, views, functions and procedures, truncates tables, and does what sys:operator does."
        case .superuser: "Holds every system privilege."
        case .secadmin: "Creates, changes and drops users and roles, grants roles, and manages row-level security and masking policies. It reaches user tables only where they’re granted to it."
        }
    }
}

/// A role granted to a user (SVV_USER_GRANTS) or to a role (SVV_ROLE_GRANTS). Roles that only a session has (from IAM
/// Identity Center groups or the RedshiftDbRoles session tag) aren't kept, so they aren't listed
/// (dg/r_SVV_USER_GRANTS.html).
public struct RedshiftRoleGrant: Hashable, Sendable, Identifiable {
    /// The role granted.
    public var role: String
    /// Who has it: a user or a role.
    public var grantee: RedshiftGrantee
    /// A user granted it WITH ADMIN OPTION may grant it on, and drop it.
    public var adminOption: Bool

    public init(role: String, grantee: RedshiftGrantee, adminOption: Bool = false) {
        self.role = role
        self.grantee = grantee
        self.adminOption = adminOption
    }

    public var id: String { role + "\u{1E}" + grantee.id }

    /// A row of SVV_USER_GRANTS: a role a user has.
    init?(userRow row: RedshiftAccessRow) {
        guard let user = row.text("user_name"), let role = row.text("role_name") else { return nil }
        self.init(role: role, grantee: .user(user), adminOption: row.flag("admin_option"))
    }

    /// A row of SVV_ROLE_GRANTS: `granted_role_name` is granted to `role_name`.
    init?(roleRow row: RedshiftAccessRow) {
        guard let holder = row.text("role_name"), let role = row.text("granted_role_name") else { return nil }
        self.init(role: role, grantee: .role(holder))
    }
}

/// A role a user has, as the user sheet edits it.
public struct RedshiftRoleMembership: Hashable, Sendable, Identifiable {
    public var role: String
    /// WITH ADMIN OPTION: the user may grant the role on.
    public var adminOption: Bool

    public init(role: String, adminOption: Bool = false) {
        self.role = role
        self.adminOption = adminOption
    }

    public var id: String { role }
}

// MARK: System privileges

/// The system privileges, which Redshift grants only to roles: each lets its holders run a kind of statement anywhere
/// (dg/r_roles-system-privileges.html, dg/r_GRANT.html).
public enum RedshiftSystemPrivilege {
    /// Every one GRANT takes, in its syntax's order.
    public static let all = [
        "CREATE USER", "DROP USER", "ALTER USER", "CREATE SCHEMA", "DROP SCHEMA", "ALTER DEFAULT PRIVILEGES", "ACCESS CATALOG", "ACCESS SYSTEM TABLE",
        "CREATE TABLE", "DROP TABLE", "ALTER TABLE", "CREATE OR REPLACE FUNCTION", "CREATE OR REPLACE EXTERNAL FUNCTION", "DROP FUNCTION",
        "CREATE OR REPLACE PROCEDURE", "DROP PROCEDURE", "CREATE OR REPLACE VIEW", "DROP VIEW", "CREATE MODEL", "DROP MODEL", "CREATE DATASHARE",
        "ALTER DATASHARE", "DROP DATASHARE", "CREATE LIBRARY", "DROP LIBRARY", "CREATE ROLE", "DROP ROLE", "TRUNCATE TABLE", "VACUUM", "ANALYZE",
        "CANCEL", "IGNORE RLS", "EXPLAIN RLS", "EXPLAIN MASKING",
    ]
}

/// A system privilege held by a role (or, through a role, by a user), as SVV_SYSTEM_PRIVILEGES lists it.
public struct RedshiftSystemPrivilegeGrant: Hashable, Sendable, Identifiable {
    /// "CREATE USER", "ACCESS SYSTEM TABLE".
    public var privilege: String
    public var grantee: RedshiftGrantee

    public init(privilege: String, grantee: RedshiftGrantee) {
        self.privilege = privilege
        self.grantee = grantee
    }

    public var id: String { privilege + "\u{1E}" + grantee.id }

    init?(_ row: RedshiftAccessRow) {
        guard let privilege = row.text("system_privilege"), let type = row.text("identity_type"),
              let grantee = RedshiftGrantee(shownType: type, name: row["identity_name"] ?? "") else { return nil }
        self.init(privilege: privilege.uppercased(), grantee: grantee)
    }
}

// MARK: SQL

/// The statements that make, change and drop roles, grant them to users and roles, and grant system privileges.
public enum RedshiftRoleSQL {
    /// `CREATE ROLE reader [EXTERNALID "…"]`. The name is written as given: fold a typed one first
    /// (`RedshiftAccessNames.newName`), unless it must match an IAM Identity Center group's name exactly.
    public static func create(_ name: String, externalID: String = "") -> String {
        "CREATE ROLE " + RedshiftAccessNames.quoted(name) + (externalID.isEmpty ? "" : " EXTERNALID " + RedshiftUserSQL.externalID(externalID))
    }

    /// `ALTER ROLE reader RENAME TO viewer`.
    public static func rename(_ name: String, to newName: String) -> String {
        "ALTER ROLE " + RedshiftAccessNames.quoted(name) + " RENAME TO " + RedshiftAccessNames.quoted(newName)
    }

    /// `ALTER ROLE reader OWNER TO jane`.
    public static func setOwner(_ name: String, to user: String) -> String {
        "ALTER ROLE " + RedshiftAccessNames.quoted(name) + " OWNER TO " + RedshiftAccessNames.quoted(user)
    }

    /// `ALTER ROLE reader EXTERNALID TO "…"`.
    public static func setExternalID(_ name: String, _ id: String) -> String {
        "ALTER ROLE " + RedshiftAccessNames.quoted(name) + " EXTERNALID TO " + RedshiftUserSQL.externalID(id)
    }

    /// `DROP ROLE reader`, or `DROP ROLE reader FORCE`, which first takes the role from every user and role that has it.
    /// Without FORCE, Redshift refuses a role that's granted to anyone (dg/r_DROP_ROLE.html).
    public static func drop(_ name: String, force: Bool = false) -> String {
        "DROP ROLE " + RedshiftAccessNames.quoted(name) + (force ? " FORCE" : "")
    }

    /// `GRANT ROLE reader, ROLE writer TO jane WITH ADMIN OPTION`, `GRANT ROLE reader TO ROLE analyst`. The admin option
    /// goes only to a user.
    public static func grant(_ roles: [String], to grantee: RedshiftGrantee, withAdminOption: Bool = false) -> String {
        "GRANT " + roles.map { "ROLE " + RedshiftAccessNames.quoted($0) }.joined(separator: ", ") + " TO " + grantee.sql
            + (withAdminOption && grantee.kind == .user ? " WITH ADMIN OPTION" : "")
    }

    /// `REVOKE ROLE reader FROM jane`, `REVOKE ROLE reader FROM ROLE analyst`; with `adminOptionOnly`,
    /// `REVOKE ADMIN OPTION FOR ROLE reader FROM jane`, which leaves the role and takes back only the right to grant it on.
    public static func revoke(_ roles: [String], from grantee: RedshiftGrantee, adminOptionOnly: Bool = false) -> String {
        "REVOKE " + (adminOptionOnly ? "ADMIN OPTION FOR " : "") + roles.map { "ROLE " + RedshiftAccessNames.quoted($0) }.joined(separator: ", ")
            + " FROM " + grantee.sql
    }

    /// The statements that take a user's or role's roles from `original` to `roles`: GRANT ROLE for those it gains (with
    /// the admin option where it's asked for), REVOKE ROLE for those it loses, and the admin option given or taken for
    /// the rest.
    public static func membershipChanges(of grantee: RedshiftGrantee, from original: [RedshiftRoleMembership], to roles: [RedshiftRoleMembership])
        -> RedshiftAccessChange {
        var change = RedshiftAccessChange()
        let before = Dictionary(original.map { ($0.role, $0.adminOption) }, uniquingKeysWith: { $0 || $1 })
        let after = Dictionary(roles.map { ($0.role, $0.adminOption) }, uniquingKeysWith: { $0 || $1 })
        let gained = roles.map(\.role).filter { before[$0] == nil }
        let plain = unique(gained.filter { after[$0] != true || grantee.kind != .user })
        let admin = unique(gained.filter { after[$0] == true && grantee.kind == .user })
        if !plain.isEmpty { change.append(grant(plain, to: grantee)) }
        if !admin.isEmpty { change.append(grant(admin, to: grantee, withAdminOption: true)) }
        let lost = unique(original.map(\.role).filter { after[$0] == nil })
        if !lost.isEmpty { change.append(revoke(lost, from: grantee)) }
        guard grantee.kind == .user else { return change }
        let optionGiven = unique(roles.map(\.role).filter { before[$0] == false && after[$0] == true })
        let optionTaken = unique(original.map(\.role).filter { before[$0] == true && after[$0] == false })
        if !optionGiven.isEmpty { change.append(grant(optionGiven, to: grantee, withAdminOption: true)) }
        if !optionTaken.isEmpty { change.append(revoke(optionTaken, from: grantee, adminOptionOnly: true)) }
        return change
    }

    /// Why `role` can't be granted to `grantee`, in a sentence; nil when it can. Roles go to users and roles (never to
    /// a group or PUBLIC); a role isn't granted to itself, nor to a role it's granted to (directly or through others),
    /// which would make a loop. `grants` are the role grants that already exist.
    public static func grantRefusal(_ role: String, to grantee: RedshiftGrantee, grants: [RedshiftRoleGrant]) -> String? {
        switch grantee.kind {
        case .user: return nil
        case .role: break
        default: return "A role can be granted only to users and to roles."
        }
        if RedshiftAccessNames.same(role, grantee.name) { return "A role can’t be granted to itself." }
        if heldRoles(of: .role(role), grants: grants).contains(grantee.name) {
            return "\(role) already has \(grantee.name), so granting \(role) to \(grantee.name) would make a loop."
        }
        return nil
    }

    /// Every role a user or role has, directly or through the roles it has.
    public static func heldRoles(of grantee: RedshiftGrantee, grants: [RedshiftRoleGrant]) -> Set<String> {
        var held: Set<String> = []
        var queue = grants.filter { $0.grantee == grantee }.map(\.role)
        while let role = queue.popLast() {
            guard held.insert(role).inserted else { continue }
            queue += grants.filter { $0.grantee == .role(role) }.map(\.role)
        }
        return held
    }

    /// `GRANT CREATE USER, ALTER USER TO ROLE admins`: system privileges go only to roles.
    public static func grantSystem(_ privileges: [String], to role: String) -> String {
        "GRANT " + privileges.joined(separator: ", ") + " TO ROLE " + RedshiftAccessNames.quoted(role)
    }

    /// `REVOKE CREATE USER FROM ROLE admins`.
    public static func revokeSystem(_ privileges: [String], from role: String) -> String {
        "REVOKE " + privileges.joined(separator: ", ") + " FROM ROLE " + RedshiftAccessNames.quoted(role)
    }

    /// The statements that take a role's system privileges from `original` to `privileges`: one GRANT or REVOKE for each
    /// privilege, since a few of them (IGNORE RLS, EXPLAIN RLS, EXPLAIN MASKING) have statements of their own.
    public static func systemPrivilegeChanges(of role: String, from original: [String], to privileges: [String]) -> [String] {
        let granted = RedshiftSystemPrivilege.all.filter { privileges.contains($0) && !original.contains($0) }
            + privileges.filter { !RedshiftSystemPrivilege.all.contains($0) && !original.contains($0) }
        let revoked = original.filter { !privileges.contains($0) }
        return granted.map { grantSystem([$0], to: role) } + revoked.map { revokeSystem([$0], from: role) }
    }

    // MARK: Reading

    /// Every role: visible to every user.
    public static let roles = "SELECT * FROM svv_roles ORDER BY role_name"
    /// The roles granted to users: every grant for superusers and holders of ACCESS SYSTEM TABLE, a user's own for others.
    public static let userGrants = "SELECT * FROM svv_user_grants"
    /// The roles granted to roles.
    public static let roleGrants = "SELECT * FROM svv_role_grants"
    /// The system privileges each role (or user) holds.
    public static let systemPrivileges = "SELECT * FROM svv_system_privileges"

    private static func unique(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { seen.insert($0).inserted }
    }
}
