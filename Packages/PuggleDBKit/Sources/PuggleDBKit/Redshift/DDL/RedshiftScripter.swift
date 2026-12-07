import Foundation

/// Script As, Generate Scripts and dependencies for Amazon Redshift, from the catalog's CREATE statements (SHOW TABLE,
/// SHOW VIEW, a routine's source, through `RelationalCatalogReader.definition(of:)`) and, for rows, the tables' SELECTs
/// written as INSERTs (`RedshiftInsertWriter`).
///
/// A CREATE never replaces what's there: CREATE OR REPLACE becomes CREATE, and ALTER is CREATE OR REPLACE (a view, a
/// function, a procedure). When the options check existence, a table and a schema are made IF NOT EXISTS, and a view,
/// function or procedure with CREATE OR REPLACE, since Redshift has no IF NOT EXISTS for them, so the script runs again;
/// a materialized view and an external table have neither. DROP takes IF EXISTS where Redshift does: not for a function
/// or procedure. The options add the owner (OWNER TO), the comments (COMMENT ON) and the grants
/// (`RedshiftGrantSQL.restoring`), each only where the catalog's statement doesn't hold it already.
///
/// Generate Scripts writes, in dependency order: schemas, tables (a foreign key's table first), their rows, functions,
/// views and materialized views (each after the views it names), then procedures. Names are `schema.name`, so a script
/// makes each object in the database it's run in, as Redshift's DDL does.
struct RedshiftScripter: Sendable {
    let dialect: RedshiftDialect
    let session: any RelationalSession
    let sources: RedshiftDDLSources

    init(dialect: RedshiftDialect, session: any RelationalSession, sources: RedshiftDDLSources? = nil) {
        self.dialect = dialect
        self.session = session
        self.sources = sources ?? .standard(dialect)
    }

    private var names: RedshiftDDLNames { RedshiftDDLNames(dialect) }

    /// The schemas Redshift keeps for itself (`pg_catalog`, `information_schema`, `pg_internal`, a session's `pg_temp_…`):
    /// what's in them is read, never made.
    static func isSystemSchema(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "information_schema" || lower.hasPrefix("pg_")
    }

