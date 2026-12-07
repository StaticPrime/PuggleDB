import Foundation

/// What an object uses and what uses it, from SHOW: the names in views', dynamic tables', pipes' and tasks' SQL, foreign
/// keys, streams' tables and tasks' predecessors. Names are matched as Snowflake resolves them (a bare one in the
/// object's own schema), and only to objects that are there. What uses an object is looked for in its database only.
struct SnowflakeDependencies {
    let connection: any RelationalConnection

    static let note = "What uses it is looked for in its own database only, and names in functions’ and procedures’ code aren’t read."

    func dependencies(of target: RelationalDefinitionTarget) async throws -> RelationalDependencies {
        switch target {
        case .object(let ref, let kind):
            let uses = try await uses(ofObject: ref, kind: kind)
            return RelationalDependencies(uses: uses, usedBy: try await usedBy(ref, isTable: kind == .table || kind == .externalTable), note: Self.note)
        case .other(let kind, let database?, let schema?, let name, nil):
            let ref = RelationalObjectRef(database: database, schema: schema, name: name)
            let uses = try await uses(ofOther: kind.lowercased(), ref)
            let usedBy: [RelationalDefinitionTarget] = switch kind.lowercased() {
            case "stage", "task", "dynamic table": try await usedBy(ref, isTable: kind.lowercased() == "dynamic table")
            default: []
            }
            return RelationalDependencies(uses: uses, usedBy: usedBy, note: Self.note)
        default:
            return RelationalDependencies(note: Self.note)
        }
    }

    // MARK: Uses

    private func uses(ofObject ref: RelationalObjectRef, kind: RelationalObjectKind) async throws -> [RelationalDefinitionTarget] {
        let pattern = " " + SnowflakeShowCommands.like(ref.name) + " IN " + SnowflakeShowCommands.schemaScope(ref.database, ref.schema)
        func row(_ command: String) async throws -> SnowflakeShowRow? {
            try await SnowflakeShowCommands.optionalRows(command + pattern, on: connection).first { SnowflakeNames.same($0.name, ref.name) }
        }
        switch kind {
        case .view, .materializedView:
            return try await named(in: try await row("SHOW VIEWS")?.text("text"), from: ref)
        case .table, .externalTable:
            var uses: [RelationalDefinitionTarget] = []
            if let dynamic = try await row("SHOW DYNAMIC TABLES") { uses += try await named(in: dynamic.text("text"), from: ref) }
            let imported = try await SnowflakeShowCommands.optionalRows("SHOW IMPORTED KEYS IN TABLE " + SnowflakeNames.qualified(ref), on: connection)
            for key in SnowflakeCatalogRows.foreignKeys(imported, enforced: false) {
                if let parent = key.foreignKey?.table, !uses.contains(.object(parent, .table)) { uses.append(.object(parent, .table)) }
            }
            let described = try await SnowflakeShowCommands.optionalRows("DESCRIBE TABLE " + SnowflakeNames.qualified(ref), on: connection)
            for column in SnowflakeCatalogRows.describedColumns(described) {
                guard let sequence = Self.sequence(inDefault: column.defaultExpression, from: ref), !uses.contains(.object(sequence, .sequence)) else { continue }
                uses.append(.object(sequence, .sequence))
            }
            return uses
        default:
            return []
        }
    }

    private func uses(ofOther kind: String, _ ref: RelationalObjectRef) async throws -> [RelationalDefinitionTarget] {
        let pattern = " " + SnowflakeShowCommands.like(ref.name) + " IN " + SnowflakeShowCommands.schemaScope(ref.database, ref.schema)
        func row(_ command: String) async throws -> SnowflakeShowRow? {
            try await SnowflakeShowCommands.optionalRows(command + pattern, on: connection).first { SnowflakeNames.same($0.name, ref.name) }
        }
        switch kind {
        case "stream":
            guard let stream = try await row("SHOW STREAMS"), let table = stream.text("table_name") else { return [] }
            let source = SnowflakeReferences.resolve(SnowflakeReferences.dottedParts(table), database: ref.database, schema: ref.schema)
            let isView = (stream["source_type"] ?? "").uppercased().contains("VIEW")
            return source.map { [.object($0, isView ? .view : .table)] } ?? []
        case "pipe":
            return try await named(in: try await row("SHOW PIPES")?.text("definition"), from: ref, stages: true)
        case "task":
            guard let task = try await row("SHOW TASKS") else { return [] }
            var uses = Self.predecessors(task, from: ref).map { RelationalDefinitionTarget.other(kind: "task", database: $0.database, schema: $0.schema, name: $0.name, parent: nil) }
            uses += try await named(in: task.text("definition"), from: ref)
            return uses
        case "dynamic table":
            return try await named(in: try await row("SHOW DYNAMIC TABLES")?.text("text"), from: ref)
        default:
            return []
        }
    }

