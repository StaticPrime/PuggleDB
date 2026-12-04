import Foundation

/// One database as a dump writes it: its tables (with the columns their INSERTs write and the key their rows are read
/// in), views in the order they can be made, routines, triggers in the order they fire, and events.
struct MySQLDatabaseDumpPlan: Sendable {
    var name: String
    /// `CREATE DATABASE IF NOT EXISTS …` with its character set and collation, when the dump makes databases.
    var createStatement: String?
    var tables: [MySQLDatabaseDumpTable] = []
    /// Views, by name (`MySQLDatabaseDumpCatalog.viewOrder` orders them, with other databases’).
    var views: [String] = []
    /// Functions first (a view may call one), then procedures.
    var routines: [MySQLDatabaseDumpRoutine] = []
    /// Each table’s triggers in the order they fire, so making them in this order keeps it.
    var triggers: [MySQLDatabaseDumpTrigger] = []
    var events: [MySQLDatabaseDumpRoutine] = []

    /// How many objects the dump writes for it.
    var objectCount: Int { sequences.count + tables.count + views.count + routines.count + triggers.count + events.count }
    /// MariaDB’s sequences, made before the tables, whose defaults may take their values.
    var sequences: [String] = []
}

/// A base table and what its rows need.
struct MySQLDatabaseDumpTable: Sendable {
    var name: String
    /// Every column in order, generated ones included (their INSERTs leave those out).
    var columns: [MySQLDatabaseDumpColumn]
    /// The primary key’s columns, which the rows are read in the order of; empty without one.
    var primaryKey: [String]
    /// The table’s engine when it has no transactions (MyISAM), and so no snapshots; nil when it has them.
    var engineWithoutTransactions: String?
    /// MariaDB keeps every version of its rows (`WITH SYSTEM VERSIONING`), and the dump has only the current ones.
    var isSystemVersioned = false
}

/// A column as a dump reads and writes it.
struct MySQLDatabaseDumpColumn: Hashable, Sendable {
    var name: String
    /// `DATA_TYPE` in lower case: "int", "varbinary", "geometry".
    var dataType: String
    /// A VIRTUAL or STORED generated column, which takes no values.
    var isGenerated: Bool
}

/// A routine, trigger or event with the session settings it was made with, which its CREATE runs under again.
struct MySQLDatabaseDumpRoutine: Hashable, Sendable {
    var name: String
    /// "FUNCTION", "PROCEDURE" or "EVENT".
    var kind: String
    var sqlMode: String
    var collation: String
    /// An event’s time zone, which its schedule’s times are in.
    var timeZone: String?
}

/// A trigger with the table it’s on and its settings.
struct MySQLDatabaseDumpTrigger: Hashable, Sendable {
    var table: String
    var name: String
    var sqlMode: String
    var collation: String
}

