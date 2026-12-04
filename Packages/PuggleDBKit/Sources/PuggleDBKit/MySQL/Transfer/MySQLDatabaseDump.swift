import Foundation

/// What a MySQL dump holds and how it’s written.
public struct MySQLDatabaseDumpOptions: Hashable, Sendable {
    /// What it holds of the tables’ rows: definitions only (`.none`), rows only, or both.
    public var data: RelationalScriptOptions.DataScope
    /// Writes `DROP … IF EXISTS` before each CREATE, so the dump restores over what’s there.
    public var dropsExisting: Bool
    /// Starts each database with `CREATE DATABASE IF NOT EXISTS` and `USE`, so the dump restores into a database of its
    /// own name; otherwise it restores into the database it’s run in. A dump of several databases always does.
    public var createsDatabase: Bool
    public var includesViews: Bool
    /// Functions and procedures (a whole database’s dump only).
    public var includesRoutines: Bool
    public var includesTriggers: Bool
    /// Scheduled events (a whole database’s dump only).
    public var includesEvents: Bool
    /// Keeps the DEFINER of views, routines, triggers and events. Otherwise their DEFINER is left out, and whoever
    /// restores the dump becomes it: naming another account needs SET_USER_ID (Aurora MySQL 3) or SET_ANY_DEFINER
    /// (8.4), and the account may not be on the server the dump goes to.
    public var keepsDefiners: Bool
    /// Rows per INSERT statement.
    public var rowsPerInsert: Int
    /// About the most bytes of an INSERT statement; a bigger row gets a statement of its own. Keep it well under the
    /// `max_allowed_packet` of the server the dump will be restored on.
    public var maxStatementBytes: Int

    public init(data: RelationalScriptOptions.DataScope = .schemaAndData, dropsExisting: Bool = false, createsDatabase: Bool = false,
                includesViews: Bool = true, includesRoutines: Bool = true, includesTriggers: Bool = true, includesEvents: Bool = true,
                keepsDefiners: Bool = false, rowsPerInsert: Int = 1000, maxStatementBytes: Int = 1 << 20) {
        self.data = data
        self.dropsExisting = dropsExisting
        self.createsDatabase = createsDatabase
        self.includesViews = includesViews
        self.includesRoutines = includesRoutines
        self.includesTriggers = includesTriggers
        self.includesEvents = includesEvents
        self.keepsDefiners = keepsDefiners
        self.rowsPerInsert = rowsPerInsert
        self.maxStatementBytes = maxStatementBytes
    }

    /// The options a shared dump (and its task) asks for: `checkExistence` drops what’s there first, `includeUse` makes
    /// the database and uses it, `includeTriggers` keeps triggers, `includeOwner` keeps definers, and `data` and
    /// `rowsPerInsert` as they are. Views, routines and events always come along.
    public init(_ options: RelationalScriptOptions) {
        self.init(data: options.data, dropsExisting: options.checkExistence, createsDatabase: options.includeUse, includesTriggers: options.includeTriggers,
                  keepsDefiners: options.includeOwner, rowsPerInsert: options.rowsPerInsert)
    }
}

/// A MySQL dump: a database (or several, or chosen tables) written as one SQL script that makes it again, read from
/// one consistent snapshot (`START TRANSACTION WITH CONSISTENT SNAPSHOT` at REPEATABLE READ on a connection of its own),
/// so every table’s rows are as they were at one moment, whatever other sessions write meanwhile. A table whose engine
/// has no transactions (MyISAM) isn’t in the snapshot, and the report’s notes name it.
///
/// The script starts by putting the session in the settings a restore needs (`SET NAMES utf8mb4`, time zone +00:00,
/// FOREIGN_KEY_CHECKS and UNIQUE_CHECKS off, `sql_mode` NO_AUTO_VALUE_ON_ZERO) and ends by putting them back. Then come
/// every database’s tables, each table’s definition (`SHOW CREATE TABLE`) and its rows as multi-row INSERTs; functions and
/// procedures; views, each after the views it reads, in whichever database; triggers, after every table’s rows so they
/// don’t fire on them, in the order they fire; events. Definitions are read in the dump’s own settings, not the
/// connection’s. Routines, triggers and events go between `DELIMITER` lines, each made with the `sql_mode` and collation
/// it was made with (and an event in its time zone). It streams to its file and never holds a table in memory;
/// `MySQLScriptRestore` (Run SQL File) restores it.
public struct MySQLDatabaseDump: Sendable {
    public var scope: RelationalDumpScope
    public var options: MySQLDatabaseDumpOptions
    public var file: URL

