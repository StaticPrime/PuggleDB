import Foundation

/// Reading what's granted on an object from its access control list, and the GRANT and REVOKE statements that change it.
enum PGPrivilegeStatements {
    /// A table's, a view's, a materialized view's and a foreign table's, in the order GRANT lists them. MAINTAIN came
    /// with PostgreSQL 17.
    static let relationPrivileges = ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER", "MAINTAIN"]
    static let sequencePrivileges = ["USAGE", "SELECT", "UPDATE"]
    static let schemaPrivileges = ["CREATE", "USAGE"]
    static let databasePrivileges = ["CREATE", "CONNECT", "TEMPORARY"]
    static let routinePrivileges = ["EXECUTE"]
    static let typePrivileges = ["USAGE"]
    /// `server_version_num` of PostgreSQL 17, the first with MAINTAIN.
    static let maintainVersion = 170_000

    /// Every privilege in one order, for statements about an object whose kind isn't known exactly.
    static let allPrivileges = relationPrivileges + ["USAGE", "CREATE", "CONNECT", "TEMPORARY", "EXECUTE"]

    /// What `object` can be granted. Without a kind, a relation is taken for a table; without a version, for the
    /// newest servers.
    static func privileges(for object: PGObjectRef, kind: PGRelationKind?, version: PGServerVersion?) -> [String] {
        switch object {
        case .relation:
            if kind == .sequence { return sequencePrivileges }
            if let version, version.number < maintainVersion { return relationPrivileges.filter { $0 != "MAINTAIN" } }
            return relationPrivileges
        case .schema: return schemaPrivileges
        case .database: return databasePrivileges
        case .function: return routinePrivileges
        case .type: return typePrivileges
        case .index, .trigger, .constraint, .role, .extensionNamed: return []
        }
    }

    // MARK: Reading

    private static let aclColumns = """
        a.privilege_type, a.is_grantable,
               CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_catalog.pg_get_userbyid(a.grantee)::text END AS grantee,
               pg_catalog.pg_get_userbyid(a.grantor)::text AS grantor
        """

    /// The query that explodes `object`'s ACL (its kind's default, `acldefault`, when it's NULL: the owner's privileges,
    /// and for databases, functions and types PUBLIC's too), with its parameters and the database it runs in.
    static func aclQuery(for object: PGObjectRef, initialDatabase: String) -> (sql: String, parameters: [String?], database: String)? {
        switch object {
        case .relation(let relation):
            let sql = """
                SELECT c.relkind::text AS kind, \(aclColumns)
                FROM pg_catalog.pg_class c
                JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                CROSS JOIN LATERAL pg_catalog.aclexplode(COALESCE(c.relacl,
                    pg_catalog.acldefault(CASE WHEN c.relkind = 'S' THEN 's' ELSE 'r' END::"char", c.relowner))) a
                WHERE n.nspname = $1 AND c.relname = $2
                """
            return (sql, [relation.schema, relation.name], relation.database)
        case .schema(let database, let name):
            let sql = """
                SELECT \(aclColumns)
                FROM pg_catalog.pg_namespace n
                CROSS JOIN LATERAL pg_catalog.aclexplode(COALESCE(n.nspacl, pg_catalog.acldefault('n', n.nspowner))) a
                WHERE n.nspname = $1
                """
            return (sql, [name], database)
        case .database(let name):
            let sql = """
                SELECT \(aclColumns)
                FROM pg_catalog.pg_database d
                CROSS JOIN LATERAL pg_catalog.aclexplode(COALESCE(d.datacl, pg_catalog.acldefault('d', d.datdba))) a
                WHERE d.datname = $1
                """
            return (sql, [name], initialDatabase)
        case .function(let database, let oid):
            let sql = """
                SELECT \(aclColumns)
                FROM pg_catalog.pg_proc p
                CROSS JOIN LATERAL pg_catalog.aclexplode(COALESCE(p.proacl, pg_catalog.acldefault('f', p.proowner))) a
                WHERE p.oid = $1
                """
            return (sql, [String(oid)], database)
        case .type(let database, let oid):
            let sql = """
                SELECT \(aclColumns)
                FROM pg_catalog.pg_type t
                CROSS JOIN LATERAL pg_catalog.aclexplode(COALESCE(t.typacl, pg_catalog.acldefault('T', t.typowner))) a
                WHERE t.oid = $1
                """
            return (sql, [String(oid)], database)
        case .index, .trigger, .constraint, .role, .extensionNamed:
            return nil
        }
    }

