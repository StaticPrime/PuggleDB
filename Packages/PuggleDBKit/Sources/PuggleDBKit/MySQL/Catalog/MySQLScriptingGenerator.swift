import Foundation

/// Generate Scripts on MySQL: many objects in one script, in dependency order. Accounts and databases come first, then
/// each database’s objects in the order MySQL can make them: tables by their foreign keys (with `FOREIGN_KEY_CHECKS`
/// off around them when the keys form a cycle, or when rows follow), then their rows, functions (views may call them),
/// views in the order they use each other, procedures, indexes and constraints scripted on their own, triggers (after
/// the rows, so loading doesn’t fire them, and in the order they fire, which is the order they’re made in) and events. Routines, triggers and events run with the `sql_mode` they were
/// made under, so the script sets it before the first and before each one that needs another, whatever the mode of the
/// session it’s run in, and puts that back at the end; bodies that hold semicolons come between DELIMITER lines. Definitions
/// and rows are read with settings of the script’s own (`MySQLScriptReading`), so names are in backticks and TIMESTAMPs in
/// UTC whatever the session’s `sql_mode` and time zone: the script sets `time_zone` around the tables whose rows or defaults
/// hold TIMESTAMPs, and before each event, whose schedule is in its own. An object that can’t be scripted (dropped meanwhile,
/// or a definition the account may not see) becomes a comment, and the rest goes on.
///
/// The script is handed over a piece at a time: rows go out as they’re read, so a script with millions of rows never
/// sits in memory whole.
enum MySQLScriptingGenerator {
    typealias Text = MySQLCatalogText

    /// The `sql_mode` rows are loaded in, and the tables and views that read otherwise (or not at all) in other modes are
    /// made in: backslashes escape, `"` quotes strings, zero dates and an AUTO_INCREMENT 0 are kept as they are.
    static let neutralMode = "NO_AUTO_VALUE_ON_ZERO"

    /// The time zone definitions and rows are read in, and TIMESTAMPs written for.
    static let utc = "+00:00"

    /// The whole script, as one text.
    static func generate(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, server: MySQLServerInfo?, session: any RelationalSession,
                         progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        let text = MySQLScriptText()
        try await generate(targets, options: options, server: server, session: session, progress: progress) { text.append($0) }
        return text.text
    }

