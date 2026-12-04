import Foundation

// MARK: Objects to choose from

/// An object Generate Scripts can include, as its chooser lists them by group.
public struct MySQLScriptableObject: Hashable, Sendable, Identifiable {
    /// The groups of the chooser, in the order a script makes them.
    public enum Group: String, Hashable, Sendable, CaseIterable {
        case tables, functions, views, procedures, triggers, events

        /// The group’s title: "Tables", "Stored Procedures".
        public var title: String {
            switch self {
            case .tables: "Tables"
            case .functions: "Functions"
            case .views: "Views"
            case .procedures: "Stored Procedures"
            case .triggers: "Triggers"
            case .events: "Events"
            }
        }
    }

    /// What a script takes for it.
    public var target: RelationalDefinitionTarget
    /// The group it’s listed under.
    public var group: Group
    /// Its name, with its table for a trigger ("orders.trg_audit").
    public var displayName: String

    /// Its group and name, unique in a database.
    public var id: String { group.rawValue + "\u{0}" + displayName }

    public init(target: RelationalDefinitionTarget, group: Group, displayName: String) {
        self.target = target
        self.group = group
        self.displayName = displayName
    }
}

// MARK: The public API

/// MySQL’s scripting: Script As for every kind of object (from `SHOW CREATE …`), Generate Scripts in dependency order
/// with rows, Show Dependencies, the structure tab’s change plans (read from the server, so they keep every attribute
/// of a column), Select Top and Call. Every call reads the server as it is now through the session’s pooled
/// connections, one statement at a time, and works on MySQL 8.0 and 8.4 and Aurora MySQL 3 and 8.4.
///
/// Scripts are clean and deterministic: no dates or banners, a semicolon after each statement, DELIMITER lines around
/// bodies that hold semicolons. A DEFINER is written only when the options include owners
/// (`RelationalScriptOptions.includeOwner`), since making an object for another account needs SET_USER_ID (Aurora
/// MySQL 3) or SET_ANY_DEFINER (8.4). Errors are `MySQLCatalogError` sentences, or the server’s own error.
public enum MySQLScripting {
    // MARK: Script As

