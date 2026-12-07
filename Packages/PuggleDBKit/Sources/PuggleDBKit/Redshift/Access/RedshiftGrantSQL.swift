import Foundation

/// Privileges on some of a table's columns: `SELECT (id, total)`.
public struct RedshiftColumnPrivilege: Hashable, Sendable {
    /// SELECT or UPDATE.
    public var privilege: String
    /// The columns, as Redshift keeps their names.
    public var columns: [String]

    public init(_ privilege: String, columns: [String]) {
        self.privilege = RedshiftGrant.normalized(privilege)
        self.columns = columns
    }

    /// `SELECT (id, total)`.
    var sql: String {
        privilege + " (" + columns.map(RedshiftAccessNames.quoted).joined(separator: ", ") + ")"
    }
}

/// The GRANT and REVOKE statements the access tools run, the SHOW GRANTS that read what's granted, and the statements
/// that give a rebuilt table back its grants.
///
/// Statements name an object as they would in its own database (`public.orders`), so they run there
/// (`RedshiftGrantObject.statementDatabase(default:)`); an object in a database made from a datashare is named in three
/// parts and runs in the session's own database.
///
/// **REVOKE has no CASCADE** in Redshift: it takes back only what the one running it granted (RESTRICT, its default), so
/// none of these statements ever writes CASCADE (dg/r_REVOKE.html).
public enum RedshiftGrantSQL {
    // MARK: GRANT and REVOKE on an object

    /// `GRANT SELECT, INSERT ON TABLE public.orders TO jane WITH GRANT OPTION`; `ALL` when `privileges` is empty. The
    /// grant option goes only to a user (never a group, a role or PUBLIC), so it's left off for the rest.
    public static func grant(_ privileges: [String], on object: RedshiftGrantObject, to grantee: RedshiftGrantee, withGrantOption: Bool = false) -> String {
        "GRANT " + list(privileges) + " ON " + object.onClause + " TO " + grantee.sql + (withGrantOption && grantee.takesGrantOption ? " WITH GRANT OPTION" : "")
    }

    /// `REVOKE SELECT ON TABLE public.orders FROM jane`; with `grantOptionOnly`, `REVOKE GRANT OPTION FOR SELECT …`, which
    /// leaves the privilege and takes back only the right to grant it on.
    public static func revoke(_ privileges: [String], on object: RedshiftGrantObject, from grantee: RedshiftGrantee, grantOptionOnly: Bool = false) -> String {
        "REVOKE " + (grantOptionOnly ? "GRANT OPTION FOR " : "") + list(privileges) + " ON " + object.onClause + " FROM " + grantee.sql
    }

    // MARK: Columns

    /// `GRANT SELECT (id, total), UPDATE (total) ON TABLE public.orders TO jane`. Column grants take no grant option, and
    /// late-binding views take none (dg/r_GRANT-usage-notes.html).
    public static func grant(columns: [RedshiftColumnPrivilege], on object: RedshiftGrantObject, to grantee: RedshiftGrantee) -> String {
        "GRANT " + columns.map(\.sql).joined(separator: ", ") + " ON " + object.onClause + " TO " + grantee.sql
    }

    /// `REVOKE SELECT (id, total) ON TABLE public.orders FROM jane`.
    public static func revoke(columns: [RedshiftColumnPrivilege], on object: RedshiftGrantObject, from grantee: RedshiftGrantee) -> String {
        "REVOKE " + columns.map(\.sql).joined(separator: ", ") + " ON " + object.onClause + " FROM " + grantee.sql
    }

    // MARK: Scoped grants

    /// `GRANT SELECT FOR TABLES IN SCHEMA sales TO jane WITH GRANT OPTION`, `GRANT USAGE FOR SCHEMAS IN DATABASE shop TO
    /// ROLE reader`: the privileges on every object of the kind in the database or schema, those made later included.
    /// Scoped grants go only to users and roles; `ALL` when `privileges` is empty.
    public static func grant(_ privileges: [String], for scope: RedshiftGrantScope, in container: RedshiftGrantObject, to grantee: RedshiftGrantee,
                             withGrantOption: Bool = false) -> String {
        "GRANT " + list(privileges) + " " + scopeClause(scope, in: container) + " TO " + grantee.sql
            + (withGrantOption && grantee.takesGrantOption ? " WITH GRANT OPTION" : "")
    }