    /// The script handed to `write` a piece at a time; the pieces joined are what `generate` returns.
    static func generate(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, server: MySQLServerInfo?, session: any RelationalSession,
                         progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws {
        let reading = MySQLScriptReading(session)
        do {
            try await generate(targets, options: options, server: server, session: session, reading: reading, progress: progress, write: write)
        } catch {
            await reading.close()
            throw error
        }
        await reading.close()
    }

    /// The script, its definitions and rows read through `reading`.
    private static func generate(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, server: MySQLServerInfo?,
                                 session: any RelationalSession, reading: MySQLScriptReading, progress: @escaping @Sendable (TransferProgress) -> Void,
                                 write: @escaping @Sendable (String) async throws -> Void) async throws {
        let subjects = Text.unique(targets.compactMap { MySQLScriptSubject($0, defaultDatabase: session.defaultDatabase) })
        guard !subjects.isEmpty else { return }
        let reader = MySQLCatalogReader(server: server)
        let out = MySQLScriptOutput(write)
        let wantsSchema = options.data != .dataOnly
        let wantsData = options.data != .none
        let tableCount = subjects.filter { if case .table = $0 { true } else { false } }.count
        let expected = (wantsSchema ? subjects.count : 0) + (wantsData ? tableCount : 0)
        let counter = MySQLScriptProgress(expected: expected, report: progress)

        var settings = MySQLScriptSettings()
        let groups = group(subjects)
        let usesDatabases = options.includeUse || groups.filter { $0.database != nil }.count > 1

        // Accounts and databases, the server’s own.
        if let serverGroup = groups.first(where: { $0.database == nil }), wantsSchema {
            for subject in serverGroup.subjects {
                try Task.checkCancellation()
                try await out.write(await scriptOrComment(subject, options: options, server: server, reader: reader, session: session, reading: reading, settings: &settings))
                counter.done(subject.displayName)
            }
        }
        for group in groups where group.database != nil {
            let database = group.database ?? ""
            try Task.checkCancellation()
            if usesDatabases { try await out.write("USE \(Text.quote(database));") }
            let order = try await MySQLScriptingOrder.make(group.subjects, database: database, session: session)
            for note in order.notes { try await out.write(MySQLScriptText.comment(note)) }
            let turnsOffForeignKeys = !order.tables.isEmpty && (order.hasCycle || wantsData)
            if turnsOffForeignKeys {
                try await out.write("SET @puggledb_foreign_key_checks = @@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS = 0;")
            }
            if wantsSchema {
                for subject in order.tables {
                    try Task.checkCancellation()
                    try await out.write(await scriptOrComment(subject, options: options, server: server, reader: reader, session: session, reading: reading, settings: &settings))
                    counter.done(subject.displayName)
                }
            }
            if wantsData {
                for subject in order.tables {
                    guard case .table(let ref) = subject else { continue }
                    try Task.checkCancellation()
                    do {
                        let columns = try await reader.columnsWithFacts(of: ref, session: session)
                        let sets = [settings.set(.sqlMode, neutralMode), columns.contains { $0.facts.dataType == "timestamp" } ? settings.set(.timeZone, utc) : nil]
                        try await out.write(sets.compactMap { $0 }.joined(separator: "\n"))
                        try await MySQLScriptingData.write(ref, columns: columns, rowsPerInsert: options.rowsPerInsert, server: server, session: reading) {
                            try await out.write($0)
                        }
                    } catch let error as MySQLCatalogError {
                        try await out.write(MySQLScriptText.comment(error.message))
                    }
                    counter.done(ref.name)
                }
            }
            if turnsOffForeignKeys { try await out.write("SET FOREIGN_KEY_CHECKS = @puggledb_foreign_key_checks;") }
            if let restore = settings.restore(.timeZone) { try await out.write(restore) }
            if wantsSchema {
                for subject in order.rest {
                    try Task.checkCancellation()
                    try await out.write(await scriptOrComment(subject, options: options, server: server, reader: reader, session: session, reading: reading, settings: &settings))
                    counter.done(subject.displayName)
                }
            }
        }
        try await out.write([settings.restore(.sqlMode), settings.restore(.timeZone)].compactMap { $0 }.joined(separator: "\n"))
    }

    /// Subjects grouped by database: the server’s (accounts and databases, nil) first, then databases in the order they
    /// first appear.
    static func group(_ subjects: [MySQLScriptSubject]) -> [(database: String?, subjects: [MySQLScriptSubject])] {
        var groups: [(database: String?, subjects: [MySQLScriptSubject])] = []
        for subject in subjects {
            let key = subject.database
            if let index = groups.firstIndex(where: { $0.database == key }) {
                groups[index].subjects.append(subject)
            } else {
                groups.append((key, [subject]))
            }
        }
        return groups.sorted { ($0.database == nil ? 0 : 1) < ($1.database == nil ? 0 : 1) }
    }

    /// One object’s CREATE, after the settings it needs; a comment saying why when it can’t be scripted.
    static func scriptOrComment(_ subject: MySQLScriptSubject, options: RelationalScriptOptions, server: MySQLServerInfo?, reader: MySQLCatalogReader,
                                session: any RelationalSession, reading: MySQLScriptReading, settings: inout MySQLScriptSettings) async throws -> String {
        var scriptOptions = options
        scriptOptions.includeTriggers = false
        scriptOptions.includeUse = false
        do {
            if case .account = subject {
                return try await MySQLScriptingBuilder.createScripts(subject, options: scriptOptions, server: server, reader: reader, session: session)
                    .joined(separator: "\n")
            }
            let statement = try await reader.createStatement(for: subject.target, session: reading)
            var lines = MySQLScriptingBuilder.settingLines(for: statement, subject: subject, settings: &settings)
            // With checkExistence a CREATE runs only when the object isn’t there: IF NOT EXISTS (OR REPLACE for a view), or
            // a guarded DROP first where the server takes neither (routines and triggers before 8.0.29). Indexes and
            // constraints, which MySQL can’t guard, are written as they are.
            var createOptions = scriptOptions
            createOptions.checkExistence = options.checkExistence
            if options.checkExistence, !isView(subject), !isPart(subject), statement.ifNotExists(server: server) == nil {
                lines.append(MySQLScriptingBuilder.dropScript(subject, ifExists: true, server: server))
                createOptions.checkExistence = false
            }
            if let note = await MySQLScriptingBuilder.lostTextNote(statement, subject: subject, server: server, session: reading) { lines.append(note) }
            lines.append(MySQLScriptingBuilder.createText(statement, subject: subject, options: createOptions, server: server))
            return lines.joined(separator: "\n")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let reason = (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
            return MySQLScriptText.comment("“\(subject.displayName)” wasn’t scripted: \(reason)")
        }
    }

    /// Whether a subject is a view (which takes OR REPLACE rather than IF NOT EXISTS).
    static func isView(_ subject: MySQLScriptSubject) -> Bool {
        if case .view = subject { true } else { false }
    }

    /// Whether a subject is an event, whose schedule is in a time zone of its own.
    static func isEvent(_ subject: MySQLScriptSubject) -> Bool {
        if case .event = subject { true } else { false }
    }

    /// Whether a subject is part of a table (an index or constraint), which MySQL can’t guard with IF NOT EXISTS.
    static func isPart(_ subject: MySQLScriptSubject) -> Bool {
        switch subject {
        case .index, .constraint: true
        default: false
        }
    }

    /// The order the targets would be scripted in, database by database, with notes on what the order can’t honor.
    static func order(_ targets: [RelationalDefinitionTarget], session: any RelationalSession) async throws -> (targets: [RelationalDefinitionTarget], notes: [String]) {
        let subjects = Text.unique(targets.compactMap { MySQLScriptSubject($0, defaultDatabase: session.defaultDatabase) })
        var ordered: [RelationalDefinitionTarget] = []
        var notes: [String] = []
        for group in group(subjects) {
            guard let database = group.database else {
                ordered += group.subjects.map(\.target)
                continue
            }
            let order = try await MySQLScriptingOrder.make(group.subjects, database: database, session: session)
            ordered += (order.tables + order.rest).map(\.target)
            notes += order.notes
        }
        return (ordered, notes)
    }
}

// MARK: Order

/// One database’s subjects in the order a script makes them.
struct MySQLScriptingOrder {
    /// Tables, each after the tables it points at (as far as cycles allow).
    var tables: [MySQLScriptSubject]
    /// Functions, views in the order they use each other, procedures, indexes and constraints, triggers in the order they
    /// fire, events.
    var rest: [MySQLScriptSubject]
    /// The tables’ foreign keys form a cycle, so the script turns foreign key checks off while it makes them.
    var hasCycle: Bool
    var notes: [String]

    /// Orders a database’s subjects, reading the foreign keys, view usage and trigger order they need (up to three queries).
    /// Tables and views are told apart by their names in lower case, scalar by scalar (`MySQLQuoting.isSameName`): MySQL keeps
    /// canonically equivalent names apart, which Swift’s strings take for the same. A key or a use in another database (by
    /// the server’s rule for database names, `RelationalDatabaseNames`) orders nothing.
    static func make(_ subjects: [MySQLScriptSubject], database: String, session: any RelationalSession) async throws -> MySQLScriptingOrder {
        func key(_ name: String) -> [UInt8] { Array(name.lowercased().utf8) }
        func isHere(_ schema: String?) -> Bool {
            schema.map { RelationalDatabaseNames.areSame($0, database, kind: .mySQL, dialect: session.dialect) } ?? true
        }
        var tables: [RelationalObjectRef] = []
        var views: [RelationalObjectRef] = []
        var functions: [MySQLScriptSubject] = []
        var procedures: [MySQLScriptSubject] = []
        var parts: [MySQLScriptSubject] = []
        var triggers: [MySQLScriptSubject] = []
        var events: [MySQLScriptSubject] = []
        var databases: [MySQLScriptSubject] = []
        for subject in subjects {
            switch subject {
            case .table(let ref): tables.append(ref)
            case .view(let ref): views.append(ref)
            case .function: functions.append(subject)
            case .procedure: procedures.append(subject)
            case .index, .constraint: parts.append(subject)
            case .trigger: triggers.append(subject)
            case .event: events.append(subject)
            case .database, .account: databases.append(subject)
            }
        }
        var hasCycle = false
        var orderedTables = tables
        if tables.count > 1 {
            let rows = try await session.query(MySQLCatalogSQL.foreignKeys(in: database), in: database).mySQLCatalogRows
            var edges: [[UInt8]: Set<[UInt8]>] = [:]
            let names = Set(tables.map { key($0.name) })
            for row in rows {
                guard let table = row.optional("table_name").map(key), let target = row.optional("referenced_table").map(key), isHere(row.optional("referenced_schema")),
                      names.contains(table), names.contains(target), table != target else { continue }
                edges[table, default: []].insert(target)
            }
            (orderedTables, hasCycle) = topological(tables, key: { key($0.name) }, uses: edges)
        }
        var orderedViews = views
        var notes: [String] = []
        if views.count > 1 {
            let uses: [(view: String?, schema: String?, used: String?)]
            if isMariaDBServer((session as? any MySQLSession)?.server) {
                // MariaDB doesn’t track what views use: their definitions say.
                uses = try await session.query(MariaDBCatalogSQL.views(in: database), in: database).mySQLCatalogRows.flatMap { row in
                    MariaDBCatalogSQL.qualifiedNames(in: row.optional("definition") ?? "").map { (row.optional("view_name"), $0.database, $0.name) }
                }
            } else {
                uses = try await session.query(MySQLCatalogSQL.viewTableUsage(in: database), in: database).mySQLCatalogRows.map {
                    ($0.optional("view_name"), $0.optional("table_schema"), $0.optional("table_name"))
                }
            }
            var edges: [[UInt8]: Set<[UInt8]>] = [:]
            let names = Set(views.map { key($0.name) })
            for row in uses {
                guard let view = row.view.map(key), let used = row.used.map(key), isHere(row.schema),
                      names.contains(view), names.contains(used), view != used else { continue }
                edges[view, default: []].insert(used)
            }
            let (sorted, cycle) = topological(views, key: { key($0.name) }, uses: edges)
            orderedViews = sorted
            if cycle {
                let server = (session as? any MySQLSession)?.server
                notes.append("Some views use each other in a circle, which \(mySQLOrMariaDB(server)) doesn’t allow; they’re in name order.")
            }
        }
        // Triggers of one timing and event fire in the order they’re made.
        if triggers.count > 1 {
            let rows = try await session.query(MySQLCatalogSQL.triggers(in: database), in: database).mySQLCatalogRows
            let order = rows.compactMap { $0.optional("name") }
            func rank(_ subject: MySQLScriptSubject) -> Int {
                guard case .trigger(_, let name, _) = subject else { return order.count }
                return order.firstIndex { $0.utf8.elementsEqual(name.utf8) } ?? order.count
            }
            let ranked = triggers.enumerated().map { (rank: rank($1), given: $0, subject: $1) }
            triggers = ranked.sorted { ($0.rank, $0.given) < ($1.rank, $1.given) }.map(\.subject)
        }
        let rest = databases + functions + orderedViews.map { MySQLScriptSubject.view($0) } + procedures + parts + triggers + events
        return MySQLScriptingOrder(tables: orderedTables.map { .table($0) }, rest: rest, hasCycle: hasCycle, notes: notes)
    }

    /// Items with each after the ones it uses (Kahn’s algorithm, keeping the given order among equals); items in a
    /// cycle follow in the given order, and the second value says there was one.
    static func topological<Item, Key: Hashable>(_ items: [Item], key: (Item) -> Key, uses: [Key: Set<Key>]) -> ([Item], Bool) {
        var remaining = items
        var placed: Set<Key> = []
        var ordered: [Item] = []
        var hasCycle = false
        while !remaining.isEmpty {
            if let index = remaining.firstIndex(where: { item in (uses[key(item)] ?? []).allSatisfy { placed.contains($0) } }) {
                let item = remaining.remove(at: index)
                placed.insert(key(item))
                ordered.append(item)
            } else {
                hasCycle = true
                let item = remaining.removeFirst()
                placed.insert(key(item))
                ordered.append(item)
            }
        }
        return (ordered, hasCycle)
    }
}

// MARK: Writing

/// The session settings a script has set, so each is set only when an object needs another value, and put back after. What
/// the session a script is run in has isn’t known, so a setting’s first value is always set.
struct MySQLScriptSettings {
    /// A session variable a script sets.
    enum Setting: String { case sqlMode = "sql_mode", timeZone = "time_zone" }

    private var current: [Setting: String] = [:]

    /// The statements that set `setting` to `value`, saving the session’s own first; nil when it’s set already.
    mutating func set(_ setting: Setting, _ value: String) -> String? {
        guard value != current[setting] else { return nil }
        let name = setting.rawValue
        let saving = current[setting] == nil ? "SET @puggledb_\(name) = @@SESSION.\(name);\n" : ""
        current[setting] = value
        return saving + "SET SESSION \(name) = " + MySQLCatalogText.literal(value) + ";"
    }

    /// The statement that puts the session’s own value back; nil when the script hasn’t changed it (since).
    mutating func restore(_ setting: Setting) -> String? {
        current.removeValue(forKey: setting).map { _ in "SET SESSION \(setting.rawValue) = @puggledb_\(setting.rawValue);" }
    }
}

/// The session a script’s definitions and rows are read through: a connection of its own, to one database at a time, whose
/// settings aren’t the session’s. Names come in backticks, whatever `sql_mode` says, and TIMESTAMPs in UTC, whatever the time
/// zone. Everything else is the session’s.
final class MySQLScriptReading: RelationalSession, @unchecked Sendable {
    // Unchecked: `current` is only touched under `lock`.
    private let base: any RelationalSession
    private let lock = NSLock()
    private var current: (database: String, connection: any RelationalConnection)?

    /// What its connections are set up with.
    static let setup = "SET SESSION sql_mode = '', time_zone = '\(MySQLScriptingGenerator.utc)', sql_quote_show_create = 1"

    init(_ base: any RelationalSession) {
        self.base = base
    }

    var kind: DatabaseKind { base.kind }
    var dialect: any RelationalDialect { base.dialect }
    var serverDescription: String { base.serverDescription }
    var serverVersion: String { base.serverVersion }
    var user: String { base.user }
    var isReadOnly: Bool { base.isReadOnly }
    var defaultDatabase: String { base.defaultDatabase }

    func databases() async throws -> [RelationalDatabase] { try await base.databases() }

    /// Its connection for `body`, which the next call to the same database gets too. After an error it’s closed, so the next
    /// call opens another.
    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        let connection = try await connection(to: database)
        do {
            return try await body(connection)
        } catch {
            await close()
            throw error
        }
    }

    private func connection(to database: String) async throws -> any RelationalConnection {
        if let current = lock.withLock({ current }), ScalarName.same(current.database, database) { return current.connection }
        await close()
        let connection = try await base.openConnection(to: database)
        do {
            _ = try await connection.execute(Self.setup)
        } catch {
            await connection.close()
            throw error
        }
        lock.withLock { current = (database, connection) }
        return connection
    }

    func openConnection(to database: String) async throws -> any RelationalConnection { try await base.openConnection(to: database) }

    /// Closes the connection it has open.
    func close() async {
        let open = lock.withLock { () -> (any RelationalConnection)? in
            defer { current = nil }
            return current?.connection
        }
        await open?.close()
    }

    func disconnect() async { await close() }
}

/// Hands a script over a piece at a time: each piece trimmed, a blank line between pieces, empty ones left out.
final class MySQLScriptOutput: @unchecked Sendable {
    // Unchecked: `started` is only touched under `lock`, and the handler is Sendable.
    private let lock = NSLock()
    private var started = false
    private let handler: @Sendable (String) async throws -> Void

