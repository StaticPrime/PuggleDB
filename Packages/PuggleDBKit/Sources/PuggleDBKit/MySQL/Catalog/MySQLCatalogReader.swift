import Foundation

/// Reads MySQL’s catalog (`information_schema`, and `SHOW CREATE` where it says more) on MySQL 8.0 and 8.4 and Aurora
/// MySQL 3 and 8.4: databases, tables and views with their engines, columns, table details, routines, triggers, events,
/// definitions and exact counts. MySQL has no schemas inside a database, so a database’s objects are one list.
///
/// Every read is one statement at a time on the session’s pooled connections, filtered by database (and table), so a
/// database with thousands of tables is listed in a handful of queries. Names are as the server stores them;
/// `RelationalObjectRef.schema` is always empty, and its database is the MySQL database. A `schema` argument is ignored
/// (the shared code passes "" for kinds without schemas).
public struct MySQLCatalogReader: RelationalCatalogReader {
    /// What the server said about itself; nil before connecting.
    public var server: MySQLServerInfo?

    public init(server: MySQLServerInfo?) {
        self.server = server
    }

    /// What the explorer shows in a database: tables, views, and the procedures and functions.
    public var folders: [RelationalObjectFolder] {
        [RelationalObjectFolder(id: "tables", title: "Tables", symbol: "tablecells", kinds: [.table]),
         RelationalObjectFolder(id: "views", title: "Views", symbol: "eye", kinds: [.view]),
         RelationalObjectFolder(id: "routines", title: "Procedures and Functions", symbol: "function", holdsRoutines: true)]
    }

    /// The server’s facts: what the reader was made with, else what the session said.
    func serverInfo(_ session: any RelationalSession) -> MySQLServerInfo? {
        server ?? (session as? any MySQLSession)?.server
    }

    // MARK: Databases and schemas

    /// One unnamed schema that stands for the database itself, since MySQL has none inside a database: shared code that
    /// walks a database schema by schema (completions, dumps) reads its objects once, with `schema` "".
    public func schemas(in database: String, session: any RelationalSession) async throws -> [RelationalSchema] {
        [RelationalSchema(name: "", isSystem: false)]
    }

    /// Every database the account can see, in name order, with its default character set and collation; the system’s
    /// marked.
    public func databases(session: any RelationalSession) async throws -> [MySQLDatabaseInfo] {
        try await session.query(MySQLCatalogSQL.databases(server: serverInfo(session)), in: "").mySQLCatalogRows.compactMap { row in
            guard let name = row.optional("name") else { return nil }
            return MySQLDatabaseInfo(name: name, characterSet: row.optional("character_set") ?? "", collation: row.optional("collation") ?? "",
                                     encryption: row.optional("encryption"), isSystem: MySQLDatabaseInfo.isSystemDatabase(name))
        }
    }

    // MARK: Objects

    /// A database’s tables and views in name order, with row estimates (InnoDB’s, from cached statistics), sizes,
    /// comments, and the system and partitioned traits.
    public func objects(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        try await session.query(MySQLCatalogSQL.objects(in: database), in: database).mySQLCatalogRows.map {
            try Self.object($0, database: database, sizes: true)
        }
    }

    /// Every table and view in the database, without sizes: for completions and choosers.
    public func allObjects(in database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        try await session.query(MySQLCatalogSQL.objects(in: database), in: database).mySQLCatalogRows.map {
            try Self.object($0, database: database, sizes: false)
        }
    }

    /// An object from a row of `MySQLCatalogSQL.objects`: MariaDB’s system-versioned tables are tables with the
    /// `.temporal` trait, and its sequences sequences.
    static func object(_ row: MySQLCatalogRow, database: String, sizes: Bool) throws -> RelationalObject {
        let tableType = (row.optional("table_type") ?? "BASE TABLE").uppercased()
        let kind = MySQLTableType.kind(tableType)
        var traits: RelationalObjectTraits = []
        if MySQLDatabaseInfo.isSystemDatabase(database) || tableType == "SYSTEM VIEW" { traits.insert(.system) }
        if MySQLTableType.isSystemVersioned(tableType) { traits.insert(.temporal) }
        if (row.optional("create_options") ?? "").lowercased().split(separator: " ").contains("partitioned") { traits.insert(.partitioned) }
        var totalSize: Int64?
        if sizes, kind == .table, let data = row.int64("data_length") { totalSize = data + (row.int64("index_length") ?? 0) }
        return RelationalObject(ref: RelationalObjectRef(database: database, schema: "", name: try row.text("name")), kind: kind, traits: traits,
                                estimatedRows: kind == .table ? row.int64("row_count") ?? -1 : -1, totalSize: totalSize,
                                comment: kind == .table || kind == .sequence ? row.optional("comment", emptyIsNil: true) : nil)
    }

