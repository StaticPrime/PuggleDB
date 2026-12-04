#if DEBUG
import Foundation
import os
import PuggleDBKit

/// A made-up SQL Server for the main self-test and SQL Server windows' screenshots (`-DBWindowKind sqlserver -DBConnect
/// …`), answered from memory: SQL Server 2022 Developer Edition (or, for an Azure SQL Database connection, Azure SQL
/// Database) holding a pet shop's databases.
///
/// Its dialect is SQL Server's (`SQLServerDialect`), except that the catalog, the explorer tree and scripts come from
/// canned data, and its connections answer the SQL they're sent from canned runs, by the SQL's exact text: it parses no
/// T-SQL. The canned data is `SampleSQLServerData`'s, which each area adds to in its own file
/// (`App/SampleSQLServer+<Area>.swift`, a `SampleSQLServerCanned`). Everything sent is recorded (`recorder`), so checks
/// can see the SQL a sheet ran. A connection to `unreachableHost` fails as an unreachable server does.
nonisolated enum SampleSQLServer {
    /// A host the sample server refuses, to see a connection fail.
    static let unreachableHost = "unreachable.example"

    /// What connecting to `unreachableHost` says.
    static let unreachableMessage = "Couldn’t connect to \(unreachableHost): the server couldn’t be reached."

    /// A host whose made-up server has a binary collation and also `twinDatabases`, for the self-test's checks of names
    /// written two ways; the other hosts' servers are as they were.
    static let twinsHost = "twins.example"

    /// The collation of `twinsHost`'s server, which tells names apart scalar by scalar.
    static let twinsCollation = "Latin1_General_100_BIN2"

    /// Whether a made-up server compares names and text scalar by scalar, as a binary collation does: `twinsHost`'s.
    /// The others compare them without case, which takes names written two ways for one.
    static func comparesByScalars(_ server: SQLServerServerInfo?) -> Bool {
        server?.collation == twinsCollation
    }

    /// Two databases whose names differ only in how an accent is written (`é` as one scalar, and `e` with U+0301), which
    /// a binary collation keeps apart, on `twinsHost`'s server; the second's owner is another, so the two can be told
    /// apart.
    static let twinDatabases: [RelationalDatabase] = [
        RelationalDatabase(name: "puggledb_t_caf\u{E9}", owner: "pug", state: "ONLINE", sizeBytes: 8_388_608),
        RelationalDatabase(name: "puggledb_t_cafe\u{301}", owner: "ann", state: "ONLINE", sizeBytes: 8_388_608),
    ]

    /// The connector sample runs use, for SQL Server and Azure SQL Database connections.
    static var connector: any RelationalConnecting { SampleSQLServerConnector() }

    /// Every request any sample connection was sent, in order.
    static let recorder = SampleSQLServerRecorder()

    /// A sample connection to the made-up server: a SQL Server login, `pug`.
    static func connection(_ name: String, database: String = "pugshop", kind: DatabaseKind = .sqlServer, color: ConnectionColor = .yellow,
                           host: String = "localhost", port: Int? = nil, environment: SQLServerEnvironment = .unspecified, isReadOnly: Bool = false,
                           showsAllDatabases: Bool = true) -> SavedConnection {
        SavedConnection(sqlServer: SQLServerProfile(name: name, color: color, kind: kind, host: host, port: port, database: database,
                                                    showsAllDatabases: showsAllDatabases, authentication: .sqlLogin(user: "pug"),
                                                    trustServerCertificate: true, environment: environment, isReadOnly: isReadOnly))
    }

    /// What the made-up server says about itself: SQL Server 2022 on Linux (under a binary collation on `twinsHost`), or
    /// Azure SQL Database for an Azure SQL Database connection.
    static func serverInfo(for profile: SQLServerProfile) -> SQLServerServerInfo {
        let login = if case .sqlLogin(let user) = profile.authentication, !user.isEmpty { user } else { "pug" }
        if profile.kind == .azureSQL {
            return SQLServerServerInfo(serverName: "pugshop-sample", productVersion: "12.0.2000.8", majorVersion: 12, productLevel: "RTM",
                                       edition: "SQL Azure", engineEdition: .sqlDatabase, collation: "SQL_Latin1_General_CP1_CI_AS", login: login,
                                       defaultDatabase: profile.database.isEmpty ? "master" : profile.database, tdsVersion: "7.4", isEncrypted: true,
                                       hostPlatform: "Windows")
        }
        return SQLServerServerInfo(serverName: "PUGSHOP-SQL", productVersion: "16.0.4135.4", majorVersion: 16, productLevel: "RTM", updateLevel: "CU28",
                                   edition: "Developer Edition (64-bit)", engineEdition: .enterprise,
                                   collation: profile.host == twinsHost ? twinsCollation : "SQL_Latin1_General_CP1_CI_AS",
                                   login: login, defaultDatabase: "master", tdsVersion: "7.4", isEncrypted: true, hostPlatform: "Linux")
    }
}

