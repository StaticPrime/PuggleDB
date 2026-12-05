import Foundation

/// Copying tables between SQLite databases, `main` and attached ones, through one connection or two (Paste Tables,
/// Duplicate Table, dragging between windows). Copies to and from other kinds go through exports and imports.
extension SQLiteDialect: RelationalKindCopying {
    func copy(_ copy: RelationalTableCopy, from source: any RelationalSession, to target: any RelationalSession, stop: TransferStopSignal,
              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport {
        var run = SQLiteTableCopy(dialect: self, copy: copy, source: source, target: target, stop: stop, progress: progress)
        return try await run.run()
    }
}

/// One copy, on a connection of the target's own. SQLite gives a table its keys, checks and foreign keys only as it
/// makes it, so a table the copy makes is the source's own CREATE TABLE under the new name: WITHOUT ROWID, STRICT,
/// AUTOINCREMENT (and its last number, when numbers are kept), generated columns and comments as they were, and the
/// foreign keys whose tables are copied too, pointing at their copies. A full-text or R*Tree table is made again with
/// its module; a view's copy is a table of its columns. Each table is made, filled and given its indexes in a
/// transaction of its own; one that fails is an issue, and the others go on.
///
/// Rows go from table to table in one statement (INSERT … SELECT) when the target's connection reaches the source's
/// file, which keeps every value as it is and waits on no lock. From another file they're read as SQL literals
/// (`quote()`), which keep each value's type too (a whole number in a column without a type stays one), and written a
/// batch at a time. A table the copy makes is filled with foreign keys off, so neither the order of the tables nor keys
/// that refer around in a circle matter, and rows whose keys then refer to no row are issues; rows going into a table
/// that was there meet its foreign keys as the connection enforces them, when the table's transaction ends.
struct SQLiteTableCopy {
    /// One table to copy.
    struct Item {
        var source: RelationalObjectRef
        var target: RelationalObjectRef
        var entry: SQLiteSchemaObjects.Entry
        /// The source's CREATE TABLE, read; nil for a view or a virtual table.
        var definition: SQLiteTableDefinition?
        /// The source's indexes that aren't its keys'.
        var indexes: [SQLiteSchemaObjects.Entry]
        var columns: [RelationalColumnInfo]
        /// The source's file (or its connection and database, without one), which tells a copy onto itself.
        var sourceFile: String
        var targetFile = ""
        /// AUTOINCREMENT's last number in the source.
        var sequence: Int64?
        /// "table" or "view" when the target is there before the copy.
        var existingType: String?
        /// The target couldn't be emptied or replaced, so nothing is copied into it (its issue is reported already).
        var isKept = false
        /// The copy made it with foreign keys, so its rows are checked against them at the end.
        var checksForeignKeys = false
    }

    struct Outcome {
        var rows = 0
        var wasStopped = false
    }

    typealias Columns = [(source: String, target: String)]

    let dialect: SQLiteDialect
    let copy: RelationalTableCopy
    let source: any RelationalSession
    let target: any RelationalSession
    let stop: TransferStopSignal
    /// The target's database: `main` or an attached one's name.
    let database: String
    var reporter: ProgressReporter
    var report = TransferReport()

    init(dialect: SQLiteDialect, copy: RelationalTableCopy, source: any RelationalSession, target: any RelationalSession, stop: TransferStopSignal,
         progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.dialect = dialect
        self.copy = copy
        self.source = source
        self.target = target
        self.stop = stop
        database = copy.targetDatabase.isEmpty ? target.defaultDatabase : copy.targetDatabase
        reporter = ProgressReporter(send: progress)
    }

