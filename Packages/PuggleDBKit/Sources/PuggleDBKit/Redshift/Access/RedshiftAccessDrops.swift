import Foundation

/// Why Redshift wouldn't drop a user, group or role, read from its error (dg/r_DROP_USER.html, dg/r_DROP_GROUP.html,
/// dg/r_DROP_ROLE.html).
public enum RedshiftDropRefusal: Hashable, Sendable {
    /// `user "jane" can't be dropped because the user owns some object`.
    case ownsObjects
    /// `… because the user has a privilege on some object`, or the group's.
    case holdsPrivileges
    /// `cannot drop this role since it has been granted on a user`.
    case roleGranted
    /// `cannot drop this role since it depends on another role`.
    case roleInHierarchy

    /// The refusal Redshift's error says; nil for another error.
    public init?(_ error: any Error) {
        guard error is any RelationalServerError else { return nil }
        let text = RedshiftAccessQueries.message(of: error).lowercased()
        if text.contains("owns some object") {
            self = .ownsObjects
        } else if text.contains("has a privilege on some object") {
            self = .holdsPrivileges
        } else if text.contains("has been granted on a user") {
            self = .roleGranted
        } else if text.contains("depends on another role") {
            self = .roleInHierarchy
        } else {
            return nil
        }
    }

    /// What to do about it, in a sentence or two, for `grantee` in `database` (the database Redshift checked).
    public func advice(dropping grantee: RedshiftGrantee, in database: String) -> String {
        let name = grantee.name
        switch self {
        case .ownsObjects:
            return "\(name) owns objects in \(database). Give them to another user, or drop them, then drop \(name)."
        case .holdsPrivileges:
            return "\(name) holds privileges in \(database). Revoke them, then drop \(name)."
        case .roleGranted, .roleInHierarchy:
            return "\(name) is granted to users or roles, or has roles of its own. Drop it with FORCE to take it from them first."
        }
    }
}

/// An object a user owns in one database, which keeps the user from being dropped until it has another owner or is
/// gone. There's no statement that hands every object over at once: each changes owner on its own.
public struct RedshiftOwnedObject: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case database
        case schema
        case table
        case view
        case function
        case procedure

        public var title: String { rawValue.capitalized }
    }

    public var kind: Kind
    /// Its database (for a database, its own name).
    public var database: String
    public var schema: String
    public var name: String
    /// A function's or procedure's argument types, which tell overloads apart; nil when Redshift didn't say.
    public var argumentTypes: String?

    public init(kind: Kind, database: String, schema: String = "", name: String, argumentTypes: String? = nil) {
        self.kind = kind
        self.database = database
        self.schema = schema
        self.name = name
        self.argumentTypes = argumentTypes
    }

    public var id: String { [kind.rawValue, database, schema, name, argumentTypes ?? ""].joined(separator: "\u{1E}") }

    public var displayName: String {
        switch kind {
        case .database: name
        case .schema: database + "." + name
        default: [database, schema, name].joined(separator: ".") + (argumentTypes.map { "(" + $0 + ")" } ?? "")
        }
    }

    /// `ALTER TABLE sales.orders OWNER TO joan`, `ALTER SCHEMA sales OWNER TO joan`, `ALTER DATABASE shop OWNER TO joan`,
    /// `ALTER FUNCTION public.add_one(integer) OWNER TO joan`; run in the object's database (a database's in any). Nil
    /// for a function or procedure whose argument types aren't known.
    public func ownerChange(to owner: String) -> String? {
        let newOwner = " OWNER TO " + RedshiftAccessNames.quoted(owner)
        switch kind {
        case .database: return "ALTER DATABASE " + RedshiftAccessNames.quoted(name) + newOwner
        case .schema: return "ALTER SCHEMA " + RedshiftAccessNames.quoted(name) + newOwner
        case .table, .view: return "ALTER TABLE " + RedshiftAccessNames.qualified([schema, name]) + newOwner
        case .function, .procedure:
            guard let argumentTypes else { return nil }
            return "ALTER " + kind.rawValue.uppercased() + " " + RedshiftAccessNames.qualified([schema, name]) + "(" + argumentTypes + ")" + newOwner
        }
    }
}