    init(_ handler: @escaping @Sendable (String) async throws -> Void) {
        self.handler = handler
    }

    func write(_ piece: String) async throws {
        let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let isFirst = lock.withLock { () -> Bool in
            defer { started = true }
            return !started
        }
        try await handler((isFirst ? "" : "\n") + trimmed + "\n")
    }
}

/// Text gathered from pieces handed over by any task.
final class MySQLScriptText: @unchecked Sendable {
    // Unchecked: `pieces` is only touched under `lock`.
    private let lock = NSLock()
    private var pieces: [String] = []

    func append(_ piece: String) {
        lock.withLock { pieces.append(piece) }
    }

    var text: String { lock.withLock { pieces.joined() } }

    /// A comment line (or lines) in a script: `-- …`.
    static func comment(_ text: String) -> String {
        text.components(separatedBy: .newlines).map { "-- " + $0 }.joined(separator: "\n")
    }
}

/// Counts a script’s objects as they’re written, for progress.
final class MySQLScriptProgress: @unchecked Sendable {
    // Unchecked: `count` is only touched under `lock`.
    private let lock = NSLock()
    private var count = 0
    private let expected: Int
    private let report: @Sendable (TransferProgress) -> Void

    init(expected: Int, report: @escaping @Sendable (TransferProgress) -> Void) {
        self.expected = expected
        self.report = report
    }

    func done(_ item: String) {
        let done = lock.withLock { () -> Int in
            count += 1
            return count
        }
        report(TransferProgress(documents: min(done, max(expected, 1)), expectedDocuments: expected, item: item))
    }
}
