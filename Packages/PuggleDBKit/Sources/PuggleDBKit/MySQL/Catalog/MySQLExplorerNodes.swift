import Foundation

/// Builds MySQL’s explorer nodes: their ids, titles, symbols, details and badges.
///
/// An id is the path of its ancestors’ components and its own, joined by "/". A folder’s component is its kind
/// (“tables”); an item’s is its kind, a colon and its name’s parts (“table:orders”, “user:jane.%25”), with “%”, “/”,
/// “:” and “.” in names percent-escaped so the path reads back unambiguously. Every ancestor’s id is a prefix of a
/// node’s, so a search result is revealed by expanding its ancestors.
enum MySQLExplorerNodes {
    // MARK: Ids

    /// A name made safe for an id’s component: `%`, `/`, `:`, `.` and every scalar past ASCII as its UTF-8 bytes
    /// (`%2F`, `%C3%A9`). Ids are compared as Swift compares text, which takes canonically equivalent names (`é`, and `e`
    /// with U+0301) for one, while MySQL keeps both: in ASCII they stay two.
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

    static func id(_ parent: String?, _ component: String) -> String {
        guard let parent, !parent.isEmpty else { return component }
        return parent + "/" + component
    }

    // MARK: Nodes

    /// A folder under `parent` (nil for a root), with its parent’s database and object.
    static func folder(_ kind: MySQLExplorerKind, under parent: RelationalExplorerNode?, title: String? = nil, detail: String? = nil,
                       badges: [RelationalExplorerBadge] = [], isExpandable: Bool = true, isDimmed: Bool = false, values: [String: String] = [:])
        -> RelationalExplorerNode {
        RelationalExplorerNode(id: id(parent?.id, kind.rawValue), kind: kind.rawValue, title: title ?? kind.title, detail: detail, symbol: folderSymbol(kind),
                               badges: badges, isExpandable: isExpandable, isDimmed: isDimmed, database: parent?.database, object: parent?.object,
                               values: values)
    }

    /// An item under `parent`, named by `parts` in its id.
    static func item(_ kind: MySQLExplorerKind, _ parts: [String], under parent: RelationalExplorerNode, title: String, detail: String? = nil,
                     symbol: String? = nil, badges: [RelationalExplorerBadge] = [], isExpandable: Bool = false, isDimmed: Bool = false,
                     database: String? = nil, object: RelationalObjectRef? = nil, target: RelationalDefinitionTarget? = nil,
                     values: [String: String] = [:]) -> RelationalExplorerNode {
        let component = kind.rawValue + ":" + parts.map(escape).joined(separator: ".")
        return RelationalExplorerNode(id: id(parent.id, component), kind: kind.rawValue, title: title, detail: detail, symbol: symbol ?? itemSymbol(kind),
                                      badges: badges, isExpandable: isExpandable, isDimmed: isDimmed, database: database ?? parent.database,
                                      object: object ?? parent.object, target: target, values: values)
    }

    // MARK: Anchors

    /// The Databases folder at the top of the tree.
    static var databasesFolder: RelationalExplorerNode { folder(.databases, under: nil) }

    /// A database’s node, under Databases (or System Databases when it’s the system’s and every database shows).
    static func database(_ name: String, system: Bool, showsAllDatabases: Bool, characterSet: String? = nil, collation: String? = nil) -> RelationalExplorerNode {
        let databases = databasesFolder
        let parent = system && showsAllDatabases ? folder(.systemDatabases, under: databases) : databases
        var values = ["name": name]
        if let characterSet { values["character_set"] = characterSet }
        if let collation { values["collation"] = collation }
        return item(.database, [name], under: parent, title: name, detail: collation, isExpandable: true, database: name,
                    target: .other(kind: MySQLExplorerKind.database.rawValue, database: name, schema: nil, name: name, parent: nil), values: values)
    }

    /// A table’s or view’s node in its database’s Tables or Views folder, or a MariaDB sequence’s in its Sequences folder
    /// (a leaf, since it has no columns of its own).
    static func object(_ object: RelationalObject, under databaseNode: RelationalExplorerNode, engine: String? = nil) -> RelationalExplorerNode {
        if object.kind == .sequence { return sequence(object, under: databaseNode) }
        let isView = object.kind == .view
        let folderNode = folder(isView ? .views : .tables, under: databaseNode)
        var badges: [RelationalExplorerBadge] = []
        if let engine, engine.caseInsensitiveCompare("InnoDB") != .orderedSame, !isView { badges.append(RelationalExplorerBadge(engine)) }
        if object.traits.contains(.partitioned) { badges.append(RelationalExplorerBadge("Partitioned")) }
        if object.traits.contains(.temporal) { badges.append(RelationalExplorerBadge("System-versioned", style: .info)) }
        var values = ["name": object.ref.name, "traits": String(object.traits.rawValue)]
        if let engine { values["engine"] = engine }
        let detail = isView ? nil : object.estimatedRows >= 0 ? "~" + (MySQLCatalogText.rows(object.estimatedRows) ?? "") : nil
        return item(isView ? .view : .table, [object.ref.name], under: folderNode, title: object.ref.name, detail: detail, badges: badges, isExpandable: true,
                    database: object.ref.database, object: object.ref, target: .object(object.ref, object.kind), values: values)
    }