    static func grants(on object: PGObjectRef, session: any PostgresSession) async throws -> [PGGrant] {
        guard let query = aclQuery(for: object, initialDatabase: session.profile.initialDatabase) else { return [] }
        let rows = PGNamedRows(try await session.query(query.sql, parameters: query.parameters, in: query.database)).all
        let order = rows.first?.text("kind") == "S" ? sequencePrivileges : privileges(for: object, kind: nil, version: nil)
        let grants = try rows.map { row in
            PGGrant(grantee: try row.required("grantee"), privilege: try row.required("privilege_type"),
                    isGrantable: row.flag("is_grantable"), grantor: row.text("grantor") ?? "")
        }
        return merged(grants, order: order)
    }

    /// One grant per role and privilege. A privilege several roles granted is grantable when any of them made it so,
    /// and its `grantor` names them all, in the ACL's order. PUBLIC comes first, then roles in name order, each's
    /// privileges in `order`. Roles are told apart scalar by scalar: two whose names differ only in how an accent is
    /// written are two to PostgreSQL.
    static func merged(_ grants: [PGGrant], order: [String]) -> [PGGrant] {
        var merged: [ScalarName: PGGrant] = [:]
        var grantors: [ScalarName: [String]] = [:]
        for grant in grants {
            let key = grant.id
            var entry = merged[key] ?? PGGrant(grantee: grant.grantee, privilege: grant.privilege)
            entry.isGrantable = entry.isGrantable || grant.isGrantable
            merged[key] = entry
            if !grant.grantor.isEmpty, !(grantors[key] ?? []).containsByScalars(grant.grantor) {
                grantors[key, default: []].append(grant.grantor)
            }
        }
        return merged.values.map { grant in
            var grant = grant
            grant.grantor = (grantors[grant.id] ?? []).joined(separator: ", ")
            return grant
        }.sorted { lhs, rhs in
            if !ScalarName.same(lhs.grantee, rhs.grantee) { return granteePrecedes(lhs.grantee, rhs.grantee) }
            return privilegePrecedes(lhs.privilege, rhs.privilege, in: order)
        }
    }

    static func granteePrecedes(_ lhs: String, _ rhs: String) -> Bool {
        if ScalarName.same(lhs, rhs) { return false }
        if lhs == "PUBLIC" { return true }
        if rhs == "PUBLIC" { return false }
        return UserAdministration.nameOrder(lhs, rhs)
    }

    static func privilegePrecedes(_ lhs: String, _ rhs: String, in order: [String]) -> Bool {
        let left = order.firstIndex(of: lhs) ?? order.count
        let right = order.firstIndex(of: rhs) ?? order.count
        return left != right ? left < right : lhs < rhs
    }

    // MARK: Statements

    /// How GRANT and REVOKE name an object.
    enum Target: Hashable {
        /// "public.orders", "SCHEMA sales", "DATABASE shop", "FUNCTION sales.total(integer)".
        case named(String)
        /// An object PuggleDB knows only by OID (`PGObjectRef`'s functions and types): the statement is run through
        /// a DO block that has the server write the object's name (`oid::regprocedure`, `oid::regtype`) after
        /// `keyword`.
        case identified(keyword: String, oid: UInt32, type: String)
    }

    static func target(of object: PGObjectRef) -> Target? {
        switch object {
        case .relation(let relation): .named(relation.qualifiedName)
        case .schema(_, let name): .named("SCHEMA " + PostgresSQL.quoteIdentifier(name))
        case .database(let name): .named("DATABASE " + PostgresSQL.quoteIdentifier(name))
        // ROUTINE takes functions, procedures and aggregates alike.
        case .function(_, let oid): .identified(keyword: "ROUTINE", oid: oid, type: "regprocedure")
        case .type(_, let oid): .identified(keyword: "TYPE", oid: oid, type: "regtype")
        case .index, .trigger, .constraint, .role, .extensionNamed: nil
        }
    }

