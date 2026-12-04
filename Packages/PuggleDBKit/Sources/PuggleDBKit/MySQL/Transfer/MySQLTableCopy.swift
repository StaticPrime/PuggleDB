import Foundation

/// MySQL’s table copy, which `RelationalTableCopy` hands a copy between two Amazon Aurora MySQL or MySQL sessions to (any
/// two: another server, another database, the same one under another name). Each table is made from the source’s own
/// definition (`SHOW CREATE TABLE`: columns, keys, AUTO_INCREMENT, indexes, character sets, engine and partitions), then
/// its rows are streamed into it through the bulk load (`LOAD DATA LOCAL INFILE` when the target allows local files,
/// INSERT statements otherwise), and once every table has its rows, the foreign keys among the copied tables are added.
///
/// Values travel as the server writes them (bytes and spatial values as hex, BIT values as binary digits, FLOAT values
/// with every digit they hold), and both connections work at time zone +00:00, so TIMESTAMP values copy exactly whatever
/// the sessions’ zones. The target’s connection runs with `sql_mode` NO_AUTO_VALUE_ON_ZERO, as a restore does, so a
/// definition with a zero date default or an AUTO_INCREMENT value of 0 copies as it is; a row the server would change or
/// refuse fails the table instead (`MySQLBulkLoader`). A view’s copy is a table of its columns and rows. Every table’s rows
/// are read in one consistent snapshot, as a dump’s are, so tables that refer to one another copy as they were at one
/// moment, whatever other sessions write meanwhile.
struct MySQLTableCopyRunner {
    let copy: RelationalTableCopy
    let source: any RelationalSession
    let target: any RelationalSession
    let stop: TransferStopSignal
    var reporter: ProgressReporter
    var report = TransferReport()

    init(copy: RelationalTableCopy, source: any RelationalSession, target: any RelationalSession, stop: TransferStopSignal,
         progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.copy = copy
        self.source = source
        self.target = target
        self.stop = stop
        reporter = ProgressReporter(send: progress)
    }

    /// A column of a source table or view, as `information_schema.COLUMNS` describes it.
    struct Column: Hashable, Sendable {
        var name: String
        /// `DATA_TYPE` in lower case: "int", "varbinary".
        var dataType: String
        /// `COLUMN_TYPE`: "int unsigned", "varchar(100)".
        var columnType: String
        var isNullable: Bool
        var isGenerated: Bool
        var isAutoIncrement: Bool
        var collation: String?
    }

    /// One table to copy.
    struct Item {
        var source: RelationalObjectRef
        var target: RelationalObjectRef
        var isView: Bool
        /// A table’s definition, as `SHOW CREATE TABLE` gives it, and its text.
        var definition: MySQLCreateTable?
        var definitionText: String?
        var columns: [Column]
        /// What’s there under the target’s name before the copy ("BASE TABLE", "VIEW"); nil when nothing is.
        var existingKind: String?
        /// The target couldn’t be emptied or replaced, so nothing is copied into it (its issue is reported already).
        var isKept = false
        /// The copy made the target and its rows went in, so its foreign keys are added.
        var created = false
    }

    /// The longest name MySQL takes.
    static let maxNameLength = 64

    mutating func run() async throws -> TransferReport {
        guard !copy.targetDatabase.isEmpty else { throw TransferError("Choose a database to paste into.") }
        let clock = ContinuousClock()
        let start = clock.now
        let reading = try await source.openConnection(to: "")
        let writing: any RelationalConnection
        do {
            writing = try await target.openConnection(to: "")
        } catch {
            await reading.close()
            throw error
        }
        do {
            try await RelationalConnections.run([MySQLTransferSQL.plainSession] + MySQLTransferSQL.startSnapshot, on: reading)
            try await RelationalConnections.run(["SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO', time_zone = '+00:00'"], on: writing)
            try await copyAll(reading: reading, writing: writing)
        } catch {
            await reading.close()
            await writing.close()
            throw error
        }
        await reading.close()
        await writing.close()
        report.duration = start.duration(to: clock.now)
        reporter.progress.item = nil
        reporter.reportNow()
        return report
    }

