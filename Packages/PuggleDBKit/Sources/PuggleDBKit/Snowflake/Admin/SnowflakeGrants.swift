import Foundation

/// Who a privilege or a role is granted to: an account role, a database role, a user (roles only), a share, an
/// application or an application role.
public struct SnowflakeGrantee: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case role = "ROLE"
        case databaseRole = "DATABASE ROLE"
        case user = "USER"
        case share = "SHARE"
        case application = "APPLICATION"
        case applicationRole = "APPLICATION ROLE"

        /// How the tools name it: "Role", "Database role".
        public var title: String {
            switch self {
            case .role: "Role"
            case .databaseRole: "Database role"
            case .user: "User"
            case .share: "Share"
            case .application: "Application"
            case .applicationRole: "Application role"
            }
        }
    }

    public var kind: Kind
    /// Its name as Snowflake keeps it; a database role's (or an application role's) without its database.
    public var name: String
    /// A database role's database, an application role's application; nil for the rest.
    public var database: String?

    public init(kind: Kind, name: String, database: String? = nil) {
        self.kind = kind
        self.name = name
        self.database = database
    }

    public static func role(_ name: String) -> Self { Self(kind: .role, name: name) }
    public static func user(_ name: String) -> Self { Self(kind: .user, name: name) }
    public static func databaseRole(_ database: String, _ name: String) -> Self { Self(kind: .databaseRole, name: name, database: database) }

    /// A grantee as SHOW GRANTS names it: its kind (`granted_to`, `grant_to`: "ROLE", "DATABASE_ROLE") and its name
    /// (`grantee_name`: "ANALYST", "SHOP.ANALYST"); nil for a kind PuggleDB doesn't know.
    public init?(shownKind: String, name: String) {
        guard let kind = Kind(rawValue: shownKind.replacingOccurrences(of: "_", with: " ").uppercased()) else { return nil }
        if kind == .databaseRole || kind == .applicationRole {
            let parts = SnowflakeShownName.parts(name)
            guard parts.count >= 2 else { return nil }
            self.init(kind: kind, name: parts.dropFirst().joined(separator: "."), database: parts[0])
        } else {
            self.init(kind: kind, name: SnowflakeShownName.parts(name).joined(separator: "."))
        }
    }

    /// Its name as the tools show it: "ANALYST", "SHOP.ANALYST".
    public var displayName: String { database.map { $0 + "." + name } ?? name }

    /// Its name as SQL writes it: `ANALYST`, `SHOP.ANALYST`, `"Data Team"`.
    public var sqlName: String {
        database.map { SnowflakeNames.qualified([$0, name]) } ?? SnowflakeNames.quoted(name)
    }

    /// What GRANT and REVOKE name: `ROLE ANALYST`, `DATABASE ROLE SHOP.ANALYST`, `USER JANE`.
    public var sql: String { kind.rawValue + " " + sqlName }

    public var id: String { kind.rawValue + ":" + displayName }

    /// Whether it's a role of either kind, which privileges and roles are granted to.
    public var isRole: Bool { kind == .role || kind == .databaseRole }
}

/// One grant SHOW GRANTS lists: a privilege on an object, held by a grantee. A role granted to a role shows as USAGE on
/// that ROLE (or DATABASE_ROLE).
public struct SnowflakeGrant: Hashable, Sendable, Identifiable {
    /// "SELECT", "OWNERSHIP", "USAGE".
    public var privilege: String
    /// The kind of object, as SHOW writes it (`granted_on`): "TABLE", "MATERIALIZED_VIEW", "DATABASE_ROLE", "ACCOUNT".
    public var objectKind: String
    /// The object's name as SHOW writes it: "SHOP.PUBLIC.ORDERS".
    public var objectName: String
    public var grantee: SnowflakeGrantee
    /// Granted WITH GRANT OPTION: the grantee may grant it on.
    public var grantOption: Bool
    /// The role that granted it.
    public var grantedBy: String
    public var createdOn: String

    public init(privilege: String, objectKind: String, objectName: String, grantee: SnowflakeGrantee, grantOption: Bool = false, grantedBy: String = "",
                createdOn: String = "") {
        self.privilege = privilege
        self.objectKind = objectKind
        self.objectName = objectName
        self.grantee = grantee
        self.grantOption = grantOption
        self.grantedBy = grantedBy
        self.createdOn = createdOn
    }

    public var id: String { [privilege, objectKind, objectName, grantee.id].joined(separator: "\u{1F}") }

    /// OWNERSHIP, which is transferred rather than revoked.
    public var isOwnership: Bool { privilege.uppercased() == "OWNERSHIP" }

