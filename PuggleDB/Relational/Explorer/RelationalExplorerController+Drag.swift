import AppKit
import PuggleDBKit

/// How the explorer writes names: quoted as the connection's dialect quotes them, schema-qualified for objects.
enum RelationalExplorerNames {
    /// A node's name for SQL: an object's or routine's schema-qualified name (`dbo.Orders`, `[dbo].[Order Lines]`), a
    /// column's, index's, schema's or database's own; nil for folders.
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

    /// A column node's name with its table's ("dbo.Orders.CustomerID"), else what `qualified` gives.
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

/// Dragging out of the explorer, and dropping on it. Tables, views and their folders drag out as copied tables (the
/// Transfer area's `transferDragItem`, several selected tables as one), to drop on a database or schema of any connection
/// of their kind; a column drags out as a column for the query builders; every row also carries its name for editors.
/// Drops (tables, or files from the Finder) go to the Transfer area (`canAcceptTransferDrop`, `acceptTransferDrop`).
/// Copy Table and Paste Tables… do the same from the menus, and ⌘C and ⌘V on table rows.
extension RelationalExplorerController {
    // MARK: Dragging out

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let item = item as? RelationalExplorerItem, let node = item.node, let selection = item.selection,
              let connection = workspace.connection(item.connectionID), let dialect = connection.dialect else { return nil }
        let text = RelationalExplorerNames.qualified(node, syntax: dialect)
        if node.kind == RelationalExplorerKinds.column {
            return RelationalColumnDrag(column: node.target?.name ?? node.title, table: node.object, typeName: node.values["type"]).pasteboardItem(using: dialect)
        }
        // Several selected tables drag out as one item of copied tables, carried by the first of them.
        let together = selectedTables()
        if together.count > 1, together.contains(where: { $0.item === item }) {
            guard together.first?.item === item else { return nil }
            let tables = RelationalTableClipboard(connection: connection, tables: together.map(\.ref)).pasteboardItem
            tables.setString(together.map { dialect.qualifiedName($0.ref) }.joined(separator: "\n"), forType: .string)
            return tables
        }
        if let tables = windowController?.transferDragItem(for: selection) {
            // Editors get the row's name, quoted as SQL needs, rather than the tables' plain names.
            if let text { tables.setString(text, forType: .string) }
            return tables
        }
        guard let text else { return nil }
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(text, forType: .string)
        return pasteboardItem
    }

    /// The selected rows that are tables or views on the same connection, in order, with their objects.
    private func selectedTables() -> [(item: RelationalExplorerItem, ref: RelationalObjectRef)] {
        let rows = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? RelationalExplorerItem }
        let tables = rows.compactMap { row -> (item: RelationalExplorerItem, ref: RelationalObjectRef)? in
            guard let node = row.node, node.opensAsTable, let ref = node.object else { return nil }
            return (row, ref)
        }
        guard let first = tables.first, tables.allSatisfy({ $0.item.connectionID == first.item.connectionID }) else { return [] }
        return tables
    }

    // MARK: Dropping

    /// Tables or a file dragged onto a row the Transfer area takes them on (a connection, a database, a schema, a Tables
    /// folder, a table): offered as a copy, on that row.
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int)
        -> NSDragOperation {
        guard let item = item as? RelationalExplorerItem, let selection = item.selection, let window = windowController,
              window.canAcceptTransferDrop(on: selection, pasteboard: info.draggingPasteboard) else { return [] }
        outlineView.setDropItem(item, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let item = item as? RelationalExplorerItem, let selection = item.selection, let window = windowController else { return false }
        select([selection])
        return window.acceptTransferDrop(on: selection, pasteboard: info.draggingPasteboard)
    }

    // MARK: Copy and paste

    /// Edit ▸ Copy (⌘C) with the explorer focused: tables as copied tables (Copy Table), to paste on another connection;
    /// anything else as its name, quoted as its connection's dialect writes it, one per line.
    @objc func copy(_ sender: Any?) {
        if let window = windowController, window.canPerform(#selector(RelationalWindowController.copyTables(_:))),
           outline.selectedRowIndexes.allSatisfy({ (outline.item(atRow: $0) as? RelationalExplorerItem)?.node?.opensAsTable == true }) {
            window.copyTables(sender)
            return
        }
        let rows = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? RelationalExplorerItem }
        let names = rows.compactMap { item -> String? in
            guard let node = item.node, let dialect = workspace.connection(item.connectionID)?.dialect else { return nil }
            return RelationalExplorerNames.qualified(node, syntax: dialect) ?? node.title
        }
        guard !names.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(names.joined(separator: "\n"), forType: .string)
    }

    /// Edit ▸ Paste (⌘V) with the explorer focused: copied tables, into the selected database or schema (Paste Tables…).
    @objc func paste(_ sender: Any?) {
        windowController?.pasteTables(sender)
    }
}
