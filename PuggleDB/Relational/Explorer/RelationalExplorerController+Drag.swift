import AppKit
import PuggleDBKit
import UniformTypeIdentifiers

extension NSPasteboard.PasteboardType {
    /// Explorer nodes dragged out of a SQL window's explorer (`RelationalExplorerDrag`).
    static let relationalExplorerObjects = NSPasteboard.PasteboardType("com.pugglesoft.puggledb.explorer-object")
}

/// A node dragged out of a SQL window's explorer: which connection it's on and what it stands for, so a drop elsewhere
/// in PuggleDB knows it (tables dropped on a database copy them). Text editors get its name instead.
nonisolated struct RelationalExplorerDrag: Codable, Equatable, Sendable {
    var connectionID: ConnectionProfile.ID
    var kind: String
    var title: String
    var database: String?
    var object: RelationalObjectRef?
    var target: RelationalDefinitionTarget?

    init(connectionID: ConnectionProfile.ID, node: RelationalExplorerNode) {
        self.connectionID = connectionID
        kind = node.kind
        title = node.title
        database = node.database
        object = node.object
        target = node.target
    }

    var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    init?(data: Data) {
        guard let decoded = try? JSONDecoder().decode(RelationalExplorerDrag.self, from: data) else { return nil }
        self = decoded
    }

    /// The table or view it is, when it's one whose rows can be copied.
    var table: RelationalObjectRef? {
        guard case .object(let ref, let kind)? = target, kind.hasRows, kind != .synonym else { return nil }
        return ref
    }
}

/// Tables dropped on a database or schema in the explorer: what was dragged, from which connection, and where it was
/// dropped. The explorer hands it to the window when the window takes table drops (`RelationalExplorerTableDropping`).
final class RelationalExplorerTableDrop: NSObject {
    /// The connection the tables come from (in this window or another).
    let sourceConnectionID: ConnectionProfile.ID
    let tables: [RelationalObjectRef]
    /// The connection and node they were dropped on: a database, a schema, or a folder of tables.
    let targetConnection: RelationalOpenConnection
    let target: RelationalExplorerNode

    init(sourceConnectionID: ConnectionProfile.ID, tables: [RelationalObjectRef], targetConnection: RelationalOpenConnection, target: RelationalExplorerNode) {
        self.sourceConnectionID = sourceConnectionID
        self.tables = tables
        self.targetConnection = targetConnection
        self.target = target
    }
}

/// What a SQL window does with tables dropped on its explorer: the Transfer area copies them (it makes the window
/// conform, in its own file). Without it, the explorer doesn't take table drops; Copy Table and Paste Tables… do the same
/// from the menus.
@MainActor
protocol RelationalExplorerTableDropping: AnyObject {
    /// Whether the drop can be taken (the target is writable, the kinds match).
    func canAcceptExplorerTableDrop(_ drop: RelationalExplorerTableDrop) -> Bool
    /// Takes the drop (a copy sheet, say); false when it can't.
    func acceptExplorerTableDrop(_ drop: RelationalExplorerTableDrop) -> Bool
}