    static func kinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] {
        switch target {
        case .object(let ref, let kind):
            if isSystemSchema(ref.schema) { return kind.hasRows && kind != .synonym ? [.select] : [] }
            switch kind {
            case .table, .partitionedTable: return [.create, .drop, .dropAndCreate, .select, .insert, .update, .delete]
            case .view: return [.create, .alter, .drop, .dropAndCreate, .select]
            case .materializedView, .externalTable, .foreignTable: return [.create, .drop, .dropAndCreate, .select]
            case .sequence, .synonym: return []
            }
        case .routine(let routine):
            if isSystemSchema(routine.schema) { return [] }
            return routine.kind == .procedure ? [.create, .alter, .drop, .dropAndCreate, .execute] : [.create, .alter, .drop, .dropAndCreate, .select]
        case .schema(_, let name):
            return isSystemSchema(name) ? [] : [.create, .drop, .dropAndCreate]
        case .index, .trigger, .other:
            return []
        }
    }

    // MARK: Script As

    func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions) async throws -> String {
        guard Self.kinds(for: target).contains(kind) else {
            throw DatabaseError.configuration(message: "A \(kind.displayName) script doesn’t apply to “\(target.name)” in Redshift.")
        }
        var statements: [String] = []
        switch kind {
        case .create:
            statements = try await creating(target, options: options)
        case .alter:
            statements = try await creating(target, options: options, replacing: true)
        case .drop:
            statements = [Self.dropStatement(target, ifExists: options.checkExistence, names: names)]
        case .dropAndCreate:
            var plain = options
            plain.checkExistence = false
            statements = [Self.dropStatement(target, ifExists: true, names: names)] + (try await creating(target, options: plain))
        case .select, .insert, .update, .delete, .execute:
            switch target {
            case .routine(let routine):
                statements = [Self.call(routine, names: names)]
            case .object(let ref, _):
                let columns = try await sources.details(ref, session).columns.sorted { $0.position < $1.position }
                statements = [Self.dml(kind, object: ref, columns: columns, names: names)]
            default:
                break
            }
        case .createOrAlter:
            break
        }
        return Self.text(statements)
    }

    /// Statements as a script: each closed with a semicolon, a blank line between them.
    static func text(_ statements: [String]) -> String {
        statements.filter { !$0.isEmpty }.map(terminated).joined(separator: "\n\n") + "\n"
    }

    /// A statement closed with one semicolon.
    static func terminated(_ statement: String) -> String {
        RedshiftDDLText.withoutClosingSemicolons(statement) + ";"
    }

    /// The statements that make the target as it is: the catalog's CREATE, then, as the options say, its owner, comments
    /// and grants. `replacing` writes a view's, function's or procedure's CREATE OR REPLACE.
    func creating(_ target: RelationalDefinitionTarget, options: RelationalScriptOptions, replacing: Bool = false) async throws -> [String] {
        let shown = try await sources.definition(target, session)
        let create = Self.createStatement(shown, for: target, ifNotExists: options.checkExistence, replacing: replacing, names: names)
        var statements = [create]
        guard options.includeOwner || options.includeExtendedProperties || options.includePermissions else { return statements }
        let words = RedshiftDDLScanner.tokens(create).map(\.keyword)
        switch target {
        case .object(let ref, let kind):
            let details = try await sources.details(ref, session)
            statements += Self.extras(for: ref, kind: kind, details: details, words: words, options: options, names: names)
            if options.includePermissions, let type = Self.grantType(kind) {
                let object = RedshiftGrantObject.relation(type, ref)
                let grants = try await sources.grants(object, session)
                statements += RedshiftGrantSQL.restoring(grants, on: object, owner: RedshiftDDLText.nonEmpty(details.object.owner))
            }
        case .routine(let routine):
            if options.includePermissions {
                let object = RedshiftGrantObject.routine(routine.kind == .procedure ? .procedure : .function,
                                                         RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name),
                                                         argumentTypes: RedshiftRoutineArguments.types(routine.arguments))
                statements += RedshiftGrantSQL.restoring(try await sources.grants(object, session), on: object)
            }
        case .schema(let database, let name):
            let schema = try await sources.schemas(database, session).first { ScalarName.same($0.name, name) }
            let owner = RedshiftDDLText.nonEmpty(schema?.owner)
            if options.includeOwner, let owner, !RedshiftDDLText.contains(["AUTHORIZATION"], in: words) {
                statements.append("ALTER SCHEMA " + names.quoted(name) + " OWNER TO " + names.quoted(owner))
            }
            if options.includeExtendedProperties, let comment = RedshiftDDLText.nonEmpty(schema?.comment), !RedshiftDDLText.contains(["COMMENT", "ON"], in: words) {
                statements.append(RedshiftDDL.comment(on: "SCHEMA " + names.quoted(name), text: comment))
            }
            if options.includePermissions {
                let object = RedshiftGrantObject.schema(database: database, name: name)
                statements += RedshiftGrantSQL.restoring(try await sources.grants(object, session), on: object, owner: owner)
            }
        case .index, .trigger, .other:
            break
        }
        return statements
    }

    /// A table's or view's owner and comments, as the options say and where `words` (its CREATE's) don't hold them: OWNER
    /// TO for a table or view (a materialized view and an external table keep the owner Redshift gives them); COMMENT ON
    /// the table or view, its columns and its keys.
    static func extras(for ref: RelationalObjectRef, kind: RelationalObjectKind, details: RelationalTableDetails, words: [String],
                       options: RelationalScriptOptions, names: RedshiftDDLNames) -> [String] {
        var statements: [String] = []
        let name = names.qualified(ref)
        if options.includeOwner, kind == .table || kind == .partitionedTable || kind == .view, let owner = RedshiftDDLText.nonEmpty(details.object.owner),
           !RedshiftDDLText.contains(["OWNER", "TO"], in: words) {
            statements.append(RedshiftTableAlter(ref, names: names).owner(owner))
        }
        guard options.includeExtendedProperties, kind != .externalTable, kind != .foreignTable,
              !RedshiftDDLText.contains(["COMMENT", "ON"], in: words) else { return statements }
        let what = kind == .view || kind == .materializedView ? "VIEW " : "TABLE "
        if let comment = RedshiftDDLText.nonEmpty(details.object.comment) { statements.append(RedshiftDDL.comment(on: what + name, text: comment)) }
        for column in details.columns.sorted(by: { $0.position < $1.position }) {
            guard let comment = RedshiftDDLText.nonEmpty(column.comment) else { continue }
            statements.append(RedshiftDDL.comment(on: "COLUMN " + name + "." + names.quoted(column.name), text: comment))
        }
        for constraint in details.constraints {
            guard let key = RedshiftDDLText.nonEmpty(constraint.name), let comment = RedshiftDDLText.nonEmpty(constraint.comment) else { continue }
            statements.append(RedshiftDDL.comment(on: "CONSTRAINT " + names.quoted(key) + " ON " + name, text: comment))
        }
        return statements
    }

    /// The kind GRANT names an object as; nil for one it doesn't grant on here (an external table's grants go with its
    /// schema).
    static func grantType(_ kind: RelationalObjectKind) -> RedshiftGrantObjectType? {
        switch kind {
        case .table, .partitionedTable: .table
        case .view: .view
        case .materializedView: .materializedView
        case .externalTable, .foreignTable, .sequence, .synonym: nil
        }
    }

    /// The catalog's statement as a script makes the target: a view's query alone becomes its CREATE VIEW; CREATE OR
    /// REPLACE stays only where it's asked for (`replacing`, or a view's, function's or procedure's `ifNotExists`); a
    /// table and a schema take IF NOT EXISTS when it's asked for.
    static func createStatement(_ shown: String, for target: RelationalDefinitionTarget, ifNotExists: Bool, replacing: Bool,
                                names: RedshiftDDLNames) -> String {
        var text = RedshiftDDLText.withoutClosingSemicolons(shown)
        switch target {
        case .object(let ref, let kind):
            switch kind {
            case .view, .materializedView:
                text = RedshiftViewText.creating(text, view: ref, kind: kind, names: names)
                text = kind == .view && (replacing || ifNotExists) ? RedshiftCreateText.orReplace(text) : RedshiftCreateText.withoutOrReplace(text)
            case .table, .partitionedTable:
                text = RedshiftCreateText.withoutOrReplace(text)
                if ifNotExists { text = RedshiftCreateText.ifNotExists(text) }
            case .externalTable, .foreignTable, .sequence, .synonym:
                break
            }
        case .routine:
            text = replacing || ifNotExists ? RedshiftCreateText.orReplace(text) : RedshiftCreateText.withoutOrReplace(text)
        case .schema:
            if ifNotExists { text = RedshiftCreateText.ifNotExists(text) }
        case .index, .trigger, .other:
            break
        }
        return text
    }

    /// DROP in the target's own words, with IF EXISTS where Redshift takes it: not for a function or procedure, which
    /// are named with their arguments.
    static func dropStatement(_ target: RelationalDefinitionTarget, ifExists: Bool, names: RedshiftDDLNames) -> String {
        let exists = ifExists ? "IF EXISTS " : ""
        switch target {
        case .object(let ref, let kind):
            return "DROP " + RedshiftDDL.objectWords(kind) + " " + exists + names.qualified(ref)
        case .routine(let routine):
            return "DROP " + (routine.kind == .procedure ? "PROCEDURE " : "FUNCTION ") + RedshiftDDL.routineSignature(routine, names: names)
        case .schema(_, let name):
            return "DROP SCHEMA " + exists + names.quoted(name)
        case .index, .trigger, .other:
            return ""
        }
    }

    /// SELECT of the columns, or INSERT, UPDATE and DELETE templates with a `<name, type,>` parameter for each value
    /// (Specify Values fills them in) and a `<Search Conditions,,>` WHERE. INSERT and UPDATE leave out identity columns,
    /// which Redshift numbers itself.
    static func dml(_ kind: RelationalScriptKind, object: RelationalObjectRef, columns: [RelationalColumnInfo], names: RedshiftDDLNames) -> String {
        let table = names.qualified(object)
        if kind == .select {
            let list = columns.isEmpty ? " *" : "\n  " + columns.map { names.quoted($0.name) }.joined(separator: ",\n  ")
            return "SELECT\(list)\nFROM \(table)"
        }
        let writable = columns.filter { !isIdentity($0) }
        let quoted = writable.map { names.quoted($0.name) }
        let values = templateParameters(writable.map { ($0.name, $0.type.name) })
        let search = "<Search Conditions,,>"
        switch kind {
        case .insert:
            guard !writable.isEmpty else { return "INSERT INTO \(table)\nDEFAULT VALUES" }
            return "INSERT INTO \(table) (\n  " + quoted.joined(separator: ",\n  ") + "\n)\nVALUES (\n  " + values.joined(separator: ",\n  ") + "\n)"
        case .update:
            return "UPDATE \(table)\nSET\n  " + zip(quoted, values).map { $0 + " = " + $1 }.joined(separator: ",\n  ") + "\nWHERE \(search)"
        default:
            return "DELETE FROM \(table)\nWHERE \(search)"
        }
    }

    /// Whether Redshift numbers the column itself: IDENTITY or GENERATED BY DEFAULT AS IDENTITY, as the catalog says or
    /// as the default it keeps says.
    static func isIdentity(_ column: RelationalColumnInfo) -> Bool {
        column.identity != .none || RedshiftTableDefinition.identity(inDefault: column.defaultExpression) != nil
    }

    /// A procedure's CALL or a function's SELECT, with a `<argument, type,>` parameter for each argument it takes (a
    /// procedure's OUT arguments aren't given).
    static func call(_ routine: RelationalRoutine, names: RedshiftDDLNames) -> String {
        let arguments = RedshiftRoutineArguments.parse(routine.arguments).filter { $0.mode != "OUT" }
        let values = templateParameters(arguments.map { ($0.name ?? "argument", $0.type) })
        let name = names.qualified(schema: routine.schema, name: routine.name) + "(" + values.joined(separator: ", ") + ")"
        return (routine.kind == .procedure ? "CALL " : "SELECT ") + name
    }

    /// The same `<name, type,>` parameters every kind's templates use; a type whose own arguments hold a comma
    /// (`numeric(12,2)`) goes as its name alone, since a comma ends the field.
    static func templateParameters(_ values: [(name: String, type: String)]) -> [String] {
        SQLiteScripter.templateParameters(values.map { value in (value.name, value.type.contains(",") ? String(value.type.prefix { $0 != "(" }) : value.type) })
    }

    // MARK: Generate Scripts

    /// Where an object's statements go in a script: the order objects are made in.
    private enum Stage: Int, CaseIterable {
        case schemas, tables, functions, views, procedures
    }

    /// One object to write: its target, where it goes, its statements, its CREATE, and the objects that names, as
    /// `key(_:_:)` keys.
    private struct Item: Sendable {
        var target: RelationalDefinitionTarget
        var stage: Stage
        var statements: [String] = []
        var definition = "" {
            didSet { uses = RedshiftScripter.uses(of: target, definition: definition) }
        }
        var uses: Set<String> = []

        /// A table whose rows a script can hold: its own, not an external table's.
        var holdsRows: Bool {
            guard case .object(_, let kind) = target else { return false }
            return kind == .table || kind == .partitionedTable
        }
    }

    func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, progress: @escaping @Sendable (TransferProgress) -> Void,
                       write: @escaping @Sendable (String) async throws -> Void) async throws {
        var items: [Item] = []
        var seen: Set<RelationalDefinitionTarget> = []
        for target in targets where seen.insert(target).inserted {
            switch target {
            case .object(let ref, let kind):
                guard !Self.isSystemSchema(ref.schema) else { continue }
                switch kind {
                case .table, .partitionedTable, .externalTable, .foreignTable: items.append(Item(target: target, stage: .tables))
                case .view, .materializedView: items.append(Item(target: target, stage: .views))
                case .sequence, .synonym: continue
                }
            case .routine(let routine):
                guard !Self.isSystemSchema(routine.schema) else { continue }
                items.append(Item(target: target, stage: routine.kind == .procedure ? .procedures : .functions))
            case .schema(_, let name):
                guard !Self.isSystemSchema(name) else { continue }
                items.append(Item(target: target, stage: .schemas))
            case .index, .trigger, .other:
                continue
            }
        }
        let writesSchema = options.data != .dataOnly
        let writesRows = options.data != .none
        let total = (writesSchema ? items.count : 0) + (writesRows ? items.filter(\.holdsRows).count : 0)
        var done = 0
        func step(_ item: String) {
            progress(TransferProgress(documents: done, expectedDocuments: total, item: item))
            done += 1
        }
        for index in items.indices {
            try Task.checkCancellation()
            if writesSchema {
                step(items[index].target.name)
                items[index].statements = try await creating(items[index].target, options: options)
                items[index].definition = items[index].statements.first ?? ""
            } else if items[index].holdsRows {
                // The definition only puts a foreign key's table first.
                items[index].definition = (try? await sources.definition(items[index].target, session)) ?? ""
            }
        }
        var ordered: [Item] = []
        for stage in Stage.allCases {
            ordered += Self.usedFirst(items.filter { $0.stage == stage && (writesSchema || (writesRows && $0.holdsRows)) }, names: names)
        }
        // The rows go after the last table, a foreign key's table's first.
        let rowTables = writesRows ? ordered.filter(\.holdsRows) : []
        let lastTable = ordered.lastIndex { $0.stage == .tables }
        for (index, item) in ordered.enumerated() {
            if writesSchema, !item.statements.isEmpty { try await write(Self.text(item.statements) + "\n") }
            guard index == lastTable else { continue }
            for table in rowTables {
                guard case .object(let ref, _) = table.target else { continue }
                try Task.checkCancellation()
                step(ref.name)
                try await writeRows(of: ref, definition: table.definition, rowsPerInsert: max(1, options.rowsPerInsert), write: write)
            }
        }
        progress(TransferProgress(documents: done, expectedDocuments: total))
    }

    /// A table's rows as INSERTs (`RedshiftInsertWriter`), at most `rowsPerInsert` rows and 4 MB of SQL each. An
    /// IDENTITY column takes no values from an INSERT, so it's left out, and a comment says Redshift numbers those rows
    /// again; a GENERATED BY DEFAULT one keeps its values.
    private func writeRows(of table: RelationalObjectRef, definition: String, rowsPerInsert: Int,
                           write: @escaping @Sendable (String) async throws -> Void) async throws {
        let details = try await sources.details(table, session)
        let shown = RedshiftTableDefinition(definition)
        func isAlways(_ column: RelationalColumnInfo) -> Bool {
            if column.identity == .always { return true }
            if column.identity == .byDefault { return false }
            if let identity = RedshiftTableDefinition.identity(inDefault: column.defaultExpression) { return identity.isAlways }
            return shown?.columns.first { ScalarName.same($0.name, column.name) }?.identity?.isAlways == true
        }
        let columns = details.columns.sorted { $0.position < $1.position }
        let numbered = columns.filter(isAlways)
        let kept = columns.filter { !isAlways($0) }
        var head = "-- " + table.name + "\n"
        for column in numbered {
            head += "-- “\(column.name)” is an IDENTITY column, which an INSERT can’t give values: Redshift numbers these rows again.\n"
        }
        try await write(head)
        guard !kept.isEmpty else { return }
        let resultColumns = kept.map { RelationalColumn(name: $0.name, type: $0.type) }
        let rows = RedshiftScriptRows(RedshiftInsertWriter(into: table, columns: resultColumns, dialect: dialect, maxRows: rowsPerInsert))
        let select = "SELECT " + kept.map { names.quoted($0.name) }.joined(separator: ", ") + " FROM " + names.qualified(table)
        let database = table.database.isEmpty ? session.defaultDatabase : table.database
        try await session.withConnection(to: database) { connection in
            _ = try await connection.stream(select, parameters: [], batchSize: rowsPerInsert, columns: { _ in }, rows: { batch in
                let statements = try await rows.add(batch)
                if !statements.isEmpty { try await write(statements.map { $0 + ";\n" }.joined()) }
            })
        }
        if let last = await rows.finish() { try await write(last + ";\n") }
        try await write("\n")
    }

    /// Items with what each names (among the items) before it: a table after the tables its foreign keys point at, a
    /// view after the views it reads. A cycle keeps its items in the order they came.
    private static func usedFirst(_ items: [Item], names: RedshiftDDLNames) -> [Item] {
        guard items.count > 1 else { return items }
        let refs = items.map { ref(of: $0.target) }
        let needs: [[Int]] = items.indices.map { index in
            refs.indices.filter { other in
                other != index && refs[other].map { items[index].uses.contains(key($0.schema, $0.name)) } == true
            }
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

    /// What an object's CREATE needs made before it, as `key(_:_:)` keys: a table's foreign keys' tables (a key in the
    /// table's own schema when it names none), and the names anything else's statement mentions.
    static func uses(of target: RelationalDefinitionTarget, definition: String) -> Set<String> {
        guard let own = ref(of: target), !definition.isEmpty else { return [] }
        if case .object(_, let kind) = target, kind == .table || kind == .partitionedTable {
            let tables = RedshiftTableDefinition(definition)?.constraints.compactMap(\.foreignKey?.table) ?? []
            return Set(tables.map { key($0.schema.isEmpty ? own.schema : $0.schema, $0.name) })
        }
        return mentions(in: definition, schema: own.schema)
    }

    /// The names a statement mentions, as `schema.name` keys: `a.b` as it's written, a bare name in `schema` (the
    /// object's own). Names compare as Redshift folds them.
    static func mentions(in statement: String, schema: String) -> Set<String> {
        let tokens = RedshiftDDLScanner.tokens(statement)
        var found: Set<String> = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            guard token.kind == .word || token.kind == .quoted else {
                index += 1
                continue
            }
            var parts = [token.name]
            var next = index + 1
            while next + 1 < tokens.count, tokens[next].isSymbol("."), tokens[next + 1].kind == .word || tokens[next + 1].kind == .quoted {
                parts.append(tokens[next + 1].name)
                next += 2
            }
            switch parts.count {
            case 1: found.insert(key(schema, parts[0]))
            default: found.insert(key(parts[parts.count - 2], parts[parts.count - 1]))
            }
            index = next
        }
        return found
    }

    static func key(_ schema: String, _ name: String) -> String {
        RedshiftDDLText.folded(schema) + "\u{0}" + RedshiftDDLText.folded(name)
    }

    /// The name a target's statement makes, as references to it are read.
    static func ref(of target: RelationalDefinitionTarget) -> RelationalObjectRef? {
        switch target {
        case .object(let ref, _): ref
        case .routine(let routine): RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name)
        default: nil
        }
    }

    // MARK: Dependencies

    /// What an object uses: a table's foreign keys' tables, a view's or materialized view's tables and views. What uses
    /// it: the views over it and the tables whose foreign keys point at it. From the catalog's dependency records:
    /// late-binding views, and functions and procedures, record none.
    func dependencies(of target: RelationalDefinitionTarget) async throws -> RelationalDependencies {
        var note = "Late-binding views (WITH NO SCHEMA BINDING), functions and procedures record nothing they use, so they aren’t listed."
        guard case .object(let ref, let kind) = target else {
            return RelationalDependencies(note: "Redshift records nothing a function, procedure or schema uses.")
        }
        let database = ref.database.isEmpty ? session.defaultDatabase : ref.database
        var uses: [RelationalDefinitionTarget] = []
        var usedBy: [RelationalDefinitionTarget] = []
        func add(_ target: RelationalDefinitionTarget, to list: inout [RelationalDefinitionTarget]) {
            if !list.contains(target) { list.append(target) }
        }
        switch kind {
        case .table, .partitionedTable:
            // Its foreign keys, both ways; the views over it are still listed when they can't be read.
            do {
                let details = try await sources.details(ref, session)
                for constraint in details.constraints where constraint.kind == .foreignKey {
                    guard let table = constraint.foreignKey?.table else { continue }
                    let used = RelationalObjectRef(database: table.database.isEmpty ? ref.database : table.database, schema: table.schema, name: table.name)
                    if used != ref { add(.object(used, .table), to: &uses) }
                }
                for reference in details.referencedBy where reference.table != ref {
                    add(.object(reference.table, .table), to: &usedBy)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                note = "Its foreign keys couldn’t be read (\(RedshiftRebuildFacts.message(error))), so the tables they link aren’t listed. " + note
            }
        case .view, .materializedView:
            let result = try await session.query(RedshiftDDLDependencies.usedQuery(by: ref), in: database)
            for row in result.rows {
                guard let schema = result.value("used_schema", in: row), let name = result.value("used_name", in: row) else { continue }
                let used = RelationalObjectRef(database: ref.database, schema: schema, name: name)
                add(.object(used, result.value("used_kind", in: row) == "v" ? .view : .table), to: &uses)
            }
        case .externalTable, .foreignTable, .sequence, .synonym:
            return RelationalDependencies(note: note)
        }
        let views = try await session.query(RedshiftDDLDependencies.viewsQuery(over: [(ref.schema, ref.name)]), in: database)
        for row in views.rows {
            guard let schema = views.value("view_schema", in: row), let name = views.value("view_name", in: row) else { continue }
            add(.object(RelationalObjectRef(database: ref.database, schema: schema, name: name), .view), to: &usedBy)
        }
        return RelationalDependencies(uses: uses, usedBy: usedBy, note: note)
    }
}

