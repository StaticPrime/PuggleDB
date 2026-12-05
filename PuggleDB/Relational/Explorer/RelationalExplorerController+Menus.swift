import AppKit
import PuggleDBKit

/// The explorer's context menus. They act on the row clicked, which is selected first (or on every selected row, when
/// the row clicked is one of several selected), and the explorer takes the keyboard, so the window's commands act on
/// what it has selected rather than on the tab the keyboard was in. Most items are the window's menu-bar commands, sent
/// to the window and enabled as it says (each area answers its own: the explorer's here, Structure's Show DDL and Script
/// As, Transfer's Import and Export, SQL Server's tools); the rest are the explorer's own (Copy Name, Refresh, Reveal in
/// Sidebar).
/// The kind's window adds its own items for the nodes it knows (`RelationalExplorerKindSupport`).
extension RelationalExplorerController: NSMenuDelegate, NSMenuItemValidation {
    typealias Q = RelationalWindowController

    private static let scriptAsMenu = NSUserInterfaceItemIdentifier("RelationalExplorerScriptAs")

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.identifier == Self.scriptAsMenu {
            fillScriptAs(menu)
            return
        }
        guard menu === outline.menu else { return }
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? RelationalExplorerItem else { return }
        prepareMenu(forRow: row)
        build(menu, for: item)
    }

    /// Before a row's context menu shows: the row is selected, unless it's one of several selected already, and the
    /// explorer takes the keyboard, so the menu's window commands (Export…, a kind's table tools) act on the explorer's
    /// rows rather than on the tab the keyboard was in.
    func prepareMenu(forRow row: Int) {
        if !outline.selectedRowIndexes.contains(row) {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        if let window = outline.window, window.firstResponder !== outline { window.makeFirstResponder(outline) }
    }

    /// Fills a menu with a row's items (for the context menu, and for the self-test).
    func build(_ menu: NSMenu, for item: RelationalExplorerItem) {
        let builder = RelationalExplorerMenu(window: windowController)
        addItems(for: item, to: builder)
        if let selection = item.selection, let connection = workspace.connection(item.connectionID),
           let kind = windowController as? any RelationalExplorerKindSupport {
            kind.addExplorerItems(for: selection, connection: connection, to: builder)
        }
        builder.fill(menu)
    }

    /// The rows a context menu acts on: every selected row when the row is one of them, else the row.
    private func rowsActedOn(_ item: RelationalExplorerItem) -> [RelationalExplorerItem] {
        let selected = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? RelationalExplorerItem }
        return selected.contains(item) ? selected : [item]
    }

    private func addItems(for item: RelationalExplorerItem, to menu: RelationalExplorerMenu) {
        switch item.kind {
        case .message(_, _, _, let retry):
            if retry != nil { menu.local("Try Again", #selector(tryAgainClicked(_:)), target: self, in: .refresh, representedObject: item) }
        case .searchGroup:
            break
        case .connection(let id):
            connectionItems(id, to: menu)
        case .node(let id, let node), .result(let id, let node):
            if case .result = item.kind {
                menu.local("Reveal in Sidebar", #selector(revealClicked(_:)), target: self, symbol: "sidebar.left", in: .reveal, representedObject: item)
            }
            guard let connection = workspace.connection(id) else { return }
            let rows = rowsActedOn(item)
            nodeItems(node, connection: connection, isSeveral: rows.count > 1, to: menu)
            menu.local(rows.count > 1 ? "Copy Names" : "Copy Name", #selector(copyNameClicked(_:)), target: self, in: .copy, representedObject: rows)
            if case .node = item.kind, node.isExpandable || node.target != nil || node.object != nil {
                menu.local("Refresh", #selector(refreshClicked(_:)), target: self, symbol: "arrow.clockwise", in: .refresh, representedObject: rows)
            }
            menu.local("Show Details", #selector(showDetailsClicked(_:)), target: self, symbol: "info.circle", in: .refresh)
        }
    }

    private func connectionItems(_ id: ConnectionProfile.ID, to menu: RelationalExplorerMenu) {
        menu.command("New Console", #selector(Q.newConsole(_:)), symbol: "terminal", in: .create)
        menu.command("New Database…", #selector(Q.addDatabase(_:)), symbol: "cylinder", in: .create)
        menu.command("Run SQL File…", #selector(Q.restoreSQLFile(_:)), symbol: "doc.text", in: .transfer)
        menu.command("Paste Tables…", #selector(Q.pasteTables(_:)), symbol: "doc.on.clipboard", in: .transfer)
        menu.local("Filter…", #selector(filterClicked(_:)), target: self, symbol: "line.3.horizontal.decrease.circle", in: .refresh)
        menu.local("Refresh", #selector(refreshClicked(_:)), target: self, symbol: "arrow.clockwise", in: .refresh,
                   representedObject: items[RelationalExplorerItem.connectionKey(id)])
        menu.command("Edit Connection…", #selector(Q.editSelectedConnection(_:)), symbol: "pencil", in: .refresh)
        menu.command("Disconnect", #selector(Q.disconnectSelected(_:)), symbol: "eject", in: .refresh)
    }

    /// A node's shared items: what the contract's kinds (database, schema, table, view, column) offer, and what any
    /// object with a definition does.
    private func nodeItems(_ node: RelationalExplorerNode, connection: RelationalOpenConnection, isSeveral: Bool, to menu: RelationalExplorerMenu) {
        let kindName = RelationalExplorerNames.kindName(of: node)
        let hasScripting = connection.dialect is any RelationalScripting
        switch node.kind {
        case RelationalExplorerKinds.database:
            menu.command("New Console", #selector(Q.newConsole(_:)), symbol: "terminal", in: .create)
            menu.command("New Schema…", #selector(Q.newSchema(_:)), symbol: "folder.badge.plus", in: .create)
            newObjectSubmenu(to: menu)
            transferItems(forContainer: true, to: menu)
            menu.command("Show Diagram", #selector(Q.showDiagram(_:)), symbol: "point.3.connected.trianglepath.dotted", in: .inspect)
            scriptAsSubmenu(node, to: menu)
            menu.command("Rename Database…", #selector(Q.renameTable(_:)), symbol: "pencil", in: .change)
            menu.command("Drop Database…", #selector(Q.dropDatabase(_:)), symbol: "trash", in: .remove)
            return
        case RelationalExplorerKinds.schema:
            menu.command("New Table…", #selector(Q.newTable(_:)), symbol: "tablecells", in: .create)
            menu.command("New View…", #selector(Q.addView(_:)), symbol: "eye", in: .create)
            newObjectSubmenu(to: menu)
            transferItems(forContainer: true, to: menu)
            menu.command("Show Diagram", #selector(Q.showDiagram(_:)), symbol: "point.3.connected.trianglepath.dotted", in: .inspect)
            scriptAsSubmenu(node, to: menu)
            menu.command("Drop Schema…", #selector(Q.dropSchema(_:)), symbol: "trash", in: .remove)
            return
        case "tables":
            menu.command("New Table…", #selector(Q.newTable(_:)), symbol: "tablecells", in: .create)
            menu.command("Import…", #selector(Q.importDocuments(_:)), symbol: "square.and.arrow.down", in: .transfer)
            menu.command("Paste Tables…", #selector(Q.pasteTables(_:)), symbol: "doc.on.clipboard", in: .transfer)
            return
        case "views":
            menu.command("New View…", #selector(Q.addView(_:)), symbol: "eye", in: .create)
            return
        case RelationalExplorerKinds.column:
            if let object = node.object, connection.session != nil {
                menu.local("Show in Structure", #selector(showInStructureClicked(_:)), target: self, symbol: "list.bullet.rectangle", in: .open,
                           representedObject: object)
            }
            menu.command("Copy Qualified Name", #selector(Q.copyQualifiedName(_:)), in: .copy)
            menu.command("Rename Column…", #selector(Q.renameTable(_:)), symbol: "pencil", in: .change)
            return
        default:
            break
        }
        guard let target = node.target else { return }
        if node.opensAsTable {
            menu.command("Open Table", #selector(Q.openSelectedCollection(_:)), symbol: "macwindow.badge.plus", in: .open)
            menu.command("Structure", #selector(Q.showStructure(_:)), symbol: "list.bullet.rectangle", in: .open)
            menu.command("Select Top Rows", #selector(Q.selectTopRows(_:)), symbol: "play", in: .run)
        } else if let object = node.object, target.objectRef != object {
            menu.local("Show in Structure", #selector(showInStructureClicked(_:)), target: self, symbol: "list.bullet.rectangle", in: .open,
                       representedObject: object)
        }
        menu.command("Show DDL", #selector(Q.showDDL(_:)), symbol: "chevron.left.forwardslash.chevron.right", in: .open)
        if RelationalWindowController.isModifiable(target) {
            menu.command("Modify in Console", #selector(Q.modifyInConsole(_:)), symbol: "pencil.and.list.clipboard", in: .open)
        }
        if case .routine(let routine) = target, routine.kind == .procedure {
            menu.command("Execute Procedure…", #selector(Q.executeProcedure(_:)), symbol: "play.circle", in: .run)
        }
        scriptAsSubmenu(node, to: menu)
        if hasScripting, !isSeveral {
            menu.command("Show Dependencies", #selector(Q.showDependencies(_:)), symbol: "arrow.triangle.branch", in: .inspect)
        }
        if case .object(_, let objectKind) = target, objectKind == .table {
            menu.command("Export…", #selector(Q.exportDocuments(_:)), symbol: "square.and.arrow.up", in: .transfer)
            menu.command("Import…", #selector(Q.importDocuments(_:)), symbol: "square.and.arrow.down", in: .transfer)
            menu.command(isSeveral ? "Copy Tables" : "Copy Table", #selector(Q.copyTables(_:)), symbol: "doc.on.doc", in: .transfer)
            if !isSeveral { menu.command("Duplicate Table…", #selector(Q.duplicateTable(_:)), symbol: "plus.square.on.square", in: .transfer) }
            menu.command(isSeveral ? "Truncate Tables…" : "Truncate Table…", #selector(Q.truncateTable(_:)), symbol: "eraser", in: .change)
        } else if node.opensAsTable {
            menu.command("Export…", #selector(Q.exportDocuments(_:)), symbol: "square.and.arrow.up", in: .transfer)
        }
        if node.object != nil || target.objectRef != nil || isSeveral {
            menu.command("Generate Scripts…", #selector(Q.generateScripts(_:)), symbol: "doc.on.doc", in: .transfer)
        }
        menu.command("Copy Qualified Name", #selector(Q.copyQualifiedName(_:)), in: .copy)
        if !isSeveral { menu.command("Rename \(kindName)…", #selector(Q.renameTable(_:)), symbol: "pencil", in: .change) }
        menu.command(isSeveral ? "Drop…" : "Drop \(kindName)…", #selector(Q.dropTable(_:)), symbol: "trash", in: .remove)
    }

    /// New ▸ Table…, View… and the other kinds of object (`newObjectKinds`) the window's kind has, in its words.
    private func newObjectSubmenu(to menu: RelationalExplorerMenu) {
        var items = [RelationalExplorerMenu.item("Table…", #selector(Q.newTable(_:)), "tablecells"),
                     RelationalExplorerMenu.item("View…", #selector(Q.addView(_:)), "eye"), .separator()]
        let unused = menu.window.map { type(of: $0).unusedNewObjectKinds } ?? []
        for kind in RelationalWindowController.newObjectKinds where !unused.contains(kind.id) {
            let item = RelationalExplorerMenu.item(menu.window.map { MenuBuilder.title(kind.title, in: $0.kind) } ?? kind.title, #selector(Q.newObject(_:)))
            item.representedObject = kind.id
            items.append(item)
        }
        for item in items { item.target = menu.window }
        menu.submenu("New", symbol: "plus", in: .create, items: items)
    }

    /// Import… and Export… for a database or schema, and the scripts made from it.
    private func transferItems(forContainer: Bool, to menu: RelationalExplorerMenu) {
        menu.command("Import…", #selector(Q.importDocuments(_:)), symbol: "square.and.arrow.down", in: .transfer)
        menu.command("Export…", #selector(Q.exportDocuments(_:)), symbol: "square.and.arrow.up", in: .transfer)
        menu.command("Paste Tables…", #selector(Q.pasteTables(_:)), symbol: "doc.on.clipboard", in: .transfer)
        menu.command("Generate Scripts…", #selector(Q.generateScripts(_:)), symbol: "doc.on.doc", in: .transfer)
        menu.command("Dump to SQL File…", #selector(Q.dumpToSQLFile(_:)), symbol: "externaldrive", in: .transfer)
        menu.command("Run SQL File…", #selector(Q.restoreSQLFile(_:)), symbol: "doc.text", in: .transfer)
    }

    /// Script As ▸, filled as it opens with what the node can be scripted as (`RelationalScripting.scriptKinds`), in the
    /// words the menu bar uses for the kind (`MenuBuilder.title`): each item is Structure's Script As command, its kind's
    /// index in `scriptKinds` as its tag.
    private func scriptAsSubmenu(_ node: RelationalExplorerNode, to menu: RelationalExplorerMenu) {
        guard node.target != nil else { return }
        let item = RelationalExplorerMenu.item("Script As", nil, "doc.plaintext")
        let submenu = NSMenu(title: "Script As")
        submenu.identifier = Self.scriptAsMenu
        submenu.delegate = self
        // A placeholder, so the submenu shows its arrow before it's filled.
        submenu.addItem(NSMenuItem(title: "Reading…", action: nil, keyEquivalent: ""))
        item.submenu = submenu
        menu.add(item, in: .inspect)
    }

    private func fillScriptAs(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let selection = workspace.treeSelection, let target = selection.target, let connection = workspace.connection(selection.connectionID),
              let scripting = connection.dialect as? any RelationalScripting else { return }
        for kind in scripting.scriptKinds(for: target) {
            guard let index = RelationalWindowController.scriptKinds.firstIndex(of: kind) else { continue }
            let item = NSMenuItem(title: MenuBuilder.title(kind.displayName, in: connection.kind), action: #selector(Q.scriptAs(_:)), keyEquivalent: "")
            item.tag = index
            item.target = windowController
            menu.addItem(item)
        }
    }

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(showInStructureClicked(_:)):
            return workspace.treeSelection.flatMap { workspace.connection($0.connectionID)?.session } != nil
        case #selector(filterClicked(_:)):
            return !filterBar.isHidden
        case #selector(copy(_:)):
            return outline.selectedRowIndexes.contains { (outline.item(atRow: $0) as? RelationalExplorerItem)?.node != nil }
        case #selector(paste(_:)):
            return windowController?.canPerform(#selector(RelationalWindowController.pasteTables(_:))) == true
        default:
            return true
        }
    }

    // MARK: What the explorer's own items do

    @objc func tryAgainClicked(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? RelationalExplorerItem else { return }
        open(item)
    }

    @objc func revealClicked(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? RelationalExplorerItem, let node = item.node,
              let connection = workspace.connection(item.connectionID) else { return }
        Task { await reveal(node, in: connection) }
    }

    /// Refresh: the row clicked reads what's under it again, or every selected row, when it's one of several.
    @objc func refreshClicked(_ sender: NSMenuItem) {
        let rows = sender.representedObject as? [RelationalExplorerItem] ?? (sender.representedObject as? RelationalExplorerItem).map { [$0] } ?? []
        for item in rows {
            guard let connection = workspace.connection(item.connectionID) else { continue }
            if let node = item.node { refresh(node, in: connection) } else { refresh(connection) }
        }
    }

    /// Copy Name: the rows' names as they are (not quoted), one per line.
    @objc func copyNameClicked(_ sender: NSMenuItem) {
        guard let rows = sender.representedObject as? [RelationalExplorerItem] else { return }
        let names = rows.compactMap { $0.node.map(RelationalExplorerNames.plain) }
        guard !names.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(names.joined(separator: "\n"), forType: .string)
    }

    @objc func showDetailsClicked(_ sender: NSMenuItem) {
        workspace.inspector.show("explorer.details")
    }

    @objc func filterClicked(_ sender: NSMenuItem) {
        focusFilter()
    }

    @objc func showInStructureClicked(_ sender: NSMenuItem) {
        guard let object = sender.representedObject as? RelationalObjectRef, let selection = workspace.treeSelection,
              let connection = workspace.connection(selection.connectionID) else { return }
        workspace.openStructure(object, in: connection)
    }
}

extension RelationalExplorerNames {
    /// What a node is, in a menu's words: "Table", "View", "Procedure", "Index", "Check Constraint".
    static func kindName(of node: RelationalExplorerNode) -> String {
        switch node.target {
        case .object(_, let kind)?:
            return kind.displayName
        case .routine(let routine)?:
            switch routine.kind {
            case .procedure: return "Procedure"
            case .aggregate: return "Aggregate"
            default: return "Function"
            }
        case .schema?:
            return "Schema"
        case .index?:
            return "Index"
        case .trigger?:
            return "Trigger"
        case .other(let kind, _, _, _, _)?:
            return words(for: kind)
        case nil:
            return words(for: node.kind)
        }
    }

    /// A kind's words: the ones that read better than its name split at its capitals, else that.
    static func words(for kind: String) -> String {
        let names: [String: String] = [
            "statistic": "Statistics", "xeSession": "Event Session", "eventSession": "Event Session", "storedProcedure": "Procedure",
            "userDefinedDataType": "Type", "userDefinedTableType": "Table Type", "userDefinedType": "Type", "xmlSchemaCollection": "XML Schema Collection",
            "databaseRole": "Role", "fullTextCatalog": "Full-Text Catalog", "fullTextStoplist": "Full-Text Stoplist", "constraint": "Constraint",
            "uniqueKey": "Unique Key",
        ]
        if let name = names[kind] { return name }
        var words: [String] = []
        var current = ""
        for character in kind {
            if character.isUppercase, !current.isEmpty {
                words.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { words.append(current) }
        return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
