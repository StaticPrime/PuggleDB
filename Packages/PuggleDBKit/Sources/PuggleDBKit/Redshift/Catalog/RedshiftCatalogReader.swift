import Foundation

/// Reads an Amazon Redshift cluster's or Serverless workgroup's catalog.
///
/// **SHOW first.** SHOW DATABASES, SCHEMAS, TABLES, COLUMNS, CONSTRAINTS, FUNCTIONS and PROCEDURES read every database
/// (local ones, those made from datashares, and external schemas) from a connection to the session's own database, so
/// browsing needs one connection and never another sign-in. Their rows are read by column name. When Redshift refuses
/// a SHOW (one that would list more than 10,000 rows, or a server without the command), the same read goes to Redshift's
/// SVV_ views (SVV_ALL_TABLES and the like), and for the connected database to `pg_catalog` last, with a note saying so.
///
/// **What needs the object's own database** (SHOW TABLE, SHOW VIEW, SHOW PROCEDURE, `pg_get_viewdef`, `pg_proc`,
/// UNIQUE keys' names) runs on a connection to that database, and a fact it can't read is left out with a note.
///
/// **Names** are as Redshift keeps them (it folds unquoted names to lower case); statements quote them through the
/// session's dialect, and every literal comes from `RedshiftLiterals`.
///
/// **Serverless bills every query.** Every read here is sent because the person asked for what it shows; nothing polls,
/// and callers keep what they read until a refresh or a change to the object.
public struct RedshiftCatalogReader: RelationalCatalogReader {
    public init() {}

    public var folders: [RelationalObjectFolder] {
        [RelationalObjectFolder(id: "tables", title: "Tables", symbol: "tablecells", kinds: [.table, .externalTable]),
         RelationalObjectFolder(id: "views", title: "Views", symbol: "eye", kinds: [.view, .materializedView]),
         RelationalObjectFolder(id: "routines", title: "Functions and Procedures", symbol: "function", holdsRoutines: true)]
    }

    public func schemas(in database: String, session: any RelationalSession) async throws -> [RelationalSchema] {
        try await Self.schemaInfos(in: database, session: session).items.map(\.relational)
    }

    public func objects(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        try await Self.catalogObjects(in: schema, database: database, session: session).items.map(\.object)
    }

    /// Every table and view in the database at once from SVV_ALL_TABLES (no 10,000-row limit), else schema by schema.
    public func allObjects(in database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        let sql = RedshiftCatalogSQL(session: session)
        let rows = try await Self.onSessionDatabase(session) { connection in
            try await RedshiftCatalogQueries.optionalRows("SELECT * FROM svv_all_tables WHERE database_name = " + sql.literal(database)
                + " ORDER BY schema_name, table_name", on: connection)
        }
        if let rows {
            return RedshiftCatalogRows.objects(rows, database: database, schema: "", origin: .local)
                .sorted { $0.ref.schema != $1.ref.schema ? ScalarName.precedes($0.ref.schema, $1.ref.schema) : ScalarName.precedes($0.ref.name, $1.ref.name) }
                .map(\.object)
        }
        var all: [RelationalObject] = []
        for schema in try await Self.schemaInfos(in: database, session: session).items {
            try Task.checkCancellation()
            all += try await Self.catalogObjects(in: schema.name, database: database, origin: schema.origin, session: session).items.map(\.object)
        }
        return all
    }

    public func columns(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalColumnInfo] {
        try await Self.columnFacts(of: object, session: session).map(\.column)
    }

