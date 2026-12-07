import Foundation
@testable import PuggleDBKit

// Shared by the relational transfer suites; add to it rather than writing another.

/// A small T-SQL-flavored dialect for the transfer tests, so they don’t wait for SQL Server’s own: `[names]`, `N'…'`
/// literals, `GO` batches, plain DDL, a catalog the test fills in, and, when asked for, an identity insert, a bulk
/// loader and Generate Scripts that record what they’re given.
struct TransferTestDialect: RelationalDialect, RelationalScripting, RelationalTransferDialect, RelationalBulkLoadChecking {
    var kind: DatabaseKind = .sqlServer
    var capabilities: RelationalCapabilities = [.schemas, .transactionalDDL, .identityColumns]
    /// What the catalog answers.
    var tables = TransferTestCatalog()
    /// Where bulk loads go; nil fails them.
    var bulk: TransferTestBulkLoads?
    /// What Generate Scripts returns, and where it records its calls.
    var scripting = TransferTestScripting()
    /// Writes `SET IDENTITY_INSERT … ON` and `OFF` around INSERTs that keep identity values.
    var identityInserts = true
    /// Whether INSERTs give always-numbered identity columns values; false as Amazon Redshift's IDENTITY columns take none.
    var transferWritesAlwaysIdentity = true
    var transferBatchSeparator: String? = "GO"
    /// Types bulk loads refuse, by name.
    var refusedBulkTypes: Set<String> = []
    /// Changes a column's type by making the table again from its details' columns (`…_new`, then renamed), as Amazon
    /// Redshift does where ALTER COLUMN can't, rather than with ALTER COLUMN.
    var remakesTableToAlter = false
    /// Writes nothing to change a column, as SQLite writes nothing it can run inside another transaction.
    var altersColumns = true
    /// Renames a table with `EXEC sp_rename`; nothing when false.
    var renamesTables = false

    var values: any RelationalValueSemantics { TransferTestValues() }
    var catalog: any RelationalCatalogReader { tables }
    var explorer: any RelationalExplorerTree { TransferTestExplorer() }

    // MARK: Syntax

    func quoteIdentifier(_ name: String) -> String { "[" + name.replacingOccurrences(of: "]", with: "]]") + "]" }

    func qualifiedName(_ object: RelationalObjectRef) -> String {
        object.schema.isEmpty ? quoteIdentifier(object.name) : quoteIdentifier(object.schema) + "." + quoteIdentifier(object.name)
    }

    func stringLiteral(_ text: String) -> String { "N'" + text.replacingOccurrences(of: "'", with: "''") + "'" }

