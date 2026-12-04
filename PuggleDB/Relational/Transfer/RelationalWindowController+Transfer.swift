import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for moving data (Transfer area): Import… (⇧⌘I) and Export… (⇧⌘X), Dump to SQL File… and
/// Run SQL File…, Copy Table and Paste Tables… between connections of the same kind (in any window), and Generate
/// Scripts…, each a sheet that runs a shared Kit job in Operations and can be saved as a task. They share PostgreSQL's
/// selectors (Generate Scripts… is the SQL windows' own), so one menu item works in every window. The toolbar's Import
/// and Export buttons are the area's too.
///
/// They act on the selected tab when the keyboard isn't in the explorer (a table tab's rows, what a tab offers through
/// `RelationalExportOffering`), else on what the explorer has selected: a table or view, several of them, a Tables or
/// Views folder, a schema, a database, the connection. Dragging tables between connections and windows, and files onto
/// the explorer, is in `RelationalWindowController+TransferDrops`.
extension RelationalWindowController {
    /// Whether a transfer command can run now; nil for a command that isn't the area's.
    func canPerformTransferCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(exportDocuments(_:)): return canExport
        case #selector(importDocuments(_:)): return importPlace != nil
        case #selector(dumpToSQLFile(_:)): return dumpPlace != nil
        case #selector(restoreSQLFile(_:)): return scriptPlace != nil
        case #selector(copyTables(_:)): return tablesToCopy != nil
        case #selector(pasteTables(_:)): return RelationalTableClipboard.read().map { pastePlace(for: $0) != nil } ?? false
        case #selector(generateScripts(_:)): return generateScriptsPlace != nil
        default: return nil
        }
    }

    /// Sets a transfer command's item's title just before it shows: "Copy 4 Tables", "Paste Table…". The title starts as
    /// the menu bar's (`MenuBuilder.followedTitle`).
    func updateTransferItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(copyTables(_:)):
            if case .objects(let refs)? = tablesToCopy?.items, refs.count > 1 { menuItem.title = "Copy \(refs.count.formatted()) Tables" }
        case #selector(pasteTables(_:)):
            if RelationalTableClipboard.read()?.tables.count == 1 { menuItem.title = "Paste Table…" }
        default:
            break
        }
    }

    // MARK: Export

    /// What the focused tab offers Export: what it says through `RelationalExportOffering`, else a table tab's rows as
    /// its filter gives them, and every row with a filter.
    var tabExportChoices: (choices: [RelationalExportChoice], name: String, connection: RelationalOpenConnection)? {
        guard let tab = focusedTransferTab else { return nil }
        if let offering = tab.model as? any RelationalExportOffering {
            let choices = offering.exportChoices()
            return choices.isEmpty ? nil : (choices, offering.exportName, tab.connection)
        }
        guard let table = tab.table else { return nil }
        let filter = table.whereClause.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filter.isEmpty else {
            return ([RelationalExportChoice("Every row of \(table.object.name)", .object(table.object, nil))], table.object.name, tab.connection)
        }
        let query = RelationalTableQuery(object: table.object, whereClause: filter)
        return ([RelationalExportChoice("The rows the filter gives", .object(table.object, query)),
                 RelationalExportChoice("Every row of \(table.object.name)", .object(table.object, nil))], table.object.name, tab.connection)
    }

    var canExport: Bool {
        tabExportChoices != nil || selectedTransferItems != nil
    }

    /// Export… exports what the focused tab shows, else what the explorer has selected.
    @objc func exportDocuments(_ sender: Any?) {
        if let offer = tabExportChoices {
            RelationalExportSheet.show(offer.choices, name: offer.name, connection: offer.connection, over: window)
            return
        }
        guard let selected = selectedTransferItems else { return }
        export(selected.items, node: selected.node, on: selected.connection)
    }

    /// Opens Export for what a row holds: a table's or view's rows, or several tables' (a file each), listing a folder's,
    /// a schema's or a database's tables first.
    func export(_ items: RelationalTransferItems, node: RelationalExplorerNode?, on connection: RelationalOpenConnection) {
        if case .objects(let refs) = items, refs.count == 1 {
            RelationalExportSheet.show(source: .object(refs[0], nil), connection: connection, over: window)
            return
        }
        if let listed = items.listed(for: node, on: connection) {
            showExport(of: listed, items: items, on: connection)
            return
        }
        guard let session = connection.session else { return }
        Task {
            do {
                let refs = try await items.objects(on: session)
                showExport(of: refs, items: items, on: connection)
            } catch {
                if connection.noteFailure(error) { return }
                tell("The tables couldn’t be listed.", OpenConnection.message(error), over: window)
            }
        }
    }

    private func showExport(of refs: [RelationalObjectRef], items: RelationalTransferItems, on connection: RelationalOpenConnection) {
        guard !refs.isEmpty else {
            tell("There’s nothing to export.", "\(Self.describe(items)) has no tables.", over: window)
            return
        }
        let name = refs.count == 1 ? refs[0].name : (items.schema ?? items.database ?? "tables")
        RelationalExportSheet.show(source: refs.count == 1 ? .object(refs[0], nil) : .objects(refs), connection: connection, over: window, name: name)
    }

    /// "The Tables folder", "sales", "pugshop".
    static func describe(_ items: RelationalTransferItems) -> String {
        switch items {
        case .objects(let refs): refs.count == 1 ? refs[0].name : RelationalTransferText.tables(refs.count)
        case .folder(let database, let schema, let kinds): (kinds == RelationalTransferItems.viewKinds ? "The Views folder of " : "The Tables folder of ") + (schema ?? database)
        case .schema(_, let name): name
        case .database(let database): database
        }
    }

    // MARK: Import

    /// Where Import… puts rows: the focused table tab's table, else what the explorer has selected (a table, or a new
    /// table in a schema or database, or in the connection's own database). Nil on a read-only connection.
    var importPlace: (connection: RelationalOpenConnection, database: String, schema: String?, table: String?)? {
        if let tab = focusedTransferTab, let table = tab.table {
            guard !tab.connection.isReadOnly else { return nil }
            return (tab.connection, table.object.database, table.object.schema, table.object.name)
        }
        let selection = workspace.treeSelection
        guard let connection = writableTransferConnection(for: selection) else { return nil }
        var table: String?
        if let node = selection?.node, case .object(let ref, let kind)? = node.target, RelationalTransferItems.tableKinds.contains(kind) {
            table = ref.name
        }
        let database = transferDatabase(for: selection, on: connection)
        guard !database.isEmpty else { return nil }
        return (connection, database, transferSchema(for: selection), table)
    }

    @objc func importDocuments(_ sender: Any?) {
        guard let place = importPlace else {
            if let connection = transferConnection(for: workspace.treeSelection) ?? focusedTransferTab?.connection, connection.isReadOnly {
                tell("“\(connection.name)” is read-only.", "PuggleDB never writes to a read-only connection.", over: window)
            }
            return
        }
        RelationalImportSheet.show(connection: place.connection, database: place.database, schema: place.schema, table: place.table, over: window)
    }

    // MARK: Dump and scripts

    /// What Dump to SQL File… writes for the selection, on its connection: a table or tables, a folder's tables, a
    /// schema, a database, or the connection's own database; with nothing selected, the focused tab's database. Nil
    /// when the kind can't script.
    var dumpPlace: (connection: RelationalOpenConnection, items: RelationalTransferItems, node: RelationalExplorerNode?)? {
        if let selected = selectedTransferItems {
            guard selected.connection.dialect is any RelationalScripting else { return nil }
            return selected
        }
        if workspace.treeSelection == nil, let tab = focusedTransferTab, tab.connection.dialect is any RelationalScripting {
            let database = tab.database ?? tab.connection.initialDatabase
            return database.isEmpty ? nil : (tab.connection, .database(database), nil)
        }
        guard let selection = workspace.treeSelection, selection.node == nil, let connection = transferConnection(for: selection),
              connection.dialect is any RelationalScripting, !connection.initialDatabase.isEmpty else { return nil }
        return (connection, .database(connection.initialDatabase), nil)
    }

    @objc func dumpToSQLFile(_ sender: Any?) {
        guard let place = dumpPlace else { return }
        switch place.items {
        case .objects(let refs):
            RelationalDumpSheet.show(scope: .objects(refs), connection: place.connection, over: window)
        case .schema(let database, let name):
            RelationalDumpSheet.show(scope: .schemas(database: database, [name]), connection: place.connection, over: window)
        case .database(let database):
            RelationalDumpSheet.show(scope: .database(database), connection: place.connection, over: window)
        case .folder(let database, let schema, _):
            if let listed = place.items.listed(for: place.node, on: place.connection), !listed.isEmpty {
                RelationalDumpSheet.show(scope: .objects(listed), connection: place.connection, over: window)
                return
            }
            guard let session = place.connection.session else { return }
            Task {
                let refs = (try? await place.items.objects(on: session)) ?? []
                let scope: RelationalDumpScope = refs.isEmpty ? (schema.map { .schemas(database: database, [$0]) } ?? .database(database)) : .objects(refs)
                RelationalDumpSheet.show(scope: scope, connection: place.connection, over: window)
            }
        }
    }

    /// Where Run SQL File… runs a script: the selection's database on its connection (the connection's own for the
    /// connection), or the focused tab's. Nil on a read-only connection.
    var scriptPlace: (connection: RelationalOpenConnection, database: String)? {
        if let tab = focusedTransferTab {
            guard !tab.connection.isReadOnly else { return nil }
            return (tab.connection, tab.database ?? tab.connection.initialDatabase)
        }
        let selection = workspace.treeSelection
        guard let connection = writableTransferConnection(for: selection) else { return nil }
        return (connection, transferDatabase(for: selection, on: connection))
    }

    /// File ▸ Run SQL File…: a .sql file's batches, run on the selected database.
    @objc func restoreSQLFile(_ sender: Any?) {
        guard let place = scriptPlace else { return }
        RelationalRunScriptSheet.show(connection: place.connection, database: place.database, over: window)
    }

    /// Where Generate Scripts… starts: the selection's database, with what's selected ticked. Nil when the kind can't
    /// script.
    var generateScriptsPlace: (connection: RelationalOpenConnection, database: String, chosen: [RelationalDefinitionTarget])? {
        let selection = workspace.treeSelection
        guard let connection = transferConnection(for: selection) ?? focusedTransferTab?.connection, connection.dialect is any RelationalScripting else {
            return nil
        }
        let database = selection.map { transferDatabase(for: $0, on: connection) } ?? focusedTransferTab?.database ?? connection.initialDatabase
        guard !database.isEmpty else { return nil }
        let chosen = selectedScriptTargets.filter { $0.database?.caseInsensitiveCompare(database) == .orderedSame }
        return (connection, database, chosen)
    }

    /// File ▸ Generate Scripts…: the selected objects' scripts in dependency order, with options, to a file, a folder,
    /// the clipboard or a console.
    @objc func generateScripts(_ sender: Any?) {
        guard let place = generateScriptsPlace else { return }
        RelationalGenerateScriptsSheet.show(connection: place.connection, database: place.database, chosen: place.chosen, over: window)
    }

    // MARK: Copy and paste

    /// The tables Copy Table takes: the tables and views selected, or a Tables folder's, a schema's or a database's
    /// tables (listed when Copy runs).
    var tablesToCopy: (connection: RelationalOpenConnection, items: RelationalTransferItems, node: RelationalExplorerNode?)? {
        guard let selected = selectedTransferItems else { return nil }
        if case .database = selected.items { return nil }
        return selected
    }

    /// Table ▸ Copy Table: the selected tables, to paste into a database on any connection of the same kind.
    @objc func copyTables(_ sender: Any?) {
        guard let place = tablesToCopy else { return }
        copyTables(place.items, node: place.node, on: place.connection)
    }

    /// Puts what a row holds on the pasteboard as copied tables (listing a folder's or a schema's first).
    func copyTables(_ items: RelationalTransferItems, node: RelationalExplorerNode?, on connection: RelationalOpenConnection,
                    to pasteboard: NSPasteboard = .general) {
        if let listed = items.listed(for: node, on: connection) {
            writeTables(listed, items: items, from: connection, to: pasteboard)
            return
        }
        guard let session = connection.session else { return }
        Task {
            do {
                writeTables(try await items.objects(on: session), items: items, from: connection, to: pasteboard)
            } catch {
                if connection.noteFailure(error) { return }
                tell("The tables couldn’t be listed.", OpenConnection.message(error), over: window)
            }
        }
    }

    private func writeTables(_ refs: [RelationalObjectRef], items: RelationalTransferItems, from connection: RelationalOpenConnection, to pasteboard: NSPasteboard) {
        guard !refs.isEmpty else {
            tell("There are no tables to copy.", "\(Self.describe(items)) has no tables.", over: window)
            return
        }
        RelationalTableClipboard(connection: connection, tables: refs).write(to: pasteboard)
    }

    /// Where pasting copied tables puts them: a schema (a table's, a folder's or the schema itself), a database (its
    /// default schema), the connection (its own database). Nil on a read-only connection, or one of another kind.
    func pastePlace(for clipboard: RelationalTableClipboard, onto selection: RelationalTreeSelection? = nil)
        -> (connection: RelationalOpenConnection, database: String?, schema: String?)? {
        let selection = selection ?? workspace.treeSelection
        guard let connection = writableTransferConnection(for: selection), clipboard.pastes(into: connection.kind) else { return nil }
        guard selection?.node != nil else { return (connection, nil, nil) }
        return (connection, transferDatabase(for: selection, on: connection), transferSchema(for: selection))
    }

    /// Table ▸ Paste Tables…: the tables copied, into the selected schema or database.
    @objc func pasteTables(_ sender: Any?) {
        guard let clipboard = RelationalTableClipboard.read(), let place = pastePlace(for: clipboard) else { return }
        RelationalPasteTablesSheet.show(clipboard, into: place.connection, database: place.database, schema: place.schema, over: window)
    }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the transfer area offers: none.
    var transferPanels: [RelationalPanel] { [] }

    /// Menu items the transfer area adds beyond the menu bar's own: none.
    static var transferMenuItems: [MenuBuilder.Extra] { [] }

    /// The toolbar's Import and Export buttons.
    var transferToolbarButtons: [RelationalToolbarButton] {
        [
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("Import"), label: "Import", symbol: "square.and.arrow.down",
                                    toolTip: "Import CSV or JSON into a Table (⇧⌘I)", action: #selector(importDocuments(_:))),
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("Export"), label: "Export", symbol: "square.and.arrow.up",
                                    toolTip: "Export Rows to a File (⇧⌘X)", action: #selector(exportDocuments(_:)), visibilityPriority: .high),
        ]
    }
}
