import Foundation

/// The kinds of objects default privileges are set for (dg/r_ALTER_DEFAULT_PRIVILEGES.html).
public enum RedshiftDefaultObjectKind: String, Hashable, Sendable, CaseIterable, Identifiable {
    case tables = "TABLES"
    case functions = "FUNCTIONS"
    case procedures = "PROCEDURES"

    public var id: Self { self }

    public var title: String {
        switch self {
        case .tables: "Tables and views"
        case .functions: "Functions"
        case .procedures: "Procedures"
        }
    }

    /// The privileges ALTER DEFAULT PRIVILEGES grants for the kind, in its syntax's order.
    public var privileges: [String] {
        self == .tables ? ["SELECT", "INSERT", "UPDATE", "DELETE", "DROP", "REFERENCES", "TRUNCATE"] : ["EXECUTE"]
    }

    /// The kind SVV_DEFAULT_PRIVILEGES names (`object_type`: RELATION, FUNCTION, PROCEDURE), or GRANT's own word.
    public init?(shown: String) {
        switch shown.trimmingCharacters(in: .whitespaces).uppercased() {
        case "RELATION", "TABLE", "TABLES", "R": self = .tables
        case "FUNCTION", "FUNCTIONS", "F": self = .functions
        case "PROCEDURE", "PROCEDURES", "P": self = .procedures
        default: return nil
        }
    }
}

/// A default privilege: what objects a user makes later get, in one schema or every schema of a database, as
/// SVV_DEFAULT_PRIVILEGES lists it. Defaults belong to the database they're set in, and never change objects that
/// already exist.
public struct RedshiftDefaultPrivilege: Hashable, Sendable, Identifiable {
    /// The user whose new objects get it (`FOR USER`).
    public var owner: String
    /// The schema it's limited to (`IN SCHEMA`); empty for every schema of the database.
    public var schema: String
    public var kind: RedshiftDefaultObjectKind
    /// "SELECT", "EXECUTE"; RULE and TRIGGER show after ALL.
    public var privilege: String
    public var grantee: RedshiftGrantee
    /// WITH GRANT OPTION, which only a user can have.
    public var grantOption: Bool

    public init(owner: String, schema: String = "", kind: RedshiftDefaultObjectKind, privilege: String, grantee: RedshiftGrantee, grantOption: Bool = false) {
        self.owner = owner
        self.schema = schema
        self.kind = kind
        self.privilege = RedshiftGrant.normalized(privilege)
        self.grantee = grantee
        self.grantOption = grantOption
    }

    public var id: String { [owner, schema, kind.rawValue, privilege, grantee.id].joined(separator: "\u{1E}") }

    /// Whether ALTER DEFAULT PRIVILEGES takes the privilege on its own (not RULE or TRIGGER, which come with ALL).
    public var isGrantable: Bool { kind.privileges.contains(privilege) }

    /// A default privilege from a row of SVV_DEFAULT_PRIVILEGES; nil for one PuggleDB can't read.
    init?(_ row: RedshiftAccessRow) {
        guard let owner = row.text("owner_name"), let kind = row.text("object_type").flatMap(RedshiftDefaultObjectKind.init(shown:)),
              let privilege = row.text("privilege_type"), let type = row.text("grantee_type"),
              let grantee = RedshiftGrantee(shownType: type, name: row["grantee_name"] ?? "") else { return nil }
        self.init(owner: owner, schema: row.text("schema_name") ?? "", kind: kind, privilege: privilege, grantee: grantee, grantOption: row.flag("admin_option"))
    }
}