    func typedLiteral(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "NULL" }
        switch type.category {
        case .integer, .decimal, .floatingPoint, .money: return text
        case .boolean: return ["1", "true", "t"].contains(text.lowercased()) ? "1" : "0"
        default: return stringLiteral(text)
        }
    }

    func tokens(in text: String) -> [RelationalToken] { [] }
    func statements(in script: String) -> [SQLStatement] { [] }
    func statement(at location: Int, in script: String) -> SQLStatement? { nil }

    /// Splits on lines that hold only `GO` or `GO n` (any case); a count that isn’t a number throws.
    func batches(in script: String) throws -> [RelationalBatch] {
        let text = script as NSString
        var batches: [RelationalBatch] = []
        var batchStart = 0
        var batchStartLine = 1
        var line = 1
        var location = 0
        func close(at end: Int, repeatCount: Int) {
            let range = NSRange(location: batchStart, length: max(end - batchStart, 0))
            let body = text.substring(with: range)
            if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                batches.append(RelationalBatch(text: body, range: range, startLine: batchStartLine, repeatCount: repeatCount))
            }
        }
        while location < text.length {
            let lineRange = text.lineRange(for: NSRange(location: location, length: 0))
            let content = text.substring(with: lineRange).trimmingCharacters(in: .whitespacesAndNewlines)
            let words = content.split(separator: " ")
            if let first = words.first, first.uppercased() == "GO", words.count <= 2 {
                var count = 1
                if words.count == 2 {
                    guard let number = Int(words[1]), number > 0 else { throw TransferError("“\(content)” on line \(line) isn’t GO with a count.") }
                    count = number
                }
                close(at: lineRange.location, repeatCount: count)
                batchStart = NSMaxRange(lineRange)
                batchStartLine = line + 1
            }
            location = NSMaxRange(lineRange)
            line += 1
        }
        close(at: text.length, repeatCount: 1)
        return batches
    }

    func batch(at location: Int, in script: String) -> RelationalBatch? { nil }
    func parameterNames(in sql: String) -> [String] { [] }
    func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) { (sql, []) }
    func changesData(_ sql: String) -> Bool { readOnlyRefusal(sql) != nil }

    func readOnlyRefusal(_ sql: String) -> String? {
        let words = sql.uppercased().split(whereSeparator: { !$0.isLetter })
        guard let verb = words.first(where: { ["INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "TRUNCATE"].contains($0) }) else { return nil }
        return "This connection is read-only, so it can’t run \(verb)."
    }

    func format(_ sql: String) -> String { sql }
    func clauseProblem(in text: String) -> (message: String, range: NSRange)? { nil }

    func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        (ShellCompletions(range: NSRange(location: cursor, length: 0), items: []), [])
    }

    // MARK: Query writing

    var conditionOperators: [RelationalConditionOperator] { [] }

    func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String { selectSQL(query) }

    func countSQL(_ query: RelationalTableQuery) -> String {
        "SELECT COUNT_BIG(*) FROM " + qualifiedName(query.object) + (query.whereClause.isEmpty ? "" : " WHERE " + query.whereClause)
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

    /// `INSERT INTO [s].[t] ([a], [b]) VALUES (…), (…)`, `rowsPerStatement` rows each.
    func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        let size = max(rowsPerStatement, 1)
        let prefix = "INSERT INTO " + qualifiedName(table) + " (" + columns.map { quoteIdentifier($0.name) }.joined(separator: ", ") + ") VALUES "
        return stride(from: 0, to: rows.count, by: size).map { start in
            prefix + rows[start..<min(start + size, rows.count)].map { row in
                "(" + columns.indices.map { typedLiteral($0 < row.count ? row[$0] : nil, type: columns[$0].type) }.joined(separator: ", ") + ")"
            }.joined(separator: ", ")
        }
    }

    var transactionVerbs: (begin: String, commit: String, rollback: String) { ("BEGIN TRANSACTION", "COMMIT TRANSACTION", "ROLLBACK TRANSACTION") }

    // MARK: Plans

    func explainScript(for sql: String, analyze: Bool) -> [String] { [] }
    func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan { RelationalPlan(statements: []) }

    // MARK: Structure

    var ddlOptions: RelationalDDLOptions { RelationalDDLOptions(maxIdentifierLength: 128) }

    func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String] {
        ["CREATE TABLE " + qualifiedName(object) + " (" + columns.map(column).joined(separator: ", ") + ")"]
    }

    private func column(_ draft: RelationalColumnDraft) -> String {
        if let computed = draft.computedExpression { return quoteIdentifier(draft.name) + " AS " + computed + (draft.isPersisted ? " PERSISTED" : "") }
        var text = quoteIdentifier(draft.name) + " " + draft.type
        if let identity = draft.identity { text += " IDENTITY(\(identity.seed),\(identity.increment))" }
        if let expression = draft.defaultExpression {
            text += (draft.defaultConstraintName.map { " CONSTRAINT " + quoteIdentifier($0) } ?? "") + " DEFAULT " + expression
        }
        return text + (draft.isNullable ? " NULL" : " NOT NULL")
    }

    func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef) -> [String] { ["ALTER TABLE " + qualifiedName(object) + " ADD " + self.column(column)] }

    func alterColumn(_ column: RelationalColumnInfo, to edit: RelationalColumnDraft, in details: RelationalTableDetails) -> [String] {
        let table = details.object.ref
        guard altersColumns else { return [] }
        guard remakesTableToAlter else {
            return ["ALTER TABLE " + qualifiedName(table) + " ALTER COLUMN " + quoteIdentifier(edit.name) + " " + edit.type + (edit.isNullable ? " NULL" : " NOT NULL")]
        }
        var remade = table
        remade.name += "_new"
        let columns = details.columns.map { $0.name == column.name ? quoteIdentifier(edit.name) + " " + edit.type : quoteIdentifier($0.name) + " " + $0.type.name }
        return ["CREATE TABLE " + qualifiedName(remade) + " (" + columns.joined(separator: ", ") + ")",
                "INSERT INTO " + qualifiedName(remade) + " SELECT * FROM " + qualifiedName(table), "DROP TABLE " + qualifiedName(table),
                "EXEC sp_rename N'" + qualifiedName(remade) + "', N'" + table.name + "'"]
    }

    func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String] { ["ALTER TABLE " + qualifiedName(object) + " DROP COLUMN " + quoteIdentifier(name)] }

    func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String] {
        ["CREATE " + (index.isUnique ? "UNIQUE " : "") + (index.isClustered ? "CLUSTERED " : "") + "INDEX " + quoteIdentifier(index.name) + " ON " + qualifiedName(object)
            + " (" + index.keys.map { quoteIdentifier($0.column) + ($0.isDescending ? " DESC" : "") }.joined(separator: ", ") + ")"]
    }

    func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String] {
        let named = constraint.name.isEmpty ? "" : " CONSTRAINT " + quoteIdentifier(constraint.name)
        let columns = "(" + constraint.columns.map(quoteIdentifier).joined(separator: ", ") + ")"
        let body: String
        switch constraint.kind {
        case .primaryKey: body = "PRIMARY KEY " + columns
        case .unique: body = "UNIQUE " + columns
        case .check: body = "CHECK (" + (constraint.expression ?? "") + ")"
        case .foreignKey:
            let target = constraint.foreignKey.map { qualifiedName($0.table) + " (" + $0.columns.map(quoteIdentifier).joined(separator: ", ") + ")" } ?? ""
            body = "FOREIGN KEY " + columns + " REFERENCES " + target
        default: body = constraint.kind.rawValue
        }
        return ["ALTER TABLE " + qualifiedName(object) + " ADD" + named + " " + body]
    }

    func drop(_ item: RelationalDropTarget, cascade: Bool) -> [String] {
        switch item {
        case .object(let ref, let kind): ["DROP " + (kind == .view ? "VIEW " : "TABLE ") + qualifiedName(ref)]
        default: []
        }
    }

    func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String) -> [String] {
        renamesTables ? ["EXEC sp_rename N'" + qualifiedName(object) + "', N'" + name + "'"] : []
    }
    func truncate(_ objects: [RelationalObjectRef], options: Set<String>) -> [String] { objects.map { "TRUNCATE TABLE " + qualifiedName($0) } }
    func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String] { [] }
    func createSchema(_ name: String, owner: String) -> [String] { ["CREATE SCHEMA " + quoteIdentifier(name)] }
    func createDatabase(_ name: String, options: [String: String]) -> [String] { ["CREATE DATABASE " + quoteIdentifier(name)] }
    func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan { RelationalChangePlan() }

    // MARK: Scripting

    func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] { [.create] }

    func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions, session: any RelationalSession) async throws -> String {
        ""
    }

    func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                       progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        try await scripting.script(targets, options: options, progress: progress)
    }

    func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                       progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws {
        try await scripting.stream(targets, options: options, progress: progress, write: write)
    }

    func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies { RelationalDependencies() }

    // MARK: Transfers

    func transferIdentityInsert(for table: RelationalObjectRef) -> (enable: [String], disable: [String]) {
        guard identityInserts else { return ([], []) }
        return (["SET IDENTITY_INSERT " + qualifiedName(table) + " ON"], ["SET IDENTITY_INSERT " + qualifiedName(table) + " OFF"])
    }

    func transferTypeName(for guess: RelationalImportGuess) -> String {
        SQLServerDialect(server: nil).transferTypeName(for: guess)
    }

    var transferFractionDigits: Int { 7 }

    func transferIdentitySQL(for object: RelationalObjectRef) -> String? { "SELECT IDENTITY OF " + qualifiedName(object) }

    func transferIsLockWait(_ error: any Error) -> Bool { SQLServerDialect(server: nil).transferIsLockWait(error) }

    func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
              on connection: any RelationalConnection) async throws -> Int {
        guard let bulk else { throw TransferError("This dialect has no bulk load.") }
        do {
            return try await bulk.load(rows, into: table, columns: columns)
        } catch {
            // The server ends the transaction with the refusal, as it does to break a deadlock.
            if bulk.endsTransactions { _ = try await connection.execute("ROLLBACK TRANSACTION") }
            throw error
        }
    }

    func bulkLoadRefusal(for columns: [RelationalColumnInfo]) -> String? {
        columns.first { refusedBulkTypes.contains($0.type.name) }.map { "“\($0.name)” can’t be bulk-loaded." }
    }
}

