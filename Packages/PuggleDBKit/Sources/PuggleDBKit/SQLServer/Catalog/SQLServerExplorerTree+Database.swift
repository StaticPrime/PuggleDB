import Foundation

extension SQLServerExplorerTree {
    /// A database-level node’s children by its kind.
    func databaseChildren(of node: RelationalExplorerNode, kind: SQLServerExplorerKind, filter: SQLServerExplorerFilter?, context: SQLServerExplorerContext)
        async throws -> [RelationalExplorerNode] {
        switch kind {
        case .database: return try await databaseFolders(node, context)
        case .schema: return schemaFolders(node, context)
        case .builtInSchemas: return try await schemaGroups(under: node, builtIn: true, context)
        case .databaseDiagrams: return try await diagrams(under: node, context)
        case .tables: return try await tables(under: node, bucket: .main, filter: filter, context)
        case .systemTables: return try await tables(under: node, bucket: .system, filter: filter, context)
        case .fileTables: return try await tables(under: node, bucket: .fileTable, filter: filter, context)
        case .externalTables: return try await tables(under: node, bucket: .external, filter: filter, context)
        case .graphTables: return try await tables(under: node, bucket: .graph, filter: filter, context)
        case .droppedLedgerTables: return try await tables(under: node, bucket: .dropped, filter: filter, context)
        case .table, .externalTable, .view, .userDefinedTableType: return objectFolders(node)
        case .columns: return try await columns(under: node, filter: filter, context)
        case .keys: return try await keys(under: node, context)
        case .constraints: return try await constraints(under: node, context)
        case .triggers: return try await triggers(under: node, context)
        case .indexes: return try await indexes(under: node, filter: filter, context)
        case .statistics: return try await statistics(under: node, context)
        case .views: return try await views(under: node, bucket: .main, filter: filter, context)
        case .systemViews: return try await views(under: node, bucket: .system, filter: filter, context)
        case .droppedLedgerViews: return try await views(under: node, bucket: .dropped, filter: filter, context)
        case .externalResources: return externalResources(node, context)
        case .synonyms: return try await objects(under: node, types: ["SN"], item: .synonym, what: "the synonyms", filter: filter, context)
        case .sequences: return try await objects(under: node, types: ["SO"], item: .sequence, what: "the sequences", filter: filter, context)
        case .programmability: return try await programmability(node, context)
        case .storedProcedures: return try await routines(under: node, bucket: .procedures, filter: filter, context)
        case .systemStoredProcedures: return try await routines(under: node, bucket: .systemProcedures, filter: filter, context)
        case .functions: return functionFolders(node, context)
        case .tableValuedFunctions: return try await routines(under: node, bucket: .tableFunctions, filter: filter, context)
        case .scalarValuedFunctions: return try await routines(under: node, bucket: .scalarFunctions, filter: filter, context)
        case .aggregateFunctions: return try await routines(under: node, bucket: .aggregates, filter: filter, context)
        case .systemFunctions: return try await routines(under: node, bucket: .systemFunctions, filter: filter, context)
        case .storedProcedure, .function: return [SQLServerExplorerNodes.folder(.parameters, under: node)]
        case .parameters: return try await parameters(under: node, context)
        case .types: return typeFolders(node, context)
        case .systemDataTypes: return systemTypeCategories(node)
        case .systemDataTypeCategory: return try await systemTypes(under: node, context)
        case .userDefinedDataTypes: return try await aliasTypes(under: node, filter: filter, context)
        case .userDefinedTableTypes: return try await tableTypes(under: node, filter: filter, context)
        case .queryStore: return queryStoreReports(node)
        case .serviceBroker: return [.messageTypes, .contracts, .eventNotifications, .queues, .services, .routes, .remoteServiceBindings, .brokerPriorities]
            .map { SQLServerExplorerNodes.folder($0, under: node) }
        case .storage: return [.fullTextCatalogs, .partitionSchemes, .partitionFunctions, .fullTextStoplists, .searchPropertyLists]
            .map { SQLServerExplorerNodes.folder($0, under: node) }
        case .databaseSecurity: return databaseSecurity(node, context)
        case .users: return try await users(under: node, filter: filter, context)
        case .roles: return [SQLServerExplorerNodes.folder(.databaseRoles, under: node), SQLServerExplorerNodes.folder(.applicationRoles, under: node)]
        case .schemas: return try await securitySchemas(under: node, filter: filter, context)
        case .alwaysEncryptedKeys: return [SQLServerExplorerNodes.folder(.columnMasterKeys, under: node), SQLServerExplorerNodes.folder(.columnEncryptionKeys, under: node)]
        default: return []
        }
    }

    /// The System subfolder a list folder starts with, when system objects show.
    static func systemSubfolder(_ kind: SQLServerExplorerKind) -> SQLServerExplorerKind? {
        switch kind {
        case .endpoints: .systemEndpoints
        case .messageTypes: .systemMessageTypes
        case .contracts: .systemContracts
        case .queues: .systemQueues
        case .services: .systemServices
        default: nil
        }
    }

    /// The condition and parameter that limit a query to the schema a grouped subtree is under; none outside one.
    static func schemaGroup(_ node: RelationalExplorerNode, column: String, parameters: inout [RelationalParameter]) -> [String] {
        guard let group = node.values["schema_group"] else { return [] }
        parameters.append(SQLServerCatalogText.name("@schema_group", group))
        return ["\(column) = @schema_group"]
    }

    // MARK: Databases and schemas

