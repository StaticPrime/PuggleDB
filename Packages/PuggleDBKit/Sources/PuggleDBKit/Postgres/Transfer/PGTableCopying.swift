import Foundation

extension PGTableCopy {
    /// Runs the copy with `services` standing in for the catalog.
    func run(from source: any PostgresSession, to target: any PostgresSession, stop: TransferStopSignal,
             progress: @escaping @Sendable (TransferProgress) -> Void, services: PGTransferServices) async throws -> TransferReport {
        var runner = PGCopyRunner(copy: self, source: source, target: target, stop: stop, progress: progress, services: services)
        return try await runner.run()
    }
}

/// Hands the chunks of a copy out of one connection to a copy into another, a few at a time: the reading side waits
/// while it's full, the writing side while it's empty. Either side failing fails the other.
actor PGChunkChannel {
    private var chunks: [Data] = []
    private let capacity: Int
    private var isFinished = false
    private var failure: (any Error)?
    private var receiver: CheckedContinuation<Data?, any Error>?
    private var senders: [CheckedContinuation<Void, any Error>] = []

    init(capacity: Int = 8) {
        self.capacity = max(capacity, 1)
    }

    func send(_ data: Data) async throws {
        while true {
            if let failure { throw failure }
            if let receiver {
                self.receiver = nil
                receiver.resume(returning: data)
                return
            }
            if chunks.count < capacity {
                chunks.append(data)
                return
            }
            try await withCheckedThrowingContinuation { senders.append($0) }
        }
    }

    /// The next chunk, or nil once the sending side has finished and every chunk is taken.
    func next() async throws -> Data? {
        if !chunks.isEmpty {
            let chunk = chunks.removeFirst()
            if !senders.isEmpty { senders.removeFirst().resume() }
            return chunk
        }
        if let failure { throw failure }
        if isFinished { return nil }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    func finish() {
        isFinished = true
        receiver?.resume(returning: nil)
        receiver = nil
    }

    func fail(_ error: any Error) {
        guard failure == nil else { return }
        failure = error
        receiver?.resume(throwing: error)
        receiver = nil
        for sender in senders { sender.resume(throwing: error) }
        senders = []
    }
}

/// Rows streamed from `COPY … TO STDOUT` on one connection into `COPY … FROM STDIN` on another, in PostgreSQL's
/// text format, whose rows each end with a line break. Only whole rows are sent, so a stop ends the copy after the
/// last whole row, and what went in went in.
enum PGRowPipe {
    struct Outcome {
        var rows: Int
        var wasStopped: Bool
    }

    private struct State {
        var tail = Data()
        var rows = 0
    }

    static func run(_ outSQL: String, from source: any PostgresConnection, _ inSQL: String, into target: any PostgresConnection, stop: TransferStopSignal,
                    rowsSent: @escaping @Sendable (Int) -> Void) async throws -> Outcome {
        let channel = PGChunkChannel()
        let state = PGTransferBox(State())
        let stopped = LockedValue(false)
        let tag: String? = try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                do {
                    _ = try await source.copyOut(outSQL) { chunk in
                        var data = state.value.tail
                        data.append(chunk)
                        guard let lastBreak = data.lastIndex(of: UInt8(ascii: "\n")) else {
                            state.value.tail = data
                            return
                        }
                        let whole = data[data.startIndex...lastBreak]
                        state.value.tail = Data(data[(lastBreak + 1)...])
                        state.value.rows += whole.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
                        try await channel.send(Data(whole))
                        rowsSent(state.value.rows)
                        if stop.isStopped {
                            stopped.set(true)
                            throw PGTransferStopped()
                        }
                    }
                    if !state.value.tail.isEmpty { try await channel.send(state.value.tail) }
                    await channel.finish()
                } catch is PGTransferStopped {
                    await channel.finish()
                } catch {
                    await channel.fail(error)
                    throw error
                }
                return nil
            }
            group.addTask {
                do {
                    return try await withTaskCancellationHandler {
                        try await target.copyIn(inSQL) { try await channel.next() }
                    } onCancel: {
                        Task { await channel.fail(CancellationError()) }
                    }
                } catch {
                    await channel.fail(error)
                    throw error
                }
            }
            var tag: String?
            do {
                for try await result in group {
                    if let result { tag = result }
                }
            } catch {
                group.cancelAll()
                throw error
            }
            return tag
        }
        let rows = tag.flatMap { PGResult(commandTag: $0).rowCount } ?? state.value.rows
        return Outcome(rows: rows, wasStopped: stopped.value)
    }
}

