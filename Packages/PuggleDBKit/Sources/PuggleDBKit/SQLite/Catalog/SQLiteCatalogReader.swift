import Foundation

/// Reads a SQLite database's catalog for the shared relational code: tables (WITHOUT ROWID and STRICT among them),
/// views, indexes, triggers and virtual tables (with their shadow tables marked), in `main`, `temp` and attached
/// databases.
///
/// What the PRAGMAs say (`table_xinfo`, `index_list`, `index_xinfo`, `foreign_key_list`) comes with what only a table's
/// CREATE statement says (CHECK constraints, generated columns' expressions, collations, AUTOINCREMENT, constraint names,
/// DEFERRABLE and comments; see `SQLiteTableDefinition`). Constraints without a name get one that says what they are
/// ("PRIMARY KEY", "UNIQUE (a, b)", "CHECK (price > 0)", "FOREIGN KEY (customer_id) REFERENCES customers (id)"), the same
/// every time, so structure edits can name them. Row counts come from `sqlite_stat1` when ANALYZE made one (else -1, and
/// `exactRowCount` counts), sizes from `dbstat`. A table without an INTEGER PRIMARY KEY finds its rows by its rowid
/// (`RelationalTableDetails.rowIDName`), and the details carry the table's CREATE statement (`definition`).
public struct SQLiteCatalogReader: RelationalCatalogReader {
    public init() {}

    /// The biggest file whose objects' sizes are listed (`dbstat` reads every page); a bigger one's tables show sizes in
    /// their details only.
    static let listedSizesLimit: Int64 = 512 << 20

    public var folders: [RelationalObjectFolder] {
        [RelationalObjectFolder(id: "tables", title: "Tables", symbol: "tablecells", kinds: [.table]),
         RelationalObjectFolder(id: "views", title: "Views", symbol: "eye", kinds: [.view])]
    }

    /// SQLite has no schemas inside a database: one without a name.
    public func schemas(in database: String, session: any RelationalSession) async throws -> [RelationalSchema] {
        [RelationalSchema(name: "")]
    }

    // MARK: Objects

    public func objects(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        try await objects(in: database, session: session, sizes: true)
    }

    public func allObjects(in database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        try await objects(in: database, session: session, sizes: false)
    }

    /// The schema's tables and views by name (`sqlite_schema` itself isn't listed in itself).
    func objects(in database: String, session: any RelationalSession, sizes: Bool) async throws -> [RelationalObject] {
        let schema = try await SQLiteSchemaObjects.read(database, session: session)
        let counts = try await statRowCounts(schema, session: session)
        let sized = sizes ? try await tableSizes(schema, session: session) : [:]
        return schema.entries.filter { $0.type == "table" || $0.type == "view" }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { object($0, in: schema, rows: counts[SQLiteNames.folded($0.name)], size: sized[SQLiteNames.folded($0.name)]) }
    }

    func object(_ entry: SQLiteSchemaObjects.Entry, in schema: SQLiteSchemaObjects, rows: Int64? = nil, size: Int64? = nil) -> RelationalObject {
        let ref = RelationalObjectRef(database: schema.schema, schema: "", name: entry.name)
        guard entry.type == "table" else { return RelationalObject(ref: ref, kind: .view) }
        var traits: RelationalObjectTraits = []
        if entry.isSystem { traits.insert(.system) }
        if entry.isVirtual { traits.insert(.virtual) }
        if schema.shadowOwner(of: entry.name) != nil { traits.insert(.shadow) }
        let comment = entry.sql.flatMap { SQLiteTableDefinition(sql: $0)?.comment }
        return RelationalObject(ref: ref, kind: .table, traits: traits, estimatedRows: rows ?? -1, totalSize: size, comment: comment)
    }

    /// Each table's row count as ANALYZE last counted it (`sqlite_stat1`), by folded name; empty without statistics.
    func statRowCounts(_ schema: SQLiteSchemaObjects, session: any RelationalSession) async throws -> [String: Int64] {
        guard schema.entry("sqlite_stat1", types: ["table"]) != nil else { return [:] }
        let sql = "SELECT tbl, max(CAST(stat AS INTEGER)) FROM " + SQLiteNames.quoted(schema.schema) + ".sqlite_stat1 GROUP BY tbl"
        var counts: [String: Int64] = [:]
        for row in try await session.query(sql, in: schema.schema).rows {
            guard row.count == 2, let table = row[0], let count = row[1].flatMap({ Int64($0) }) else { continue }
            counts[SQLiteNames.folded(table)] = count
        }
        return counts
    }

