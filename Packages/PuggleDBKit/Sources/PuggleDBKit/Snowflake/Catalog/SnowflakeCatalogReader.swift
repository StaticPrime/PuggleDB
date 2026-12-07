import Foundation

/// Reads a Snowflake account's catalog with SHOW and DESCRIBE, which need no warehouse, so browsing never wakes one;
/// definitions come from GET_DDL. Each read lends one pooled connection and runs its commands on it one after another.
///
/// SHOW TABLES says a table's kind (permanent, transient, temporary, external, Iceberg, hybrid, event) and SHOW OBJECTS
/// whether it's dynamic; SHOW VIEWS says which views are materialized or secure. A table's keys come from SHOW
/// PRIMARY, UNIQUE, IMPORTED and EXPORTED KEYS (Snowflake enforces them on hybrid tables only).
public struct SnowflakeCatalogReader: RelationalCatalogReader {
    public init() {}

    public var folders: [RelationalObjectFolder] {
        [RelationalObjectFolder(id: "tables", title: "Tables", symbol: "tablecells", kinds: [.table, .externalTable]),
         RelationalObjectFolder(id: "views", title: "Views", symbol: "eye", kinds: [.view, .materializedView]),
         RelationalObjectFolder(id: "sequences", title: "Sequences", symbol: "number.circle", kinds: [.sequence]),
         RelationalObjectFolder(id: "routines", title: "Functions and Procedures", symbol: "function", holdsRoutines: true)]
    }

    public func schemas(in database: String, session: any RelationalSession) async throws -> [RelationalSchema] {
        try await session.withConnection(to: "") { connection in
            try await SnowflakeShowCommands.pagedRows("SHOW SCHEMAS IN " + SnowflakeShowCommands.databaseScope(database), on: connection)
        }.map(SnowflakeCatalogRows.schema)
    }

    public func objects(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        try await session.withConnection(to: "") { connection in
            try await Self.objects(in: schema, database: database, on: connection)
        }.map(\.object)
    }

    /// Every table and view in the database, read across it at once; a database with more than 10,000 of either is read
    /// schema by schema.
    public func allObjects(in database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        try await session.withConnection(to: "") { connection in
            let scope = " IN " + SnowflakeShowCommands.databaseScope(database)
            let tables = try await SnowflakeShowCommands.firstPage("SHOW TABLES" + scope, on: connection)
            let objects = try await SnowflakeShowCommands.firstPage("SHOW OBJECTS" + scope, on: connection)
            let views = try await SnowflakeShowCommands.firstPage("SHOW VIEWS" + scope, on: connection)
            guard tables.isFull || objects.isFull || views.isFull else {
                return SnowflakeCatalogRows.objects(tables: tables.rows, objects: objects.rows, views: views.rows, database: database, schema: "").map(\.object)
            }
            var all: [RelationalObject] = []
            let schemas = try await SnowflakeShowCommands.pagedRows("SHOW SCHEMAS" + scope, on: connection)
            for schema in schemas {
                try Task.checkCancellation()
                all += try await Self.objects(in: schema.name, database: database, on: connection).map(\.object)
            }
            return all
        }
    }

    public func columns(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalColumnInfo] {
        let rows = try await session.withConnection(to: "") { connection in
            try await SnowflakeShowCommands.rows("DESCRIBE TABLE " + SnowflakeNames.qualified(object), on: connection)
        }
        return SnowflakeCatalogRows.describedColumns(rows)
    }

    public func columnsByObject(in schema: String, database: String, session: any RelationalSession) async throws
        -> [RelationalObjectRef: [RelationalColumnInfo]] {
        let rows = try await session.withConnection(to: "") { connection in
            try await SnowflakeShowCommands.rows("SHOW COLUMNS IN " + SnowflakeShowCommands.schemaScope(database, schema), on: connection)
        }
        return SnowflakeCatalogRows.shownColumns(rows, database: database, schema: schema)
    }

