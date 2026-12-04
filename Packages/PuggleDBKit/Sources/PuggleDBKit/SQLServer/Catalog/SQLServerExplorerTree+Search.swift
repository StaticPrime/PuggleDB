import Foundation

/// What changed in a database’s catalog leaves a mark here: compare a database’s stamp from before with one read now,
/// and refresh its nodes when they differ. Counts catch drops (which don’t move any `modify_date`); the latest change
/// catches creations, renames and changes.
public struct SQLServerCatalogStamp: Hashable, Sendable, Codable {
    /// The database it’s for.
    public var database: String
    /// Schema-scoped objects, and when the latest of them changed (the server’s text).
    public var objects: Int64
    public var lastModified: String?
    /// Schemas.
    public var schemas: Int64
    /// Users and roles, and when the latest of them changed.
    public var principals: Int64
    public var principalsModified: String?
    /// User-defined types.
    public var types: Int64

    public init(database: String, objects: Int64 = 0, lastModified: String? = nil, schemas: Int64 = 0, principals: Int64 = 0,
                principalsModified: String? = nil, types: Int64 = 0) {
        self.database = database
        self.objects = objects
        self.lastModified = lastModified
        self.schemas = schemas
        self.principals = principals
        self.principalsModified = principalsModified
        self.types = types
    }
}

/// The server-level counterpart of `SQLServerCatalogStamp`: databases (made, dropped, or changing state or access)
/// and logins.
public struct SQLServerServerStamp: Hashable, Sendable, Codable {
    /// Databases on the server.
    public var databases: Int64
    /// A checksum of every database’s name, state, user access, read-only and standby settings.
    public var databaseStates: Int64
    /// When the newest database was made.
    public var lastCreated: String?
    /// Logins and server roles, and when the latest of them changed; nil when the server wouldn’t say.
    public var logins: Int64?
    public var loginsModified: String?

    public init(databases: Int64 = 0, databaseStates: Int64 = 0, lastCreated: String? = nil, logins: Int64? = nil, loginsModified: String? = nil) {
        self.databases = databases
        self.databaseStates = databaseStates
        self.lastCreated = lastCreated
        self.logins = logins
        self.loginsModified = loginsModified
    }
}

extension SQLServerExplorerTree {
    // MARK: Searching

    /// Databases a search or stamp reads: online ones the login may enter (system databases only when system objects
    /// show, never snapshots or single-user ones), or only the tree’s one database.
    func searchableDatabases(_ context: SQLServerExplorerContext) async -> [(name: String, place: DatabasePlace)] {
        let only = context.options.showsAllDatabases ? nil : (context.options.database.isEmpty ? context.session.defaultDatabase : context.options.database)
        if let only { return [(only, .user)] }
        guard let sets = try? await results("the databases", Self.databasesSQL(context, conditions: []), in: context.master, count: 1, context) else {
            return [(context.session.defaultDatabase, .user)]
        }
        return sets[0].compactMap { row in
            guard let name = row.optional("name"), row.optional("source_database_id") == nil else { return nil }
            let state = row.int("state") ?? 0
            guard state == 0 || state == 5, row.int("has_access") != 0, row.int("user_access") != 1 else { return nil }
            let isSystem = row.bool("is_system")
            guard !isSystem || context.showsSystem, name.caseInsensitiveCompare("tempdb") != .orderedSame else { return nil }
            return (name, isSystem ? .system : .user)
        }
    }

