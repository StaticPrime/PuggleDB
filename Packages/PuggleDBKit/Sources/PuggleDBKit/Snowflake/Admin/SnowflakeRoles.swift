import Foundation

/// An account role, as SHOW ROLES lists it.
public struct SnowflakeRole: Hashable, Sendable, Identifiable {
    public var name: String
    public var comment: String
    /// The role that owns it; empty for the roles Snowflake defines.
    public var owner: String
    public var createdOn: String
    /// The session's role.
    public var isCurrent: Bool
    /// The signed-in user's default role.
    public var isDefault: Bool
    /// The session's role has it, through the hierarchy.
    public var isInherited: Bool
    /// How many users it's granted to, how many roles it's granted to, and how many roles are granted to it; nil when
    /// SHOW didn't say.
    public var assignedToUsers: Int?
    public var grantedToRoles: Int?
    public var grantedRoles: Int?

    public init(name: String, comment: String = "", owner: String = "", createdOn: String = "", isCurrent: Bool = false, isDefault: Bool = false,
                isInherited: Bool = false, assignedToUsers: Int? = nil, grantedToRoles: Int? = nil, grantedRoles: Int? = nil) {
        self.name = name
        self.comment = comment
        self.owner = owner
        self.createdOn = createdOn
        self.isCurrent = isCurrent
        self.isDefault = isDefault
        self.isInherited = isInherited
        self.assignedToUsers = assignedToUsers
        self.grantedToRoles = grantedToRoles
        self.grantedRoles = grantedRoles
    }

    public var id: String { name }

    public var grantee: SnowflakeGrantee { .role(name) }

    /// The roles Snowflake defines for every account, which can't be dropped or renamed.
    public static let systemRoles: Set<String> = ["ACCOUNTADMIN", "GLOBALORGADMIN", "ORGADMIN", "SECURITYADMIN", "SYSADMIN", "USERADMIN", "PUBLIC"]

    /// One of the roles Snowflake defines.
    public var isSystem: Bool { Self.systemRoles.contains(name) }

    init?(_ row: SnowflakeShowRow) {
        guard !row.name.isEmpty else { return nil }
        self.init(name: row.name, comment: row.text("comment") ?? "", owner: row.text("owner") ?? "", createdOn: row.text("created_on") ?? "",
                  isCurrent: row.flag("is_current"), isDefault: row.flag("is_default"), isInherited: row.flag("is_inherited"),
                  assignedToUsers: row.int64("assigned_to_users").map(Int.init), grantedToRoles: row.int64("granted_to_roles").map(Int.init),
                  grantedRoles: row.int64("granted_roles").map(Int.init))
    }
}

/// A database role, as SHOW DATABASE ROLES lists it: a role whose privileges are on one database's objects, granted to
/// account roles or to other database roles of the database (never to users).
public struct SnowflakeDatabaseRole: Hashable, Sendable, Identifiable {
    public var database: String
    public var name: String
    public var comment: String
    public var owner: String
    public var createdOn: String
    public var grantedToRoles: Int?
    public var grantedToDatabaseRoles: Int?
    public var grantedDatabaseRoles: Int?

    public init(database: String, name: String, comment: String = "", owner: String = "", createdOn: String = "", grantedToRoles: Int? = nil,
                grantedToDatabaseRoles: Int? = nil, grantedDatabaseRoles: Int? = nil) {
        self.database = database
        self.name = name
        self.comment = comment
        self.owner = owner
        self.createdOn = createdOn
        self.grantedToRoles = grantedToRoles
        self.grantedToDatabaseRoles = grantedToDatabaseRoles
        self.grantedDatabaseRoles = grantedDatabaseRoles
    }

    public var id: String { database + "." + name }

    public var grantee: SnowflakeGrantee { .databaseRole(database, name) }

    init?(_ row: SnowflakeShowRow, database: String) {
        guard !row.name.isEmpty else { return nil }
        self.init(database: database, name: row.name, comment: row.text("comment") ?? "", owner: row.text("owner") ?? "", createdOn: row.text("created_on") ?? "",
                  grantedToRoles: row.int64("granted_to_roles").map(Int.init), grantedToDatabaseRoles: row.int64("granted_to_database_roles").map(Int.init),
                  grantedDatabaseRoles: row.int64("granted_database_roles").map(Int.init))
    }
}