    /// The kinds of script a target offers, in menu order.
    public static func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] {
        MySQLScriptingBuilder.scriptKinds(for: target)
    }

    /// One kind of script for one target. Kinds that don’t apply (ALTER for a table) throw a sentence.
    public static func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                              server: MySQLServerInfo?, session: any RelationalSession) async throws -> String {
        try await MySQLScriptingBuilder.script(kind, for: target, options: options, server: server, session: session)
    }

    // MARK: Generate Scripts

    /// Every object Generate Scripts can include from a database, by group: tables, functions, views, procedures,
    /// triggers and events.
    public static func scriptableObjects(in database: String, session: any RelationalSession) async throws -> [MySQLScriptableObject] {
        let reader = MySQLCatalogReader(server: (session as? any MySQLSession)?.server)
        var objects: [MySQLScriptableObject] = []
        for object in try await reader.allObjects(in: database, session: session) where !object.traits.contains(.system) {
            objects.append(MySQLScriptableObject(target: .object(object.ref, object.kind), group: object.kind == .view ? .views : .tables,
                                                 displayName: object.ref.name))
        }
        for routine in try await reader.routines(in: "", database: database, session: session) {
            objects.append(MySQLScriptableObject(target: .routine(routine), group: routine.kind == .procedure ? .procedures : .functions,
                                                 displayName: routine.name))
        }
        for trigger in try await reader.triggers(in: database, session: session) {
            objects.append(MySQLScriptableObject(target: .trigger(trigger.tableRef, trigger.name), group: .triggers, displayName: trigger.table + "." + trigger.name))
        }
        for event in try await reader.events(in: database, session: session) {
            objects.append(MySQLScriptableObject(target: event.target, group: .events, displayName: event.name))
        }
        let ranks = Dictionary(uniqueKeysWithValues: MySQLScriptableObject.Group.allCases.enumerated().map { ($1, $0) })
        return objects.sorted { lhs, rhs in
            lhs.group == rhs.group ? lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending : ranks[lhs.group]! < ranks[rhs.group]!
        }
    }

    /// The order the targets would be scripted in, with notes on what the order can’t honor, for the sheet to show
    /// before it runs.
    public static func order(_ targets: [RelationalDefinitionTarget], session: any RelationalSession) async throws
        -> (targets: [RelationalDefinitionTarget], notes: [String]) {
        try await MySQLScriptingGenerator.order(targets, session: session)
    }

    /// One script for many objects, in dependency order, with their rows when the options say so (multi-row INSERTs in
    /// primary key order). Progress counts objects (and tables again for their rows) and names the current one;
    /// cancelling the task stops it with `CancellationError`.
    public static func generateScript(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, server: MySQLServerInfo?,
                                      session: any RelationalSession, progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> String {
        try await MySQLScriptingGenerator.generate(targets, options: options, server: server, session: session, progress: progress)
    }

    /// The same script handed to `write` a piece at a time as it’s written, so a big one never sits in memory whole.
    public static func generateScript(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, server: MySQLServerInfo?,
                                      session: any RelationalSession, progress: @escaping @Sendable (TransferProgress) -> Void = { _ in },
                                      write: @escaping @Sendable (String) async throws -> Void) async throws {
        try await MySQLScriptingGenerator.generate(targets, options: options, server: server, session: session, progress: progress, write: write)
    }

    // MARK: Dependencies

    /// What a target uses and what uses it: a table’s foreign keys both ways, the views that use it and its triggers; a
    /// view’s tables, views and functions, and the views that use it; the views that call a function. MySQL doesn’t
    /// track what routine, trigger and event bodies use, and the note says so.
    public static func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        try await MySQLScriptingDependencies.dependencies(of: target, session: session)
    }

    // MARK: Structure changes

    /// The plan for the structure tab’s edits, from the table as the server has it now (every column’s whole definition,
    /// its indexes and how many instant changes it has had): one ALTER TABLE with the fastest algorithm MySQL allows.
    public static func changePlan(_ edits: [RelationalTableEdit], for table: RelationalObjectRef, session: any RelationalSession) async throws
        -> MySQLChangePlan {
        let server = (session as? any MySQLSession)?.server
        let details = try await MySQLCatalogReader(server: server).mysqlDetails(of: table, session: session)
        return MySQLAlterPlanner.plan(edits, for: details.details, server: server)
    }

    /// The plan for the structure tab’s edits on details already read (`MySQLCatalogReader.mysqlDetails`).
    public static func changePlan(_ edits: [RelationalTableEdit], for details: MySQLTableDetails, server: MySQLServerInfo?) -> MySQLChangePlan {
        MySQLAlterPlanner.plan(edits, for: details.details, server: server)
    }

    /// The plan for changing a table’s options (engine, row format, character set and collation, comment, next
    /// AUTO_INCREMENT value, statistics, compression). A new character set converts the columns too when
    /// `convertsColumns` (which copies the table); otherwise only the table’s default changes.
    public static func optionsPlan(from old: MySQLTableOptions, to new: MySQLTableOptions, for details: MySQLTableDetails, convertsColumns: Bool = false,
                                   server: MySQLServerInfo?) -> MySQLChangePlan {
        MySQLAlterPlanner.planOptions(from: old, to: new, table: details.details, convertsColumns: convertsColumns, server: server)
    }

    // MARK: Select Top and Call

    /// The SELECT of a table’s or view’s first rows (all of them for nil), every visible column named.
    public static func selectTopSQL(_ object: RelationalObjectRef, rows: Int?, session: any RelationalSession) async throws -> String {
        let columns = try await MySQLCatalogReader(server: (session as? any MySQLSession)?.server).columnsWithFacts(of: object, session: session)
            .filter { !$0.facts.isInvisible }
        let list = columns.isEmpty ? "*" : columns.map { MySQLCatalogText.quote($0.column.name) }.joined(separator: ", ")
        return "SELECT \(list)\nFROM \(MySQLCatalogText.qualified(object))" + (rows.map { "\nLIMIT \(max($0, 0))" } ?? "")
    }

    /// The statements that call a procedure with values (by parameter name, nil for NULL, written for their types): IN
    /// values inline, INOUT ones through user variables set first, and a SELECT of the OUT and INOUT values after the
    /// CALL. Each string is one statement, to run in order on one connection.
    public static func callStatements(_ procedure: MySQLRoutineInfo, values: [String: String?], server: MySQLServerInfo?) -> [String] {
        let noBackslashEscapes = MySQLCatalogText.noBackslashEscapes(server)
        func literal(_ parameter: MySQLRoutineParameter) -> String {
            guard let value = values[parameter.name ?? ""] ?? nil else { return "NULL" }
            let category = MySQLCatalogTypeNames.category(ofBase: MySQLCatalogTypeNames.baseType(parameter.type))
            return MySQLCatalogColumns.literal(value, category: category, noBackslashEscapes: noBackslashEscapes)
        }
        var statements: [String] = []
        var arguments: [String] = []
        var outputs: [String] = []
        for parameter in procedure.parameters {
            let name = parameter.name ?? "p\(parameter.position)"
            let variable = "@" + MySQLScriptingBuilder.variableName(name)
            switch parameter.mode {
            case "OUT"?:
                statements.append("SET \(variable) = NULL")
                arguments.append(variable)
                outputs.append(variable + " AS " + MySQLCatalogText.quote(name))
            case "INOUT"?:
                statements.append("SET \(variable) = " + literal(parameter))
                arguments.append(variable)
                outputs.append(variable + " AS " + MySQLCatalogText.quote(name))
            default:
                arguments.append(literal(parameter))
            }
        }
        statements.append("CALL \(MySQLCatalogText.qualified(procedure.routine.database, procedure.routine.name))(" + arguments.joined(separator: ", ") + ")")
        if !outputs.isEmpty { statements.append("SELECT " + outputs.joined(separator: ", ")) }
        return statements
    }
}