    /// Every column of the schema's tables and views at once, from SVV_ALL_COLUMNS, else `pg_catalog` in the database.
    public func columnsByObject(in schema: String, database: String, session: any RelationalSession) async throws
        -> [RelationalObjectRef: [RelationalColumnInfo]] {
        let sql = RedshiftCatalogSQL(session: session)
        let view = "SELECT * FROM svv_all_columns WHERE database_name = " + sql.literal(database) + " AND schema_name = " + sql.literal(schema)
            + " ORDER BY table_name, ordinal_position"
        var rows = try await Self.onSessionDatabase(session) { connection in
            try await RedshiftCatalogQueries.optionalRows(view, on: connection)
        }
        if rows == nil {
            rows = try await session.withConnection(to: database) { connection in
                try await RedshiftCatalogQueries.rows(RedshiftCatalogStatements.catalogColumns(schema: schema, table: nil, sql: sql), on: connection)
            }
        }
        var byObject: [RelationalObjectRef: [RelationalColumnInfo]] = [:]
        for row in rows ?? [] {
            let ref = RelationalObjectRef(database: database, schema: schema, name: row.name("table_name"))
            let index = byObject[ref]?.count ?? 0
            byObject[ref, default: []].append(RedshiftCatalogRows.column(row, index: index).column)
        }
        return byObject
    }

