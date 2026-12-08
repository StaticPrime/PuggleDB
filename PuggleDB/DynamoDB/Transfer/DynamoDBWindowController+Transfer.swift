import AppKit
import PuggleDBKit

/// The DynamoDB window's transfers (the Data area): File ▸ Import Items… and Export Items… (⇧⌘I, ⇧⌘X), and the Table
/// menu's Copy Table, Paste Tables…, Duplicate Table… and Copy Table To…. They act on the tables selected in the
/// explorer (or the selected tab's table) on the selected connection; with a tab in front that offers what it shows
/// (`DynamoDBTransferSource`), Export Items… offers that too. Other areas open them with what they have:
/// `exportDynamoDBItems(_:selection:in:)` and `importDynamoDBItems(from:into:table:)`.
extension DynamoDBWindowController {
    /// Whether a transfer can start now; nil for a command that isn't one.
    func canPerformTransferCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(exportDocuments(_:)):
            guard let connection = selectedConnection, connection.session != nil else { return false }
            return !transferTables.isEmpty || transferTabSource != nil || !(connection.tables ?? []).isEmpty
        case #selector(importDocuments(_:)):
            guard let connection = selectedConnection else { return false }
            return connection.session != nil && !connection.isReadOnly && !(connection.tables ?? []).isEmpty
        case #selector(copyCollections(_:)), #selector(copyDynamoDBTablesTo(_:)):
            return selectedConnection?.session != nil && !transferTables.isEmpty
        case #selector(pasteCollections(_:)):
            guard let connection = selectedConnection, DynamoDBTableClipboard.read() != nil else { return false }
            return connection.session != nil && !connection.isReadOnly
        case #selector(duplicateCollection(_:)):
            guard let connection = selectedConnection else { return false }
            return connection.session != nil && !connection.isReadOnly && transferTables.count == 1
        default:
            return nil
        }
    }

    /// Names the items for what they act on: "Export 3 Tables…", "Copy 2 Tables".
    func updateTransferItem(_ menuItem: NSMenuItem) {
        let count = transferTables.count
        guard count > 1 else { return }
        switch menuItem.action {
        case #selector(exportDocuments(_:)): menuItem.title = "Export \(count) Tables…"
        case #selector(copyCollections(_:)): menuItem.title = "Copy \(count) Tables"
        case #selector(copyDynamoDBTablesTo(_:)): menuItem.title = "Copy \(count) Tables To…"
        default: break
        }
    }

    /// The tables the transfers act on: the explorer's selected tables (several, or the one), else the selected tab's
    /// table, on the selected connection.
    var transferTables: [String] {
        guard let connection = selectedConnection else { return [] }
        let rows = workspace.selectedTreeRows.filter { $0.connectionID == connection.id }
        let tables = rows.compactMap { row -> String? in if case .table(_, let table) = row { table } else { nil } }
        if !tables.isEmpty { return tables }
        if rows.isEmpty || isTabContentFocused, let tab = workspace.selectedTab, tab.connection === connection, let table = tab.model.tableName {
            return [table]
        }
        if let table = workspace.treeSelection?.table, workspace.treeSelection?.connectionID == connection.id { return [table] }
        return []
    }

    /// What the tab in front offers Export Items…, when it's on the selected connection.
    var transferTabSource: (source: DynamoDBExportSource?, selection: DynamoDBExportSource?)? {
        guard let tab = workspace.selectedTab, tab.connection === selectedConnection, let source = tab.model as? any DynamoDBTransferSource else { return nil }
        return (source.exportSource, source.selectedExportItems)
    }

    // MARK: Commands

    /// File ▸ Import Items… (⇧⌘I): a file read into the selected table.
    @objc func importDocuments(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        DynamoDBImportSheet.show(connection: connection, table: transferTables.first, over: window)
    }

    /// File ▸ Export Items… (⇧⌘X): the selected tables' items, or what the tab in front shows.
    @objc func exportDocuments(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        let tab = transferTabSource
        DynamoDBExportSheet.show(connection: connection, tables: transferTables, tabSource: tab?.source, selection: tab?.selection, over: window)
    }

    /// Table ▸ Copy Table: the selected tables, to paste into any DynamoDB connection (Paste Tables…).
    @objc func copyCollections(_ sender: Any?) {
        guard let connection = selectedConnection, !transferTables.isEmpty else { return }
        DynamoDBTableClipboard(connectionID: connection.id, connectionName: connection.name, tables: transferTables).write()
    }

    /// Table ▸ Paste Tables…: the tables copied, into the selected connection. Their connection must be open in a window.
    @objc func pasteCollections(_ sender: Any?) {
        guard let clipboard = DynamoDBTableClipboard.read(), let target = selectedConnection else { return }
        paste(clipboard, into: target)
    }

    /// Pastes copied tables into a connection (Paste Tables…, or tables dropped on it).
    @discardableResult
    func paste(_ clipboard: DynamoDBTableClipboard, into target: DynamoDBOpenConnection) -> DynamoDBCopyState? {
        guard !target.isReadOnly else {
            alert("“\(target.name)” is read-only.", "PuggleDB never writes to a read-only connection.")
            return nil
        }
        guard let source = app.openDynamoDBConnection(clipboard.connectionID), source.session != nil else {
            alert("“\(clipboard.connectionName)” isn’t connected.", "Connect to it in a DynamoDB window to paste its tables.")
            return nil
        }
        return DynamoDBCopySheet.show(source: source, tables: clipboard.tables, target: target.id, title: "Paste Tables", over: window)
    }

    /// Table ▸ Duplicate Table…: the selected table copied to a new table of the same connection.
    @objc func duplicateCollection(_ sender: Any?) {
        guard let connection = selectedConnection, let table = transferTables.first else { return }
        DynamoDBCopySheet.duplicate(table, in: connection, over: window)
    }

    /// Table ▸ Copy Table To…: the selected tables copied to another connection or region.
    @objc func copyDynamoDBTablesTo(_ sender: Any?) {
        guard let connection = selectedConnection, !transferTables.isEmpty else { return }
        DynamoDBCopySheet.show(source: connection, tables: transferTables, over: window)
    }

    // MARK: Opened by other areas

    /// Export Items… for what a tab has: a Query or Scan (`.request`), a SELECT (`.statement`), or items (`selection`).
    @discardableResult
    func exportDynamoDBItems(_ source: DynamoDBExportSource?, selection: DynamoDBExportSource? = nil, in connection: DynamoDBOpenConnection)
        -> DynamoDBExportState? {
        DynamoDBExportSheet.show(connection: connection, tables: source?.tableName.map { [$0] } ?? [], tabSource: source, selection: selection, over: window)
    }

    /// Import Items… with a file (dropped on a table or a tab) into a table.
    @discardableResult
    func importDynamoDBItems(from file: URL, into connection: DynamoDBOpenConnection, table: String) -> DynamoDBImportState? {
        DynamoDBImportSheet.show(connection: connection, table: table, file: file, over: window)
    }
}