/// The statements that set and clear default privileges, and the query that reads them.
public enum RedshiftDefaultPrivilegeSQL {
    /// `ALTER DEFAULT PRIVILEGES FOR USER jane IN SCHEMA sales GRANT SELECT ON TABLES TO ROLE reader`; `ALL` when
    /// `privileges` is empty. Without `owner`, the defaults are the session user's; without `schema`, they cover every
    /// schema of the database. WITH GRANT OPTION goes only to a user.
    public static func grant(_ privileges: [String], on kind: RedshiftDefaultObjectKind, to grantee: RedshiftGrantee, owner: String? = nil,
                             schema: String? = nil, withGrantOption: Bool = false) -> String {
        prefix(owner: owner, schema: schema) + " GRANT " + RedshiftGrantSQL.list(privileges) + " ON " + kind.rawValue + " TO " + grantee.sql
            + (withGrantOption && grantee.takesGrantOption ? " WITH GRANT OPTION" : "")
    }

    /// `ALTER DEFAULT PRIVILEGES FOR USER jane REVOKE INSERT ON TABLES FROM PUBLIC`; with `grantOptionOnly` (users only),
    /// `REVOKE GRANT OPTION FOR …`.
    public static func revoke(_ privileges: [String], on kind: RedshiftDefaultObjectKind, from grantee: RedshiftGrantee, owner: String? = nil,
                              schema: String? = nil, grantOptionOnly: Bool = false) -> String {
        prefix(owner: owner, schema: schema) + " REVOKE " + (grantOptionOnly && grantee.takesGrantOption ? "GRANT OPTION FOR " : "")
            + RedshiftGrantSQL.list(privileges) + " ON " + kind.rawValue + " FROM " + grantee.sql
    }

    /// The statements that take default privileges from `original` to `edited`, for each owner, schema, kind and grantee:
    /// REVOKE for what's dropped, REVOKE GRANT OPTION FOR where only the option goes, GRANT for what's added. REVOKE's
    /// syntax doesn't list DROP, so taking DROP away (or every privilege) is `REVOKE ALL`, followed by GRANTs for what
    /// stays.
    public static func changes(from original: [RedshiftDefaultPrivilege], to edited: [RedshiftDefaultPrivilege]) -> [String] {
        struct Key: Hashable {
            var owner: String
            var schema: String
            var kind: RedshiftDefaultObjectKind
            var grantee: RedshiftGrantee
        }
        let key: (RedshiftDefaultPrivilege) -> Key = { Key(owner: $0.owner, schema: $0.schema, kind: $0.kind, grantee: $0.grantee) }
        var keys: [Key] = []
        for privilege in original + edited where !keys.contains(key(privilege)) { keys.append(key(privilege)) }
        keys.sort { lhs, rhs in
            if lhs.owner != rhs.owner { return RedshiftAccessNames.precedes(lhs.owner, rhs.owner) }
            if lhs.schema != rhs.schema { return RedshiftAccessNames.precedes(lhs.schema, rhs.schema) }
            if lhs.kind != rhs.kind { return (RedshiftDefaultObjectKind.allCases.firstIndex(of: lhs.kind) ?? 0) < (RedshiftDefaultObjectKind.allCases.firstIndex(of: rhs.kind) ?? 0) }
            return lhs.grantee.precedes(rhs.grantee)
        }
        var statements: [String] = []
        for group in keys {
            let ordered: ([String]) -> [String] = { names in group.kind.privileges.filter(names.contains) }
            let options: ([RedshiftDefaultPrivilege]) -> [String: Bool] = { privileges in
                Dictionary(privileges.filter { key($0) == group && $0.isGrantable }.map { ($0.privilege, $0.grantOption) }, uniquingKeysWith: { $0 || $1 })
            }
            let old = options(original)
            let new = options(edited)
            let hadOthers = original.contains { key($0) == group && !$0.isGrantable }
            let owner: String? = group.owner
            let schema: String? = group.schema.isEmpty ? nil : group.schema
            let takesOption = group.grantee.takesGrantOption
            let lost = ordered(old.keys.filter { new[$0] == nil })
            if lost.contains("DROP") || (new.isEmpty && (!old.isEmpty || hadOthers)) {
                statements.append(revoke([], on: group.kind, from: group.grantee, owner: owner, schema: schema))
                let plain = ordered(new.keys.filter { new[$0] != true || !takesOption })
                let optioned = takesOption ? ordered(new.keys.filter { new[$0] == true }) : []
                if !plain.isEmpty { statements.append(grant(plain, on: group.kind, to: group.grantee, owner: owner, schema: schema)) }
                if !optioned.isEmpty { statements.append(grant(optioned, on: group.kind, to: group.grantee, owner: owner, schema: schema, withGrantOption: true)) }
                continue
            }
            let optionTaken = takesOption ? ordered(old.keys.filter { old[$0] == true && new[$0] == false }) : []
            let gained = new.keys.filter { old[$0] == nil }
            let plain = ordered(gained.filter { new[$0] != true || !takesOption })
            let optioned = takesOption ? ordered(gained.filter { new[$0] == true } + old.keys.filter { old[$0] == false && new[$0] == true }) : []
            if !lost.isEmpty { statements.append(revoke(lost, on: group.kind, from: group.grantee, owner: owner, schema: schema)) }
            if !optionTaken.isEmpty {
                statements.append(revoke(optionTaken, on: group.kind, from: group.grantee, owner: owner, schema: schema, grantOptionOnly: true))
            }
            if !plain.isEmpty { statements.append(grant(plain, on: group.kind, to: group.grantee, owner: owner, schema: schema)) }
            if !optioned.isEmpty { statements.append(grant(optioned, on: group.kind, to: group.grantee, owner: owner, schema: schema, withGrantOption: true)) }
        }
        return statements
    }

