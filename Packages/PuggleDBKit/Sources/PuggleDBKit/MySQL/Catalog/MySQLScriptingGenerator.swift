import Foundation

/// Generate Scripts on MySQL: many objects in one script, in dependency order. Accounts and databases come first, then
/// each database’s objects in the order MySQL can make them: tables by their foreign keys (with `FOREIGN_KEY_CHECKS`
/// off around them when the keys form a cycle, or when rows follow), then their rows, functions (views may call them),
/// views in the order they use each other, procedures, indexes and constraints scripted on their own, triggers (after
/// the rows, so loading doesn’t fire them) and events. Routines, triggers and events run with the `sql_mode` they were
/// made under, so the script sets it before each one that needs another and puts the session’s back at the end; bodies
/// that hold semicolons come between DELIMITER lines. An object that can’t be scripted (dropped meanwhile, or a
/// definition the account may not see) becomes a comment, and the rest goes on.
///
/// The script is handed over a piece at a time: rows go out as they’re read, so a script with millions of rows never
/// sits in memory whole.
enum MySQLScriptingGenerator {
    typealias Text = MySQLCatalogText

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
        let subjects = unique(targets.compactMap { MySQLScriptSubject($0, defaultDatabase: session.defaultDatabase) })
        guard !subjects.isEmpty else { return }
        let reader = MySQLCatalogReader(server: server)
        let out = MySQLScriptOutput(write)
        let wantsSchema = options.data != .dataOnly
        let wantsData = options.data != .none
        let tableCount = subjects.filter { if case .table = $0 { true } else { false } }.count
        let expected = (wantsSchema ? subjects.count : 0) + (wantsData ? tableCount : 0)
        let counter = MySQLScriptProgress(expected: expected, report: progress)

        var mode = MySQLScriptModes(sessionMode: server?.sqlMode)
        let groups = group(subjects)
        let usesDatabases = options.includeUse || groups.filter { $0.database != nil }.count > 1