/// A role granted to a role or a user, as SHOW GRANTS OF ROLE and SHOW GRANTS TO USER list it.
public struct SnowflakeRoleGrant: Hashable, Sendable, Identifiable {
    /// The role granted.
    public var role: SnowflakeGrantee
    /// Who has it.
    public var grantee: SnowflakeGrantee
    public var grantedBy: String
    public var createdOn: String

    public init(role: SnowflakeGrantee, grantee: SnowflakeGrantee, grantedBy: String = "", createdOn: String = "") {
        self.role = role
        self.grantee = grantee
        self.grantedBy = grantedBy
        self.createdOn = createdOn
    }

    public var id: String { role.id + "\u{1F}" + grantee.id }

    /// A row of SHOW GRANTS OF ROLE (or OF DATABASE ROLE) about `role`: who it's granted to.
    init?(of role: SnowflakeGrantee, _ row: SnowflakeShowRow) {
        guard let kind = row.text("granted_to"), let name = row.text("grantee_name"), let grantee = SnowflakeGrantee(shownKind: kind, name: name) else { return nil }
        self.init(role: role, grantee: grantee, grantedBy: row.text("granted_by") ?? "", createdOn: row.text("created_on") ?? "")
    }

    /// A row of SHOW GRANTS TO USER: a role the user has. Its `role` column names it (the `name` column, on a row whose
    /// `granted_on` is ROLE, where SHOW lists privileges too).
    init?(toUser user: String, _ row: SnowflakeShowRow) {
        let kind = (row.text("granted_on") ?? "ROLE").uppercased()
        guard kind == "ROLE", let name = row.text("role") ?? row.text("name") else { return nil }
        self.init(role: .role(SnowflakeShownName.parts(name).joined(separator: ".")), grantee: .user(user), grantedBy: row.text("granted_by") ?? "",
                  createdOn: row.text("created_on") ?? "")
    }
}

// MARK: SQL

/// The statements that make, change and drop roles, and grant roles to roles and users.
public enum SnowflakeRoleSQL {
    /// `CREATE ROLE ANALYST [COMMENT = '…']`.
    public static func create(_ name: String, comment: String = "") -> String {
        "CREATE ROLE " + SnowflakeNames.quoted(name) + commentClause(comment)
    }

    /// `ALTER ROLE ANALYST RENAME TO READER`.
    public static func rename(_ name: String, to newName: String) -> String {
        "ALTER ROLE " + SnowflakeNames.quoted(name) + " RENAME TO " + SnowflakeNames.quoted(newName)
    }

    /// `ALTER ROLE ANALYST SET COMMENT = '…'`, or `UNSET COMMENT` for none.
    public static func setComment(_ name: String, _ comment: String) -> String {
        "ALTER ROLE " + SnowflakeNames.quoted(name) + (comment.isEmpty ? " UNSET COMMENT" : " SET COMMENT = " + SnowflakeNames.literal(comment))
    }

    /// `DROP ROLE ANALYST`.
    public static func drop(_ name: String) -> String {
        "DROP ROLE " + SnowflakeNames.quoted(name)
    }

    /// `CREATE DATABASE ROLE SHOP.READER [COMMENT = '…']`.
    public static func createDatabaseRole(_ database: String, _ name: String, comment: String = "") -> String {
        "CREATE DATABASE ROLE " + SnowflakeNames.qualified([database, name]) + commentClause(comment)
    }

    /// `ALTER DATABASE ROLE SHOP.READER RENAME TO SHOP.VIEWER`: a database role stays in its database.
    public static func renameDatabaseRole(_ database: String, _ name: String, to newName: String) -> String {
        "ALTER DATABASE ROLE " + SnowflakeNames.qualified([database, name]) + " RENAME TO " + SnowflakeNames.qualified([database, newName])
    }