/// One thing a sample connection was asked to run: a batch, or a procedure call.
nonisolated struct SampleSQLServerRequest: Sendable {
    /// The SQL as sent (empty for a procedure call).
    var sql: String
    var parameters: [RelationalParameter]
    /// The procedure called ("dbo.usp_PlaceOrder"), for a call.
    var procedure: String?
    var procedureParameters: [SQLServerParameter]
    /// The database the connection was in.
    var database: String
    /// The connection's session ID.
    var processID: Int
    /// What the server says about itself (SQL Server 2022, or Azure SQL Database).
    var server: SQLServerServerInfo

    /// The SQL as the canned runs keep it: without case, and with every run of white space as one space.
    var key: String { SampleSQLServerData.key(procedure ?? sql) }
}

/// The requests sample connections were sent, for checks ("the Back Up sheet ran BACKUP DATABASE…").
nonisolated final class SampleSQLServerRecorder: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [SampleSQLServerRequest]())

    /// Every request since the last `clear()`, in order.
    var requests: [SampleSQLServerRequest] { state.withLock { $0 } }

    /// The SQL of every batch since the last `clear()`, in order.
    var sentSQL: [String] { requests.filter { $0.procedure == nil }.map(\.sql) }

    func record(_ request: SampleSQLServerRequest) {
        state.withLock { $0.append(request) }
    }

    func clear() {
        state.withLock { $0.removeAll() }
    }
}

// MARK: Connecting