    /// Each table's bytes with its indexes', by folded name, from `dbstat`; empty for a file over `listedSizesLimit`.
    func tableSizes(_ schema: SQLiteSchemaObjects, session: any RelationalSession) async throws -> [String: Int64] {
        let name = SQLiteNames.literal(schema.schema)
        let pages = try await session.query("SELECT c.page_count * s.page_size FROM pragma_page_count(\(name)) AS c, pragma_page_size(\(name)) AS s",
                                            in: schema.schema)
        guard let text = pages.rows.first?.first ?? nil, let total = Int64(text), total <= Self.listedSizesLimit else { return [:] }
        let owners = Dictionary(schema.entries.map { (SQLiteNames.folded($0.name), SQLiteNames.folded($0.table)) }, uniquingKeysWith: { first, _ in first })
        var bytes: [String: Int64] = [:]
        for row in try await session.query("SELECT name, pgsize FROM dbstat(\(name), 1)", in: schema.schema).rows {
            guard row.count == 2, let object = row[0], let size = row[1].flatMap({ Int64($0) }) else { continue }
            bytes[owners[SQLiteNames.folded(object)] ?? SQLiteNames.folded(object), default: 0] += size
        }
        return bytes
    }

    // MARK: Columns

    public func columns(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalColumnInfo] {
        let schema = try await SQLiteSchemaObjects.read(object.database, session: session)
        guard let entry = schema.entry(object.name) else { throw SQLiteCatalogError.missing(object) }
        return try await columns(of: entry, in: schema, session: session)
    }

    /// The columns of a table or view: `pragma_table_xinfo` with what the CREATE statement adds.
    func columns(of entry: SQLiteSchemaObjects.Entry, in schema: SQLiteSchemaObjects, session: any RelationalSession) async throws
        -> [RelationalColumnInfo] {
        let rows = try await session.query("SELECT cid, name, type, \"notnull\", dflt_value, pk, hidden FROM pragma_table_xinfo(?1, ?2) ORDER BY cid",
                                           parameters: [RelationalParameter(value: entry.name), RelationalParameter(value: schema.schema)],
                                           in: schema.schema).rows
        let definition = entry.sql.flatMap { SQLiteTableDefinition(sql: $0) }
        let foreignKeys = entry.type == "table" && !entry.isVirtual ? try await foreignKeyRows(of: entry.name, schema: schema.schema, session: session) : []
        return rows.enumerated().compactMap { offset, row in
            Self.column(row, position: offset + 1, definition: definition, foreignKeys: foreignKeys, schema: schema.schema)
        }
    }

    /// A column from its `pragma_table_xinfo` row (cid, name, type, notnull, dflt_value, pk, hidden).
    static func column(_ row: RelationalRow, position: Int, definition: SQLiteTableDefinition?, foreignKeys: [SQLiteForeignKeyRow],
                       schema: String) -> RelationalColumnInfo? {
        guard row.count >= 7, let name = row[1] else { return nil }
        let hidden = row[6].flatMap { Int($0) } ?? 0
        let parsed = definition?.column(name)
        var info = RelationalColumnInfo(name: name, position: position,
                                        type: SQLiteColumnTypes.type(declared: row[2] ?? "", isStrict: definition?.isStrict == true),
                                        isNullable: row[3] != "1")
        if let defaultConstraint = parsed?.constraint(.defaultValue) {
            info.defaultExpression = SQLiteConstraintText.defaultValue(defaultConstraint.text)
        } else if let value = row[4] {
            info.defaultExpression = value
        }
        info.isPrimaryKey = (row[5].flatMap { Int($0) } ?? 0) > 0
        if hidden == 2 || hidden == 3 {
            info.isPersisted = hidden == 3
            info.computedExpression = parsed?.constraint(.generated).flatMap { SQLiteConstraintText.parenthesized($0.text) } ?? ""
        }
        if hidden == 1 { info.isHidden = true }
        info.collation = parsed?.constraint(.collate).flatMap { SQLiteConstraintText.collation($0.text) }
        info.comment = parsed?.comment
        if let primary = parsed?.constraint(.primaryKey), SQLiteConstraintText.isAutoIncrement(primary.text) { info.identity = .byDefault }
        let single = Dictionary(grouping: foreignKeys, by: \.id).values.filter { $0.count == 1 }.compactMap(\.first)
        if let key = single.first(where: { SQLiteNames.same($0.from, name) }) {
            info.references = RelationalForeignKeyTarget(table: RelationalObjectRef(database: schema, schema: "", name: key.table),
                                                         columns: key.to.map { [$0] } ?? [])
        }
        return info
    }