/// A table's rows turned into INSERTs as a stream hands them over, a batch at a time.
private actor RedshiftScriptRows {
    private var writer: RedshiftInsertWriter

    init(_ writer: RedshiftInsertWriter) {
        self.writer = writer
    }

    /// The statements the batch's rows finish.
    func add(_ rows: [RelationalRow]) throws -> [String] {
        var statements: [String] = []
        for row in rows {
            if let statement = try writer.add(row) { statements.append(statement) }
        }
        return statements
    }

    func finish() -> String? {
        writer.finish()
    }
}

/// A CREATE statement's first words changed: OR REPLACE added or taken out, IF NOT EXISTS added.
enum RedshiftCreateText {
    /// `CREATE OR REPLACE …` for `CREATE …`; as it is when it has OR REPLACE already or isn't a CREATE.
    static func orReplace(_ text: String) -> String {
        let tokens = RedshiftDDLScanner.tokens(text)
        guard let create = tokens.first, create.keyword == "CREATE", tokens.count > 1, tokens[1].keyword != "OR" else { return text }
        var result = text
        result.replaceSubrange(create.range, with: create.text + " OR REPLACE")
        return result
    }

    /// `CREATE …` for `CREATE OR REPLACE …`.
    static func withoutOrReplace(_ text: String) -> String {
        let tokens = RedshiftDDLScanner.tokens(text)
        guard tokens.count > 2, tokens[0].keyword == "CREATE", tokens[1].keyword == "OR", tokens[2].keyword == "REPLACE" else { return text }
        var result = text
        result.replaceSubrange(tokens[0].range.upperBound..<tokens[2].range.upperBound, with: "")
        return result
    }