/// How the explorer writes names: quoted as the connection's dialect quotes them, schema-qualified for objects.
enum RelationalExplorerNames {
    /// A node's name for SQL: an object's or routine's schema-qualified name (`[dbo].[Orders]`), a column's, index's,
    /// schema's or database's own (`[CustomerID]`); nil for folders.
    static func qualified(_ node: RelationalExplorerNode, syntax: any RelationalSyntax) -> String? {
        switch node.target {
        case .object(let ref, _)?:
            return syntax.qualifiedName(ref)
        case .routine(let routine)?:
            return syntax.qualifiedName(RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name))
        case .schema(_, let name)?:
            return syntax.quoteIdentifier(name)
        case .index(_, let name)?, .trigger(_, let name)?:
            return syntax.quoteIdentifier(name)
        case .other(let kind, _, let schema, let name, let parent)?:
            if kind == RelationalExplorerKinds.column || parent != nil || schema == nil { return syntax.quoteIdentifier(name) }
            return syntax.quoteIdentifier(schema ?? "") + "." + syntax.quoteIdentifier(name)
        case nil:
            if node.kind == RelationalExplorerKinds.column { return syntax.quoteIdentifier(node.title) }
            if node.kind == RelationalExplorerKinds.database { return syntax.quoteIdentifier(node.database ?? node.title) }
            return nil
        }
    }

    /// A column node's name for a table's columns ("[Orders].[CustomerID]"), else what `qualified` gives.
    static func qualifiedWithTable(_ node: RelationalExplorerNode, syntax: any RelationalSyntax) -> String? {
        if node.kind == RelationalExplorerKinds.column, let object = node.object {
            return syntax.qualifiedName(object) + "." + syntax.quoteIdentifier(node.target?.name ?? node.title)
        }
        return qualified(node, syntax: syntax)
    }

    /// A node's own name, unquoted: an object's without its schema, a database's, a column's.
    static func plain(_ node: RelationalExplorerNode) -> String {
        node.target?.name ?? node.object?.name ?? node.database ?? node.title
    }
}

extension RelationalExplorerController {
    // MARK: Dragging out

    /// A node drags out as its name for editors (quoted as its connection's dialect quotes it); a column also as a
    /// column for the query builders; and every node as itself (`RelationalExplorerDrag`), so a table dropped on a
    /// database can be copied there.
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let item = item as? RelationalExplorerItem, let node = item.node, let connection = workspace.connection(item.connectionID),
              let dialect = connection.dialect else { return nil }
        let text = RelationalExplorerNames.qualified(node, syntax: dialect)
        let pasteboardItem: NSPasteboardItem
        if node.kind == RelationalExplorerKinds.column {
            pasteboardItem = RelationalColumnDrag(column: node.target?.name ?? node.title, table: node.object, typeName: node.values["type"])
                .pasteboardItem(using: dialect)
        } else if text != nil || node.target != nil {
            pasteboardItem = NSPasteboardItem()
            if let text { pasteboardItem.setString(text, forType: .string) }
        } else {
            return nil
        }
        pasteboardItem.setData(RelationalExplorerDrag(connectionID: item.connectionID, node: node).data, forType: .relationalExplorerObjects)
        return pasteboardItem
    }

    // MARK: Dropping tables

    /// Tables dragged onto a database, a schema or a folder of tables, of a connected connection in a window that takes
    /// table drops: offered as a copy, on that row.
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int)
        -> NSDragOperation {
        guard let drop = tableDrop(info, onto: item as? RelationalExplorerItem),
              let taker = windowController as? any RelationalExplorerTableDropping, taker.canAcceptExplorerTableDrop(drop) else { return [] }
        outlineView.setDropItem(item, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let drop = tableDrop(info, onto: item as? RelationalExplorerItem),
              let taker = windowController as? any RelationalExplorerTableDropping else { return false }
        select([.node(drop.targetConnection.id, drop.target)])
        return taker.acceptExplorerTableDrop(drop)
    }

    /// The tables a drag holds and the row they'd be dropped on, when that row can hold tables.
    private func tableDrop(_ info: any NSDraggingInfo, onto item: RelationalExplorerItem?) -> RelationalExplorerTableDrop? {
        guard let item, let node = item.node, case .node = item.kind, let connection = workspace.connection(item.connectionID),
              connection.session != nil, !connection.isReadOnly,
              node.kind == RelationalExplorerKinds.database || node.kind == RelationalExplorerKinds.schema || node.kind == "tables" else { return nil }
        let drags = (info.draggingPasteboard.pasteboardItems ?? []).compactMap { pasteboardItem in
            pasteboardItem.data(forType: .relationalExplorerObjects).flatMap(RelationalExplorerDrag.init(data:))
        }
        let tables = drags.compactMap(\.table)
        guard let source = drags.first?.connectionID, !tables.isEmpty, drags.allSatisfy({ $0.connectionID == source }) else { return nil }
        return RelationalExplorerTableDrop(sourceConnectionID: source, tables: tables, targetConnection: connection, target: node)
    }
}
