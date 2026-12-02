import AppKit
import PuggleDBKit

/// What a row of the explorer holds for a transfer: tables and views chosen one by one, everything in a Tables or
/// Views folder, a schema's tables, or a database's.
enum RelationalTransferItems: Hashable {
    /// Tables and views, as chosen.
    case objects([RelationalObjectRef])
    /// A Tables or Views folder's objects: a database's, or a schema's when objects are grouped by schema.
    case folder(database: String, schema: String?, kinds: Set<RelationalObjectKind>)
    /// A schema's tables.
    case schema(database: String, name: String)
    /// A database's tables.
    case database(String)

    /// The kinds of object a table copy or an export takes from a row: tables, and views chosen on their own.
    static let tableKinds: Set<RelationalObjectKind> = [.table, .partitionedTable]
    static let viewKinds: Set<RelationalObjectKind> = [.view, .materializedView]
    static let rowKinds: Set<RelationalObjectKind> = [.table, .partitionedTable, .view, .materializedView, .foreignTable, .externalTable]

    /// The database it's in.
    var database: String? {
        switch self {
        case .objects(let refs): refs.first?.database
        case .folder(let database, _, _), .schema(let database, _), .database(let database): database
        }
    }

    /// The schema it's in, when it's in one (a MySQL table's empty schema isn't one).
    var schema: String? {
        switch self {
        case .objects(let refs): Set(refs.map(\.schema)).count == 1 ? refs.first.flatMap { $0.schema.isEmpty ? nil : $0.schema } : nil
        case .folder(_, let schema, _): schema
        case .schema(_, let name): name
        case .database: nil
        }
    }

    /// What a node of the explorer holds: a table or view (by its definition target, or as a table or view node with an
    /// object), a Tables or Views folder, a schema, a database; nil for anything else (a column, a login, a folder of
    /// routines).
    static func of(_ node: RelationalExplorerNode) -> RelationalTransferItems? {
        if case .object(let ref, let kind)? = node.target, rowKinds.contains(kind) { return .objects([ref]) }
        if ["table", "view"].contains(node.kind), let ref = node.object, node.target == nil { return .objects([ref]) }
        guard let database = node.database ?? (node.kind == "database" ? node.title : nil) else { return nil }
        switch node.kind {
        case "tables": return .folder(database: database, schema: node.values["schema_group"], kinds: tableKinds)
        case "views": return .folder(database: database, schema: node.values["schema_group"], kinds: viewKinds)
        case "schema":
            if case .schema(let schemaDatabase, let name)? = node.target { return .schema(database: schemaDatabase, name: name) }
            return .schema(database: database, name: node.values["name"] ?? node.title)
        case "database": return .database(database)
        default: return nil
        }
    }

    /// The tables and views the explorer has listed for it, without asking the server: the objects themselves, or a
    /// folder's children it has read; nil when they'd have to be read.
    @MainActor
    func listed(for node: RelationalExplorerNode?, on connection: RelationalOpenConnection) -> [RelationalObjectRef]? {
        switch self {
        case .objects(let refs): return refs
        case .folder(_, _, let kinds):
            guard let node, let children = connection.explorerChildren[node.id] else { return nil }
            return children.compactMap { child in
                if case .object(let ref, let kind)? = child.target, kinds.contains(kind) { return ref }
                return nil
            }
        case .schema, .database: return nil
        }
    }

    /// The tables and views it holds, read from the catalog when they aren't chosen one by one: a folder's objects of its
    /// kinds, a schema's or a database's tables, the system's left out. Throws the server's error.
    func objects(on session: any RelationalSession) async throws -> [RelationalObjectRef] {
        let catalog = session.dialect.catalog
        switch self {
        case .objects(let refs):
            return refs
        case .folder(let database, let schema, let kinds):
            let objects = if let schema {
                try await catalog.objects(in: schema, database: database, session: session)
            } else {
                try await catalog.allObjects(in: database, session: session)
            }
            let system = try await Self.systemSchemas(in: database, session: session)
            return objects.filter { kinds.contains($0.kind) && !$0.traits.contains(.system) && (schema != nil || !system.contains($0.ref.schema)) }
                .map(\.ref)
        case .schema(let database, let name):
            return try await catalog.objects(in: name, database: database, session: session)
                .filter { Self.tableKinds.contains($0.kind) && !$0.traits.contains(.system) }.map(\.ref)
        case .database(let database):
            let system = try await Self.systemSchemas(in: database, session: session)
            return try await catalog.allObjects(in: database, session: session)
                .filter { Self.tableKinds.contains($0.kind) && !$0.traits.contains(.system) && !system.contains($0.ref.schema) }.map(\.ref)
        }
    }

