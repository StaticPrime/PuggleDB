import AppKit
import PuggleDBKit

/// The PostgreSQL window's commands that move rows: Import, Export, Dump and Restore, and copying, pasting and
/// duplicating tables (⌘C and ⌘V in the explorer copy and paste tables, as they do collections in a MongoDB window).
/// They act on what the explorer has selected (or, from its context menu, the row clicked), or on the selected table
/// tab when the tabs have the keyboard. Import and Export share the MongoDB window's selectors.
extension PostgresWindowController {
    func canPerformTransferCommand(_ action: Selector) -> Bool? {
        let selection = workspace.treeSelection
        let several = workspace.treeSelections.count > 1
        switch action {
        case #selector(exportDocuments(_:)):
            return exportsSeveralRelations ? severalRelations?.relations.allSatisfy(\.kind.hasRows) ?? false : canExport(selection)
        case #selector(importDocuments(_:)):
            if several, focusedTableTab == nil, severalRowsPlace == nil { return false }
            return writableConnection(for: several ? severalRowsPlace : selection) != nil
        case #selector(dumpToSQLFile(_:)):
            return several ? severalDumpScope != nil : dumpScope(for: selection) != nil
        case #selector(restoreSQLFile(_:)):
            return writableConnection(for: selection) != nil
        case #selector(copyTables(_:)):
            return selectedTablesToCopy != nil
        case #selector(pasteTables(_:)):
            return PostgresTableClipboard.read() != nil && pastePlace(selection) != nil
        case #selector(duplicateTable(_:)):
            return tableToDuplicate(selection) != nil
        case #selector(copy(_:)):
            return isExplorerFocused && selectedTablesToCopy != nil
        case #selector(paste(_:)):
            return isExplorerFocused && PostgresTableClipboard.read() != nil && pastePlace(selection) != nil
        default:
            return nil
        }
    }

    /// Whether the keyboard is in the explorer rather than the tabs.
    var isExplorerFocused: Bool {
        guard let responder = window?.firstResponder as? NSView, explorer.isViewLoaded else { return false }
        return responder.isDescendant(of: explorer.view)
    }

    /// The selected tab when the tabs have the keyboard (or nothing is selected in the explorer) and it's connected.
    private var focusedTab: PostgresTab? {
        guard let tab = workspace.selectedTab, tab.connection.session != nil, !isExplorerFocused || workspace.treeSelection == nil else { return nil }
        return tab
    }

    /// The focused tab, when it's a table's.
    private var focusedTableTab: PostgresTab? {
        focusedTab?.table != nil ? focusedTab : nil
    }

    /// The result a focused console shows, with its console.
    private var focusedConsoleResult: (PostgresConsoleModel, PostgresConsoleResult)? {
        guard let console = focusedTab?.console, let result = console.shownResult, !result.rows.isEmpty else { return nil }
        return (console, result)
    }

    /// Whether Export… exports the rows selected together in the explorer, rather than what a focused tab shows.
    var exportsSeveralRelations: Bool {
        workspace.treeSelections.count > 1 && focusedTableTab == nil && focusedConsoleResult == nil
    }

    /// Where Import aims with several rows selected: the schema they're all in, else their database, else their
    /// connection; nil when they're on several connections.
    var severalRowsPlace: PostgresTreeSelection? {
        let rows = workspace.treeSelections
        guard rows.count > 1, let first = rows.first, rows.allSatisfy({ $0.connectionID == first.connectionID }) else { return nil }
        func shared(_ name: (PostgresTreeSelection) -> String?) -> String? {
            guard let value = name(first), rows.allSatisfy({ name($0).map { ScalarName.same($0, value) } ?? false }) else { return nil }
            return value
        }
        guard let database = shared(\.database) else { return .connection(first.connectionID) }
        guard let schema = shared(\.schema) else { return .database(first.connectionID, database) }
        return .schema(first.connectionID, database: database, schema: schema)
    }

    /// A selection's connection when it's connected and may be written to.
    func writableConnection(for selection: PostgresTreeSelection?) -> PostgresOpenConnection? {
        guard let connection = adminConnection(for: selection), !connection.isReadOnly else { return nil }
        return connection
    }

