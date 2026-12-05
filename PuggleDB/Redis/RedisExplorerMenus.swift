import AppKit
import PuggleDBKit

/// The Redis explorer's context menus: what can be done to each kind of row. Most items are the window's commands (they
/// act on the row, which is selected first, and are checked by `RedisWindowController.validateMenuItem`); the rest act
/// on the row itself (its `representedObject`).
extension RedisExplorerController: NSMenuDelegate, NSMenuItemValidation {
    typealias R = RedisWindowController

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? RedisTreeItem else { return }
        // The menu acts on the row clicked: select it, so the window's commands act on it too. A row that's one of
        // several selected keeps them selected, and the menu acts on them all.
        if !outline.selectedRowIndexes.contains(row) {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        let rows = selectedItems
        if rows.count > 1, rows.contains(item) {
            buildSeveral(menu, rows: rows)
            return
        }
        build(menu, for: item)
    }

    /// The menu for several rows selected together. Databases of one connection are exported (a file each), copied
    /// (each into the database of the same number on the connection chosen) and flushed together, by the window's
    /// commands, which act on every database selected; any rows refresh.
    func buildSeveral(_ menu: NSMenu, rows: [RedisTreeItem]) {
        let window = windowController
        func command(_ title: String, _ action: Selector, _ symbol: String) {
            let menuItem = Self.item(title, action, symbol)
            menuItem.target = window
            menu.addItem(menuItem)
        }
        func local(_ title: String, _ action: Selector, _ symbol: String?, _ object: Any) {
            let menuItem = Self.item(title, action, symbol)
            menuItem.target = self
            menuItem.representedObject = object
            menu.addItem(menuItem)
        }
        let databases = rows.compactMap { item -> Int? in if case .database(_, let database) = item.kind { database } else { nil } }
        guard databases.count == rows.count, Set(rows.compactMap(\.connectionID)).count == 1 else {
            local("Refresh", #selector(refreshRowsClicked(_:)), "arrow.clockwise", rows)
            return
        }
        let what = "\(databases.count.formatted()) Databases"
        command("Export \(what)…", #selector(R.exportSelectedDatabases(_:)), "square.and.arrow.up")
        command("Copy \(what) To…", #selector(R.copySelectedDatabases(_:)), "doc.on.doc")
        menu.addItem(.separator())
        local("Copy Numbers", #selector(copyText(_:)), nil, databases.map(String.init).joined(separator: "\n"))
        local("Refresh", #selector(refreshRowsClicked(_:)), "arrow.clockwise", rows)
        menu.addItem(.separator())
        command("Flush \(what)…", #selector(R.flushDatabase(_:)), "trash")
    }

    /// Fills `menu` with the row's items (for the context menu, and for the self-test).
    func build(_ menu: NSMenu, for item: RedisTreeItem) {
        // The window's commands go to this window's controller, even when another window is key (a right-click doesn't
        // make a window key).
        let window = windowController
        var startsGroup = false
        func add(_ menuItem: NSMenuItem) {
            if startsGroup, menu.numberOfItems > 0, menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
            startsGroup = false
            menu.addItem(menuItem)
        }
        func separate() { startsGroup = true }
        func command(_ title: String, _ action: Selector, _ symbol: String? = nil) {
            let menuItem = Self.item(title, action, symbol)
            menuItem.target = window
            add(menuItem)
        }
        func local(_ title: String, _ action: Selector, _ symbol: String? = nil, _ object: Any? = item) {
            let menuItem = Self.item(title, action, symbol)
            menuItem.target = self
            menuItem.representedObject = object
            add(menuItem)
        }
        func refresh() { local("Refresh", #selector(refreshClicked(_:)), "arrow.clockwise") }
        func showAll(_ id: ConnectionProfile.ID) {
            local("Show All Databases", #selector(showAllDatabasesClicked(_:)), nil, item)
            if let connection = workspace.connection(id) { menu.items.last?.state = connection.showsAllDatabases ? .on : .off }
        }

        switch item.kind {
        case .connection(let id):
            command("Open Browser", #selector(R.openBrowser(_:)), RedisTab.Category.browser.symbol)
            command("New Workbench", #selector(R.newConsole(_:)), RedisTab.Category.workbench.symbol)
            command("Database Analysis", #selector(R.showDatabaseAnalysis(_:)), RedisTab.Category.analysis.symbol)
            separate()
            refresh()
            showAll(id)
            separate()
            command("Edit Connection…", #selector(R.editSelectedConnection(_:)), "pencil")
            separate()
            command("Disconnect", #selector(R.disconnectSelected(_:)), "eject")
        case .database(let id, let database):
            command("Open Browser", #selector(R.openBrowser(_:)), RedisTab.Category.browser.symbol)
            command("New Workbench", #selector(R.newConsole(_:)), RedisTab.Category.workbench.symbol)
            if workspace.connection(id)?.capabilities.search == true, RedisIndexes.supports(database: database) {
                command("Search Indexes", #selector(R.showSearchIndexes(_:)), RedisTab.Category.search.symbol)
            }
            command("Database Analysis", #selector(R.showDatabaseAnalysis(_:)), RedisTab.Category.analysis.symbol)
            separate()
            local("Copy Number", #selector(copyText(_:)), nil, String(database))
            refresh()
            showAll(id)
            separate()
            command("Flush Database…", #selector(R.flushDatabase(_:)), "trash")
        case .searchIndexes:
            command("Search Indexes", #selector(R.showSearchIndexes(_:)), RedisTab.Category.search.symbol)
            separate()
            refresh()
        case .searchIndex(_, _, let name):
            local("Open in Search", #selector(openClicked(_:)), RedisTab.Category.search.symbol)
            local("Copy Name", #selector(copyText(_:)), nil, name)
            separate()
            refresh()
        case .message(_, _, let retry):
            if retry != nil { local("Try Again", #selector(refreshClicked(_:))) }
        }
    }

    private static func item(_ title: String, _ action: Selector, _ symbol: String?) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        if let symbol { menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return menuItem
    }

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(openClicked(_:)):
            let id = (menuItem.representedObject as? RedisTreeItem)?.connectionID
            return id.flatMap { workspace.connection($0)?.session } != nil
        case #selector(showAllDatabasesClicked(_:)):
            guard let id = (menuItem.representedObject as? RedisTreeItem)?.connectionID, let connection = workspace.connection(id) else { return false }
            return connection.session != nil && !connection.isCluster
        default:
            return true
        }
    }

    // MARK: Actions

    private func row(_ sender: NSMenuItem) -> RedisTreeItem? {
        sender.representedObject as? RedisTreeItem
    }

    @objc func refreshClicked(_ sender: NSMenuItem) {
        if let item = row(sender) { refresh(item) }
    }

    @objc func refreshRowsClicked(_ sender: NSMenuItem) {
        if let rows = sender.representedObject as? [RedisTreeItem] { refresh(rows) }
    }

    @objc func copyText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func openClicked(_ sender: NSMenuItem) {
        if let item = row(sender) { open(item) }
    }

    /// Show All Databases: the connection lists every logical database its server has, or (unchecked) only those with
    /// keys and its own.
    @objc func showAllDatabasesClicked(_ sender: NSMenuItem) {
        guard let id = row(sender)?.connectionID, let connection = workspace.connection(id) else { return }
        connection.showsAllDatabases.toggle()
    }
}