/// Reads what a dump writes from `information_schema`, on the dump’s own connection.
enum MySQLDatabaseDumpCatalog {
    /// What a database holds, as the options and the chosen objects (nil: everything) ask for. Throws when the database
    /// isn’t there.
    static func read(_ database: String, objects chosen: [String]?, options: MySQLDatabaseDumpOptions, makesDatabase: Bool, server: MySQLServerInfo?,
                     on connection: any RelationalConnection) async throws -> MySQLDatabaseDumpPlan {
        let name = MySQLTransferSQL.literal(database)
        let exists = try await connection.query("SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = \(name)")
        guard !exists.rows.isEmpty else { throw TransferError("The database \(TransferText.quoted(database)) isn’t there, so it can’t be dumped.") }
        var result = MySQLDatabaseDumpPlan(name: database)
        let definitions = options.data != .dataOnly
        if makesDatabase, definitions {
            let create = try await connection.query("SHOW CREATE DATABASE IF NOT EXISTS " + MySQLTransferSQL.quote(database))
            result.createStatement = create.rows.first.flatMap { $0.count > 1 ? $0[1] : nil }
        }
        let wanted = chosen.map(Set.init)
        let objects = try await connection.query("SELECT TABLE_NAME, TABLE_TYPE, ENGINE FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(name) ORDER BY TABLE_NAME")
        var tableNames: [String] = []
        var viewNames: [String] = []
        var versioned: Set<String> = []
        let isMariaDB = isMariaDBServer(server)
        var engines: [String: String] = [:]
        for row in objects.rows {
            guard let object = row.first ?? nil, wanted?.contains(object) ?? true else { continue }
            let type = value(row, 1)?.uppercased() ?? ""
            if type == "BASE TABLE" { tableNames.append(object) } else if type == "VIEW", options.includesViews, definitions { viewNames.append(object) }
            if isMariaDB, type == "SYSTEM VERSIONED" {
                tableNames.append(object)
                versioned.insert(object)
            } else if isMariaDB, type == "SEQUENCE" {
                result.sequences.append(object)
            }
            engines[object] = value(row, 2)
        }
        let found = Set(objects.rows.compactMap { value($0, 0) })
        if let wanted, let missing = wanted.sorted().first(where: { !found.contains($0) }) {
            throw TransferError("\(database).\(missing) isn’t there, so it can’t be dumped.")
        }
        result.tables = try await tables(tableNames, in: name, isMariaDB: isMariaDB, on: connection)
        for index in result.tables.indices where versioned.contains(result.tables[index].name) { result.tables[index].isSystemVersioned = true }
        // InnoDB has transactions: the engines are asked about only when a table has another.
        if tableNames.contains(where: { engines[$0].map { $0.uppercased() != "INNODB" } ?? false }) {
            let without = Set(try await connection.query("SELECT ENGINE FROM information_schema.ENGINES WHERE TRANSACTIONS = 'NO'").rows.compactMap { value($0, 0)?.uppercased() })
            for index in result.tables.indices {
                guard let engine = engines[result.tables[index].name], without.contains(engine.uppercased()) else { continue }
                result.tables[index].engineWithoutTransactions = engine
            }
        }
        result.views = viewNames
        guard definitions else { return result }
        if chosen == nil, options.includesRoutines {
            let rows = try await connection.query("SELECT ROUTINE_NAME, ROUTINE_TYPE, SQL_MODE, COLLATION_CONNECTION FROM information_schema.ROUTINES "
                                                  + "WHERE ROUTINE_SCHEMA = \(name) ORDER BY ROUTINE_TYPE, ROUTINE_NAME").rows
            result.routines = rows.compactMap { row in
                guard let routine = value(row, 0) else { return nil }
                return MySQLDatabaseDumpRoutine(name: routine, kind: value(row, 1)?.uppercased() ?? "PROCEDURE", sqlMode: value(row, 2) ?? "", collation: value(row, 3) ?? "")
            }
        }
        if options.includesTriggers, !tableNames.isEmpty {
            let rows = try await connection.query("SELECT TRIGGER_NAME, EVENT_OBJECT_TABLE, SQL_MODE, COLLATION_CONNECTION FROM information_schema.TRIGGERS "
                                                  + "WHERE TRIGGER_SCHEMA = \(name) ORDER BY EVENT_OBJECT_TABLE, ACTION_TIMING, EVENT_MANIPULATION, ACTION_ORDER").rows
            let tables = Set(tableNames)
            result.triggers = rows.compactMap { row in
                guard let trigger = value(row, 0), let table = value(row, 1), tables.contains(table) else { return nil }
                return MySQLDatabaseDumpTrigger(table: table, name: trigger, sqlMode: value(row, 2) ?? "", collation: value(row, 3) ?? "")
            }
        }
        if chosen == nil, options.includesEvents {
            let rows = try await connection.query("SELECT EVENT_NAME, SQL_MODE, COLLATION_CONNECTION, TIME_ZONE FROM information_schema.EVENTS "
                                                  + "WHERE EVENT_SCHEMA = \(name) ORDER BY EVENT_NAME").rows
            result.events = rows.compactMap { row in
                guard let event = value(row, 0) else { return nil }
                return MySQLDatabaseDumpRoutine(name: event, kind: "EVENT", sqlMode: value(row, 1) ?? "", collation: value(row, 2) ?? "", timeZone: value(row, 3))
            }
        }
        return result
    }

