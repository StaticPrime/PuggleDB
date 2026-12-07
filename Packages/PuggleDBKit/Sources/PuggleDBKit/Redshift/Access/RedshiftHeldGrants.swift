import Foundation

/// What a user, role or group holds in one database: the Privileges list of its sheet, and what a drop takes back first.
public struct RedshiftHeldGrants: Hashable, Sendable {
    public var grantee: RedshiftGrantee
    public var database: String
    /// Its grants, in the order the tools list them. SHOW GRANTS FOR may also list what the grantee has through PUBLIC
    /// or a role; those name their own grantee.
    public var grants: [RedshiftGrant]
    /// The privilege views Redshift wouldn't read, each with what it said, when SHOW GRANTS FOR was refused or the
    /// grantee is a group.
    public var unread: [RedshiftAccessUnread]

    public init(grantee: RedshiftGrantee, database: String, grants: [RedshiftGrant] = [], unread: [RedshiftAccessUnread] = []) {
        self.grantee = grantee
        self.database = database
        self.grants = grants
        self.unread = unread
    }

    /// The grants made to the grantee itself: what REVOKE takes back before a drop.
    public var own: [RedshiftGrant] { grants.filter { $0.grantee == grantee } }

    /// The statements that revoke every privilege the grantee itself holds here, as few as GRANT's syntax allows.
    public var revokingAll: [String] { RedshiftGrantSQL.revokes(of: own) }
}

extension RedshiftGrantSQL {
    /// An SVV privilege view's query for what one grantee holds in the connected database, and the kind of object its
    /// rows are about.
    struct HeldQuery: Hashable, Sendable {
        /// What the view lists, for a note when Redshift won't read it.
        var list: String
        var sql: String
        var type: RedshiftGrantObjectType
        var columns = false
    }

    /// The SVV privilege views' queries for what `grantee` holds in the connected database: one for each kind of object,
    /// since no view lists them all. SVV_DATABASE_PRIVILEGES covers every database; the rest, the connected one.
    static func heldQueries(for grantee: RedshiftGrantee) -> [HeldQuery] {
        let identity = "identity_type = " + RedshiftLiterals.string(grantee.kind == .globalGroup ? "global_group" : grantee.kind.rawValue)
            + (grantee.kind == .public ? "" : " AND identity_name = " + RedshiftLiterals.string(grantee.name))
        let shown = "privilege_type, identity_id, identity_name, identity_type"
        return [
            HeldQuery(list: "Databases", sql: "SELECT database_name, \(shown), admin_option, privilege_scope FROM svv_database_privileges WHERE \(identity)",
                      type: .database),
            HeldQuery(list: "Schemas", sql: "SELECT namespace_name, \(shown), admin_option, privilege_scope FROM svv_schema_privileges WHERE \(identity)",
                      type: .schema),
            HeldQuery(list: "Tables and views",
                      sql: "SELECT namespace_name, relation_name, \(shown), admin_option FROM svv_relation_privileges WHERE \(identity)", type: .table),
            HeldQuery(list: "Columns",
                      sql: "SELECT namespace_name, relation_name, column_name, \(shown) FROM svv_column_privileges WHERE \(identity)", type: .table,
                      columns: true),
            HeldQuery(list: "Functions and procedures",
                      sql: "SELECT namespace_name, function_name, argument_types, \(shown), admin_option FROM svv_function_privileges WHERE \(identity)",
                      type: .function),
            HeldQuery(list: "Languages", sql: "SELECT language_name, \(shown), admin_option FROM svv_language_privileges WHERE \(identity)",
                      type: .language),
            HeldQuery(list: "Models", sql: "SELECT namespace_name, model_name, \(shown), admin_option FROM svv_ml_model_privileges WHERE \(identity)",
                      type: .model),
            HeldQuery(list: "Datashares", sql: "SELECT datashare_name, \(shown), admin_option FROM svv_datashare_privileges WHERE \(identity)",
                      type: .datashare),
        ]
    }
}

extension RedshiftGrantCatalog {
    /// What a user, role or group holds in `database`: for a user or a role, SHOW GRANTS FOR, which AWS recommends; for a
    /// group, or where SHOW GRANTS FOR is refused, the SVV privilege views, each read on its own so that one Redshift
    /// won't read leaves the others. Runs on a connection to `database`.
    public static func grants(heldBy grantee: RedshiftGrantee, in database: String, session: any RelationalSession) async throws -> RedshiftHeldGrants {
        try await session.withConnection(to: database) { connection in
            try await grants(heldBy: grantee, in: database, connection: connection)
        }
    }