    /// One database’s search: objects, columns of tables and views, schemas and users and roles whose names match
    /// `@pattern`, at most `@limit` of them, best matches first, each with the database’s name and collation (which
    /// compares the names in it, as the tree’s ids do). `prefix` is `[database].` for a batch run elsewhere (three-part
    /// names), empty in the database itself. With `systemObjects`, the system’s views, procedures and functions are
    /// searched too.
    static func searchSQL(database: String, prefix: String, systemObjects: Bool, features: SQLServerCatalogFeatures) -> String {
        let ledger = features.ledger
            ? "t.ledger_type, t.is_dropped_ledger_table, v.ledger_view_type, v.is_dropped_ledger_view"
            : "CAST(NULL AS tinyint) AS ledger_type, CAST(0 AS bit) AS is_dropped_ledger_table, CAST(NULL AS tinyint) AS ledger_view_type, CAST(0 AS bit) AS is_dropped_ledger_view"
        let views = features.ledger ? "LEFT JOIN \(prefix)sys.views AS v ON v.object_id = o.object_id" : ""
        let tools = """
            CAST(CASE WHEN EXISTS (SELECT 1 FROM \(prefix)sys.extended_properties AS tp WHERE tp.class = 1 AND tp.major_id = o.object_id AND tp.minor_id = 0 \
            AND tp.name = N'microsoft_database_tools_support') THEN 1 ELSE 0 END AS bit)
            """
        let rank = "CASE WHEN {name} = @text THEN 0 WHEN {name} LIKE @prefix ESCAPE N'\\' THEN 1 ELSE 2 END"
        let objectColumns = """
            o.object_id, s.name AS schema_name, o.name, RTRIM(o.type) AS type, o.is_ms_shipped, \(tools) AS is_tools_object,
                   t.is_memory_optimized, t.temporal_type, t.is_external, t.is_node, t.is_edge, t.is_filetable, \(ledger),
                   SCHEMA_NAME(hp.schema_id) AS history_parent_schema, hp.name AS history_parent_name,
                   CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted, m.uses_native_compilation
            """
        let objectJoins = """
            JOIN \(prefix)sys.schemas AS s ON s.schema_id = o.schema_id
            LEFT JOIN \(prefix)sys.tables AS t ON t.object_id = o.object_id
            LEFT JOIN \(prefix)sys.tables AS hp ON hp.history_table_id = o.object_id
            LEFT JOIN \(prefix)sys.all_sql_modules AS m ON m.object_id = o.object_id
            \(views)
            """
        let objectTypes = "'U', 'ET', 'V', 'P', 'PC', 'RF', 'FN', 'FS', 'IF', 'TF', 'FT', 'AF', 'SN', 'SO'"
        let system = systemObjects
            ? """
              UNION ALL
              SELECT N'object' AS hit, \(objectColumns), CAST(NULL AS sysname) AS column_name, CAST(NULL AS int) AS column_id,
                     \(rank.replacingOccurrences(of: "{name}", with: "o.name")) AS match_rank
              FROM \(prefix)sys.system_objects AS o
              \(objectJoins)
              WHERE o.name LIKE @pattern ESCAPE N'\\' AND o.type IN ('V', 'P', 'X', 'FN', 'IF', 'TF', 'FS', 'FT', 'AF')
              """
            : ""
        return """
            SELECT TOP (@limit) \(SQLServerCatalogText.literal(database)) AS database_name,
                   CONVERT(nvarchar(128), DATABASEPROPERTYEX(\(SQLServerCatalogText.literal(database)), 'Collation')) AS database_collation, hits.*
            FROM (
                SELECT N'object' AS hit, \(objectColumns), CAST(NULL AS sysname) AS column_name, CAST(NULL AS int) AS column_id,
                       \(rank.replacingOccurrences(of: "{name}", with: "o.name")) AS match_rank
                FROM \(prefix)sys.objects AS o
                \(objectJoins)
                WHERE o.name LIKE @pattern ESCAPE N'\\' AND o.type IN (\(objectTypes))
                UNION ALL
                SELECT N'column', \(objectColumns), c.name, c.column_id, \(rank.replacingOccurrences(of: "{name}", with: "c.name"))
                FROM \(prefix)sys.columns AS c
                JOIN \(prefix)sys.objects AS o ON o.object_id = c.object_id
                \(objectJoins)
                WHERE c.name LIKE @pattern ESCAPE N'\\' AND o.type IN ('U', 'ET', 'V') AND ISNULL(c.graph_type, 0) NOT IN (1, 3, 4, 6, 7)
                UNION ALL
                SELECT N'schema', sc.schema_id, sc.name, sc.name, CAST(NULL AS char(2)), CAST(0 AS bit), CAST(0 AS bit), CAST(NULL AS bit), CAST(NULL AS tinyint),
                       CAST(NULL AS bit), CAST(NULL AS bit), CAST(NULL AS bit), CAST(NULL AS bit), CAST(NULL AS tinyint), CAST(0 AS bit), CAST(NULL AS tinyint),
                       CAST(0 AS bit), CAST(NULL AS sysname), CAST(NULL AS sysname), CAST(0 AS bit), CAST(NULL AS bit), CAST(NULL AS sysname), CAST(NULL AS int),
                       \(rank.replacingOccurrences(of: "{name}", with: "sc.name"))
                FROM \(prefix)sys.schemas AS sc
                WHERE sc.name LIKE @pattern ESCAPE N'\\'
                UNION ALL
                SELECT N'principal', p.principal_id, CAST(NULL AS sysname), p.name, RTRIM(p.type), CAST(0 AS bit), CAST(0 AS bit), CAST(NULL AS bit),
                       CAST(NULL AS tinyint), CAST(NULL AS bit), CAST(NULL AS bit), CAST(NULL AS bit), CAST(NULL AS bit), CAST(NULL AS tinyint), CAST(0 AS bit),
                       CAST(NULL AS tinyint), CAST(0 AS bit), CAST(NULL AS sysname), CAST(NULL AS sysname), CAST(0 AS bit), CAST(NULL AS bit),
                       CAST(NULL AS sysname), CAST(NULL AS int), \(rank.replacingOccurrences(of: "{name}", with: "p.name"))
                FROM \(prefix)sys.database_principals AS p
                WHERE p.name LIKE @pattern ESCAPE N'\\' AND p.type IN ('S', 'U', 'G', 'C', 'K', 'E', 'X', 'R', 'A')
                \(system)
            ) AS hits
            ORDER BY hits.match_rank, hits.name
            """
    }

