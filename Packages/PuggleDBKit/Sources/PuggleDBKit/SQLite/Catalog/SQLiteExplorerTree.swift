import Foundation

/// Every kind of node in SQLite's explorer tree. A node's `kind` is one of these raw values, which pick its menu. A
/// virtual table, a shadow table and one of SQLite's own tables are "table" nodes (their `values["traits"]` say which:
/// `SQLiteExplorerTree.traits(of:)`); the shared menus rely on "database", "table", "view" and "column", and treat
/// "foreignKey" and "checkConstraint" as constraints of the table they belong to.
public enum SQLiteExplorerKind: String, Hashable, Sendable, Codable, CaseIterable {
    /// `main`, `temp` or an attached database.
    case database
    /// A database's folders.
    case tables, views, virtualTables, indexes, triggers, systemTables
    case table, view
    /// A table's or view's folders, and a virtual table's shadow tables.
    case columns, foreignKeys, checks, shadowTables
    case column, index, trigger, foreignKey, checkConstraint

    /// Whether nodes of this kind hold other nodes by kind alone (folders), rather than standing for something.
    public var isFolder: Bool {
        switch self {
        case .tables, .views, .virtualTables, .indexes, .triggers, .systemTables, .columns, .foreignKeys, .checks, .shadowTables: true
        default: false
        }
    }

    /// A folder's title: "Virtual Tables", "Foreign Keys".
    public var title: String {
        switch self {
        case .tables: "Tables"
        case .views: "Views"
        case .virtualTables: "Virtual Tables"
        case .indexes: "Indexes"
        case .triggers: "Triggers"
        case .systemTables: "System Tables"
        case .columns: "Columns"
        case .foreignKeys: "Foreign Keys"
        case .checks: "Checks"
        case .shadowTables: "Shadow Tables"
        default: rawValue
        }
    }
}

/// SQLite's explorer tree: the connection's databases (`main`, `temp` and attached ones), each with its tables, views,
/// virtual tables (their shadow tables inside them), indexes, triggers and, when it has them, SQLite's own tables; a
/// table with its columns, indexes, foreign keys, checks and triggers. Children are read when a node expands, from the
/// database's `sqlite_schema` and the table-valued PRAGMAs; search runs across every database.
///
/// Node ids are paths whose every ancestor's id is a prefix of them at a "/"
/// (`database:main/tables/table:orders/columns/column:id`), so a search result is revealed by expanding its ancestors.
public struct SQLiteExplorerTree: RelationalExplorerTree {
    public init() {}

    var reader: SQLiteCatalogReader { SQLiteCatalogReader() }

