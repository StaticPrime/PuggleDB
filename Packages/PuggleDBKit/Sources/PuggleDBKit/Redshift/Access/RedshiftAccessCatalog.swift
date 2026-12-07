import Foundation

/// Everyone a cluster or workgroup knows, as the users, groups and roles tool lists them: its users, groups and roles,
/// the roles granted to each user and role, and the system privileges each role holds. Users, groups and roles belong
/// to the whole cluster or workgroup, not to one database.
public struct RedshiftAccessPrincipals: Hashable, Sendable {
    public var users: [RedshiftUser]
    public var groups: [RedshiftGroup]
    public var roles: [RedshiftRole]
    /// The roles granted to users and to roles.
    public var roleGrants: [RedshiftRoleGrant]
    public var systemPrivileges: [RedshiftSystemPrivilegeGrant]
    /// The lists Redshift wouldn't give, each with what it said. A user who isn't a superuser (or doesn't hold ACCESS
    /// SYSTEM TABLE) sees only part of some lists, and none of others.
    public var unread: [RedshiftAccessUnread]

    public init(users: [RedshiftUser] = [], groups: [RedshiftGroup] = [], roles: [RedshiftRole] = [], roleGrants: [RedshiftRoleGrant] = [],
                systemPrivileges: [RedshiftSystemPrivilegeGrant] = [], unread: [RedshiftAccessUnread] = []) {
        self.users = users
        self.groups = groups
        self.roles = roles
        self.roleGrants = roleGrants
        self.systemPrivileges = systemPrivileges
        self.unread = unread
    }

    public func user(named name: String) -> RedshiftUser? {
        users.first { RedshiftAccessNames.same($0.name, name) }
    }

    /// The roles a user or role has directly, by name.
    public func memberships(of grantee: RedshiftGrantee) -> [RedshiftRoleMembership] {
        roleGrants.filter { $0.grantee == grantee }
            .map { RedshiftRoleMembership(role: $0.role, adminOption: $0.adminOption) }
            .sorted { RedshiftAccessNames.precedes($0.role, $1.role) }
    }

    /// Who has a role directly: users first, then roles, by name.
    public func holders(of role: String) -> [RedshiftRoleGrant] {
        roleGrants.filter { RedshiftAccessNames.same($0.role, role) }.sorted { $0.grantee.precedes($1.grantee) }
    }

    /// The system privileges a role holds, in GRANT's order.
    public func systemPrivileges(of role: String) -> [String] {
        let held = Set(systemPrivileges.filter { $0.grantee == .role(role) }.map(\.privilege))
        return RedshiftSystemPrivilege.all.filter(held.contains) + held.subtracting(RedshiftSystemPrivilege.all).sorted()
    }
}

/// A list Redshift wouldn't give, and why, in its words.
public struct RedshiftAccessUnread: Hashable, Sendable, Identifiable {
    /// What wasn't read: "Roles", "Roles granted to users".
    public var list: String
    /// Redshift's error.
    public var message: String

    public init(list: String, message: String) {
        self.list = list
        self.message = message
    }

    public var id: String { list }
}

/// Reads users, groups and roles. Each list is a query of its own (the leader node's catalogs, which every user can
/// read, can't be joined with SVV views), and each but the users is optional: one Redshift refuses goes in `unread`.
/// On Serverless each is a billed query, so the tool reads when it opens or the person refreshes, never on a timer.
public enum RedshiftAccessCatalog {
    /// Every user's name, ID and flags, and when its password stops working: PG_USER lists every user to everyone.
    public static let userNames = "SELECT usename, usesysid, usecreatedb, usesuper, usecatupd, valuntil FROM pg_catalog.pg_user ORDER BY usename"

    /// Users, groups, roles and the grants between them, on a connection to the session's database.
    public static func principals(session: any RelationalSession) async throws -> RedshiftAccessPrincipals {
        try await session.withConnection(to: session.defaultDatabase) { connection in
            try await principals(connection: connection)
        }
    }