        // Accounts and databases, the server’s own.
        if let serverGroup = groups.first(where: { $0.database == nil }), wantsSchema {
            for subject in serverGroup.subjects {
                try Task.checkCancellation()
                try await out.write(await scriptOrComment(subject, options: options, server: server, reader: reader, session: session, mode: &mode))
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
                    try await out.write(await scriptOrComment(subject, options: options, server: server, reader: reader, session: session, mode: &mode))
                    counter.done(subject.displayName)
                }
            }
            if wantsData {
                for subject in order.tables {
                    guard case .table(let ref) = subject else { continue }
                    try Task.checkCancellation()
                    if let restore = mode.set("NO_AUTO_VALUE_ON_ZERO") { try await out.write(restore) }
                    do {
                        try await MySQLScriptingData.write(ref, rowsPerInsert: options.rowsPerInsert, server: server, reader: reader, session: session) {
                            try await out.write($0)
                        }
                    } catch let error as MySQLCatalogError {
                        try await out.write(MySQLScriptText.comment(error.message))
                    }
                    counter.done(ref.name)
                }
            }
            if turnsOffForeignKeys { try await out.write("SET FOREIGN_KEY_CHECKS = @puggledb_foreign_key_checks;") }
            if wantsSchema {
                for subject in order.rest {
                    try Task.checkCancellation()
                    try await out.write(await scriptOrComment(subject, options: options, server: server, reader: reader, session: session, mode: &mode))
                    counter.done(subject.displayName)
                }
            }
        }
        if let restore = mode.restore() { try await out.write(restore) }
    }

    /// The subjects without repeats, in the order first given.
    static func unique(_ subjects: [MySQLScriptSubject]) -> [MySQLScriptSubject] {
        var seen: Set<MySQLScriptSubject> = []
        return subjects.filter { seen.insert($0).inserted }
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

    /// One object’s CREATE, after the `SET sql_mode` it needs; a comment saying why when it can’t be scripted.
    static func scriptOrComment(_ subject: MySQLScriptSubject, options: RelationalScriptOptions, server: MySQLServerInfo?, reader: MySQLCatalogReader,
                                session: any RelationalSession, mode: inout MySQLScriptModes) async throws -> String {
        var scriptOptions = options
        scriptOptions.includeTriggers = false
        scriptOptions.includeUse = false
        do {
            if case .account = subject {
                return try await MySQLScriptingBuilder.createScripts(subject, options: scriptOptions, server: server, reader: reader, session: session)
                    .joined(separator: "\n")
            }
            let statement = try await reader.createStatement(for: subject.target, session: session)
            var lines: [String] = []
            if subject.keepsSQLMode, let objectMode = statement.sqlMode, let set = mode.set(objectMode) { lines.append(set) }
            // With checkExistence a CREATE runs only when the object isn’t there: IF NOT EXISTS (OR REPLACE for a view), or
            // a guarded DROP first where the server takes neither (routines and triggers before 8.0.29). Indexes and
            // constraints, which MySQL can’t guard, are written as they are.
            var createOptions = scriptOptions
            createOptions.checkExistence = options.checkExistence
            if options.checkExistence, !isView(subject), !isPart(subject), statement.ifNotExists(server: server) == nil {
                lines.append(MySQLScriptingBuilder.dropScript(subject, ifExists: true, server: server))
                createOptions.checkExistence = false
            }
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

    /// Whether a subject is part of a table (an index or constraint), which MySQL can’t guard with IF NOT EXISTS.
    static func isPart(_ subject: MySQLScriptSubject) -> Bool {
        switch subject {
        case .index, .constraint: true
        default: false
        }
    }

    /// The order the targets would be scripted in, database by database, with notes on what the order can’t honor.
    static func order(_ targets: [RelationalDefinitionTarget], session: any RelationalSession) async throws -> (targets: [RelationalDefinitionTarget], notes: [String]) {
        let subjects = unique(targets.compactMap { MySQLScriptSubject($0, defaultDatabase: session.defaultDatabase) })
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
    /// Functions, views in the order they use each other, procedures, indexes and constraints, triggers, events.
    var rest: [MySQLScriptSubject]
    /// The tables’ foreign keys form a cycle, so the script turns foreign key checks off while it makes them.
    var hasCycle: Bool
    var notes: [String]

    /// Orders a database’s subjects, reading the foreign keys and view usage they need (two or three queries).
    static func make(_ subjects: [MySQLScriptSubject], database: String, session: any RelationalSession) async throws -> MySQLScriptingOrder {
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
            var edges: [String: Set<String>] = [:]
            let names = Set(tables.map { $0.name.lowercased() })
            for row in rows {
                guard let table = row.optional("table_name")?.lowercased(), let target = row.optional("referenced_table")?.lowercased(),
                      (row.optional("referenced_schema") ?? database).caseInsensitiveCompare(database) == .orderedSame,
                      names.contains(table), names.contains(target), table != target else { continue }
                edges[table, default: []].insert(target)
            }
            (orderedTables, hasCycle) = topological(tables, key: { $0.name.lowercased() }, uses: edges)
        }
        var orderedViews = views
        var notes: [String] = []
        if views.count > 1 {
            let rows = try await session.query(MySQLCatalogSQL.viewTableUsage(in: database), in: database).mySQLCatalogRows
            var edges: [String: Set<String>] = [:]
            let names = Set(views.map { $0.name.lowercased() })
            for row in rows {
                guard let view = row.optional("view_name")?.lowercased(), let used = row.optional("table_name")?.lowercased(),
                      (row.optional("table_schema") ?? database).caseInsensitiveCompare(database) == .orderedSame,
                      names.contains(view), names.contains(used), view != used else { continue }
                edges[view, default: []].insert(used)
            }
            let (sorted, cycle) = topological(views, key: { $0.name.lowercased() }, uses: edges)
            orderedViews = sorted
            if cycle { notes.append("Some views use each other in a circle, which MySQL doesn’t allow; they’re in name order.") }
        }
        let rest = databases + functions + orderedViews.map { MySQLScriptSubject.view($0) } + procedures + parts + triggers + events
        return MySQLScriptingOrder(tables: orderedTables.map { .table($0) }, rest: rest, hasCycle: hasCycle, notes: notes)
    }

    /// Items with each after the ones it uses (Kahn’s algorithm, keeping the given order among equals); items in a
    /// cycle follow in the given order, and the second value says there was one.
    static func topological<Item>(_ items: [Item], key: (Item) -> String, uses: [String: Set<String>]) -> ([Item], Bool) {
        var remaining = items
        var placed: Set<String> = []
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

/// The `sql_mode` a script has set, so it’s set only when an object needs another, and put back at the end.
struct MySQLScriptModes {
    /// The mode the session had when the script began; nil when unknown.
    let sessionMode: String?
    private var current: String?
    private var saved = false

    init(sessionMode: String?) {
        self.sessionMode = sessionMode
        current = sessionMode
    }

    /// The statements that set `mode`, saving the session’s first; nil when it’s set already.
    mutating func set(_ mode: String) -> String? {
        guard mode != current else { return nil }
        var statement = ""
        if !saved {
            statement = "SET @puggledb_sql_mode = @@SESSION.sql_mode;\n"
            saved = true
        }
        current = mode
        return statement + "SET SESSION sql_mode = " + MySQLCatalogText.literal(mode) + ";"
    }

    /// The statement that puts the session’s mode back; nil when the script never changed it.
    func restore() -> String? {
        saved ? "SET SESSION sql_mode = @puggledb_sql_mode;" : nil
    }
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