    /// `REVOKE SELECT FOR TABLES IN SCHEMA sales FROM jane`; with `grantOptionOnly`, `REVOKE GRANT OPTION FOR SELECT …`.
    public static func revoke(_ privileges: [String], for scope: RedshiftGrantScope, in container: RedshiftGrantObject, from grantee: RedshiftGrantee,
                              grantOptionOnly: Bool = false) -> String {
        "REVOKE " + (grantOptionOnly ? "GRANT OPTION FOR " : "") + list(privileges) + " " + scopeClause(scope, in: container) + " FROM " + grantee.sql
    }

    /// `FOR TABLES IN SCHEMA sales`, `FOR SCHEMAS IN DATABASE shop`; a schema of a database made from a datashare names
    /// its database too (`FOR TABLES IN SCHEMA public DATABASE shared_sales`).
    static func scopeClause(_ scope: RedshiftGrantScope, in container: RedshiftGrantObject) -> String {
        let place: String
        if container.type.level == .schema {
            place = "SCHEMA " + RedshiftAccessNames.quoted(container.name)
                + (container.isInSharedDatabase ? " DATABASE " + RedshiftAccessNames.quoted(container.database) : "")
        } else {
            place = "DATABASE " + RedshiftAccessNames.quoted(container.database)
        }
        return "FOR " + scope.rawValue + " IN " + place
    }

    // MARK: Many grants at once

    /// One REVOKE for each object, column set, scope and grantee among `grants`, their privileges together, in the order
    /// they came; with `grantOptionOnly`, only for grants that have the option (`REVOKE GRANT OPTION FOR …`). Privileges
    /// GRANT doesn't take on their own (a table's RULE and TRIGGER) aren't named: when every privilege a table takes goes,
    /// the statement says `ALL`, which takes them too.
    public static func revokes(of grants: [RedshiftGrant], grantOptionOnly: Bool = false) -> [String] {
        var order: [String] = []
        var groups: [String: [RedshiftGrant]] = [:]
        for grant in grants where grant.isGrantable && (!grantOptionOnly || (grant.grantOption && grant.column == nil)) {
            let key = [grant.object.id, grant.column == nil ? "" : "columns", grant.scope?.rawValue ?? "", grant.grantee.id].joined(separator: "\u{1E}")
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(grant)
        }
        return order.compactMap { key in
            guard let group = groups[key], let first = group.first else { return nil }
            if first.column != nil {
                return revoke(columns: columnPrivileges(group, column: { $0 }), on: first.object, from: first.grantee)
            }
            let privileges = unique(group.map(\.privilege))
            if let scope = first.scope {
                return revoke(privileges, for: scope, in: first.object, from: first.grantee, grantOptionOnly: grantOptionOnly)
            }
            return revoke(collapsed(privileges, on: first.object.type), on: first.object, from: first.grantee, grantOptionOnly: grantOptionOnly)
        }
    }