    /// A database’s folders: Database Diagrams when it has the diagrams table, then Tables, Views, External Resources,
    /// Synonyms, Programmability, Query Store (badged with its state), Service Broker (not on Azure SQL Database),
    /// Extended Events (only on Azure SQL Database), Storage and Security. Grouped by schema, the schema-scoped folders
    /// move into one node per schema.
    func databaseFolders(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        let sql = """
            SELECT CAST(CASE WHEN OBJECT_ID(N'dbo.sysdiagrams', N'U') IS NULL THEN 0 ELSE 1 END AS bit) AS has_diagrams;
            IF HAS_PERMS_BY_NAME(NULL, N'DATABASE', N'VIEW DATABASE STATE') = 1
                SELECT q.actual_state_desc, q.readonly_reason FROM sys.database_query_store_options AS q;
            ELSE
                SELECT CAST(NULL AS nvarchar(60)) AS actual_state_desc, CAST(NULL AS int) AS readonly_reason WHERE 1 = 0;
            """
        let sets = try await results("the database’s folders", sql, in: database(of: node, context), count: 2, context)
        var folders: [RelationalExplorerNode] = []
        if sets[0].first?.bool("has_diagrams") == true { folders.append(SQLServerExplorerNodes.folder(.databaseDiagrams, under: node)) }
        if context.options.groupsBySchema {
            folders += try await schemaGroups(under: node, builtIn: false, context)
            if context.showsSystem { folders.append(SQLServerExplorerNodes.folder(.builtInSchemas, under: node)) }
            folders.append(SQLServerExplorerNodes.folder(.externalResources, under: node))
            folders.append(SQLServerExplorerNodes.folder(.programmability, under: node))
        } else {
            folders += [SQLServerExplorerKind.tables, .views, .externalResources, .synonyms, .programmability].map { SQLServerExplorerNodes.folder($0, under: node) }
        }
        var badges: [RelationalExplorerBadge] = []
        switch sets[1].first?.optional("actual_state_desc") {
        case "OFF": badges.append(RelationalExplorerBadge("Off"))
        case "READ_ONLY": badges.append(RelationalExplorerBadge("Read-only", style: .warning))
        case "ERROR": badges.append(RelationalExplorerBadge("Error", style: .critical))
        default: break
        }
        folders.append(SQLServerExplorerNodes.folder(.queryStore, under: node, badges: badges))
        if !context.isAzureSQLDatabase { folders.append(SQLServerExplorerNodes.folder(.serviceBroker, under: node)) }
        if context.isAzureSQLDatabase, context.features.databaseEventSessions { folders.append(SQLServerExplorerNodes.folder(.extendedEvents, under: node)) }
        folders.append(SQLServerExplorerNodes.folder(.storage, under: node))
        folders.append(SQLServerExplorerNodes.folder(.databaseSecurity, under: node))
        return folders
    }

    /// The schemas that hold objects when objects are grouped by schema: the user’s, or with `builtIn` the system’s and
    /// the fixed roles’.
    func schemaGroups(under node: RelationalExplorerNode, builtIn: Bool, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        let sql = "SELECT s.schema_id, s.name, USER_NAME(s.principal_id) AS owner FROM sys.schemas AS s ORDER BY s.name"
        let database = database(of: node, context)
        return try await rows("the schemas", sql, in: database, context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            guard SQLServerCatalogReader.isSystemSchema(name, id: row.int("schema_id")) == builtIn else { return nil }
            return SQLServerExplorerNodes.item(.schema, [name], under: node, title: name, detail: row.optional("owner"), isExpandable: true,
                                               target: .schema(database: database, name: name),
                                               values: ["name": name, "schema_group": name, "owner": row.optional("owner") ?? ""])
        }
    }

