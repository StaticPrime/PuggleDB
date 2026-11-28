import AppKit
import PuggleDBKit

/// Builds the menu bar: PuggleDB, File, Edit, View, Connection, Collection, Document, Query, Window and Help.
/// Commands travel the responder chain: the results views answer the editing ones (Copy Value, Delete…), and the key
/// window answers the rest, acting on the selected tab or what its sidebar has selected. A MongoDB window
/// (`MainWindowController`) and a PostgreSQL one (`PostgresWindowController`) answer the commands they share under
/// the same selectors (`DatabaseWindowController` has the ones every window has); a command only one kind answers is
/// disabled in the other's windows.
enum MenuBuilder {
    typealias W = MainWindowController
    typealias P = PostgresWindowController

    static func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command,
                     symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    static func makeMainMenu() -> NSMenu {
        let main = NSMenu(title: "Main")
        let appItem = NSMenuItem()
        appItem.submenu = makeAppMenu()
        main.addItem(appItem)
        let menus: [(String, [NSMenuItem])] = [
            ("File", fileItems()), ("Edit", editItems()), ("View", viewItems()), ("Connection", connectionItems()),
            ("Collection", collectionItems()), ("Document", documentItems()), ("Query", queryItems()),
        ]
        for (title, items) in menus {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            item.submenu = menu
            main.addItem(item)
        }
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = makeWindowMenu()
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        let helpItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(item("Keyboard Shortcuts", #selector(W.showKeyboardShortcuts(_:)), "/", symbol: "keyboard"))
        helpItem.submenu = helpMenu
        main.addItem(helpItem)
        NSApp.helpMenu = helpMenu
        return main
    }

    static func makeAppMenu() -> NSMenu {
        let menu = NSMenu(title: "PuggleDB")
        menu.addItem(item("About PuggleDB", #selector(AppDelegate.showAboutWindow(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(AppDelegate.showSettings(_:)), ","))
        menu.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        menu.addItem(services)
        menu.addItem(.separator())
        menu.addItem(item("Hide PuggleDB", #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Quit PuggleDB", #selector(NSApplication.terminate(_:)), "q"))
        return menu
    }

    static func makeWindowMenu() -> NSMenu {
        let menu = NSMenu(title: "Window")
        menu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        menu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        menu.addItem(item("PuggleDB", #selector(AppDelegate.showMainWindow(_:)), "0"))
        menu.addItem(item("Operations", #selector(W.showOperations(_:)), "o", [.command, .option]))
        menu.addItem(item("Tasks", #selector(W.showTasks(_:)), "t", [.command, .option]))
        menu.addItem(.separator())
        menu.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        return menu
    }

    private static func fileItems() -> [NSMenuItem] {
        [
            item("Connection Manager…", #selector(W.showConnectionManager(_:)), "n"),
            item("New Connection…", #selector(W.newConnection(_:)), "n", [.command, .shift]),
            .separator(),
            item("Open Collection in New Tab", #selector(W.openSelectedCollection(_:)), "t"),
            item("Open Aggregation Editor", #selector(W.openAggregationEditor(_:)), "a", [.command, .shift]),
            item("Open Shell", #selector(W.openShell(_:)), "l"),
            item("Open SQL", #selector(W.openSQL(_:)), "l", [.command, .shift]),
            item("New Console", #selector(P.newConsole(_:)), "n", [.command, .option]),
            .separator(),
            item("Save Query…", #selector(W.saveQuery(_:)), "s"),
            item("Saved Queries…", #selector(W.showSavedQueries(_:)), "o"),
            .separator(),
            item("Import…", #selector(W.importDocuments(_:)), "i", [.command, .shift]),
            item("Export…", #selector(W.exportDocuments(_:)), "x", [.command, .shift]),
            item("Dump to SQL File…", #selector(P.dumpToSQLFile(_:))),
            item("Restore from SQL File…", #selector(P.restoreSQLFile(_:))),
            .separator(),
            item("Close Tab", #selector(W.closeTab(_:)), "w"),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w", [.command, .shift]),
        ]
    }

    private static func editItems() -> [NSMenuItem] {
        let find = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        let findMenu = NSMenu(title: "Find")
        let findItem = item("Find…", #selector(NSResponder.performTextFinderAction(_:)), "f")
        findItem.tag = NSTextFinder.Action.showFindInterface.rawValue
        let next = item("Find Next", #selector(NSResponder.performTextFinderAction(_:)), "g")
        next.tag = NSTextFinder.Action.nextMatch.rawValue
        let previous = item("Find Previous", #selector(NSResponder.performTextFinderAction(_:)), "g", [.command, .shift])
        previous.tag = NSTextFinder.Action.previousMatch.rawValue
        [findItem, next, previous].forEach(findMenu.addItem)
        find.submenu = findMenu
        return [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Delete", #selector(NSText.delete(_:))),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item("Copy Value", #selector(ResultActions.copyValue(_:)), "c", [.command, .option]),
            item("Copy Field", #selector(ResultActions.copyField(_:))),
            item("Copy Field Path", #selector(ResultActions.copyFieldPath(_:)), "c", [.command, .option, .shift]),
            item("Copy Document", #selector(ResultActions.copyDocuments(_:)), "c", [.command, .shift]),
            item("Paste Documents", #selector(ResultActions.pasteDocuments(_:))),
            .separator(),
            find,
        ]
    }

    private static func viewItems() -> [NSMenuItem] {
        let sidebar = item("Show Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control])
        let fullScreen = item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
        return [
            item("Tree View", #selector(W.showTree(_:)), "1", [.command, .option], symbol: ResultView.tree.symbol),
            item("Table View", #selector(W.showTable(_:)), "2", [.command, .option], symbol: ResultView.table.symbol),
            item("JSON View", #selector(W.showJSON(_:)), "3", [.command, .option], symbol: ResultView.json.symbol),
            item("Record View", #selector(P.showRecordView(_:)), "4", [.command, .option], symbol: "list.bullet.rectangle"),
            .separator(),
            item("Show Visual Query Builder", #selector(W.toggleQueryBuilder(_:)), "b"),
            sidebar,
            .separator(),
            // ⇧⌘[ arrives as "{", so the shortcut is bound to the braces.
            item("Show Previous Tab", #selector(W.showPreviousTab(_:)), "{"),
            item("Show Next Tab", #selector(W.showNextTab(_:)), "}"),
            .separator(),
            fullScreen,
        ]
    }

    private static func connectionItems() -> [NSMenuItem] {
        [
            item("Connection Manager…", #selector(W.showConnectionManager(_:))),
            item("Edit Connection…", #selector(W.editSelectedConnection(_:))),
            item("Disconnect", #selector(W.disconnectSelected(_:)), "d", [.control, .option]),
            item("Refresh Connection", #selector(W.refreshTree(_:))),
            .separator(),
            item("Add Database…", #selector(W.addDatabase(_:))),
            item("Drop Database…", #selector(W.dropDatabase(_:))),
            // PostgreSQL's schemas.
            item("New Schema…", #selector(P.newSchema(_:))),
            item("Drop Schema…", #selector(P.dropSchema(_:))),
            .separator(),
            item("Server Status", #selector(W.showServerStatus(_:)), "s", [.command, .option]),
            item("Current Operations", #selector(W.showCurrentOperations(_:))),
            item("Server Activity", #selector(P.showServerActivity(_:))),
            item("Locks", #selector(P.showServerLocks(_:))),
            item("Server Settings", #selector(P.showServerSettings(_:))),
            .separator(),
            item("Manage Users", #selector(W.manageUsers(_:))),
            item("Manage Roles", #selector(W.manageRoles(_:))),
            item("Privileges", #selector(P.showPrivileges(_:))),
            item("Database Statistics", #selector(W.showDatabaseStatistics(_:))),
            item("Table Health", #selector(P.showTableHealth(_:))),
            item("Query Profiler", #selector(W.showQueryProfiler(_:))),
            .separator(),
            item("Add GridFS Bucket…", #selector(W.addGridFSBucket(_:))),
            item("Open GridFS Bucket", #selector(W.openGridFSBucket(_:))),
            item("Add Files to Bucket…", #selector(W.uploadFilesToBucket(_:))),
            item("Drop GridFS Bucket…", #selector(W.dropGridFSBucket(_:))),
        ]
    }

    private static func collectionItems() -> [NSMenuItem] {
        [
            item("Open in New Tab", #selector(W.openSelectedCollection(_:))),
            .separator(),
            item("Add Collection…", #selector(W.addCollection(_:))),
            item("Add View…", #selector(W.addView(_:))),
            item("Rename Collection…", #selector(W.renameCollection(_:))),
            item("Clear Collection…", #selector(W.clearCollection(_:))),
            item("Drop Collection…", #selector(W.dropCollection(_:))),
            .separator(),
            item("Copy Collection", #selector(W.copyCollections(_:))),
            item("Paste Collections…", #selector(W.pasteCollections(_:))),
            item("Duplicate Collection…", #selector(W.duplicateCollection(_:))),
            item("Copy Table", #selector(P.copyTables(_:))),
            item("Paste Tables…", #selector(P.pasteTables(_:))),
            item("Duplicate Table…", #selector(P.duplicateTable(_:))),
            .separator(),
            item("Indexes", #selector(W.showIndexes(_:)), "i", [.command, .option]),
            item("Validation Rules…", #selector(W.showValidationRules(_:))),
            item("Analyze Schema", #selector(W.analyzeSchema(_:))),
            item("Compare To…", #selector(W.compareCollection(_:))),
            item("Statistics", #selector(W.showCollectionStatistics(_:))),
            // PostgreSQL's tables (Add View… above makes a view in either kind of window).
            .separator(),
            item("New Table…", #selector(P.newTable(_:))),
            item("Structure", #selector(P.showStructure(_:))),
            item("Show DDL", #selector(P.showDDL(_:))),
            item("Rename Table…", #selector(P.renameTable(_:))),
            item("Truncate Table…", #selector(P.truncateTable(_:))),
            item("Drop Table…", #selector(P.dropTable(_:))),
        ]
    }

    private static func documentItems() -> [NSMenuItem] {
        [
            item("Insert Document…", #selector(W.insertDocument(_:)), "d"),
            item("View Document (JSON)…", #selector(ResultActions.viewDocument(_:))),
            item("Edit Document (JSON)…", #selector(ResultActions.editDocument(_:)), "j"),
            item("Duplicate Document", #selector(ResultActions.duplicateDocument(_:))),
            item("Delete Document…", #selector(ResultActions.deleteDocuments(_:))),
            .separator(),
            item("Edit Value / Type…", #selector(ResultActions.editValue(_:)), "e"),
            item("Add Field / Value…", #selector(ResultActions.addField(_:)), "k"),
            item("Rename Field…", #selector(ResultActions.renameField(_:))),
            item("Remove Field…", #selector(ResultActions.removeField(_:))),
            .separator(),
            item("Update Documents…", #selector(W.showUpdateDialog(_:)), "u"),
            item("Delete Documents…", #selector(W.showDeleteDialog(_:))),
            .separator(),
            item("Add Field to Query", #selector(ResultActions.addFieldToQuery(_:))),
            item("Add Field to Projection", #selector(ResultActions.addFieldToProjection(_:))),
            item("Add Field to Sort", #selector(ResultActions.addFieldToSort(_:))),
        ] + postgresRowItems()
    }

    /// A PostgreSQL table tab's rows (Add Row is Insert Document's ⌘D there).
    private static func postgresRowItems() -> [NSMenuItem] {
        // Its action only lets the window say whether there's anything to list.
        let referencing = NSMenuItem(title: "Rows Referencing This", action: #selector(P.openReferencingRows(_:)), keyEquivalent: "")
        referencing.submenu = PostgresReferencingRowsMenu.makeMenu()
        return [
            .separator(),
            item("Duplicate Row", #selector(P.duplicateRows(_:)), "d", [.command, .shift]),
            item("Delete Rows", #selector(P.deleteRows(_:))),
            item("Edit Value…", #selector(P.editCellValue(_:))),
            item("Set NULL", #selector(P.setCellNull(_:))),
            item("Set DEFAULT", #selector(P.setCellDefault(_:))),
            .separator(),
            item("Submit Changes", #selector(P.submitChanges(_:)), "s", [.command, .shift]),
            item("Revert Changes", #selector(P.revertChanges(_:))),
            item("Preview SQL…", #selector(P.previewChanges(_:))),
            .separator(),
            item("Go to Referenced Row", #selector(P.goToReferencedRow(_:))),
            referencing,
        ]
    }

    private static func queryItems() -> [NSMenuItem] {
        let pageSize = NSMenuItem(title: "Page Size", action: nil, keyEquivalent: "")
        let pageSizes = NSMenu(title: "Page Size")
        for size in Pagination.pageSizes {
            let sizeItem = item("\(size)", #selector(W.setPageSize(_:)))
            sizeItem.tag = size
            pageSizes.addItem(sizeItem)
        }
        pageSize.submenu = pageSizes
        return [
            item("Run Query", #selector(W.runQuery(_:)), "\r"),
            item("Run Entire Script", #selector(W.runScript(_:)), "\r", [.command, .shift]),
            item("Refresh", #selector(W.refreshSelected(_:)), "r"),
            item("Stop", #selector(W.stopQuery(_:)), "."),
            item("Count Documents", #selector(W.countDocuments(_:))),
            item("Explain", #selector(W.explainQuery(_:)), "e", [.command, .shift]),
            item("Explain Analyze", #selector(P.explainAnalyze(_:)), "e", [.command, .option, .shift]),
            item("Show Query Code", #selector(W.showQueryCode(_:))),
            item("Clear Query", #selector(W.clearQuery(_:))),
            .separator(),
            item("Format SQL", #selector(P.formatSQL(_:)), "f", [.command, .option, .shift]),
            item("Comment or Uncomment Lines", #selector(P.toggleComment(_:)), "/", [.command, .option]),
            .separator(),
            item("Commit Transaction", #selector(P.commitTransaction(_:)), "\r", [.command, .option]),
            item("Roll Back Transaction", #selector(P.rollbackTransaction(_:)), ".", [.command, .option]),
            .separator(),
            item("Query History…", #selector(W.showQueryHistory(_:)), "y"),
            item("Open Query in Aggregation Editor", #selector(W.openQueryInAggregationEditor(_:))),
            item("Open Query in Console", #selector(P.openQueryInConsole(_:))),
            .separator(),
            item("First Page", #selector(W.firstPage(_:)), "[", [.command, .option]),
            item("Previous Page", #selector(W.previousPage(_:)), "["),
            item("Next Page", #selector(W.nextPage(_:)), "]"),
            item("Last Page", #selector(W.lastPage(_:)), "]", [.command, .option]),
            pageSize,
        ]
    }
}

// MARK: - Following the window in front

extension MenuBuilder {
    /// The results' commands only MongoDB's views answer (a PostgreSQL grid answers Copy Value too).
    private static let mongoResultActions: Set<Selector> = [
        #selector(ResultActions.copyField(_:)), #selector(ResultActions.copyFieldPath(_:)), #selector(ResultActions.copyDocuments(_:)),
        #selector(ResultActions.pasteDocuments(_:)), #selector(ResultActions.viewDocument(_:)), #selector(ResultActions.editDocument(_:)),
        #selector(ResultActions.duplicateDocument(_:)), #selector(ResultActions.deleteDocuments(_:)), #selector(ResultActions.editValue(_:)),
        #selector(ResultActions.addField(_:)), #selector(ResultActions.renameField(_:)), #selector(ResultActions.removeField(_:)),
        #selector(ResultActions.addFieldToQuery(_:)), #selector(ResultActions.addFieldToProjection(_:)), #selector(ResultActions.addFieldToSort(_:)),
    ]

    /// Menus and commands named for MongoDB, and what a PostgreSQL window calls them (as its explorer does).
    private static let postgresNames: [String: String] = [
        "Collection": "Table", "Document": "Row", "Add Database…": "New Database…", "Add View…": "New View…",
        "Open Collection in New Tab": "Open Table in New Tab",
    ]

    /// The kind of database whose window in front the menu bar follows; nil until a window comes forward.
    @MainActor private static var followedKind: DatabaseKind?

    /// The kind of database a command belongs to: the one whose windows alone answer it, else nil (both kinds' windows
    /// answer it, or neither does, as with the app's own commands and the text views').
    private static func kind(of action: Selector) -> DatabaseKind? {
        let mongo = W.instancesRespond(to: action) || mongoResultActions.contains(action)
        let postgres = P.instancesRespond(to: action)
        guard mongo != postgres else { return nil }
        return mongo ? .mongoDB : .postgreSQL
    }

    /// The menu bar for the kind of database in the window in front: the other kind's commands are hidden, and a
    /// PostgreSQL window's menus and commands are named in its words (the Table and Row menus, New Database…).
    @MainActor static func follow(_ kind: DatabaseKind) {
        guard kind != followedKind, let main = NSApp.mainMenu else { return }
        followedKind = kind
        let mongoNames = Dictionary(uniqueKeysWithValues: postgresNames.map { ($1, $0) })
        func name(_ title: String) -> String? {
            kind == .postgreSQL ? postgresNames[title] : mongoNames[title]
        }
        for top in main.items {
            guard let menu = top.submenu, menu !== NSApp.servicesMenu else { continue }
            if let renamed = name(menu.title) {
                menu.title = renamed
                top.title = renamed
            }
            for item in menu.items where !item.isSeparatorItem {
                if let renamed = name(item.title) { item.title = renamed }
                if let action = item.action, let owner = self.kind(of: action) { item.isHidden = owner != kind }
            }
            hideLoneSeparators(in: menu)
        }
    }

    /// Hides separators with nothing shown between them and the one before, or before or after everything shown.
    private static func hideLoneSeparators(in menu: NSMenu) {
        var afterSeparator = true
        for item in menu.items {
            if item.isSeparatorItem {
                item.isHidden = afterSeparator
                afterSeparator = true
            } else if !item.isHidden {
                afterSeparator = false
            }
        }
        if let last = menu.items.last(where: { !$0.isHidden }), last.isSeparatorItem { last.isHidden = true }
    }
}

/// The commands the results views answer, for the menus' selectors.
@objc protocol ResultActions {
    func copyValue(_ sender: Any?)
    func copyField(_ sender: Any?)
    func copyFieldPath(_ sender: Any?)
    func copyDocuments(_ sender: Any?)
    func pasteDocuments(_ sender: Any?)
    func viewDocument(_ sender: Any?)
    func editDocument(_ sender: Any?)
    func duplicateDocument(_ sender: Any?)
    func deleteDocuments(_ sender: Any?)
    func editValue(_ sender: Any?)
    func addField(_ sender: Any?)
    func renameField(_ sender: Any?)
    func removeField(_ sender: Any?)
    func addFieldToQuery(_ sender: Any?)
    func addFieldToProjection(_ sender: Any?)
    func addFieldToSort(_ sender: Any?)
}
