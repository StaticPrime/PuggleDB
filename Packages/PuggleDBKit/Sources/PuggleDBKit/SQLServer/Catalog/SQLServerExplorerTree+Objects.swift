import Foundation

extension SQLServerExplorerTree {
    /// The ref a child of a table-like node is acted on through: a table type’s own name for its columns and
    /// constraints (its node’s object is the hidden table that holds them), the object otherwise.
    static func owner(of folder: RelationalExplorerNode, object: RelationalObjectRef) -> RelationalObjectRef {
        guard let name = folder.values["owner_name"] else { return object }
        return RelationalObjectRef(database: object.database, schema: object.schema, name: name)
    }

    /// The values every child of a table-like folder carries: its name, and the type and owner name of what it belongs
    /// to (for its extended properties).
    static func childValues(_ name: String, folder: RelationalExplorerNode, _ more: [String: String] = [:]) -> [String: String] {
        var values = more
        values["name"] = name
        if let type = folder.values["parent_type"] { values["parent_type"] = type }
        if let owner = folder.values["owner_name"] { values["owner_name"] = owner }
        return values
    }

    /// Whether a name passes a filter, compared here rather than by the server (a folder of one object’s columns is
    /// small): ignoring case, as most collations do.
    static func matches(_ filter: SQLServerExplorerFilter?, name: String, inPrimaryKey: Bool = false) -> Bool {
        guard let filter else { return true }
        if let wanted = filter.inPrimaryKey, wanted != inPrimaryKey { return false }
        guard !filter.name.isEmpty else { return true }
        switch filter.nameMatch {
        case .contains: return name.localizedCaseInsensitiveContains(filter.name)
        case .doesNotContain: return !name.localizedCaseInsensitiveContains(filter.name)
        case .startsWith: return name.lowercased().hasPrefix(filter.name.lowercased())
        case .equals: return name.caseInsensitiveCompare(filter.name) == .orderedSame
        case .doesNotEqual: return name.caseInsensitiveCompare(filter.name) != .orderedSame
        }
    }

    // MARK: Columns

    /// An object’s columns: “PK, FK, nvarchar(50), not null”, keyed or typed symbols, and badges for hidden, masked,
    /// encrypted and sparse columns.
    func columns(under node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let sets = try await results("the columns", SQLServerCatalogSQL.objectColumns(features: context.features), [SQLServerCatalogText.objectName(object)],
                                     in: object.database, count: 2, context)
        let isView = node.values["parent_type"] == "V"
        let owner = Self.owner(of: node, object: object)
        var nodes: [RelationalExplorerNode] = []
        for row in sets[1] {
            let (column, facts) = try SQLServerCatalogReader.column(row, database: object.database)
            guard Self.matches(filter, name: column.name, inPrimaryKey: column.isPrimaryKey) else { continue }
            let isForeignKey = row.bool("in_foreign_key")
            var badges: [RelationalExplorerBadge] = []
            if column.isHidden { badges.append(RelationalExplorerBadge("Hidden")) }
            if facts.maskingFunction != nil { badges.append(RelationalExplorerBadge("Masked", style: .info)) }
            if facts.encryptionType != nil { badges.append(RelationalExplorerBadge("Encrypted", style: .info)) }
            if column.isSparse { badges.append(RelationalExplorerBadge("Sparse")) }
            let symbol = column.isPrimaryKey ? "key.fill" : isForeignKey ? "key" : SQLServerExplorerNodes.symbol(column.type.category)
            nodes.append(SQLServerExplorerNodes.item(
                .column, [column.name], under: node, title: column.name,
                detail: SQLServerExplorerNodes.columnDetail(column, facts: facts, isForeignKey: isForeignKey, isView: isView), symbol: symbol, badges: badges,
                database: object.database, object: object,
                target: .other(kind: SQLServerExplorerKind.column.rawValue, database: object.database, schema: owner.schema, name: column.name, parent: owner),
                values: Self.childValues(column.name, folder: node, ["column_id": String(column.position), "type": column.type.name])))
        }
        return nodes
    }

    // MARK: Keys and constraints