    public init(scope: RelationalDumpScope, options: MySQLDatabaseDumpOptions = MySQLDatabaseDumpOptions(), file: URL) {
        self.scope = scope
        self.options = options
        self.file = file
    }

    /// The MySQL dump a shared dump asks for.
    public init(_ job: RelationalDumpJob) {
        self.init(scope: job.scope, options: MySQLDatabaseDumpOptions(job.options), file: job.file)
    }

    /// Writes the script (to a temporary file moved into place at the end; a stopped or failed dump leaves none).
    /// `.database` dumps a database; `.schemas` dumps the databases it names (MySQL’s schemas are its databases), the
    /// database alone when it names none; `.objects` dumps the tables and views chosen, with their triggers. Progress
    /// counts objects written (`documents`) and names the current one (`item`); the report’s `documents` are objects,
    /// and its parts each table’s rows. Throws when there’s nothing to dump, a database or table isn’t there, the
    /// server refuses a read (a table changed while it was being read, say), the scripting fails, or the file can’t be
    /// written.
    public func run(session: any RelationalSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(session: session, definitions: MySQLShownDefinitions(), stop: stop, progress: progress)
    }

    func run(session: any RelationalSession, definitions: any MySQLDatabaseDumpDefinitions, now: Date = Date(), stop: TransferStopSignal,
             progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport {
        var runner = MySQLDatabaseDumpRunner(job: self, session: session, definitions: definitions, now: now, stop: stop, progress: progress)
        return try await runner.run()
    }

    /// The databases the scope covers, each with the objects chosen in it (nil: all of them), in order. Names are told
    /// apart by their scalars: MySQL keeps `é` and `e` with U+0301 as two databases, or two tables.
    var databases: [(name: String, objects: [String]?)] {
        switch scope {
        case .database(let database):
            return [(database, nil)]
        case .schemas(let database, let schemas):
            let names = schemas.isEmpty ? [database] : schemas
            return names.filter { !$0.isEmpty }.uniqueByScalars().map { ($0, nil) }
        case .objects(let refs):
            var order: [String] = []
            var chosen: [ScalarName: [String]] = [:]
            for ref in refs {
                let database = ScalarName(ref.database)
                if chosen[database] == nil { order.append(ref.database) }
                if chosen[database]?.containsByScalars(ref.name) != true { chosen[database, default: []].append(ref.name) }
            }
            return order.map { ($0, chosen[ScalarName($0)]) }
        }
    }
}

/// Writes one MySQL dump.
struct MySQLDatabaseDumpRunner {
    let job: MySQLDatabaseDump
    let session: any RelationalSession
    let definitions: any MySQLDatabaseDumpDefinitions
    let now: Date
    let stop: TransferStopSignal
    var reporter: ProgressReporter
    var report = TransferReport()

    init(job: MySQLDatabaseDump, session: any RelationalSession, definitions: any MySQLDatabaseDumpDefinitions, now: Date, stop: TransferStopSignal,
         progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.job = job
        self.session = session
        self.definitions = definitions
        self.now = now
        self.stop = stop
        reporter = ProgressReporter(send: progress)
    }

    private var options: MySQLDatabaseDumpOptions { job.options }

    /// What the server said about itself, when the session is MySQL’s.
    private var server: MySQLServerInfo? {
        (session as? any MySQLSession)?.server ?? (session.dialect as? MySQLDialect)?.server
    }