    /// A MariaDB sequence’s node in its database’s Sequences folder.
    static func sequence(_ object: RelationalObject, under databaseNode: RelationalExplorerNode) -> RelationalExplorerNode {
        item(.sequence, [object.ref.name], under: folder(.sequences, under: databaseNode), title: object.ref.name, database: object.ref.database,
             object: object.ref, target: .object(object.ref, .sequence), values: ["name": object.ref.name, "traits": String(object.traits.rawValue)])
    }

    // MARK: Words and symbols

    /// A folder’s symbol: a plain folder, but for the server’s top folders.
    static func folderSymbol(_ kind: MySQLExplorerKind) -> String {
        switch kind {
        case .databases: "cylinder.split.1x2"
        case .users: "person.2"
        case .roles: "person.2.badge.key"
        case .cluster: "server.rack"
        default: "folder"
        }
    }

    /// An item’s symbol.
    static func itemSymbol(_ kind: MySQLExplorerKind) -> String {
        switch kind {
        case .database: "cylinder"
        case .table: "tablecells"
        case .view: "eye"
        case .column: "circle.dashed"
        case .index: "list.number"
        case .foreignKey: "key"
        case .checkConstraint: "checkmark.shield"
        case .trigger: "bolt"
        case .partition, .subpartition: "square.split.2x2"
        case .storedProcedure: "gearshape"
        case .function: "function"
        case .parameter: "arrow.right.circle"
        case .returnValue: "arrow.uturn.left.circle"
        case .event: "calendar.badge.clock"
        case .sequence: "number.circle"
        case .user: "person"
        case .role: "person.2"
        case .cluster: "server.rack"
        case .instance: "cpu"
        default: "circle"
        }
    }

    /// A column’s symbol, from its type’s category.
    static func symbol(_ category: RelationalValueCategory) -> String {
        switch category {
        case .boolean: "checkmark.square"
        case .integer, .decimal, .floatingPoint, .money, .bitString: "number"
        case .text: "textformat"
        case .binary: "doc"
        case .json: "curlybraces"
        case .date: "calendar"
        case .time: "clock"
        case .timestamp, .timestampWithTimeZone: "calendar.badge.clock"
        case .enumeration: "list.bullet"
        case .spatial: "globe"
        case .vector: "arrow.up.right"
        default: "circle.dashed"
        }
    }

    /// A column’s detail as the tree shows it: “PK, bigint unsigned, not null, auto_increment”, “FK, int, null”,
    /// “varchar(90), null, virtual”.
    static func columnDetail(_ column: RelationalColumnInfo, facts: MySQLColumnFacts, isForeignKey: Bool) -> String {
        var parts: [String] = []
        let keys = [column.isPrimaryKey ? "PK" : nil, isForeignKey ? "FK" : nil].compactMap { $0 }
        if !keys.isEmpty { parts.append(keys.joined(separator: ", ")) }
        parts.append(column.type.name)
        parts.append(column.isNullable ? "null" : "not null")
        if facts.isAutoIncrement { parts.append("auto_increment") }
        if let generation = facts.generation { parts.append(generation.rawValue.lowercased()) }
        return parts.joined(separator: ", ")
    }

    /// An index’s detail: “Primary”, “Unique”, “Full-text”, “Spatial”, “Hash”, or the columns for a plain one.
    static func indexDetail(_ facts: MySQLIndexFacts) -> String {
        var words: [String] = []
        if facts.isPrimary {
            words.append("Primary")
        } else if facts.isFullText {
            words.append("Full-text")
        } else if facts.isSpatial {
            words.append("Spatial")
        } else if facts.isUnique {
            words.append("Unique")
        }
        if facts.type == "HASH" { words.append("Hash") }
        let parts = facts.parts.map { part -> String in
            var text = part.expression.map { "(" + $0 + ")" } ?? part.column ?? ""
            if let prefix = part.prefixLength { text += "(\(prefix))" }
            if part.isDescending { text += " DESC" }
            return text
        }.joined(separator: ", ")
        return (words + [parts]).filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