/// Values for the test dialect: integers are checked, everything else may be anything.
struct TransferTestValues: RelationalValueSemantics {
    func display(_ text: String, type: RelationalColumnType, limit: Int) -> String { text }
    func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult { .orderedSame }

    func problem(with text: String, for type: RelationalColumnType) -> String? {
        guard type.category == .integer, Int64(text) == nil else { return nil }
        return "\(TransferText.quoted(text)) isn’t a whole number."
    }

    func editingText(_ text: String?, type: RelationalColumnType) -> String { text ?? "" }
    func bytes(of text: String, type: RelationalColumnType) -> Data? { nil }
    func text(ofBytes data: Data, type: RelationalColumnType) -> String { "" }
}

/// An explorer with nothing in it.
struct TransferTestExplorer: RelationalExplorerTree {
    func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] { [] }
    func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] { [] }
    func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] { [] }
}

/// A catalog the test fills in: tables by reference, schemas and routines by database, and row counts.
final class TransferTestCatalog: RelationalCatalogReader, @unchecked Sendable {
    // Unchecked: everything is only touched under `lock`.
    private let lock = NSLock()
    private var detailsByRef: [RelationalObjectRef: RelationalTableDetails] = [:]
    private var schemaList: [String: [RelationalSchema]] = [:]
    private var routineList: [String: [RelationalRoutine]] = [:]
    private var counts: [RelationalObjectRef: Int64] = [:]