    /// The primary key, unique constraints and foreign keys: clustered or not, and where a foreign key points; dimmed
    /// when disabled, badged when not trusted.
    func keys(under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let sql = """
            SELECT kc.name, RTRIM(kc.type) AS type, i.type AS index_type, i.is_disabled, CAST(NULL AS sysname) AS referenced_schema,
                   CAST(NULL AS sysname) AS referenced_table, CAST(0 AS bit) AS is_not_trusted, CASE WHEN kc.type = 'PK' THEN 0 ELSE 1 END AS sort_order
            FROM sys.key_constraints AS kc
            JOIN sys.indexes AS i ON i.object_id = kc.parent_object_id AND i.index_id = kc.unique_index_id
            WHERE kc.parent_object_id = OBJECT_ID(@name)
            UNION ALL
            SELECT fk.name, 'F', NULL, fk.is_disabled, SCHEMA_NAME(rt.schema_id), rt.name, fk.is_not_trusted, 2
            FROM sys.foreign_keys AS fk
            JOIN sys.objects AS rt ON rt.object_id = fk.referenced_object_id
            WHERE fk.parent_object_id = OBJECT_ID(@name)
            ORDER BY sort_order, name
            """
        let owner = Self.owner(of: node, object: object)
        return try await rows("the keys", sql, [SQLServerCatalogText.objectName(object)], in: object.database, context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let kind: SQLServerExplorerKind = switch row.optional("type") {
            case "PK": .primaryKey
            case "UQ": .uniqueKey
            default: .foreignKey
            }
            var detail: String?
            if kind == .foreignKey, let schema = row.optional("referenced_schema"), let table = row.optional("referenced_table") {
                detail = "→ " + schema + "." + table
            } else if let type = row.int("index_type") {
                detail = type == 1 || type == 5 ? "Clustered" : "Non-Clustered"
            }
            let isDisabled = row.bool("is_disabled")
            var badges: [RelationalExplorerBadge] = []
            if isDisabled { badges.append(RelationalExplorerBadge("Disabled")) }
            if row.bool("is_not_trusted") { badges.append(RelationalExplorerBadge("Not trusted", style: .warning)) }
            return SQLServerExplorerNodes.item(kind, [name], under: node, title: name, detail: detail, badges: badges, isDimmed: isDisabled,
                                               database: object.database, object: object,
                                               target: .other(kind: kind.rawValue, database: object.database, schema: owner.schema, name: name, parent: owner),
                                               values: Self.childValues(name, folder: node))
        }
    }

    /// Check and default constraints, and a graph edge table’s edge constraints.
    func constraints(under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let edges = context.features.edgeConstraints
            ? """
              UNION ALL
              SELECT ec.name, 'EC', NULL, ec.is_disabled, ec.is_not_trusted, NULL
              FROM sys.edge_constraints AS ec WHERE ec.parent_object_id = OBJECT_ID(@name)
              """
            : ""
        let sql = """
            SELECT cc.name, 'C' AS type, cc.definition, cc.is_disabled, cc.is_not_trusted, COL_NAME(cc.parent_object_id, cc.parent_column_id) AS column_name
            FROM sys.check_constraints AS cc WHERE cc.parent_object_id = OBJECT_ID(@name)
            UNION ALL
            SELECT dc.name, 'D', dc.definition, CAST(0 AS bit), CAST(0 AS bit), COL_NAME(dc.parent_object_id, dc.parent_column_id)
            FROM sys.default_constraints AS dc WHERE dc.parent_object_id = OBJECT_ID(@name)
            \(edges)
            ORDER BY name
            """
        let owner = Self.owner(of: node, object: object)
        return try await rows("the constraints", sql, [SQLServerCatalogText.objectName(object)], in: object.database, context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let kind: SQLServerExplorerKind = switch row.optional("type") {
            case "D": .defaultConstraint
            case "EC": .edgeConstraint
            default: .checkConstraint
            }
            var detail = row.optional("definition")
            if kind == .defaultConstraint, let column = row.optional("column_name") { detail = column + " = " + (detail ?? "") }
            let isDisabled = row.bool("is_disabled")
            var badges: [RelationalExplorerBadge] = []
            if isDisabled { badges.append(RelationalExplorerBadge("Disabled")) }
            if row.bool("is_not_trusted") { badges.append(RelationalExplorerBadge("Not trusted", style: .warning)) }
            var more: [String: String] = [:]
            if let column = row.optional("column_name") { more["column"] = column }
            return SQLServerExplorerNodes.item(kind, [name], under: node, title: name, detail: detail, badges: badges, isDimmed: isDisabled,
                                               database: object.database, object: object,
                                               target: .other(kind: kind.rawValue, database: object.database, schema: owner.schema, name: name, parent: owner),
                                               values: Self.childValues(name, folder: node, more))
        }
    }

    // MARK: Triggers, indexes and statistics