/// Connects to the sample server (after a moment, as a server would), unless the host is `unreachableHost`.
nonisolated private struct SampleSQLServerConnector: RelationalConnecting {
    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        progress(ConnectionTestStep(kind: .connecting, outcome: .running, detail: ""))
        let session: any RelationalSession
        do {
            session = try await connect(saved, secrets: secrets)
        } catch {
            progress(ConnectionTestStep(kind: .connecting, outcome: .failed, detail: (error as? LocalizedError)?.errorDescription ?? "\(error)"))
            throw error
        }
        progress(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Encrypted with TLS 1.2"))
        progress(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as \(session.user)"))
        progress(ConnectionTestStep(kind: .serverVersion, outcome: .succeeded, detail: session.serverDescription))
        let databases = try await session.databases().map(\.name)
        progress(ConnectionTestStep(kind: .listingDatabases, outcome: .succeeded, detail: "\(databases.count) databases"))
        await session.disconnect()
        return RelationalTestResult(serverDescription: session.serverDescription, tlsVersion: "TLS 1.2", databases: databases)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await Task.sleep(for: .milliseconds(60))
        guard let profile = saved.sqlServer else {
            throw DatabaseError.configuration(message: "“\(saved.displayName)” isn’t a SQL Server or Azure SQL Database connection.")
        }
        guard profile.host != SampleSQLServer.unreachableHost else { throw DatabaseError.connection(message: SampleSQLServer.unreachableMessage) }
        return SampleSQLServerSession(profile: profile)
    }
}

/// A session on the sample server: its databases, connections that answer from canned runs, and a dialect whose
/// catalog and explorer are canned.
nonisolated final class SampleSQLServerSession: SQLServerSession {
    let profile: SQLServerProfile
    let server: SQLServerServerInfo
    private let nextProcessID = OSAllocatedUnfairLock(initialState: 51)

    init(profile: SQLServerProfile) {
        self.profile = profile
        server = SampleSQLServer.serverInfo(for: profile)
    }

    var kind: DatabaseKind { profile.kind }
    var dialect: any RelationalDialect { SampleSQLServerDialect(server: server) }
    var serverDescription: String { server.serverDescription }
    var serverVersion: String { server.productVersion }
    var user: String { server.login }
    var isReadOnly: Bool { profile.isReadOnly }
    var defaultDatabase: String { profile.database.isEmpty ? server.defaultDatabase : profile.database }

    func databases() async throws -> [RelationalDatabase] {
        let databases = SampleSQLServerData.merged.databases(azure: server.isAzureSQLDatabase)
        return profile.host == SampleSQLServer.twinsHost ? databases + SampleSQLServer.twinDatabases : databases
    }

    func withConnection<T: Sendable>(to database: String, _ body: @concurrent @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        let connection = makeConnection(database: database)
        defer { Task { await connection.close() } }
        return try await body(connection)
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        makeConnection(database: database)
    }

    func openConnection(database: String?) async throws -> any SQLServerConnection {
        makeConnection(database: database ?? defaultDatabase)
    }

    func disconnect() async {}

    private func makeConnection(database: String) -> SampleSQLServerConnection {
        let id = nextProcessID.withLock { id in
            defer { id += 1 }
            return id
        }
        return SampleSQLServerConnection(database: database, processID: id, server: server)
    }
}

/// A connection on the sample server: it answers each batch from the canned runs (`SampleSQLServerData.answer`),
/// follows `USE` and transactions through the events it sends, and records what it was sent.
nonisolated final class SampleSQLServerConnection: SQLServerConnection {
    let database: String
    let processID: Int
    /// What the server says about itself.
    let server: SQLServerServerInfo

    private struct State {
        var currentDatabase: String
        var transactionStatus: RelationalTransactionStatus = .idle
        var messageHandler: (@Sendable (RelationalMessage) -> Void)?
        var running: Task<Void, Never>?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(database: String, processID: Int, server: SQLServerServerInfo) {
        self.database = database
        self.processID = processID
        self.server = server
        state = OSAllocatedUnfairLock(initialState: State(currentDatabase: database))
    }

    var transactionStatus: RelationalTransactionStatus {
        get async { state.withLock { $0.transactionStatus } }
    }

    var currentDatabase: String {
        get async { state.withLock { $0.currentDatabase } }
    }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let request = SampleSQLServerRequest(sql: sql, parameters: parameters, procedure: nil, procedureParameters: [],
                                             database: state.withLock { $0.currentDatabase }, processID: processID, server: server)
        return answer(request, options: options)
    }

    func callProcedure(_ name: String, parameters: [SQLServerParameter], options: RelationalExecuteOptions)
        -> AsyncThrowingStream<RelationalEvent, any Error> {
        let request = SampleSQLServerRequest(sql: "", parameters: [], procedure: name, procedureParameters: parameters,
                                             database: state.withLock { $0.currentDatabase }, processID: processID, server: server)
        return answer(request, options: options)
    }

    func bulkLoad(into table: RelationalObjectRef, columns: [SQLServerBulkColumn], rows: AsyncThrowingStream<[RelationalRow], any Error>,
                  options: SQLServerBulkLoadOptions) async throws -> Int {
        SampleSQLServer.recorder.record(SampleSQLServerRequest(sql: "INSERT BULK " + table.displayName, parameters: [], procedure: nil,
                                                               procedureParameters: [], database: table.database, processID: processID, server: server))
        var count = 0
        for try await batch in rows { count += batch.count }
        return count
    }

    func apply(_ options: SQLServerSessionOptions) async throws {
        SampleSQLServer.recorder.record(SampleSQLServerRequest(sql: options.setStatements.joined(separator: "\n"), parameters: [], procedure: nil,
                                                               procedureParameters: [], database: database, processID: processID, server: server))
    }

    func reset() async throws {
        state.withLock {
            $0.currentDatabase = database
            $0.transactionStatus = .idle
        }
    }

    func cancel() async {
        let running = state.withLock { $0.running }
        running?.cancel()
    }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        state.withLock { $0.messageHandler = handler }
    }

    func close() async {
        let running = state.withLock { $0.running }
        running?.cancel()
    }

    /// Records a request, then sends its canned answer (after its delay, if it has one), following what it changes.
    /// `maxRows` keeps that many rows of each result, and the result's count says how many there were.
    private func answer(_ request: SampleSQLServerRequest, options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        SampleSQLServer.recorder.record(request)
        let (events, delay) = SampleSQLServerData.merged.answer(to: request)
        let (stream, continuation) = AsyncThrowingStream<RelationalEvent, any Error>.makeStream()
        let task = Task { [state] in
            do {
                if let delay { try await Task.sleep(for: delay) }
                var sentRows = 0
                for event in events {
                    try Task.checkCancellation()
                    var sent = event
                    switch event {
                    case .columns:
                        sentRows = 0
                    case .rows(let batch):
                        guard let maxRows = options.maxRows else { break }
                        let room = max(0, maxRows - sentRows)
                        sent = .rows(RelationalRowBatch(rows: Array(batch.rows.prefix(room)), truncatedCells: batch.truncatedCells))
                        sentRows += min(room, batch.rows.count)
                    case .message(let message):
                        state.withLock { $0.messageHandler }?(message)
                    case .transactionStatus(let status):
                        state.withLock { $0.transactionStatus = status }
                    case .databaseChanged(let name):
                        state.withLock { $0.currentDatabase = name }
                    case .resultEnded, .rowsAffected, .returnStatus, .outputParameters:
                        break
                    }
                    continuation.yield(sent)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: CancellationError())
            }
        }
        state.withLock { $0.running = task }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}

// MARK: The dialect

/// SQL Server's dialect for the sample server: everything SQL Server's own does (`SQLServerDialect`), except the catalog,
/// the explorer tree and scripts, which come from the canned data, since the sample server can't answer the catalog's
/// queries.
nonisolated struct SampleSQLServerDialect: RelationalDialect, RelationalScripting, SQLServerServerDescribing {
    let base: SQLServerDialect

    init(server: SQLServerServerInfo) {
        base = SQLServerDialect(server: server)
    }

    /// The made-up server, whose collation says how its databases' names compare.
    var server: SQLServerServerInfo? { base.server }

    var kind: DatabaseKind { base.kind }
    var values: any RelationalValueSemantics { base.values }
    var catalog: any RelationalCatalogReader { SampleSQLServerCatalog(exact: SampleSQLServer.comparesByScalars(base.server)) }
    var explorer: any RelationalExplorerTree { SampleSQLServerExplorerTree(server: base.server) }
    var capabilities: RelationalCapabilities { base.capabilities }

    // MARK: Syntax

    func quoteIdentifier(_ name: String) -> String { base.quoteIdentifier(name) }
    func qualifiedName(_ object: RelationalObjectRef) -> String { base.qualifiedName(object) }
    func stringLiteral(_ text: String) -> String { base.stringLiteral(text) }
    func typedLiteral(_ text: String?, type: RelationalColumnType) -> String { base.typedLiteral(text, type: type) }
    func tokens(in text: String) -> [RelationalToken] { base.tokens(in: text) }
    func statements(in script: String) -> [SQLStatement] { base.statements(in: script) }
    func statement(at location: Int, in script: String) -> SQLStatement? { base.statement(at: location, in: script) }
    func batches(in script: String) throws -> [RelationalBatch] { try base.batches(in: script) }
    func batch(at location: Int, in script: String) -> RelationalBatch? { base.batch(at: location, in: script) }
    func parameterNames(in sql: String) -> [String] { base.parameterNames(in: sql) }
    func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) { base.prepare(sql, values: values) }
    func changesData(_ sql: String) -> Bool { base.changesData(sql) }
    func readOnlyRefusal(_ sql: String) -> String? { base.readOnlyRefusal(sql) }
    func format(_ sql: String) -> String { base.format(sql) }
    func clauseProblem(in text: String) -> (message: String, range: NSRange)? { base.clauseProblem(in: text) }

    func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog)
        -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        base.completions(in: text, cursor: cursor, catalog: catalog)
    }

    // MARK: Query writing

    var conditionOperators: [RelationalConditionOperator] { base.conditionOperators }
    func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String {
        base.pageSQL(query, offset: offset, limit: limit, identity: identity)
    }
    func countSQL(_ query: RelationalTableQuery) -> String { base.countSQL(query) }
    func selectSQL(_ query: RelationalTableQuery) -> String { base.selectSQL(query) }
    func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String { base.whereClause(root, types: types) }
    func orderByClause(_ sort: [RelationalSortColumn]) -> String { base.orderByClause(sort) }
    func selectList(_ columns: [RelationalSelectColumn]) -> [String] { base.selectList(columns) }
    func readConditions(_ whereClause: String) -> RelationalConditionGroup { base.readConditions(whereClause) }
    func readSort(_ orderBy: String) -> [RelationalSortColumn] { base.readSort(orderBy) }

    func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        try base.rowChangeStatements(changes, table: table, literals: literals)
    }

    func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        base.insertStatements(into: table, columns: columns, rows: rows, rowsPerStatement: rowsPerStatement)
    }

    var transactionVerbs: (begin: String, commit: String, rollback: String) { base.transactionVerbs }

    // MARK: Plans

    func explainScript(for sql: String, analyze: Bool) -> [String] { base.explainScript(for: sql, analyze: analyze) }
    func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan { try base.plan(from: results, analyze: analyze) }

    // MARK: Structure

    var ddlOptions: RelationalDDLOptions { base.ddlOptions }
    func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String] {
        base.createTable(object, columns: columns, comment: comment)
    }
    func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef) -> [String] { base.addColumn(column, to: object) }
    func alterColumn(_ column: RelationalColumnInfo, to edit: RelationalColumnDraft, in details: RelationalTableDetails) -> [String] {
        base.alterColumn(column, to: edit, in: details)
    }
    func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String] { base.dropColumn(name, from: object, cascade: cascade) }
    func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String] { base.createIndex(index, on: object) }
    func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String] {
        base.addConstraint(constraint, to: object)
    }
    func drop(_ item: RelationalDropTarget, cascade: Bool) -> [String] { base.drop(item, cascade: cascade) }
    func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String) -> [String] { base.rename(object, kind: kind, to: name) }
    func truncate(_ objects: [RelationalObjectRef], options: Set<String>) -> [String] { base.truncate(objects, options: options) }
    func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String] { base.setComment(text, on: target) }
    func createSchema(_ name: String, owner: String) -> [String] { base.createSchema(name, owner: owner) }
    func createDatabase(_ name: String, options: [String: String]) -> [String] { base.createDatabase(name, options: options) }
    func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan { base.plan(edits, for: table) }

    // MARK: Scripting, from the canned scripts and definitions

    func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] { base.scriptKinds(for: target) }

    func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                session: any RelationalSession) async throws -> String {
        SampleSQLServerData.merged.script(kind, for: target)
    }

    func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                       progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        targets.map { SampleSQLServerData.merged.script(.create, for: $0) }.joined(separator: "GO\n\n")
    }

    func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        RelationalDependencies(note: "References made in dynamic SQL aren’t found.")
    }
}