    /// The kind of object as the tools name it: "Table", "Materialized view"; SHOW's word, readable, for one the list
    /// doesn't have.
    public var objectKindTitle: String {
        if objectKind.uppercased() == "ACCOUNT" { return "Account" }
        return SnowflakeGrantObjectType.named(objectKind)?.title ?? objectKind.replacingOccurrences(of: "_", with: " ").capitalized
    }

    /// The role it grants, when it's a role granted to a role: USAGE on a ROLE or DATABASE_ROLE.
    public var grantedRole: SnowflakeGrantee? {
        guard privilege.uppercased() == "USAGE" else { return nil }
        switch objectKind.uppercased() {
        case "ROLE": return .role(SnowflakeShownName.parts(objectName).joined(separator: "."))
        case "DATABASE_ROLE", "DATABASE ROLE": return SnowflakeGrantee(shownKind: "DATABASE_ROLE", name: objectName)
        default: return nil
        }
    }

    /// The object it's on, named as GRANT and REVOKE take it; nil when PuggleDB can't name it.
    public var object: SnowflakeGrantObject? { SnowflakeGrantObject.shown(kind: objectKind, name: objectName) }

    /// A grant from a SHOW GRANTS row: its privilege, object and grantee; nil for a row that isn't one (a role granted to
    /// a user, as SHOW GRANTS TO USER lists it, has no privilege).
    init?(_ row: SnowflakeShowRow) {
        guard let privilege = row.text("privilege"), let kind = row.text("granted_on") ?? row.text("grant_on"),
              let granteeKind = row.text("granted_to") ?? row.text("grant_to"), let granteeName = row.text("grantee_name"),
              let grantee = SnowflakeGrantee(shownKind: granteeKind, name: granteeName) else { return nil }
        self.init(privilege: privilege.uppercased(), objectKind: kind.uppercased(), objectName: row.text("name") ?? "", grantee: grantee,
                  grantOption: row.flag("grant_option"), grantedBy: row.text("granted_by") ?? "", createdOn: row.text("created_on") ?? "")
    }
}

/// Where future grants apply: the objects to come in a database (in any of its schemas) or in one schema.
public enum SnowflakeGrantScope: Hashable, Sendable {
    case database(String)
    case schema(database: String, name: String)

    /// What `IN` names: `DATABASE SHOP`, `SCHEMA SHOP.PUBLIC`.
    public var sql: String {
        switch self {
        case .database(let name): "DATABASE " + SnowflakeNames.quoted(name)
        case .schema(let database, let name): "SCHEMA " + SnowflakeNames.qualified([database, name])
        }
    }

    /// "SHOP", "SHOP.PUBLIC".
    public var displayName: String {
        switch self {
        case .database(let name): name
        case .schema(let database, let name): database + "." + name
        }
    }
}

/// A future grant: a privilege every new object of a kind in a database or schema gets as it's made.
public struct SnowflakeFutureGrant: Hashable, Sendable, Identifiable {
    public var privilege: String
    /// The kind of object, as SHOW writes it (`grant_on`): "TABLE", "SCHEMA".
    public var objectKind: String
    /// As SHOW writes it: "SHOP.PUBLIC.<TABLE>".
    public var name: String
    public var grantee: SnowflakeGrantee
    public var grantOption: Bool
    public var createdOn: String

    public init(privilege: String, objectKind: String, name: String, grantee: SnowflakeGrantee, grantOption: Bool = false, createdOn: String = "") {
        self.privilege = privilege
        self.objectKind = objectKind
        self.name = name
        self.grantee = grantee
        self.grantOption = grantOption
        self.createdOn = createdOn
    }

    public var id: String { [privilege, objectKind, name, grantee.id].joined(separator: "\u{1F}") }

    public var type: SnowflakeGrantObjectType? { SnowflakeGrantObjectType.named(objectKind) }

    /// The kind as the tools name it, in the plural: "Tables", "Materialized views".
    public var objectKindTitle: String {
        guard let type else { return objectKind.replacingOccurrences(of: "_", with: " ").capitalized }
        return type.title + "s"
    }

    /// Where it applies, from its name: `SHOP.PUBLIC.<TABLE>` is the schema's, `SHOP.<TABLE>` the database's.
    public var scope: SnowflakeGrantScope? {
        var parts = SnowflakeShownName.parts(name)
        guard parts.count >= 2 else { return nil }
        parts.removeLast()
        return parts.count >= 2 ? .schema(database: parts[0], name: parts[1]) : .database(parts[0])
    }