    /// The GRANTs that give a rebuilt object back the grants its old self had, as `RedshiftGrantCatalog.grants(on:)` read
    /// them before the rebuild began: one statement for each grantee's privileges on the object (another for those it
    /// may grant on), and one for its column privileges. `ALL` stands for a table's or view's privileges when the
    /// grantee had every one.
    ///
    /// Left out: scoped grants (on every table of a schema or database, which reach the new table by themselves),
    /// grants to `owner` (an owner holds every privilege anyway), and grants on columns `column` maps to nil (dropped by
    /// the rebuild). `column` maps an old column's name to its name in the new table.
    public static func restoring(_ grants: [RedshiftGrant], on object: RedshiftGrantObject, owner: String? = nil,
                                 column: (String) -> String? = { $0 }) -> [String] {
        var order: [RedshiftGrantee] = []
        var direct: [RedshiftGrantee: [RedshiftGrant]] = [:]
        var columns: [RedshiftGrantee: [RedshiftGrant]] = [:]
        for grant in grants where grant.scope == nil && grant.isGrantable {
            if let owner, grant.grantee.kind == .user, RedshiftAccessNames.same(grant.grantee.name, owner) { continue }
            if !order.contains(grant.grantee) { order.append(grant.grantee) }
            if grant.column == nil { direct[grant.grantee, default: []].append(grant) } else { columns[grant.grantee, default: []].append(grant) }
        }
        var statements: [String] = []
        for grantee in order.sorted(by: { $0.precedes($1) }) {
            let held = direct[grantee] ?? []
            let withOption = unique(held.filter(\.grantOption).map(\.privilege))
            let without = unique(held.filter { !$0.grantOption }.map(\.privilege)).filter { !withOption.contains($0) }
            if !without.isEmpty { statements.append(grant(collapsed(without, on: object.type), on: object, to: grantee)) }
            if !withOption.isEmpty { statements.append(grant(collapsed(withOption, on: object.type), on: object, to: grantee, withGrantOption: true)) }
            let columnPrivileges = columnPrivileges(columns[grantee] ?? [], column: column)
            if !columnPrivileges.isEmpty { statements.append(grant(columns: columnPrivileges, on: object, to: grantee)) }
        }
        return statements
    }

    /// Column grants as privileges on lists of columns, in GRANT's order (SELECT, then UPDATE), each list in the order
    /// the columns came, renamed by `column` and without those it maps to nil.
    static func columnPrivileges(_ grants: [RedshiftGrant], column: (String) -> String?) -> [RedshiftColumnPrivilege] {
        var byPrivilege: [String: [String]] = [:]
        for grant in grants {
            guard let old = grant.column, let name = column(old) else { continue }
            if byPrivilege[grant.privilege]?.contains(name) != true { byPrivilege[grant.privilege, default: []].append(name) }
        }
        return byPrivilege.keys.sorted { (RedshiftGrantObjectType.columnPrivileges.firstIndex(of: $0) ?? 9, $0) < (RedshiftGrantObjectType.columnPrivileges.firstIndex(of: $1) ?? 9, $1) }
            .map { RedshiftColumnPrivilege($0, columns: byPrivilege[$0] ?? []) }
    }

    /// The privileges in the kind's order; none (`ALL`) for a table's or view's when they're every one it takes.
    static func collapsed(_ privileges: [String], on type: RedshiftGrantObjectType) -> [String] {
        let ordered = privileges.sorted { type.rank(of: $0) < type.rank(of: $1) }
        let isRelation = type.keyword == "TABLE"
        return isRelation && Set(type.privileges).isSubset(of: Set(ordered)) ? [] : ordered
    }

    /// The privileges as GRANT lists them; none is `ALL`.
    static func list(_ privileges: [String]) -> String {
        privileges.isEmpty ? "ALL" : privileges.joined(separator: ", ")
    }

    private static func unique(_ privileges: [String]) -> [String] {
        var seen: Set<String> = []
        return privileges.filter { seen.insert($0).inserted }
    }

    // MARK: Reading

    /// `SHOW GRANTS ON TABLE shop.public.orders`, `SHOW GRANTS ON SCHEMA shop.public`, `SHOW GRANTS ON DATABASE shop`,
    /// `SHOW GRANTS ON FUNCTION shop.public.add_one(integer)`; nil for kinds SHOW GRANTS doesn't cover (procedures,
    /// languages, models, datashares, COPY jobs), which `privilegeQuery(for:)` reads (dg/r_SHOW_GRANTS.html).
    public static func showGrants(on object: RedshiftGrantObject) -> String? {
        switch object.type.id {
        case RedshiftGrantObjectType.database.id: "SHOW GRANTS ON DATABASE " + object.fullSQLName
        case RedshiftGrantObjectType.schema.id: "SHOW GRANTS ON SCHEMA " + object.fullSQLName
        case RedshiftGrantObjectType.function.id: "SHOW GRANTS ON FUNCTION " + object.fullSQLName
        case RedshiftGrantObjectType.template.id: "SHOW GRANTS ON TEMPLATE " + object.fullSQLName
        default: object.type.keyword == "TABLE" ? "SHOW GRANTS ON TABLE " + object.fullSQLName : nil
        }
    }

