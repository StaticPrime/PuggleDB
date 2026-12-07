import Foundation

/// Reads who holds what in Amazon Redshift.
///
/// An object's grants come from SHOW GRANTS (and a table's column grants from SHOW COLUMN GRANTS), which AWS recommends
/// for finding privileges: it works the same for local, datashare and external objects (dg/r_SHOW_GRANTS.html). Where
/// Redshift refuses it (a patch level without it, more than 10,000 rows) and for the kinds it doesn't cover
/// (procedures, languages, models, datashares), the grants come from the SVV privilege views of the object's database.
///
/// **What a reader sees depends on who it is:** SHOW GRANTS shows only the grants visible to the session's user, and the
/// SVV views show everything only to superusers (and, for some, users with ACCESS SYSTEM TABLE or SYSLOG ACCESS
/// UNRESTRICTED). An empty list may only mean the user can't see the grants.
///
/// On Serverless each read is a billed query, so the tools read when a sheet opens or the person refreshes, never on
/// a timer.
public enum RedshiftGrantCatalog {
    /// Who holds what on an object: its own grants, a table's or view's column grants, and for a database or schema the
    /// scoped grants it carries, in the order the tools list them. Runs in the object's database (the session's own for a
    /// database, or for an object in a database made from a datashare).
    public static func grants(on object: RedshiftGrantObject, session: any RelationalSession) async throws -> [RedshiftGrant] {
        try await session.withConnection(to: object.statementDatabase(default: session.defaultDatabase)) { connection in
            try await grants(on: object, connection: connection)
        }
    }

    /// The same, on a connection the caller holds: a rebuild's, in the table's database. Read before a transaction
    /// begins: a refused SHOW GRANTS ends an open transaction block, and the views it falls back on then can't be read.
    public static func grants(on object: RedshiftGrantObject, connection: any RelationalConnection) async throws -> [RedshiftGrant] {
        var grants = try await objectGrants(on: object, connection: connection)
        if object.type.takesColumnGrants {
            grants += try await columnGrants(on: object, connection: connection)
        }
        return RedshiftGrant.sorted(merged(grants))
    }

    /// The object's own grants (and a database's or schema's scoped grants): SHOW GRANTS, or the SVV view when Redshift
    /// refuses SHOW GRANTS or it doesn't cover the kind.
    static func objectGrants(on object: RedshiftGrantObject, connection: any RelationalConnection) async throws -> [RedshiftGrant] {
        let view = object.isInSharedDatabase ? nil : RedshiftGrantSQL.privilegeQuery(for: object)
        guard let show = RedshiftGrantSQL.showGrants(on: object) else {
            guard let view else { return [] }
            return try await viewGrants(view, on: object, connection: connection)
        }
        do {
            return try await RedshiftAccessQueries.rows(show, on: connection).compactMap { grant(on: object, row: $0) }
        } catch let refusal where RedshiftAccessQueries.isRefusal(refusal) {
            guard let view else { throw refusal }
            do {
                return try await viewGrants(view, on: object, connection: connection)
            } catch let error where RedshiftAccessQueries.isRefusal(error) {
                throw refusal
            }
        }
    }

    /// A table's or view's column grants: SHOW COLUMN GRANTS, or SVV_COLUMN_PRIVILEGES where Redshift refuses it.
    static func columnGrants(on object: RedshiftGrantObject, connection: any RelationalConnection) async throws -> [RedshiftGrant] {
        guard let show = RedshiftGrantSQL.showColumnGrants(on: object) else { return [] }
        do {
            return try await RedshiftAccessQueries.rows(show, on: connection).compactMap { grant(on: object, row: $0, column: true) }
        } catch let refusal where RedshiftAccessQueries.isRefusal(refusal) {
            guard !object.isInSharedDatabase, let view = RedshiftGrantSQL.columnPrivilegeQuery(for: object) else { throw refusal }
            do {
                return try await RedshiftAccessQueries.rows(view, on: connection).compactMap { grant(on: object, row: $0, column: true) }
            } catch let error where RedshiftAccessQueries.isRefusal(error) {
                throw refusal
            }
        }
    }

    /// The grants an SVV view lists for the object; a function's or procedure's only for its own arguments.
    static func viewGrants(_ sql: String, on object: RedshiftGrantObject, connection: any RelationalConnection) async throws -> [RedshiftGrant] {
        try await RedshiftAccessQueries.rows(sql, on: connection).compactMap { row in
            if let wanted = object.argumentTypes, let shown = row["argument_types"], argumentKey(shown) != argumentKey(wanted) { return nil }
            return grant(on: object, row: row)
        }
    }

    /// A grant on `object` from a row of SHOW GRANTS ON, SHOW COLUMN GRANTS or an SVV privilege view; nil for a row that
    /// isn't one PuggleDB can read (a kind of grantee it doesn't know), or that's about another kind of object than the
    /// one asked for. `column`: the row is a column grant's.
    static func grant(on object: RedshiftGrantObject, row: RedshiftAccessRow, column: Bool = false) -> RedshiftGrant? {
        guard let privilege = row.text("privilege_type"), let type = row.text("identity_type"),
              let grantee = RedshiftGrantee(shownType: type, name: row["identity_name"] ?? "") else { return nil }
        if let shownType = row.text("object_type")?.uppercased() {
            switch object.type.level {
            case .schema: guard shownType == "SCHEMA" else { return nil }
            case .schemaObject where !column: guard shownType != "SCHEMA", shownType != "DATABASE", shownType != "COLUMN" else { return nil }
            default: break
            }
        }
        let columnName = column ? row["column_name"]?.trimmingCharacters(in: .whitespaces) : nil
        if column, columnName?.isEmpty ?? true { return nil }
        return RedshiftGrant(privilege: privilege, object: object, column: columnName,
                             scope: column ? nil : row.text("privilege_scope").flatMap(RedshiftGrantScope.init(shown:)), grantee: grantee,
                             grantOption: row.flag("admin_option"), grantor: row.text("grantor_name") ?? "")
    }

    /// One grant for each privilege, grantee, object, column and scope: a privilege granted more than once (by two
    /// grantors) keeps the grant option if either gave it, and names both grantors.
    static func merged(_ grants: [RedshiftGrant]) -> [RedshiftGrant] {
        var order: [String] = []
        var byID: [String: RedshiftGrant] = [:]
        for grant in grants {
            guard var kept = byID[grant.id] else {
                order.append(grant.id)
                byID[grant.id] = grant
                continue
            }
            kept.grantOption = kept.grantOption || grant.grantOption
            if !grant.grantor.isEmpty, !kept.grantor.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).contains(grant.grantor) {
                kept.grantor = kept.grantor.isEmpty ? grant.grantor : kept.grantor + ", " + grant.grantor
            }
            byID[grant.id] = kept
        }
        return order.compactMap { byID[$0] }
    }

    /// Argument types as they compare: lower case, spaces around commas and runs of spaces taken out.
    static func argumentKey(_ text: String) -> String {
        text.lowercased().split(separator: ",").map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.joined(separator: ",")
    }
}
