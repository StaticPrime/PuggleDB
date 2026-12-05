import Foundation

/// Script As, Generate Scripts and dependencies for SQLite, from the CREATE statements SQLite keeps (written back as
/// they were, comments and layout included) and the rows read with `quote()`, which writes each value as the literal of
/// its own storage class.
///
/// Generate Scripts writes, in dependency order: tables (a foreign key's table before the tables that refer to it),
/// views (a view before the views that use it), the rows, indexes, triggers (after the rows, so they don't fire on
/// them), and AUTOINCREMENT's last numbers. Names go without their database, so the script makes the objects in the
/// database it runs in. With rows, it turns foreign keys off and runs in one transaction. A virtual table's shadow
/// tables are its module's and aren't written; its rows are, for full-text and R*Tree tables.
struct SQLiteScripter {
    let session: any RelationalSession

    static func kinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] {
        switch target {
        case .object(let object, .table) where object.name.lowercased().hasPrefix("sqlite_"): [.select]
        case .object(_, .table): [.create, .drop, .dropAndCreate, .select, .insert, .update, .delete]
        case .object(_, .view): [.create, .drop, .dropAndCreate, .select]
        case .index, .trigger: [.create, .drop, .dropAndCreate]
        default: []
        }
    }

    static func database(of target: RelationalDefinitionTarget) -> String? {
        switch target {
        case .object(let object, _): object.database
        case .index(let table, _), .trigger(let table, _): table.database
        case .other(_, let database, _, _, let parent): database ?? parent?.database
        case .routine, .schema: nil
        }
    }

    // MARK: Script As

    func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions) async throws -> String {
        guard Self.kinds(for: target).contains(kind), let schema = Self.database(of: target) else {
            throw SQLiteCatalogError(message: "A \(kind.displayName) script doesn’t apply to “\(target.name)” in SQLite.")
        }
        let objects = try await SQLiteSchemaObjects.read(schema, session: session)
        var parts: [String] = []
        switch kind {
        case .create:
            parts = try create(target, objects: objects, options: options)
        case .drop:
            parts = [Self.drop(target, ifExists: options.checkExistence)]
        case .dropAndCreate:
            var creating = options
            creating.checkExistence = false
            parts = [Self.drop(target, ifExists: true)] + (try create(target, objects: objects, options: creating))
        case .select, .insert, .update, .delete:
            guard case .object(let object, _) = target else { throw SQLiteCatalogError.unsupported(target) }
            let columns = try await SQLiteCatalogReader().columns(of: object, session: session).filter { !$0.isHidden }
            parts = [Self.dml(kind, object: object, columns: columns)]
        default:
            throw SQLiteCatalogError.unsupported(target)
        }
        return parts.joined(separator: "\n\n") + "\n"
    }

    /// The CREATE statements for a target, with a table's indexes and triggers and a view's triggers when the options
    /// say so, each in its database.
    private func create(_ target: RelationalDefinitionTarget, objects: SQLiteSchemaObjects, options: RelationalScriptOptions) throws -> [String] {
        let schema = objects.schema
        func statement(_ entry: SQLiteSchemaObjects.Entry) -> String? {
            entry.sql.map { SQLiteDDL.inDatabase($0, schema: schema, ifNotExists: options.checkExistence) + ";" }
        }
        switch target {
        case .object(let object, _):
            guard let entry = objects.entry(object.name), let main = statement(entry) else { throw SQLiteCatalogError.missing(object) }
            var parts = [main]
            if entry.type == "table", options.includeIndexes { parts += objects.indexes(on: entry.name).compactMap(statement) }
            if options.includeTriggers { parts += objects.triggers(on: entry.name).compactMap(statement) }
            return parts
        case .index(let table, let name):
            guard let entry = objects.entry(name, types: ["index"]) else { throw SQLiteCatalogError.missing(RelationalObjectRef(database: schema, schema: "", name: name)) }
            guard let text = statement(entry) else {
                throw SQLiteCatalogError(message: "“\(name)” is made by a PRIMARY KEY or UNIQUE constraint of “\(table.name)”: script the table instead.")
            }
            return [text]
        case .trigger(_, let name):
            guard let entry = objects.entry(name, types: ["trigger"]), let text = statement(entry) else {
                throw SQLiteCatalogError.missing(RelationalObjectRef(database: schema, schema: "", name: name))
            }
            return [text]
        default:
            throw SQLiteCatalogError.unsupported(target)
        }
    }

    static func drop(_ target: RelationalDefinitionTarget, ifExists: Bool) -> String {
        let exists = ifExists ? "IF EXISTS " : ""
        return switch target {
        case .object(let object, let kind): (kind == .view ? "DROP VIEW " : "DROP TABLE ") + exists + SQLiteNames.qualified(object.database, object.name) + ";"
        case .index(let table, let name): "DROP INDEX " + exists + SQLiteNames.qualified(table.database, name) + ";"
        case .trigger(let table, let name): "DROP TRIGGER " + exists + SQLiteNames.qualified(table.database, name) + ";"
        default: ""
        }
    }

    /// SELECT of the columns, or INSERT, UPDATE and DELETE templates with a `<name, type,>` parameter for each value
    /// (Specify Values fills them in) and a `<Search Conditions,,>` WHERE. An INSERT leaves out generated columns and an
    /// AUTOINCREMENT one.
    static func dml(_ kind: RelationalScriptKind, object: RelationalObjectRef, columns: [RelationalColumnInfo]) -> String {
        let table = SQLiteNames.qualified(object.database, object.name)
        if kind == .select {
            let list = columns.isEmpty ? " *" : "\n  " + columns.map { SQLiteNames.quoted($0.name) }.joined(separator: ",\n  ")
            return "SELECT\(list)\nFROM \(table);"
        }
        let writable = columns.filter { $0.computedExpression == nil && $0.identity == .none }
        let names = writable.map { SQLiteNames.quoted($0.name) }
        let values = templateParameters(writable.map { ($0.name, $0.type.name) })
        let search = "<Search Conditions,,>"
        switch kind {
        case .insert:
            guard !writable.isEmpty else { return "INSERT INTO \(table) DEFAULT VALUES;" }
            return "INSERT INTO \(table) (\n  " + names.joined(separator: ",\n  ") + "\n)\nVALUES (\n  " + values.joined(separator: ",\n  ") + "\n);"
        case .update:
            return "UPDATE \(table)\nSET\n  " + zip(names, values).map { $0 + " = " + $1 }.joined(separator: ",\n  ") + "\nWHERE \(search);"
        default:
            return "DELETE FROM \(table)\nWHERE \(search);"
        }
    }

    /// `<name, type,>` for each value, each name once (a number after one that repeats).
    static func templateParameters(_ values: [(name: String, type: String)]) -> [String] {
        var used: Set<String> = []
        return values.map { value in
            var label = String(value.name.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." ? $0 : " " }).trimmingCharacters(in: .whitespaces)
            if !label.contains(where: \.isLetter) { label = ("value " + label).trimmingCharacters(in: .whitespaces) }
            var unique = label
            var number = 2
            while !used.insert(unique.lowercased()).inserted {
                unique = label + " \(number)"
                number += 1
            }
            let type = String(value.type.prefix { $0 != "," && $0 != ">" && $0 != "<" })
            return "<\(unique), \(type),>"
        }
    }

    // MARK: Generate Scripts

    /// What a script writes for a table.
    private struct TableScript {
        var schema: String
        var entry: SQLiteSchemaObjects.Entry
        var definition: SQLiteTableDefinition?
    }

    func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, progress: @escaping @Sendable (TransferProgress) -> Void,
                       write: @escaping @Sendable (String) async throws -> Void) async throws {
        var schemas: [String: SQLiteSchemaObjects] = [:]
        var tables: [TableScript] = []
        var views: [(String, SQLiteSchemaObjects.Entry)] = []
        var indexes: [(String, SQLiteSchemaObjects.Entry)] = []
        var triggers: [(String, SQLiteSchemaObjects.Entry)] = []
        var seen: Set<String> = []
        func add(_ schema: String, _ entry: SQLiteSchemaObjects.Entry) -> Bool {
            seen.insert(SQLiteNames.folded(schema) + "\u{0}" + entry.type + "\u{0}" + SQLiteNames.folded(entry.name)).inserted
        }
        for target in targets {
            guard let schema = Self.database(of: target) else { continue }
            if schemas[schema] == nil { schemas[schema] = try await SQLiteSchemaObjects.read(schema, session: session) }
            guard let objects = schemas[schema] else { continue }
            switch target {
            case .object(let object, _):
                guard let entry = objects.entry(object.name), !entry.isSystem, objects.shadowOwner(of: entry.name) == nil else { continue }
                if entry.type == "view" {
                    if add(schema, entry) { views.append((schema, entry)) }
                } else if add(schema, entry) {
                    tables.append(TableScript(schema: schema, entry: entry, definition: entry.sql.flatMap(SQLiteTableDefinition.init(sql:))))
                    if options.includeIndexes { for index in objects.indexes(on: entry.name) where index.sql != nil && add(schema, index) { indexes.append((schema, index)) } }
                }
                if options.includeTriggers { for trigger in objects.triggers(on: entry.name) where add(schema, trigger) { triggers.append((schema, trigger)) } }
            case .index(_, let name):
                if let entry = objects.entry(name, types: ["index"]), entry.sql != nil, add(schema, entry) { indexes.append((schema, entry)) }
            case .trigger(_, let name):
                if let entry = objects.entry(name, types: ["trigger"]), add(schema, entry) { triggers.append((schema, entry)) }
            default:
                continue
            }
        }
        tables = Self.parentsFirst(tables)
        views = Self.usedFirst(views)
        let writesSchema = options.data != .dataOnly
        let writesRows = options.data != .none
        let total = (writesSchema ? tables.count + views.count + indexes.count + triggers.count : 0) + (writesRows ? tables.count : 0)
        var done = 0
        func step(_ item: String) {
            progress(TransferProgress(documents: done, expectedDocuments: total, item: item))
            done += 1
        }
        func statement(_ sql: String?) -> String? {
            sql.map { SQLiteDDL.inDatabase($0, schema: nil, ifNotExists: options.checkExistence) + ";\n" }
        }

        if writesRows { try await write("PRAGMA foreign_keys = OFF;\nBEGIN TRANSACTION;\n") }
        if writesSchema {
            for table in tables {
                step(table.entry.name)
                if let text = statement(table.entry.sql) { try await write(text) }
            }
            for (_, view) in views {
                step(view.name)
                if let text = statement(view.sql) { try await write(text) }
            }
        }
        var sequences: [(schema: String, table: String)] = []
        if writesRows {
            for table in tables {
                step(table.entry.name)
                try await writeRows(of: table, rowsPerInsert: max(1, options.rowsPerInsert), write: write)
                if let definition = table.definition, SQLiteTablePlanner.hasAutoIncrement(definition) { sequences.append((table.schema, table.entry.name)) }
            }
        }
        if writesSchema {
            for (_, index) in indexes {
                step(index.name)
                if let text = statement(index.sql) { try await write(text) }
            }
            for (_, trigger) in triggers {
                step(trigger.name)
                if let text = statement(trigger.sql) { try await write(text) }
            }
        }
        for sequence in sequences {
            let rows = try await session.query("SELECT seq FROM " + SQLiteNames.qualified(sequence.schema, "sqlite_sequence") + " WHERE name = ?1",
                                               parameters: [RelationalParameter(value: sequence.table)], in: sequence.schema).rows
            guard let seq = rows.first?.first ?? nil else { continue }
            let name = SQLiteNames.literal(sequence.table)
            try await write("DELETE FROM sqlite_sequence WHERE name = \(name);\nINSERT INTO sqlite_sequence (name, seq) VALUES (\(name), \(seq));\n")
        }
        if writesRows { try await write("COMMIT;\n") }
        progress(TransferProgress(documents: done, expectedDocuments: total))
    }

    /// A table's rows as INSERTs of `rowsPerInsert` rows each: every column but generated and hidden ones, and the rowid
    /// when no column holds it. A virtual table's rows go in through it for full-text and R*Tree tables; others say why
    /// they aren't written.
    private func writeRows(of table: TableScript, rowsPerInsert: Int, write: @escaping @Sendable (String) async throws -> Void) async throws {
        let entry = table.entry
        let object = RelationalObjectRef(database: table.schema, schema: "", name: entry.name)
        var rowID: String?
        if entry.isVirtual {
            let module = SQLiteSchemaObjects.virtualTable(entry.sql)?.module.lowercased() ?? ""
            let arguments = (SQLiteSchemaObjects.virtualTable(entry.sql)?.arguments.lowercased() ?? "").filter { !$0.isWhitespace }
            guard module.hasPrefix("fts") || module.hasPrefix("rtree") else {
                try await write("-- The rows of “\(entry.name)” come from its module (\(module)), so they aren’t written.\n")
                return
            }
            if module.hasPrefix("fts") {
                if arguments.contains("content=") {
                    try await write("-- “\(entry.name)” keeps its text in another table or none, so its rows aren’t written: rebuild its index after the rows of that table.\n")
                    return
                }
                rowID = "rowid"
            }
        } else if let definition = table.definition, !definition.withoutRowID, SQLiteRowID.aliasColumn(of: definition) == nil {
            rowID = ["rowid", "_rowid_", "oid"].first { name in !definition.columns.contains { SQLiteNames.same($0.name, name) } }
        }
        let columns = try await SQLiteCatalogReader().columns(of: object, session: session).filter { !$0.isHidden && $0.computedExpression == nil }
        guard !columns.isEmpty else { return }
        let names = (rowID.map { [$0] } ?? []) + columns.map { SQLiteNames.quoted($0.name) }
        let select = "SELECT " + names.map { "quote(\($0))" }.joined(separator: ", ") + " FROM " + SQLiteNames.qualified(table.schema, entry.name)
        let head = "INSERT INTO " + SQLiteNames.quoted(entry.name) + " (" + names.joined(separator: ", ") + ") VALUES\n"
        try await session.withConnection(to: table.schema) { connection in
            _ = try await connection.stream(select, parameters: [], batchSize: rowsPerInsert, columns: { _ in }, rows: { rows in
                guard !rows.isEmpty else { return }
                var text = head
                for (index, row) in rows.enumerated() {
                    text += "  (" + row.map { $0 ?? "NULL" }.joined(separator: ", ") + (index == rows.count - 1 ? ");\n" : "),\n")
                }
                try await write(text)
            })
        }
    }

    /// Tables with a foreign key's table first; a cycle keeps its tables in the order they were made.
    private static func parentsFirst(_ tables: [TableScript]) -> [TableScript] {
        order(tables, name: { $0.entry.name }) { table in
            table.definition.map { SQLiteConstraintNames.foreignKeys(of: $0).compactMap { $0.foreignKey?.table } } ?? []
        }
    }

    /// Views with the views they use first.
    private static func usedFirst(_ views: [(String, SQLiteSchemaObjects.Entry)]) -> [(String, SQLiteSchemaObjects.Entry)] {
        let names = views.map(\.1.name)
        return order(views, name: { $0.1.name }) { view in
            names.filter { name in !SQLiteNames.same(name, view.1.name) && view.1.sql.map { SQLiteConstraintText.mentions($0, name) } == true }
        }
    }

    /// Items with what each needs (by name, among the items) before it.
    private static func order<T>(_ items: [T], name: (T) -> String, needs: (T) -> [String]) -> [T] {
        var remaining = items
        var placed: [T] = []
        var placedNames: Set<String> = []
        let all = Set(items.map { SQLiteNames.folded(name($0)) })
        while !remaining.isEmpty {
            let ready = remaining.firstIndex { item in
                needs(item).map(SQLiteNames.folded).allSatisfy { $0 == SQLiteNames.folded(name(item)) || !all.contains($0) || placedNames.contains($0) }
            } ?? 0
            let item = remaining.remove(at: ready)
            placed.append(item)
            placedNames.insert(SQLiteNames.folded(name(item)))
        }
        return placed
    }

    // MARK: Dependencies

    /// What an object uses and what uses it, from the names in the statements SQLite keeps and the tables' foreign keys.
    func dependencies(of target: RelationalDefinitionTarget) async throws -> RelationalDependencies {
        guard let schema = Self.database(of: target) else { return RelationalDependencies() }
        let objects = try await SQLiteSchemaObjects.read(schema, session: session)
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: schema, schema: "", name: name) }
        func object(_ entry: SQLiteSchemaObjects.Entry) -> RelationalDefinitionTarget { .object(ref(entry.name), entry.type == "view" ? .view : .table) }
        func mentioned(in sql: String?, except name: String) -> [RelationalDefinitionTarget] {
            guard let sql else { return [] }
            return objects.entries.filter { ($0.type == "table" || $0.type == "view") && !SQLiteNames.same($0.name, name) && SQLiteConstraintText.mentions(sql, $0.name) }
                .map(object)
        }
        let note = "Found by the names each statement uses, so a name SQL builds as it runs, or one in another database file, isn’t followed."
        switch target {
        case .object(let wanted, _):
            guard let entry = objects.entry(wanted.name) else { throw SQLiteCatalogError.missing(wanted) }
            var uses: [RelationalDefinitionTarget] = []
            if entry.type == "view" {
                uses = mentioned(in: entry.sql, except: entry.name)
            } else if let definition = entry.sql.flatMap(SQLiteTableDefinition.init(sql:)) {
                for key in SQLiteConstraintNames.foreignKeys(of: definition) {
                    guard let table = key.foreignKey?.table, !SQLiteNames.same(table, entry.name), let parent = objects.entry(table) else { continue }
                    if !uses.contains(object(parent)) { uses.append(object(parent)) }
                }
            }
            var usedBy: [RelationalDefinitionTarget] = []
            for other in objects.entries where !SQLiteNames.same(other.name, entry.name) {
                switch other.type {
                case "index" where SQLiteNames.same(other.table, entry.name) && other.sql != nil:
                    usedBy.append(.index(ref(entry.name), other.name))
                case "trigger" where SQLiteNames.same(other.table, entry.name) || other.sql.map { SQLiteConstraintText.mentions($0, entry.name) } == true:
                    usedBy.append(.trigger(ref(other.table), other.name))
                case "view" where other.sql.map { SQLiteConstraintText.mentions($0, entry.name) } == true:
                    usedBy.append(object(other))
                case "table":
                    let refers = other.sql.flatMap(SQLiteTableDefinition.init(sql:)).map { definition in
                        SQLiteConstraintNames.foreignKeys(of: definition).contains { $0.foreignKey.map { SQLiteNames.same($0.table, entry.name) } == true }
                    } ?? false
                    if refers { usedBy.append(object(other)) }
                default:
                    continue
                }
            }
            return RelationalDependencies(uses: uses, usedBy: usedBy, note: note)
        case .index(let table, _):
            return RelationalDependencies(uses: objects.entry(table.name).map { [object($0)] } ?? [], note: note)
        case .trigger(let table, let name):
            guard let entry = objects.entry(name, types: ["trigger"]) else { throw SQLiteCatalogError.missing(ref(name)) }
            var uses = objects.entry(table.name).map { [object($0)] } ?? []
            for other in mentioned(in: entry.sql, except: entry.name) where !uses.contains(other) { uses.append(other) }
            return RelationalDependencies(uses: uses, note: note)
        default:
            return RelationalDependencies()
        }
    }
}