    /// The databases: `main` first, `temp`, then attached ones in the order they were attached.
    public func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        try await session.databases().map { SQLiteExplorerNodes.database($0.name, size: $0.sizeBytes) }
    }

    public func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        guard let kind = SQLiteExplorerKind(rawValue: node.kind), let database = node.database else { return [] }
        switch kind {
        case .database:
            let schema = try await SQLiteSchemaObjects.read(database, session: session)
            var kinds: [SQLiteExplorerKind] = [.tables, .views]
            if schema.tables.contains(where: \.isVirtual) { kinds.append(.virtualTables) }
            kinds += [.indexes, .triggers]
            if schema.tables.contains(where: \.isSystem) { kinds.append(.systemTables) }
            return kinds.map { SQLiteExplorerNodes.folder($0, under: node) }
        case .tables, .virtualTables, .systemTables, .shadowTables:
            return try await tables(under: node, kind: kind, database: database, session: session)
        case .views:
            let schema = try await SQLiteSchemaObjects.read(database, session: session)
            return Self.sorted(schema.views).map { SQLiteExplorerNodes.object($0, in: schema, under: node) }
        case .indexes:
            return try await indexes(under: node, database: database, session: session)
        case .triggers:
            let schema = try await SQLiteSchemaObjects.read(database, session: session)
            let triggers = node.object.map { schema.triggers(on: $0.name) } ?? schema.entries.filter { $0.type == "trigger" }
            return Self.sorted(triggers).map { SQLiteExplorerNodes.trigger($0, database: database, under: node, showsTable: node.object == nil) }
        case .table:
            let traits = Self.traits(of: node)
            if traits.contains(.virtual) {
                let schema = try await SQLiteSchemaObjects.read(database, session: session)
                let shadows = schema.shadowTables(of: node.title)
                return [SQLiteExplorerNodes.folder(.columns, under: node)] + (shadows.isEmpty ? [] : [SQLiteExplorerNodes.folder(.shadowTables, under: node)])
            }
            return [.columns, .indexes, .foreignKeys, .checks, .triggers].map { SQLiteExplorerNodes.folder($0, under: node) }
        case .view:
            return [SQLiteExplorerNodes.folder(.columns, under: node), SQLiteExplorerNodes.folder(.triggers, under: node)]
        case .columns:
            guard let object = node.object else { return [] }
            let columns = try await reader.columns(of: object, session: session)
            return columns.map { SQLiteExplorerNodes.column($0, under: node) }
        case .foreignKeys, .checks:
            guard let object = node.object else { return [] }
            let constraints = try await constraints(of: object, session: session)
            return constraints.filter { $0.kind == (kind == .checks ? .check : .foreignKey) }.map { SQLiteExplorerNodes.constraint($0, of: object, under: node) }
        default:
            return []
        }
    }

    /// Tables, views, indexes, triggers and columns whose names contain `text` (`*` and `%` stand for any run, ASCII
    /// letters' case ignored), in every database, with the ids the tree gives them.
    public func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] {
        let pattern = SQLiteNamePattern(text)
        guard !pattern.isEmpty, limit > 0 else { return [] }
        var found: [RelationalExplorerNode] = []
        for database in try await session.databases() {
            let schema = try await SQLiteSchemaObjects.read(database.name, session: session)
            let databaseNode = SQLiteExplorerNodes.database(database.name, size: database.sizeBytes)
            for entry in Self.sorted(schema.entries) where pattern.matches(entry.name) {
                guard found.count < limit else { return found }
                if let node = SQLiteExplorerNodes.revealed(entry, in: schema, databaseNode: databaseNode) { found.append(node) }
            }
            guard found.count < limit else { return found }
            let sql = "SELECT m.name, p.cid, p.name, p.type, p.\"notnull\", p.dflt_value, p.pk, p.hidden FROM " + SQLiteNames.quoted(database.name)
                + ".sqlite_schema AS m, pragma_table_xinfo(m.name, ?1) AS p WHERE m.type IN ('table', 'view') AND p.name LIKE ?2 ESCAPE '\\' "
                + "ORDER BY m.name, p.cid LIMIT ?3"
            let rows = try await session.query(sql, parameters: [RelationalParameter(value: database.name), RelationalParameter(value: pattern.like),
                                                                 RelationalParameter(value: String(limit - found.count))], in: database.name).rows
            for row in rows {
                guard let table = row.first ?? nil, let entry = schema.entry(table), let tableNode = SQLiteExplorerNodes.revealed(entry, in: schema, databaseNode: databaseNode),
                      let position = row[1].flatMap({ Int($0) }),
                      let column = SQLiteCatalogReader.column(Array(row.dropFirst()), position: position + 1, definition: nil, foreignKeys: [], schema: database.name)
                else { continue }
                guard found.count < limit else { return found }
                found.append(SQLiteExplorerNodes.column(column, under: SQLiteExplorerNodes.folder(.columns, under: tableNode)))
            }
        }
        return found
    }

    // MARK: Reading

    /// A folder's tables: a database's tables (without virtual, shadow and SQLite's own), its virtual tables, its own
    /// tables, or a virtual table's shadow tables.
    func tables(under node: RelationalExplorerNode, kind: SQLiteExplorerKind, database: String, session: any RelationalSession) async throws
        -> [RelationalExplorerNode] {
        let schema = try await SQLiteSchemaObjects.read(database, session: session)
        let counts = try await reader.statRowCounts(schema, session: session)
        let entries: [SQLiteSchemaObjects.Entry] = switch kind {
        case .virtualTables: schema.tables.filter(\.isVirtual)
        case .systemTables: schema.tables.filter { $0.isSystem && !$0.isVirtual }
        case .shadowTables: node.object.map { schema.shadowTables(of: $0.name) } ?? []
        default: schema.tables.filter { !$0.isVirtual && !$0.isSystem && schema.shadowOwner(of: $0.name) == nil }
        }
        return Self.sorted(entries).map { SQLiteExplorerNodes.object($0, in: schema, under: node, rows: counts[SQLiteNames.folded($0.name)]) }
    }

    /// A database's indexes (with their tables), or a table's (with their keys).
    func indexes(under node: RelationalExplorerNode, database: String, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        let schema = try await SQLiteSchemaObjects.read(database, session: session)
        guard let object = node.object else {
            return Self.sorted(schema.entries.filter { $0.type == "index" }).map { SQLiteExplorerNodes.index(entry: $0, database: database, under: node) }
        }
        guard let entry = schema.entry(object.name, types: ["table"]) else { return [] }
        let indexes = try await reader.indexes(of: entry, in: schema, constraints: [], session: session)
        return indexes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { SQLiteExplorerNodes.index($0, of: object, under: node) }
    }

    /// A table's keys, checks and foreign keys.
    func constraints(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalConstraint] {
        let schema = try await SQLiteSchemaObjects.read(object.database, session: session)
        guard let entry = schema.entry(object.name, types: ["table"]), !entry.isVirtual else { return [] }
        let columns = try await reader.columns(of: entry, in: schema, session: session)
        let keys = try await reader.foreignKeyRows(of: entry.name, schema: schema.schema, session: session)
        return SQLiteCatalogConstraints.constraints(definition: entry.sql.flatMap { SQLiteTableDefinition(sql: $0) }, columns: columns, foreignKeys: keys,
                                                    schema: schema.schema)
    }

    static func sorted(_ entries: [SQLiteSchemaObjects.Entry]) -> [SQLiteSchemaObjects.Entry] {
        entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: Paths

    /// The ids of a node's ancestors, from the top of the tree down: every prefix of its id that ends before a "/".
    public static func ancestorIDs(of id: String) -> [String] {
        var ancestors: [String] = []
        var index = id.startIndex
        while let slash = id[index...].firstIndex(of: "/") {
            ancestors.append(String(id[..<slash]))
            index = id.index(after: slash)
        }
        return ancestors
    }

    /// A table's traits, from its node (`values["traits"]`): virtual, shadow, SQLite's own.
    public static func traits(of node: RelationalExplorerNode) -> RelationalObjectTraits {
        RelationalObjectTraits(rawValue: node.values["traits"].flatMap(UInt32.init) ?? 0)
    }
}