    init?(_ row: SnowflakeShowRow) {
        guard let privilege = row.text("privilege"), let kind = row.text("grant_on") ?? row.text("granted_on"),
              let granteeKind = row.text("grant_to") ?? row.text("granted_to"), let granteeName = row.text("grantee_name"),
              let grantee = SnowflakeGrantee(shownKind: granteeKind, name: granteeName) else { return nil }
        self.init(privilege: privilege.uppercased(), objectKind: kind.uppercased(), name: row.text("name") ?? "", grantee: grantee,
                  grantOption: row.flag("grant_option"), createdOn: row.text("created_on") ?? "")
    }
}

/// What a transfer of ownership does with the grants the object has: keeps them (COPY CURRENT GRANTS), or revokes them
/// (REVOKE CURRENT GRANTS). Snowflake refuses a transfer of an object with grants unless one is chosen.
public enum SnowflakeCurrentGrants: String, Hashable, Sendable, CaseIterable {
    case copy = "COPY"
    case revoke = "REVOKE"
}

// MARK: SQL

/// The GRANT and REVOKE statements the tools run, names quoted as Snowflake needs them.
public enum SnowflakeGrantSQL {
    /// `GRANT SELECT, INSERT ON TABLE SHOP.PUBLIC.ORDERS TO ROLE ANALYST [WITH GRANT OPTION]`; `ALL PRIVILEGES` for none.
    public static func grant(_ privileges: [String], on object: SnowflakeGrantObject, to grantee: SnowflakeGrantee, withGrantOption: Bool = false) -> String {
        "GRANT " + list(privileges) + " ON " + object.onClause + " TO " + grantee.sql + (withGrantOption ? " WITH GRANT OPTION" : "")
    }

    /// `REVOKE [GRANT OPTION FOR] SELECT ON TABLE SHOP.PUBLIC.ORDERS FROM ROLE ANALYST [CASCADE]`.
    public static func revoke(_ privileges: [String], on object: SnowflakeGrantObject, from grantee: SnowflakeGrantee, grantOptionOnly: Bool = false,
                              cascade: Bool = false) -> String {
        "REVOKE " + (grantOptionOnly ? "GRANT OPTION FOR " : "") + list(privileges) + " ON " + object.onClause + " FROM " + grantee.sql
            + (cascade ? " CASCADE" : "")
    }

    /// One REVOKE for each object and grantee among `grants`, their privileges together, in the order they came; a role
    /// granted to a role is revoked as one (`REVOKE ROLE … FROM ROLE …`). A grant whose object PuggleDB can't name, and
    /// OWNERSHIP (transferred, never revoked), are left out.
    public static func revokes(of grants: [SnowflakeGrant], grantOptionOnly: Bool = false, cascade: Bool = false) -> [String] {
        var order: [String] = []
        var roles: [String: String] = [:]
        var groups: [String: (object: SnowflakeGrantObject, grantee: SnowflakeGrantee, privileges: [String])] = [:]
        for grant in grants where !grant.isOwnership && (!grantOptionOnly || grant.grantOption) {
            if let role = grant.grantedRole {
                guard !grantOptionOnly else { continue }
                let key = role.id + "\u{1F}" + grant.grantee.id
                if roles[key] == nil {
                    order.append(key)
                    roles[key] = SnowflakeRoleSQL.revoke(role, from: grant.grantee)
                }
                continue
            }
            guard let object = grant.object else { continue }
            let key = object.id + "\u{1F}" + grant.grantee.id
            if groups[key] == nil {
                order.append(key)
                groups[key] = (object, grant.grantee, [])
            }
            if groups[key]?.privileges.contains(grant.privilege) == false { groups[key]?.privileges.append(grant.privilege) }
        }
        return order.compactMap { key in
            if let role = roles[key] { return role }
            return groups[key].map { revoke($0.privileges, on: $0.object, from: $0.grantee, grantOptionOnly: grantOptionOnly, cascade: cascade) }
        }
    }

    /// `GRANT SELECT ON FUTURE TABLES IN SCHEMA SHOP.PUBLIC TO ROLE ANALYST [WITH GRANT OPTION]`.
    public static func grantFuture(_ privileges: [String], on type: SnowflakeGrantObjectType, in scope: SnowflakeGrantScope, to grantee: SnowflakeGrantee,
                                   withGrantOption: Bool = false) -> String {
        "GRANT " + list(privileges) + " ON FUTURE " + (type.plural ?? type.keyword) + " IN " + scope.sql + " TO " + grantee.sql
            + (withGrantOption ? " WITH GRANT OPTION" : "")
    }