    /// The same, on a connection the caller holds. Throws only when neither PG_USER nor SVV_USER_INFO can be read.
    public static func principals(connection: any RelationalConnection) async throws -> RedshiftAccessPrincipals {
        var principals = RedshiftAccessPrincipals()
        var users: [RedshiftUser] = []
        var catalogRefusal: (any Error)?
        do {
            users = try await RedshiftAccessQueries.rows(userNames, on: connection).compactMap(RedshiftUser.init(catalogRow:))
        } catch let error where RedshiftAccessQueries.isRefusal(error) {
            catalogRefusal = error
        }
        do {
            let details = try await RedshiftAccessQueries.rows(RedshiftUserSQL.users, on: connection).compactMap { RedshiftUser($0) }
            users = merged(users, details: details)
        } catch let error where RedshiftAccessQueries.isRefusal(error) {
            if let catalogRefusal { throw catalogRefusal }
            principals.unread.append(RedshiftAccessUnread(list: "Users’ limits and settings", message: RedshiftAccessQueries.message(of: error)))
        }
        let names = Dictionary(users.compactMap { user in user.userID.map { ($0, user.name) } }, uniquingKeysWith: { first, _ in first })
        principals.groups = try await optional("Groups", into: &principals.unread) {
            try await RedshiftAccessQueries.rows(RedshiftGroupSQL.groups, on: connection).compactMap { row -> RedshiftGroup? in
                guard let name = row.text("groname") else { return nil }
                return RedshiftGroup(name: name, groupID: row.int("grosysid"), members: RedshiftGroup.memberIDs(row["grolist"]).compactMap { names[$0] })
            }
        } ?? []
        for index in users.indices {
            users[index].groups = principals.groups.filter { $0.members.contains(users[index].name) }.map(\.name)
        }
        principals.users = users
        principals.roles = try await optional("Roles", into: &principals.unread) {
            try await RedshiftAccessQueries.rows(RedshiftRoleSQL.roles, on: connection).compactMap { RedshiftRole($0) }
                .sorted { RedshiftAccessNames.precedes($0.name, $1.name) }
        } ?? []
        let toUsers = try await optional("Roles granted to users", into: &principals.unread) {
            try await RedshiftAccessQueries.rows(RedshiftRoleSQL.userGrants, on: connection).compactMap(RedshiftRoleGrant.init(userRow:))
        } ?? []
        let toRoles = try await optional("Roles granted to roles", into: &principals.unread) {
            try await RedshiftAccessQueries.rows(RedshiftRoleSQL.roleGrants, on: connection).compactMap(RedshiftRoleGrant.init(roleRow:))
        } ?? []
        principals.roleGrants = toUsers + toRoles
        principals.systemPrivileges = try await optional("System privileges", into: &principals.unread) {
            try await RedshiftAccessQueries.rows(RedshiftRoleSQL.systemPrivileges, on: connection).compactMap { RedshiftSystemPrivilegeGrant($0) }
        } ?? []
        return principals
    }

    /// The users of PG_USER with the details SVV_USER_INFO gives (all of them to a superuser, a user's own row to others);
    /// a user only SVV_USER_INFO lists is kept too. By name.
    static func merged(_ users: [RedshiftUser], details: [RedshiftUser]) -> [RedshiftUser] {
        var detailed = Dictionary(details.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var merged = users.map { user -> RedshiftUser in
            guard var detail = detailed.removeValue(forKey: user.name) else { return user }
            detail.validUntil = user.validUntil
            detail.userID = detail.userID ?? user.userID
            return detail
        }
        merged += details.filter { detailed[$0.name] != nil }
        return merged.sorted { RedshiftAccessNames.precedes($0.name, $1.name) }
    }

    /// Runs one optional read: its rows, or nil and a note in `unread` when Redshift refuses it.
    private static func optional<T>(_ list: String, into unread: inout [RedshiftAccessUnread], _ read: () async throws -> T) async throws -> T? {
        do {
            return try await read()
        } catch let error where RedshiftAccessQueries.isRefusal(error) {
            unread.append(RedshiftAccessUnread(list: list, message: RedshiftAccessQueries.message(of: error)))
            return nil
        }
    }
}