    /// `tableFacts` with SVV_TABLE_INFO for a table: its details are what a rebuild keeps, and only SVV_TABLE_INFO says
    /// whether its sort key and encodings are AUTO. That read reaches the compute nodes, so a Serverless workgroup
    /// bills it with the rest.
    public func details(of object: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalTableDetails {
        try await Self.tableFacts(of: object, includingTableInfo: true, session: session).details
    }

    /// The schema's functions (SHOW FUNCTIONS) and procedures (SHOW PROCEDURES), by name, then by arguments.
    public func routines(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalRoutine] {
        try await Self.routineList(in: schema, database: database, session: session).items
    }

    public func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String {
        try await RedshiftDefinitions.definition(of: target, session: session)
    }

    /// `SELECT COUNT(*)` on a connection to the object's database. Redshift reads the table's blocks for it, so a
    /// Serverless workgroup bills it like any query.
    public func exactRowCount(of object: RelationalObjectRef, session: any RelationalSession, timeout: Duration) async throws -> Int64 {
        let sql = RedshiftCatalogSQL(session: session)
        let results = try await session.execute("SELECT COUNT(*) FROM " + sql.qualified(object), parameters: [], in: object.database,
                                                options: RelationalExecuteOptions(timeout: timeout))
        guard let text = results.last(where: \.hasResultSet)?.rows.first?.first ?? nil, let count = Int64(text) else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "COUNT(*)"))
        }
        return count
    }

    // MARK: Redshift's own reads

    /// The databases the user can see: local ones, those made from datashares, and the data catalog Redshift mounts.
    /// SHOW DATABASES; SVV_REDSHIFT_DATABASES, then `pg_database`, when Redshift refuses it.
    ///
    /// Right after the session listed its databases, SHOW DATABASES' answer (or refusal) is taken from that read
    /// (`RedshiftCatalogDatabaseHandoff`), once: signing in lists the databases and opens the explorer's Databases folder,
    /// and a Serverless workgroup bills each statement. Any other time, it's read again.
    public static func databases(session: any RelationalSession) async throws -> RedshiftCatalogListing<RedshiftDatabaseInfo> {
        let reads = [RedshiftCatalogRead(RedshiftDatabaseList.showSQL, source: "SHOW DATABASES"),
                     RedshiftCatalogRead("SELECT * FROM svv_redshift_databases ORDER BY database_name", source: "SVV_REDSHIFT_DATABASES"),
                     RedshiftCatalogRead("SELECT datname AS database_name, datdba AS database_owner FROM pg_database ORDER BY datname", source: "pg_database")]
        let handed = await (session as? any RedshiftCatalogHandoffProviding)?.catalogDatabaseHandoff.take()
        let listing: RedshiftCatalogRead.Listing
        switch handed {
        case .success(let answer)?:
            listing = RedshiftCatalogRead.listing(answer, index: 0, reads: reads, refusals: [])
        case .failure(let refusal)?:
            listing = try await onSessionDatabase(session) { connection in
                try await RedshiftCatalogRead.first(of: reads, on: connection, firstRefused: refusal)
            }
        case nil:
            listing = try await onSessionDatabase(session) { connection in
                try await RedshiftCatalogRead.first(of: reads, on: connection)
            }
        }
        let databases = listing.answer.rows.map(RedshiftCatalogRows.database).filter { !$0.name.isEmpty }
            .sorted { ScalarName.precedes($0.name, $1.name) }
        return RedshiftCatalogListing(items: databases, notes: listing.notes)
    }

    /// A database's schemas, Redshift's own included (`isSystem`), in name order: local, external and datashare ones.
    /// SHOW SCHEMAS; SVV_ALL_SCHEMAS, then `pg_namespace` in the database itself, when Redshift refuses it.
    public static func schemaInfos(in database: String, session: any RelationalSession) async throws -> RedshiftCatalogListing<RedshiftSchemaInfo> {
        let sql = RedshiftCatalogSQL(session: session)
        let reads = [RedshiftCatalogRead("SHOW SCHEMAS FROM DATABASE " + sql.name(database), source: "SHOW SCHEMAS"),
                     RedshiftCatalogRead("SELECT * FROM svv_all_schemas WHERE database_name = " + sql.literal(database) + " ORDER BY schema_name",
                                         source: "SVV_ALL_SCHEMAS")]
        let local = RedshiftCatalogRead("SELECT nspname AS schema_name, nspowner AS schema_owner FROM pg_namespace ORDER BY nspname", source: "pg_namespace")
        let listing = try await firstListing(reads, inDatabase: database, last: local, session: session)
        let schemas = listing.answer.rows.map { RedshiftCatalogRows.schema($0, database: database) }.filter { !$0.name.isEmpty }
            .sorted { ScalarName.precedes($0.name, $1.name) }
        return RedshiftCatalogListing(items: schemas, notes: listing.notes)
    }

    /// A schema's tables and views in name order, each with its own kind (late-binding and materialized views told
    /// apart), owner, comment and distribution style; `origin` is the schema's (an external table is always external).
    /// SHOW TABLES; SVV_ALL_TABLES, then `pg_class` in the database itself, when Redshift refuses it, which then don't
    /// tell late-binding views apart (materialized views are found in SVV_MV_INFO). Tables that hold materialized
    /// views' rows (`mv_tbl__…`) are left out.
    public static func catalogObjects(in schema: String, database: String, origin: RedshiftObjectOrigin = .local,
                                      session: any RelationalSession) async throws -> RedshiftCatalogListing<RedshiftCatalogObject> {
        let sql = RedshiftCatalogSQL(session: session)
        let reads = [RedshiftCatalogRead("SHOW TABLES FROM SCHEMA " + sql.names(database, schema), source: "SHOW TABLES"),
                     RedshiftCatalogRead("SELECT * FROM svv_all_tables WHERE database_name = " + sql.literal(database) + " AND schema_name = "
                        + sql.literal(schema) + " ORDER BY table_name", source: "SVV_ALL_TABLES")]
        let local = RedshiftCatalogRead(RedshiftCatalogStatements.catalogTables(schema: schema, table: nil, sql: sql), source: "pg_class")
        let listing = try await firstListing(reads, inDatabase: database, last: local, session: session)
        var materialized: Set<ScalarName> = []
        if listing.index > 0 {
            // Without SHOW TABLES' subtype, SVV_MV_INFO says which views are materialized.
            let rows = try await session.withConnection(to: database) { connection in
                try await RedshiftCatalogQueries.optionalRows(RedshiftCatalogStatements.materializedViews(database: database, schema: schema, name: nil,
                                                                                                         sql: sql), on: connection)
            }
            materialized = Set((rows ?? []).map { ScalarName($0.name("name")) })
        }
        let objects = RedshiftCatalogRows.objects(listing.answer.rows, database: database, schema: schema, origin: origin,
                                                  materializedViews: materialized)
        return RedshiftCatalogListing(items: objects, notes: listing.notes)
    }

    /// One table or view as SHOW TABLES lists it (asked for by name with LIKE, then matched exactly); nil when it isn't
    /// there.
    public static func catalogObject(_ ref: RelationalObjectRef, origin: RedshiftObjectOrigin = .local,
                                     session: any RelationalSession) async throws -> RedshiftCatalogObject? {
        try await onSessionDatabase(session) { connection in
            try await lookUp(ref, origin: origin, sql: RedshiftCatalogSQL(session: session), on: connection).object
        }
    }

    /// An object's columns in order, each with its encoding and place in the distribution and sort keys. SHOW
    /// COLUMNS; SVV_ALL_COLUMNS (without encodings or keys), then `pg_attribute` in the database itself, when Redshift
    /// refuses it. A late-binding view's columns come from `pg_get_late_binding_view_cols()` when the others give none.
    public static func columnFacts(of ref: RelationalObjectRef, session: any RelationalSession) async throws -> [RedshiftColumnFacts] {
        let sql = RedshiftCatalogSQL(session: session)
        let read = try await columnRows(of: ref, sql: sql, session: session)
        if read.rows.isEmpty, let lateBinding = try await lateBindingColumns(of: ref, sql: sql, session: session), !lateBinding.isEmpty {
            return lateBinding
        }
        return read.rows.enumerated().map { RedshiftCatalogRows.column($1, index: $0) }
    }

    /// A schema's functions and procedures (or only one of them): SHOW FUNCTIONS and SHOW PROCEDURES;
    /// SVV_REDSHIFT_FUNCTIONS, then `pg_proc` in the database itself, when Redshift refuses them.
    public static func routineList(in schema: String, database: String, functions: Bool = true, procedures: Bool = true,
                                   session: any RelationalSession) async throws -> RedshiftCatalogListing<RelationalRoutine> {
        let sql = RedshiftCatalogSQL(session: session)
        let scope = " FROM SCHEMA " + sql.names(database, schema)
        let commands = (functions ? [("SHOW FUNCTIONS", false)] : []) + (procedures ? [("SHOW PROCEDURES", true)] : [])
        let shown: [(answer: RedshiftCatalogQueries.Answer, procedure: Bool)]? = try await onSessionDatabase(session) { connection in
            do {
                var answers: [(answer: RedshiftCatalogQueries.Answer, procedure: Bool)] = []
                for (command, procedure) in commands {
                    answers.append((try await RedshiftCatalogQueries.answer(command + scope, on: connection), procedure))
                }
                return answers
            } catch let error as RelationalStatementError where RedshiftCatalogQueries.isRefusal(error) {
                return nil
            }
        }
        var routines: [RelationalRoutine]
        var notes: [String] = []
        if let shown {
            routines = shown.flatMap { answer, procedure in
                answer.rows.compactMap { RedshiftCatalogRows.routine($0, procedure: procedure, database: database, schema: schema) }
            }
            notes = shown.flatMap(\.answer.notices).map(RedshiftCatalogQueries.sentence)
        } else {
            let reads = [RedshiftCatalogRead("SELECT * FROM svv_redshift_functions WHERE database_name = " + sql.literal(database) + " AND schema_name = "
                + sql.literal(schema) + " ORDER BY function_name", source: "SVV_REDSHIFT_FUNCTIONS")]
            let local = RedshiftCatalogRead(RedshiftCatalogStatements.catalogRoutines(schema: schema, name: nil, sql: sql), source: "pg_proc")
            let listing = try await firstListing(reads, inDatabase: database, last: local, session: session)
            routines = listing.answer.rows.compactMap { RedshiftCatalogRows.routine($0, procedure: nil, database: database, schema: schema) }
                .filter { $0.kind == .procedure ? procedures : functions }
            notes = listing.notes
        }
        routines.sort { ScalarName.same($0.name, $1.name) ? $0.arguments < $1.arguments : ScalarName.precedes($0.name, $1.name) }
        return RedshiftCatalogListing(items: routines, notes: notes)
    }

    /// The materialized views of a database (or one of its schemas), with their state, from SVV_MV_INFO on a
    /// connection to the database. Regular users see only their own.
    public static func materializedViews(in database: String, schema: String? = nil, session: any RelationalSession) async throws
        -> [RedshiftMaterializedViewInfo] {
        let sql = RedshiftCatalogSQL(session: session)
        let rows = try await session.withConnection(to: database) { connection in
            try await RedshiftCatalogQueries.rows(RedshiftCatalogStatements.materializedViews(database: database, schema: schema, name: nil, sql: sql),
                                                  on: connection)
        }
        return rows.map(RedshiftCatalogRows.materializedView).sorted {
            $0.ref.schema != $1.ref.schema ? ScalarName.precedes($0.ref.schema, $1.ref.schema) : ScalarName.precedes($0.ref.name, $1.ref.name)
        }
    }

    // MARK: Reading on a connection

    /// Runs `body` on a pooled connection to the session's own database, where SHOW reads every database.
    static func onSessionDatabase<T: Sendable>(_ session: any RelationalSession,
                                               _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await session.withConnection(to: session.defaultDatabase, body)
    }

    /// The first of `reads` Redshift answers on the session's own database; when it refuses them all, `last` on a
    /// connection to `database` (a `pg_catalog` read), and when that's refused too, the first refusal.
    static func firstListing(_ reads: [RedshiftCatalogRead], inDatabase database: String, last: RedshiftCatalogRead,
                             session: any RelationalSession) async throws -> RedshiftCatalogRead.Listing {
        do {
            return try await onSessionDatabase(session) { connection in
                try await RedshiftCatalogRead.first(of: reads, on: connection)
            }
        } catch let refusal as RelationalStatementError where RedshiftCatalogQueries.isRefusal(refusal) {
            do {
                let answer = try await session.withConnection(to: database) { connection in
                    try await RedshiftCatalogQueries.answer(last.sql, on: connection)
                }
                var listing = RedshiftCatalogRead.Listing(answer: answer, index: reads.count, notes: [])
                listing.notes = RedshiftCatalogRead.notes(for: listing, reads: reads + [last], refusals: [refusal])
                return listing
            } catch let other as RelationalStatementError where !RedshiftCatalogQueries.isRefusal(other) {
                throw other
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw refusal
            }
        }
    }

    /// One object's SHOW TABLES row, asked for with LIKE and matched exactly; SVV_ALL_TABLES, then `pg_class`, when
    /// Redshift refuses it. `knowsSubtype` is false when the row doesn't say whether a view is late-binding or
    /// materialized (SHOW TABLES' `table_subtype`).
    static func lookUp(_ ref: RelationalObjectRef, origin: RedshiftObjectOrigin, sql: RedshiftCatalogSQL,
                       on connection: any RelationalConnection) async throws -> LookUp {
        let reads = [RedshiftCatalogRead("SHOW TABLES FROM SCHEMA " + sql.names(ref.database, ref.schema) + " " + sql.showLike(ref.name),
                                         source: "SHOW TABLES"),
                     RedshiftCatalogRead("SELECT * FROM svv_all_tables WHERE database_name = " + sql.literal(ref.database) + " AND schema_name = "
                        + sql.literal(ref.schema) + " AND table_name = " + sql.literal(ref.name), source: "SVV_ALL_TABLES")]
        let listing: RedshiftCatalogRead.Listing
        do {
            listing = try await RedshiftCatalogRead.first(of: reads, on: connection)
        } catch let refusal as RelationalStatementError where RedshiftCatalogQueries.isRefusal(refusal) {
            guard ScalarName.same(connection.database, ref.database),
                  let rows = try await RedshiftCatalogQueries.optionalRows(RedshiftCatalogStatements.catalogTables(schema: ref.schema, table: ref.name,
                                                                                                                  sql: sql), on: connection) else {
                return LookUp(object: nil, notices: [], knowsSubtype: false)
            }
            listing = RedshiftCatalogRead.Listing(answer: RedshiftCatalogQueries.Answer(rows: rows, notices: []), index: reads.count, notes: [])
        }
        let object = RedshiftCatalogRows.objects(listing.answer.rows, database: ref.database, schema: ref.schema, origin: origin)
            .first { ScalarName.same($0.ref.name, ref.name) }
        let knowsSubtype = listing.index == 0
            && listing.answer.rows.contains { ScalarName.same($0.name("table_name"), ref.name) && $0.text("table_subtype") != nil }
        return LookUp(object: object, notices: listing.answer.notices, knowsSubtype: knowsSubtype)
    }

    /// What `lookUp` found.
    struct LookUp: Sendable {
        var object: RedshiftCatalogObject?
        var notices: [RelationalMessage]
        var knowsSubtype: Bool
    }

    /// What kind of view an object the shared model calls a view is: late-binding or materialized as SHOW TABLES' subtype
    /// says, else materialized when SVV_MV_INFO in its database lists it; a regular view when neither says more.
    static func viewKind(of ref: RelationalObjectRef, sql: RedshiftCatalogSQL, session: any RelationalSession) async throws -> RedshiftObjectKind {
        let found = try await onSessionDatabase(session) { connection in
            try await lookUp(ref, origin: .local, sql: sql, on: connection)
        }
        if let object = found.object, found.knowsSubtype { return object.kind }
        let listed = try await session.withConnection(to: ref.database) { connection in
            try await RedshiftCatalogQueries.optionalRows(RedshiftCatalogStatements.materializedViews(database: ref.database, schema: ref.schema,
                                                                                                     name: ref.name, sql: sql), on: connection)
        }
        if let listed, !listed.isEmpty { return .materializedView }
        return found.object?.kind ?? .view
    }

    /// An object's column rows: SHOW COLUMNS; SVV_ALL_COLUMNS, then `pg_attribute` in the object's database, when
    /// Redshift refuses it. A refusal of all three throws the first.
    static func columnRows(of ref: RelationalObjectRef, sql: RedshiftCatalogSQL, session: any RelationalSession) async throws -> ColumnRead {
        let reads = [RedshiftCatalogRead("SHOW COLUMNS FROM TABLE " + sql.threePart(ref), source: "SHOW COLUMNS"),
                     RedshiftCatalogRead("SELECT * FROM svv_all_columns WHERE database_name = " + sql.literal(ref.database) + " AND schema_name = "
                        + sql.literal(ref.schema) + " AND table_name = " + sql.literal(ref.name) + " ORDER BY ordinal_position", source: "SVV_ALL_COLUMNS")]
        let local = RedshiftCatalogRead(RedshiftCatalogStatements.catalogColumns(schema: ref.schema, table: ref.name, sql: sql), source: "pg_attribute")
        let listing = try await firstListing(reads, inDatabase: ref.database, last: local, session: session)
        return ColumnRead(rows: listing.answer.rows, isShown: listing.index == 0, notes: listing.notes)
    }

    /// An object's column rows, and whether SHOW COLUMNS gave them (with encodings and keys).
    struct ColumnRead: Sendable {
        var rows: [RedshiftCatalogRow]
        var isShown: Bool
        var notes: [String]
    }

    /// A late-binding view's columns from `pg_get_late_binding_view_cols()` on a connection to its database; nil when
    /// Redshift refuses it.
    static func lateBindingColumns(of ref: RelationalObjectRef, sql: RedshiftCatalogSQL, session: any RelationalSession) async throws
        -> [RedshiftColumnFacts]? {
        let statement = "SELECT * FROM pg_get_late_binding_view_cols() cols(view_schema name, view_name name, col_name name, col_type varchar, col_num int)"
            + " WHERE view_schema = " + sql.literal(ref.schema) + " AND view_name = " + sql.literal(ref.name) + " ORDER BY col_num"
        do {
            let rows = try await session.withConnection(to: ref.database) { connection in
                try await RedshiftCatalogQueries.optionalRows(statement, on: connection)
            }
            return rows.map { $0.enumerated().map { RedshiftCatalogRows.column($1, index: $0) } }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }
}