    /// `REVOKE SELECT ON FUTURE TABLES IN SCHEMA SHOP.PUBLIC FROM ROLE ANALYST`, for future grants as SHOW listed them: one
    /// statement for each kind, scope and grantee, their privileges together; a grant whose kind or scope PuggleDB can't
    /// name is left out.
    public static func revokesFuture(_ grants: [SnowflakeFutureGrant]) -> [String] {
        var order: [String] = []
        var groups: [String: (plural: String, scope: SnowflakeGrantScope, grantee: SnowflakeGrantee, privileges: [String])] = [:]
        for grant in grants {
            guard let plural = grant.type?.plural, let scope = grant.scope else { continue }
            let key = [plural, scope.sql, grant.grantee.id].joined(separator: "\u{1F}")
            if groups[key] == nil {
                order.append(key)
                groups[key] = (plural, scope, grant.grantee, [])
            }
            if groups[key]?.privileges.contains(grant.privilege) == false { groups[key]?.privileges.append(grant.privilege) }
        }
        return order.compactMap { groups[$0] }.map { group in
            "REVOKE " + list(group.privileges) + " ON FUTURE " + group.plural + " IN " + group.scope.sql + " FROM " + group.grantee.sql
        }
    }

    /// `GRANT OWNERSHIP ON TABLE SHOP.PUBLIC.ORDERS TO ROLE ANALYST COPY CURRENT GRANTS`.
    public static func transferOwnership(of object: SnowflakeGrantObject, to grantee: SnowflakeGrantee, currentGrants: SnowflakeCurrentGrants?) -> String {
        "GRANT OWNERSHIP ON " + object.onClause + " TO " + grantee.sql + (currentGrants.map { " " + $0.rawValue + " CURRENT GRANTS" } ?? "")
    }

    /// `GRANT OWNERSHIP ON FUTURE TABLES IN SCHEMA SHOP.PUBLIC TO ROLE ANALYST`: every new object of the kind there is
    /// owned by the role.
    public static func transferFutureOwnership(on type: SnowflakeGrantObjectType, in scope: SnowflakeGrantScope, to grantee: SnowflakeGrantee) -> String {
        "GRANT OWNERSHIP ON FUTURE " + (type.plural ?? type.keyword) + " IN " + scope.sql + " TO " + grantee.sql
    }

    /// The privileges as GRANT lists them; none is `ALL PRIVILEGES`.
    static func list(_ privileges: [String]) -> String {
        privileges.isEmpty ? "ALL PRIVILEGES" : privileges.joined(separator: ", ")
    }

    // MARK: SHOW

    /// `SHOW GRANTS ON TABLE SHOP.PUBLIC.ORDERS`, `SHOW GRANTS ON ACCOUNT`.
    public static func showGrants(on object: SnowflakeGrantObject) -> String { "SHOW GRANTS ON " + object.onClause }

    /// `SHOW GRANTS TO ROLE ANALYST`, `SHOW GRANTS TO DATABASE ROLE SHOP.ANALYST`, `SHOW GRANTS TO USER JANE`.
    public static func showGrants(to grantee: SnowflakeGrantee) -> String { "SHOW GRANTS TO " + grantee.sql }

    /// `SHOW FUTURE GRANTS IN SCHEMA SHOP.PUBLIC`.
    public static func showFutureGrants(in scope: SnowflakeGrantScope) -> String { "SHOW FUTURE GRANTS IN " + scope.sql }
}

// MARK: Reading

/// Reads grants with SHOW GRANTS, which needs no warehouse.
public enum SnowflakeGrantCatalog {
    /// Who holds what on an object (OWNERSHIP among them), as SHOW GRANTS ON lists it.
    public static func grants(on object: SnowflakeGrantObject, session: any RelationalSession) async throws -> [SnowflakeGrant] {
        try await rows(SnowflakeGrantSQL.showGrants(on: object), session: session).compactMap(SnowflakeGrant.init)
    }

    /// What a role or database role holds: its privileges, and the roles granted to it (USAGE on a ROLE).
    public static func grants(to grantee: SnowflakeGrantee, session: any RelationalSession) async throws -> [SnowflakeGrant] {
        try await rows(SnowflakeGrantSQL.showGrants(to: grantee), session: session).compactMap(SnowflakeGrant.init)
    }

    /// The future grants in a database (those for any of its schemas) or a schema.
    public static func futureGrants(in scope: SnowflakeGrantScope, session: any RelationalSession) async throws -> [SnowflakeFutureGrant] {
        try await rows(SnowflakeGrantSQL.showFutureGrants(in: scope), session: session).compactMap(SnowflakeFutureGrant.init)
    }

    /// A SHOW command's rows, on one of the session's connections.
    static func rows(_ sql: String, session: any RelationalSession) async throws -> [SnowflakeShowRow] {
        try await session.withConnection(to: "") { connection in
            try await SnowflakeShowCommands.rows(sql, on: connection)
        }
    }
}