/// Builds SQLite's explorer nodes: their ids, titles, symbols, details and badges.
///
/// An id is the path of its ancestors' components and its own, joined by "/". A folder's component is its kind
/// ("tables"); an item's is its kind, a colon and its name ("table:orders"), with "%", "/", ":", "." and every scalar
/// past ASCII percent-escaped so the path reads back unambiguously.
enum SQLiteExplorerNodes {
    static func escape(_ name: String) -> String {
        var escaped = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            guard !scalar.isASCII || ["%", "/", ":", "."].contains(scalar) else {
                escaped.append(scalar)
                continue
            }
            for byte in String(scalar).utf8 { escaped.append(contentsOf: String(format: "%%%02X", byte).unicodeScalars) }
        }
        return String(escaped)
    }

    static func folder(_ kind: SQLiteExplorerKind, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        RelationalExplorerNode(id: parent.id + "/" + kind.rawValue, kind: kind.rawValue, title: kind.title, symbol: "folder", isExpandable: true,
                               database: parent.database, object: parent.object)
    }

    static func item(_ kind: SQLiteExplorerKind, _ name: String, under parent: RelationalExplorerNode, title: String? = nil, detail: String? = nil,
                     symbol: String, badges: [RelationalExplorerBadge] = [], isExpandable: Bool = false, object: RelationalObjectRef? = nil,
                     target: RelationalDefinitionTarget? = nil, values: [String: String] = [:]) -> RelationalExplorerNode {
        RelationalExplorerNode(id: parent.id + "/" + kind.rawValue + ":" + escape(name), kind: kind.rawValue, title: title ?? name, detail: detail, symbol: symbol,
                               badges: badges, isExpandable: isExpandable, database: parent.database, object: object ?? parent.object, target: target,
                               values: values.merging(["name": name]) { mine, _ in mine })
    }

    /// A database's node at the top of the tree; its size as its detail.
    static func database(_ name: String, size: Int64?) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if name == "temp" { badges.append(RelationalExplorerBadge("Temporary")) } else if name != "main" { badges.append(RelationalExplorerBadge("Attached", style: .info)) }
        let detail = size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return RelationalExplorerNode(id: "database:" + escape(name), kind: SQLiteExplorerKind.database.rawValue, title: name, detail: detail,
                                      symbol: name == "temp" ? "clock.arrow.circlepath" : "cylinder", badges: badges, isExpandable: true, database: name,
                                      target: .other(kind: SQLiteExplorerKind.database.rawValue, database: name, schema: nil, name: name, parent: nil),
                                      values: ["name": name])
    }

    /// A table's or view's node under a folder: rows found by ANALYZE as its detail; WITHOUT ROWID, STRICT, a virtual
    /// table's module, Shadow and System as badges.
    static func object(_ entry: SQLiteSchemaObjects.Entry, in schema: SQLiteSchemaObjects, under parent: RelationalExplorerNode, rows: Int64? = nil)
        -> RelationalExplorerNode {
        let relational = SQLiteCatalogReader().object(entry, in: schema, rows: rows)
        let isView = entry.type == "view"
        var badges: [RelationalExplorerBadge] = []
        var values = ["traits": String(relational.traits.rawValue)]
        if let virtual = SQLiteSchemaObjects.virtualTable(entry.sql) {
            badges.append(RelationalExplorerBadge(virtual.module, style: .info))
            values["module"] = virtual.module
        } else if !isView {
            let options = SQLiteSchemaObjects.tableOptions(entry.sql)
            if options.withoutRowID { badges.append(RelationalExplorerBadge("WITHOUT ROWID")) }
            if options.isStrict { badges.append(RelationalExplorerBadge("STRICT")) }
        }
        if relational.traits.contains(.shadow) { badges.append(RelationalExplorerBadge("Shadow")) }
        let detail = rows.map { "~" + $0.formatted() + ($0 == 1 ? " row" : " rows") }
        let symbol = isView ? "eye" : relational.traits.contains(.virtual) ? "doc.text.magnifyingglass" : relational.traits.contains(.system) ? "gearshape" : "tablecells"
        return item(isView ? .view : .table, entry.name, under: parent, detail: detail, symbol: symbol, badges: badges, isExpandable: true,
                    object: relational.ref, target: .object(relational.ref, relational.kind), values: values)
    }

    /// The node a search finds for an object, under the folders the tree shows it in: a table, view, index or trigger.
    static func revealed(_ entry: SQLiteSchemaObjects.Entry, in schema: SQLiteSchemaObjects, databaseNode: RelationalExplorerNode) -> RelationalExplorerNode? {
        switch entry.type {
        case "table":
            if let owner = schema.shadowOwner(of: entry.name), let ownerEntry = schema.entry(owner, types: ["table"]),
               let ownerNode = revealed(ownerEntry, in: schema, databaseNode: databaseNode) {
                return object(entry, in: schema, under: folder(.shadowTables, under: ownerNode))
            }
            let kind: SQLiteExplorerKind = entry.isVirtual ? .virtualTables : entry.isSystem ? .systemTables : .tables
            return object(entry, in: schema, under: folder(kind, under: databaseNode))
        case "view":
            return object(entry, in: schema, under: folder(.views, under: databaseNode))
        case "index", "trigger":
            guard let owner = schema.entry(entry.table), let ownerNode = revealed(owner, in: schema, databaseNode: databaseNode) else { return nil }
            if entry.type == "trigger" { return trigger(entry, database: schema.schema, under: folder(.triggers, under: ownerNode), showsTable: false) }
            return index(entry: entry, database: schema.schema, under: folder(.indexes, under: ownerNode))
        default:
            return nil
        }
    }

    /// An index's node in a database's Indexes folder (its table as its detail) or a table's (from its statement).
    static func index(entry: SQLiteSchemaObjects.Entry, database: String, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        let table = RelationalObjectRef(database: database, schema: "", name: entry.table)
        let parts = entry.sql.flatMap(SQLiteIndexStatement.parts)
        var words: [String] = []
        if parts?.isUnique == true || entry.sql == nil { words.append("Unique") }
        if parent.object == nil { words.append("on " + entry.table) }
        if let parts { words.append(parts.keys.joined(separator: ", ")) }
        if parts?.predicate != nil { words.append("Partial") }
        return item(.index, entry.name, under: parent, detail: words.joined(separator: " · "), symbol: "list.number", object: table,
                    target: .index(table, entry.name))
    }

    /// An index's node in a table's Indexes folder: Primary, Unique and Partial, and its keys, as its detail.
    static func index(_ index: RelationalIndex, of table: RelationalObjectRef, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var words: [String] = []
        if index.isPrimary { words.append("Primary") } else if index.isUnique { words.append("Unique") }
        words.append(index.keys.map { key in (key.isExpression ? "(" + key.column + ")" : key.column) + (key.isDescending ? " DESC" : "") }.joined(separator: ", "))
        if index.predicate != nil { words.append("Partial") }
        return item(.index, index.name, under: parent, detail: words.joined(separator: " · "), symbol: "list.number", object: table, target: .index(table, index.name))
    }

    /// A trigger's node: when it fires as its detail (and its table's name in a database's Triggers folder).
    static func trigger(_ entry: SQLiteSchemaObjects.Entry, database: String, under parent: RelationalExplorerNode, showsTable: Bool) -> RelationalExplorerNode {
        let table = RelationalObjectRef(database: database, schema: "", name: entry.table)
        let timing = entry.sql.map(SQLiteSchemaObjects.triggerTiming)
        var detail = timing.map { ([$0.timing] + [$0.events.joined(separator: ", ")]).joined(separator: " ") }
        if showsTable { detail = (detail.map { $0 + " " } ?? "") + "on " + entry.table }
        return item(.trigger, entry.name, under: parent, detail: detail, symbol: "bolt", object: table, target: .trigger(table, entry.name))
    }

    /// A column's node: "PK, INTEGER, not null", and what makes it generated or hidden.
    static func column(_ column: RelationalColumnInfo, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        var parts: [String] = []
        let keys = [column.isPrimaryKey ? "PK" : nil, column.references != nil ? "FK" : nil].compactMap { $0 }
        if !keys.isEmpty { parts.append(keys.joined(separator: ", ")) }
        if !column.type.name.isEmpty { parts.append(column.type.name) }
        parts.append(column.isNullable ? "null" : "not null")
        if column.computedExpression != nil { parts.append(column.isPersisted ? "stored" : "generated") }
        if column.isHidden { parts.append("hidden") }
        return item(.column, column.name, under: parent, detail: parts.joined(separator: ", "), symbol: symbol(column.type.category),
                    values: ["type": column.type.name])
    }

    /// A foreign key's or check's node, named as the structure tab names it.
    static func constraint(_ constraint: RelationalConstraint, of table: RelationalObjectRef, under parent: RelationalExplorerNode) -> RelationalExplorerNode {
        let isCheck = constraint.kind == .check
        let kind: SQLiteExplorerKind = isCheck ? .checkConstraint : .foreignKey
        var detail: String?
        if isCheck {
            detail = constraint.name.hasPrefix("CHECK (") ? nil : constraint.definition
        } else if let target = constraint.foreignKey, !constraint.name.hasPrefix("FOREIGN KEY (") {
            detail = "(" + constraint.columns.joined(separator: ", ") + ") → " + target.table.name + " (" + target.columns.joined(separator: ", ") + ")"
        }
        return item(kind, constraint.name, under: parent, detail: detail, symbol: isCheck ? "checkmark.shield" : "key", object: table,
                    target: .other(kind: kind.rawValue, database: table.database, schema: nil, name: constraint.name, parent: table))
    }

    /// A column's symbol, from its type's category.
    static func symbol(_ category: RelationalValueCategory) -> String {
        switch category {
        case .boolean: "checkmark.square"
        case .integer, .decimal, .floatingPoint: "number"
        case .text: "textformat"
        case .binary: "doc"
        case .json: "curlybraces"
        case .date: "calendar"
        case .time: "clock"
        case .timestamp: "calendar.badge.clock"
        default: "circle.dashed"
        }
    }
}

/// A name pattern from a search field: what's typed, with `*` and `%` for any run, matched anywhere in a name with
/// ASCII letters' case ignored (as SQLite's LIKE matches).
struct SQLiteNamePattern: Sendable {
    /// The runs of literal text between wildcards, folded.
    let parts: [String]

    init(_ text: String) {
        parts = text.split { $0 == "*" || $0 == "%" }.map { SQLiteNames.folded(String($0)) }
    }

    var isEmpty: Bool { parts.isEmpty }

    func matches(_ name: String) -> Bool {
        var rest = Substring(SQLiteNames.folded(name))
        for part in parts {
            guard let found = rest.range(of: part, options: .literal) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }

    /// The pattern for LIKE … ESCAPE '\'.
    var like: String {
        "%" + parts.map { part in
            part.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        }.joined(separator: "%") + "%"
    }
}