    public func columnsByObject(in schema: String, database: String, session: any RelationalSession) async throws
        -> [RelationalObjectRef: [RelationalColumnInfo]] {
        let objects = try await SQLiteSchemaObjects.read(database, session: session)
        let sql = "SELECT m.name, p.cid, p.name, p.type, p.\"notnull\", p.dflt_value, p.pk, p.hidden FROM " + SQLiteNames.quoted(database)
            + ".sqlite_schema AS m, pragma_table_xinfo(m.name, ?1) AS p WHERE m.type IN ('table', 'view') ORDER BY m.name, p.cid"
        var byObject: [RelationalObjectRef: [RelationalColumnInfo]] = [:]
        var definitions: [String: SQLiteTableDefinition?] = [:]
        for row in try await session.query(sql, parameters: [RelationalParameter(value: database)], in: database).rows {
            guard let table = row.first ?? nil else { continue }
            let ref = RelationalObjectRef(database: database, schema: "", name: table)
            let folded = SQLiteNames.folded(table)
            if definitions[folded] == nil { definitions[folded] = .some(objects.entry(table)?.sql.flatMap { SQLiteTableDefinition(sql: $0) }) }
            let position = (byObject[ref]?.count ?? 0) + 1
            if let column = Self.column(Array(row.dropFirst()), position: position, definition: definitions[folded] ?? nil, foreignKeys: [], schema: database) {
                byObject[ref, default: []].append(column)
            }
        }
        return byObject
    }

    // MARK: Details