    mutating func run() async throws -> TransferReport {
        let clock = ContinuousClock()
        let start = clock.now
        // Each connection has a temp of its own, and the copy's goes when the copy ends.
        if SQLiteNames.same(database, "temp") {
            throw TransferError("Tables can’t be pasted into temp, which belongs to one connection. Choose main or an attached database.")
        }
        var items = try await resolve()
        try Self.checkNotOntoThemselves(items, sameSession: source === target)
        items = Self.parentsFirst(items)
        if copy.copiesRows { reporter.progress.expectedDocuments = await expectedRows(items) }
        reporter.progress.item = items.first.map { RelationalTransferNames.display($0.source) }
        reporter.reportNow()
        if !items.isEmpty {
            let connection = try await target.openConnection(to: database)
            do {
                try await copyAll(&items, on: connection)
            } catch {
                await connection.close()
                throw error
            }
            await connection.close()
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.item = nil
        reporter.reportNow()
        return report
    }

    private mutating func copyAll(_ items: inout [Item], on connection: any RelationalConnection) async throws {
        let enforcesForeignKeys = try await Self.value("PRAGMA foreign_keys", on: connection) == "1"
        let reached = try await reachedFiles(on: connection)
        var copied: [String: String] = [:]
        for item in items { copied[Self.key(item.source.database, item.source.name)] = item.target.name }
        try await prepareExisting(&items, on: connection)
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
                let outcome = try await copyTable(&items[index], copied: copied, reached: reached, enforcesForeignKeys: enforcesForeignKeys, on: connection)
                part.documents = outcome.rows
                report.documents += outcome.rows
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
        if !report.wasStopped {
            try await checkForeignKeys(items.filter(\.checksForeignKeys), on: connection)
        }
    }

    // MARK: Planning

    /// The tables and views to copy, each once, with where they go. A source that isn't there, or that SQLite keeps for
    /// itself, is an issue.
    private mutating func resolve() async throws -> [Item] {
        var schemas: [String: SQLiteSchemaObjects] = [:]
        var files: [String: String] = [:]
        var items: [Item] = []
        var seen: Set<String> = []
        for ref in copy.sources {
            let schema = ref.database.isEmpty ? source.defaultDatabase : ref.database
            guard seen.insert(Self.key(schema, ref.name)).inserted else { continue }
            do {
                if SQLiteNames.same(schema, "temp") { throw TransferError("It’s in temp, which belongs to one connection, so it can’t be copied.") }
                let folded = SQLiteNames.folded(schema)
                if schemas[folded] == nil { schemas[folded] = try await SQLiteSchemaObjects.read(schema, session: source) }
                if files[folded] == nil { files[folded] = try await Self.file(of: schema, on: source) }
                guard let objects = schemas[folded], let file = files[folded] else { continue }
                guard let entry = objects.entry(ref.name) else { throw TransferError("No table or view has this name.") }
                if entry.isSystem || objects.shadowOwner(of: entry.name) != nil {
                    throw TransferError("SQLite keeps this table for itself, so it isn’t copied.")
                }
                let object = RelationalObjectRef(database: schema, schema: "", name: entry.name)
                let definition = entry.type == "table" && !entry.isVirtual ? entry.sql.flatMap(SQLiteTableDefinition.init(sql:)) : nil
                var sequence: Int64?
                if let definition, SQLiteTablePlanner.hasAutoIncrement(definition) {
                    let rows = try await source.query("SELECT seq FROM " + SQLiteNames.qualified(schema, "sqlite_sequence") + " WHERE name = "
                                                      + SQLiteNames.literal(entry.name), in: schema).rows
                    sequence = (rows.first?.first ?? nil).flatMap { Int64($0) }
                }
                let name = copy.renames[ref].flatMap { $0.isEmpty ? nil : $0 } ?? entry.name
                items.append(Item(source: object, target: RelationalObjectRef(database: database, schema: "", name: name), entry: entry, definition: definition,
                                  indexes: entry.type == "table" ? objects.indexes(on: entry.name).filter { $0.sql != nil } : [],
                                  columns: try await SQLiteCatalogReader().columns(of: object, session: source), sourceFile: file, sequence: sequence))
            } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                report.record(TransferIssue(location: RelationalTransferNames.display(ref), message: RelationalTransferErrors.message(error)))
            }
        }
        var targets: Set<String> = []
        for item in items where !targets.insert(SQLiteNames.folded(item.target.name)).inserted {
            throw TransferError("Two tables would be pasted as \(TransferText.quoted(item.target.name)). Give one of them another name.")
        }
        guard !items.isEmpty else { return [] }
        let existing = try await SQLiteSchemaObjects.read(database, session: target)
        let targetFile = try await Self.file(of: database, on: target)
        for index in items.indices {
            items[index].existingType = existing.entry(items[index].target.name)?.type
            items[index].targetFile = targetFile
        }
        return items
    }

