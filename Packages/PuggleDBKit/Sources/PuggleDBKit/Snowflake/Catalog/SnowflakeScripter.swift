import Foundation

/// Script As, Generate Scripts and dependencies for Snowflake, from GET_DDL's statements (and statements built from
/// SHOW where it writes none) and, for rows, the tables' SELECTs written as INSERTs.
///
/// A CREATE never replaces what's there: GET_DDL's `create or replace` becomes `create` (`… IF NOT EXISTS` when the
/// options check existence). Generate Scripts writes, in dependency order: databases, schemas, sequences, file formats,
/// stages, tables (a foreign key's table first), their rows, functions, views, materialized views and dynamic tables
/// (each after what it reads), procedures, streams, pipes, tasks (after their predecessors) and alerts; then anything
/// else. Names are whole (`DB.SCHEMA.NAME`), so the script makes each object where it was.
struct SnowflakeScripter {
    let session: any RelationalSession

    static func kinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] {
        switch target {
        case .object(let ref, let kind) where ref.schema == "INFORMATION_SCHEMA":
            kind.hasRows ? [.select] : []
        case .object(_, .table):
            [.create, .drop, .dropAndCreate, .select, .insert, .update, .delete]
        case .object(_, .view), .object(_, .materializedView), .object(_, .externalTable):
            [.create, .drop, .dropAndCreate, .select]
        case .object(_, .sequence):
            [.create, .drop, .dropAndCreate]
        case .routine(let routine):
            routine.kind == .procedure ? [.create, .drop, .dropAndCreate, .execute] : [.create, .drop, .dropAndCreate, .select]
        case .schema(_, let name):
            name == "INFORMATION_SCHEMA" ? [] : [.create, .drop, .dropAndCreate]
        case .index:
            [.create, .drop, .dropAndCreate]
        case .other(let kind, _, _, _, _):
            scriptedKinds.contains(kind.lowercased()) ? [.create, .drop, .dropAndCreate] : []
        default:
            []
        }
    }

    /// The `.other` kinds Script As writes.
    static let scriptedKinds: Set<String> = [
        "database", "stage", "file format", "stream", "task", "pipe", "alert", "warehouse", "role", "user", "tag", "dynamic table", "event table",
        "iceberg table", "hybrid table",
    ]

    // MARK: Script As

    func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions) async throws -> String {
        guard Self.kinds(for: target).contains(kind) else {
            throw SnowflakeCatalogError(message: "A \(kind.displayName) script doesn’t apply to “\(target.name)” in Snowflake.")
        }
        let parts = try await session.withConnection(to: "") { connection -> [String] in
            var parts: [String] = []
            if options.includeUse, let database = Self.database(of: target) { parts.append("USE DATABASE " + SnowflakeNames.quoted(database) + ";") }
            switch kind {
            case .create:
                parts.append(try await Self.create(target, ifNotExists: options.checkExistence, on: connection))
            case .drop:
                parts.append(try await Self.drop(target, ifExists: options.checkExistence, on: connection))
            case .dropAndCreate:
                parts.append(try await Self.drop(target, ifExists: true, on: connection))
                parts.append(try await Self.create(target, ifNotExists: false, on: connection))
            case .execute:
                guard case .routine(let routine) = target else { throw SnowflakeCatalogError.unsupported(target) }
                parts.append(Self.call(routine))
            case .select, .insert, .update, .delete:
                if case .routine(let routine) = target {
                    parts.append(Self.call(routine))
                    break
                }
                guard case .object(let object, _) = target else { throw SnowflakeCatalogError.unsupported(target) }
                let rows = try await SnowflakeShowCommands.rows("DESCRIBE TABLE " + SnowflakeNames.qualified(object), on: connection)
                parts.append(Self.dml(kind, object: object, columns: SnowflakeCatalogRows.describedColumns(rows)))
            default:
                throw SnowflakeCatalogError.unsupported(target)
            }
            return parts
        }
        return parts.map { $0.trimmingCharacters(in: .newlines) }.joined(separator: "\n\n") + "\n"
    }

    /// The database a target is in; nil for the account's own objects.
    static func database(of target: RelationalDefinitionTarget) -> String? {
        if case .other(let kind, _, _, _, _) = target, ["warehouse", "role", "user"].contains(kind.lowercased()) { return nil }
        return target.database.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The target's definition as a CREATE that never replaces what's there.
    static func create(_ target: RelationalDefinitionTarget, ifNotExists: Bool, on connection: any RelationalConnection) async throws -> String {
        SnowflakeDefinitions.creating(try await SnowflakeDefinitions.definition(of: target, on: connection), ifNotExists: ifNotExists)
    }

    /// DROP in the target's own words; a table's (dynamic, Iceberg) read from the account.
    static func drop(_ target: RelationalDefinitionTarget, ifExists: Bool, on connection: any RelationalConnection) async throws -> String {
        var kind: SnowflakeTableKind?
        if case .object(let ref, .table) = target {
            let found = try await SnowflakeCatalogReader.lookUp(ref, on: connection)
            kind = SnowflakeCatalogRows.tableKind(found.table, object: found.object)
        }
        return dropStatement(target, ifExists: ifExists, tableKind: kind)
    }

    static func dropStatement(_ target: RelationalDefinitionTarget, ifExists: Bool, tableKind: SnowflakeTableKind? = nil) -> String {
        let exists = ifExists ? "IF EXISTS " : ""
        switch target {
        case .object(let ref, let kind):
            var words = SnowflakeDDL.objectWords(kind)
            if kind == .table, tableKind == .dynamic { words = "DYNAMIC TABLE" }
            if kind == .table, tableKind == .iceberg { words = "ICEBERG TABLE" }
            return "DROP " + words + " " + exists + SnowflakeNames.qualified(ref) + ";"
        case .routine(let routine):
            return "DROP " + (routine.kind == .procedure ? "PROCEDURE " : "FUNCTION ") + exists + SnowflakeDDL.routineName(routine) + ";"
        case .schema(let database, let name):
            return "DROP SCHEMA " + exists + SnowflakeNames.qualified([database, name]) + ";"
        case .index(let table, let name):
            return "DROP INDEX " + exists + SnowflakeNames.qualified(table) + "." + SnowflakeNames.quoted(name) + ";"
        case .trigger:
            return ""
        case .other(let kind, let database, let schema, let name, _):
            let words = SnowflakeDDL.otherWords(kind)
            let accountLevel = ["database", "warehouse", "role", "user"].contains(kind.lowercased())
            let whole = accountLevel ? SnowflakeNames.quoted(name) : SnowflakeDDL.otherName(database: database, schema: schema, name: name)
            return "DROP " + words + " " + exists + whole + ";"
        }
    }

    /// SELECT of the columns, or INSERT, UPDATE and DELETE templates with a `<name, type,>` parameter for each value
    /// (Specify Values fills them in) and a `<Search Conditions,,>` WHERE. An INSERT leaves out identity and virtual
    /// columns.
    static func dml(_ kind: RelationalScriptKind, object: RelationalObjectRef, columns: [RelationalColumnInfo]) -> String {
        let table = SnowflakeNames.qualified(object)
        if kind == .select {
            let list = columns.isEmpty ? " *" : "\n  " + columns.map { SnowflakeNames.quoted($0.name) }.joined(separator: ",\n  ")
            return "SELECT\(list)\nFROM \(table);"
        }
        let writable = columns.filter { $0.computedExpression == nil && $0.identity == .none }
        let names = writable.map { SnowflakeNames.quoted($0.name) }
        let values = templateParameters(writable.map { ($0.name, $0.type.name) })
        let search = "<Search Conditions,,>"
        switch kind {
        case .insert:
            guard !writable.isEmpty else {
                return "INSERT INTO \(table) (" + (columns.first.map { SnowflakeNames.quoted($0.name) } ?? "") + ")\nVALUES (DEFAULT);"
            }
            return "INSERT INTO \(table) (\n  " + names.joined(separator: ",\n  ") + "\n)\nVALUES (\n  " + values.joined(separator: ",\n  ") + "\n);"
        case .update:
            return "UPDATE \(table)\nSET\n  " + zip(names, values).map { $0 + " = " + $1 }.joined(separator: ",\n  ") + "\nWHERE \(search);"
        default:
            return "DELETE FROM \(table)\nWHERE \(search);"
        }
    }

    /// A procedure's CALL, a function's SELECT, or a table function's `SELECT * FROM TABLE(…)`, with a `<argument, type,>`
    /// parameter for each argument.
    static func call(_ routine: RelationalRoutine) -> String {
        let types = SnowflakeDDL.argumentTypes(routine.arguments).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let values = templateParameters(types.map { ("argument", $0) })
        let name = SnowflakeNames.qualified([routine.database, routine.schema, routine.name]) + "(" + values.joined(separator: ", ") + ")"
        switch routine.kind {
        case .procedure: return "CALL " + name + ";"
        case .tableFunction: return "SELECT *\nFROM TABLE(" + name + ");"
        default: return "SELECT " + name + ";"
        }
    }

    /// The same `<name, type,>` parameters every kind's templates use; a type whose own arguments hold a comma
    /// (`NUMBER(10,2)`, `VECTOR(FLOAT, 3)`) goes as its name alone, since a comma ends the field.
    static func templateParameters(_ values: [(name: String, type: String)]) -> [String] {
        SQLiteScripter.templateParameters(values.map { value in (value.name, value.type.contains(",") ? String(value.type.prefix { $0 != "(" }) : value.type) })
    }

    // MARK: Generate Scripts

    /// Where an object's statement goes in a script: the order objects are made in.
    private enum Stage: Int, CaseIterable {
        case databases, schemas, sequences, fileFormats, stages, tables, functions, views, procedures, streams, pipes, tasks, alerts, others
    }

    /// One object to write: its target, where it goes, its statement, and the names its statement mentions.
    private struct Item: Sendable {
        var target: RelationalDefinitionTarget
        var stage: Stage
        var tableKind: SnowflakeTableKind?
        var statement: String = ""
    }

    func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, progress: @escaping @Sendable (TransferProgress) -> Void,
                       write: @escaping @Sendable (String) async throws -> Void) async throws {
        try await session.withConnection(to: "") { connection in
            try await Self.scriptObjects(targets, options: options, on: connection, progress: progress, write: write)
        }
    }

    private static func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, on connection: any RelationalConnection,
                                      progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws {
        // Each schema's tables and views once, for their kinds.
        var listings: [String: [RelationalObjectRef: SnowflakeTableKind?]] = [:]
        /// Whether a table or view is there, and a table's kind (nil for a view).
        func listed(_ ref: RelationalObjectRef) async throws -> (isThere: Bool, tableKind: SnowflakeTableKind?) {
            let key = ref.database + "\u{0}" + ref.schema
            if listings[key] == nil {
                let objects = try await SnowflakeCatalogReader.objects(in: ref.schema, database: ref.database, on: connection)
                listings[key] = Dictionary(objects.map { ($0.object.ref, $0.kind) }, uniquingKeysWith: { first, _ in first })
            }
            guard let listing = listings[key], let entry = listing.index(forKey: ref) else { return (false, nil) }
            return (true, listing[entry].value)
        }
        var items: [Item] = []
        var seen: Set<RelationalDefinitionTarget> = []
        for target in targets where seen.insert(target).inserted {
            switch target {
            case .object(let ref, let objectKind):
                if objectKind == .sequence {
                    items.append(Item(target: target, stage: .sequences))
                    continue
                }
                let found = try await listed(ref)
                guard found.isThere else { continue }
                if let tableKind = found.tableKind {
                    items.append(Item(target: target, stage: tableKind == .dynamic ? .views : .tables, tableKind: tableKind))
                } else {
                    items.append(Item(target: target, stage: .views))
                }
            case .routine(let routine):
                items.append(Item(target: target, stage: routine.kind == .procedure ? .procedures : .functions))
            case .schema:
                items.append(Item(target: target, stage: .schemas))
            case .index, .trigger:
                continue
            case .other(let kind, _, _, _, _):
                switch kind.lowercased() {
                case "database": items.append(Item(target: target, stage: .databases))
                case "file format": items.append(Item(target: target, stage: .fileFormats))
                case "stage": items.append(Item(target: target, stage: .stages))
                case "stream": items.append(Item(target: target, stage: .streams))
                case "pipe": items.append(Item(target: target, stage: .pipes))
                case "task": items.append(Item(target: target, stage: .tasks))
                case "alert": items.append(Item(target: target, stage: .alerts))
                case "dynamic table": items.append(Item(target: target, stage: .views, tableKind: .dynamic))
                default: if scriptedKinds.contains(kind.lowercased()) { items.append(Item(target: target, stage: .others)) }
                }
            }
        }
        let writesSchema = options.data != .dataOnly
        func holdsRows(_ item: Item) -> Bool { options.data != .none && item.stage == .tables && (item.tableKind?.holdsOwnRows ?? false) }
        let total = (writesSchema ? items.count : 0) + items.filter(holdsRows).count
        var done = 0
        func step(_ item: String) {
            progress(TransferProgress(documents: done, expectedDocuments: total, item: item))
            done += 1
        }
        let databases = Set(items.compactMap { Self.database(of: $0.target) })
        if options.includeUse, databases.count == 1, let database = databases.first {
            try await write("USE DATABASE " + SnowflakeNames.quoted(database) + ";\n\n")
        }
        if writesSchema {
            for index in items.indices {
                try Task.checkCancellation()
                step(items[index].target.name)
                items[index].statement = try await create(items[index].target, ifNotExists: options.checkExistence, on: connection)
            }
        } else {
            // The tables' definitions, only to put a foreign key's table first.
            for index in items.indices where holdsRows(items[index]) {
                try Task.checkCancellation()
                items[index].statement = (try? await SnowflakeDefinitions.definition(of: items[index].target, on: connection)) ?? ""
            }
        }
        var ordered: [Item] = []
        for stage in Stage.allCases {
            ordered += usedFirst(items.filter { $0.stage == stage && (writesSchema || holdsRows($0)) })
        }
        // The rows go after the last table, a foreign key's table's first.
        let rowTables = ordered.filter(holdsRows)
        let lastTable = ordered.lastIndex { $0.stage == .tables }
        for (index, item) in ordered.enumerated() {
            if writesSchema, !item.statement.isEmpty { try await write(item.statement + "\n") }
            guard index == lastTable else { continue }
            for table in rowTables {
                guard case .object(let ref, _) = table.target else { continue }
                try Task.checkCancellation()
                step(ref.name)
                try await writeRows(of: ref, rowsPerInsert: max(1, options.rowsPerInsert), on: connection, write: write)
            }
        }
        progress(TransferProgress(documents: done, expectedDocuments: total))
    }

    /// A table's rows as INSERTs of `rowsPerInsert` rows each (`SnowflakeInsertStatements`): every column but virtual
    /// ones.
    private static func writeRows(of table: RelationalObjectRef, rowsPerInsert: Int, on connection: any RelationalConnection,
                                  write: @escaping @Sendable (String) async throws -> Void) async throws {
        let described = try await SnowflakeShowCommands.rows("DESCRIBE TABLE " + SnowflakeNames.qualified(table), on: connection)
        let columns = SnowflakeCatalogRows.describedColumns(described).filter { $0.computedExpression == nil }
        guard !columns.isEmpty else { return }
        let resultColumns = columns.map { RelationalColumn(name: $0.name, type: $0.type) }
        let select = "SELECT " + columns.map { SnowflakeNames.quoted($0.name) }.joined(separator: ", ") + " FROM " + SnowflakeNames.qualified(table)
        _ = try await connection.stream(select, parameters: [], batchSize: rowsPerInsert, columns: { _ in }, rows: { rows in
            guard !rows.isEmpty else { return }
            let statements = SnowflakeInsertStatements.statements(into: table, columns: resultColumns, rows: rows, rowsPerStatement: rowsPerInsert)
            try await write(statements.map { $0 + "\n" }.joined())
        })
        try await write("\n")
    }

    /// Items with what each mentions (among the items) before it; a cycle keeps its items in the order they came.
    private static func usedFirst(_ items: [Item]) -> [Item] {
        guard items.count > 1 else { return items }
        let refs = items.map { ref(of: $0.target) }
        let needs: [[Int]] = items.indices.map { index in
            guard let own = refs[index] else { return [] }
            let mentioned = Set(SnowflakeReferences.objects(in: items[index].statement, database: own.database, schema: own.schema))
            return refs.indices.filter { other in other != index && refs[other].map { mentioned.contains($0) } == true }
        }
        var placed: [Int] = []
        var isPlaced = Array(repeating: false, count: items.count)
        while placed.count < items.count {
            let ready = items.indices.first { index in !isPlaced[index] && needs[index].allSatisfy { isPlaced[$0] } }
                ?? items.indices.first { !isPlaced[$0] } ?? 0
            isPlaced[ready] = true
            placed.append(ready)
        }
        return placed.map { items[$0] }
    }

    /// The whole name a target's statement makes, as references to it are resolved.
    private static func ref(of target: RelationalDefinitionTarget) -> RelationalObjectRef? {
        switch target {
        case .object(let ref, _): ref
        case .routine(let routine): RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name)
        case .other(_, let database?, let schema?, let name, _): RelationalObjectRef(database: database, schema: schema, name: name)
        default: nil
        }
    }

    // MARK: Dependencies

    /// What an object uses: a view's or dynamic table's tables and views, a table's foreign keys' tables and its
    /// columns' sequences, a stream's table, a pipe's table and stage, a task's predecessors. What uses it, in its
    /// database: views and dynamic tables that name it, tables whose foreign keys point at it, streams on it, pipes that
    /// load it, tasks that follow it.
    func dependencies(of target: RelationalDefinitionTarget) async throws -> RelationalDependencies {
        try await session.withConnection(to: "") { connection in
            try await SnowflakeDependencies(connection: connection).dependencies(of: target)
        }
    }
}

extension SnowflakeTableKind {
    /// Its rows are its own to copy: not a dynamic table's (its query fills it), an external table's (files in a stage)
    /// or an event table's (what code logged).
    var holdsOwnRows: Bool { self != .dynamic && self != .external && self != .event }
}