    private mutating func copyAll(reading: any RelationalConnection, writing: any RelationalConnection) async throws {
        let databases = try await writing.query("SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = \(MySQLTransferSQL.literal(copy.targetDatabase))")
        guard !databases.rows.isEmpty else {
            throw TransferError("The database \(TransferText.quoted(copy.targetDatabase)) isn’t there, so nothing could be pasted into it.")
        }
        var items = try await resolve(reading: reading, writing: writing)
        try await checkNotOntoThemselves(items, reading: reading, writing: writing)
        items = await withoutLostText(items, reading: reading)
        items = Self.referencedFirst(items)
        if copy.copiesRows {
            var expected: Int? = 0
            for item in items {
                let sql = "SELECT COUNT(*) FROM " + MySQLTransferSQL.qualifiedName(item.source)
                guard let count = try await RelationalRowCounts.count(sql, database: item.source.database, session: source) else {
                    expected = nil
                    break
                }
                expected? += count
            }
            reporter.progress.expectedDocuments = expected
        }
        reporter.progress.item = items.first.map { RelationalTransferNames.display($0.source) }
        reporter.reportNow()
        try await prepareExisting(&items, on: writing)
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
                let outcome = try await Self.naming(items[index].source) { try await copyTable(&items[index], reading: reading, writing: writing) }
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
            try await addForeignKeys(items.filter(\.created), copied: copied, on: writing)
        }
    }

    // MARK: Planning

    /// The tables to copy, each once, with their definitions and columns and where they go. A source that isn’t there,
    /// or that the server won’t describe, is an issue.
    private mutating func resolve(reading: any RelationalConnection, writing: any RelationalConnection) async throws -> [Item] {
        var items: [Item] = []
        var seen = Set<RelationalObjectRef>()
        // By database, scalar by scalar: two databases whose names differ only in how an accent is written are two.
        var objectsByDatabase: [ScalarName: [(name: String, type: String)]] = [:]
        let isMariaDB = isMariaDBServer((source as? any MySQLSession)?.server ?? (source.dialect as? MySQLDialect)?.server)
        for ref in copy.sources where seen.insert(ref).inserted {
            do {
                if objectsByDatabase[ScalarName(ref.database)] == nil {
                    let rows = try await reading.query("SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = "
                                                       + MySQLTransferSQL.literal(ref.database)).rows
                    objectsByDatabase[ScalarName(ref.database)] = rows.compactMap { row in
                        guard let name = row.first ?? nil else { return nil }
                        let type = (row.count > 1 ? row[1] : nil)?.uppercased() ?? ""
                        // MariaDB’s system-versioned table is a table, copied with its current rows.
                        return (name, isMariaDB && type == "SYSTEM VERSIONED" ? "BASE TABLE" : type)
                    }
                }
                let objects = objectsByDatabase[ScalarName(ref.database)] ?? []
                guard let found = Self.match(ref.name, in: objects.map(\.name)), let type = objects.first(where: { ScalarName.same($0.name, found) })?.type else {
                    report.record(TransferIssue(location: RelationalTransferNames.display(ref), message: "It isn’t there, so it wasn’t copied."))
                    continue
                }
                guard type == "BASE TABLE" || type == "VIEW" else {
                    report.record(TransferIssue(location: RelationalTransferNames.display(ref), message: "It isn’t a table or a view, so it wasn’t copied."))
                    continue
                }
                let actual = RelationalObjectRef(database: ref.database, schema: "", name: found)
                let columns = try await Self.columns(of: actual, isMariaDB: isMariaDB, on: reading)
                var definition: MySQLCreateTable?
                var definitionText: String?
                if type == "BASE TABLE" {
                    let text = try await reading.query("SHOW CREATE TABLE " + MySQLTransferSQL.qualifiedName(actual)).rows.first.flatMap { $0.count > 1 ? $0[1] : nil }
                    guard let text, let parsed = MySQLCreateTable(text) else {
                        report.record(TransferIssue(location: RelationalTransferNames.display(ref), message: "PuggleDB couldn’t read its definition, so it wasn’t copied."))
                        continue
                    }
                    definition = parsed
                    definitionText = text
                }
                let name = copy.renames[ref].flatMap { $0.isEmpty ? nil : $0 } ?? found
                items.append(Item(source: actual, target: RelationalObjectRef(database: copy.targetDatabase, schema: "", name: name), isView: type == "VIEW",
                                  definition: definition, definitionText: definitionText, columns: columns))
            } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                report.record(TransferIssue(location: RelationalTransferNames.display(ref), message: RelationalTransferErrors.message(error)))
            }
        }
        // In any case, but scalar by scalar: MySQL keeps two names that differ only in how an accent is written apart.
        let targets = items.map { ScalarName($0.target.name.lowercased()) }
        if let repeated = items.first(where: { item in targets.filter { $0 == ScalarName(item.target.name.lowercased()) }.count > 1 }) {
            throw TransferError("Two tables would be pasted as \(TransferText.quoted(repeated.target.name)). Give one of them another name.")
        }
        guard !items.isEmpty else { return [] }
        let existing = try await writing.query("SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = "
                                               + MySQLTransferSQL.literal(copy.targetDatabase)).rows
        let names = existing.compactMap { $0.first ?? nil }
        for index in items.indices {
            guard let found = Self.match(items[index].target.name, in: names) else { continue }
            items[index].target.name = found
            items[index].existingKind = existing.first { ($0.first ?? nil).map { ScalarName.same($0, found) } == true }
                .flatMap { $0.count > 1 ? $0[1]?.uppercased() : nil } ?? "BASE TABLE"
        }
        return items
    }

    /// The items without the tables the copy would make from a definition MySQL gave back with question marks for emoji
    /// (`MySQLLostText`), each an issue saying what to do instead. Only a definition with a “?” is looked at closer; one
    /// that can’t be is copied as before.
    private mutating func withoutLostText(_ items: [Item], reading: any RelationalConnection) async -> [Item] {
        guard copy.createsTables else { return items }
        let server = (source as? any MySQLSession)?.server ?? (source.dialect as? MySQLDialect)?.server
        var kept: [Item] = []
        for item in items {
            guard let text = item.definitionText, item.existingKind == nil || copy.existing == .replace,
                  let parts = try? await MySQLLostText.find(in: MySQLCreateStatement(text: text), table: item.source, server: server,
                                                            query: { try await reading.query($0).mySQLCatalogRows }),
                  !parts.isEmpty else {
                kept.append(item)
                continue
            }
            report.record(TransferIssue(location: RelationalTransferNames.display(item.source), message: Self.lostTextRefusal(parts, item: item, server: server)))
        }
        return kept
    }

    /// Why a table whose definition MySQL gave back with question marks for emoji wasn’t copied, and how to copy it.
    static func lostTextRefusal(_ parts: [MySQLLostText.Part], item: Item, server: MySQLServerInfo? = nil) -> String {
        let made = ScalarName.same(item.target.name, item.source.name) ? "it" : TransferText.quoted(item.target.name)
        return "\(mySQLOrMariaDB(server)) gives back the emoji in \(MySQLLostText.described(parts)) as question marks, so \(TransferText.quoted(item.source.name)) wasn’t copied: "
            + "make \(made) in \(TransferText.quoted(item.target.database)) with them typed again (CREATE TABLE … LIKE does that on one server), "
            + "then paste it with “Add the rows to it”."
    }

    /// A name as the server has it: exactly, or in another case when only one name matches (a server that stores names in
    /// lower case). Scalar by scalar either way, as MySQL keeps two names that differ only in how an accent is written
    /// apart.
    static func match(_ name: String, in names: [String]) -> String? {
        if names.containsByScalars(name) { return name }
        let lowered = name.lowercased()
        let matches = names.filter { ScalarName.same($0.lowercased(), lowered) }
        return matches.count == 1 ? matches[0] : nil
    }

    /// A table’s or view’s columns, in order.
    static func columns(of ref: RelationalObjectRef, isMariaDB: Bool = false, on connection: any RelationalConnection) async throws -> [Column] {
        // MariaDB’s columns for when a row version starts and ends take no values.
        let extra = isMariaDB ? "IF(GENERATION_EXPRESSION IN ('ROW START', 'ROW END'), 'STORED GENERATED', EXTRA)" : "EXTRA"
        let rows = try await connection.query("SELECT COLUMN_NAME, DATA_TYPE, COLUMN_TYPE, IS_NULLABLE, \(extra), COLLATION_NAME FROM information_schema.COLUMNS "
                                              + "WHERE TABLE_SCHEMA = \(MySQLTransferSQL.literal(ref.database)) AND TABLE_NAME = \(MySQLTransferSQL.literal(ref.name)) "
                                              + "ORDER BY ORDINAL_POSITION").rows
        return rows.compactMap { row in
            func value(_ index: Int) -> String? { index < row.count ? row[index] : nil }
            guard let name = value(0) else { return nil }
            let extra = value(4)?.uppercased() ?? ""
            return Column(name: name, dataType: value(1)?.lowercased() ?? "", columnType: value(2) ?? value(1) ?? "", isNullable: value(3)?.uppercased() != "NO",
                          isGenerated: extra.contains("VIRTUAL GENERATED") || extra.contains("STORED GENERATED"), isAutoIncrement: extra.contains("AUTO_INCREMENT"),
                          collation: value(5))
        }
    }

    /// Tables that others among them refer to first, so rows going into existing tables meet their foreign keys.
    static func referencedFirst(_ items: [Item]) -> [Item] {
        var ordered: [Item] = []
        var placed = Set<RelationalObjectRef>()
        var visiting = Set<RelationalObjectRef>()
        let bySource = Dictionary(items.map { ($0.source, $0) }, uniquingKeysWith: { first, _ in first })
        func place(_ item: Item) {
            guard !placed.contains(item.source), visiting.insert(item.source).inserted else { return }
            for key in item.definition?.foreignKeys ?? [] {
                let referenced = key.referenced(in: item.source.database)
                if referenced != item.source, let other = bySource[referenced] { place(other) }
            }
            placed.insert(item.source)
            ordered.append(item)
        }
        for item in items { place(item) }
        return ordered
    }

    /// Refuses a copy onto a table being copied: its own source, or another’s, through one session or through two that
    /// reach one server (an Aurora cluster’s reader and writer, two connections to a MySQL server). What names a server
    /// any account may read; when it can’t be read, the sessions are taken to reach one server, so a table of the same
    /// name is never emptied or dropped on a guess.
    private func checkNotOntoThemselves(_ items: [Item], reading: any RelationalConnection, writing: any RelationalConnection) async throws {
        let sameSession = source === target
        let sourceServer = (source as? any MySQLSession)?.server ?? (source.dialect as? MySQLDialect)?.server
        let targetServer = (target as? any MySQLSession)?.server ?? (target.dialect as? MySQLDialect)?.server
        if !sameSession, await !Self.reachOneServer(sourceServer, reading, targetServer, writing) { return }
        // Database names differ by case only on a server that tells them apart so; names are compared scalar by scalar,
        // as MySQL keeps two that differ only in how an accent is written apart.
        let foldsCase = (targetServer ?? sourceServer).map { $0.lowerCaseTableNames != 0 } ?? true
        func isSame(_ one: RelationalObjectRef, _ other: RelationalObjectRef) -> Bool {
            (foldsCase ? ScalarName.same(one.database.lowercased(), other.database.lowercased()) : ScalarName.same(one.database, other.database))
                && ScalarName.same(one.name.lowercased(), other.name.lowercased())
        }
        for item in items {
            for other in items where isSame(other.source, item.target) {
                if !sameSession, await Self.wereMadeApart(other.source, sourceServer, reading, item.target, targetServer, writing) { continue }
                if other.source != item.source {
                    throw TransferError("\(RelationalTransferNames.display(item.source)) can’t be pasted as \(RelationalTransferNames.display(item.target)), "
                                        + "which is being copied too. Give it another name.")
                }
                throw TransferError(sameSession
                    ? "\(RelationalTransferNames.display(item.source)) can’t be copied onto itself. Choose another name or database for the copy."
                    : "\(RelationalTransferNames.display(item.target)) is \(RelationalTransferNames.display(item.source)) itself, reached another way, "
                        + "so it can’t be copied onto. Choose another name for the copy.")
            }
        }
    }

    /// Whether two connections reach one server (or one Aurora cluster), by what names it; true when that can’t be read.
    private static func reachOneServer(_ sourceServer: MySQLServerInfo?, _ reading: any RelationalConnection, _ targetServer: MySQLServerInfo?,
                                       _ writing: any RelationalConnection) async -> Bool {
        if let sourceServer, let targetServer, sourceServer.isAurora != targetServer.isAurora { return false }
        if let sourceServer, let targetServer, sourceServer.isMariaDB != targetServer.isMariaDB { return false }
        let here = await identity(MySQLTransferTypes.serverIdentitySQL(sourceServer), on: reading)
        let there = await identity(MySQLTransferTypes.serverIdentitySQL(targetServer), on: writing)
        guard let here, let there, !here.contains(nil), !there.contains(nil) else { return true }
        return here == there
    }

    /// Whether two tables of one name on what look like one Aurora cluster were made at different times, so they’re two:
    /// only an instance’s name tells an Aurora cluster, and another account’s may be named alike. False elsewhere, and
    /// when it can’t be read.
    private static func wereMadeApart(_ one: RelationalObjectRef, _ oneServer: MySQLServerInfo?, _ reading: any RelationalConnection,
                                      _ other: RelationalObjectRef, _ otherServer: MySQLServerInfo?, _ writing: any RelationalConnection) async -> Bool {
        guard oneServer?.isAurora == true, otherServer?.isAurora == true else { return false }
        func made(_ ref: RelationalObjectRef, on connection: any RelationalConnection) async -> String? {
            await identity("SELECT CONVERT(CREATE_TIME, CHAR) FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(MySQLTransferSQL.literal(ref.database)) "
                           + "AND TABLE_NAME = \(MySQLTransferSQL.literal(ref.name))", on: connection)?.first ?? nil
        }
        guard let here = await made(one, on: reading), let there = await made(other, on: writing) else { return false }
        return here != there
    }

    /// The row an identity query gives, or nil when it can’t be read.
    private static func identity(_ sql: String, on connection: any RelationalConnection) async -> RelationalRow? {
        try? await connection.query(sql).rows.first
    }

    /// Empties or drops the targets that are there, as `existing` says, the ones that refer to others first. A target
    /// the server won’t empty or drop is an issue, and nothing is copied into it.
    private mutating func prepareExisting(_ items: inout [Item], on writing: any RelationalConnection) async throws {
        let existing = items.indices.filter { items[$0].existingKind != nil }.reversed()
        guard !existing.isEmpty else { return }
        switch copy.existing {
        case .append:
            return
        case .truncate:
            for index in existing where items[index].existingKind == "BASE TABLE" {
                let name = MySQLTransferSQL.qualifiedName(items[index].target)
                do {
                    _ = try await writing.execute("TRUNCATE TABLE " + name)
                } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                    do {
                        _ = try await writing.execute("DELETE FROM " + name)
                    } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                        report.record(TransferIssue(location: RelationalTransferNames.display(items[index].target),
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
                    let kind = items[index].existingKind == "VIEW" ? "VIEW" : "TABLE"
                    do {
                        _ = try await writing.execute("DROP \(kind) " + MySQLTransferSQL.qualifiedName(items[index].target))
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

    // MARK: One table

    /// Copies a table (`body`), saying in a sentence when its structure changed, or it went, while the copy was reading.
    private static func naming<T>(_ table: RelationalObjectRef, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error where RelationalTransferErrors.serverMessage(error)?.number == MySQLTransferSQL.changedTable {
            throw TransferError("\(RelationalTransferNames.display(table)) changed while the copy was reading, so its rows can’t be read from the copy’s snapshot. "
                                + "Copy it again when no one is changing its structure.")
        }
    }

    /// Copies one table: made when it isn’t there, then its rows in one transaction of their own. A table the copy made
    /// is dropped again when its rows fail.
    private mutating func copyTable(_ item: inout Item, reading: any RelationalConnection, writing: any RelationalConnection) async throws -> (rows: Int, wasStopped: Bool) {
        let display = RelationalTransferNames.display(item.target)
        if let kind = item.existingKind, kind != "BASE TABLE" {
            throw TransferError("\(display) is a view, so rows can’t be copied into it. Replace it, or choose another name.")
        }
        let creates = item.existingKind == nil
        if creates, !copy.createsTables { throw TransferError("\(display) isn’t there, and the copy doesn’t create tables.") }
        // The columns written, each with the source column it’s read from.
        var pairs: [(written: Column, read: Column)]
        if creates {
            pairs = item.columns.filter { !$0.isGenerated && (copy.keepsIdentity || !$0.isAutoIncrement) }.map { ($0, $0) }
        } else {
            // In any case, but scalar by scalar: of two columns whose names differ only in how an accent is written, each
            // reads its own.
            let bySource = Dictionary(item.columns.map { (ScalarName($0.name.lowercased()), $0) }, uniquingKeysWith: { first, _ in first })
            let targetIsMariaDB = isMariaDBServer((target as? any MySQLSession)?.server ?? (target.dialect as? MySQLDialect)?.server)
            pairs = try await Self.columns(of: item.target, isMariaDB: targetIsMariaDB, on: writing).compactMap { column in
                guard !column.isGenerated, copy.keepsIdentity || !column.isAutoIncrement, let read = bySource[ScalarName(column.name.lowercased())], !read.isGenerated else {
                    return nil
                }
                return (column, read)
            }
            guard !pairs.isEmpty || !copy.copiesRows else { throw TransferError("\(display) has none of the source’s columns, so no rows could be copied into it.") }
        }
        if creates {
            let statement: String
            if let definition = item.definition {
                statement = definition.statement(for: item.target, renamedFrom: item.source.name, keepsIndexes: copy.copiesIndexes, keepsCounter: copy.keepsIdentity,
                                                 maxNameLength: Self.maxNameLength)
            } else {
                statement = Self.viewTableStatement(item.columns, target: item.target)
            }
            _ = try await writing.execute(statement)
        }
        guard copy.copiesRows, !pairs.isEmpty else {
            item.created = creates && !item.isView
            return (0, false)
        }
        do {
            let outcome = try await copyRows(item, pairs: pairs, reading: reading, writing: writing)
            item.created = creates && !item.isView
            return outcome
        } catch {
            if creates {
                _ = try? await writing.execute("DROP TABLE IF EXISTS " + MySQLTransferSQL.qualifiedName(item.target))
            } else if RelationalTransferErrors.isServerRefusal(error),
                      let engine = try? await MySQLTableImports.engineWithoutTransactions(of: item.target, on: writing) {
                let message = RelationalTransferErrors.message(error)
                throw TransferError(message + (message.hasSuffix(".") ? "" : ".") + " Rows that went into \(display) stay there, as its storage engine, \(engine), has no transactions.")
            }
            throw error
        }
    }

    /// A view’s copy: a table of its columns, with their types, collations and nullability.
    static func viewTableStatement(_ columns: [Column], target: RelationalObjectRef) -> String {
        let list = columns.map { column in
            var text = MySQLTransferSQL.quote(column.name) + " " + column.columnType
            if let collation = column.collation, !collation.isEmpty { text += " COLLATE " + collation }
            return text + (column.isNullable ? " NULL" : " NOT NULL")
        }
        return "CREATE TABLE " + MySQLTransferSQL.qualifiedName(target) + " (\n  " + list.joined(separator: ",\n  ") + "\n)"
    }

    /// Streams the source’s rows into the target through the bulk load: read a batch at a time on one task, loaded on
    /// another, through a channel that holds a few batches.
    private mutating func copyRows(_ item: Item, pairs: [(written: Column, read: Column)], reading: any RelationalConnection,
                                   writing: any RelationalConnection) async throws -> (rows: Int, wasStopped: Bool) {
        let select = "SELECT " + pairs.map { Self.readExpression($0.read) }.joined(separator: ", ") + " FROM " + MySQLTransferSQL.qualifiedName(item.source)
        let hexadecimal = pairs.indices.filter { MySQLDatabaseDumpData.travelsAsBytes(pairs[$0].read.dataType) }
        let columns = pairs.enumerated().map { index, pair in
            RelationalColumnInfo(name: pair.written.name, position: index + 1, type: Self.writtenType(pair.written, readFrom: pair.read),
                                 isNullable: pair.written.isNullable, identity: pair.written.isAutoIncrement ? .byDefault : .none)
        }
        let loader = MySQLBulkLoader(anyDialect: target.dialect,
                                     options: MySQLBulkLoader.Options(method: copy.usesBulkLoad ? .automatic : .inserts, rowsPerInsert: min(max(copy.batchSize, 1), 1000)))
        let channel = RelationalRowChannel()
        let stopped = LockedValue(false)
        let read = LockedValue(0)
        let reporterBox = RelationalTransferBox(reporter)
        let base = reporter.progress.documents
        defer { reporter = reporterBox.value }
        let stop = stop
        let batchSize = max(copy.batchSize, 1)
        let destination = item.target
        let loaded: MySQLBulkLoader.Result? = try await withThrowingTaskGroup(of: MySQLBulkLoader.Result?.self) { group in
            group.addTask {
                do {
                    _ = try await reading.stream(select, parameters: [], batchSize: batchSize, columns: { _ in }, rows: { rows in
                        try await channel.send(Self.hexadecimal(rows, columns: hexadecimal))
                        let total = read.withLock { count -> Int in
                            count += rows.count
                            return count
                        }
                        reporterBox.value.progress.documents = base + total
                        reporterBox.value.report()
                        if stop.isStopped {
                            stopped.set(true)
                            throw RelationalTransferStopped()
                        }
                    })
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
                    return try await loader.run(channel.stream(), into: destination, columns: columns, on: writing)
                } catch {
                    await channel.fail(error)
                    throw error
                }
            }
            var loaded: MySQLBulkLoader.Result?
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
        let rows = loaded?.rows ?? read.value
        reporterBox.value.progress.documents = base + rows
        return (rows, stopped.value)
    }

    /// Rows with the hex digits of their byte columns as canonical `0x…` text.
    static func hexadecimal(_ rows: [RelationalRow], columns: [Int]) -> [RelationalRow] {
        guard !columns.isEmpty else { return rows }
        return rows.map { row in
            var row = row
            for column in columns where column < row.count { row[column] = row[column].map { "0x" + $0 } }
            return row
        }
    }

    /// How a column is read so its text is exact: bytes, spatial values and vectors as hex digits (given their `0x` in
    /// `hexadecimal`: the server’s CONCAT would make a value past half of `max_allowed_packet` NULL), BIT values as binary
    /// digits, FLOAT values as the double they are, the rest as `CAST(… AS CHAR)`.
    static func readExpression(_ column: Column) -> String {
        let name = MySQLTransferSQL.quote(column.name)
        if MySQLDatabaseDumpData.travelsAsBytes(column.dataType) { return "HEX(\(name))" }
        switch column.dataType {
        case "bit": return "BIN(CAST(\(name) AS UNSIGNED))"
        case "float": return "CAST(\(name) + 0e0 AS CHAR)"
        default: return "CAST(\(name) AS CHAR)"
        }
    }

    /// The type a column’s values are written as: its own, except that a spatial value or a vector read as its own bytes
    /// is written as bytes (`0x…`, or `UNHEX` in LOAD DATA), which the server takes as the geometry it is (SRID and
    /// axis order included) or the vector it is (every digit kept); as text they’d go through `ST_GeomFromText` or
    /// `STRING_TO_VECTOR`.
    static func writtenType(_ written: Column, readFrom read: Column) -> RelationalColumnType {
        if MySQLDatabaseDumpData.spatialTypes.contains(read.dataType) || MySQLDatabaseDumpData.vectorTypes.contains(read.dataType) {
            return RelationalColumnType(name: "longblob", category: .binary)
        }
        return RelationalColumnType(name: written.columnType, category: category(read.dataType))
    }

    /// How a column’s values behave, from its type, for the bulk load: bytes (and spatial values and vectors, read as
    /// bytes), bit strings, numbers, dates and times, JSON, labels, text.
    static func category(_ dataType: String) -> RelationalValueCategory {
        if MySQLDatabaseDumpData.travelsAsBytes(dataType) { return .binary }
        switch dataType {
        case "bit": return .bitString
        case "tinyint", "smallint", "mediumint", "int", "integer", "bigint", "year": return .integer
        case "decimal", "numeric": return .decimal
        case "float", "double", "real": return .floatingPoint
        case "date": return .date
        case "datetime", "timestamp": return .timestamp
        case "time": return .time
        case "json": return .json
        case "enum": return .enumeration
        case "char", "varchar", "tinytext", "text", "mediumtext", "longtext": return .text
        default: return .other
        }
    }

    // MARK: Foreign keys

    /// The foreign keys of the tables the copy made that point at tables it copied, pointing at their copies. One the
    /// target refuses is an issue.
    private mutating func addForeignKeys(_ created: [Item], copied: [RelationalObjectRef: RelationalObjectRef], on writing: any RelationalConnection) async throws {
        let lowered = Dictionary(copied.map { (Self.key($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        for item in created {
            for key in item.definition?.foreignKeys ?? [] {
                guard let referenced = copied[key.referenced(in: item.source.database)] ?? lowered[Self.key(key.referenced(in: item.source.database))] else { continue }
                let name = ScalarName.same(item.source.name, item.target.name)
                    ? key.name : RelationalTransferNames.renamed(key.name, from: item.source.name, to: item.target.name, maxLength: Self.maxNameLength)
                do {
                    _ = try await writing.execute(key.addStatement(to: item.target, pointingAt: referenced, name: name))
                } catch let error where RelationalTransferErrors.isServerRefusal(error) {
                    report.record(TransferIssue(location: RelationalTransferNames.display(item.target),
                                                message: "The foreign key \(TransferText.quoted(name)) wasn’t added: " + RelationalTransferErrors.message(error)))
                }
            }
        }
    }

    private static func key(_ ref: RelationalObjectRef) -> RelationalObjectRef {
        RelationalObjectRef(database: ref.database, schema: "", name: ref.name.lowercased())
    }
}