    /// A grouped schema’s folders: Tables, Views, Synonyms and Programmability.
    func schemaFolders(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> [RelationalExplorerNode] {
        guard node.values["schema_group"] != nil else { return [] }
        return [SQLServerExplorerKind.tables, .views, .synonyms, .programmability].map { SQLServerExplorerNodes.folder($0, under: node) }
    }

    func diagrams(under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        let database = database(of: node, context)
        let rows = try await rows("the database diagrams", SQLServerSavedDiagram.listSQL, in: database, context)
        return rows.compactMap { row in
            guard let name = row.optional("name") else { return nil }
            return SQLServerExplorerNodes.item(.databaseDiagram, [name], under: node, title: name, detail: row.optional("owner"),
                                               values: ["name": name, "id": row.optional("diagram_id") ?? ""])
        }
    }

    // MARK: Tables and views

    /// Which of the Tables folders a list is for.
    enum TableBucket {
        case main, system, fileTable, external, graph, dropped
    }

    /// A table list’s condition: the main list leaves out system tables, history tables (shown under their tables),
    /// FileTables, external, graph and dropped ledger tables, which have folders of their own.
    static func condition(_ bucket: TableBucket, features: SQLServerCatalogFeatures) -> String {
        let system = "(o.is_ms_shipped = 1 OR \(SQLServerCatalogSQL.isToolsObject()) = 1)"
        let notSystem = "o.is_ms_shipped = 0 AND \(SQLServerCatalogSQL.isToolsObject()) = 0"
        switch bucket {
        case .system:
            return system
        case .fileTable:
            return notSystem + " AND t.is_filetable = 1"
        case .external:
            return notSystem + " AND (o.type = 'ET' OR t.is_external = 1)"
        case .graph:
            return notSystem + " AND (t.is_node = 1 OR t.is_edge = 1)"
        case .dropped:
            return features.ledger ? notSystem + " AND t.is_dropped_ledger_table = 1" : "1 = 0"
        case .main:
            var condition = notSystem + " AND o.type = 'U' AND ISNULL(t.temporal_type, 0) <> 1 AND ISNULL(t.is_external, 0) = 0"
                + " AND ISNULL(t.is_filetable, 0) = 0 AND ISNULL(t.is_node, 0) = 0 AND ISNULL(t.is_edge, 0) = 0"
            if features.ledger { condition += " AND ISNULL(t.ledger_type, 0) <> 1 AND ISNULL(t.is_dropped_ledger_table, 0) = 0" }
            return condition
        }
    }

    /// A Tables folder’s children: for the main folder, its subfolders that have tables (each with a count), then the
    /// tables, disk-based before memory-optimized.
    func tables(under node: RelationalExplorerNode, bucket: TableBucket, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws
        -> [RelationalExplorerNode] {
        let features = context.features
        var parameters: [RelationalParameter] = []
        var conditions = [Self.condition(bucket, features: features)]
        conditions += Self.schemaGroup(node, column: "s.name", parameters: &parameters)
        let groupConditions = conditions.dropFirst()
        conditions += Self.conditions(filter, name: "o.name", schema: "s.name", owner: "USER_NAME(COALESCE(o.principal_id, s.principal_id))", created: "o.create_date",
                                      memoryOptimized: "t.is_memory_optimized", parameters: &parameters)
        var options = SQLServerCatalogSQL.ObjectOptions(includesSystem: false, types: ["U", "ET"], filter: conditions.joined(separator: " AND "), comments: false)
        options.order = bucket == .main ? "ISNULL(t.is_memory_optimized, 0), s.name, o.name" : "s.name, o.name"
        var sql = SQLServerCatalogSQL.objects(options, features: features)
        let counting = bucket == .main
        if counting {
            let subfolders: [(String, TableBucket)] = [("system_count", .system), ("filetable_count", .fileTable), ("external_count", .external),
                                                       ("graph_count", .graph), ("dropped_count", .dropped)]
            // The conditions hold subqueries, which an aggregate can’t take: each table’s flags are worked out first.
            let flags = subfolders.map { "CASE WHEN \(Self.condition($0.1, features: features)) THEN 1 ELSE 0 END AS \($0.0)" }.joined(separator: ",\n       ")
            let sums = subfolders.map { "SUM(x.\($0.0)) AS \($0.0)" }.joined(separator: ", ")
            sql = """
                SELECT \(sums)
                FROM (SELECT \(flags)
                      FROM sys.objects AS o
                      JOIN sys.schemas AS s ON s.schema_id = o.schema_id
                      LEFT JOIN sys.tables AS t ON t.object_id = o.object_id
                      WHERE o.type IN ('U', 'ET')\(groupConditions.isEmpty ? "" : " AND " + groupConditions.joined(separator: " AND "))) AS x;
                \(sql);
                """
        }
        let database = database(of: node, context)
        let sets = try await results("the tables", sql, parameters, in: database, count: counting ? 2 : 1, context)
        var nodes: [RelationalExplorerNode] = []
        if counting, let counts = sets.first?.first {
            let folders: [(SQLServerExplorerKind, String)] = [(.systemTables, "system_count"), (.fileTables, "filetable_count"),
                                                              (.externalTables, "external_count"), (.graphTables, "graph_count"),
                                                              (.droppedLedgerTables, "dropped_count")]
            for (kind, column) in folders {
                guard let count = counts.int(column), count > 0, kind != .systemTables || context.showsSystem else { continue }
                nodes.append(SQLServerExplorerNodes.folder(kind, under: node, detail: count.formatted()))
            }
        }
        return try nodes + (sets.last ?? []).map { try objectNode($0, under: node, database: database) }
    }

    /// Which of the Views folders a list is for.
    enum ViewBucket {
        case main, system, dropped
    }

    /// A Views folder’s children: System Views and Dropped Ledger Views first (when there are any to show), then the
    /// views.
    func views(under node: RelationalExplorerNode, bucket: ViewBucket, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws
        -> [RelationalExplorerNode] {
        let features = context.features
        let tools = SQLServerCatalogSQL.isToolsObject()
        var parameters: [RelationalParameter] = []
        var conditions: [String] = switch bucket {
        case .system: ["(o.is_ms_shipped = 1 OR \(tools) = 1)"]
        case .dropped: features.ledger ? ["o.is_ms_shipped = 0", "v.is_dropped_ledger_view = 1"] : ["1 = 0"]
        case .main: ["o.is_ms_shipped = 0", "\(tools) = 0"] + (features.ledger ? ["ISNULL(v.is_dropped_ledger_view, 0) = 0"] : [])
        }
        let groupConditions = Self.schemaGroup(node, column: "s.name", parameters: &parameters)
        conditions += groupConditions
        conditions += Self.conditions(filter, name: "o.name", schema: "s.name", owner: "USER_NAME(COALESCE(o.principal_id, s.principal_id))", created: "o.create_date",
                                      parameters: &parameters)
        let options = SQLServerCatalogSQL.ObjectOptions(includesSystem: bucket == .system, types: ["V"], filter: conditions.joined(separator: " AND "),
                                                        comments: false)
        var sql = SQLServerCatalogSQL.objects(options, features: features)
        let counting = bucket == .main && features.ledger
        if counting {
            sql = """
                SELECT COUNT(*) AS dropped_count FROM sys.views AS v JOIN sys.schemas AS s ON s.schema_id = v.schema_id
                WHERE v.is_dropped_ledger_view = 1\(groupConditions.isEmpty ? "" : " AND " + groupConditions.joined(separator: " AND "));
                \(sql);
                """
        }
        let database = database(of: node, context)
        let sets = try await results("the views", sql, parameters, in: database, count: counting ? 2 : 1, context)
        var nodes: [RelationalExplorerNode] = []
        if bucket == .main, context.showsSystem { nodes.append(SQLServerExplorerNodes.folder(.systemViews, under: node)) }
        if counting, let count = sets.first?.first?.int("dropped_count"), count > 0 {
            nodes.append(SQLServerExplorerNodes.folder(.droppedLedgerViews, under: node, detail: count.formatted()))
        }
        return try nodes + (sets.last ?? []).map { try objectNode($0, under: node, database: database) }
    }

    /// Synonyms or sequences, from the object list.
    func objects(under node: RelationalExplorerNode, types: [String], item: SQLServerExplorerKind, what: String, filter: SQLServerExplorerFilter?,
                 _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        var parameters: [RelationalParameter] = []
        var conditions = Self.schemaGroup(node, column: "s.name", parameters: &parameters)
        conditions += Self.conditions(filter, name: "o.name", schema: "s.name", owner: "USER_NAME(COALESCE(o.principal_id, s.principal_id))", created: "o.create_date",
                                      parameters: &parameters)
        let options = SQLServerCatalogSQL.ObjectOptions(includesSystem: false, types: types, filter: conditions.joined(separator: " AND "), rows: false, comments: false)
        let database = database(of: node, context)
        return try await rows(what, SQLServerCatalogSQL.objects(options, features: context.features), parameters, in: database, context).map {
            try objectNode($0, under: node, database: database)
        }
    }

    /// A table’s, view’s, synonym’s or sequence’s node from a row of the object list, badged by its traits. Tables show
    /// their row estimate.
    func objectNode(_ row: SQLServerCatalogRow, under parent: RelationalExplorerNode, database: String) throws -> RelationalExplorerNode {
        let object = try SQLServerCatalogReader.object(row, database: database)
        let type = row.optional("type") ?? "U"
        let ref = object.ref
        let kind: SQLServerExplorerKind = switch object.kind {
        case .view: .view
        case .synonym: .synonym
        case .sequence: .sequence
        case .externalTable: .externalTable
        default: .table
        }
        var values = ["object_id": object.objectID, "schema": ref.schema, "name": ref.name, "type": type, "parent_type": type,
                      "traits": String(object.traits.rawValue), "owner": object.owner]
        for column in ["create_date", "modify_date"] {
            if let value = row.optional(column) { values[column] = value }
        }
        if object.estimatedRows >= 0 { values["rows"] = String(object.estimatedRows) }
        if let historySchema = row.optional("history_schema"), let historyName = row.optional("history_name") {
            values["history_schema"] = historySchema
            values["history_name"] = historyName
        }
        let detail: String? = switch kind {
        case .synonym: row.optional("base_object_name")
        case .sequence: row.optional("sequence_type")
        case .table: SQLServerExplorerNodes.rows(object.estimatedRows)
        default: nil
        }
        let isDropped = row.bool("is_dropped_ledger_table") || row.bool("is_dropped_ledger_view")
        var badges = SQLServerExplorerNodes.badges(object.traits.subtracting(.system), ledgerKind: row.int("ledger_type"), isDropped: isDropped)
        if row.int("ledger_view_type") == 1 { badges.append(RelationalExplorerBadge("Ledger", style: .info)) }
        return SQLServerExplorerNodes.item(kind, [ref.schema, ref.name], under: parent, title: ref.displayName, detail: detail, badges: badges,
                                           isExpandable: kind == .table || kind == .view || kind == .externalTable, database: database, object: ref,
                                           target: .object(ref, object.kind), values: values)
    }

    /// A table’s, view’s or table type’s folders: Columns, Keys, Constraints, Triggers, Indexes and Statistics as the kind
    /// has them, then a temporal table’s history table.
    func objectFolders(_ node: RelationalExplorerNode) -> [RelationalExplorerNode] {
        let traits = Self.traits(of: node)
        let kinds: [SQLServerExplorerKind] = switch SQLServerExplorerKind(rawValue: node.kind) {
        case .view: [.columns, .triggers, .indexes, .statistics]
        case .externalTable: [.columns, .statistics]
        case .userDefinedTableType: [.columns, .keys, .constraints, .indexes]
        default: traits.contains(.historyTable) ? [.columns, .constraints, .indexes, .statistics] : [.columns, .keys, .constraints, .triggers, .indexes, .statistics]
        }
        var values: [String: String] = ["parent_type": node.values["parent_type"] ?? node.values["type"] ?? "U"]
        if let owner = node.values["owner_name"] { values["owner_name"] = owner }
        var nodes = kinds.map { SQLServerExplorerNodes.folder($0, under: node, values: values) }
        if let schema = node.values["history_schema"], let name = node.values["history_name"], let database = node.database {
            let ref = RelationalObjectRef(database: database, schema: schema, name: name)
            let historyTraits: RelationalObjectTraits = .historyTable
            nodes.append(SQLServerExplorerNodes.item(.table, [schema, name], under: node, title: ref.displayName, badges: SQLServerExplorerNodes.badges(historyTraits),
                                                     isExpandable: true, database: database, object: ref, target: .object(ref, .table),
                                                     values: ["schema": schema, "name": name, "type": "U", "parent_type": "U",
                                                              "traits": String(historyTraits.rawValue)]))
        }
        return nodes
    }

    // MARK: Programmability

    /// Programmability’s folders. Grouped by schema, a schema’s holds Stored Procedures, Functions, Types, Rules,
    /// Defaults and Sequences, and the database’s holds Database Triggers, Assemblies, Plan Guides and the system data
    /// types. Rules, defaults (both deprecated) and plan guides show only when there are some.
    func programmability(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        let grouped = context.options.groupsBySchema
        let inSchema = node.values["schema_group"] != nil
        var parameters: [RelationalParameter] = []
        let group = Self.schemaGroup(node, column: "SCHEMA_NAME(o.schema_id)", parameters: &parameters).map { " AND " + $0 }.joined()
        let sql = """
            SELECT (SELECT COUNT(*) FROM sys.objects AS o WHERE o.type = 'R' AND o.parent_object_id = 0\(group)) AS rules,
                   (SELECT COUNT(*) FROM sys.objects AS o WHERE o.type = 'D' AND o.parent_object_id = 0\(group)) AS defaults,
                   (SELECT COUNT(*) FROM sys.plan_guides) AS plan_guides
            """
        let counts = try await rows("the programmability folders", sql, parameters, in: database(of: node, context), context).first
        func folder(_ kind: SQLServerExplorerKind) -> RelationalExplorerNode { SQLServerExplorerNodes.folder(kind, under: node) }
        var folders: [RelationalExplorerNode] = []
        let schemaLevel = !grouped || inSchema
        let databaseLevel = !grouped || !inSchema
        if schemaLevel { folders += [folder(.storedProcedures), folder(.functions)] }
        if databaseLevel {
            folders.append(folder(.databaseTriggers))
            if !context.isAzureSQLDatabase { folders.append(folder(.assemblies)) }
        }
        if schemaLevel {
            folders.append(folder(.types))
            if (counts?.int("rules") ?? 0) > 0 { folders.append(folder(.rules)) }
            if (counts?.int("defaults") ?? 0) > 0 { folders.append(folder(.defaults)) }
        }
        if databaseLevel, (counts?.int("plan_guides") ?? 0) > 0 { folders.append(folder(.planGuides)) }
        if schemaLevel { folders.append(folder(.sequences)) }
        if grouped, !inSchema, context.showsSystem { folders.append(folder(.systemDataTypes)) }
        return folders
    }

    func functionFolders(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> [RelationalExplorerNode] {
        var kinds: [SQLServerExplorerKind] = [.tableValuedFunctions, .scalarValuedFunctions]
        if !context.isAzureSQLDatabase { kinds.append(.aggregateFunctions) }
        if context.showsSystem { kinds.append(.systemFunctions) }
        return kinds.map { SQLServerExplorerNodes.folder($0, under: node) }
    }

    /// Which routines a folder lists.
    enum RoutineBucket {
        case procedures, systemProcedures, tableFunctions, scalarFunctions, aggregates, systemFunctions

        var types: String {
            switch self {
            case .procedures: "'P', 'PC', 'RF'"
            case .systemProcedures: "'P', 'PC', 'RF', 'X'"
            case .tableFunctions: "'IF', 'TF', 'FT'"
            case .scalarFunctions: "'FN', 'FS'"
            case .aggregates: "'AF'"
            case .systemFunctions: "'FN', 'IF', 'TF', 'FS', 'FT', 'AF'"
            }
        }

        var isSystem: Bool { self == .systemProcedures || self == .systemFunctions }
    }

    /// A folder of procedures or functions, badged encrypted, natively compiled, CLR or run at startup. A Stored
    /// Procedures folder starts with System Stored Procedures when system objects show.
    func routines(under node: RelationalExplorerNode, bucket: RoutineBucket, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws
        -> [RelationalExplorerNode] {
        let tools = SQLServerCatalogSQL.isToolsObject()
        var parameters: [RelationalParameter] = []
        var conditions = ["o.type IN (\(bucket.types))", bucket.isSystem ? "(o.is_ms_shipped = 1 OR \(tools) = 1)" : "o.is_ms_shipped = 0 AND \(tools) = 0"]
        conditions += Self.schemaGroup(node, column: "s.name", parameters: &parameters)
        conditions += Self.conditions(filter, name: "o.name", schema: "s.name", owner: "USER_NAME(COALESCE(o.principal_id, s.principal_id))", created: "o.create_date",
                                      nativelyCompiled: "m.uses_native_compilation", parameters: &parameters)
        let sql = """
            SELECT o.object_id, s.name AS schema_name, o.name, RTRIM(o.type) AS type, o.create_date, o.modify_date,
                   USER_NAME(COALESCE(o.principal_id, s.principal_id)) AS owner,
                   CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted, m.uses_native_compilation,
                   CAST(ISNULL(OBJECTPROPERTY(o.object_id, 'ExecIsStartup'), 0) AS bit) AS is_startup
            FROM \(bucket.isSystem ? "sys.all_objects" : "sys.objects") AS o
            JOIN sys.schemas AS s ON s.schema_id = o.schema_id
            LEFT JOIN sys.all_sql_modules AS m ON m.object_id = o.object_id
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY s.name, o.name
            """
        let database = database(of: node, context)
        var nodes: [RelationalExplorerNode] = []
        if bucket == .procedures, context.showsSystem { nodes.append(SQLServerExplorerNodes.folder(.systemStoredProcedures, under: node)) }
        let what = bucket == .procedures || bucket == .systemProcedures ? "the stored procedures" : "the functions"
        return nodes + (try await rows(what, sql, parameters, in: database, context)).compactMap { routineNode($0, under: node, database: database) }
    }

    /// A procedure’s or function’s node from a row with its schema, name, type and flags, badged encrypted, natively
    /// compiled, CLR or run at startup.
    func routineNode(_ row: SQLServerCatalogRow, under node: RelationalExplorerNode, database: String) -> RelationalExplorerNode? {
        guard let schema = row.optional("schema_name"), let name = row.optional("name") else { return nil }
        let type = row.optional("type") ?? "P"
        let ref = RelationalObjectRef(database: database, schema: schema, name: name)
        let isProcedure = ["P", "PC", "RF", "X"].contains(type)
        let kind: RelationalRoutine.Kind = isProcedure ? .procedure : ["IF", "TF", "FT"].contains(type) ? .tableFunction : type == "AF" ? .aggregate : .function
        let isCLR = ["PC", "FS", "FT", "AF"].contains(type)
        var badges: [RelationalExplorerBadge] = []
        if row.bool("is_encrypted") { badges.append(RelationalExplorerBadge("Encrypted")) }
        if row.bool("uses_native_compilation") { badges.append(RelationalExplorerBadge("Natively compiled", style: .info)) }
        if isCLR { badges.append(RelationalExplorerBadge("CLR", style: .info)) }
        if row.bool("is_startup") { badges.append(RelationalExplorerBadge("Startup", style: .info)) }
        let routine = RelationalRoutine(database: database, schema: schema, name: name, routineID: row.optional("object_id") ?? "", kind: kind,
                                        language: isCLR ? "CLR" : type == "X" ? "Extended" : "SQL")
        var values = ["object_id": row.optional("object_id") ?? "", "schema": schema, "name": name, "type": type, "parent_type": type,
                      "owner": row.optional("owner") ?? ""]
        if let created = row.optional("create_date") { values["create_date"] = created }
        if let modified = row.optional("modify_date") { values["modify_date"] = modified }
        return SQLServerExplorerNodes.item(isProcedure ? .storedProcedure : .function, [schema, name], under: node, title: ref.displayName, badges: badges,
                                           isExpandable: true, database: database, object: ref, target: .routine(routine), values: values)
    }

    /// A procedure’s or function’s parameters, “@name” with “type, Input, No default”, ending with what it returns.
    func parameters(under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let ref = node.object else { return [] }
        let reader = SQLServerCatalogReader(server: context.server)
        let parameters: [SQLServerParameterInfo]
        do {
            parameters = try await reader.parameters(of: ref, session: context.session)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw SQLServerCatalogErrors.listing("the parameters", error)
        }
        let type = node.values["parent_type"] ?? "P"
        var nodes: [RelationalExplorerNode] = parameters.filter { $0.position > 0 }.map { parameter in
            let direction = switch parameter.direction {
            case .input: "Input"
            case .inputOutput: "Input/Output"
            case .readOnly: "Input/ReadOnly"
            }
            let defaultText = parameter.defaultValue.map { "Default " + $0 } ?? (parameter.hasDefault ? "Default" : "No default")
            return SQLServerExplorerNodes.item(.parameter, [parameter.name], under: node, title: parameter.name,
                                               detail: [parameter.typeName, direction, defaultText].joined(separator: ", "),
                                               symbol: parameter.direction == .inputOutput ? "arrow.left.arrow.right.circle" : nil, object: ref,
                                               target: .other(kind: SQLServerExplorerKind.parameter.rawValue, database: ref.database, schema: ref.schema,
                                                              name: parameter.name, parent: ref),
                                               values: ["name": parameter.name, "position": String(parameter.position), "parent_type": type])
        }
        let returns: String? = switch type {
        case "P", "PC", "RF", "X": "integer"
        case "IF", "TF", "FT": "Table"
        default: parameters.first { $0.position == 0 }?.typeName
        }
        if let returns {
            nodes.append(SQLServerExplorerNodes.item(.returnValue, ["returns"], under: node, title: "Returns", detail: returns, object: ref,
                                                     values: ["parent_type": type]))
        }
        return nodes
    }

    // MARK: Types

    func typeFolders(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> [RelationalExplorerNode] {
        var kinds: [SQLServerExplorerKind] = []
        if context.showsSystem, !context.options.groupsBySchema { kinds.append(.systemDataTypes) }
        kinds += [.userDefinedDataTypes, .userDefinedTableTypes]
        if !context.isAzureSQLDatabase { kinds.append(.userDefinedTypes) }
        kinds.append(.xmlSchemaCollections)
        return kinds.map { SQLServerExplorerNodes.folder($0, under: node) }
    }

    /// The system data types’ categories, by name; `values["category"]` names each.
    static let systemTypeCategories: [(key: String, title: String, types: [String])] = [
        ("exactNumerics", "Exact Numerics", ["bigint", "bit", "decimal", "int", "money", "numeric", "smallint", "smallmoney", "tinyint"]),
        ("approximateNumerics", "Approximate Numerics", ["float", "real"]),
        ("dateAndTime", "Date and Time", ["date", "datetime", "datetime2", "datetimeoffset", "smalldatetime", "time"]),
        ("characterStrings", "Character Strings", ["char", "text", "varchar"]),
        ("unicodeCharacterStrings", "Unicode Character Strings", ["nchar", "ntext", "nvarchar"]),
        ("binaryStrings", "Binary Strings", ["binary", "image", "varbinary"]),
        ("clrDataTypes", "CLR Data Types", ["hierarchyid"]),
        ("spatialDataTypes", "Spatial Data Types", ["geography", "geometry"]),
        ("otherDataTypes", "Other Data Types", []),
    ]

    func systemTypeCategories(_ node: RelationalExplorerNode) -> [RelationalExplorerNode] {
        Self.systemTypeCategories.map { category in
            SQLServerExplorerNodes.item(.systemDataTypeCategory, [category.key], under: node, title: category.title, symbol: "folder", isExpandable: true,
                                        values: ["category": category.key])
        }
    }

    /// The system data types in a category; types no category names (sql_variant, uniqueidentifier, xml, json, vector,
    /// sysname, timestamp…) are Other Data Types.
    func systemTypes(under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let key = node.values["category"] else { return [] }
        let named = Set(Self.systemTypeCategories.flatMap(\.types))
        let wanted = Self.systemTypeCategories.first { $0.key == key }.map { Set($0.types) }
        let sql = "SELECT t.name, t.max_length FROM sys.types AS t WHERE t.is_user_defined = 0 ORDER BY t.name"
        return try await rows("the system data types", sql, in: database(of: node, context), context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let belongs = key == "otherDataTypes" ? !named.contains(name) : wanted?.contains(name) == true
            guard belongs else { return nil }
            return SQLServerExplorerNodes.item(.systemDataType, [name], under: node, title: name, values: ["name": name])
        }
    }

    /// Alias types, with their base types: “nvarchar(20), not null”.
    func aliasTypes(under node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        var parameters: [RelationalParameter] = []
        var conditions = ["t.is_user_defined = 1", "t.is_table_type = 0", "t.is_assembly_type = 0"]
        conditions += Self.schemaGroup(node, column: "SCHEMA_NAME(t.schema_id)", parameters: &parameters)
        conditions += Self.conditions(filter, name: "t.name", schema: "SCHEMA_NAME(t.schema_id)", parameters: &parameters)
        let sql = """
            SELECT t.user_type_id AS id, SCHEMA_NAME(t.schema_id) AS schema_name, t.name, TYPE_NAME(t.system_type_id) AS system_type_name,
                   t.max_length, t.precision, t.scale, t.is_nullable
            FROM sys.types AS t
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY SCHEMA_NAME(t.schema_id), t.name
            """
        let database = database(of: node, context)
        return try await rows("the user-defined data types", sql, parameters, in: database, context).compactMap { row in
            guard let schema = row.optional("schema_name"), let name = row.optional("name") else { return nil }
            let base = SQLServerCatalogTypes.name(row.optional("system_type_name") ?? "", maxLength: row.int("max_length"), precision: row.int("precision"),
                                                  scale: row.int("scale"))
            return SQLServerExplorerNodes.item(.userDefinedDataType, [schema, name], under: node, title: schema + "." + name,
                                               detail: base + (row.bool("is_nullable") ? ", null" : ", not null"),
                                               target: .other(kind: SQLServerExplorerKind.userDefinedDataType.rawValue, database: database, schema: schema, name: name,
                                                              parent: nil),
                                               values: ["schema": schema, "name": name, "id": row.optional("id") ?? ""])
        }
    }

    /// Table types; each one’s folders read its hidden table.
    func tableTypes(under node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        var parameters: [RelationalParameter] = []
        var conditions = Self.schemaGroup(node, column: "SCHEMA_NAME(tt.schema_id)", parameters: &parameters)
        conditions += Self.conditions(filter, name: "tt.name", schema: "SCHEMA_NAME(tt.schema_id)", memoryOptimized: "tt.is_memory_optimized", parameters: &parameters)
        let sql = """
            SELECT tt.user_type_id AS id, SCHEMA_NAME(tt.schema_id) AS schema_name, tt.name, tt.is_memory_optimized,
                   OBJECT_SCHEMA_NAME(tt.type_table_object_id) AS table_schema, OBJECT_NAME(tt.type_table_object_id) AS table_name
            FROM sys.table_types AS tt\(conditions.isEmpty ? "" : "\nWHERE " + conditions.joined(separator: " AND "))
            ORDER BY SCHEMA_NAME(tt.schema_id), tt.name
            """
        let database = database(of: node, context)
        return try await rows("the user-defined table types", sql, parameters, in: database, context).compactMap { row in
            guard let schema = row.optional("schema_name"), let name = row.optional("name") else { return nil }
            let hidden = RelationalObjectRef(database: database, schema: row.optional("table_schema") ?? schema, name: row.optional("table_name") ?? name)
            let traits: RelationalObjectTraits = row.bool("is_memory_optimized") ? .memoryOptimized : []
            return SQLServerExplorerNodes.item(.userDefinedTableType, [schema, name], under: node, title: schema + "." + name,
                                               badges: SQLServerExplorerNodes.badges(traits), isExpandable: true, object: hidden,
                                               target: .other(kind: SQLServerExplorerKind.userDefinedTableType.rawValue, database: database, schema: schema, name: name,
                                                              parent: nil),
                                               values: ["schema": schema, "name": name, "id": row.optional("id") ?? "", "type": "TT", "parent_type": "TT",
                                                        "owner_name": name, "traits": String(traits.rawValue)])
        }
    }

    // MARK: Other folders

    /// External Resources’ folders: data sources everywhere; file formats, languages and libraries where the server
    /// has them (not Azure SQL Database), and external models from SQL Server 2025.
    func externalResources(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> [RelationalExplorerNode] {
        var kinds: [SQLServerExplorerKind] = [.externalDataSources]
        if !context.isAzureSQLDatabase {
            kinds.append(.externalFileFormats)
            if context.features.externalLanguages { kinds.append(.externalLanguages) }
            if context.features.externalLibraries { kinds.append(.externalLibraries) }
        }
        if context.features.externalModels { kinds.append(.externalModels) }
        return kinds.map { SQLServerExplorerNodes.folder($0, under: node) }
    }

    /// Query Store’s reports, opened rather than expanded; `values["report"]` names each.
    func queryStoreReports(_ node: RelationalExplorerNode) -> [RelationalExplorerNode] {
        let reports = [("regressedQueries", "Regressed Queries"), ("overallResourceConsumption", "Overall Resource Consumption"),
                       ("topResourceConsumingQueries", "Top Resource Consuming Queries"), ("queriesWithForcedPlans", "Queries With Forced Plans"),
                       ("queriesWithHighVariation", "Queries With High Variation"), ("queryWaitStatistics", "Query Wait Statistics"),
                       ("trackedQueries", "Tracked Queries")]
        return reports.map { key, title in
            SQLServerExplorerNodes.item(.queryStoreReport, [key], under: node, title: title, values: ["report": key])
        }
    }

    func databaseSecurity(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> [RelationalExplorerNode] {
        var kinds: [SQLServerExplorerKind] = [.users, .roles, .schemas, .asymmetricKeys, .certificates, .symmetricKeys, .alwaysEncryptedKeys]
        if !context.isAzureSQLDatabase { kinds.append(.databaseAuditSpecifications) }
        kinds += [.securityPolicies, .databaseScopedCredentials]
        return kinds.map { SQLServerExplorerNodes.folder($0, under: node) }
    }

    /// The database’s users, said by kind, dimmed when they may not connect. guest, INFORMATION_SCHEMA and sys are left
    /// out when system objects are hidden.
    func users(under node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        var parameters: [RelationalParameter] = []
        var conditions = ["u.type IN ('S', 'U', 'G', 'C', 'K', 'E', 'X')"]
        if !context.showsSystem { conditions.append("u.principal_id NOT IN (2, 3, 4)") }
        conditions += Self.conditions(filter, name: "u.name", created: "u.create_date", parameters: &parameters)
        let sql = """
            SELECT u.principal_id AS id, u.name, RTRIM(u.type) AS type, u.default_schema_name, u.authentication_type_desc, SUSER_SNAME(u.sid) AS login_name,
                   CAST(CASE WHEN u.principal_id = 1 OR EXISTS (SELECT 1 FROM sys.database_permissions AS dp WHERE dp.grantee_principal_id = u.principal_id
                                                                AND dp.class = 0 AND dp.type = 'CO' AND dp.state IN ('G', 'W')) THEN 1 ELSE 0 END AS bit) AS can_connect
            FROM sys.database_principals AS u
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY u.name
            """
        let database = database(of: node, context)
        return try await rows("the users", sql, parameters, in: database, context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let detail: String = switch row.optional("type") {
            case "U": "Windows user"
            case "G": "Windows group"
            case "E": "Microsoft Entra user"
            case "X": "Microsoft Entra group"
            case "C": "Mapped to a certificate"
            case "K": "Mapped to an asymmetric key"
            default:
                row.optional("authentication_type_desc") == "DATABASE" ? "Contained user" : row.optional("login_name") == nil ? "Without login" : "SQL user"
            }
            let canConnect = row.bool("can_connect")
            var values = ["name": name, "type": row.optional("type") ?? "", "id": row.optional("id") ?? ""]
            if let login = row.optional("login_name") { values["login"] = login }
            if let schema = row.optional("default_schema_name") { values["default_schema"] = schema }
            return SQLServerExplorerNodes.item(.user, [name], under: node, title: name, detail: detail,
                                               badges: canConnect ? [] : [RelationalExplorerBadge("No connect")], isDimmed: !canConnect,
                                               target: .other(kind: SQLServerExplorerKind.user.rawValue, database: database, schema: nil, name: name, parent: nil),
                                               values: values)
        }
    }

    /// The Security folder’s schemas, with their owners; the system’s are left out when system objects are hidden.
    func securitySchemas(under node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws
        -> [RelationalExplorerNode] {
        var parameters: [RelationalParameter] = []
        let conditions = Self.conditions(filter, name: "s.name", owner: "USER_NAME(s.principal_id)", parameters: &parameters)
        let sql = "SELECT s.schema_id, s.name, USER_NAME(s.principal_id) AS owner FROM sys.schemas AS s"
            + (conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")) + " ORDER BY s.name"
        let database = database(of: node, context)
        return try await rows("the schemas", sql, parameters, in: database, context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            if !context.showsSystem, SQLServerCatalogReader.isSystemSchema(name, id: row.int("schema_id")) { return nil }
            return SQLServerExplorerNodes.item(.schema, [name], under: node, title: name, detail: row.optional("owner"),
                                               target: .schema(database: database, name: name), values: ["name": name, "owner": row.optional("owner") ?? ""])
        }
    }
}