    /// A table’s or view’s DML triggers: when they fire and on what; dimmed when disabled.
    func triggers(under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let sql = """
            SELECT tr.object_id, tr.name, tr.is_disabled, tr.is_instead_of_trigger, RTRIM(tr.type) AS type,
                   CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted
            FROM sys.triggers AS tr
            LEFT JOIN sys.sql_modules AS m ON m.object_id = tr.object_id
            WHERE tr.parent_class = 1 AND tr.parent_id = OBJECT_ID(@name)
            ORDER BY tr.name;
            SELECT te.object_id, te.type_desc
            FROM sys.trigger_events AS te
            JOIN sys.triggers AS tr ON tr.object_id = te.object_id
            WHERE tr.parent_class = 1 AND tr.parent_id = OBJECT_ID(@name)
            ORDER BY te.object_id, te.type;
            """
        let sets = try await results("the triggers", sql, [SQLServerCatalogText.objectName(object)], in: object.database, count: 2, context)
        var events: [String: [String]] = [:]
        for row in sets[1] { if let event = row.optional("type_desc") { events[row.optional("object_id") ?? "", default: []].append(event) } }
        return sets[0].compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let id = row.optional("object_id") ?? ""
            let timing = row.bool("is_instead_of_trigger") ? "INSTEAD OF" : "AFTER"
            let detail = timing + ((events[id] ?? []).isEmpty ? "" : " " + (events[id] ?? []).joined(separator: ", "))
            let isDisabled = row.bool("is_disabled")
            var badges: [RelationalExplorerBadge] = []
            if isDisabled { badges.append(RelationalExplorerBadge("Disabled")) }
            if row.bool("is_encrypted") { badges.append(RelationalExplorerBadge("Encrypted")) }
            if row.optional("type") == "TA" { badges.append(RelationalExplorerBadge("CLR", style: .info)) }
            return SQLServerExplorerNodes.item(.trigger, [name], under: node, title: name, detail: detail, symbol: isDisabled ? "bolt.slash" : "bolt",
                                               badges: badges, isDimmed: isDisabled, database: object.database, object: object, target: .trigger(object, name),
                                               values: Self.childValues(name, folder: node, ["object_id": id]))
        }
    }

    /// An object’s indexes: “Clustered”, “Unique, Non-Clustered”, “Non-Clustered Columnstore”…; dimmed when disabled,
    /// badged when filtered.
    func indexes(under node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        var parameters = [SQLServerCatalogText.objectName(object)]
        let conditions = Self.conditions(filter, name: "i.name", parameters: &parameters)
        let sql = """
            SELECT i.index_id, i.name, i.type, i.is_unique, i.is_primary_key, i.is_unique_constraint, i.is_disabled, i.has_filter, xi.xml_index_type
            FROM sys.indexes AS i
            LEFT JOIN sys.xml_indexes AS xi ON xi.object_id = i.object_id AND xi.index_id = i.index_id
            WHERE i.object_id = OBJECT_ID(@name) AND i.index_id > 0 AND i.is_hypothetical = 0\(conditions.map { " AND " + $0 }.joined())
            ORDER BY i.name
            """
        return try await rows("the indexes", sql, parameters, in: object.database, context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let isDisabled = row.bool("is_disabled")
            var badges: [RelationalExplorerBadge] = []
            if isDisabled { badges.append(RelationalExplorerBadge("Disabled")) }
            if row.bool("has_filter") { badges.append(RelationalExplorerBadge("Filtered", style: .info)) }
            return SQLServerExplorerNodes.item(.index, [name], under: node, title: name,
                                               detail: SQLServerExplorerNodes.indexDetail(type: row.int("type") ?? 2, isUnique: row.bool("is_unique"),
                                                                                         xmlType: row.int("xml_index_type")),
                                               badges: badges, isDimmed: isDisabled, database: object.database, object: object, target: .index(object, name),
                                               values: Self.childValues(name, folder: node, ["index_id": row.optional("index_id") ?? ""]))
        }
    }

    /// An object’s statistics with their columns, badged as an index’s own, made by the server, or filtered.
    func statistics(under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let sql = """
            SELECT st.stats_id, st.name, st.auto_created, st.user_created, st.has_filter,
                   CAST(CASE WHEN EXISTS (SELECT 1 FROM sys.indexes AS i WHERE i.object_id = st.object_id AND i.index_id = st.stats_id AND i.name = st.name)
                             THEN 1 ELSE 0 END AS bit) AS is_index
            FROM sys.stats AS st
            WHERE st.object_id = OBJECT_ID(@name)
            ORDER BY st.name;
            SELECT sc.stats_id, c.name AS column_name
            FROM sys.stats_columns AS sc
            JOIN sys.all_columns AS c ON c.object_id = sc.object_id AND c.column_id = sc.column_id
            WHERE sc.object_id = OBJECT_ID(@name)
            ORDER BY sc.stats_id, sc.stats_column_id;
            """
        let sets = try await results("the statistics", sql, [SQLServerCatalogText.objectName(object)], in: object.database, count: 2, context)
        var columns: [String: [String]] = [:]
        for row in sets[1] { if let column = row.optional("column_name") { columns[row.optional("stats_id") ?? "", default: []].append(column) } }
        let owner = Self.owner(of: node, object: object)
        return sets[0].compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let id = row.optional("stats_id") ?? ""
            var badges: [RelationalExplorerBadge] = []
            if row.bool("is_index") {
                badges.append(RelationalExplorerBadge("Index"))
            } else if row.bool("auto_created") {
                badges.append(RelationalExplorerBadge("Automatic"))
            }
            if row.bool("has_filter") { badges.append(RelationalExplorerBadge("Filtered", style: .info)) }
            return SQLServerExplorerNodes.item(.statistic, [name], under: node, title: name, detail: (columns[id] ?? []).joined(separator: ", "), badges: badges,
                                               database: object.database, object: object,
                                               target: .other(kind: SQLServerExplorerKind.statistic.rawValue, database: object.database, schema: owner.schema,
                                                              name: name, parent: owner),
                                               values: Self.childValues(name, folder: node, ["stats_id": id]))
        }
    }
}