    public func details(of object: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalTableDetails {
        let schema = try await SQLiteSchemaObjects.read(object.database, session: session)
        guard let entry = schema.entry(object.name) else { throw SQLiteCatalogError.missing(object) }
        let counts = try await statRowCounts(schema, session: session)
        var relational = self.object(entry, in: schema, rows: counts[SQLiteNames.folded(entry.name)])
        let columns = try await columns(of: entry, in: schema, session: session)
        let triggers = schema.triggers(on: entry.name).compactMap { trigger -> RelationalTrigger? in
            guard let sql = trigger.sql else { return nil }
            let (timing, events) = SQLiteSchemaObjects.triggerTiming(sql)
            return RelationalTrigger(name: trigger.name, timing: timing, events: events, definition: sql)
        }
        guard entry.type == "table" else {
            return RelationalTableDetails(object: relational, columns: columns, triggers: triggers, viewDefinition: entry.sql.map(SQLiteSchemaObjects.viewSelect),
                                          properties: ["Database": schema.schema], definition: entry.sql)
        }
        let definition = entry.sql.flatMap { SQLiteTableDefinition(sql: $0) }
        let options = SQLiteSchemaObjects.tableOptions(entry.sql)
        var properties = ["Database": schema.schema]
        var indexes: [RelationalIndex] = []
        var constraints: [RelationalConstraint] = []
        var referencedBy: [RelationalConstraintReference] = []
        var sizes: (table: Int64?, indexes: Int64?) = (nil, nil)
        if let virtual = SQLiteSchemaObjects.virtualTable(entry.sql) {
            properties["Module"] = virtual.module
            properties["Arguments"] = virtual.arguments
            let shadows = schema.shadowTables(of: entry.name).map(\.name)
            if !shadows.isEmpty { properties["Shadow tables"] = shadows.joined(separator: ", ") }
        } else {
            let keys = try await foreignKeyRows(of: entry.name, schema: schema.schema, session: session)
            constraints = SQLiteCatalogConstraints.constraints(definition: definition, columns: columns, foreignKeys: keys, schema: schema.schema)
            indexes = try await self.indexes(of: entry, in: schema, constraints: constraints, session: session)
            for index in indexes {
                guard let name = index.constraint, let found = constraints.firstIndex(where: { $0.name == name }) else { continue }
                constraints[found].index = index.name
            }
            let primaryKey = constraints.first { $0.kind == .primaryKey }?.columns ?? columns.filter(\.isPrimaryKey).map(\.name)
            referencedBy = try await self.referencedBy(entry.name, in: schema, primaryKey: primaryKey, session: session)
            properties["Rows found by"] = options.withoutRowID ? "Primary key (WITHOUT ROWID)" : "rowid"
            properties["STRICT"] = options.isStrict ? "Yes" : "No"
            if let owner = schema.shadowOwner(of: entry.name) { properties["Shadow table of"] = owner }
            if columns.contains(where: { $0.identity != .none }), schema.entry("sqlite_sequence", types: ["table"]) != nil {
                let sequence = try await session.query("SELECT seq FROM " + SQLiteNames.quoted(schema.schema) + ".sqlite_sequence WHERE name = ?1",
                                                       parameters: [RelationalParameter(value: entry.name)], in: schema.schema)
                if let value = sequence.rows.first?.first ?? nil { properties["Last AUTOINCREMENT value"] = value }
            }
            sizes = await self.sizes(of: entry, indexes: indexes, schema: schema, session: session)
        }
        if let size = sizes.table { relational.totalSize = size + (sizes.indexes ?? 0) }
        var details = RelationalTableDetails(object: relational, columns: columns, constraints: constraints, indexes: indexes, triggers: triggers,
                                             referencedBy: referencedBy, tableSize: sizes.table, indexesSize: sizes.indexes, properties: properties,
                                             definition: entry.sql)
        details.rowIDName = Self.rowIDName(of: entry, definition: definition, columns: columns, withoutRowID: options.withoutRowID)
        return details
    }

    /// The name a table's rowid is read by when its rows are found by it: `rowid` (or `_rowid_`, `oid`, whichever no
    /// column has taken) for a rowid table without an INTEGER PRIMARY KEY, and for a virtual table; nil otherwise.
    static func rowIDName(of entry: SQLiteSchemaObjects.Entry, definition: SQLiteTableDefinition?, columns: [RelationalColumnInfo],
                          withoutRowID: Bool) -> String? {
        guard entry.type == "table", !withoutRowID else { return nil }
        if !entry.isVirtual, let definition, SQLiteRowID.aliasColumn(of: definition) != nil { return nil }
        return ["rowid", "_rowid_", "oid"].first { name in !columns.contains { SQLiteNames.same($0.name, name) } }
    }

    /// The bytes of a table and of its indexes, from `dbstat` (it reads only their b-trees); nil when `dbstat` can't say.
    func sizes(of entry: SQLiteSchemaObjects.Entry, indexes: [RelationalIndex], schema: SQLiteSchemaObjects, session: any RelationalSession) async
        -> (table: Int64?, indexes: Int64?) {
        let names = [entry.name] + indexes.map(\.name)
        let placeholders = names.indices.map { "?\($0 + 2)" }.joined(separator: ", ")
        let sql = "SELECT name, pgsize FROM dbstat(?1, 1) WHERE name IN (" + placeholders + ")"
        let parameters = ([schema.schema] + names).map { RelationalParameter(value: $0) }
        guard let rows = try? await session.query(sql, parameters: parameters, in: schema.schema).rows else { return (nil, nil) }
        var table: Int64?
        var others: Int64 = 0
        for row in rows {
            guard row.count == 2, let name = row[0], let size = row[1].flatMap({ Int64($0) }) else { continue }
            if SQLiteNames.same(name, entry.name) { table = (table ?? 0) + size } else { others += size }
        }
        return (table, indexes.isEmpty ? nil : others)
    }

    // MARK: Indexes and keys

    /// A table's foreign keys as `pragma_foreign_key_list` lists them.
    func foreignKeyRows(of table: String, schema: String, session: any RelationalSession) async throws -> [SQLiteForeignKeyRow] {
        let rows = try await session.query("SELECT id, seq, \"table\", \"from\", \"to\", on_update, on_delete, \"match\" FROM pragma_foreign_key_list(?1, ?2) "
            + "ORDER BY id, seq", parameters: [RelationalParameter(value: table), RelationalParameter(value: schema)], in: schema).rows
        var keys = rows.compactMap { row -> SQLiteForeignKeyRow? in
            guard row.count >= 8, let id = row[0].flatMap({ Int($0) }), let seq = row[1].flatMap({ Int($0) }), let parent = row[2], let from = row[3]
            else { return nil }
            return SQLiteForeignKeyRow(id: id, seq: seq, table: parent, from: from, to: row[4], isImplicit: row[4] == nil, onUpdate: row[5] ?? "NO ACTION",
                                       onDelete: row[6] ?? "NO ACTION", match: row[7] ?? "NONE")
        }
        // A key that names no parent columns points at the parent's primary key.
        var parentKeys: [String: [String]] = [:]
        for index in keys.indices where keys[index].isImplicit {
            let parent = SQLiteNames.folded(keys[index].table)
            if parentKeys[parent] == nil {
                let found = try await session.query("SELECT name FROM pragma_table_info(?1, ?2) WHERE pk > 0 ORDER BY pk",
                                                    parameters: [RelationalParameter(value: keys[index].table), RelationalParameter(value: schema)], in: schema)
                parentKeys[parent] = found.rows.compactMap { $0.first ?? nil }
            }
            let columns = parentKeys[parent] ?? []
            if columns.indices.contains(keys[index].seq) { keys[index].to = columns[keys[index].seq] }
        }
        return keys
    }

    /// A table's indexes, with their keys (expressions read from their statements), partial WHERE, and the constraint
    /// that made each one a constraint made.
    func indexes(of entry: SQLiteSchemaObjects.Entry, in schema: SQLiteSchemaObjects, constraints: [RelationalConstraint],
                 session: any RelationalSession) async throws -> [RelationalIndex] {
        let sql = "SELECT l.name, l.\"unique\", l.origin, l.partial, x.seqno, x.cid, x.name, x.\"desc\", x.coll, x.key "
            + "FROM pragma_index_list(?1, ?2) AS l, pragma_index_xinfo(l.name, ?2) AS x ORDER BY l.seq, x.seqno"
        let rows = try await session.query(sql, parameters: [RelationalParameter(value: entry.name), RelationalParameter(value: schema.schema)],
                                           in: schema.schema).rows
        var order: [String] = []
        var grouped: [String: [RelationalRow]] = [:]
        for row in rows where row.count == 10 {
            guard let name = row[0] else { continue }
            if grouped[name] == nil { order.append(name) }
            grouped[name, default: []].append(row)
        }
        return order.reversed().compactMap { name -> RelationalIndex? in
            guard let rows = grouped[name], let first = rows.first else { return nil }
            let statement = schema.entry(name, types: ["index"])?.sql
            let expressions = statement.map(SQLiteIndexStatement.keyTexts) ?? []
            var keys: [RelationalIndexKey] = []
            for row in rows where row[9] == "1" {
                let position = Int(row[4] ?? "") ?? keys.count
                let isDescending = row[7] == "1"
                if row[5] == "-2" {
                    let text = expressions.indices.contains(position) ? expressions[position] : ""
                    keys.append(RelationalIndexKey(column: text, isDescending: isDescending, isExpression: true))
                } else {
                    keys.append(RelationalIndexKey(column: row[6] ?? "rowid", isDescending: isDescending))
                }
            }
            let origin = first[2] ?? "c"
            let keyNames = keys.map { SQLiteNames.folded($0.column) }
            let constraint: String? = switch origin {
            case "pk": constraints.first { $0.kind == .primaryKey }?.name
            case "u": constraints.first { $0.kind == .unique && $0.columns.map(SQLiteNames.folded) == keyNames }?.name
            default: nil
            }
            return RelationalIndex(name: name, keys: keys, isUnique: first[1] == "1", isPrimary: origin == "pk",
                                   predicate: first[3] == "1" ? statement.flatMap(SQLiteIndexStatement.predicate) : nil, definition: statement ?? "",
                                   constraint: constraint)
        }
    }

    /// The foreign keys in the schema's tables that point at a table; a key that names no columns points at its
    /// `primaryKey`.
    func referencedBy(_ table: String, in schema: SQLiteSchemaObjects, primaryKey: [String], session: any RelationalSession) async throws
        -> [RelationalConstraintReference] {
        let sql = "SELECT m.name, f.id, f.\"from\", f.\"to\" FROM " + SQLiteNames.quoted(schema.schema) + ".sqlite_schema AS m, "
            + "pragma_foreign_key_list(m.name, ?2) AS f WHERE m.type = 'table' AND m.sql NOT LIKE 'CREATE VIRTUAL%' AND f.\"table\" = ?1 COLLATE NOCASE "
            + "ORDER BY m.name, f.id, f.seq"
        let rows = try await session.query(sql, parameters: [RelationalParameter(value: table), RelationalParameter(value: schema.schema)],
                                           in: schema.schema).rows
        var order: [String] = []
        var grouped: [String: (child: String, from: [String], to: [String?])] = [:]
        for row in rows {
            guard row.count == 4, let child = row[0], let id = row[1], let from = row[2] else { continue }
            let key = child + "\u{0}" + id
            if grouped[key] == nil {
                order.append(key)
                grouped[key] = (child, [], [])
            }
            grouped[key]?.from.append(from)
            grouped[key]?.to.append(row[3])
        }
        return order.compactMap { key -> RelationalConstraintReference? in
            guard let entry = grouped[key] else { return nil }
            let childDefinition = schema.entry(entry.child, types: ["table"])?.sql.flatMap { SQLiteTableDefinition(sql: $0) }
            let named = childDefinition.flatMap { definition in
                SQLiteConstraintNames.foreignKeys(of: definition).first { found in
                    guard let key = found.foreignKey else { return false }
                    return key.columns.map(SQLiteNames.folded) == entry.from.map(SQLiteNames.folded) && SQLiteNames.same(key.table, table)
                }?.name
            }
            let name = named ?? SQLiteConstraintNames.foreignKeyName(columns: entry.from, table: table, referenced: entry.to.compactMap { $0 })
            return RelationalConstraintReference(table: RelationalObjectRef(database: schema.schema, schema: "", name: entry.child), constraint: name,
                                                 columns: entry.from,
                                                 referencedColumns: entry.to.enumerated().map { $0.element ?? (primaryKey.indices.contains($0.offset) ? primaryKey[$0.offset] : "") })
        }
    }

    // MARK: Routines, definitions and counts

    /// SQLite has no stored routines.
    public func routines(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalRoutine] { [] }

    /// The statement as SQLite keeps it, with a semicolon and a newline; a table's with its indexes and triggers after it.
    /// An index a constraint made has no statement of its own: a comment says so.
    public func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String {
        guard let database = target.database else { throw SQLiteCatalogError.unsupported(target) }
        let schema = try await SQLiteSchemaObjects.read(database, session: session)
        switch target {
        case .object(let ref, _):
            guard let entry = schema.entry(ref.name), let sql = entry.sql else { throw SQLiteCatalogError.missing(ref) }
            var parts = [sql + ";"]
            if entry.type == "table" {
                parts += schema.indexes(on: entry.name).compactMap { $0.sql.map { $0 + ";" } }
                parts += schema.triggers(on: entry.name).compactMap { $0.sql.map { $0 + ";" } }
            }
            return parts.joined(separator: "\n\n") + "\n"
        case .index(let table, let name):
            guard let entry = schema.entry(name, types: ["index"]) else {
                throw SQLiteCatalogError.missing(RelationalObjectRef(database: database, schema: "", name: name))
            }
            guard let sql = entry.sql else { return "-- “\(name)” is made by a PRIMARY KEY or UNIQUE constraint of “\(table.name)”.\n" }
            return sql + ";\n"
        case .trigger(_, let name):
            guard let sql = schema.entry(name, types: ["trigger"])?.sql else {
                throw SQLiteCatalogError.missing(RelationalObjectRef(database: database, schema: "", name: name))
            }
            return sql + ";\n"
        default:
            throw SQLiteCatalogError.unsupported(target)
        }
    }

    public func exactRowCount(of object: RelationalObjectRef, session: any RelationalSession, timeout: Duration) async throws -> Int64 {
        let sql = "SELECT count(*) FROM " + SQLiteNames.qualified(object.database, object.name)
        let results = try await session.execute(sql, parameters: [], in: object.database, options: RelationalExecuteOptions(timeout: timeout))
        guard let text = results.last(where: \.hasResultSet)?.rows.first?.first ?? nil, let count = Int64(text) else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "count"))
        }
        return count
    }
}

/// One row of `pragma_foreign_key_list`.
struct SQLiteForeignKeyRow: Hashable, Sendable {
    var id: Int
    /// The column's place in the key, from 0.
    var seq: Int
    var table: String
    var from: String
    /// The parent's column: as the key names it, or the parent's primary key's when it names none (nil when the parent
    /// has none).
    var to: String?
    /// Whether the key names no parent columns.
    var isImplicit: Bool
    var onUpdate: String
    var onDelete: String
    var match: String
}

/// Why the catalog couldn't read something, in a sentence.
struct SQLiteCatalogError: LocalizedError, Hashable, Sendable {
    var message: String

    var errorDescription: String? { message }

    static func missing(_ object: RelationalObjectRef) -> SQLiteCatalogError {
        SQLiteCatalogError(message: "“\(object.name)” isn’t in the \(object.database) database any more.")
    }

    static func unsupported(_ target: RelationalDefinitionTarget) -> SQLiteCatalogError {
        SQLiteCatalogError(message: "SQLite has no “\(target.name)” to write out.")
    }
}