    /// The relations of a schema the explorer has listed, those of `folder` when given; a partition's rows are its
    /// table's, so partitions are left out.
    private func listedRelations(_ connection: PostgresOpenConnection, database: String, schema: String,
                                 folder: PostgresObjectFolder? = nil) -> [PGRelation]? {
        guard let relations = connection.database(database)?.schema(schema)?.relations else { return nil }
        return relations.filter { relation in
            guard relation.partitionOf == nil else { return false }
            if let folder { return folder.holds(relation.kind) }
            return [.table, .partitionedTable].contains(relation.kind)
        }
    }

    /// A schema's tables, listing them when the explorer hasn't yet.
    private func tables(of schema: String, in database: String, on connection: PostgresOpenConnection) async -> [PGRelationRef] {
        if let listed = listedRelations(connection, database: database, schema: schema) { return listed.map(\.ref) }
        guard let session = connection.session,
              let relations = try? await PostgresCatalog.relations(in: schema, database: database, session: session) else { return [] }
        return relations.filter { $0.partitionOf == nil && [.table, .partitionedTable].contains($0.kind) }.map(\.ref)
    }

    // MARK: Export

    func canExport(_ selection: PostgresTreeSelection?) -> Bool {
        if focusedTableTab != nil || focusedConsoleResult != nil { return true }
        guard let selection, adminConnection(for: selection) != nil else { return false }
        switch selection {
        case .relation(_, let ref): return relationKind(ref, on: selection.connectionID)?.hasRows ?? true
        case .folder(_, _, _, let folder): return folder != .functions && folder != .sequences
        case .schema, .database: return true
        case .connection, .function: return false
        }
    }

    /// Export… exports what the focused tab shows (a table tab's rows, a console's result), else what the explorer has
    /// selected (every relation, when several are).
    @objc func exportDocuments(_ sender: Any?) {
        if let table = focusedTableTab?.table {
            table.export()
        } else if let (console, result) = focusedConsoleResult {
            console.export(result)
        } else {
            exportExplorerSelection(sender)
        }
    }

    /// Opens the Export sheet for what a selection holds: a table's rows, or a folder's, a schema's or a database's tables.
    func export(_ selection: PostgresTreeSelection?) {
        guard let selection, let connection = adminConnection(for: selection) else { return }
        switch selection {
        case .relation(_, let ref):
            PostgresExportSheet.show(source: .relation(ref, nil), connection: connection, over: window)
        case .folder(_, let database, let schema, let folder):
            let refs = (listedRelations(connection, database: database, schema: schema, folder: folder) ?? []).filter { $0.kind.hasRows }.map(\.ref)
            guard !refs.isEmpty else { return alert("There’s nothing to export.", "The \(folder.rawValue.lowercased()) folder is empty.") }
            PostgresExportSheet.show(source: .relations(refs), connection: connection, over: window, name: schema)
        case .schema(_, let database, let schema):
            Task {
                let refs = await tables(of: schema, in: database, on: connection)
                guard !refs.isEmpty else { return alert("There’s nothing to export.", "\(schema) has no tables.") }
                PostgresExportSheet.show(source: .relations(refs), connection: connection, over: window, name: schema)
            }
        case .database(_, let database):
            guard let session = connection.session else { return }
            Task {
                do {
                    let refs = try await PostgresCatalog.allRelations(in: database, session: session)
                        .filter { $0.partitionOf == nil && [.table, .partitionedTable].contains($0.kind) && !Self.isSystemSchema($0.ref.schema) }
                        .map(\.ref)
                    guard !refs.isEmpty else { return alert("There’s nothing to export.", "\(database) has no tables.") }
                    PostgresExportSheet.show(source: .relations(refs), connection: connection, over: window, name: database)
                } catch {
                    alert("The tables couldn’t be listed.", OpenConnection.message(error))
                }
            }
        case .connection, .function:
            break
        }
    }

    static func isSystemSchema(_ schema: String) -> Bool {
        schema == "information_schema" || schema.hasPrefix("pg_")
    }

    private func relationKind(_ ref: PGRelationRef, on id: ConnectionProfile.ID) -> PGRelationKind? {
        workspace.connection(id)?.database(ref.database)?.schema(ref.schema)?.relations?.first { $0.ref == ref }?.kind
    }

    // MARK: Import

    @objc func importDocuments(_ sender: Any?) {
        if let tab = focusedTableTab, let relation = tab.relation, !tab.connection.isReadOnly {
            PostgresImportSheet.show(connection: tab.connection, database: relation.database, schema: relation.schema, table: relation.name, over: window)
            return
        }
        // Several rows selected: into the schema (or database) they share, the table chosen in the sheet.
        if workspace.treeSelections.count > 1 {
            if let place = severalRowsPlace { importRows(into: place) }
            return
        }
        importRows(into: workspace.treeSelection)
    }

