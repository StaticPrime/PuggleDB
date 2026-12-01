import AppKit
import PuggleDBKit

/// Dragging tables out of the PostgreSQL explorer and dropping them onto a schema of any connection (in this window or
/// another), as Paste Tables does; and dropping files from the Finder onto the explorer to import them (a SQL file to
/// restore it).
extension PostgresExplorerController {
    /// Lets the explorer's outline drag tables out and take tables and files dropped on it. The window calls it once its
    /// views are in place.
    func enableTableDragging() {
        guard let outline = Self.outline(in: view) else { return }
        outline.registerForDraggedTypes([PostgresTableClipboard.type, .fileURL])
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
    }

    private static func outline(in view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        for subview in view.subviews {
            if let found = outline(in: subview) { return found }
        }
        return nil
    }

    /// The tables a row drags out as a copy (a table, view or materialized view; a folder or a schema as its
    /// tables), on the pasteboard item the explorer's drag writes; nil for other rows.
    func tableCopyItem(for item: PostgresTreeItem) -> NSPasteboardItem? {
        guard let selection = item.selection, let controller = windowController,
              let (connection, refs) = controller.tablesToCopy(selection) else { return nil }
        return PostgresTableClipboard(connection: connection, tables: refs).pasteboardItem
    }

    // MARK: Dropping

    /// Tables drop on a schema (or anything in one), a database or a connection; files on those or on a table, to be
    /// imported there.
    @objc func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?,
                           proposedChildIndex index: Int) -> NSDragOperation {
        guard let target = dropTarget(for: item as? PostgresTreeItem, in: outlineView, info: info) else { return [] }
        outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    @objc func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let target = dropTarget(for: item as? PostgresTreeItem, in: outlineView, info: info), let selection = target.selection,
              let controller = windowController else { return false }
        let pasteboard = info.draggingPasteboard
        if let clipboard = PostgresTableClipboard.read(from: pasteboard) {
            guard let place = controller.pastePlace(selection) else { return false }
            controller.paste(clipboard, into: place.connection, database: place.database, schema: place.schema)
            return true
        }
        let urls = ImportFilePicking.urls(in: pasteboard)
        guard let url = urls.first else { return false }
        if urls.allSatisfy({ $0.pathExtension.lowercased() == "sql" }) {
            // A script runs on its own: the first of them.
            controller.restore(into: selection, file: url)
        } else {
            controller.importRows(into: selection, files: urls)
        }
        return true
    }

    /// The row a drop lands on: for tables, the schema row of the row it's over (or a database or connection row); for
    /// files, the row itself. Nil where nothing can be dropped, or on a connection that isn't connected or is read-only.
    private func dropTarget(for item: PostgresTreeItem?, in outlineView: NSOutlineView, info: any NSDraggingInfo) -> PostgresTreeItem? {
        guard let item, let selection = item.selection, let controller = windowController,
              controller.writableConnection(for: selection) != nil else { return nil }
        let pasteboard = info.draggingPasteboard
        let isTables = pasteboard.availableType(from: [PostgresTableClipboard.type]) != nil
        let isFiles = !isTables && pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        guard isTables || isFiles else { return nil }
        switch selection {
        case .connection, .database, .schema:
            return item
        case .folder, .relation, .function:
            if isFiles, case .relation = selection { return item }
            return schemaRow(of: item, in: outlineView)
        }
    }

    /// The schema row an item is in.
    private func schemaRow(of item: PostgresTreeItem, in outlineView: NSOutlineView) -> PostgresTreeItem? {
        var current: PostgresTreeItem? = item
        while let row = current {
            if case .schema = row.kind { return row }
            current = outlineView.parent(forItem: row) as? PostgresTreeItem
        }
        return nil
    }
}
