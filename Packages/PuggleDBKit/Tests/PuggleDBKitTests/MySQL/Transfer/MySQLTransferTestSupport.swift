import Foundation
@testable import PuggleDBKit

// Shared by the MySQL transfer suites; add to it rather than writing another.

// MARK: The dialect

/// Scripts the test dialect returns for `script(.create, …)`, by the target’s name.
final class MySQLTestScripts: @unchecked Sendable {
    // Unchecked: everything is only touched under `lock`.
    private let lock = NSLock()
    private var scripts: [String: String] = [:]
    private var asked: [RelationalDefinitionTarget] = []

    func set(_ script: String, for name: String) {
        lock.withLock { scripts[name] = script }
    }

    /// The targets scripted, in order.
    var targets: [RelationalDefinitionTarget] { lock.withLock { asked } }

    func script(for target: RelationalDefinitionTarget) -> String {
        lock.withLock {
            asked.append(target)
            return scripts[target.name] ?? ""
        }
    }
}

/// A small MySQL-flavored dialect for the transfer tests: backtick names, `'…'` literals, MySQL’s own DELIMITER-aware
/// splitter (resuming its state across a file’s pieces), multi-row INSERTs, plain DDL, a catalog the test fills in,
/// scripts the test sets, and MySQL’s own transfer conformances forwarded as `MySQLDialect` has them.
struct MySQLTransferTestDialect: RelationalDialect, RelationalScripting, RelationalTransferDialect, RelationalBulkLoading, RelationalBulkLoadChecking,
    RelationalKindImporting, RelationalKindDumping, RelationalKindCopying, RelationalResumableBatches {
    var kind: DatabaseKind = .auroraMySQL
    var server: MySQLServerInfo? = MySQLServerInfo(versionString: "8.0.42", localInfile: true)
    var capabilities: RelationalCapabilities = [.bulkLoad, .autoIncrementColumns, .switchesDatabases, .crossDatabaseQueries]
    var tables = TransferTestCatalog()
    var scripts = MySQLTestScripts()

    var values: any RelationalValueSemantics { TransferTestValues() }
    var catalog: any RelationalCatalogReader { tables }
    var explorer: any RelationalExplorerTree { TransferTestExplorer() }

    // MARK: Syntax

    func quoteIdentifier(_ name: String) -> String { MySQLTransferSQL.quote(name) }

    func qualifiedName(_ object: RelationalObjectRef) -> String { MySQLTransferSQL.qualifiedName(object) }

    func stringLiteral(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''") + "'"
    }

    func typedLiteral(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "NULL" }
        switch type.category {
        case .integer, .decimal, .floatingPoint: return MySQLTransferSQL.isNumber(text) ? text : stringLiteral(text)
        case .boolean: return MySQLLoadDataPlan.booleanDigit(text) ?? stringLiteral(text)
        case .binary: return text.count > 2 && text.lowercased().hasPrefix("0x") ? text : "X''"
        case .bitString: return "b'" + MySQLLoadDataPlan.binaryDigits(of: text) + "'"
        default: return stringLiteral(text)
        }
    }

    func tokens(in text: String) -> [RelationalToken] { [] }

    func statements(in script: String) -> [SQLStatement] {
        MySQLDialect(server: server).statements(in: script)
    }

    func statement(at location: Int, in script: String) -> SQLStatement? { nil }

    func batches(in script: String) throws -> [RelationalBatch] {
        try MySQLDialect(server: server).batches(in: script)
    }

    func batches(in script: String, startingIn state: String?) throws -> [(batch: RelationalBatch, state: String?)] {
        try MySQLDialect(server: server).batches(in: script, startingIn: state)
    }

    func batch(at location: Int, in script: String) -> RelationalBatch? { nil }
    func parameterNames(in sql: String) -> [String] { [] }
    func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) { (sql, []) }
    func changesData(_ sql: String) -> Bool { readOnlyRefusal(sql) != nil }

    func readOnlyRefusal(_ sql: String) -> String? {
        let verb = MySQLTransferSQL.firstWord(of: sql)
        guard ["INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "TRUNCATE", "REPLACE", "LOAD"].contains(verb) else { return nil }
        return "This connection is read-only, so it can’t run \(verb)."
    }

    func format(_ sql: String) -> String { sql }
    func clauseProblem(in text: String) -> (message: String, range: NSRange)? { nil }

    func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        (ShellCompletions(range: NSRange(location: cursor, length: 0), items: []), [])
    }

    // MARK: Query writing

    var conditionOperators: [RelationalConditionOperator] { [] }

    func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String { selectSQL(query) + " LIMIT \(limit) OFFSET \(offset)" }

    func countSQL(_ query: RelationalTableQuery) -> String {
        "SELECT COUNT(*) FROM " + qualifiedName(query.object) + (query.whereClause.isEmpty ? "" : " WHERE " + query.whereClause)
    }

    func selectSQL(_ query: RelationalTableQuery) -> String {
        "SELECT " + (query.columns.isEmpty ? "*" : query.columns.joined(separator: ", ")) + " FROM " + qualifiedName(query.object)
            + (query.whereClause.isEmpty ? "" : " WHERE " + query.whereClause) + (query.orderBy.isEmpty ? "" : " ORDER BY " + query.orderBy)
    }

    func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String { "" }
    func orderByClause(_ sort: [RelationalSortColumn]) -> String { "" }
    func selectList(_ columns: [RelationalSelectColumn]) -> [String] { [] }
    func readConditions(_ whereClause: String) -> RelationalConditionGroup { RelationalConditionGroup() }
    func readSort(_ orderBy: String) -> [RelationalSortColumn] { [] }

    func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws -> [(sql: String, parameters: [RelationalParameter])] { [] }

    /// `INSERT INTO `db`.`t` (`a`, `b`) VALUES (…), (…)`, `rowsPerStatement` rows each.
    func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        let size = max(rowsPerStatement, 1)
        let prefix = "INSERT INTO " + qualifiedName(table) + " (" + columns.map { quoteIdentifier($0.name) }.joined(separator: ", ") + ") VALUES "
        return stride(from: 0, to: rows.count, by: size).map { start in
            prefix + rows[start..<min(start + size, rows.count)].map { row in
                "(" + columns.indices.map { typedLiteral($0 < row.count ? row[$0] : nil, type: columns[$0].type) }.joined(separator: ", ") + ")"
            }.joined(separator: ", ")
        }
    }

    var transactionVerbs: (begin: String, commit: String, rollback: String) { ("START TRANSACTION", "COMMIT", "ROLLBACK") }

    // MARK: Plans

    func explainScript(for sql: String, analyze: Bool) -> [String] { [] }
    func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan { RelationalPlan(statements: []) }

    // MARK: Structure

    var ddlOptions: RelationalDDLOptions { RelationalDDLOptions(maxIdentifierLength: 64) }

    func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String] {
        ["CREATE TABLE " + qualifiedName(object) + " (" + columns.map { quoteIdentifier($0.name) + " " + $0.type + ($0.isNullable ? "" : " NOT NULL") }.joined(separator: ", ") + ")"]
    }

    func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef) -> [String] { [] }

    func alterColumn(_ column: RelationalColumnInfo, to edit: RelationalColumnDraft, in details: RelationalTableDetails) -> [String] {
        ["ALTER TABLE " + qualifiedName(details.object.ref) + " MODIFY " + quoteIdentifier(edit.name) + " " + edit.type]
    }

    func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String] { [] }
    func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String] { [] }
    func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String] { [] }

    func drop(_ item: RelationalDropTarget, cascade: Bool) -> [String] {
        if case .object(let ref, _) = item { return ["DROP TABLE " + qualifiedName(ref)] }
        return []
    }

    func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String) -> [String] { [] }
    func truncate(_ objects: [RelationalObjectRef], options: Set<String>) -> [String] { objects.map { "TRUNCATE TABLE " + qualifiedName($0) } }
    func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String] { [] }
    func createSchema(_ name: String, owner: String) -> [String] { [] }
    func createDatabase(_ name: String, options: [String: String]) -> [String] { ["CREATE DATABASE " + quoteIdentifier(name)] }
    func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan { RelationalChangePlan() }

    // MARK: Scripting

    func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] { [.create] }

    func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions, session: any RelationalSession) async throws -> String {
        scripts.script(for: target)
    }

    /// Each target's script from `scripts`, a line apart.
    func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                       progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        targets.map { scripts.script(for: $0) }.joined(separator: "\n")
    }

    func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies { RelationalDependencies() }

    // MARK: MySQL’s transfers, as MySQLDialect has them

    func transferIdentityInsert(for table: RelationalObjectRef) -> (enable: [String], disable: [String]) {
        MySQLDialect(server: server).transferIdentityInsert(for: table)
    }

    func transferTypeName(for guess: RelationalImportGuess) -> String { MySQLTransferTypes.name(for: guess) }
    var transferFractionDigits: Int { 6 }
    var transferBatchSeparator: String? { nil }
    func transferIdentitySQL(for object: RelationalObjectRef) -> String? { MySQLTransferTypes.identitySQL(for: object, server: server) }
    func transferIsLockWait(_ error: any Error) -> Bool { MySQLDialect(server: server).transferIsLockWait(error) }

    func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
              on connection: any RelationalConnection) async throws -> Int {
        try await MySQLBulkLoader(anyDialect: self).load(rows, into: table, columns: columns, on: connection)
    }

    func bulkLoadRefusal(for columns: [RelationalColumnInfo]) -> String? { MySQLBulkLoader.refusal(for: columns) }

    func importing(_ job: RelationalImportJob, session: any RelationalSession, run: () async throws -> TransferReport) async throws -> TransferReport {
        try await MySQLTableImports.importing(job, session: session, run: run)
    }

    func importingSeveral(session: any RelationalSession, run: () async throws -> TransferReport) async throws -> TransferReport {
        try await MySQLTableImports.importingSeveral(run: run)
    }

    func importPrecedents(of targets: [RelationalObjectRef], session: any RelationalSession) async -> [RelationalObjectRef: Set<RelationalObjectRef>] {
        await MySQLTableImports.precedents(of: targets, session: session)
    }

    func importRowsStay(in table: RelationalObjectRef, session: any RelationalSession) async -> String? {
        await MySQLTableImports.rowsStay(in: table, session: session)
    }

    func importEmptying(_ tables: [RelationalObjectRef], on connection: any RelationalConnection) async throws {
        try await MySQLTableImports.empty(tables, dialect: self, on: connection)
    }

    func importSending(_ job: RelationalImportJob, columns: [RelationalColumnInfo], session: any RelationalSession,
                       on connection: any RelationalConnection) async throws -> RelationalImportSending {
        try await MySQLTableImports.sending(job, columns: columns, dialect: self, on: connection)
    }

    func dump(_ job: RelationalDumpJob, session: any RelationalSession, stop: TransferStopSignal,
              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport {
        try await MySQLDatabaseDump(job).run(session: session, stop: stop, progress: progress)
    }

    func copy(_ copy: RelationalTableCopy, from source: any RelationalSession, to target: any RelationalSession, stop: TransferStopSignal,
              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport {
        var runner = MySQLTableCopyRunner(copy: copy, source: source, target: target, stop: stop, progress: progress)
        return try await runner.run()
    }
}

// MARK: Sessions and connections

/// A MySQL connection with no server behind it: every run is answered by the session’s responder, transaction verbs
/// change `transactionStatus` as a server’s would, warnings and notes reach the stream only while `fetchesWarnings` is
/// on, and `LOAD DATA LOCAL INFILE '…'` asks the local file provider for its file (or for `requestedName` when a test
/// sets one), keeping the bytes it sent before the responder answers.
final class ScriptedMySQLTransferConnection: MySQLConnection, @unchecked Sendable {
    // Unchecked: mutable state is only touched under `lock`.

    /// Answers a run: the events the server sends. `loaded` is the file a LOAD DATA statement sent.
    typealias Responder = @Sendable (_ sql: String, _ loaded: [UInt8]?, _ database: String) throws -> [RelationalEvent]

    /// A LOAD DATA statement and the file sent for it.
    struct Load: Hashable {
        var statement: String
        var name: String
        var bytes: [UInt8]
    }

    let database: String
    let connectionID: UInt32
    private let respond: Responder
    private let lock = NSLock()
    private var status = RelationalTransactionStatus.idle
    private var log: [String] = []
    private var loads: [Load] = []
    private var warnings = false
    private var provider: (@Sendable (String) async throws -> AsyncThrowingStream<Data, any Error>)?
    private var closed = false
    /// The name the "server" asks for, instead of the statement’s.
    var requestedName: String?
    /// Refuses local files as a server with local_infile off does (3948), instead of asking for the file.
    var refusesLocalFiles = false

    init(database: String, connectionID: UInt32 = 7, respond: @escaping Responder) {
        self.database = database
        self.connectionID = connectionID
        self.respond = respond
    }

    /// Every statement run, in order.
    var sentSQL: [String] { lock.withLock { log } }
    var sentLoads: [Load] { lock.withLock { loads } }
    var isClosed: Bool { lock.withLock { closed } }

    var transactionStatus: RelationalTransactionStatus { get async { lock.withLock { status } } }
    var currentDatabase: String { get async { database } }
    var serverStatus: MySQLServerStatus { get async { lock.withLock { status == .inTransaction ? [.inTransaction] : [.autocommit] } } }
    var fetchesWarnings: Bool { get async { lock.withLock { warnings } } }
    var hasLocalFileProvider: Bool { lock.withLock { provider != nil } }

    func setFetchesWarnings(_ fetches: Bool) async {
        lock.withLock { warnings = fetches }
    }

    func setLocalFileProvider(_ provider: (@Sendable (String) async throws -> AsyncThrowingStream<Data, any Error>)?) async {
        lock.withLock { self.provider = provider }
    }

    func apply(_ options: MySQLSessionOptions) async throws {
        lock.withLock { log += options.setStatements }
    }

    func reset() async throws {}
    func ping() async throws {}

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for event in try await self.answer(sql) { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func answer(_ sql: String) async throws -> [RelationalEvent] {
        let isClosed = lock.withLock { () -> Bool in
            log.append(sql)
            return closed
        }
        if isClosed { throw DatabaseError.connection(message: "The connection is closed.") }
        let upper = sql.uppercased()
        if upper == "BEGIN" || upper.hasPrefix("START TRANSACTION") {
            lock.withLock { status = .inTransaction }
            return [.transactionStatus(.inTransaction), .rowsAffected(0, summary: "0 rows affected")]
        }
        if upper == "COMMIT" || upper == "ROLLBACK" {
            lock.withLock { status = .idle }
            return [.transactionStatus(.idle), .rowsAffected(0, summary: "0 rows affected")]
        }
        if upper.hasPrefix("SAVEPOINT ") || upper.hasPrefix("RELEASE SAVEPOINT ") || upper.hasPrefix("ROLLBACK TO SAVEPOINT ") {
            return [.rowsAffected(0, summary: "0 rows affected")]
        }
        // A structure change commits what came before it, as MySQL’s do, whether or not it then succeeds.
        var committed: [RelationalEvent] = []
        if ["CREATE ", "ALTER ", "DROP ", "TRUNCATE ", "RENAME "].contains(where: { upper.hasPrefix($0) }), lock.withLock({ status }) == .inTransaction {
            lock.withLock { status = .idle }
            committed = [.transactionStatus(.idle)]
        }
        var loaded: [UInt8]?
        if upper.hasPrefix("LOAD DATA LOCAL INFILE '") {
            if lock.withLock({ refusesLocalFiles }) {
                return [.message(RelationalMessage(severity: .error, code: "42000", number: 3948,
                                                   message: "Loading local data is disabled; this must be enabled on both the client and server sides"))]
            }
            let name = String(sql.dropFirst("LOAD DATA LOCAL INFILE '".count).prefix { $0 != "'" })
            let asked = lock.withLock { requestedName } ?? name
            guard let provider = lock.withLock({ provider }) else {
                return [.message(RelationalMessage(severity: .error, code: "HY000", number: 2068, message: "No file for \(asked)."))]
            }
            var bytes: [UInt8] = []
            do {
                for try await chunk in try await provider(asked) { bytes += chunk }
            } catch {
                return [.message(RelationalMessage(severity: .error, code: "HY000", number: 2068,
                                                   message: "PuggleDB didn’t send the file “\(asked)”: " + ((error as? LocalizedError)?.errorDescription ?? "")))]
            }
            lock.withLock { loads.append(Load(statement: sql, name: asked, bytes: bytes)) }
            loaded = bytes
        }
        let events = try respond(sql, loaded, database)
        let fetching = lock.withLock { warnings }
        return committed + events.compactMap { event in
            if case .message(let message) = event, !message.isError, !fetching { return nil }
            if case .transactionStatus(let newStatus) = event { lock.withLock { status = newStatus } }
            return event
        }
    }

    func cancel() async {}
    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {}

    func close() async {
        lock.withLock { closed = true }
    }
}

/// A MySQL session with no server behind it: every connection, pooled or dedicated, answers through one responder, and
/// every run is recorded with the connection it went to.
final class ScriptedMySQLTransferSession: MySQLSession, @unchecked Sendable {
    // Unchecked: `made` is only touched under `lock`.
    let kind: DatabaseKind
    let dialect: any RelationalDialect
    let profile: MySQLProfile
    let server: MySQLServerInfo
    let serverDescription: String
    let serverVersion: String
    let user = "admin"
    let isReadOnly: Bool
    let defaultDatabase: String
    private let respond: ScriptedMySQLTransferConnection.Responder
    private let lock = NSLock()
    private var made: [(connection: ScriptedMySQLTransferConnection, isDedicated: Bool)] = []
    /// What each new connection is set up with.
    var prepare: @Sendable (ScriptedMySQLTransferConnection) -> Void = { _ in }

    init(dialect: MySQLTransferTestDialect = MySQLTransferTestDialect(), isReadOnly: Bool = false, defaultDatabase: String = "shop", allowsLocalFiles: Bool = true,
         respond: @escaping ScriptedMySQLTransferConnection.Responder) {
        kind = dialect.kind
        self.dialect = dialect
        server = dialect.server ?? MySQLServerInfo(versionString: "8.0.42")
        var profile = MySQLProfile(name: "Test", kind: .auroraMySQL, host: "test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com")
        profile.allowsLocalFiles = allowsLocalFiles
        self.profile = profile
        serverDescription = server.serverDescription
        serverVersion = server.versionString
        self.isReadOnly = isReadOnly
        self.defaultDatabase = defaultDatabase
        self.respond = respond
    }

    var aurora: AuroraInstanceInfo? { get async { nil } }
    func refreshAurora() async throws {}

    /// The connections made, in order, with whether each was dedicated.
    var connections: [(connection: ScriptedMySQLTransferConnection, isDedicated: Bool)] { lock.withLock { made } }
    /// Every statement any connection ran, in the order the connections were made.
    var sentSQL: [String] { connections.flatMap(\.connection.sentSQL) }
    /// The dedicated connections’ statements.
    var dedicatedSQL: [String] { connections.filter(\.isDedicated).flatMap(\.connection.sentSQL) }

    func databases() async throws -> [RelationalDatabase] { [RelationalDatabase(name: "shop")] }

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await body(make(database, isDedicated: false))
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        make(database, isDedicated: true)
    }

    func openConnection(database: String?) async throws -> any MySQLConnection {
        make(database ?? defaultDatabase, isDedicated: true)
    }

    func disconnect() async {}

    private func make(_ database: String, isDedicated: Bool) -> ScriptedMySQLTransferConnection {
        let connection = ScriptedMySQLTransferConnection(database: database, respond: respond)
        prepare(connection)
        lock.withLock { made.append((connection, isDedicated)) }
        return connection
    }
}

// MARK: Building blocks

/// Rows, results and files for the MySQL transfer tests.
enum MySQLTransferTest {
    static let orders = RelationalObjectRef(database: "shop", schema: "", name: "orders")

    /// A column for the bulk load.
    static func column(_ name: String, _ type: String, _ category: RelationalValueCategory, position: Int = 1, identity: Bool = false,
                       computed: String? = nil) -> RelationalColumnInfo {
        RelationalColumnInfo(name: name, position: position, type: RelationalColumnType(name: type, category: category), identity: identity ? .byDefault : .none,
                             computedExpression: computed)
    }

    /// The answer to the bulk load’s question about the server.
    static func facts(localInfile: Bool = true, maxPacket: Int = 64 << 20, sqlMode: String = "STRICT_TRANS_TABLES", rollsBackOnTimeout: Bool = false) -> [RelationalEvent] {
        Scripted.resultSet(["@@GLOBAL.local_infile", "@@max_allowed_packet", "@@SESSION.sql_mode", "@@innodb_rollback_on_timeout"],
                           [[localInfile ? "1" : "0", String(maxPacket), sqlMode, rollsBackOnTimeout ? "1" : "0"]])
    }

    /// An OK for a LOAD DATA that kept `rows`, with the server’s info.
    static func loaded(_ rows: Int, warnings: [RelationalMessage] = []) -> [RelationalEvent] {
        [.rowsAffected(rows, summary: "\(rows) rows affected (Records: \(rows), Deleted: 0, Skipped: 0, Warnings: \(warnings.count))")] + warnings.map { .message($0) }
    }

    static func warning(_ text: String, number: Int = 1265) -> RelationalMessage {
        RelationalMessage(severity: .warning, code: String(number), number: number, message: text)
    }

    static func note(_ text: String, number: Int = 1265) -> RelationalMessage {
        RelationalMessage(severity: .notice, code: String(number), number: number, message: text)
    }

    static func error(_ text: String, number: Int = 1062, state: String = "23000") -> RelationalMessage {
        RelationalMessage(severity: .error, code: state, number: number, message: text)
    }

    /// Rows as a stream, a batch at a time.
    static func stream(_ rows: [RelationalRow], batchSize: Int = 1000) -> AsyncThrowingStream<[RelationalRow], any Error> {
        RelationalRowChannel.stream(of: rows, batchSize: batchSize)
    }

    /// The rows of a LOAD DATA file in the loader’s format: fields at tabs, rows at line feeds, escapes undone, `\N` as
    /// NULL.
    static func rows(ofLoadFile bytes: [UInt8]) -> [[String?]] {
        var rows: [[String?]] = []
        var row: [String?] = []
        var field: [UInt8] = []
        var raw: [UInt8] = []
        var index = 0
        func endField() {
            row.append(raw == [UInt8(ascii: "\\"), UInt8(ascii: "N")] ? nil : String(decoding: field, as: UTF8.self))
            field = []
            raw = []
        }
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\\"), index + 1 < bytes.count {
                let next = bytes[index + 1]
                raw += [byte, next]
                switch next {
                case UInt8(ascii: "t"): field.append(0x09)
                case UInt8(ascii: "n"): field.append(0x0A)
                case UInt8(ascii: "r"): field.append(0x0D)
                case UInt8(ascii: "0"): field.append(0x00)
                case UInt8(ascii: "Z"): field.append(0x1A)
                case UInt8(ascii: "b"): field.append(0x08)
                default: field.append(next)
                }
                index += 2
                continue
            }
            if byte == 0x09 {
                endField()
            } else if byte == 0x0A {
                endField()
                rows.append(row)
                row = []
            } else {
                field.append(byte)
                raw.append(byte)
            }
            index += 1
        }
        return rows
    }
}