    /// Opens the Import sheet aimed at a selection: a table, or a new table in its schema (a database's `public`), with
    /// `file` read straight away, or `files` (several at once).
    func importRows(into selection: PostgresTreeSelection?, file: URL? = nil, files: [URL] = []) {
        guard let connection = writableConnection(for: selection) else {
            if let selection, let connection = workspace.connection(selection.connectionID), connection.isReadOnly {
                alert("“\(connection.name)” is read-only.", "PuggleDB never writes to a read-only connection.")
            }
            return
        }
        let database = adminDatabase(for: selection, on: connection)
        var table: String?
        if case .relation(_, let ref)? = selection, [.table, .partitionedTable, .foreignTable].contains(relationKind(ref, on: connection.id) ?? .table) {
            table = ref.name
        }
        PostgresImportSheet.show(connection: connection, database: database, schema: selection?.schema ?? "public", table: table, file: file, files: files,
                                 over: window)
    }

    // MARK: Dump and restore

    @objc func dumpToSQLFile(_ sender: Any?) {
        if workspace.treeSelections.count > 1 {
            if let (connection, scope) = severalDumpScope { PostgresDumpSheet.show(scope: scope, connection: connection, over: window) }
            return
        }
        dump(workspace.treeSelection)
    }

    /// What Dump writes for several rows selected: the tables and views among the relations selected, or the schemas
    /// selected, when they're all of one database.
    var severalDumpScope: (connection: PostgresOpenConnection, scope: PGDumpJob.Scope)? {
        if let (connection, relations) = severalRelations {
            let refs = relations.filter { $0.kind != .sequence }.map(\.ref)
            return refs.isEmpty ? nil : (connection, .relations(refs))
        }
        let rows = workspace.treeSelections
        guard rows.count > 1, let first = rows.first, let database = first.database, let connection = adminConnection(for: first) else { return nil }
        var schemas: [String] = []
        for row in rows {
            guard case .schema(let id, let rowDatabase, let schema) = row, id == first.connectionID, ScalarName.same(rowDatabase, database) else { return nil }
            schemas.append(schema)
        }
        return (connection, .schemas(database: database, schemas))
    }

    /// What Dump writes for a selection: a database, a schema, a folder's tables, a table.
    func dumpScope(for selection: PostgresTreeSelection?) -> PGDumpJob.Scope? {
        guard let connection = adminConnection(for: selection) else { return nil }
        switch selection {
        case .relation(let id, let ref)?:
            guard relationKind(ref, on: id) != .sequence else { return .schemas(database: ref.database, [ref.schema]) }
            return .relations([ref])
        case .folder(_, let database, let schema, let folder)?:
            let refs = (listedRelations(connection, database: database, schema: schema, folder: folder) ?? []).map(\.ref)
            return folder == .tables && !refs.isEmpty ? .relations(refs) : .schemas(database: database, [schema])
        case .schema(_, let database, let schema)?, .function(_, let database, let schema, _)?:
            return .schemas(database: database, [schema])
        case .database(_, let database)?:
            return .database(database)
        case .connection?, nil:
            return .database(adminDatabase(for: selection, on: connection))
        }
    }

    func dump(_ selection: PostgresTreeSelection?) {
        guard let connection = adminConnection(for: selection), let scope = dumpScope(for: selection) else { return }
        PostgresDumpSheet.show(scope: scope, connection: connection, over: window)
    }

    @objc func restoreSQLFile(_ sender: Any?) {
        restore(into: workspace.treeSelection)
    }

    func restore(into selection: PostgresTreeSelection?, file: URL? = nil) {
        guard let connection = writableConnection(for: selection) else { return }
        PostgresRestoreSheet.show(connection: connection, database: adminDatabase(for: selection, on: connection), file: file, over: window)
    }

    // MARK: Copy and paste

    /// The tables Copy takes from a selection: a table or view, a folder's, a schema's.
    func tablesToCopy(_ selection: PostgresTreeSelection?) -> (PostgresOpenConnection, [PGRelationRef])? {
        guard let selection, let connection = adminConnection(for: selection) else { return nil }
        let refs: [PGRelationRef]
        switch selection {
        case .relation(let id, let ref):
            guard relationKind(ref, on: id)?.hasRows ?? true else { return nil }
            refs = [ref]
        case .folder(_, let database, let schema, let folder):
            guard folder != .functions, folder != .sequences else { return nil }
            refs = (listedRelations(connection, database: database, schema: schema, folder: folder) ?? []).map(\.ref)
        case .schema(_, let database, let schema):
            refs = (listedRelations(connection, database: database, schema: schema) ?? []).map(\.ref)
        case .connection, .database, .function:
            return nil
        }
        return refs.isEmpty ? nil : (connection, refs)
    }

