import Foundation

/// A kind’s own table copy, which a copy between two of its sessions hands its whole job to: MySQL’s, which makes each
/// table from `SHOW CREATE TABLE` (an AUTO_INCREMENT column needs its key from the start). Optional: without it, the
/// copy makes tables from the catalog’s details.
protocol RelationalKindCopying: Sendable {
    func copy(_ copy: RelationalTableCopy, from source: any RelationalSession, to target: any RelationalSession, stop: TransferStopSignal,
              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport
}

/// Copies tables from one session to another (or the same one), a table at a time.
struct RelationalCopyRunner {
    let copy: RelationalTableCopy
    let source: any RelationalSession
    let target: any RelationalSession
    let stop: TransferStopSignal
    var reporter: ProgressReporter
    var report = TransferReport()
    /// Where progress goes, for a kind’s own copy.
    private let progress: @Sendable (TransferProgress) -> Void

    init(copy: RelationalTableCopy, source: any RelationalSession, target: any RelationalSession, stop: TransferStopSignal,
         progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.copy = copy
        self.source = source
        self.target = target
        self.stop = stop
        self.progress = progress
        reporter = ProgressReporter(send: progress)
    }

    /// One table to copy.
    private struct Item {
        var source: RelationalObjectRef
        var target: RelationalObjectRef
        var details: RelationalTableDetails
        /// The target’s kind when it’s there before the copy.
        var existingKind: RelationalObjectKind?
        /// The target couldn’t be emptied or replaced, so nothing is copied into it (its issue is reported already).
        var isKept = false
        /// The copy made the target, so its foreign keys are made too.
        var created = false
    }

    /// What copying one table’s rows did.
    private struct Outcome {
        var rows = 0
        var wasStopped = false
    }

    private var sourceDialect: any RelationalDialect { source.dialect }
    private var targetDialect: any RelationalDialect { target.dialect }

    mutating func run() async throws -> TransferReport {
        if target.isReadOnly { throw DatabaseError.readOnly }
        guard source.kind.windowKind == target.kind.windowKind else {
            throw TransferError("Tables can be copied only between databases of the same kind, and these are \(source.kind.displayName) and \(target.kind.displayName).")
        }
        if let kind = targetDialect as? any RelationalKindCopying {
            return try await kind.copy(copy, from: source, to: target, stop: stop, progress: progress)
        }
        let needsSchema = targetDialect.capabilities.contains(.schemas)
        guard !copy.targetDatabase.isEmpty, !needsSchema || !copy.targetSchema.isEmpty else {
            throw TransferError(needsSchema ? "Choose a database and a schema to paste into." : "Choose a database to paste into.")
        }
        let clock = ContinuousClock()
        let start = clock.now
        var items = try await resolve()
        try await checkNotOntoThemselves(items)
        items = Self.referencedFirst(items)

        if copy.copiesRows {
            var expected: Int? = 0
            for item in items {
                guard let count = try await RelationalRowCounts.rows(of: item.source, session: source) else {
                    expected = nil
                    break
                }
                expected? += count
            }
            reporter.progress.expectedDocuments = expected
        }
        reporter.progress.item = items.first.map { RelationalTransferNames.display($0.source) }
        reporter.reportNow()

        try await prepareExisting(&items)
        var copied: [RelationalObjectRef: RelationalObjectRef] = [:]
        for index in items.indices {
            if stop.isStopped {
                report.wasStopped = true
                break
            }
            reporter.progress.item = RelationalTransferNames.display(items[index].source)
            reporter.report()
            var part = TransferReport.Part(name: RelationalTransferNames.display(items[index].target))
            if items[index].isKept {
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
                report.parts.append(part)
                if outcome.wasStopped {
                    report.wasStopped = true
                    break
                }
            } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                part.failed = 1
                report.parts.append(part)
                report.failed += 1
                report.record(TransferIssue(location: RelationalTransferNames.display(items[index].source), message: RelationalTransferErrors.message(error)))
            }
        }
        if copy.copiesForeignKeys, !report.wasStopped {
            try await addForeignKeys(items.filter(\.created), copied: copied)
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.item = nil
        reporter.reportNow()
        return report
    }