    /// The tables and views (and with `stages`, the stages) SQL written in `ref`'s schema names, that are there.
    private func named(in sql: String?, from ref: RelationalObjectRef, stages: Bool = false) async throws -> [RelationalDefinitionTarget] {
        guard let sql else { return [] }
        let candidates = SnowflakeReferences.objects(in: sql, database: ref.database, schema: ref.schema).filter { $0 != ref }
        var listings: [String: [RelationalObjectRef: RelationalObjectKind]] = [:]
        var stageNames: [String: Set<String>] = [:]
        var found: [RelationalDefinitionTarget] = []
        for candidate in candidates {
            let key = candidate.database + "\u{0}" + candidate.schema
            if listings[key] == nil {
                // A name that isn't a schema's (a column's, a keyword) lists nothing.
                let objects = (try? await SnowflakeCatalogReader.objects(in: candidate.schema, database: candidate.database, on: connection)) ?? []
                listings[key] = Dictionary(objects.map { ($0.object.ref, $0.object.kind) }, uniquingKeysWith: { first, _ in first })
            }
            if let kind = listings[key]?[candidate] {
                found.append(.object(candidate, kind))
                continue
            }
            guard stages else { continue }
            if stageNames[key] == nil {
                let rows = try await SnowflakeShowCommands.optionalRows("SHOW STAGES IN " + SnowflakeShowCommands.schemaScope(candidate.database, candidate.schema),
                                                                        on: connection)
                stageNames[key] = Set(rows.map(\.name))
            }
            if stageNames[key]?.contains(candidate.name) == true {
                found.append(.other(kind: "stage", database: candidate.database, schema: candidate.schema, name: candidate.name, parent: nil))
            }
        }
        return found
    }

    /// The sequence a default takes its values from (`DB.S.SEQ.NEXTVAL`).
    static func sequence(inDefault text: String?, from table: RelationalObjectRef) -> RelationalObjectRef? {
        guard let text else { return nil }
        for parts in SnowflakeReferences.names(in: text) where parts.count >= 2 && parts.last == "NEXTVAL" {
            return SnowflakeReferences.resolve(Array(parts.dropLast()), database: table.database, schema: table.schema)
        }
        return nil
    }

    /// A task's predecessors, from SHOW TASKS' `predecessors` (a JSON array of whole names).
    static func predecessors(_ task: SnowflakeShowRow, from ref: RelationalObjectRef) -> [RelationalObjectRef] {
        guard let text = task.text("predecessors"), let data = text.data(using: .utf8), let names = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return names.compactMap { SnowflakeReferences.resolve(SnowflakeReferences.dottedParts($0), database: ref.database, schema: ref.schema) }
    }

    // MARK: Used by

    /// Views and dynamic tables naming the object, tables whose foreign keys point at it, streams on it, pipes naming
    /// it, tasks following it or naming it: in its database.
    private func usedBy(_ ref: RelationalObjectRef, isTable: Bool) async throws -> [RelationalDefinitionTarget] {
        let scope = " IN " + SnowflakeShowCommands.databaseScope(ref.database)
        var found: [RelationalDefinitionTarget] = []
        func add(_ target: RelationalDefinitionTarget) {
            if !found.contains(target) { found.append(target) }
        }
        func names(_ row: SnowflakeShowRow, _ column: String) -> Bool {
            guard let sql = row.text(column) else { return false }
            let place = RelationalObjectRef(database: row["database_name"] ?? ref.database, schema: row["schema_name"] ?? ref.schema, name: row.name)
            return place != ref && SnowflakeReferences.objects(in: sql, database: place.database, schema: place.schema).contains(ref)
        }
        func place(_ row: SnowflakeShowRow) -> RelationalObjectRef {
            RelationalObjectRef(database: row["database_name"] ?? ref.database, schema: row["schema_name"] ?? ref.schema, name: row.name)
        }
        for view in try await SnowflakeShowCommands.optionalRows("SHOW VIEWS" + scope, on: connection) where names(view, "text") {
            add(.object(place(view), view.flag("is_materialized") ? .materializedView : .view))
        }
        for dynamic in try await SnowflakeShowCommands.optionalRows("SHOW DYNAMIC TABLES" + scope, on: connection) where names(dynamic, "text") {
            add(.object(place(dynamic), .table))
        }
        if isTable {
            let exported = try await SnowflakeShowCommands.optionalRows("SHOW EXPORTED KEYS IN TABLE " + SnowflakeNames.qualified(ref), on: connection)
            for reference in SnowflakeCatalogRows.references(exported) where reference.table != ref { add(.object(reference.table, .table)) }
            for stream in try await SnowflakeShowCommands.optionalRows("SHOW STREAMS" + scope, on: connection) {
                guard let table = stream.text("table_name"),
                      SnowflakeReferences.resolve(SnowflakeReferences.dottedParts(table), database: ref.database, schema: ref.schema) == ref else { continue }
                let at = place(stream)
                add(.other(kind: "stream", database: at.database, schema: at.schema, name: at.name, parent: nil))
            }
        }
        for pipe in try await SnowflakeShowCommands.optionalRows("SHOW PIPES" + scope, on: connection) where names(pipe, "definition") {
            let at = place(pipe)
            add(.other(kind: "pipe", database: at.database, schema: at.schema, name: at.name, parent: nil))
        }
        for task in try await SnowflakeShowCommands.optionalRows("SHOW TASKS" + scope, on: connection) {
            let at = place(task)
            guard names(task, "definition") || Self.predecessors(task, from: at).contains(ref) else { continue }
            add(.other(kind: "task", database: at.database, schema: at.schema, name: at.name, parent: nil))
        }
        return found
    }
}