    /// Refuses a copy onto its own source (the same file's table, through this connection or another), and a target
    /// that's another source, which would be written while it's still to be read.
    static func checkNotOntoThemselves(_ items: [Item], sameSession: Bool) throws {
        let sources = Set(items.map { $0.sourceFile + "\u{0}" + SQLiteNames.folded($0.source.name) })
        for item in items {
            let target = item.targetFile + "\u{0}" + SQLiteNames.folded(item.target.name)
            if target == item.sourceFile + "\u{0}" + SQLiteNames.folded(item.source.name) {
                if sameSession, SQLiteNames.same(item.source.database, item.target.database) {
                    throw TransferError("\(RelationalTransferNames.display(item.source)) can’t be copied onto itself. Choose another name or database for the copy.")
                }
                throw TransferError("\(RelationalTransferNames.display(item.target)) is \(RelationalTransferNames.display(item.source)) itself, reached another way, "
                                    + "so it can’t be copied onto. Choose another name for the copy.")
            }
            if sources.contains(target) {
                throw TransferError("\(RelationalTransferNames.display(item.source)) can’t be pasted as \(RelationalTransferNames.display(item.target)), "
                                    + "which is being copied too. Give it another name.")
            }
        }
    }

    /// Tables that others among them refer to first, so rows going into tables that are there meet their foreign keys.
    static func parentsFirst(_ items: [Item]) -> [Item] {
        let bySource = Dictionary(items.map { (key($0.source.database, $0.source.name), $0) }, uniquingKeysWith: { first, _ in first })
        var ordered: [Item] = []
        var placed: Set<String> = []
        var visiting: Set<String> = []
        func place(_ item: Item) {
            let id = key(item.source.database, item.source.name)
            guard !placed.contains(id), visiting.insert(id).inserted else { return }
            for written in item.definition.map(SQLiteConstraintNames.foreignKeys(of:)) ?? [] {
                if let parent = written.foreignKey?.table, let other = bySource[key(item.source.database, parent)] { place(other) }
            }
            placed.insert(id)
            ordered.append(item)
        }
        items.forEach(place)
        return ordered
    }

    /// The rows to copy in all, or nil when one table's can't be counted.
    private func expectedRows(_ items: [Item]) async -> Int? {
        var total = 0
        for item in items {
            let sql = "SELECT count(*) FROM " + SQLiteNames.qualified(item.source.database, item.source.name)
            guard let rows = try? await source.query(sql, in: item.source.database).rows, let count = (rows.first?.first ?? nil).flatMap({ Int($0) }) else {
                return nil
            }
            total += count
        }
        return total
    }