    // MARK: Planning

    /// The tables to copy, each once, with their definitions and where they go. A source that isn’t there, or isn’t a
    /// table or view, is an issue.
    private mutating func resolve() async throws -> [Item] {
        var items: [Item] = []
        var seen = Set<RelationalObjectRef>()
        for ref in copy.sources where seen.insert(ref).inserted {
            let details: RelationalTableDetails
            do {
                details = try await sourceDialect.catalog.details(of: ref, session: source)
            } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                report.record(TransferIssue(location: RelationalTransferNames.display(ref), message: RelationalTransferErrors.message(error)))
                continue
            }
            guard details.object.kind.hasRows, details.object.kind != .synonym else {
                let message = "A \(details.object.kind.displayName.lowercased()) isn’t a table, so it wasn’t copied."
                report.record(TransferIssue(location: RelationalTransferNames.display(ref), message: message))
                continue
            }
            let name = copy.renames[ref].flatMap { $0.isEmpty ? nil : $0 } ?? ref.name
            items.append(Item(source: ref, target: RelationalObjectRef(database: copy.targetDatabase, schema: copy.targetSchema, name: name), details: details))
        }
        let targets = items.map(\.target)
        if let repeated = targets.first(where: { target in targets.filter { $0 == target }.count > 1 }) {
            throw TransferError("Two tables would be pasted as \(TransferText.quoted(repeated.name)). Give one of them another name.")
        }
        guard !items.isEmpty else { return [] }
        let existing = try await targetDialect.catalog.objects(in: copy.targetSchema, database: copy.targetDatabase, session: target)
        for index in items.indices {
            items[index].existingKind = existing.first { $0.ref.name == items[index].target.name }?.kind
        }
        return items
    }

    /// Tables that others among them refer to first, so rows going into existing tables meet their foreign keys.
    private static func referencedFirst(_ items: [Item]) -> [Item] {
        var ordered: [Item] = []
        var placed = Set<RelationalObjectRef>()
        var visiting = Set<RelationalObjectRef>()
        let bySource = Dictionary(items.map { ($0.source, $0) }, uniquingKeysWith: { first, _ in first })
        func place(_ item: Item) {
            guard !placed.contains(item.source), visiting.insert(item.source).inserted else { return }
            let definition = RelationalTableDefinition(details: item.details, targetName: item.target.name, maxLength: .max)
            for referenced in definition.referencedTables where referenced != item.source {
                if let other = bySource[referenced] { place(other) }
            }
            placed.insert(item.source)
            ordered.append(item)
        }
        for item in items { place(item) }
        return ordered
    }

    /// Refuses a copy whose target is its own source: the same name through the same session, a target that’s another
    /// source being read, or an object the server says is the same one reached through another connection.
    private func checkNotOntoThemselves(_ items: [Item]) async throws {
        let sameSession = source === target
        for item in items {
            if sameSession, item.source == item.target {
                throw TransferError("\(RelationalTransferNames.display(item.source)) can’t be copied onto itself. Choose another name, schema or database for the copy.")
            }
            guard item.existingKind != nil, let sourceSQL = RelationalTransferKind(sourceDialect).identitySQL(for: item.source),
                  let targetSQL = RelationalTransferKind(targetDialect).identitySQL(for: item.target) else { continue }
            let sourceIdentity = try await Self.identity(sourceSQL, database: item.source.database, session: source)
            let targetIdentity = try await Self.identity(targetSQL, database: item.target.database, session: target)
            if let sourceIdentity, !sourceIdentity.contains(nil), sourceIdentity == targetIdentity {
                throw TransferError("\(RelationalTransferNames.display(item.target)) is \(RelationalTransferNames.display(item.source)) itself, reached another way, "
                                    + "so it can’t be copied onto. Choose another name for the copy.")
            }
        }
        // A target that’s another source would be written while it’s still to be read.
        if sameSession {
            let sources = Set(items.map(\.source))
            if let onto = items.first(where: { sources.contains($0.target) && $0.target != $0.source }) {
                throw TransferError("\(RelationalTransferNames.display(onto.source)) can’t be pasted as \(RelationalTransferNames.display(onto.target)), "
                                    + "which is being copied too. Give it another name.")
            }
        }
    }