    /// Nodes whose names match `text` in every database the tree shows (and logins, at the server), at most `limit`,
    /// exact matches first, then those that start with it, then the rest. Each has the id the tree gives it, so it can
    /// be revealed (`ancestorIDs(of:)`). On SQL Server and Managed Instance one batch reads up to 16 databases through
    /// three-part names; when a database in it fails (dropped, taken offline or closed to the login meanwhile, which
    /// can end the batch there) each of those databases is read on its own, and one that fails is skipped. On Azure SQL
    /// Database each database is read on its own connection.
    func search(_ text: String, limit: Int, context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        let pattern = SQLServerCatalogText.searchPattern(trimmed)
        let parameters = [SQLServerCatalogText.text("@pattern", pattern), SQLServerCatalogText.text("@text", trimmed),
                          SQLServerCatalogText.text("@prefix", SQLServerCatalogText.likeEscaped(trimmed) + "%"), SQLServerCatalogText.int("@limit", limit)]
        let databases = await searchableDatabases(context)
        // By the names’ scalars: each row names its database as it was sent, and under a binary collation two databases
        // whose names differ only in how an accent is written are two.
        let places = Dictionary(databases.map { (ScalarName($0.name), $0.place) }, uniquingKeysWith: { first, _ in first })
        var sets: [[SQLServerCatalogRow]] = []
        if context.isAzureSQLDatabase || databases.count == 1 {
            for (name, _) in databases {
                let sql = Self.searchSQL(database: name, prefix: "", systemObjects: context.showsSystem && databases.count == 1, features: context.features)
                if let rows = try? await context.session.query(sql, parameters: parameters, in: name).catalogRows { sets.append(rows) }
            }
        } else {
            func searchSQL(_ database: (name: String, place: DatabasePlace)) -> String {
                Self.searchSQL(database: database.name, prefix: SQLServerCatalogText.quote(database.name) + ".",
                               systemObjects: context.showsSystem && database.name.caseInsensitiveCompare("master") == .orderedSame, features: context.features)
            }
            for chunk in stride(from: 0, to: databases.count, by: 16).map({ Array(databases[$0..<min($0 + 16, databases.count)]) }) {
                let found = try await tolerantResults(chunk.map(searchSQL).joined(separator: ";\n") + ";", parameters: parameters, in: context.master, context)
                // Each database gives one result set; with fewer, a failure cut the batch short, so each is read alone.
                guard found.count < chunk.count else {
                    sets += found
                    continue
                }
                for database in chunk {
                    if let rows = try? await context.session.query(searchSQL(database), parameters: parameters, in: context.master).catalogRows { sets.append(rows) }
                }
            }
        }
        var hits: [(rank: Int, order: Int, node: RelationalExplorerNode)] = []
        for row in sets.joined() {
            guard let database = row.optional("database_name"),
                  let node = searchNode(row, database: database, place: places[ScalarName(database)] ?? .user, context) else { continue }
            let order = ["object": 0, "column": 1, "schema": 2, "principal": 3][row.optional("hit") ?? ""] ?? 4
            hits.append((row.int("match_rank") ?? 2, order, node))
        }
        hits += await loginHits(parameters: parameters, context)
        // Reads that fail are skipped, and a stopped task’s end without an error: what was found isn’t all there is.
        try Task.checkCancellation()
        hits.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return (lhs.node.title.lowercased(), lhs.node.id) < (rhs.node.title.lowercased(), rhs.node.id)
        }
        return Array(hits.prefix(limit).map(\.node))
    }

    /// Logins whose names match, from master; none when the login can’t read them.
    func loginHits(parameters: [RelationalParameter], _ context: SQLServerExplorerContext) async -> [(rank: Int, order: Int, node: RelationalExplorerNode)] {
        let sql = """
            SELECT TOP (@limit) p.name, RTRIM(p.type) AS type, p.is_disabled,
                   CASE WHEN p.name = @text THEN 0 WHEN p.name LIKE @prefix ESCAPE N'\\' THEN 1 ELSE 2 END AS match_rank
            FROM sys.server_principals AS p
            WHERE p.name LIKE @pattern ESCAPE N'\\' AND p.type IN ('U', 'G', 'S', 'E', 'X')\(context.showsSystem ? "" : " AND p.name NOT LIKE N'##%##'")
            ORDER BY match_rank, p.name
            """
        guard let rows = try? await context.session.query(sql, parameters: parameters, in: context.master).catalogRows else { return [] }
        let folder = SQLServerExplorerNodes.folder(.logins, under: SQLServerExplorerNodes.folder(.serverSecurity, under: nil, values: context.rootValues))
        return rows.compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let isDisabled = row.bool("is_disabled")
            let node = SQLServerExplorerNodes.item(.login, [name], under: folder, title: name, detail: "Login",
                                                   badges: isDisabled ? [RelationalExplorerBadge("Disabled")] : [], isDimmed: isDisabled, database: nil,
                                                   target: .other(kind: SQLServerExplorerKind.login.rawValue, database: nil, schema: nil, name: name, parent: nil),
                                                   values: ["name": name, "type": row.optional("type") ?? ""])
            return (row.int("match_rank") ?? 2, 4, node)
        }
    }

    /// A batch’s result sets, keeping those that came back when other statements failed (a database that went offline
    /// or that the login can’t enter).
    func tolerantResults(_ sql: String, parameters: [RelationalParameter], in database: String, _ context: SQLServerExplorerContext) async throws
        -> [[SQLServerCatalogRow]] {
        var collector = RelationalResultCollector(clock: nil)
        do {
            for try await event in context.session.run(sql, parameters: parameters, in: database, options: RelationalExecuteOptions()) {
                collector.add(event)
            }
        } catch let error as CancellationError {
            throw error
        } catch {
            // What arrived before the connection failed is still worth showing.
        }
        // A stopped task’s run ends early without an error: what came isn’t all there is.
        try Task.checkCancellation()
        return collector.finish().filter(\.hasResultSet).map(\.catalogRows)
    }

    // MARK: Search results as nodes

    /// The node a search row stands for, with the id the tree gives it.
    func searchNode(_ row: SQLServerCatalogRow, database: String, place: DatabasePlace, _ context: SQLServerExplorerContext) -> RelationalExplorerNode? {
        let databaseNode = databaseAnchor(database, place: place, collation: row.optional("database_collation"), context)
        let security = SQLServerExplorerNodes.folder(.databaseSecurity, under: databaseNode)
        guard let name = row.optional("name") else { return nil }
        switch row.optional("hit") {
        case "schema":
            if !context.showsSystem, SQLServerCatalogReader.isSystemSchema(name, id: row.int("object_id")) { return nil }
            var node = SQLServerExplorerNodes.item(.schema, [name], under: SQLServerExplorerNodes.folder(.schemas, under: security), title: name,
                                                   target: .schema(database: database, name: name), values: ["name": name])
            node.detail = database
            return node
        case "principal":
            let type = row.optional("type") ?? "S"
            let kind: SQLServerExplorerKind = type == "R" ? .databaseRole : type == "A" ? .applicationRole : .user
            let folder: RelationalExplorerNode = switch kind {
            case .databaseRole: SQLServerExplorerNodes.folder(.databaseRoles, under: SQLServerExplorerNodes.folder(.roles, under: security))
            case .applicationRole: SQLServerExplorerNodes.folder(.applicationRoles, under: SQLServerExplorerNodes.folder(.roles, under: security))
            default: SQLServerExplorerNodes.folder(.users, under: security)
            }
            if kind == .user, !context.showsSystem, let id = row.int("object_id"), [2, 3, 4].contains(id) { return nil }
            return SQLServerExplorerNodes.item(kind, [name], under: folder, title: name, detail: database,
                                               target: .other(kind: kind.rawValue, database: database, schema: nil, name: name, parent: nil),
                                               values: ["name": name, "type": type])
        case "column":
            guard let table = objectSearchNode(row, database: database, under: databaseNode, context), let ref = table.object else { return nil }
            let columns = SQLServerExplorerNodes.folder(.columns, under: table, values: ["parent_type": row.optional("type") ?? "U"])
            guard let column = row.optional("column_name") else { return nil }
            return SQLServerExplorerNodes.item(.column, [column], under: columns, title: column, detail: database + " · " + ref.displayName, database: database,
                                               object: ref,
                                               target: .other(kind: SQLServerExplorerKind.column.rawValue, database: database, schema: ref.schema, name: column, parent: ref),
                                               values: Self.childValues(column, folder: columns, ["column_id": row.optional("column_id") ?? ""]))
        default:
            guard var node = objectSearchNode(row, database: database, under: databaseNode, context) else { return nil }
            node.detail = database
            return node
        }
    }

    /// The database’s node as the tree places it: under Databases, System Databases, or alone; with its `collation`
    /// (nil: the server’s), which the ids of the nodes in it follow.
    func databaseAnchor(_ database: String, place: DatabasePlace, collation: String?, _ context: SQLServerExplorerContext) -> RelationalExplorerNode {
        let databases = SQLServerExplorerNodes.folder(.databases, under: nil, values: context.rootValues)
        let parent = place == .system && context.options.showsAllDatabases ? SQLServerExplorerNodes.folder(.systemDatabases, under: databases) : databases
        var values = ["name": database]
        if let collation { values[SQLServerExplorerNodes.nameCollation] = collation }
        return SQLServerExplorerNodes.item(.database, [database], under: parent, title: database, isExpandable: true, database: database,
                                           target: .other(kind: SQLServerExplorerKind.database.rawValue, database: database, schema: nil, name: database, parent: nil),
                                           values: values)
    }

    /// The folder a schema-scoped object’s folder sits in: the database, or its schema’s node when objects are grouped
    /// by schema (built-in schemas under their folder).
    func schemaAnchor(_ schema: String, under database: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> RelationalExplorerNode {
        guard context.options.groupsBySchema else { return database }
        let parent = SQLServerCatalogReader.isSystemSchema(schema) ? SQLServerExplorerNodes.folder(.builtInSchemas, under: database) : database
        return SQLServerExplorerNodes.item(.schema, [schema], under: parent, title: schema, isExpandable: true,
                                           target: .schema(database: database.database ?? "", name: schema), values: ["name": schema, "schema_group": schema])
    }

    /// An object’s node from a search row, in the folder the tree puts it in.
    func objectSearchNode(_ row: SQLServerCatalogRow, database: String, under databaseNode: RelationalExplorerNode, _ context: SQLServerExplorerContext)
        -> RelationalExplorerNode? {
        guard let schema = row.optional("schema_name"), let type = row.optional("type") else { return nil }
        let isSystem = row.bool("is_ms_shipped") || row.bool("is_tools_object")
        if isSystem, !context.showsSystem { return nil }
        let anchor = schemaAnchor(schema, under: databaseNode, context)
        func folder(_ kinds: SQLServerExplorerKind...) -> RelationalExplorerNode {
            kinds.reduce(anchor) { SQLServerExplorerNodes.folder($1, under: $0) }
        }
        switch type {
        case "U", "ET":
            if let parentSchema = row.optional("history_parent_schema"), let parentName = row.optional("history_parent_name") {
                var values = row.values
                values["schema_name"] = parentSchema
                values["name"] = parentName
                values["temporal_type"] = "2"
                values["history_parent_schema"] = nil
                values["history_parent_name"] = nil
                guard let parent = try? objectNode(SQLServerCatalogRow(values), under: folder(.tables), database: database) else { return nil }
                return try? objectNode(row, under: parent, database: database)
            }
            let tables = folder(.tables)
            let parent: RelationalExplorerNode
            if isSystem {
                parent = SQLServerExplorerNodes.folder(.systemTables, under: tables)
            } else if row.bool("is_dropped_ledger_table") {
                parent = SQLServerExplorerNodes.folder(.droppedLedgerTables, under: tables)
            } else if type == "ET" || row.bool("is_external") {
                parent = SQLServerExplorerNodes.folder(.externalTables, under: tables)
            } else if row.bool("is_filetable") {
                parent = SQLServerExplorerNodes.folder(.fileTables, under: tables)
            } else if row.bool("is_node") || row.bool("is_edge") {
                parent = SQLServerExplorerNodes.folder(.graphTables, under: tables)
            } else {
                parent = tables
            }
            return try? objectNode(row, under: parent, database: database)
        case "V":
            let views = folder(.views)
            let parent = isSystem ? SQLServerExplorerNodes.folder(.systemViews, under: views)
                : row.bool("is_dropped_ledger_view") ? SQLServerExplorerNodes.folder(.droppedLedgerViews, under: views) : views
            return try? objectNode(row, under: parent, database: database)
        case "SN":
            return try? objectNode(row, under: folder(.synonyms), database: database)
        case "SO":
            return try? objectNode(row, under: folder(.programmability, .sequences), database: database)
        case "P", "PC", "RF", "X":
            let procedures = folder(.programmability, .storedProcedures)
            return routineNode(row, under: isSystem ? SQLServerExplorerNodes.folder(.systemStoredProcedures, under: procedures) : procedures, database: database)
        default:
            let functions = folder(.programmability, .functions)
            let kind: SQLServerExplorerKind = isSystem ? .systemFunctions
                : ["IF", "TF", "FT"].contains(type) ? .tableValuedFunctions : type == "AF" ? .aggregateFunctions : .scalarValuedFunctions
            return routineNode(row, under: SQLServerExplorerNodes.folder(kind, under: functions), database: database)
        }
    }

    // MARK: Stamps

    /// One database’s stamp query; `prefix` as in `searchSQL`.
    static func stampQuery(database: String, prefix: String) -> String {
        """
        SELECT \(SQLServerCatalogText.literal(database)) AS database_name, (SELECT COUNT_BIG(*) FROM \(prefix)sys.objects) AS objects,
               (SELECT MAX(o.modify_date) FROM \(prefix)sys.objects AS o) AS last_modified, (SELECT COUNT_BIG(*) FROM \(prefix)sys.schemas) AS schemas,
               (SELECT COUNT_BIG(*) FROM \(prefix)sys.database_principals) AS principals,
               (SELECT MAX(p.modify_date) FROM \(prefix)sys.database_principals AS p) AS principals_modified,
               (SELECT COUNT_BIG(*) FROM \(prefix)sys.types AS t WHERE t.is_user_defined = 1) AS types
        """
    }

    /// Each database’s catalog stamp, by name, read cheaply in one batch where the server allows it (each database on
    /// its own on Azure SQL Database). Names are told apart scalar by scalar, so of two databases whose names differ only
    /// in how an accent is written, which a binary collation keeps apart, each has a stamp of its own. A database that
    /// can’t be read now is left out.
    public func catalogStamps(of databases: [String], session: any RelationalSession) async throws -> [ScalarName: SQLServerCatalogStamp] {
        let databases = databases.uniqueByScalars()
        guard !databases.isEmpty else { return [:] }
        let context = await context(session)
        var sets: [[SQLServerCatalogRow]] = []
        if context.isAzureSQLDatabase {
            for name in databases {
                if let rows = try? await session.query(Self.stampQuery(database: name, prefix: ""), in: name).catalogRows { sets.append(rows) }
            }
        } else {
            let sql = databases.map { Self.stampQuery(database: $0, prefix: SQLServerCatalogText.quote($0) + ".") }.joined(separator: ";\n") + ";"
            sets = try await tolerantResults(sql, parameters: [], in: context.master, context)
        }
        var stamps: [ScalarName: SQLServerCatalogStamp] = [:]
        for row in sets.joined() {
            guard let name = row.optional("database_name") else { continue }
            let stamp = SQLServerCatalogStamp(database: name, objects: row.int64("objects") ?? 0, lastModified: row.optional("last_modified"),
                                              schemas: row.int64("schemas") ?? 0, principals: row.int64("principals") ?? 0,
                                              principalsModified: row.optional("principals_modified"), types: row.int64("types") ?? 0)
            stamps[ScalarName(name)] = stamp
        }
        return stamps
    }

    /// The server’s stamp: its databases and logins, from master.
    public func serverStamp(session: any RelationalSession) async throws -> SQLServerServerStamp {
        let context = await context(session)
        let sql = """
            SELECT COUNT_BIG(*) AS databases, MAX(d.create_date) AS last_created,
                   CAST(ISNULL(CHECKSUM_AGG(CHECKSUM(d.name, d.state, d.user_access, d.is_read_only, d.is_in_standby)), 0) AS bigint) AS database_states
            FROM sys.databases AS d;
            SELECT COUNT_BIG(*) AS logins, MAX(p.modify_date) AS logins_modified FROM sys.server_principals AS p;
            """
        let sets = try await tolerantResults(sql, parameters: [], in: context.master, context)
        guard let databases = sets.first?.first else { throw DatabaseError.invalidReply(InvalidReplyError(field: "databases")) }
        let logins = sets.count > 1 ? sets[1].first : nil
        return SQLServerServerStamp(databases: databases.int64("databases") ?? 0, databaseStates: databases.int64("database_states") ?? 0,
                                    lastCreated: databases.optional("last_created"), logins: logins?.int64("logins"),
                                    loginsModified: logins?.optional("logins_modified"))
    }
}