    /// `SHOW COLUMN GRANTS ON TABLE shop.public.orders`; nil for what has no columns of its own to grant on.
    public static func showColumnGrants(on object: RedshiftGrantObject) -> String? {
        object.type.takesColumnGrants ? "SHOW COLUMN GRANTS ON TABLE " + object.fullSQLName : nil
    }

    /// `SHOW GRANTS FOR jane`, `SHOW GRANTS FOR ROLE reader FROM DATABASE shop`: what a user or role holds; nil for a group
    /// or PUBLIC, which SHOW GRANTS FOR doesn't take.
    public static func showGrants(for grantee: RedshiftGrantee, in database: String? = nil) -> String? {
        let target: String
        switch grantee.kind {
        case .user: target = RedshiftAccessNames.quoted(grantee.name)
        case .role: target = "ROLE " + RedshiftAccessNames.quoted(grantee.name)
        default: return nil
        }
        return "SHOW GRANTS FOR " + target + (database.map { " FROM DATABASE " + RedshiftAccessNames.quoted($0) } ?? "")
    }

    /// The SVV view that lists an object's explicit grants in the database it runs in, for kinds SHOW GRANTS doesn't
    /// cover and for patch levels that don't have it: SVV_DATABASE_PRIVILEGES, SVV_SCHEMA_PRIVILEGES,
    /// SVV_RELATION_PRIVILEGES, SVV_FUNCTION_PRIVILEGES (procedures too), SVV_LANGUAGE_PRIVILEGES,
    /// SVV_ML_MODEL_PRIVILEGES and SVV_DATASHARE_PRIVILEGES. Nil for COPY jobs and templates, which no view lists.
    /// Superusers see every grant there; others see what's granted to them, or what they own
    /// (dg/r_SVV_RELATION_PRIVILEGES.html and the views' pages).
    public static func privilegeQuery(for object: RedshiftGrantObject) -> String? {
        let identity = "privilege_type, identity_id, identity_name, identity_type, admin_option"
        let namespace = "namespace_name = " + RedshiftLiterals.string(object.schema)
        switch object.type.id {
        case RedshiftGrantObjectType.database.id:
            return "SELECT \(identity), privilege_scope FROM svv_database_privileges WHERE database_name = " + RedshiftLiterals.string(object.name)
        case RedshiftGrantObjectType.schema.id:
            return "SELECT \(identity), privilege_scope FROM svv_schema_privileges WHERE " + namespace
        case RedshiftGrantObjectType.function.id, RedshiftGrantObjectType.procedure.id:
            return "SELECT argument_types, \(identity) FROM svv_function_privileges WHERE \(namespace) AND function_name = "
                + RedshiftLiterals.string(object.name)
        case RedshiftGrantObjectType.language.id:
            return "SELECT \(identity) FROM svv_language_privileges WHERE language_name = " + RedshiftLiterals.string(object.name)
        case RedshiftGrantObjectType.model.id:
            return "SELECT \(identity) FROM svv_ml_model_privileges WHERE \(namespace) AND model_name = " + RedshiftLiterals.string(object.name)
        case RedshiftGrantObjectType.datashare.id:
            return "SELECT \(identity) FROM svv_datashare_privileges WHERE datashare_name = " + RedshiftLiterals.string(object.name)
        default:
            guard object.type.keyword == "TABLE" else { return nil }
            return "SELECT \(identity) FROM svv_relation_privileges WHERE \(namespace) AND relation_name = " + RedshiftLiterals.string(object.name)
        }
    }

    /// SVV_COLUMN_PRIVILEGES's rows for a table's or view's columns, where SHOW COLUMN GRANTS isn't there.
    public static func columnPrivilegeQuery(for object: RedshiftGrantObject) -> String? {
        guard object.type.takesColumnGrants else { return nil }
        return "SELECT column_name, privilege_type, identity_id, identity_name, identity_type FROM svv_column_privileges WHERE namespace_name = "
            + RedshiftLiterals.string(object.schema) + " AND relation_name = " + RedshiftLiterals.string(object.name)
    }
}