    /// The row a kind’s identity query gives, or nil when it can’t be read.
    private static func identity(_ sql: String, database: String, session: any RelationalSession) async throws -> RelationalRow? {
        do {
            return try await session.query(sql, in: database).rows.first
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }

    /// Empties or drops the targets that are there, as `existing` says, the ones that refer to others first. A target
    /// the server won’t empty or drop is an issue, and nothing is copied into it.
    private mutating func prepareExisting(_ items: inout [Item]) async throws {
        let existing = items.indices.filter { items[$0].existingKind != nil }.reversed()
        guard !existing.isEmpty else { return }
        switch copy.existing {
        case .append:
            return
        case .truncate:
            for index in existing where [.table, .partitionedTable].contains(items[index].existingKind) {
                let ref = items[index].target
                do {
                    try await runOnTarget(targetDialect.truncate([ref], options: []))
                } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                    do {
                        try await runOnTarget(["DELETE FROM " + targetDialect.qualifiedName(ref)])
                    } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                        report.record(TransferIssue(location: RelationalTransferNames.display(ref),
                                                    message: RelationalTransferErrors.message(error) + " It wasn’t emptied, so nothing was copied into it."))
                        items[index].isKept = true
                    }
                }
            }
        case .replace:
            // A table another one refers to can’t go first; what failed is tried again while drops still succeed.
            var remaining = Array(existing)
            var failures: [Int: any Error] = [:]
            while !remaining.isEmpty {
                var next: [Int] = []
                for index in remaining {
                    let item = items[index]
                    do {
                        try await runOnTarget(targetDialect.drop(.object(item.target, item.existingKind ?? .table), cascade: false))
                        items[index].existingKind = nil
                        failures[index] = nil
                    } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                        failures[index] = error
                        next.append(index)
                    }
                }
                if next.count == remaining.count { break }
                remaining = next
            }
            for (index, error) in failures.sorted(by: { $0.key < $1.key }) {
                report.record(TransferIssue(location: RelationalTransferNames.display(items[index].target),
                                            message: RelationalTransferErrors.message(error) + " It wasn’t replaced."))
                items[index].isKept = true
            }
        }
    }

    private func runOnTarget(_ statements: [String]) async throws {
        try await target.withConnection(to: copy.targetDatabase) { connection in
            try await RelationalConnections.run(statements, on: connection)
        }
    }

    // MARK: One table

    /// Copies one table in a transaction of its own on the target: made (when it isn’t there), its rows, then its keys,
    /// checks and indexes. A key or index the target refuses is an issue, and the rest goes on.
    private mutating func copyTable(_ item: inout Item) async throws -> Outcome {
        let display = RelationalTransferNames.display(item.target)
        if let kind = item.existingKind, ![.table, .partitionedTable].contains(kind) {
            throw TransferError("\(display) is a \(kind.displayName.lowercased()), so rows can’t be copied into it. Replace it, or choose another name.")
        }
        let creates = item.existingKind == nil
        if creates, !copy.createsTables {
            throw TransferError("\(display) isn’t there, and the copy doesn’t create tables.")
        }
        let definition = RelationalTableDefinition(details: item.details, targetName: item.target.name, maxLength: targetDialect.ddlOptions.maxIdentifierLength)
        let writesAlways = RelationalTransferKind(targetDialect).writesAlwaysIdentity
        let columns: [RelationalColumnInfo]
        // Identity columns whose values the copy keeps, but which the target always numbers itself.
        let numbered: [String]
        if creates {
            columns = definition.writtenColumns(keepsIdentity: copy.keepsIdentity, writesAlwaysIdentity: writesAlways)
            numbered = writesAlways ? [] : definition.writtenColumns(keepsIdentity: copy.keepsIdentity).filter { $0.identity == .always }.map(\.name)
        } else {
            let sourceNames = Set(item.details.columns.map(\.name))
            let shared = try await targetDialect.catalog.columns(of: item.target, session: target)
                .filter { $0.acceptsTransferValues && (copy.keepsIdentity || !$0.isIdentity) && sourceNames.contains($0.name) }
            columns = shared.filter { writesAlways || $0.identity != .always }
            numbered = writesAlways ? [] : shared.filter { $0.identity == .always }.map(\.name)
            guard !columns.isEmpty || !copy.copiesRows else {
                throw TransferError("\(display) has none of the source’s columns, so no rows could be copied into it.")
            }
        }
        let transactional = targetDialect.capabilities.contains(.transactionalDDL)
        let item0 = item
        var created = false
        var issues: [TransferIssue] = []
        let outcome: Outcome
        do {
            outcome = try await RelationalConnections.with(target, database: copy.targetDatabase) { connection -> Outcome in
                do {
                    if transactional { _ = try await connection.execute(targetDialect.transactionVerbs.begin) }
                    if creates {
                        try await RelationalConnections.run(targetDialect.createTable(item0.target, columns: definition.columns, comment: item0.details.object.comment ?? ""),
                                                            on: connection)
                        created = true
                    }
                    if !transactional { _ = try await connection.execute(targetDialect.transactionVerbs.begin) }
                    var outcome = Outcome()
                    if copy.copiesRows, !columns.isEmpty {
                        outcome = try await copyRows(item0, columns: columns, into: connection)
                    }
                    if creates {
                        issues = try await addKeysAndIndexes(definition, item: item0, on: connection)
                    }
                    _ = try await connection.execute(targetDialect.transactionVerbs.commit)
                    return outcome
                } catch {
                    await RelationalConnections.rollBack(connection, dialect: targetDialect)
                    throw error
                }
            }
        } catch {
            if created, !transactional { await dropTable(item0.target) }
            throw error
        }
        if copy.copiesRows, !numbered.isEmpty {
            report.record(TransferIssue(location: display, message: Self.numberedNote(numbered, kind: targetDialect.kind)))
        }
        for issue in issues { report.record(issue) }
        item.created = creates && definition.isTable
        return outcome
    }

    /// What a copy says of identity columns whose values it kept but the target numbers itself: "Amazon Redshift numbers
    /// “id” itself and takes no values for it, so the copied rows got new ones."
    static func numberedNote(_ columns: [String], kind: DatabaseKind) -> String {
        let names = TransferText.list(columns.map { TransferText.quoted($0) })
        return kind.displayName + " numbers " + names + " itself and takes no values for " + (columns.count == 1 ? "it" : "them")
            + ", so the copied rows got new ones."
    }

    /// Streams the source’s rows into the target: inside the server when the kind copies there and both sessions reach it,
    /// through the kind’s bulk load when the copy may use it and it takes the columns, INSERT statements otherwise.
    private mutating func copyRows(_ item: Item, columns: [RelationalColumnInfo], into connection: any RelationalConnection) async throws -> Outcome {
        if let inServer = targetDialect as? any RelationalInServerCopying, await inServer.copiesInServer(from: source, to: target) {
            let copied = try await inServer.copyRowsInServer(from: item.source, to: item.target, columns: columns, on: connection, stop: stop)
            reporter.progress.documents += copied.rows
            reporter.report()
            return Outcome(rows: copied.rows, wasStopped: copied.wasStopped)
        }
        let select = sourceDialect.selectSQL(RelationalTableQuery(object: item.source, columns: columns.map { sourceDialect.quoteIdentifier($0.name) }))
        let reporterBox = RelationalTransferBox(reporter)
        let base = reporter.progress.documents
        defer { reporter = reporterBox.value }
        var loader: (any RelationalBulkLoading)?
        if copy.usesBulkLoad, let found = RelationalTransferKind.bulkLoader(for: target), found.transferRefusal(for: columns) == nil {
            loader = found
        }
        let outcome: Outcome
        if let loader {
            outcome = try await bulkRows(select, item: item, columns: columns, loader: loader, into: connection) { rows in
                reporterBox.value.progress.documents = base + rows
                reporterBox.value.report()
            }
        } else {
            outcome = try await insertRows(select, item: item, columns: columns, into: connection) { rows in
                reporterBox.value.progress.documents = base + rows
                reporterBox.value.report()
            }
        }
        reporterBox.value.progress.documents = base + outcome.rows
        return outcome
    }

    /// Rows read a batch at a time and written as INSERT statements on the target’s connection, with the kind’s identity
    /// insert around them when identity values are kept.
    private func insertRows(_ select: String, item: Item, columns: [RelationalColumnInfo], into connection: any RelationalConnection,
                            sent: @escaping @Sendable (Int) -> Void) async throws -> Outcome {
        let targetDialect = targetDialect
        let identity: (enable: [String], disable: [String]) = columns.contains(where: \.isIdentity)
            ? RelationalTransferKind(targetDialect).identityInsertStatements(for: item.target) : ([], [])
        try await RelationalConnections.run(identity.enable, on: connection)
        let resultColumns = columns.map { RelationalColumn(name: $0.name, type: $0.type) }
        let perStatement = min(max(copy.batchSize, 1), RelationalImportRunner.maxRowsPerStatement)
        let count = RelationalTransferBox(0)
        let stop = stop
        let target = item.target
        var stopped = false
        do {
            _ = try await RelationalConnections.with(source, database: item.source.database) { sourceConnection in
                try await sourceConnection.stream(select, parameters: [], batchSize: max(copy.batchSize, 1), columns: { _ in }, rows: { rows in
                    var start = 0
                    while start < rows.count {
                        var end = start
                        var bytes = 0
                        while end < rows.count, end - start < perStatement,
                              end == start || bytes + rows[end].reduce(0, { $0 + ($1?.utf8.count ?? 4) }) <= RelationalImportRunner.maxStatementBytes {
                            bytes += rows[end].reduce(0) { $0 + ($1?.utf8.count ?? 4) }
                            end += 1
                        }
                        let chunk = Array(rows[start..<end])
                        start = end
                        try await RelationalConnections.run(targetDialect.insertStatements(into: target, columns: resultColumns, rows: chunk, rowsPerStatement: chunk.count),
                                                            on: connection)
                        count.value += chunk.count
                    }
                    sent(count.value)
                    if stop.isStopped { throw RelationalTransferStopped() }
                })
            }
        } catch is RelationalTransferStopped {
            stopped = true
        }
        try await RelationalConnections.run(identity.disable, on: connection)
        return Outcome(rows: count.value, wasStopped: stopped)
    }

    /// Rows read a batch at a time on one task and bulk-loaded on another, through a channel that holds a few batches.
    private func bulkRows(_ select: String, item: Item, columns: [RelationalColumnInfo], loader: any RelationalBulkLoading, into connection: any RelationalConnection,
                          sent: @escaping @Sendable (Int) -> Void) async throws -> Outcome {
        let channel = RelationalRowChannel()
        let stopped = LockedValue(false)
        let read = LockedValue(0)
        let source = source
        let stop = stop
        let batchSize = max(copy.batchSize, 1)
        let target = item.target
        let loaded: Int? = try await withThrowingTaskGroup(of: Int?.self) { group in
            group.addTask {
                do {
                    _ = try await RelationalConnections.with(source, database: item.source.database) { sourceConnection in
                        try await sourceConnection.stream(select, parameters: [], batchSize: batchSize, columns: { _ in }, rows: { rows in
                            try await channel.send(rows)
                            let total = read.withLock { count -> Int in
                                count += rows.count
                                return count
                            }
                            sent(total)
                            if stop.isStopped {
                                stopped.set(true)
                                throw RelationalTransferStopped()
                            }
                        })
                    }
                    await channel.finish()
                } catch is RelationalTransferStopped {
                    await channel.finish()
                } catch {
                    await channel.fail(error)
                    throw error
                }
                return nil
            }
            group.addTask {
                do {
                    return try await loader.load(channel.stream(), into: target, columns: columns, on: connection)
                } catch {
                    await channel.fail(error)
                    throw error
                }
            }
            var loaded: Int?
            do {
                for try await result in group {
                    if let result { loaded = result }
                }
            } catch {
                group.cancelAll()
                throw error
            }
            return loaded
        }
        return Outcome(rows: loaded ?? read.value, wasStopped: stopped.value)
    }

    /// The copy’s primary key, unique and check constraints, then its indexes when the copy takes them. One the target
    /// refuses is an issue; a failure that ends the transaction ends the table’s copy.
    private func addKeysAndIndexes(_ definition: RelationalTableDefinition, item: Item, on connection: any RelationalConnection) async throws -> [TransferIssue] {
        var issues: [TransferIssue] = []
        var statements: [(what: String, sql: [String])] = definition.keysAndChecks.map { draft in
            (Self.describe(draft), targetDialect.addConstraint(draft, to: item.target))
        }
        if copy.copiesIndexes {
            statements += definition.indexes.map { ("The index " + TransferText.quoted($0.name), targetDialect.createIndex($0, on: item.target)) }
        }
        for statement in statements {
            do {
                try await RelationalConnections.run(statement.sql, on: connection)
            } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                guard await connection.transactionStatus == .inTransaction else { throw error }
                issues.append(TransferIssue(location: RelationalTransferNames.display(item.target),
                                            message: statement.what + " wasn’t made: " + RelationalTransferErrors.message(error)))
            }
        }
        return issues
    }

    /// "The primary key “PK_orders”", "A check constraint".
    private static func describe(_ draft: RelationalConstraintDraft) -> String {
        let kind = switch draft.kind {
        case .primaryKey: "primary key"
        case .unique: "unique constraint"
        case .check: "check constraint"
        case .foreignKey: "foreign key"
        case .exclusion: "exclusion constraint"
        case .notNull, .default: "constraint"
        }
        return draft.name.isEmpty ? "A " + kind : "The " + kind + " " + TransferText.quoted(draft.name)
    }

    private func dropTable(_ ref: RelationalObjectRef) async {
        try? await runOnTarget(targetDialect.drop(.object(ref, .table), cascade: false))
    }

    /// The foreign keys among the tables the copy made, each pointing at the copy of the table it pointed at. One the
    /// target refuses is an issue.
    private mutating func addForeignKeys(_ created: [Item], copied: [RelationalObjectRef: RelationalObjectRef]) async throws {
        for item in created {
            let definition = RelationalTableDefinition(details: item.details, targetName: item.target.name, maxLength: targetDialect.ddlOptions.maxIdentifierLength)
            for draft in definition.foreignKeys(copied: copied) {
                do {
                    try await runOnTarget(targetDialect.addConstraint(draft, to: item.target))
                } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                    report.record(TransferIssue(location: RelationalTransferNames.display(item.target),
                                                message: Self.describe(draft) + " wasn’t added: " + RelationalTransferErrors.message(error)))
                }
            }
        }
    }
}