    mutating func run() async throws -> TransferReport {
        let clock = ContinuousClock()
        let start = clock.now
        reporter.reportNow()
        let scope = job.databases
        guard !scope.isEmpty else { throw TransferError("Choose a database or tables to dump.") }
        let makesDatabases = options.createsDatabase || scope.count > 1
        let connection = try await session.openConnection(to: scope.count == 1 ? scope[0].name : "")
        do {
            // One snapshot for every table’s rows, read at the same moment.
            try await RelationalConnections.run([MySQLTransferSQL.plainSession] + MySQLTransferSQL.startSnapshot, on: connection)
            var plans: [MySQLDatabaseDumpPlan] = []
            for entry in scope {
                plans.append(try await MySQLDatabaseDumpCatalog.read(entry.name, objects: entry.objects, options: options, makesDatabase: makesDatabases,
                                                             server: server, on: connection))
            }
            let total = plans.reduce(0) { $0 + $1.objectCount }
            guard total > 0 || (makesDatabases && options.data != .dataOnly) else {
                throw TransferError("There’s nothing to dump: \(TransferText.list(scope.map { TransferText.quoted($0.name) })) holds no tables"
                                    + (options.data == .dataOnly ? "." : ", views, routines, triggers or events."))
            }
            reporter.progress.expectedDocuments = total
            reporter.reportNow()
            let views = try await MySQLDatabaseDumpCatalog.viewOrder(plans, server: server, on: connection)
            try await write(plans, views: views, makesDatabases: makesDatabases, on: connection)
            if options.data != .none, !report.wasStopped { report.notes = MySQLDatabaseDumpText.notes(plans) }
            _ = try? await connection.execute("COMMIT")
            await connection.close()
        } catch {
            await connection.close()
            throw error
        }
        report.duration = start.duration(to: clock.now)
        if !report.wasStopped { report.output = job.file }
        reporter.progress.item = nil
        reporter.reportNow()
        return report
    }

    /// Writes the script to its file; a stop or a failure leaves none. Every database’s tables and rows come first, then
    /// every database’s routines, then the views, then triggers and events, so a view of one database that reads another’s
    /// table, or calls its function, is made after both.
    private mutating func write(_ plans: [MySQLDatabaseDumpPlan], views: [RelationalObjectRef], makesDatabases: Bool, on connection: any RelationalConnection) async throws {
        let file = try RelationalDumpFile(job.file)
        do {
            try file.write(MySQLDatabaseDumpText.header(databases: plans.map(\.name), server: server?.serverDescription ?? session.serverDescription, date: now,
                                                data: options.data))
            // The database statements are read in, and (in a dump that makes databases) the script is in.
            var current = plans.count == 1 ? plans[0].name : nil
            var written: String?
            func enter(_ database: String, isNew: Bool = false) async throws {
                if current.map({ ScalarName.same($0, database) }) != true {
                    _ = try await connection.execute("USE " + MySQLTransferSQL.quote(database))
                    current = database
                }
                if makesDatabases, written.map({ ScalarName.same($0, database) }) != true {
                    try file.write((isNew ? "" : "\n") + "USE " + MySQLTransferSQL.quote(database) + ";\n")
                    written = database
                }
            }
            dumping: do {
                for plan in plans {
                    try file.write(MySQLDatabaseDumpText.databaseHeading(plan.name))
                    if makesDatabases, let create = plan.createStatement { try file.write(MySQLTransferSQL.scriptStatement(create)) }
                    try await enter(plan.name, isNew: true)
                    for sequence in plan.sequences {
                        let ref = RelationalObjectRef(database: plan.name, schema: "", name: sequence)
                        guard try await begin(.sequence(ref)) else { break dumping }
                        if options.data != .dataOnly { try await define(.sequence(ref), into: file, on: connection) }
                        if options.data != .none { try file.write(try await MySQLDatabaseDumpText.sequenceValue(ref, on: connection)) }
                        finish()
                    }
                    for table in plan.tables {
                        let ref = RelationalObjectRef(database: plan.name, schema: "", name: table.name)
                        guard try await begin(.table(ref)) else { break dumping }
                        if options.data != .dataOnly { try await define(.table(ref), into: file, on: connection) }
                        if table.isSystemVersioned, options.data != .none {
                            try file.write("-- MariaDB keeps every earlier version of these rows; this dump has only the current ones.\n")
                        }
                        if options.data != .none {
                            guard try await rows(of: table, in: plan.name, into: file, on: connection) else { break dumping }
                        }
                        finish()
                    }
                }
                for plan in plans {
                    for routine in plan.routines {
                        let object = MySQLDatabaseDumpObject.routine(database: plan.name, name: routine.name, kind: routine.kind)
                        guard try await begin(object) else { break dumping }
                        try await enter(plan.name)
                        try await define(object, settings: routine, into: file, on: connection)
                        finish()
                    }
                }
                for view in views {
                    guard try await begin(.view(view)) else { break dumping }
                    try await enter(view.database)
                    try await define(.view(view), into: file, on: connection)
                    finish()
                }
                for plan in plans {
                    for trigger in plan.triggers {
                        let object = MySQLDatabaseDumpObject.trigger(table: RelationalObjectRef(database: plan.name, schema: "", name: trigger.table), name: trigger.name)
                        guard try await begin(object) else { break dumping }
                        try await enter(plan.name)
                        try await define(object, settings: MySQLDatabaseDumpRoutine(name: trigger.name, kind: "TRIGGER", sqlMode: trigger.sqlMode, collation: trigger.collation),
                                         into: file, on: connection)
                        finish()
                    }
                }
                for plan in plans {
                    for event in plan.events {
                        let object = MySQLDatabaseDumpObject.event(database: plan.name, name: event.name)
                        guard try await begin(object) else { break dumping }
                        try await enter(plan.name)
                        try await define(object, settings: event, into: file, on: connection)
                        finish()
                    }
                }
            }
            if report.wasStopped {
                file.discard()
                return
            }
            try file.write(MySQLDatabaseDumpText.footer)
            try file.finish()
        } catch {
            file.discard()
            throw error
        }
    }