/// A list the catalog read, with what Redshift said while reading it.
public struct RedshiftCatalogListing<Item: Hashable & Sendable>: Hashable, Sendable {
    public var items: [Item]
    /// Sentences to show beside the list: the warnings Redshift sent (a datashare it couldn't read), and how the list
    /// was read when SHOW couldn't list it.
    public var notes: [String]

    public init(items: [Item], notes: [String] = []) {
        self.items = items
        self.notes = notes
    }
}

/// One way of reading a list, and what to call it in a note.
struct RedshiftCatalogRead: Sendable {
    var sql: String
    /// "SHOW TABLES", "SVV_ALL_TABLES".
    var source: String

    init(_ sql: String, source: String) {
        self.sql = sql
        self.source = source
    }

    /// The answer of the read that worked, which one it was, and the notes to show.
    struct Listing: Sendable {
        var answer: RedshiftCatalogQueries.Answer
        var index: Int
        var notes: [String]
    }

    /// The first of the reads Redshift answers, with its notes; the first refusal when it answers none. With
    /// `firstRefused`, the first read was refused already (a moment ago, for the session's own list) and isn't sent.
    static func first(of reads: [RedshiftCatalogRead], on connection: any RelationalConnection, firstRefused: RelationalStatementError? = nil)
        async throws -> Listing {
        let skipped = firstRefused == nil ? 0 : 1
        let found = try await RedshiftCatalogQueries.firstAnswer(reads.dropFirst(skipped).map(\.sql), on: connection,
                                                                 refused: firstRefused.map { [$0] } ?? [])
        return listing(found.answer, index: found.index + skipped, reads: reads, refusals: found.refusals)
    }