    /// The tables Copy takes from what the explorer has selected: the relations selected together (when every one
    /// has rows), else the one row's.
    var selectedTablesToCopy: (PostgresOpenConnection, [PGRelationRef])? {
        guard workspace.treeSelections.count > 1 else { return tablesToCopy(workspace.treeSelection) }
        guard let (connection, relations) = severalRelations, relations.allSatisfy(\.kind.hasRows) else { return nil }
        return (connection, relations.map(\.ref))
    }

    @objc func copyTables(_ sender: Any?) {
        guard let (connection, refs) = selectedTablesToCopy else { return }
        PostgresTableClipboard(connection: connection, tables: refs).write()
    }

    func copyTables(from selection: PostgresTreeSelection?) {
        guard let (connection, refs) = tablesToCopy(selection) else { return }
        PostgresTableClipboard(connection: connection, tables: refs).write()
    }

    /// Where pasting onto a selection puts tables: a schema (a table's or folder's), a database (its schema asked), a
    /// connection (both asked).
    func pastePlace(_ selection: PostgresTreeSelection?) -> (connection: PostgresOpenConnection, database: String?, schema: String?)? {
        guard let selection, let connection = writableConnection(for: selection) else { return nil }
        switch selection {
        case .connection: return (connection, nil, nil)
        case .database(_, let database): return (connection, database, nil)
        default: return (connection, selection.database, selection.schema)
        }
    }

    @objc func pasteTables(_ sender: Any?) {
        pasteTables(onto: workspace.treeSelection)
    }

    func pasteTables(onto selection: PostgresTreeSelection?) {
        guard let clipboard = PostgresTableClipboard.read(), let place = pastePlace(selection) else { return }
        paste(clipboard, into: place.connection, database: place.database, schema: place.schema)
    }

    /// Tables dropped on (or pasted onto) a schema, database or connection in the explorer.
    func paste(_ clipboard: PostgresTableClipboard, into connection: PostgresOpenConnection, database: String?, schema: String?) {
        guard !connection.isReadOnly else {
            alert("“\(connection.name)” is read-only.", "PuggleDB never writes to a read-only connection.")
            return
        }
        PostgresPasteTablesSheet.show(clipboard, into: connection, database: database, schema: schema, over: window)
    }

    /// ⌘C in the explorer copies the selected tables.
    @objc func copy(_ sender: Any?) {
        guard isExplorerFocused else { return }
        copyTables(sender)
    }

    /// ⌘V in the explorer pastes copied tables onto the selected schema.
    @objc func paste(_ sender: Any?) {
        guard isExplorerFocused else { return }
        pasteTables(onto: workspace.treeSelection)
    }

    func tableToDuplicate(_ selection: PostgresTreeSelection?) -> (PostgresOpenConnection, PGRelationRef)? {
        guard case .relation(let id, let ref)? = selection, let connection = writableConnection(for: selection),
              [.table, .partitionedTable].contains(relationKind(ref, on: id) ?? .table) else { return nil }
        return (connection, ref)
    }

    @objc func duplicateTable(_ sender: Any?) {
        duplicateTable(at: workspace.treeSelection)
    }

    func duplicateTable(at selection: PostgresTreeSelection?) {
        guard let (connection, ref) = tableToDuplicate(selection) else { return }
        PostgresPasteTablesSheet.duplicate(ref, in: connection, over: window)
    }

    /// The menu bar's titles, for what's selected: "Copy 4 Tables", "Paste 2 Tables…". The explorer's menus keep theirs.
    func retitleTransferItem(_ item: NSMenuItem) {
        guard MenuBuilder.followedTitle(of: item) != nil else { return }
        switch item.action {
        case #selector(copyTables(_:)):
            let count = selectedTablesToCopy?.1.count ?? 1
            item.title = count == 1 ? "Copy Table" : "Copy \(count) Tables"
        case #selector(pasteTables(_:)):
            let count = PostgresTableClipboard.read()?.tables.count ?? 0
            item.title = count == 1 ? "Paste Table…" : "Paste Tables…"
        default:
            break
        }
    }
}
