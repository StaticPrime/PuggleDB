import AppKit
import PuggleDBKit

/// Dragging tables out of a SQL window's explorer and dropping them on a database or schema of any connection of the same
/// kind, in this window or another (as Copy Table and Paste Tables… do from the menus); and dropping files from the
/// Finder on the explorer: a CSV, TSV or JSON file to import it there, a .sql file to run it.
///
/// The explorer's outline calls these from its data source: it registers `transferDraggedTypes`, writes
/// `transferDragItem(for:)` for a row being dragged, asks `canAcceptTransferDrop(on:pasteboard:)` while a drag hovers
/// over a row, and hands the drop to `acceptTransferDrop(on:pasteboard:)`.
extension RelationalWindowController {
    /// The pasteboard types the explorer's outline takes: copied tables, and files.
    static var transferDraggedTypes: [NSPasteboard.PasteboardType] { [RelationalTableClipboard.type, .fileURL] }

    /// The pasteboard item a row drags out as copied tables: a table or view, or a Tables or Views folder as the tables
    /// the explorer has listed in it; nil for other rows (the explorer drags their names instead).
    func transferDragItem(for selection: RelationalTreeSelection) -> NSPasteboardItem? {
        guard let connection = transferConnection(for: selection), let node = selection.node, let items = RelationalTransferItems.of(node),
              let refs = items.listed(for: node, on: connection), !refs.isEmpty else { return nil }
        return RelationalTableClipboard(connection: connection, tables: refs).pasteboardItem
    }

    /// What a drag holds: copied tables, else files.
    private enum TransferDrop {
        case tables(RelationalTableClipboard)
        case files([URL])
    }

    private func transferDrop(in pasteboard: NSPasteboard) -> TransferDrop? {
        if let clipboard = RelationalTableClipboard.read(from: pasteboard) { return .tables(clipboard) }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.isEmpty ? nil : .files(urls)
    }

    /// Whether a drag can drop on a row: tables on the connection, a database, a schema, a Tables folder or a table (into
    /// its schema) of a writable connection of their kind (dropped beside themselves, Paste Tables names them as
    /// copies); a file on those too (on a table, into it).
    func canAcceptTransferDrop(on selection: RelationalTreeSelection, pasteboard: NSPasteboard) -> Bool {
        guard writableTransferConnection(for: selection) != nil, let drop = transferDrop(in: pasteboard) else { return false }
        if let node = selection.node {
            var accepted = ["database", "schema", "tables", "table"].contains(node.kind)
            if case .object(_, let kind)? = node.target { accepted = RelationalTransferItems.tableKinds.contains(kind) }
            guard accepted else { return false }
        }
        switch drop {
        case .tables(let clipboard): return pastePlace(for: clipboard, onto: selection) != nil
        case .files(let urls): return !urls.isEmpty
        }
    }

    /// Takes a drop on a row: copied tables open Paste Tables… there, a .sql file opens Run SQL File… on the row's
    /// database, other files open Import… into the row's table, or new ones in its schema or database (several files
    /// as an import of several).
    @discardableResult
    func acceptTransferDrop(on selection: RelationalTreeSelection, pasteboard: NSPasteboard) -> Bool {
        guard canAcceptTransferDrop(on: selection, pasteboard: pasteboard), let connection = writableTransferConnection(for: selection),
              let drop = transferDrop(in: pasteboard) else { return false }
        switch drop {
        case .tables(let clipboard):
            guard let place = pastePlace(for: clipboard, onto: selection) else { return false }
            RelationalPasteTablesSheet.show(clipboard, into: place.connection, database: place.database, schema: place.schema, over: window)
        case .files(let urls):
            guard let url = urls.first else { return false }
            let database = transferDatabase(for: selection, on: connection)
            if urls.allSatisfy({ $0.pathExtension.lowercased() == "sql" }) {
                // A script runs on its own: the first of them.
                RelationalRunScriptSheet.show(connection: connection, database: database, file: url, over: window)
            } else {
                var table: String?
                if let node = selection.node, case .object(let ref, let kind)? = node.target, RelationalTransferItems.tableKinds.contains(kind) { table = ref.name }
                RelationalImportSheet.show(connection: connection, database: database, schema: transferSchema(for: selection), table: table, files: urls,
                                           over: window)
            }
        }
        return true
    }
}