    /// Every default privilege of the connected database that the session's user may see: all of them for a superuser
    /// or a holder of ACCESS SYSTEM TABLE, those granted to it for others.
    public static let defaults = "SELECT * FROM svv_default_privileges"

    /// `ALTER DEFAULT PRIVILEGES FOR USER jane IN SCHEMA sales`.
    static func prefix(owner: String?, schema: String?) -> String {
        "ALTER DEFAULT PRIVILEGES" + (owner.map { " FOR USER " + RedshiftAccessNames.quoted($0) } ?? "")
            + (schema.map { " IN SCHEMA " + RedshiftAccessNames.quoted($0) } ?? "")
    }
}

extension RedshiftGrantCatalog {
    /// The default privileges of `database`, sorted by owner, schema (every schema first), kind and grantee. Runs on a
    /// connection to `database`: defaults belong to the database they're set in.
    public static func defaultPrivileges(in database: String, session: any RelationalSession) async throws -> [RedshiftDefaultPrivilege] {
        try await session.withConnection(to: database) { connection in
            try await RedshiftAccessQueries.rows(RedshiftDefaultPrivilegeSQL.defaults, on: connection).compactMap { RedshiftDefaultPrivilege($0) }
                .sorted { lhs, rhs in
                    if lhs.owner != rhs.owner { return RedshiftAccessNames.precedes(lhs.owner, rhs.owner) }
                    if lhs.schema != rhs.schema { return RedshiftAccessNames.precedes(lhs.schema, rhs.schema) }
                    if lhs.kind != rhs.kind {
                        return (RedshiftDefaultObjectKind.allCases.firstIndex(of: lhs.kind) ?? 0) < (RedshiftDefaultObjectKind.allCases.firstIndex(of: rhs.kind) ?? 0)
                    }
                    if lhs.grantee != rhs.grantee { return lhs.grantee.precedes(rhs.grantee) }
                    let order = ["SELECT", "INSERT", "UPDATE", "DELETE", "DROP", "REFERENCES", "TRUNCATE", "EXECUTE", "RULE", "TRIGGER"]
                    return (order.firstIndex(of: lhs.privilege) ?? order.count, lhs.privilege) < (order.firstIndex(of: rhs.privilege) ?? order.count, rhs.privilege)
                }
        }
    }
}