/// Copies tables from one session to another (or the same one), a table at a time.
struct PGCopyRunner {
    let copy: PGTableCopy
    let source: any PostgresSession
    let target: any PostgresSession
    let stop: TransferStopSignal
    let services: PGTransferServices
    var reporter: ProgressReporter
    var report = TransferReport()

    init(copy: PGTableCopy, source: any PostgresSession, target: any PostgresSession, stop: TransferStopSignal,
         progress: @escaping @Sendable (TransferProgress) -> Void, services: PGTransferServices) {
        self.copy = copy
        self.source = source
        self.target = target
        self.stop = stop
        self.services = services
        reporter = ProgressReporter(send: progress)
    }

    /// One table to copy.
    private struct Item {
        var source: PGRelationRef
        var target: PGRelationRef
        var details: PGTableDetails
        /// The target's `relkind` when it's there before the copy.
        var existingKind: String?
        /// The copy made the target (it wasn't there, or was replaced), so its keys, indexes and foreign keys are made too.
        var created = false
        /// Empty it in its own transaction (the copy's TRUNCATE of every target at once was refused).
        var truncatesAlone = false
    }

    mutating func run() async throws -> TransferReport {
        if target.profile.isReadOnly { throw DatabaseError.readOnly }
        guard !copy.targetDatabase.isEmpty, !copy.targetSchema.isEmpty else { throw TransferError("Choose a database and a schema to paste into.") }
        let clock = ContinuousClock()
        let start = clock.now
        var items = try await resolve()
        try await checkNotOntoThemselves(items)
        items = Self.referencedFirst(items)

        if copy.copiesRows {
            var expected: Int? = 0
            for item in items {
                guard let count = try await PGRowEstimates.rows(of: item.source, session: source) else {
                    expected = nil
                    break
                }
                expected? += count
            }
            reporter.progress.expectedDocuments = expected
        }
        reporter.progress.item = items.first?.source.qualifiedName
        reporter.reportNow()

        try await prepareExisting(&items)
        var copied: [PGRelationRef: PGRelationRef] = [:]
        var created: [Item] = []
        for index in items.indices {
            if stop.isStopped {
                report.wasStopped = true
                break
            }
            reporter.progress.item = items[index].source.qualifiedName
            reporter.report()
            var part = TransferReport.Part(name: items[index].target.qualifiedName)
            if items[index].existingKind == Self.kept {
                // The server refused to replace it, which is its issue already.
                part.failed = 1
                report.parts.append(part)
                report.failed += 1
                continue
            }
            do {
                let outcome = try await copyTable(&items[index])
                part.documents = outcome.rows
                report.documents += outcome.rows
                copied[items[index].source] = items[index].target
                if items[index].created { created.append(items[index]) }
                report.parts.append(part)
                if outcome.wasStopped {
                    report.wasStopped = true
                    break
                }
            } catch let error where PGTransferErrors.isServerRefusal(error) {
                part.failed = 1
                report.parts.append(part)
                report.failed += 1
                report.record(TransferIssue(location: items[index].source.qualifiedName, message: PGTransferErrors.message(error)))
            }
        }
        if copy.copiesForeignKeys, !report.wasStopped {
            try await addForeignKeys(created, copied: copied)
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.item = nil
        reporter.reportNow()
        return report
    }

    // MARK: Planning

    /// The tables to copy, each once, with their definitions and where they go. A source that isn't there, or that
    /// isn't a table or view, is an issue.
    private mutating func resolve() async throws -> [Item] {
        var items: [Item] = []
        var seen = Set<PGRelationRef>()
        for ref in copy.sources where seen.insert(ref).inserted {
            let details: PGTableDetails
            do {
                details = try await services.details(ref, source)
            } catch let error where PGTransferErrors.isServerRefusal(error) {
                report.record(TransferIssue(location: ref.qualifiedName, message: PGTransferErrors.message(error)))
                continue
            }
            guard details.relation.kind != .sequence else {
                report.record(TransferIssue(location: ref.qualifiedName, message: "A sequence isn’t a table, so it wasn’t copied."))
                continue
            }
            let name = copy.renames[ref].flatMap { $0.isEmpty ? nil : $0 } ?? ref.name
            items.append(Item(source: ref, target: PGRelationRef(database: copy.targetDatabase, schema: copy.targetSchema, name: name), details: details))
        }
        let targets = items.map(\.target)
        if let repeated = targets.first(where: { target in targets.filter { $0 == target }.count > 1 }) {
            throw TransferError("Two tables would be pasted as \(TransferText.quoted(repeated.name)). Give one of them another name.")
        }
        for index in items.indices {
            items[index].existingKind = try await Self.relationKind(items[index].target, session: target)
        }
        return items
    }

    /// The relation a foreign key of `item`'s source points at, in the source's database.
    private static func referenced(_ constraint: PGConstraint, from item: Item) -> PGRelationRef? {
        constraint.foreignKey.map { PGRelationRef(database: item.source.database, schema: $0.table.schema, name: $0.table.name) }
    }

    /// Tables that others among them refer to first, so rows going into existing tables meet their foreign keys.
    private static func referencedFirst(_ items: [Item]) -> [Item] {
        var ordered: [Item] = []
        var placed = Set<PGRelationRef>()
        var visiting = Set<PGRelationRef>()
        let bySource = Dictionary(items.map { ($0.source, $0) }, uniquingKeysWith: { first, _ in first })
        func place(_ item: Item) {
            guard !placed.contains(item.source), visiting.insert(item.source).inserted else { return }
            for constraint in item.details.constraints where constraint.kind == .foreignKey {
                if let referenced = referenced(constraint, from: item), referenced != item.source, let other = bySource[referenced] { place(other) }
            }
            placed.insert(item.source)
            ordered.append(item)
        }
        for item in items { place(item) }
        return ordered
    }

    /// `pg_class.relkind` of a relation, or nil when it isn't there.
    static func relationKind(_ ref: PGRelationRef, session: any PostgresSession) async throws -> String? {
        let result = try await session.query(
            "SELECT c.relkind::text FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = $1 AND c.relname = $2",
            parameters: [ref.schema, ref.name], in: ref.database
        )
        return result.rows.first?.first ?? nil
    }

    /// Refuses a copy whose target is its own source: the same name on a server the sessions share, or a relation the
    /// server says is the same one (the same server process, database and table, reached under another host name).
    private func checkNotOntoThemselves(_ items: [Item]) async throws {
        let sharesServer = source === target || !Set(source.profile.hosts).isDisjoint(with: target.profile.hosts)
        for item in items {
            if sharesServer, item.source == item.target {
                throw TransferError("\(item.source.qualifiedName) can’t be copied onto itself. Choose another name, schema or database for the copy.")
            }
            guard item.existingKind != nil else { continue }
            let sourceIdentity = try await Self.identity(of: item.source, session: source)
            let targetIdentity = try await Self.identity(of: item.target, session: target)
            if let sourceIdentity, sourceIdentity == targetIdentity {
                throw TransferError("\(item.target.qualifiedName) is \(item.source.qualifiedName) itself, reached another way, so it can’t be copied onto. "
                                    + "Choose another name for the copy.")
            }
        }
        // A target that's another source, on the same server, would be written while it's still to be read.
        if sharesServer {
            let sources = Set(items.map(\.source))
            if let onto = items.first(where: { sources.contains($0.target) && $0.target != $0.source }) {
                throw TransferError("\(onto.source.qualifiedName) can’t be pasted as \(onto.target.qualifiedName), which is being copied too. Give it another name.")
            }
        }
    }

    /// What makes a relation one and the same: its server process's start, its database's and its own OID.
    private static func identity(of ref: PGRelationRef, session: any PostgresSession) async throws -> [String?]? {
        do {
            let result = try await session.query(
                "SELECT pg_catalog.pg_postmaster_start_time()::text, d.oid::text, $1::regclass::oid::text FROM pg_catalog.pg_database d "
                    + "WHERE d.datname = pg_catalog.current_database()",
                parameters: [ref.qualifiedName], in: ref.database
            )
            return result.rows.first
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }

    /// Drops or empties the targets that are there, all in one statement so they may refer to each other; when the
    /// server refuses that (a table outside the copy refers to one), each is handled with its own table.
    private mutating func prepareExisting(_ items: inout [Item]) async throws {
        let existing = items.indices.filter { items[$0].existingKind != nil }
        guard !existing.isEmpty else { return }
        switch copy.existing {
        case .append:
            return
        case .truncate:
            let tables = existing.filter { ["r", "p"].contains(items[$0].existingKind) }
            guard !tables.isEmpty else { return }
            do {
                _ = try await target.execute("TRUNCATE " + tables.map { items[$0].target.qualifiedName }.joined(separator: ", "), in: copy.targetDatabase)
            } catch let error where error is PGError {
                for index in tables { items[index].truncatesAlone = true }
            }
        case .replace:
            let names = existing.map { items[$0].target.qualifiedName }
            let kinds = Set(existing.map { items[$0].existingKind ?? "r" })
            if kinds.count == 1, let kind = kinds.first {
                do {
                    _ = try await target.execute("DROP " + Self.dropWord(kind) + " " + names.joined(separator: ", "), in: copy.targetDatabase)
                    for index in existing { items[index].existingKind = nil }
                    return
                } catch let error where error is PGError {}
            }
            for index in existing {
                do {
                    _ = try await target.execute("DROP " + Self.dropWord(items[index].existingKind ?? "r") + " " + items[index].target.qualifiedName, in: copy.targetDatabase)
                    items[index].existingKind = nil
                } catch let error as PGError {
                    report.record(TransferIssue(location: items[index].target.qualifiedName, message: PGTransferErrors.message(error) + " It wasn’t replaced."))
                    items[index].existingKind = Self.kept
                }
            }
        }
    }

    /// The `existingKind` of a target the server wouldn't drop.
    private static let kept = "kept"

    static func dropWord(_ kind: String) -> String {
        switch kind {
        case "v": "VIEW"
        case "m": "MATERIALIZED VIEW"
        case "f": "FOREIGN TABLE"
        case "S": "SEQUENCE"
        default: "TABLE"
        }
    }

    // MARK: One table

    /// Copies one table in a transaction of its own on the target: made (when it isn't there), emptied (when asked
    /// and not done already), its rows, then its keys, checks and indexes, and its sequences set past its rows.
    private mutating func copyTable(_ item: inout Item) async throws -> PGRowPipe.Outcome {
        if let kind = item.existingKind, !["r", "p"].contains(kind) {
            throw TransferError("\(item.target.qualifiedName) is a \(Self.kindName(kind)), so rows can’t be copied into it. Replace it, or choose another name.")
        }
        if item.existingKind == nil, !copy.createsTables {
            throw TransferError("\(item.target.qualifiedName) isn’t there, and the copy doesn’t create tables.")
        }
        let isTable = [.table, .partitionedTable].contains(item.details.relation.kind)
        let creates = item.existingKind == nil
        let sourceColumns = item.details.columns.filter { $0.generatedExpression == nil }
        var columns = sourceColumns.map(\.name)
        if !creates {
            let targetColumns = Set(try await services.columns(item.target, target).filter { $0.generatedExpression == nil }.map { ScalarName($0.name) })
            columns = columns.filter { targetColumns.contains(ScalarName($0)) }
            guard !columns.isEmpty || !copy.copiesRows else {
                throw TransferError("\(item.target.qualifiedName) has none of the source’s columns, so no rows could be copied into it.")
            }
        }
        let item0 = item
        let copiesRows = copy.copiesRows
        let stop = stop
        let reporterBox = PGTransferBox(reporter)
        let base = reporter.progress.documents
        defer { reporter = reporterBox.value }
        let outcome = try await PGConnections.with(target, database: copy.targetDatabase) { connection -> PGRowPipe.Outcome in
            do {
                _ = try await connection.execute("BEGIN", parameters: [])
                var sequences: [(sequence: String, column: String)] = []
                if creates {
                    sequences = try await Self.createTable(item0, isTable: isTable, on: connection)
                } else if item0.truncatesAlone {
                    _ = try await connection.execute("TRUNCATE " + item0.target.qualifiedName, parameters: [])
                }
                var outcome = PGRowPipe.Outcome(rows: 0, wasStopped: false)
                if copiesRows, !columns.isEmpty {
                    let list = PGTransferNames.columnList(columns)
                    let read = isTable && item0.details.relation.kind == .table
                        ? "COPY " + item0.source.qualifiedName + " " + list + " TO STDOUT"
                        : "COPY (SELECT " + columns.map(PostgresSQL.quoteIdentifier).joined(separator: ", ") + " FROM " + item0.source.qualifiedName + ") TO STDOUT"
                    outcome = try await PGConnections.with(source, database: item0.source.database) { sourceConnection in
                        try await PGRowPipe.run(read, from: sourceConnection, "COPY " + item0.target.qualifiedName + " " + list + " FROM STDIN", into: connection,
                                                stop: stop) { rows in
                            reporterBox.value.progress.documents = base + rows
                            reporterBox.value.report()
                        }
                    }
                }
                if creates, isTable {
                    try await Self.addKeysAndIndexes(item0, on: connection)
                }
                if creates {
                    try await Self.setSequences(item0, sequences: sequences, on: connection)
                }
                _ = try await connection.execute("COMMIT", parameters: [])
                return outcome
            } catch {
                await PGConnections.rollBack(connection)
                throw error
            }
        }
        reporterBox.value.progress.documents = base + outcome.rows
        item.created = creates && isTable
        return outcome
    }

    private static func kindName(_ kind: String) -> String {
        switch kind {
        case "v": "view"
        case "m": "materialized view"
        case "f": "foreign table"
        case "S": "sequence"
        default: "relation"
        }
    }

    /// Makes the target table from the source's columns, with sequences of its own for columns whose default takes
    /// the source's (as `serial` columns' do), and its comments. A view's or a partitioned table's copy is a plain
    /// table; a view's has its columns and nothing more. Returns the sequences made, by column.
    private static func createTable(_ item: Item, isTable: Bool, on connection: any PostgresConnection) async throws -> [(sequence: String, column: String)] {
        var sequences: [(sequence: String, column: String)] = []
        var definitions: [String] = []
        for column in item.details.columns {
            guard isTable else {
                definitions.append(PostgresSQL.quoteIdentifier(column.name) + " " + column.type.name)
                continue
            }
            if column.identity == .none, column.generatedExpression == nil, let expression = column.defaultExpression,
               PGTableDefinition.sequence(inDefault: expression) != nil {
                let name = try await unusedName(PGTableDefinition.clipped(item.target.name + "_" + column.name + "_seq"), schema: item.target.schema, on: connection)
                let qualified = PGTransferNames.qualified(item.target.schema, name)
                _ = try await connection.execute("CREATE SEQUENCE " + qualified, parameters: [])
                sequences.append((qualified, column.name))
                definitions.append(PGTableDefinition.column(column, defaultExpression: "nextval(" + PGValues.literal(qualified) + "::regclass)"))
            } else {
                definitions.append(PGTableDefinition.column(column))
            }
        }
        _ = try await connection.execute(PGTableDefinition.createTable(item.target.qualifiedName, columns: definitions), parameters: [])
        for (sequence, column) in sequences {
            let owner = item.target.qualifiedName + "." + PostgresSQL.quoteIdentifier(column)
            _ = try await connection.execute("ALTER SEQUENCE " + sequence + " OWNED BY " + owner, parameters: [])
        }
        if let comment = item.details.relation.comment {
            _ = try await connection.execute("COMMENT ON TABLE " + item.target.qualifiedName + " IS " + PGValues.literal(comment), parameters: [])
        }
        for column in item.details.columns {
            guard let comment = column.comment else { continue }
            _ = try await connection.execute("COMMENT ON COLUMN " + item.target.qualifiedName + "." + PostgresSQL.quoteIdentifier(column.name) + " IS "
                                             + PGValues.literal(comment), parameters: [])
        }
        return sequences
    }

    /// `name`, or `name_2`, `name_3`… when a relation in the schema has it.
    private static func unusedName(_ name: String, schema: String, on connection: any PostgresConnection) async throws -> String {
        var candidate = name
        var number = 2
        while true {
            let found = try await connection.query(
                "SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = $1 AND c.relname = $2",
                parameters: [schema, candidate]
            )
            if found.rows.isEmpty { return candidate }
            candidate = PGTableDefinition.clipped(name + "_\(number)")
            number += 1
        }
    }

    /// The source's primary key, unique, exclusion and check constraints and its other indexes, renamed for the
    /// copy's name when it has another.
    private static func addKeysAndIndexes(_ item: Item, on connection: any PostgresConnection) async throws {
        let table = item.target.qualifiedName
        for constraint in PGTableDefinition.keyAndCheckConstraints(item.details) {
            let name = PGTableDefinition.renamed(constraint.name, from: item.source.name, to: item.target.name)
            _ = try await connection.execute(PGTableDefinition.addConstraint(name, definition: constraint.definition, to: table, isPartitioned: false), parameters: [])
        }
        for index in PGTableDefinition.standaloneIndexes(item.details) {
            let name = PGTableDefinition.renamed(index.name, from: item.source.name, to: item.target.name)
            guard let statement = PGTableDefinition.index(index.definition, named: name, on: table) else { continue }
            _ = try await connection.execute(statement, parameters: [])
        }
    }

    /// Sets the copy's sequences, and its identity columns' own, past the largest value its rows hold.
    private static func setSequences(_ item: Item, sequences: [(sequence: String, column: String)], on connection: any PostgresConnection) async throws {
        let table = item.target.qualifiedName
        var targets = sequences.map { (PGValues.literal($0.sequence), $0.column) }
        for column in item.details.columns where column.identity != .none {
            targets.append(("pg_catalog.pg_get_serial_sequence(" + PGValues.literal(table) + ", " + PGValues.literal(column.name) + ")", column.name))
        }
        for (sequence, column) in targets {
            let name = PostgresSQL.quoteIdentifier(column)
            _ = try await connection.execute(
                "SELECT pg_catalog.setval(" + sequence + ", greatest(max(" + name + "), 1), true) FROM " + table + " HAVING max(" + name + ") IS NOT NULL",
                parameters: []
            )
        }
    }

    /// The foreign keys among the tables the copy made: each pointing at the copy of the table it pointed at. One the
    /// target refuses is an issue.
    private mutating func addForeignKeys(_ created: [Item], copied: [PGRelationRef: PGRelationRef]) async throws {
        for item in created {
            for constraint in item.details.constraints where constraint.kind == .foreignKey {
                guard let referenced = Self.referenced(constraint, from: item), let copyOfReferenced = copied[referenced] else { continue }
                guard let definition = PGTableDefinition.foreignKey(constraint.definition, referencing: copyOfReferenced.qualifiedName) else { continue }
                let name = PGTableDefinition.renamed(constraint.name, from: item.source.name, to: item.target.name)
                do {
                    _ = try await target.execute(PGTableDefinition.addConstraint(name, definition: definition, to: item.target.qualifiedName, isPartitioned: false),
                                                 in: copy.targetDatabase)
                } catch let error as PGError {
                    let message = "The foreign key \(TransferText.quoted(name)) wasn’t added: " + PGTransferErrors.message(error)
                    report.record(TransferIssue(location: item.target.qualifiedName, message: message))
                }
            }
        }
    }
}