    /// Starts an object, or says the dump was stopped.
    private mutating func begin(_ object: MySQLDatabaseDumpObject) async throws -> Bool {
        try Task.checkCancellation()
        if stop.isStopped {
            report.wasStopped = true
            return false
        }
        reporter.progress.item = object.displayName
        reporter.report()
        return true
    }

    /// Counts an object as written.
    private mutating func finish() {
        report.documents += 1
        reporter.progress.documents = report.documents
        reporter.report()
    }

    /// Writes an object’s definition: a DROP first when the options say, then its statements, a routine’s, trigger’s or
    /// event’s between DELIMITER lines and under the settings it was made with. A table whose emoji MySQL gave back as
    /// question marks has a comment above its CREATE saying where.
    private func define(_ object: MySQLDatabaseDumpObject, settings: MySQLDatabaseDumpRoutine? = nil, into file: RelationalDumpFile,
                        on connection: any RelationalConnection) async throws {
        var statements = try await definitions.statements(for: object, on: connection)
        statements = statements.map { statement in
            var text = statement
            if case .trigger = object { text = MySQLTransferSQL.removingTriggerOrder(text) }
            if !options.keepsDefiners, MySQLTransferSQL.firstWord(of: text) == "CREATE" { text = MySQLTransferSQL.removingDefiner(text) }
            if case .table(let table) = object, isMariaDBServer(server) { text = MariaDBDDL.sequencesUnqualified(in: text, database: table.database) }
            return text
        }
        var text = MySQLDatabaseDumpText.heading(for: object)
        if options.dropsExisting { text += "DROP " + object.keyword + " IF EXISTS " + object.dropName + ";\n" }
        if let settings { text += MySQLDatabaseDumpText.enter(settings) }
        if let note = await lostTextNote(object, statements: statements, on: connection) { text += note + "\n" }
        for statement in statements { text += MySQLTransferSQL.scriptStatement(statement, compound: object.isCompound) }
        if let settings { text += MySQLDatabaseDumpText.leave(settings) }
        try file.write(text)
    }

    /// The comment that goes above a table’s CREATE when MySQL gave back the emoji in its statement as question marks, saying
    /// where (`MySQLLostText`), as scripts have it; nil for other objects, a table without them, or when that can’t be read.
    /// Only a statement with a “?” costs a query.
    private func lostTextNote(_ object: MySQLDatabaseDumpObject, statements: [String], on connection: any RelationalConnection) async -> String? {
        guard case .table(let table) = object, let create = statements.first else { return nil }
        let parts = (try? await MySQLLostText.find(in: MySQLCreateStatement(text: create), table: table, server: server,
                                                   query: { try await connection.query($0).mySQLCatalogRows })) ?? []
        return MySQLLostText.note(parts, before: "restoring the dump", server: server)
    }