/// Definitions a dump test hands its dump, by the object’s name (`shop.orders`); an object of another database takes
/// `shop`’s of its name.
struct FixedDumpDefinitions: MySQLDatabaseDumpDefinitions {
    var statements: [String: [String]]

    func statements(for object: MySQLDatabaseDumpObject, on connection: any RelationalConnection) async throws -> [String] {
        let name = object.displayName.split(separator: ".", maxSplits: 1).last.map(String.init) ?? object.displayName
        guard let found = statements[object.displayName] ?? statements["shop." + name] else { throw TransferError("No definition for \(object.displayName).") }
        return found
    }
}

/// One harmless definition for every object a dump asks about.
struct OneDumpDefinition: MySQLDatabaseDumpDefinitions {
    func statements(for object: MySQLDatabaseDumpObject, on connection: any RelationalConnection) async throws -> [String] { ["SELECT 1"] }
}

// MARK: Live servers

/// What the live transfer suites compare and set up.
enum LiveMySQLTransfer {
    /// Every table’s rows as the server writes them exactly (the dump’s own SELECTs), by table.
    static func rows(of database: String, session: any MySQLSession) async throws -> [String: [RelationalRow]] {
        let connection = try await session.openConnection(to: "")
        do {
            let plan = try await MySQLDatabaseDumpCatalog.read(database, objects: nil, options: MySQLDatabaseDumpOptions(data: .dataOnly), makesDatabase: false, server: session.server,
                                                       on: connection)
            var result: [String: [RelationalRow]] = [:]
            for table in plan.tables {
                result[table.name] = try await connection.query(MySQLDatabaseDumpData(table: table, database: database).selectSQL).rows
            }
            await connection.close()
            return result
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Each table’s `SHOW CREATE TABLE`, by table.
    static func tableDefinitions(of database: String, session: any MySQLSession) async throws -> [String: String] {
        let tables = try await session.query("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '\(database)' AND TABLE_TYPE = 'BASE TABLE'", in: "")
        var result: [String: String] = [:]
        for row in tables.rows {
            guard let name = row.first ?? nil else { continue }
            let create = try await session.query("SHOW CREATE TABLE " + MySQLTransferSQL.quote(name), in: database)
            result[name] = create.rows.first.flatMap { $0.count > 1 ? $0[1] : nil }
        }
        return result
    }

    /// What a database holds besides rows, as the server describes it, definers left out (they follow who restored it):
    /// each table’s `SHOW CREATE TABLE`, each view’s query (its database taken out) and options, each routine with its
    /// parameters and settings, each table’s triggers in the order they fire, and each event’s schedule and settings.
    static func definitions(of database: String, session: any MySQLSession) async throws -> [String] {
        let literal = MySQLTransferSQL.literal(database)
        func lines(_ sql: String) async throws -> [String] {
            try await query(sql, in: database, session: session).map { row in
                row.map { ($0 ?? "NULL").replacingOccurrences(of: MySQLTransferSQL.quote(database) + ".", with: "") }.joined(separator: " | ")
            }
        }
        var result = try await tableDefinitions(of: database, session: session).sorted { $0.key < $1.key }.map { $0.key + ": " + $0.value }
        result += try await lines("SELECT TABLE_NAME, VIEW_DEFINITION, CHECK_OPTION, IS_UPDATABLE, SECURITY_TYPE FROM information_schema.VIEWS "
                                  + "WHERE TABLE_SCHEMA = \(literal) ORDER BY TABLE_NAME")
        result += try await lines("SELECT ROUTINE_NAME, ROUTINE_TYPE, DTD_IDENTIFIER, ROUTINE_DEFINITION, IS_DETERMINISTIC, SQL_DATA_ACCESS, SECURITY_TYPE, SQL_MODE, "
                                  + "ROUTINE_COMMENT FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = \(literal) ORDER BY ROUTINE_TYPE, ROUTINE_NAME")
        result += try await lines("SELECT SPECIFIC_NAME, ORDINAL_POSITION, PARAMETER_MODE, PARAMETER_NAME, DTD_IDENTIFIER FROM information_schema.PARAMETERS "
                                  + "WHERE SPECIFIC_SCHEMA = \(literal) ORDER BY SPECIFIC_NAME, ORDINAL_POSITION")
        result += try await lines("SELECT TRIGGER_NAME, EVENT_OBJECT_TABLE, ACTION_TIMING, EVENT_MANIPULATION, ACTION_ORDER, ACTION_STATEMENT, SQL_MODE "
                                  + "FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = \(literal) ORDER BY EVENT_OBJECT_TABLE, ACTION_TIMING, EVENT_MANIPULATION, ACTION_ORDER")
        result += try await lines("SELECT EVENT_NAME, EVENT_DEFINITION, EVENT_TYPE, INTERVAL_VALUE, INTERVAL_FIELD, CONVERT(EXECUTE_AT, CHAR), CONVERT(STARTS, CHAR), "
                                  + "CONVERT(ENDS, CHAR), STATUS, ON_COMPLETION, SQL_MODE, TIME_ZONE, EVENT_COMMENT FROM information_schema.EVENTS "
                                  + "WHERE EVENT_SCHEMA = \(literal) ORDER BY EVENT_NAME")
        return result
    }

    /// The repository’s sample script (`Tools/mysql-sample.sql`), made to load into `database` instead of `pugshop`,
    /// which every live run loads for itself: its DROP and CREATE DATABASE left out and its USE pointed at `database`.
    static func sampleScript(into database: String) throws -> String {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../../../Tools/mysql-sample.sql").standardized
        let text = try String(contentsOf: file, encoding: .utf8)
        return text.components(separatedBy: "\n").compactMap { line -> String? in
            let upper = line.uppercased()
            if upper.hasPrefix("DROP DATABASE IF EXISTS PUGSHOP") || upper.hasPrefix("CREATE DATABASE PUGSHOP") { return nil }
            if upper.hasPrefix("USE PUGSHOP") { return "USE " + MySQLTransferSQL.quote(database) + ";" }
            return line
        }.joined(separator: "\n")
    }

    /// Whether a database is there.
    static func exists(_ database: String, session: any MySQLSession) async throws -> Bool {
        try await !session.query("SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = \(MySQLTransferSQL.literal(database))", in: "").rows.isEmpty
    }

    /// One query’s rows, run in `database`.
    static func query(_ sql: String, in database: String, session: any MySQLSession) async throws -> [RelationalRow] {
        try await session.query(sql, in: database).rows
    }

    /// Whether a statement comes to wait for a row lock in one of the database’s tables within ten seconds. (The server
    /// reads `information_schema.INNODB_TRX` from a cache that asking often never lets it renew, so it isn’t asked.)
    static func waitsForLock(in database: String, session: any MySQLSession) async throws -> Bool {
        let waiting = "SELECT COUNT(*) > 0 FROM performance_schema.data_locks WHERE OBJECT_SCHEMA = \(MySQLTransferSQL.literal(database)) AND LOCK_STATUS = 'WAITING'"
        for _ in 0..<500 {
            if try await query(waiting, in: database, session: session) == [["1"]] { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// Runs statements in `database` on a connection of their own with `sql_mode` set as given (empty: the server’s).
    static func run(_ statements: [String], in database: String, sqlMode: String? = nil, session: any MySQLSession) async throws {
        let connection = try await session.openConnection(to: database)
        do {
            if let sqlMode { _ = try await connection.execute("SET SESSION sql_mode = '\(sqlMode)'") }
            for statement in statements { _ = try await connection.execute(statement) }
            await connection.close()
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Whether the account may make stored functions and triggers here: a server that logs binary changes refuses them
    /// to an account without SUPER (1419), as Aurora’s master user is when binary logging is on.
    static func makes(_ statement: String, in database: String, session: any MySQLSession) async throws -> Bool {
        do {
            try await run([statement], in: database, session: session)
            return true
        } catch let error as any RelationalServerError where error.serverMessage.number == 1419 {
            return false
        }
    }
}