// MARK: The catalog and the explorer

/// The sample server's catalog, from the canned data.
nonisolated struct SampleSQLServerCatalog: RelationalCatalogReader {
    /// Names are compared scalar by scalar, as a binary collation compares them (`SampleSQLServer.twinsHost`'s server),
    /// rather than without case: of two databases whose names differ only in how an accent is written, only the one
    /// that holds an object lists it.
    var exact = false

    private var data: SampleSQLServerData { SampleSQLServerData.merged }

    /// Whether two names are one on this server.
    private func same(_ lhs: String, _ rhs: String) -> Bool {
        exact ? ScalarName.same(lhs, rhs) : lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    var folders: [RelationalObjectFolder] {
        [
            RelationalObjectFolder(id: "tables", title: "Tables", symbol: "tablecells", kinds: [.table, .partitionedTable]),
            RelationalObjectFolder(id: "views", title: "Views", symbol: "eye", kinds: [.view]),
            RelationalObjectFolder(id: "synonyms", title: "Synonyms", symbol: "arrow.triangle.turn.up.right.diamond", kinds: [.synonym]),
            RelationalObjectFolder(id: "sequences", title: "Sequences", symbol: "number", kinds: [.sequence]),
            RelationalObjectFolder(id: "functions", title: "Functions", symbol: "function", holdsRoutines: true),
            RelationalObjectFolder(id: "procedures", title: "Stored Procedures", symbol: "gearshape", holdsRoutines: true),
        ]
    }

    func schemas(in database: String, session: any RelationalSession) async throws -> [RelationalSchema] {
        data.schemas[database.lowercased()] ?? []
    }

    func objects(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        data.objects.filter { same($0.ref.database, database) && same($0.ref.schema, schema) }
            .sorted { $0.ref.name.localizedStandardCompare($1.ref.name) == .orderedAscending }
    }

    func allObjects(in database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        data.objects.filter { same($0.ref.database, database) }
    }

    func columns(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalColumnInfo] {
        try data.details(of: object, exact: exact).columns
    }

    func columnsByObject(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObjectRef: [RelationalColumnInfo]] {
        var columns: [RelationalObjectRef: [RelationalColumnInfo]] = [:]
        for details in data.details.values where same(details.object.ref.database, database) && same(details.object.ref.schema, schema) {
            columns[RelationalObjectRef(database: database, schema: schema, name: details.object.ref.name)] = details.columns
        }
        return columns
    }

    func details(of object: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalTableDetails {
        try data.details(of: object, exact: exact)
    }

    func routines(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalRoutine] {
        data.routines.filter { same($0.database, database) && same($0.schema, schema) }
    }

    func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String {
        data.script(.create, for: target)
    }

    func exactRowCount(of object: RelationalObjectRef, session: any RelationalSession, timeout: Duration) async throws -> Int64 {
        if let rows = data.rows[object] { return Int64(rows.count) }
        let estimated = try data.details(of: object, exact: exact).object.estimatedRows
        return max(estimated, 0)
    }
}

/// The sample server's explorer tree, from the canned data: databases (the system's in a folder of their own) with
/// their tables, views, programmability and security, then the server's security, objects, management and SQL Server
/// Agent. An Azure SQL Database server has only its databases and security.
nonisolated struct SampleSQLServerExplorerTree: RelationalExplorerTree {
    let server: SQLServerServerInfo?

    func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        SampleSQLServerData.merged.children(of: "", azure: server?.isAzureSQLDatabase == true)
    }

    func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        SampleSQLServerData.merged.children(of: node.id, azure: server?.isAzureSQLDatabase == true)
    }

    func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] {
        Array(SampleSQLServerData.merged.allNodes(azure: server?.isAzureSQLDatabase == true)
            .filter { $0.title.localizedCaseInsensitiveContains(text) }.prefix(limit))
    }
}
#endif