    /// Writes a table’s rows as INSERT statements, streamed from the snapshot. False when the dump was stopped.
    private mutating func rows(of table: MySQLDatabaseDumpTable, in database: String, into file: RelationalDumpFile, on connection: any RelationalConnection) async throws -> Bool {
        let data = MySQLDatabaseDumpData(table: table, database: database)
        guard data.hasColumns else { return true }
        let batcher = RelationalTransferBox(MySQLInsertBatcher(prefix: data.insertPrefix, rowsPerStatement: options.rowsPerInsert, maxBytes: options.maxStatementBytes))
        let count = RelationalTransferBox(0)
        let stop = stop
        let display = database + "." + table.name
        do {
            _ = try await connection.stream(data.selectSQL, parameters: [], batchSize: max(options.rowsPerInsert, 1), columns: { _ in }, rows: { rows in
                try Task.checkCancellation()
                if count.value == 0 { try file.write("\n-- Rows of " + MySQLTransferSQL.commentText(MySQLTransferSQL.quote(table.name)) + "\n") }
                for row in rows {
                    if let statement = batcher.value.add(data.values(row)) { try file.write(statement) }
                }
                count.value += rows.count
                if stop.isStopped { throw RelationalTransferStopped() }
            })
            // A stream read in a cancelled task ends early without an error, as if the table held no more.
            try Task.checkCancellation()
        } catch is RelationalTransferStopped {
            report.wasStopped = true
            return false
        } catch let error as any RelationalServerError where error.serverMessage.number == MySQLTransferSQL.changedTable {
            throw TransferError("\(display) changed while the dump was reading, so its rows can’t be read from the dump’s snapshot. "
                                + "Dump again when no one is changing its structure.")
        } catch let error as any RelationalServerError where error.serverMessage.number == MySQLTransferSQL.missingTable {
            throw TransferError("\(display) was dropped or renamed while the dump was reading. Dump again when no one is changing what’s dumped.")
        }
        if let statement = batcher.value.flush() { try file.write(statement) }
        report.parts.append(TransferReport.Part(name: display, documents: count.value))
        return true
    }
}

/// The comments and settings a dump writes around its statements. Whatever a comment names goes through
/// `MySQLTransferSQL.commentText`, so a name can’t end it.
enum MySQLDatabaseDumpText {
    /// What the dump is, then the settings a restore runs in, each kept to be put back by `footer`.
    static func header(databases: [String], server: String, date: Date, data: RelationalScriptOptions.DataScope) -> String {
        let what = data == .none ? "definitions" : data == .dataOnly ? "rows" : "definitions and rows"
        return """
            -- PuggleDB dump of \(MySQLTransferSQL.commentText(databases.map(MySQLTransferSQL.quote).joined(separator: ", "))): \(what)
            -- From \(MySQLTransferSQL.commentText(server)), read from one consistent snapshot at \(timestamp(date)).
            -- Restore it with Run SQL File, which runs it statement by statement and honors its DELIMITER lines.

            SET @puggledb_dump_character_set_client = @@character_set_client, @puggledb_dump_character_set_results = @@character_set_results, \
            @puggledb_dump_saved_collation_connection = @@collation_connection;
            SET NAMES utf8mb4;
            SET @puggledb_dump_collation_connection = @@collation_connection;
            SET @puggledb_dump_time_zone = @@time_zone, time_zone = '+00:00';
            SET @puggledb_dump_unique_checks = @@unique_checks, unique_checks = 0;
            SET @puggledb_dump_foreign_key_checks = @@foreign_key_checks, foreign_key_checks = 0;
            SET @puggledb_dump_sql_mode = @@sql_mode, sql_mode = 'NO_AUTO_VALUE_ON_ZERO';
            SET @puggledb_dump_sql_notes = @@sql_notes, sql_notes = 0;

            """
    }

    /// "2026-12-01 18:00 UTC".
    static func timestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        func two(_ value: Int?) -> String { String(format: "%02d", value ?? 0) }
        return "\(parts.year ?? 0)-\(two(parts.month))-\(two(parts.day)) \(two(parts.hour)):\(two(parts.minute)) UTC"
    }