    /// The same, on a connection to `database` the caller holds. Throws SHOW GRANTS FOR's error when the views are
    /// refused too, and the first view's error for a group when every view is refused.
    public static func grants(heldBy grantee: RedshiftGrantee, in database: String, connection: any RelationalConnection) async throws
        -> RedshiftHeldGrants {
        var held = RedshiftHeldGrants(grantee: grantee, database: database)
        var showRefusal: (any Error)?
        if let show = RedshiftGrantSQL.showGrants(for: grantee, in: database) {
            do {
                let rows = try await RedshiftAccessQueries.rows(show, on: connection)
                held.grants = RedshiftGrant.sorted(merged(rows.compactMap { heldGrant(row: $0, database: database) }))
                return held
            } catch let refusal where RedshiftAccessQueries.isRefusal(refusal) {
                showRefusal = refusal
            }
        }
        var grants: [RedshiftGrant] = []
        var firstRefusal: (any Error)?
        let queries = RedshiftGrantSQL.heldQueries(for: grantee)
        for query in queries {
            do {
                let rows = try await RedshiftAccessQueries.rows(query.sql, on: connection)
                grants += rows.compactMap { heldGrant(row: $0, database: database, type: query.type, column: query.columns) }
            } catch let refusal where RedshiftAccessQueries.isRefusal(refusal) {
                firstRefusal = firstRefusal ?? refusal
                held.unread.append(RedshiftAccessUnread(list: query.list, message: RedshiftAccessQueries.message(of: refusal)))
            }
        }
        if held.unread.count == queries.count, let refusal = showRefusal ?? firstRefusal { throw refusal }
        held.grants = RedshiftGrant.sorted(merged(grants))
        return held
    }

    /// A grant from a row of SHOW GRANTS FOR, whose `object_type` says what it's on; nil for a row PuggleDB can't read,
    /// and for a column's grant that doesn't name its column, which would read as the whole table's.
    static func heldGrant(row: RedshiftAccessRow, database: String) -> RedshiftGrant? {
        guard let shownType = row.text("object_type") else { return nil }
        let column = row.text("column_name")
        let isColumn = shownType.uppercased() == "COLUMN"
        if isColumn, column == nil { return nil }
        let objectType: RedshiftGrantObjectType = isColumn ? .table : RedshiftGrantObjectType.named(shownType)
        return heldGrant(row: row, database: row.text("database_name") ?? database, type: objectType, column: column != nil)
    }

    /// A grant from a row about an object of kind `type`: SHOW GRANTS FOR's, or an SVV privilege view's; nil for a row
    /// without what it names.
    static func heldGrant(row: RedshiftAccessRow, database: String, type: RedshiftGrantObjectType, column: Bool = false) -> RedshiftGrant? {
        guard let privilege = row.text("privilege_type"), let shownGrantee = row.text("identity_type"),
              let grantee = RedshiftGrantee(shownType: shownGrantee, name: row["identity_name"] ?? "") else { return nil }
        let schema = row.text("namespace_name") ?? row.text("schema_name") ?? ""
        let object: RedshiftGrantObject
        switch type.level {
        case .database:
            guard let name = row.text("database_name") ?? Optional(database) else { return nil }
            object = .database(name)
        case .schema:
            guard !schema.isEmpty else { return nil }
            object = .schema(database: database, name: schema)
        case .databaseObject:
            guard let name = row.text("language_name") ?? row.text("datashare_name") ?? row.text("object_name") else { return nil }
            object = RedshiftGrantObject(type: type, database: database, name: name)
        case .schemaObject:
            guard !schema.isEmpty,
                  let shownName = row.text("relation_name") ?? row.text("function_name") ?? row.text("model_name") ?? row.text("table_name")
                  ?? row.text("object_name") else { return nil }
            var name = shownName
            var arguments = row["argument_types"].map { $0.trimmingCharacters(in: .whitespaces) }
            if type == .function || type == .procedure, arguments == nil, shownName.hasSuffix(")"), let open = shownName.firstIndex(of: "(") {
                name = String(shownName[..<open])
                arguments = String(shownName[shownName.index(after: open)..<shownName.index(before: shownName.endIndex)])
            }
            object = RedshiftGrantObject(type: type, database: database, schema: schema, name: name,
                                         argumentTypes: type == .function || type == .procedure ? arguments : nil)
        }
        let columnName = column ? row.text("column_name") : nil
        if column, columnName == nil { return nil }
        let scope = column ? nil : row.text("privilege_scope").flatMap(RedshiftGrantScope.init(shown:))
        return RedshiftGrant(privilege: privilege, object: object, column: columnName, scope: scope, grantee: grantee,
                             grantOption: row.flag("admin_option"), grantor: row.text("grantor_name") ?? "")
    }
}