    // MARK: Columns

    /// An object’s columns in order, with where single-column foreign keys point. One that isn’t there throws MySQL’s
    /// “doesn’t exist” error (1146).
    public func columns(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalColumnInfo] {
        try await columnsWithFacts(of: object, session: session).map(\.column)
    }

    /// An object’s columns with what MySQL adds about each (`MySQLColumnFacts`).
    public func columnsWithFacts(of object: RelationalObjectRef, session: any RelationalSession) async throws
        -> [(column: RelationalColumnInfo, facts: MySQLColumnFacts)] {
        let server = serverInfo(session)
        let rows = try await session.query(MySQLCatalogSQL.columns(in: object.database, table: object.name, server: server), in: object.database).mySQLCatalogRows
        guard !rows.isEmpty else { throw MySQLCatalogErrors.missing(object) }
        let keys = try await session.query(MySQLCatalogSQL.foreignKeys(in: object.database, table: object.name), in: object.database).mySQLCatalogRows
        let references = MySQLCatalogColumns.references(MySQLCatalogKeys.foreignKeys(keys, table: object))
        return try rows.map { row in
            try MySQLCatalogColumns.column(row, database: object.database, references: MySQLCatalogColumns.reference(of: try row.text("name"), in: references), server: server)
        }
    }

    /// The columns of every table and view in a database at once, by object, in one query: for completions. Objects whose
    /// names differ only in how an accent is written are two, as they are to MySQL (`RelationalObjectRef` compares scalars).
    public func columnsByObject(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObjectRef: [RelationalColumnInfo]] {
        let server = serverInfo(session)
        var byObject: [RelationalObjectRef: [RelationalColumnInfo]] = [:]
        for row in try await session.query(MySQLCatalogSQL.columns(in: database, server: server), in: database).mySQLCatalogRows {
            let object = RelationalObjectRef(database: database, schema: "", name: try row.text("table_name"))
            byObject[object, default: []].append(try MySQLCatalogColumns.column(row, database: database, server: server).column)
        }
        return byObject
    }

    // MARK: Counting

    /// `COUNT(*)` of the object, cancelled as a timeout after `timeout`.
    public func exactRowCount(of object: RelationalObjectRef, session: any RelationalSession, timeout: Duration) async throws -> Int64 {
        let results = try await session.execute(MySQLCatalogSQL.exactCount(object), parameters: [], in: object.database,
                                                options: RelationalExecuteOptions(timeout: timeout))
        guard let count = results.last(where: \.hasResultSet)?.mySQLCatalogRows.first?.int64("row_count") else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "row_count"))
        }
        return count
    }

    // MARK: Completions

    /// What the console’s completions need of a database in four queries: the server’s databases, the database’s
    /// tables and views, every one of their columns, and its routines. MySQL has no schemas, so `schemas` and
    /// `defaultSchemas` are empty and every object’s schema is "".
    public func completionCatalog(database: String, session: any RelationalSession) async throws -> RelationalCompletionCatalog {
        let databases = try await self.databases(session: session).map(\.name)
        guard !database.isEmpty else { return RelationalCompletionCatalog(database: database, databases: databases) }
        let objects = try await allObjects(in: database, session: session)
        let columns = try await columnsByObject(in: "", database: database, session: session)
        let routines = try await self.routines(in: "", database: database, session: session)
        var byObject: [RelationalObjectRef: [RelationalColumnInfo]] = [:]
        for object in objects { byObject[object.ref] = columns[object.ref] ?? [] }
        return RelationalCompletionCatalog(database: database, databases: databases, objects: objects, columns: byObject, routines: routines)
    }
}