// MARK: Dependencies

/// Reads what objects use and what uses them, from foreign keys, `VIEW_TABLE_USAGE`, `VIEW_ROUTINE_USAGE` (8.0.13) and
/// the triggers.
enum MySQLScriptingDependencies {
    /// The note every answer carries.
    static let note = note(server: nil)

    /// `note`, naming the server.
    static func note(server: MySQLServerInfo?) -> String {
        "\(mySQLOrMariaDB(server)) doesn’t track what procedures, functions, triggers and events use in their bodies, so those uses aren’t listed."
    }

    static func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        let note = Self.note(server: (session as? any MySQLSession)?.server)
        guard let subject = MySQLScriptSubject(target, defaultDatabase: session.defaultDatabase) else { return RelationalDependencies(note: note) }
        let reader = MySQLCatalogReader(server: (session as? any MySQLSession)?.server)
        switch subject {
        case .table(let ref):
            let keys = MySQLCatalogKeys.foreignKeys(try await session.query(MySQLCatalogSQL.foreignKeys(in: ref.database, table: ref.name), in: ref.database)
                .mySQLCatalogRows, table: ref)
            let uses = unique(keys.compactMap { $0.foreignKey.map { RelationalDefinitionTarget.object($0.table, .table) } })
            let referencing = MySQLCatalogKeys.references(try await session.query(MySQLCatalogSQL.referencingKeys(ref), in: ref.database).mySQLCatalogRows)
            var usedBy = unique(referencing.map { RelationalDefinitionTarget.object($0.table, .table) }.filter { $0 != .object(ref, .table) })
            usedBy += try await viewsUsing(ref, session: session)
            usedBy += try await reader.triggers(in: ref.database, table: ref.name, session: session).map { .trigger(ref, $0.name) }
            return RelationalDependencies(uses: uses, usedBy: usedBy, note: note)
        case .view(let ref) where isMariaDBServer(reader.server):
            return RelationalDependencies(uses: unique(try await mariaDBViewUses(ref, session: session)), usedBy: try await viewsUsing(ref, session: session),
                                          note: note)
        case .function(let database, let name) where isMariaDBServer(reader.server):
            return RelationalDependencies(usedBy: try await viewsUsing(RelationalObjectRef(database: database, schema: "", name: name), session: session),
                                          note: note)
        case .view(let ref):
            let rows = try await session.query(MySQLCatalogSQL.viewTableUsage(in: ref.database, view: ref.name), in: ref.database).mySQLCatalogRows
            var uses: [RelationalDefinitionTarget] = []
            let used = rows.compactMap { row -> RelationalObjectRef? in
                guard let schema = row.optional("table_schema"), let name = row.optional("table_name") else { return nil }
                return RelationalObjectRef(database: schema, schema: "", name: name)
            }
            let kinds = try await objectKinds(used, session: session)
            uses += used.map { .object($0, kinds[$0] ?? .table) }
            let routines = try await session.query(MySQLCatalogSQL.viewRoutineUsage(in: ref.database, view: ref.name), in: ref.database).mySQLCatalogRows
            uses += routines.compactMap { row in
                guard let schema = row.optional("routine_schema"), let name = row.optional("routine_name") else { return nil }
                return .routine(RelationalRoutine(database: schema, schema: "", name: name, routineID: "FUNCTION", kind: .function))
            }
            return RelationalDependencies(uses: unique(uses), usedBy: try await viewsUsing(ref, session: session), note: note)
        case .function(let database, let name):
            let rows = try await session.query(MySQLCatalogSQL.viewRoutineUsage(in: database, usedRoutine: (database, name)), in: database).mySQLCatalogRows
            let usedBy = rows.compactMap { row -> RelationalDefinitionTarget? in
                guard let schema = row.optional("view_schema"), let view = row.optional("view_name") else { return nil }
                return .object(RelationalObjectRef(database: schema, schema: "", name: view), .view)
            }
            return RelationalDependencies(usedBy: unique(usedBy), note: note)
        case .trigger(let database, let name, let table):
            var tableRef = table
            if tableRef == nil || tableRef?.name.isEmpty == true {
                tableRef = try await reader.triggers(in: database, session: session).first { $0.name.utf8.elementsEqual(name.utf8) }?.tableRef
            }
            return RelationalDependencies(uses: tableRef.map { [.object($0, .table)] } ?? [], note: note)
        case .index(let ref, _), .constraint(let ref, _):
            return RelationalDependencies(uses: [.object(ref, .table)], note: note)
        default:
            return RelationalDependencies(note: note)
        }
    }

    /// The views anywhere that use a table or view.
    static func viewsUsing(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalDefinitionTarget] {
        if isMariaDBServer((session as? any MySQLSession)?.server) {
            // MariaDB doesn’t track what views use: their definitions say.
            let rows = try await session.query(MariaDBCatalogSQL.views(naming: ref.database, ref.name), in: ref.database).mySQLCatalogRows
            return unique(rows.compactMap { row in
                guard let schema = row.optional("view_schema"), let view = row.optional("view_name"),
                      MariaDBCatalogSQL.uses(row.optional("definition") ?? "", named: ref.database, ref.name) else { return nil }
                return .object(RelationalObjectRef(database: schema, schema: "", name: view), .view)
            })
        }
        let rows = try await session.query(MySQLCatalogSQL.viewTableUsage(in: ref.database, usedTable: ref), in: ref.database).mySQLCatalogRows
        return unique(rows.compactMap { row in
            guard let schema = row.optional("view_schema"), let view = row.optional("view_name") else { return nil }
            return .object(RelationalObjectRef(database: schema, schema: "", name: view), .view)
        })
    }

    /// What a MariaDB view uses: the tables, views and stored functions its definition names.
    static func mariaDBViewUses(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalDefinitionTarget] {
        let rows = try await session.query(MariaDBCatalogSQL.views(in: ref.database, view: ref.name), in: ref.database).mySQLCatalogRows
        let named = rows.flatMap { MariaDBCatalogSQL.qualifiedNames(in: $0.optional("definition") ?? "") }
        let refs = named.map { RelationalObjectRef(database: $0.database, schema: "", name: $0.name) }
        // Read from the view’s own database: the first of two names may be a table’s, not a database’s.
        let kinds = try await objectKinds(refs, runningIn: ref.database, session: session)
        var uses: [RelationalDefinitionTarget] = refs.compactMap { used in kinds[used].map { .object(used, $0) } }
        // The rest are stored functions, or a table’s alias with a column (`p`.`name`).
        let others = named.filter { kinds[RelationalObjectRef(database: $0.database, schema: "", name: $0.name)] == nil }
        guard !others.isEmpty else { return uses }
        uses += try await session.query(MariaDBCatalogSQL.functions(among: others), in: ref.database).mySQLCatalogRows.compactMap { row in
            guard let schema = row.optional("routine_schema"), let name = row.optional("routine_name") else { return nil }
            return .routine(RelationalRoutine(database: schema, schema: "", name: name, routineID: "FUNCTION", kind: .function))
        }
        return uses
    }

    /// Whether each object is a table or a view, read in one query per database. Databases and names are told apart scalar
    /// by scalar, as MySQL keeps two that differ only in how an accent is written apart. With `home`, each query runs
    /// there rather than in the database it reads, which may not exist.
    static func objectKinds(_ refs: [RelationalObjectRef], runningIn home: String? = nil,
                            session: any RelationalSession) async throws -> [RelationalObjectRef: RelationalObjectKind] {
        var kinds: [RelationalObjectRef: RelationalObjectKind] = [:]
        for database in refs.map(\.database).uniqueByScalars() {
            let wanted = Set(refs.filter { ScalarName.same($0.database, database) }.map { ScalarName($0.name) })
            for row in try await session.query(MySQLCatalogSQL.objects(in: database), in: home ?? database).mySQLCatalogRows {
                guard let name = row.optional("name"), wanted.contains(ScalarName(name)) else { continue }
                kinds[RelationalObjectRef(database: database, schema: "", name: name)] = MySQLTableType.kind(row.optional("table_type") ?? "")
            }
        }
        return kinds
    }

    private static func unique(_ targets: [RelationalDefinitionTarget]) -> [RelationalDefinitionTarget] { MySQLCatalogText.unique(targets) }
}