    /// Empties or drops the targets that are there, as `existing` says, the ones that refer to others first. A target
    /// SQLite won't empty or drop is an issue, and nothing is copied into it.
    private mutating func prepareExisting(_ items: inout [Item], on connection: any RelationalConnection) async throws {
        let existing = Array(items.indices.filter { items[$0].existingType != nil }.reversed())
        guard !existing.isEmpty else { return }
        switch copy.existing {
        case .append:
            return
        case .truncate:
            for index in existing where items[index].existingType == "table" {
                do {
                    _ = try await connection.execute("DELETE FROM " + SQLiteNames.qualified(database, items[index].target.name))
                } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                    report.record(TransferIssue(location: RelationalTransferNames.display(items[index].target),
                                                message: RelationalTransferErrors.message(error) + " It wasn’t emptied, so nothing was copied into it."))
                    items[index].isKept = true
                }
            }
        case .replace:
            // A table another one refers to can't go first; what failed is tried again while drops still succeed.
            var remaining = existing
            var failures: [Int: any Error] = [:]
            while !remaining.isEmpty {
                var next: [Int] = []
                for index in remaining {
                    let drop = items[index].existingType == "view" ? "DROP VIEW " : "DROP TABLE "
                    do {
                        _ = try await connection.execute(drop + SQLiteNames.qualified(database, items[index].target.name))
                        items[index].existingType = nil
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

    // MARK: One table

    /// Makes the table (when it isn't there), copies its rows, then its indexes and AUTOINCREMENT's last number, in a
    /// transaction of its own. An index SQLite refuses is an issue, and the rest goes on.
    private mutating func copyTable(_ item: inout Item, copied: [String: String], reached: [String: String], enforcesForeignKeys: Bool,
                                    on connection: any RelationalConnection) async throws -> Outcome {
        let display = RelationalTransferNames.display(item.target)
        if let type = item.existingType, type != "table" {
            throw TransferError("\(display) is a \(type), so rows can’t be copied into it. Replace it, or choose another name.")
        }
        let creates = item.existingType == nil
        if creates, !copy.createsTables {
            throw TransferError("\(display) isn’t there, and the copy doesn’t create tables.")
        }
        var statements: [String] = []
        let columns: Columns
        if creates {
            let made = try made(item, copied: copied)
            statements = made.statements
            item.checksForeignKeys = made.keepsForeignKeys
            columns = writtenColumns(item)
        } else {
            columns = try await existingColumns(item)
        }
        _ = try await connection.execute("PRAGMA foreign_keys = " + (enforcesForeignKeys && !creates ? "ON" : "OFF"))
        _ = try await connection.execute("BEGIN")
        do {
            // Keys within the table's own rows (a row referring to a later one) are met by the end.
            _ = try await connection.execute("PRAGMA defer_foreign_keys = ON")
            try await RelationalConnections.run(statements, on: connection)
            var outcome = Outcome()
            if copy.copiesRows, !columns.isEmpty {
                outcome = try await copyRows(item, columns: columns, reached: reached, on: connection)
                // A statement stopped part way takes its whole transaction back with it.
                if outcome.wasStopped, await connection.transactionStatus == .idle {
                    item.checksForeignKeys = false
                    return outcome
                }
            }
            var issues: [TransferIssue] = []
            if creates {
                if copy.copiesIndexes { issues = try await makeIndexes(item, on: connection) }
                if copy.keepsIdentity, let sequence = item.sequence { try await keepSequence(sequence, of: item.target, on: connection) }
            }
            _ = try await connection.execute("COMMIT")
            issues.forEach { report.record($0) }
            return outcome
        } catch {
            if await connection.transactionStatus != .idle { _ = try? await connection.execute("ROLLBACK") }
            item.checksForeignKeys = false
            throw error
        }
    }

    /// The statements that make the copy, and whether it keeps foreign keys.
    private func made(_ item: Item, copied: [String: String]) throws -> (statements: [String], keepsForeignKeys: Bool) {
        if item.entry.isVirtual {
            guard let virtual = SQLiteSchemaObjects.virtualTable(item.entry.sql) else {
                throw TransferError("PuggleDB can’t read how this virtual table is made, so it isn’t copied.")
            }
            let module = virtual.module.lowercased()
            guard module.hasPrefix("fts") || module.hasPrefix("rtree") else {
                throw TransferError("Its rows come from its module (\(virtual.module)), so it isn’t copied.")
            }
            if module.hasPrefix("fts"), virtual.arguments.lowercased().filter({ !$0.isWhitespace }).contains("content=") {
                throw TransferError("It keeps its text in another table or none, so it isn’t copied: copy that table, then make the full-text table again.")
            }
            let arguments = virtual.arguments.isEmpty ? "" : "(" + virtual.arguments + ")"
            return (["CREATE VIRTUAL TABLE " + SQLiteNames.qualified(item.target.database, item.target.name) + " USING " + virtual.module + arguments], false)
        }
        guard var definition = item.definition else {
            let drafts = item.columns.filter { !$0.isHidden }.map { RelationalColumnDraft(name: $0.name, type: $0.type.name, isNullable: $0.isNullable) }
            return (dialect.createTable(item.target, columns: drafts, comment: ""), false)
        }
        var keepsForeignKeys = false
        // A foreign key is kept when its table is copied too, pointing at the copy; the others are left out.
        func kept(_ constraint: String, column: String?) -> String? {
            guard copy.copiesForeignKeys, let key = SQLiteConstraintText.foreignKey(constraint, column: column),
                  let parent = copied[Self.key(item.source.database, key.table)] else { return nil }
            keepsForeignKeys = true
            return SQLiteCopyText.pointing(constraint, at: parent)
        }
        func renamed(_ name: String) -> String {
            RelationalTransferNames.renamed(name, from: item.source.name, to: item.target.name, maxLength: dialect.ddlOptions.maxIdentifierLength)
        }
        definition.constraints = definition.constraints.compactMap { constraint in
            var constraint = constraint
            if constraint.kind == .foreignKey {
                guard let text = kept(constraint.text, column: nil) else { return nil }
                constraint.text = text
            }
            constraint.name = constraint.name.map(renamed)
            return constraint
        }
        for index in definition.columns.indices {
            let column = definition.columns[index].name
            definition.columns[index].constraints = definition.columns[index].constraints.compactMap { constraint in
                var constraint = constraint
                if constraint.kind == .references {
                    guard let text = kept(constraint.text, column: column) else { return nil }
                    constraint.text = text
                }
                constraint.name = constraint.name.map(renamed)
                return constraint
            }
        }
        return ([definition.sql(schema: item.target.database, name: item.target.name)], keepsForeignKeys)
    }

    /// The columns a table the copy made is given: all but generated and hidden ones, an AUTOINCREMENT column only when
    /// its numbers are kept, and the rowid first when no column holds it (a full-text table's too).
    private func writtenColumns(_ item: Item) -> Columns {
        var names = item.columns.filter { !$0.isHidden && $0.computedExpression == nil && (copy.keepsIdentity || !$0.isIdentity) }.map(\.name)
        if let rowID = Self.rowID(of: item) { names.insert(rowID, at: 0) }
        return names.map { ($0, $0) }
    }

    /// The rowid's name for a table whose rowid no column holds: `rowid`, or `_rowid_` or `oid` when a column has that
    /// name; nil for a WITHOUT ROWID table, a view, and a virtual table other than a full-text one.
    static func rowID(of item: Item) -> String? {
        if item.entry.isVirtual {
            return SQLiteSchemaObjects.virtualTable(item.entry.sql)?.module.lowercased().hasPrefix("fts") == true ? "rowid" : nil
        }
        guard let definition = item.definition, !definition.withoutRowID, SQLiteRowID.aliasColumn(of: definition) == nil else { return nil }
        return ["rowid", "_rowid_", "oid"].first { name in !definition.columns.contains { SQLiteNames.same($0.name, name) } }
    }

    /// The target's columns that the source has too (names match in any case of their letters), as a copy writes them.
    private func existingColumns(_ item: Item) async throws -> Columns {
        let sources = item.columns.filter { !$0.isHidden }
        let columns: Columns = try await SQLiteCatalogReader().columns(of: item.target, session: target)
            .filter { !$0.isHidden && $0.computedExpression == nil && (copy.keepsIdentity || !$0.isIdentity) }
            .compactMap { column in sources.first { SQLiteNames.same($0.name, column.name) }.map { (source: $0.name, target: column.name) } }
        guard !columns.isEmpty || !copy.copiesRows else {
            throw TransferError("\(RelationalTransferNames.display(item.target)) has none of the source’s columns, so no rows could be copied into it.")
        }
        return columns
    }

    /// Copies the rows: in one statement when this connection reaches the source's file, else read from the source's
    /// connection a batch at a time. Stop ends it; a batch-at-a-time copy keeps what it wrote.
    private mutating func copyRows(_ item: Item, columns: Columns, reached: [String: String], on connection: any RelationalConnection) async throws -> Outcome {
        let insert = "INSERT INTO " + SQLiteNames.qualified(item.target.database, item.target.name) + " ("
            + columns.map { SQLiteNames.quoted($0.target) }.joined(separator: ", ") + ") "
        if let schema = reached[item.sourceFile] {
            let select = "SELECT " + columns.map { SQLiteNames.quoted($0.source) }.joined(separator: ", ") + " FROM " + SQLiteNames.qualified(schema, item.source.name)
            guard let rows = try await runStoppable(insert + select, on: connection) else { return Outcome(wasStopped: true) }
            reporter.progress.documents += rows
            reporter.report()
            return Outcome(rows: rows)
        }
        let select = "SELECT " + columns.map { "quote(" + SQLiteNames.quoted($0.source) + ")" }.joined(separator: ", ") + " FROM "
            + SQLiteNames.qualified(item.source.database, item.source.name)
        let values = insert + "VALUES "
        let box = RelationalTransferBox(reporter)
        defer { reporter = box.value }
        let written = LockedValue(0)
        let stopped = LockedValue(false)
        let stop = stop
        let batchSize = min(max(copy.batchSize, 1), 1000)
        do {
            _ = try await RelationalConnections.with(source, database: item.source.database) { from in
                try await from.stream(select, parameters: [], batchSize: batchSize, columns: { _ in }, rows: { rows in
                    guard !rows.isEmpty else { return }
                    _ = try await connection.execute(values + rows.map { "(" + $0.map { $0 ?? "NULL" }.joined(separator: ", ") + ")" }.joined(separator: ", "))
                    written.withLock { $0 += rows.count }
                    box.value.progress.documents += rows.count
                    box.value.report()
                    if stop.isStopped {
                        stopped.set(true)
                        throw RelationalTransferStopped()
                    }
                })
            }
        } catch is RelationalTransferStopped {}
        return Outcome(rows: written.value, wasStopped: stopped.value)
    }

    /// Runs a statement, interrupting it when the copy is stopped: the rows it wrote, or nil when it was stopped (SQLite
    /// then takes the transaction back).
    private func runStoppable(_ sql: String, on connection: any RelationalConnection) async throws -> Int? {
        let stop = stop
        return try await withThrowingTaskGroup(of: Void.self, returning: Int?.self) { group in
            group.addTask {
                while !stop.isStopped { try await Task.sleep(for: RelationalDumpRunner.stopCheck) }
                await connection.cancel()
            }
            defer { group.cancelAll() }
            do {
                return try await connection.execute(sql).first?.rowsAffected ?? 0
            } catch where stop.isStopped {
                return nil
            }
        }
    }

    /// The source's indexes, named for the copy (`orders_customer` → `orders_copy_customer`). One SQLite refuses is an
    /// issue.
    private func makeIndexes(_ item: Item, on connection: any RelationalConnection) async throws -> [TransferIssue] {
        var issues: [TransferIssue] = []
        for index in item.indexes {
            let name = RelationalTransferNames.renamed(index.name, from: item.source.name, to: item.target.name, maxLength: dialect.ddlOptions.maxIdentifierLength)
            guard let sql = index.sql, let statement = SQLiteCopyText.index(sql, schema: item.target.database, name: name, table: item.target.name) else { continue }
            do {
                _ = try await connection.execute(statement)
            } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                issues.append(TransferIssue(location: RelationalTransferNames.display(item.target),
                                            message: "The index " + TransferText.quoted(name) + " wasn’t added: " + RelationalTransferErrors.message(error)))
            }
        }
        return issues
    }

    /// AUTOINCREMENT's last number as the source's, so the copy's next row gets the number the source's would.
    private func keepSequence(_ sequence: Int64, of table: RelationalObjectRef, on connection: any RelationalConnection) async throws {
        let sequences = SQLiteNames.qualified(table.database, "sqlite_sequence")
        let name = SQLiteNames.literal(table.name)
        _ = try await connection.execute("UPDATE \(sequences) SET seq = \(sequence) WHERE name = \(name) AND seq < \(sequence)")
        _ = try await connection.execute("INSERT INTO \(sequences) (name, seq) SELECT \(name), \(sequence) WHERE NOT EXISTS (SELECT 1 FROM \(sequences) WHERE name = \(name))")
    }

    /// Rows of the tables the copy made whose foreign keys refer to no row, each an issue.
    private mutating func checkForeignKeys(_ items: [Item], on connection: any RelationalConnection) async throws {
        for item in items {
            let sql = "SELECT rowid, parent FROM pragma_foreign_key_check(" + SQLiteNames.literal(item.target.name) + ", "
                + SQLiteNames.literal(item.target.database) + ") LIMIT \(TransferReport.maxIssues)"
            for row in try await connection.execute(sql).first?.rows ?? [] {
                let what = (row.first ?? nil).map { "Row \($0)" } ?? "A row"
                report.record(TransferIssue(location: RelationalTransferNames.display(item.target), message: "\(what) refers to no row of \(row.last.flatMap { $0 } ?? "its parent table")."))
            }
        }
    }

    // MARK: Files

    /// `schema`.`name` in any case of their letters, which SQLite takes as the same.
    static func key(_ schema: String, _ name: String) -> String {
        SQLiteNames.folded(schema) + "\u{0}" + SQLiteNames.folded(name)
    }

    /// The file a connection's database is (its device and inode), or the session and database for one without a file.
    static func file(of schema: String, on session: any RelationalSession) async throws -> String {
        let rows = try await session.query("SELECT file FROM pragma_database_list WHERE name = " + SQLiteNames.literal(schema) + " COLLATE NOCASE", in: schema).rows
        guard let path = rows.first?.first ?? nil, !path.isEmpty else { return "\(ObjectIdentifier(session)):" + SQLiteNames.folded(schema) }
        return SQLiteBackup.fileIdentity(path) ?? path
    }

    /// The copy connection's databases by the file each is, for copies that can read the source through it.
    private func reachedFiles(on connection: any RelationalConnection) async throws -> [String: String] {
        var reached: [String: String] = [:]
        for row in try await connection.execute("SELECT name, file FROM pragma_database_list").first?.rows ?? [] {
            guard row.count == 2, let name = row[0], let path = row[1], !path.isEmpty else { continue }
            let file = SQLiteBackup.fileIdentity(path) ?? path
            if reached[file] == nil { reached[file] = name }
        }
        return reached
    }

    static func value(_ sql: String, on connection: any RelationalConnection) async throws -> String? {
        try await connection.execute(sql).first?.rows.first?.first ?? nil
    }
}

/// Statements a copy writes again for its new names.
enum SQLiteCopyText {
    /// A foreign key's text pointing at `table`: the name after REFERENCES replaced.
    static func pointing(_ constraint: String, at table: String) -> String {
        let source = SQLiteSource(constraint)
        let tokens = source.codeTokens
        guard let references = tokens.firstIndex(where: { source.isWord($0, "references") }), references + 1 < tokens.count else { return constraint }
        let name = tokens[references + 1]
        return source.text(NSRange(location: 0, length: name.location)) + SQLiteNames.quoted(table)
            + source.text(NSRange(location: name.end, length: source.units.count - name.end))
    }

    /// A CREATE INDEX made for another table, in `schema` under `name`; nil when it can't be read.
    static func index(_ sql: String, schema: String, name: String, table: String) -> String? {
        let source = SQLiteSource(sql)
        let tokens = source.codeTokens
        guard let index = tokens.firstIndex(where: { source.isWord($0, "index") }),
              let on = tokens[index...].firstIndex(where: { source.isWord($0, "on") }), on + 1 < tokens.count else { return nil }
        var first = index + 1
        while first < on, ["if", "not", "exists"].contains(source.word(tokens[first]) ?? "") { first += 1 }
        guard first < on else { return nil }
        let table0 = tokens[on + 1]
        func text(_ from: Int, _ to: Int) -> String { source.text(NSRange(location: from, length: to - from)) }
        return text(0, tokens[first].location) + SQLiteNames.qualified(schema, name) + " " + text(tokens[on].location, table0.location)
            + SQLiteNames.quoted(table) + text(table0.end, source.units.count)
    }
}