    /// A database's system schemas (`sys`, `INFORMATION_SCHEMA`), whose objects transfers leave out.
    static func systemSchemas(in database: String, session: any RelationalSession) async throws -> Set<String> {
        guard session.dialect.capabilities.contains(.schemas) else { return [] }
        return Set(try await session.dialect.catalog.schemas(in: database, session: session).filter(\.isSystem).map(\.name))
    }
}

// MARK: What's selected

extension RelationalWindowController {
    /// The explorer's rows a transfer acts on: each of them when several are selected, else the one.
    var transferSelections: [RelationalTreeSelection] {
        if workspace.treeSelections.count > 1 { return workspace.treeSelections }
        return workspace.treeSelection.map { [$0] } ?? []
    }

    /// Whether the keyboard is in the explorer: then a transfer acts on its selection rather than on the selected tab.
    var explorerHasKeyboard: Bool {
        guard explorer.isViewLoaded, let responder = window?.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: explorer.view)
    }

    /// The selected tab when a transfer acts on it rather than on the explorer's selection: the keyboard isn't in the
    /// explorer (or nothing is selected there), and its connection is connected.
    var focusedTransferTab: RelationalTab? {
        guard let tab = workspace.selectedTab, tab.connection.session != nil, !explorerHasKeyboard || workspace.treeSelection == nil else { return nil }
        return tab
    }

    /// A selection's connection, once connected.
    func transferConnection(for selection: RelationalTreeSelection?) -> RelationalOpenConnection? {
        guard let selection, let connection = workspace.connection(selection.connectionID), connection.session != nil else { return nil }
        return connection
    }

    /// A selection's connection when it's connected and may be written to.
    func writableTransferConnection(for selection: RelationalTreeSelection?) -> RelationalOpenConnection? {
        guard let connection = transferConnection(for: selection), !connection.isReadOnly else { return nil }
        return connection
    }

    /// What the selected rows hold, on the connection they're on: tables and views chosen (several rows' together, when
    /// they're all tables or views of one connection), or what one row holds. Nil when nothing transferable is
    /// selected.
    var selectedTransferItems: (connection: RelationalOpenConnection, items: RelationalTransferItems, node: RelationalExplorerNode?)? {
        let selections = transferSelections
        guard let first = selections.first, let connection = transferConnection(for: first) else { return nil }
        if selections.count > 1 {
            var refs: [RelationalObjectRef] = []
            for selection in selections where selection.connectionID == connection.id {
                guard let node = selection.node, case .objects(let found)? = RelationalTransferItems.of(node) else { continue }
                for ref in found where !refs.contains(ref) { refs.append(ref) }
            }
            return refs.isEmpty ? nil : (connection, .objects(refs), nil)
        }
        guard let node = first.node, let items = RelationalTransferItems.of(node) else { return nil }
        return (connection, items, node)
    }

    /// The database a selection is in (or is); the connection's own for the connection itself.
    func transferDatabase(for selection: RelationalTreeSelection?, on connection: RelationalOpenConnection) -> String {
        if let node = selection?.node, let items = RelationalTransferItems.of(node), let database = items.database { return database }
        if let database = selection?.database { return database }
        return connection.initialDatabase
    }

    /// The schema a selection is in (or is), when it's in one.
    func transferSchema(for selection: RelationalTreeSelection?) -> String? {
        guard let node = selection?.node else { return nil }
        if let schema = RelationalTransferItems.of(node)?.schema { return schema }
        if let schema = node.values["schema_group"] { return schema }
        return node.object?.schema
    }

    /// What the selected rows stand for that a script can be written for: tables, views, sequences, synonyms, routines
    /// and schemas, each once.
    var selectedScriptTargets: [RelationalDefinitionTarget] {
        var targets: [RelationalDefinitionTarget] = []
        for selection in transferSelections {
            guard let target = selection.target else { continue }
            switch target {
            case .object, .routine, .schema:
                if !targets.contains(target) { targets.append(target) }
            case .index, .trigger, .other:
                continue
            }
        }
        return targets
    }
}