/// Reads what a user owns, from the leader node's catalogs of one database (and PG_DATABASE, which covers them all).
public enum RedshiftOwnedObjectSQL {
    /// The user's ID, from PG_USER.
    static func ownerID(_ user: String) -> String {
        "(SELECT usesysid FROM pg_catalog.pg_user WHERE usename = " + RedshiftLiterals.string(user) + ")"
    }

    /// The databases the user owns.
    public static func databases(ownedBy user: String) -> String {
        "SELECT datname FROM pg_catalog.pg_database WHERE datdba = \(ownerID(user)) ORDER BY datname"
    }

    /// The schemas, tables and views the user owns in the connected database: a kind, a schema and a name each.
    public static func relations(ownedBy user: String) -> String {
        "SELECT 'schema' AS kind, nspname AS schema_name, nspname AS object_name FROM pg_catalog.pg_namespace WHERE nspowner = \(ownerID(user))"
            + " UNION ALL SELECT CASE c.relkind WHEN 'v' THEN 'view' ELSE 'table' END, n.nspname, c.relname FROM pg_catalog.pg_class c"
            + " JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE c.relowner = \(ownerID(user)) AND c.relkind IN ('r', 'v')"
            + " ORDER BY 2, 3"
    }

    /// The functions and procedures the user owns in the connected database, with their argument types.
    public static func routines(ownedBy user: String) -> String {
        "SELECT CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END AS kind, n.nspname AS schema_name, p.proname AS object_name,"
            + " oidvectortypes(p.proargtypes) AS argument_types FROM pg_catalog.pg_proc_info p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace"
            + " WHERE p.proowner = \(ownerID(user)) ORDER BY 2, 3"
    }

    /// The same without the argument types, where Redshift refuses to give them.
    public static func routineNames(ownedBy user: String) -> String {
        "SELECT CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END AS kind, n.nspname AS schema_name, p.proname AS object_name"
            + " FROM pg_catalog.pg_proc_info p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace WHERE p.proowner = \(ownerID(user)) ORDER BY 2, 3"
    }
}

extension RedshiftGrantCatalog {
    /// What `user` owns in `database`: the databases it owns (any of them), and the schemas, tables, views, functions and
    /// procedures it owns there. Tables a materialized view keeps its rows in (`mv_tbl__…`) go with the view.
    public static func objects(ownedBy user: String, in database: String, session: any RelationalSession) async throws -> [RedshiftOwnedObject] {
        try await session.withConnection(to: database) { connection in
            var owned = try await RedshiftAccessQueries.rows(RedshiftOwnedObjectSQL.databases(ownedBy: user), on: connection).compactMap { row in
                row.text("datname").map { RedshiftOwnedObject(kind: .database, database: $0, name: $0) }
            }
            for row in try await RedshiftAccessQueries.rows(RedshiftOwnedObjectSQL.relations(ownedBy: user), on: connection) {
                guard let kind = row.text("kind").flatMap(RedshiftOwnedObject.Kind.init(rawValue:)), let schema = row.text("schema_name"),
                      let name = row.text("object_name"), !name.hasPrefix("mv_tbl__") else { continue }
                owned.append(RedshiftOwnedObject(kind: kind, database: database, schema: schema, name: name))
            }
            let routines: [RedshiftAccessRow]
            do {
                routines = try await RedshiftAccessQueries.rows(RedshiftOwnedObjectSQL.routines(ownedBy: user), on: connection)
            } catch let refusal where RedshiftAccessQueries.isRefusal(refusal) {
                routines = try await RedshiftAccessQueries.rows(RedshiftOwnedObjectSQL.routineNames(ownedBy: user), on: connection)
            }
            for row in routines {
                guard let kind = row.text("kind").flatMap(RedshiftOwnedObject.Kind.init(rawValue:)), let schema = row.text("schema_name"),
                      let name = row.text("object_name") else { continue }
                owned.append(RedshiftOwnedObject(kind: kind, database: database, schema: schema, name: name,
                                                 argumentTypes: row["argument_types"].map { $0.trimmingCharacters(in: .whitespaces) }))
            }
            return owned
        }
    }
}
