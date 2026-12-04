import Foundation

/// Generate Scripts: many objects in one script, in dependency order. Server-level objects come first, then each
/// database’s objects in creation order, written in phases so nothing waits on what comes later: every CREATE, then role
/// memberships, then the rows, then indexes and statistics, checks and foreign keys (so cycles never block), triggers
/// (so loading rows doesn’t fire them), and last extended properties and permissions. Objects that can’t be scripted
/// (an encrypted module, one dropped meanwhile) become comments, and the rest goes on; schemas every database has
/// (`dbo`, `sys`…) are left out without a word, and a system-versioned table brings its history table.
///
/// The script is handed over a piece at a time as it’s written: rows go out as they’re read, so a script with millions
/// of rows never sits in memory whole; only one database’s definitions are held at once.
enum SQLServerScriptGenerator {
    /// The whole script, as one text.
    static func generate(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, server: SQLServerServerInfo?, session: any RelationalSession,
                         progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        let text = SQLServerTextCollector()
        try await generate(targets, options: options, server: server, session: session, progress: progress) { text.append($0) }
        return text.text
    }

    /// The script handed to `write` a piece at a time; the pieces joined are what `generate` returns.
    static func generate(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, server: SQLServerServerInfo?, session: any RelationalSession,
                         progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws {
        guard !targets.isEmpty else { return }
        let stream = SQLServerScriptStream(write)
        let groups = group(targets, session: session)
        let wantsSchema = options.data != .dataOnly
        let wantsData = options.data != .none
        // Progress counts each object once, and each table once more for its rows.
        let tableTargets = targets.filter { if case .object(_, let kind) = $0 { return kind == .table } else { return false } }.count
        let expected = (wantsSchema ? targets.count : 0) + (wantsData ? tableTargets : 0)
        var done = 0
        func report(_ item: String) {
            done += 1
            progress(TransferProgress(documents: min(done, max(expected, 1)), expectedDocuments: expected, item: item))
        }

        var assembler = SQLServerScriptAssembler(current: wantsSchema ? .standard : nil)
        if wantsSchema { assembler.add(SQLServerScriptSettings.standard.statements(from: nil)) }
        for (database, groupTargets) in groups {
            try Task.checkCancellation()
            let probeDatabase = database ?? SQLServerScriptCatalog.serverDatabase
            let context = try await SQLServerScriptContext.make(options: options, server: server, session: session, database: probeDatabase)
            let index = database == nil ? nil : try await SQLServerDependencyIndex.read(database: probeDatabase, session: session)
            var items: [SQLServerScriptOrdering.Item] = []
            for target in groupTargets {
                if case .schema(_, let name) = target, SQLServerObjectScripts.isBuiltInSchema(name) {
                    report(name)
                    continue
                }
                do {
                    items.append(SQLServerScriptOrdering.Item(target: target, subject: try await SQLServerScriptBuilder.subject(of: target, session: session)))
                } catch let error as SQLServerScriptingError {
                    assembler.add(SQLServerScriptText.comment(error.message))
                    report(target.name)
                }
            }
            if wantsSchema, let index { items += historyTables(for: items, database: probeDatabase, index: index) }
            let ordered = SQLServerScriptOrdering.order(items, index: index)
            if (options.includeUse || groups.count > 1), context.allowsUse {
                assembler.add("USE \(SQLServerScriptText.quote(probeDatabase));")
            }
            for note in SQLServerScriptOrdering.notes(ordered, index: index) {
                assembler.add(SQLServerScriptText.comment(note))
            }
            var phases = Phases()
            if wantsSchema {
                for item in ordered {
                    try Task.checkCancellation()
                    do {
                        let script = try await SQLServerScriptBuilder.objectScript(for: item.subject, database: probeDatabase, context: context, session: session)
                        phases.add(script, for: item, bucket: SQLServerScriptOrdering.bucket(item, index: index).0)
                    } catch let error as SQLServerScriptingError {
                        if case .schema = item.subject, error.reason == .notScriptable {
                            // A schema every database has, under another name than the usual ones: left out quietly.
                        } else {
                            phases.creates.append(SQLServerScriptBatch(SQLServerScriptText.comment(error.message)))
                        }
                    }
                    if !item.isAddedHistory { report(item.subject.displayName) }
                }
            }
            assembler.add(phases.creates)
            assembler.add(phases.memberships)
            if wantsData, let database {
                try await stream.write(assembler.takeBatches())
                let tables = ordered.compactMap { item -> SQLServerQualifiedName? in
                    if case .table(let name) = item.subject, !item.isAddedHistory { return name }
                    return nil
                }
                let dataTables = wantsSchema ? tables : SQLServerScriptOrdering.dataOrder(tables, index: index)
                for name in dataTables {
                    try Task.checkCancellation()
                    do {
                        let table = try await SQLServerTableDefinition.read(.table, schema: name.schema, name: name.name, database: database,
                                                                             parts: [.header, .indexes], context: context, session: session)
                        try await SQLServerDataScript.write(for: table, database: database, rowsPerInsert: options.rowsPerInsert, session: session) { batches in
                            try await stream.write(batches)
                        }
                    } catch let error as SQLServerScriptingError {
                        try await stream.write([SQLServerScriptText.comment(error.message)])
                    }
                    report(name.display)
                }
            }
            assembler.add(phases.indexes)
            assembler.add(phases.constraints)
            assembler.add(phases.triggers)
            assembler.add(phases.properties)
            assembler.add(phases.permissions)
            try await stream.write(assembler.takeBatches())
        }
        try await stream.write(assembler.finish())
    }

    /// The history tables of the system-versioned tables among the items that aren’t among them already: a script
    /// makes a history table before its table, with its own indexes and storage.
    static func historyTables(for items: [SQLServerScriptOrdering.Item], database: String, index: SQLServerDependencyIndex) -> [SQLServerScriptOrdering.Item] {
        var present: Set<SQLServerQualifiedName> = []
        for item in items {
            if case .table(let name) = item.subject { present.insert(name) }
        }
        var added: [SQLServerScriptOrdering.Item] = []
        for item in items {
            guard case .table(let name) = item.subject, let id = index.ids[name], let historyID = index.historyTables[id],
                  let history = index.objects[historyID]?.name, !present.contains(history) else { continue }
            present.insert(history)
            let ref = RelationalObjectRef(database: database, schema: history.schema, name: history.name)
            added.append(SQLServerScriptOrdering.Item(target: .object(ref, .table), subject: .table(history), isAddedHistory: true))
        }
        return added
    }

    /// The computed order of `targets` in each database, with notes on references the script can’t honor.
    static func order(_ targets: [RelationalDefinitionTarget], session: any RelationalSession) async throws -> SQLServerScriptOrder {
        var order = SQLServerScriptOrder()
        for (database, groupTargets) in group(targets, session: session) {
            let index = database == nil ? nil : try await SQLServerDependencyIndex.read(database: database ?? "", session: session)
            var items: [SQLServerScriptOrdering.Item] = []
            for target in groupTargets {
                if case .schema(_, let name) = target, SQLServerObjectScripts.isBuiltInSchema(name) { continue }
                items.append(SQLServerScriptOrdering.Item(target: target, subject: try await SQLServerScriptBuilder.subject(of: target, session: session)))
            }
            if let index, let database { items += historyTables(for: items, database: database, index: index) }
            let ordered = SQLServerScriptOrdering.order(items, index: index)
            order.targets += ordered.map(\.target)
            order.notes += SQLServerScriptOrdering.notes(ordered, index: index)
        }
        return order
    }

    /// Targets grouped by database, server-level objects first (nil), then databases in the order they first appear.
    /// Databases’ names are compared as the server compares them (`RelationalDatabaseNames.areSame`): under the usual
    /// collations “Shop” and “shop” are one database; under a binary one, two names that differ only in how an accent is
    /// written are two, each scripted with its own dependencies.
    static func group(_ targets: [RelationalDefinitionTarget], session: any RelationalSession) -> [(String?, [RelationalDefinitionTarget])] {
        var groups: [(String?, [RelationalDefinitionTarget])] = []
        func key(_ target: RelationalDefinitionTarget) -> String? {
            if case .other(let word, _, _, _, let parent) = target, let kind = SQLServerScriptTargetKind(word: word, hasParent: parent != nil),
               [.login, .serverRole, .serverTrigger, .database].contains(kind) {
                return nil
            }
            return target.database ?? session.defaultDatabase
        }
        func same(_ one: String?, _ other: String?) -> Bool {
            switch (one, other) {
            case let (one?, other?): RelationalDatabaseNames.areSame(one, other, kind: session.kind, dialect: session.dialect)
            case (nil, nil): true
            default: false
            }
        }
        for target in targets {
            let database = key(target)
            if let position = groups.firstIndex(where: { same($0.0, database) }) {
                groups[position].1.append(target)
            } else {
                groups.append((database, [target]))
            }
        }
        return groups.sorted { ($0.0 == nil ? 0 : 1) < ($1.0 == nil ? 0 : 1) }
    }

    /// Objects’ scripts gathered by phase.
    struct Phases {
        var creates: [SQLServerScriptBatch] = []
        var memberships: [String] = []
        var indexes: [String] = []
        var constraints: [String] = []
        var triggers: [SQLServerScriptBatch] = []
        var properties: [String] = []
        var permissions: [String] = []
        private var seenMemberships: Set<String> = []

        /// Adds an object’s script. A trigger, index, statistic or constraint scripted on its own goes in its own phase
        /// (`bucket` is the item’s place in the order: 13 for triggers).
        mutating func add(_ script: SQLServerObjectScript, for item: SQLServerScriptOrdering.Item, bucket: Int) {
            switch item.subject {
            case .index, .statistics:
                indexes += script.create.map(\.sql)
            case .constraint:
                constraints += script.create.map(\.sql)
            case .databaseTrigger:
                triggers += script.create
            case .module where bucket == 13:
                triggers += script.create
            default:
                creates += script.create
            }
            for membership in script.memberships where seenMemberships.insert(membership).inserted {
                memberships.append(membership)
            }
            indexes += script.indexes
            constraints += script.constraints
            triggers += script.triggers
            properties += script.properties
            permissions += script.permissions
        }
    }
}

// MARK: Writing a script a piece at a time

/// Hands a script over a piece at a time, joined exactly as `SQLServerScriptText.script` joins batches: each batch with
/// its ends’ line breaks trimmed, ending in a `GO` line, a blank line before every batch but the first, empty batches
/// left out.
final class SQLServerScriptStream: @unchecked Sendable {
    // Unchecked: `started` is only touched under `lock`, and the handler is Sendable.
    private let lock = NSLock()
    private var started = false
    private let handler: @Sendable (String) async throws -> Void

    init(_ handler: @escaping @Sendable (String) async throws -> Void) {
        self.handler = handler
    }

    func write(_ batches: [String]) async throws {
        var text = ""
        for batch in batches {
            let trimmed = batch.trimmingCharacters(in: .newlines)
            guard !trimmed.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let isFirst = lock.withLock { () -> Bool in
                defer { started = true }
                return !started
            }
            text += (isFirst ? "" : "\n") + trimmed + "\nGO\n"
        }
        if !text.isEmpty { try await handler(text) }
    }
}

/// Text gathered from pieces handed over by any task.
final class SQLServerTextCollector: @unchecked Sendable {
    // Unchecked: `pieces` is only touched under `lock`.
    private let lock = NSLock()
    private var pieces: [String] = []

    func append(_ piece: String) {
        lock.withLock { pieces.append(piece) }
    }

    var text: String { lock.withLock { pieces.joined() } }
}