    /// Puts back the settings `header` changed.
    static let footer = """

        SET sql_mode = @puggledb_dump_sql_mode;
        SET foreign_key_checks = @puggledb_dump_foreign_key_checks;
        SET unique_checks = @puggledb_dump_unique_checks;
        SET time_zone = @puggledb_dump_time_zone;
        SET character_set_client = @puggledb_dump_character_set_client, character_set_results = @puggledb_dump_character_set_results, \
        collation_connection = @puggledb_dump_saved_collation_connection;
        SET sql_notes = @puggledb_dump_sql_notes;

        -- The dump ends here.
        """

    /// What the report says about the snapshot: the tables it can’t hold, whose engines have no transactions.
    static func notes(_ plans: [MySQLDatabaseDumpPlan]) -> [String] {
        let tables = plans.flatMap { plan in plan.tables.compactMap { table in table.engineWithoutTransactions.map { (name: plan.name + "." + table.name, engine: $0) } } }
        guard !tables.isEmpty else { return [] }
        let engines = tables.map(\.engine).reduce(into: [String]()) { list, engine in if !list.contains(engine) { list.append(engine) } }
        let names = tables.prefix(3).map(\.name) + (tables.count > 3 ? ["\(TransferText.number(tables.count - 3)) more"] : [])
        let one = tables.count == 1
        return ["The dump’s snapshot doesn’t hold \(TransferText.list(names)), as \(TransferText.list(engines)) tables have no snapshots: "
                + "\(one ? "its" : "their") rows are as they were when \(one ? "it was" : "each was") read, not at the moment the other tables’ are."]
    }

    static func databaseHeading(_ name: String) -> String {
        "\n--\n-- Database " + MySQLTransferSQL.commentText(MySQLTransferSQL.quote(name)) + "\n--\n"
    }

    /// Where a MariaDB sequence is, as `DO SETVAL(…)`: its next value (the first it hasn’t handed out or cached), and how
    /// many times it has cycled.
    static func sequenceValue(_ ref: RelationalObjectRef, on connection: any RelationalConnection) async throws -> String {
        let row = try await connection.query("SELECT next_not_cached_value, cycle_count FROM " + MySQLTransferSQL.qualifiedName(ref)).rows.first
        guard let next = row.flatMap({ $0.first ?? nil }), MySQLQueryText.isInteger(next) else {
            throw TransferError("The sequence \(TransferText.quoted(ref.database + "." + ref.name)) gave no next value, so it can’t be dumped.")
        }
        let cycles = row.flatMap { $0.count > 1 ? $0[1] : nil }.flatMap { Int($0) } ?? 0
        return "DO SETVAL(" + MySQLTransferSQL.quote(ref.name) + ", " + next + ", 0" + (cycles > 0 ? ", \(cycles)" : "") + ");\n"
    }

    /// "-- Table `orders`" before an object.
    static func heading(for object: MySQLDatabaseDumpObject) -> String {
        let kind = switch object {
        case .table: "Table"
        case .view: "View"
        case .routine(_, _, let kind): kind == "FUNCTION" ? "Function" : "Procedure"
        case .trigger(let table, _): "Trigger on " + MySQLTransferSQL.quote(table.name) + ":"
        case .event: "Event"
        case .sequence: "Sequence"
        }
        return "\n-- " + MySQLTransferSQL.commentText(kind + " " + object.dropName) + "\n"
    }

    /// The `sql_mode`, collation and (for an event) time zone an object was made with.
    static func enter(_ settings: MySQLDatabaseDumpRoutine) -> String {
        var assignments = ["SESSION sql_mode = " + MySQLTransferSQL.literal(settings.sqlMode)]
        if !settings.collation.isEmpty { assignments.append("collation_connection = " + MySQLTransferSQL.literal(settings.collation)) }
        if let timeZone = settings.timeZone, !timeZone.isEmpty { assignments.append("time_zone = " + MySQLTransferSQL.literal(timeZone)) }
        return "SET " + assignments.joined(separator: ", ") + ";\n"
    }

    /// Back to the dump’s own settings after an object.
    static func leave(_ settings: MySQLDatabaseDumpRoutine) -> String {
        var assignments = ["SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO'"]
        if !settings.collation.isEmpty { assignments.append("collation_connection = @puggledb_dump_collation_connection") }
        if let timeZone = settings.timeZone, !timeZone.isEmpty { assignments.append("time_zone = '+00:00'") }
        return "SET " + assignments.joined(separator: ", ") + ";\n"
    }
}