    public func details(of object: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalTableDetails {
        try await session.withConnection(to: "") { connection in
            try await Self.details(of: object, on: connection)
        }
    }

    public func routines(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalRoutine] {
        try await session.withConnection(to: "") { connection in
            try await Self.routines(in: schema, database: database, on: connection)
        }
    }

    public func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String {
        try await session.withConnection(to: "") { connection in
            try await SnowflakeDefinitions.definition(of: target, on: connection)
        }
    }

    /// `SELECT COUNT(*)`, which Snowflake answers from a table's metadata, or with the session's warehouse for a view.
    public func exactRowCount(of object: RelationalObjectRef, session: any RelationalSession, timeout: Duration) async throws -> Int64 {
        let results = try await session.execute("SELECT COUNT(*) FROM " + SnowflakeNames.qualified(object), parameters: [], in: "",
                                                options: RelationalExecuteOptions(timeout: timeout))
        guard let text = results.last(where: \.hasResultSet)?.rows.first?.first ?? nil, let count = Int64(text) else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "COUNT(*)"))
        }
        return count
    }

    // MARK: Reading on a connection

    /// A schema's tables and views, each table with its kind, in name order.
    static func objects(in schema: String, database: String, on connection: any RelationalConnection) async throws
        -> [(object: RelationalObject, kind: SnowflakeTableKind?)] {
        let scope = " IN " + SnowflakeShowCommands.schemaScope(database, schema)
        let tables = try await SnowflakeShowCommands.pagedRows("SHOW TABLES" + scope, on: connection)
        let objects = try await SnowflakeShowCommands.pagedRows("SHOW OBJECTS" + scope, on: connection)
        let views = try await SnowflakeShowCommands.pagedRows("SHOW VIEWS" + scope, on: connection)
        return SnowflakeCatalogRows.objects(tables: tables, objects: objects, views: views, database: database, schema: schema)
    }

    /// A schema's functions and procedures, built-in ones left out, by name.
    static func routines(in schema: String, database: String, on connection: any RelationalConnection) async throws -> [RelationalRoutine] {
        let scope = " IN " + SnowflakeShowCommands.schemaScope(database, schema)
        let functions = try await SnowflakeShowCommands.rows("SHOW FUNCTIONS" + scope, on: connection)
        let procedures = try await SnowflakeShowCommands.rows("SHOW PROCEDURES" + scope, on: connection)
        let routines = functions.compactMap { SnowflakeCatalogRows.routine($0, procedure: false, database: database, schema: schema) }
            + procedures.compactMap { SnowflakeCatalogRows.routine($0, procedure: true, database: database, schema: schema) }
        return routines.sorted { $0.name != $1.name ? $0.name < $1.name : $0.arguments < $1.arguments }
    }

    /// The SHOW row of one table or view, and its kind: SHOW OBJECTS says whether it's a table or a view (and a table
    /// dynamic), then SHOW TABLES or SHOW VIEWS says the rest. Both rows are nil when it isn't there.
    static func lookUp(_ object: RelationalObjectRef, on connection: any RelationalConnection) async throws
        -> (table: SnowflakeShowRow?, object: SnowflakeShowRow?, view: SnowflakeShowRow?) {
        let pattern = " " + SnowflakeShowCommands.like(object.name) + " IN " + SnowflakeShowCommands.schemaScope(object.database, object.schema)
        func exact(_ rows: [SnowflakeShowRow]) -> SnowflakeShowRow? { rows.first { SnowflakeNames.same($0.name, object.name) } }
        let listed = exact(try await SnowflakeShowCommands.rows("SHOW OBJECTS" + pattern, on: connection))
        if (listed?["kind"] ?? "").uppercased() == "VIEW" {
            return (nil, listed, exact(try await SnowflakeShowCommands.rows("SHOW VIEWS" + pattern, on: connection)))
        }
        let table = exact(try await SnowflakeShowCommands.rows("SHOW TABLES" + pattern, on: connection))
        if table == nil, listed == nil {
            return (nil, nil, exact(try await SnowflakeShowCommands.rows("SHOW VIEWS" + pattern, on: connection)))
        }
        return (table, listed, nil)
    }

    /// The object with its columns (DESCRIBE TABLE, which throws Snowflake's error when it isn't there), a table's keys,
    /// a hybrid table's indexes, the foreign keys that point at it and its facts; a view's definition.
    static func details(of ref: RelationalObjectRef, on connection: any RelationalConnection) async throws -> RelationalTableDetails {
        let found = try await lookUp(ref, on: connection)
        let described = try await SnowflakeShowCommands.rows("DESCRIBE TABLE " + SnowflakeNames.qualified(ref), on: connection)
        var columns = SnowflakeCatalogRows.describedColumns(described)
        if let view = found.view {
            let object = SnowflakeCatalogRows.view(view, database: ref.database, schema: ref.schema)
            var properties: [String: String] = [:]
            if view.flag("is_secure") { properties["Secure"] = "Yes" }
            if view.flag("change_tracking") { properties[SnowflakeTableProperties.changeTracking] = "ON" }
            return RelationalTableDetails(object: object, columns: columns, viewDefinition: view.text("text"), properties: properties)
        }
        let kind = SnowflakeCatalogRows.tableKind(found.table, object: found.object)
        let row = found.table ?? found.object
        let object = row.map { SnowflakeCatalogRows.table($0, kind: kind, database: ref.database, schema: ref.schema) }
            ?? RelationalObject(ref: ref, kind: .table)
        let table = " IN TABLE " + SnowflakeNames.qualified(ref)
        let enforced = kind == .hybrid
        // DESCRIBE says which columns are in a key; a stand-in that doesn't say has them read anyway.
        func mayHave(_ column: String) -> Bool { described.isEmpty || described.contains { $0[column] == nil || $0.flag(column) } }
        var constraints: [RelationalConstraint] = []
        if mayHave("primary key") {
            constraints += SnowflakeCatalogRows.keys(try await SnowflakeShowCommands.optionalRows("SHOW PRIMARY KEYS" + table, on: connection),
                                                     kind: .primaryKey, enforced: enforced)
        }
        if mayHave("unique key") {
            constraints += SnowflakeCatalogRows.keys(try await SnowflakeShowCommands.optionalRows("SHOW UNIQUE KEYS" + table, on: connection),
                                                     kind: .unique, enforced: enforced)
        }
        let foreignKeys = SnowflakeCatalogRows.foreignKeys(try await SnowflakeShowCommands.optionalRows("SHOW IMPORTED KEYS" + table, on: connection),
                                                           enforced: enforced)
        constraints += foreignKeys
        let referencedBy = SnowflakeCatalogRows.references(try await SnowflakeShowCommands.optionalRows("SHOW EXPORTED KEYS" + table, on: connection))
        let primary = Set(constraints.first { $0.kind == .primaryKey }?.columns.map(ScalarName.init) ?? [])
        for index in columns.indices {
            if primary.contains(ScalarName(columns[index].name)) { columns[index].isPrimaryKey = true }
            if let key = foreignKeys.first(where: { $0.columns.count == 1 && SnowflakeNames.same($0.columns[0], columns[index].name) }) {
                columns[index].references = key.foreignKey
            }
        }
        let indexes = kind == .hybrid
            ? SnowflakeCatalogRows.indexes(try await SnowflakeShowCommands.optionalRows("SHOW INDEXES" + table, on: connection)) : []
        var properties = SnowflakeCatalogRows.tableProperties(found.table, kind: kind)
        var definition: String?
        if kind == .dynamic {
            let pattern = " " + SnowflakeShowCommands.like(ref.name) + " IN " + SnowflakeShowCommands.schemaScope(ref.database, ref.schema)
            let dynamic = try await SnowflakeShowCommands.optionalRows("SHOW DYNAMIC TABLES" + pattern, on: connection)
                .first { SnowflakeNames.same($0.name, ref.name) }
            if let lag = dynamic?.text("target_lag") { properties["Target Lag"] = lag }
            if let mode = dynamic?.text("refresh_mode") { properties["Refresh Mode"] = mode }
            if let warehouse = dynamic?.text("warehouse") { properties["Warehouse"] = warehouse }
            definition = dynamic?.text("text")
        }
        return RelationalTableDetails(object: object, columns: columns, constraints: constraints, indexes: indexes, referencedBy: referencedBy,
                                      tableSize: object.totalSize, properties: properties, definition: definition)
    }
}

/// Why the catalog couldn't read or write something out, in a sentence.
struct SnowflakeCatalogError: LocalizedError, Hashable, Sendable {
    var message: String

    var errorDescription: String? { message }

    static func unsupported(_ target: RelationalDefinitionTarget) -> SnowflakeCatalogError {
        SnowflakeCatalogError(message: "Snowflake doesn’t write out “\(target.name)” as SQL.")
    }

    static func missing(_ name: String) -> SnowflakeCatalogError {
        SnowflakeCatalogError(message: "“\(name)” isn’t there any more, or this role can’t see it.")
    }
}
