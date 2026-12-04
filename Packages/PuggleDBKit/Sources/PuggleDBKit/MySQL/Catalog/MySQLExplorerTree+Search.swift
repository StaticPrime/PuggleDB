import Foundation

extension MySQLExplorerTree {
    // MARK: Search

    /// Databases, then tables and views, routines, events, triggers and columns whose names contain the text, at most
    /// `limit` in all, one query per kind (each on `information_schema`, case ignored), with the ids and parents the tree
    /// gives them.
    func search(_ text: String, limit: Int, context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        let pattern = MySQLCatalogText.literal(MySQLCatalogText.searchPattern(trimmed))
        var found: [RelationalExplorerNode] = []
        func room() -> Int { max(limit - found.count, 0) }
        func filter(_ column: String) -> String {
            let databases = context.databaseFilter(column)
            return databases.isEmpty ? "" : " AND " + databases
        }
        func rows(_ sql: String) async throws -> [MySQLCatalogRow] {
            try await listing("what matches “\(trimmed)”") { try await context.session.query(sql + " LIMIT \(room())", in: "").mySQLCatalogRows }
        }

        // Databases.
        for row in try await rows("""
            SELECT SCHEMA_NAME AS db, DEFAULT_COLLATION_NAME AS collation FROM information_schema.SCHEMATA
            WHERE LOWER(SCHEMA_NAME) LIKE \(pattern) ESCAPE '!'\(filter("SCHEMA_NAME")) ORDER BY SCHEMA_NAME
            """) {
            guard let database = row.optional("db") else { continue }
            found.append(databaseNode(database, context, collation: row.optional("collation")))
        }
        guard room() > 0 else { return found }

        // Tables and views.
        for row in try await rows("""
            SELECT TABLE_SCHEMA AS db, TABLE_NAME AS name, TABLE_TYPE AS table_type, ENGINE AS engine, TABLE_ROWS AS row_count,
                   CREATE_OPTIONS AS create_options, TABLE_COMMENT AS comment
            FROM information_schema.TABLES WHERE LOWER(TABLE_NAME) LIKE \(pattern) ESCAPE '!'\(filter("TABLE_SCHEMA")) ORDER BY TABLE_NAME, TABLE_SCHEMA
            """) {
            guard let database = row.optional("db"), let object = try? MySQLCatalogReader.object(row, database: database, sizes: false) else { continue }
            var node = MySQLExplorerNodes.object(object, under: databaseNode(database, context), engine: row.optional("engine"))
            node.detail = database
            found.append(node)
        }
        guard room() > 0 else { return found }

        // Procedures and functions.
        for row in try await rows("""
            SELECT ROUTINE_SCHEMA AS db, ROUTINE_NAME AS name, ROUTINE_TYPE AS routine_type FROM information_schema.ROUTINES
            WHERE LOWER(ROUTINE_NAME) LIKE \(pattern) ESCAPE '!'\(filter("ROUTINE_SCHEMA")) ORDER BY ROUTINE_NAME, ROUTINE_SCHEMA
            """) {
            guard let database = row.optional("db"), let name = row.optional("name") else { continue }
            let isProcedure = (row.optional("routine_type") ?? "").uppercased() == "PROCEDURE"
            let folder = MySQLExplorerNodes.folder(isProcedure ? .storedProcedures : .functions, under: databaseNode(database, context))
            let routine = RelationalRoutine(database: database, schema: "", name: name, routineID: isProcedure ? "PROCEDURE" : "FUNCTION",
                                            kind: isProcedure ? .procedure : .function)
            found.append(MySQLExplorerNodes.item(isProcedure ? .storedProcedure : .function, [name], under: folder, title: name, detail: database,
                                                 isExpandable: true, database: database, target: .routine(routine),
                                                 values: ["name": name, "routine_type": routine.routineID]))
        }
        guard room() > 0 else { return found }

        // Events.
        for row in try await rows("""
            SELECT EVENT_SCHEMA AS db, EVENT_NAME AS name, STATUS AS status FROM information_schema.EVENTS
            WHERE LOWER(EVENT_NAME) LIKE \(pattern) ESCAPE '!'\(filter("EVENT_SCHEMA")) ORDER BY EVENT_NAME, EVENT_SCHEMA
            """) {
            guard let database = row.optional("db"), let name = row.optional("name") else { continue }
            let folder = MySQLExplorerNodes.folder(.events, under: databaseNode(database, context))
            let isEnabled = (row.optional("status") ?? "ENABLED") == "ENABLED"
            found.append(MySQLExplorerNodes.item(.event, [name], under: folder, title: name, detail: database, isDimmed: !isEnabled, database: database,
                                                 target: .other(kind: MySQLExplorerKind.event.rawValue, database: database, schema: nil, name: name, parent: nil),
                                                 values: ["name": name, "status": row.optional("status") ?? ""]))
        }
        guard room() > 0 else { return found }

        // Triggers, under their tables.
        for row in try await rows("""
            SELECT TRIGGER_SCHEMA AS db, TRIGGER_NAME AS name, EVENT_OBJECT_TABLE AS table_name, ACTION_TIMING AS timing, EVENT_MANIPULATION AS event
            FROM information_schema.TRIGGERS WHERE LOWER(TRIGGER_NAME) LIKE \(pattern) ESCAPE '!'\(filter("TRIGGER_SCHEMA")) ORDER BY TRIGGER_NAME, TRIGGER_SCHEMA
            """) {
            guard let database = row.optional("db"), let name = row.optional("name"), let tableName = row.optional("table_name") else { continue }
            let ref = RelationalObjectRef(database: database, schema: "", name: tableName)
            let table = MySQLExplorerNodes.object(RelationalObject(ref: ref, kind: .table), under: databaseNode(database, context))
            let folder = MySQLExplorerNodes.folder(.triggers, under: table)
            found.append(MySQLExplorerNodes.item(.trigger, [name], under: folder, title: name, detail: database + " · " + tableName, database: database,
                                                 object: ref, target: .trigger(ref, name),
                                                 values: ["name": name, "timing": row.optional("timing") ?? "", "event": row.optional("event") ?? ""]))
        }
        guard room() > 0 else { return found }

        // Columns, under their tables or views (a MariaDB sequence’s own columns aren’t the user’s).
        let sequenceFilter = isMariaDBServer(context.server) ? " AND t.TABLE_TYPE <> 'SEQUENCE'" : ""
        for row in try await rows("""
            SELECT c.TABLE_SCHEMA AS db, c.TABLE_NAME AS table_name, c.COLUMN_NAME AS name, c.COLUMN_TYPE AS column_type, c.ORDINAL_POSITION AS position,
                   t.TABLE_TYPE AS table_type
            FROM information_schema.COLUMNS AS c
            JOIN information_schema.TABLES AS t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
            WHERE LOWER(c.COLUMN_NAME) LIKE \(pattern) ESCAPE '!'\(filter("c.TABLE_SCHEMA"))\(sequenceFilter) ORDER BY c.COLUMN_NAME, c.TABLE_SCHEMA, c.TABLE_NAME
            """) {
            guard let database = row.optional("db"), let tableName = row.optional("table_name"), let name = row.optional("name") else { continue }
            let ref = RelationalObjectRef(database: database, schema: "", name: tableName)
            let kind = MySQLTableType.kind(row.optional("table_type"))
            let owner = MySQLExplorerNodes.object(RelationalObject(ref: ref, kind: kind), under: databaseNode(database, context))
            let folder = MySQLExplorerNodes.folder(.columns, under: owner)
            found.append(MySQLExplorerNodes.item(.column, [name], under: folder, title: name, detail: database + " · " + tableName, database: database,
                                                 object: ref,
                                                 target: .other(kind: MySQLExplorerKind.column.rawValue, database: database, schema: nil, name: name, parent: ref),
                                                 values: ["name": name, "type": row.optional("column_type") ?? "", "position": row.optional("position") ?? ""]))
        }
        return found
    }

    /// A database’s node where the tree puts it.
    func databaseNode(_ database: String, _ context: MySQLExplorerContext, collation: String? = nil) -> RelationalExplorerNode {
        MySQLExplorerNodes.database(database, system: MySQLDatabaseInfo.isSystemDatabase(database), showsAllDatabases: !context.options.listsOneDatabase,
                                    collation: collation)
    }
}