    /// `CREATE [TEMP] TABLE IF NOT EXISTS …` or `CREATE SCHEMA IF NOT EXISTS …`; as it is when it has IF NOT EXISTS
    /// already, or makes something else.
    static func ifNotExists(_ text: String) -> String {
        let tokens = RedshiftDDLScanner.tokens(text)
        guard tokens.first?.keyword == "CREATE",
              let index = tokens.prefix(5).firstIndex(where: { $0.keyword == "TABLE" || $0.keyword == "SCHEMA" }),
              !tokens.prefix(index).contains(where: { $0.keyword == "EXTERNAL" }) else { return text }
        if tokens.count > index + 1, tokens[index + 1].keyword == "IF" { return text }
        var result = text
        result.replaceSubrange(tokens[index].range, with: tokens[index].text + " IF NOT EXISTS")
        return result
    }
}

/// A function's or procedure's arguments, as the catalog lists them.
enum RedshiftRoutineArguments {
    struct Argument: Hashable {
        var name: String?
        /// IN, OUT or INOUT.
        var mode: String
        var type: String
    }

    /// The words a type starts with, so an argument's name isn't read as one.
    private static let typeWords: Set<String> = [
        "SMALLINT", "INT2", "INTEGER", "INT", "INT4", "BIGINT", "INT8", "DECIMAL", "NUMERIC", "REAL", "FLOAT4", "DOUBLE", "FLOAT8", "FLOAT",
        "BOOLEAN", "BOOL", "CHAR", "CHARACTER", "NCHAR", "BPCHAR", "VARCHAR", "NVARCHAR", "TEXT", "DATE", "TIME", "TIMETZ", "TIMESTAMP",
        "TIMESTAMPTZ", "INTERVAL", "GEOMETRY", "GEOGRAPHY", "HLLSKETCH", "SUPER", "VARBYTE", "VARBINARY", "BINARY", "ANYELEMENT", "REFCURSOR",
    ]