    /// The tables with their columns and primary keys, two queries for the whole database.
    private static func tables(_ names: [String], in database: String, isMariaDB: Bool = false, on connection: any RelationalConnection) async throws
        -> [MySQLDatabaseDumpTable] {
        guard !names.isEmpty else { return [] }
        let wanted = Set(names)
        var columns: [String: [MySQLDatabaseDumpColumn]] = [:]
        // MariaDB’s columns for when a row version starts and ends take no values either.
        let extra = isMariaDB ? "IF(GENERATION_EXPRESSION IN ('ROW START', 'ROW END'), 'STORED GENERATED', EXTRA)" : "EXTRA"
        let columnRows = try await connection.query("SELECT TABLE_NAME, COLUMN_NAME, DATA_TYPE, \(extra) FROM information_schema.COLUMNS "
                                                    + "WHERE TABLE_SCHEMA = \(database) ORDER BY TABLE_NAME, ORDINAL_POSITION").rows
        for row in columnRows {
            guard let table = value(row, 0), wanted.contains(table), let column = value(row, 1) else { continue }
            let extra = value(row, 3)?.uppercased() ?? ""
            let generated = extra.contains("VIRTUAL GENERATED") || extra.contains("STORED GENERATED")
            columns[table, default: []].append(MySQLDatabaseDumpColumn(name: column, dataType: value(row, 2)?.lowercased() ?? "", isGenerated: generated))
        }
        var keys: [String: [String]] = [:]
        let keyRows = try await connection.query("SELECT TABLE_NAME, COLUMN_NAME FROM information_schema.STATISTICS "
                                                 + "WHERE TABLE_SCHEMA = \(database) AND INDEX_NAME = 'PRIMARY' ORDER BY TABLE_NAME, SEQ_IN_INDEX").rows
        for row in keyRows {
            guard let table = value(row, 0), wanted.contains(table), let column = value(row, 1) else { continue }
            keys[table, default: []].append(column)
        }
        return names.map { MySQLDatabaseDumpTable(name: $0, columns: columns[$0] ?? [], primaryKey: keys[$0] ?? []) }
    }

    /// Every database’s views in an order they can be made in: each after the views it reads (`VIEW_TABLE_USAGE`, from
    /// 8.0.13), whichever databases they’re in, else database by database and by name.
    static func viewOrder(_ plans: [MySQLDatabaseDumpPlan], server: MySQLServerInfo?, on connection: any RelationalConnection) async throws -> [RelationalObjectRef] {
        let views = plans.flatMap { plan in plan.views.map { RelationalObjectRef(database: plan.name, schema: "", name: $0) } }
        guard views.count > 1, isMariaDBServer(server) || server?.isAtLeast(8, 0, 13) ?? true else { return views }
        var uses: [RelationalObjectRef: Set<RelationalObjectRef>] = [:]
        let known = Set(views)
        let databases = Set(views.map(\.database)).sorted().map(MySQLTransferSQL.literal).joined(separator: ", ")
        do {
            if isMariaDBServer(server) {
                // MariaDB doesn’t track what views use: their definitions say.
                for row in try await connection.query(MariaDBCatalogSQL.views(inAny: Set(views.map(\.database)).sorted())).rows {
                    guard let viewDatabase = value(row, 0), let view = value(row, 1), let definition = value(row, 2) else { continue }
                    let one = RelationalObjectRef(database: viewDatabase, schema: "", name: view)
                    for used in MariaDBCatalogSQL.qualifiedNames(in: definition) {
                        let other = RelationalObjectRef(database: used.database, schema: "", name: used.name)
                        if known.contains(one), known.contains(other), one != other { uses[one, default: []].insert(other) }
                    }
                }
                return dependencyOrder(views, uses: uses)
            }
            let rows = try await connection.query("SELECT VIEW_SCHEMA, VIEW_NAME, TABLE_SCHEMA, TABLE_NAME FROM information_schema.VIEW_TABLE_USAGE "
                                                  + "WHERE VIEW_SCHEMA IN (\(databases)) AND TABLE_SCHEMA IN (\(databases))").rows
            for row in rows {
                guard let viewDatabase = value(row, 0), let view = value(row, 1), let usedDatabase = value(row, 2), let used = value(row, 3) else { continue }
                let one = RelationalObjectRef(database: viewDatabase, schema: "", name: view)
                let other = RelationalObjectRef(database: usedDatabase, schema: "", name: used)
                guard known.contains(one), known.contains(other), one != other else { continue }
                uses[one, default: []].insert(other)
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return views
        }
        return dependencyOrder(views, uses: uses)
    }

    /// Names in their order, each moved after the names it uses (a cycle keeps the order it has).
    static func dependencyOrder<Name: Hashable>(_ names: [Name], uses: [Name: Set<Name>]) -> [Name] {
        var ordered: [Name] = []
        var placed = Set<Name>()
        var visiting = Set<Name>()
        func place(_ name: Name) {
            guard !placed.contains(name), visiting.insert(name).inserted else { return }
            for used in names where uses[name]?.contains(used) == true { place(used) }
            placed.insert(name)
            ordered.append(name)
        }
        for name in names { place(name) }
        return ordered
    }

    private static func value(_ row: RelationalRow, _ index: Int) -> String? {
        index < row.count ? row[index] : nil
    }
}