    /// The listing of `reads`' answer at `index`, with its notes.
    static func listing(_ answer: RedshiftCatalogQueries.Answer, index: Int, reads: [RedshiftCatalogRead], refusals: [RelationalStatementError])
        -> Listing {
        var listing = Listing(answer: answer, index: index, notes: [])
        listing.notes = notes(for: listing, reads: reads, refusals: refusals)
        return listing
    }

    /// Redshift's warnings, after a sentence saying the list came from somewhere else when SHOW refused to list more
    /// than 10,000 rows.
    static func notes(for listing: Listing, reads: [RedshiftCatalogRead], refusals: [RelationalStatementError]) -> [String] {
        var notes = listing.answer.notices.map(RedshiftCatalogQueries.sentence)
        if listing.index > 0, listing.index < reads.count, let first = refusals.first, RedshiftCatalogQueries.isRowLimit(first) {
            notes.insert("\(reads[0].source) lists at most 10,000 rows, so this list was read from \(reads[listing.index].source).", at: 0)
        }
        return notes
    }
}

/// Why the catalog couldn't read or write something out, in a sentence.
public struct RedshiftCatalogError: LocalizedError, Hashable, Sendable {
    public var message: String

    public init(message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }

    static func missing(_ ref: RelationalObjectRef) -> RedshiftCatalogError {
        RedshiftCatalogError(message: "There’s no table or view “\(ref.displayName)” in database “\(ref.database)”.")
    }

    static func unsupported(_ target: RelationalDefinitionTarget) -> RedshiftCatalogError {
        RedshiftCatalogError(message: "Amazon Redshift doesn’t write out “\(target.name)” as SQL.")
    }
}