    /// Each argument's name (nil without one), mode and type, from `amount numeric(12,2), region varchar`,
    /// `f1 IN int, f2 INOUT varchar(256)` (Redshift's order), `INOUT f2 varchar(256)`, or types alone.
    static func parse(_ text: String) -> [Argument] {
        RedshiftDDLText.splitTopLevel(text).compactMap { piece in
            let tokens = RedshiftDDLScanner.tokens(piece)
            var index = 0
            var mode = "IN"
            var name: String?
            func isMode(_ at: Int) -> Bool { tokens.indices.contains(at) && ["IN", "OUT", "INOUT"].contains(tokens[at].keyword) }
            if isMode(index) {
                mode = tokens[index].keyword
                index += 1
            }
            if tokens.indices.contains(index + 1), tokens[index].kind == .quoted || tokens[index].kind == .word,
               tokens[index].kind == .quoted || !typeWords.contains(tokens[index].keyword) || typeWords.contains(tokens[index + 1].keyword) || isMode(index + 1) {
                name = tokens[index].name
                index += 1
            }
            if isMode(index) {
                mode = tokens[index].keyword
                index += 1
            }
            guard tokens.indices.contains(index) else { return nil }
            let type = piece[tokens[index].range.lowerBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            return Argument(name: name, mode: mode, type: type)
        }
    }

    /// The types GRANT and DROP tell overloads apart by: the arguments' that aren't OUT, "integer, character varying".
    static func types(_ text: String) -> String {
        parse(text).filter { $0.mode != "OUT" }.map(\.type).joined(separator: ", ")
    }
}