    /// Adds or replaces a table (or view).
    func add(_ details: RelationalTableDetails, rows: Int64? = nil) {
        lock.withLock {
            detailsByRef[details.object.ref] = details
            if let rows { counts[details.object.ref] = rows }
        }
    }

    func remove(_ ref: RelationalObjectRef) {
        _ = lock.withLock { detailsByRef.removeValue(forKey: ref) }
    }

    func setSchemas(_ schemas: [RelationalSchema], in database: String) {
        lock.withLock { schemaList[database] = schemas }
    }

    func setRoutines(_ routines: [RelationalRoutine], in database: String) {
        lock.withLock { routineList[database] = routines }
    }

    var folders: [RelationalObjectFolder] { [] }

    func schemas(in database: String, session: any RelationalSession) async throws -> [RelationalSchema] {
        lock.withLock { schemaList[database] ?? [] }
    }

    func objects(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        lock.withLock { detailsByRef.values.map(\.object).filter { $0.ref.database == database && $0.ref.schema == schema }.sorted { $0.ref.name < $1.ref.name } }
    }

    func allObjects(in database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        lock.withLock { detailsByRef.values.map(\.object).filter { $0.ref.database == database } }
    }

    func columns(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalColumnInfo] {
        guard let details = lock.withLock({ detailsByRef[object] }) else { throw RelationalStatementError(Scripted.error("Invalid object name '\(object.name)'.", number: 208)) }
        return details.columns
    }

    func columnsByObject(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObjectRef: [RelationalColumnInfo]] { [:] }

    func details(of object: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalTableDetails {
        guard let details = lock.withLock({ detailsByRef[object] }) else { throw RelationalStatementError(Scripted.error("Invalid object name '\(object.name)'.", number: 208)) }
        return details
    }

    func routines(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalRoutine] {
        lock.withLock { (routineList[database] ?? []).filter { $0.schema == schema } }
    }

    func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String { "" }

    func exactRowCount(of object: RelationalObjectRef, session: any RelationalSession, timeout: Duration) async throws -> Int64 {
        guard let count = lock.withLock({ counts[object] }) else { throw RelationalStatementError(Scripted.error("Not counted.")) }
        return count
    }
}

/// Bulk loads that record their rows, refusing the rows a test names.
final class TransferTestBulkLoads: @unchecked Sendable {
    // Unchecked: everything is only touched under `lock`.
    struct Load: Hashable {
        var table: RelationalObjectRef
        var columns: [String]
        var rows: [RelationalRow]
    }