    /// A function, procedure or aggregate by its signature. An ordered-set aggregate's arguments ("double precision
    /// ORDER BY anyelement") aren't a list GRANT takes, so that one is named by OID.
    static func target(of function: PGFunction) -> Target {
        if function.arguments.contains("ORDER BY ") {
            return .identified(keyword: "ROUTINE", oid: function.oid, type: "regprocedure")
        }
        let keyword = function.kind == .procedure ? "PROCEDURE" : "FUNCTION"
        let name = PostgresSQL.quoteIdentifier(function.schema) + "." + PostgresSQL.quoteIdentifier(function.name)
        return .named("\(keyword) \(name)(\(function.arguments))")
    }

    /// REVOKEs for what each role loses (whole privileges, then grant options alone), then GRANTs for what it gains
    /// (those with the grant option in a statement of their own), role by role, PUBLIC first.
    static func grantSQL(on target: Target, order: [String], from old: [PGGrant], to new: [PGGrant]) -> [String] {
        let before = holdings(old)
        let after = holdings(new)
        let grantees = Set(before.keys).union(after.keys).sorted { granteePrecedes($0.text, $1.text) }
        var revokes: [String] = []
        var grants: [String] = []
        for grantee in grantees {
            let had = before[grantee] ?? [:]
            let has = after[grantee] ?? [:]
            let role = PGStatementWriting.grantee(grantee.text)
            func sorted(_ privileges: some Sequence<String>) -> [String] {
                privileges.sorted { privilegePrecedes($0, $1, in: order) }
            }
            let removed = sorted(had.keys.filter { has[$0] == nil })
            let optionRemoved = sorted(had.keys.filter { had[$0] == true && has[$0] == false })
            let added = sorted(has.keys.filter { had[$0] == nil && has[$0] == false })
            let addedWithOption = sorted(has.keys.filter { has[$0] == true && had[$0] != true })
            if !removed.isEmpty { revokes.append(statement("REVOKE", removed, on: target, "FROM " + role)) }
            if !optionRemoved.isEmpty { revokes.append(statement("REVOKE GRANT OPTION FOR", optionRemoved, on: target, "FROM " + role)) }
            if !added.isEmpty { grants.append(statement("GRANT", added, on: target, "TO " + role)) }
            if !addedWithOption.isEmpty { grants.append(statement("GRANT", addedWithOption, on: target, "TO \(role) WITH GRANT OPTION")) }
        }
        return revokes + grants
    }

    /// Each role's privileges (in capitals), and whether it may grant each, by the role's name scalar by scalar.
    static func holdings(_ grants: [PGGrant]) -> [ScalarName: [String: Bool]] {
        var holdings: [ScalarName: [String: Bool]] = [:]
        for grant in grants {
            let privilege = grant.privilege.uppercased()
            let grantee = ScalarName(grant.grantee)
            holdings[grantee, default: [:]][privilege] = (holdings[grantee]?[privilege] ?? false) || grant.isGrantable
        }
        return holdings
    }

    /// "GRANT SELECT, INSERT ON public.orders TO app", or its DO block for an object known by OID, where any `%` the
    /// statement holds is doubled for `format`.
    static func statement(_ action: String, _ privileges: [String], on target: Target, _ tail: String) -> String {
        let list = privileges.joined(separator: ", ")
        switch target {
        case .named(let name):
            return "\(action) \(list) ON \(name) \(tail)"
        case .identified(let keyword, let oid, let type):
            func escaped(_ text: String) -> String { ScalarText.doubling("%", in: text) }
            let format = escaped("\(action) \(list) ON \(keyword) ") + "%s" + escaped(" " + tail)
            let body = "BEGIN EXECUTE pg_catalog.format(\(PGValues.literal(format)), \(oid)::pg_catalog.\(type)); END"
            return "DO " + PGStatementWriting.dollarQuoted(body, tag: "grant")
        }
    }
}