    /// `ALTER DATABASE ROLE SHOP.READER SET COMMENT = '…'`, or `UNSET COMMENT` for none.
    public static func setDatabaseRoleComment(_ database: String, _ name: String, _ comment: String) -> String {
        "ALTER DATABASE ROLE " + SnowflakeNames.qualified([database, name])
            + (comment.isEmpty ? " UNSET COMMENT" : " SET COMMENT = " + SnowflakeNames.literal(comment))
    }

    /// `DROP DATABASE ROLE SHOP.READER`.
    public static func dropDatabaseRole(_ database: String, _ name: String) -> String {
        "DROP DATABASE ROLE " + SnowflakeNames.qualified([database, name])
    }

    /// `GRANT ROLE ANALYST TO USER JANE`, `GRANT ROLE ANALYST TO ROLE SYSADMIN`, `GRANT DATABASE ROLE SHOP.READER TO ROLE
    /// ANALYST`.
    public static func grant(_ role: SnowflakeGrantee, to grantee: SnowflakeGrantee) -> String {
        "GRANT " + role.sql + " TO " + grantee.sql
    }

    /// `REVOKE ROLE ANALYST FROM USER JANE`.
    public static func revoke(_ role: SnowflakeGrantee, from grantee: SnowflakeGrantee) -> String {
        "REVOKE " + role.sql + " FROM " + grantee.sql
    }

    /// Why a role can't be granted to a grantee, as Snowflake would say it; nil when it can: a database role goes only to
    /// roles and to database roles of its own database, never to users; a role isn't granted to itself.
    public static func grantRefusal(_ role: SnowflakeGrantee, to grantee: SnowflakeGrantee) -> String? {
        if role == grantee { return "A role can’t be granted to itself." }
        if role.kind == .databaseRole {
            if grantee.kind == .user { return "A database role can’t be granted to a user: grant it to a role the user has." }
            if grantee.kind == .databaseRole, grantee.database != role.database {
                return "A database role can be granted only to database roles of its own database (\(role.database ?? ""))."
            }
        }
        if role.kind == .role, grantee.kind == .databaseRole { return "An account role can’t be granted to a database role." }
        return nil
    }

    /// `SHOW DATABASE ROLES IN DATABASE SHOP`.
    public static func showDatabaseRoles(in database: String) -> String {
        "SHOW DATABASE ROLES IN DATABASE " + SnowflakeNames.quoted(database)
    }

    /// `SHOW GRANTS OF ROLE ANALYST`, `SHOW GRANTS OF DATABASE ROLE SHOP.READER`.
    public static func showGrants(of role: SnowflakeGrantee) -> String {
        "SHOW GRANTS OF " + role.sql
    }

    private static func commentClause(_ comment: String) -> String {
        comment.isEmpty ? "" : " COMMENT = " + SnowflakeNames.literal(comment)
    }
}

// MARK: Reading

/// Reads roles and who has them with SHOW, which needs no warehouse.
public enum SnowflakeRoleCatalog {
    /// The account's roles, by name.
    public static func roles(session: any RelationalSession) async throws -> [SnowflakeRole] {
        try await SnowflakeGrantCatalog.rows("SHOW ROLES", session: session).compactMap(SnowflakeRole.init)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// A database's roles, by name.
    public static func databaseRoles(in database: String, session: any RelationalSession) async throws -> [SnowflakeDatabaseRole] {
        try await SnowflakeGrantCatalog.rows(SnowflakeRoleSQL.showDatabaseRoles(in: database), session: session)
            .compactMap { SnowflakeDatabaseRole($0, database: database) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Who has a role (or a database role): the roles and users it's granted to.
    public static func grants(of role: SnowflakeGrantee, session: any RelationalSession) async throws -> [SnowflakeRoleGrant] {
        try await SnowflakeGrantCatalog.rows(SnowflakeRoleSQL.showGrants(of: role), session: session).compactMap { SnowflakeRoleGrant(of: role, $0) }
    }

    /// The roles granted to a user.
    public static func roles(ofUser user: String, session: any RelationalSession) async throws -> [SnowflakeRoleGrant] {
        try await SnowflakeGrantCatalog.rows(SnowflakeGrantSQL.showGrants(to: .user(user)), session: session)
            .compactMap { SnowflakeRoleGrant(toUser: user, $0) }
    }
}