    private let lock = NSLock()
    private var log: [Load] = []
    private let refuses: @Sendable (RelationalRow) -> Bool
    /// A refused load ends the transaction it’s in. Set before the loads run.
    var endsTransactions = false
    /// What the server says when it refuses a load. Set before the loads run.
    var refusal = Scripted.error("Violation of PRIMARY KEY constraint 'PK_t'. Cannot insert duplicate key.", number: 2627, level: 14)

    /// `refuses` names the rows the server would refuse: a load holding one fails whole.
    init(refusing refuses: @escaping @Sendable (RelationalRow) -> Bool = { _ in false }) {
        self.refuses = refuses
    }

    /// The loads that went in, in order.
    var loads: [Load] { lock.withLock { log } }
    /// Every row loaded, in order.
    var rows: [RelationalRow] { loads.flatMap(\.rows) }

    func load(_ stream: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo]) async throws -> Int {
        var rows: [RelationalRow] = []
        for try await batch in stream { rows += batch }
        if rows.contains(where: refuses) { throw RelationalStatementError(refusal) }
        let load = Load(table: table, columns: columns.map(\.name), rows: rows)
        lock.withLock { log.append(load) }
        return rows.count
    }
}

/// Generate Scripts for the test dialect: returns a fixed script, recording what it was asked for.
final class TransferTestScripting: @unchecked Sendable {
    // Unchecked: everything is only touched under `lock`.
    private let lock = NSLock()
    private var calls: [(targets: [RelationalDefinitionTarget], options: RelationalScriptOptions)] = []
    private var streamedPieces = 0
    /// What it returns.
    var output = "CREATE TABLE [dbo].[orders] ([id] int NOT NULL)\nGO\n"
    /// The pieces it hands over when streaming, `output` whole when nil; a piece of `nil` waits `delay` instead.
    var pieces: [String?]?
    /// How long it takes, so a test can stop it.
    var delay: Duration = .zero

    var lastTargets: [RelationalDefinitionTarget] { lock.withLock { calls.last?.targets ?? [] } }
    var lastOptions: RelationalScriptOptions? { lock.withLock { calls.last?.options } }
    /// How many pieces it has handed over a piece at a time.
    var streamed: Int { lock.withLock { streamedPieces } }

    func script(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        lock.withLock { calls.append((targets, options)) }
        for (index, target) in targets.enumerated() {
            progress(TransferProgress(documents: index + 1, expectedDocuments: targets.count, item: target.name))
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        return pieces.map { $0.compactMap { $0 }.joined() } ?? output
    }

    /// The same script, handed to `write` a piece at a time.
    func stream(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, progress: @escaping @Sendable (TransferProgress) -> Void,
                write: @escaping @Sendable (String) async throws -> Void) async throws {
        guard let pieces else {
            try await write(script(targets, options: options, progress: progress))
            return
        }
        lock.withLock { calls.append((targets, options)) }
        for piece in pieces {
            guard let piece else {
                try await Task.sleep(for: delay)
                continue
            }
            try await write(piece)
            lock.withLock { streamedPieces += 1 }
        }
    }
}

// MARK: Building blocks

/// Tables, sessions and files for the transfer tests.
enum RelationalTransferTest {
    static let orders = RelationalObjectRef(database: "shop", schema: "dbo", name: "orders")
    static let customers = RelationalObjectRef(database: "shop", schema: "dbo", name: "customers")

    /// A column of a table.
    static func column(_ name: String, _ type: RelationalColumnType, position: Int = 1, isNullable: Bool = true, identity: RelationalColumnInfo.Identity = .none,
                       computed: String? = nil, rowVersion: Bool = false, defaultExpression: String? = nil, defaultName: String? = nil) -> RelationalColumnInfo {
        RelationalColumnInfo(name: name, position: position, type: type, isNullable: isNullable, defaultExpression: defaultExpression, defaultConstraintName: defaultName,
                             identity: identity, identitySeed: identity == .none ? nil : "1", identityIncrement: identity == .none ? nil : "1",
                             computedExpression: computed, isRowVersion: rowVersion)
    }

    /// `orders`: an identity `id`, a `customer_id` pointing at `customers`, a `total`, and a computed `doubled`.
    static func ordersTable(_ ref: RelationalObjectRef = orders, customers: RelationalObjectRef = customers) -> RelationalTableDetails {
        RelationalTableDetails(
            object: RelationalObject(ref: ref, kind: .table, comment: "Orders"),
            columns: [
                column("id", RelationalTestTypes.int, position: 1, isNullable: false, identity: .always),
                column("customer_id", RelationalTestTypes.int, position: 2),
                column("total", RelationalTestTypes.decimal, position: 3, defaultExpression: "((0))", defaultName: "DF__orders__total__3B75D760"),
                column("doubled", RelationalTestTypes.decimal, position: 4, computed: "([total]*(2))"),
            ],
            constraints: [
                RelationalConstraint(name: "PK_orders", kind: .primaryKey, columns: ["id"], index: "PK_orders"),
                RelationalConstraint(name: "FK_orders_customers", kind: .foreignKey, columns: ["customer_id"],
                                     foreignKey: RelationalForeignKeyTarget(table: customers, columns: ["id"])),
                RelationalConstraint(name: "CK_orders_total", kind: .check, columns: ["total"], definition: "([total]>=(0))"),
            ],
            indexes: [
                RelationalIndex(name: "PK_orders", keys: [RelationalIndexKey(column: "id")], isUnique: true, isPrimary: true, isClustered: true, constraint: "PK_orders"),
                RelationalIndex(name: "IX_orders_customer", keys: [RelationalIndexKey(column: "customer_id")]),
            ]
        )
    }

    /// `customers`: an `id` key and a `name`.
    static func customersTable(_ ref: RelationalObjectRef = customers) -> RelationalTableDetails {
        RelationalTableDetails(
            object: RelationalObject(ref: ref, kind: .table),
            columns: [column("id", RelationalTestTypes.int, position: 1, isNullable: false), column("name", RelationalTestTypes.nvarchar, position: 2)],
            constraints: [RelationalConstraint(name: "PK_customers", kind: .primaryKey, columns: ["id"])]
        )
    }

    /// A scripted session over a test dialect, answering transaction verbs as a server does and everything else
    /// with `respond` (nil: a count of 1).
    static func session(dialect: TransferTestDialect = TransferTestDialect(), isReadOnly: Bool = false, kind: DatabaseKind = .sqlServer,
                        respond: @escaping @Sendable (String, String) throws -> [RelationalEvent]? = { _, _ in nil }) -> ScriptedRelationalSession {
        ScriptedRelationalSession(kind: kind, dialect: dialect, isReadOnly: isReadOnly, defaultDatabase: "shop") { sql, _, database in
            if let events = try respond(sql, database) { return events }
            switch sql {
            case "BEGIN TRANSACTION": return [.transactionStatus(.inTransaction)]
            case "COMMIT TRANSACTION", "ROLLBACK TRANSACTION": return [.transactionStatus(.idle)]
            default: return [Scripted.affected(1)]
            }
        }
    }

    /// A file of its own in a folder of its own, removed when the test’s scratch folder is.
    static func file(_ name: String, _ text: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name, isDirectory: false)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// A folder of its own for one test, removed afterwards.
    static func withFolder<T>(_ body: (URL) async throws -> T) async throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-transfer-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await body(folder)
    }

    /// The SQL a session ran on its dedicated connections, without the transaction verbs.
    static func statements(_ session: ScriptedRelationalSession) -> [String] {
        session.calls.filter(\.isDedicated).map(\.sql).filter { !["BEGIN TRANSACTION", "COMMIT TRANSACTION", "ROLLBACK TRANSACTION"].contains($0) }
    }
}
