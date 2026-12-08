import AppKit
import PuggleDBKit

/// The Items area of a DynamoDB window: a table's tab (`DynamoDBTableTabModel`), with its items by Query or Scan, the
/// builder, the tree, table and JSON views, and adding, editing and deleting items as pending changes.
///
/// A table opens in its tab on double-click (an index opens a tab reading the index), from the explorer's context menu
/// (Open Table, Add Item…), and with Table ▸ Open Table in New Tab (⌘T). The tab answers the window's shared commands
/// (Run, Stop, Save Query, Count Items, Add Item…, the pages and views); the Item menu's other commands are its views'
/// (`itemsViewActions`). Submit Changes (⇧⌘S), Revert Changes and Preview Requests… send, drop or show its pending changes.
extension DynamoDBWindowController {
    static var dynamoDBItemsMenuItems: [MenuBuilder.Extra] { [] }

    var dynamoDBItemsToolbarButtons: [RelationalToolbarButton] { [] }

    func canPerformDynamoDBItemsCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(openSelectedCollection(_:)):
            return !itemsTargets.isEmpty
        case #selector(addItemToSelectedTable(_:)):
            guard let connection = selectedConnection, !connection.isReadOnly else { return false }
            return itemsTargets.count == 1
        case #selector(submitChanges(_:)):
            return frontItemsTab?.canSubmit ?? false
        case #selector(revertChanges(_:)), #selector(previewChanges(_:)):
            return frontItemsTab.map { !$0.changes.isEmpty } ?? false
        default:
            return nil
        }
    }

    func updateDynamoDBItemsItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(previewChanges(_:)):
            menuItem.title = "Preview Requests…"
        case #selector(submitChanges(_:)):
            if let tab = frontItemsTab, !tab.changes.isEmpty {
                menuItem.title = tab.submitMode == .transaction ? "Submit Changes as a Transaction" : "Submit Changes in Batches"
            } else {
                menuItem.title = "Submit Changes"
            }
        default:
            break
        }
    }

    func dynamoDBItemsExplorerRows(under parent: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> [DynamoDBExplorerRow] { [] }

    /// A table opens its items; an index opens a tab reading it.
    func openDynamoDBItemsNode(_ node: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> Bool {
        switch node {
        case .table(_, let table):
            openItems(of: table, on: connection)
            return true
        case .index(_, let table, let index):
            openItems(of: table, index: index, on: connection)
            return true
        default:
            return false
        }
    }

    func addDynamoDBItemsItems(for rows: [DynamoDBTreeSelection], connection: DynamoDBOpenConnection, to menu: DynamoDBExplorerMenu) {
        let targets = rows.compactMap(Self.itemsTarget)
        guard !targets.isEmpty, targets.count == rows.count else { return }
        if targets.count > 1 {
            menu.command("Open \(targets.count) Tabs", #selector(openSelectedCollection(_:)), symbol: "macwindow.badge.plus", in: .open)
            return
        }
        if targets[0].index != nil {
            menu.command("Open Index", #selector(openSelectedCollection(_:)), symbol: "macwindow.badge.plus", in: .open)
        } else {
            menu.command("Open Table", #selector(openSelectedCollection(_:)), symbol: "macwindow.badge.plus", in: .open)
            menu.command("Add Item…", #selector(addItemToSelectedTable(_:)), symbol: "plus.rectangle", in: .create)
        }
    }
}

extension DynamoDBWindowController {
    /// The commands a table tab's items views answer up the responder chain (Copy Value, Edit Item (JSON)…), which the
    /// menu bar shows in DynamoDB windows (`MenuBuilder`'s view actions). A DynamoDB read has no sort, so Add Field to
    /// Sort isn't one.
    static var itemsViewActions: Set<Selector> {
        [
            #selector(ResultActions.copyValue(_:)), #selector(ResultActions.copyField(_:)), #selector(ResultActions.copyFieldPath(_:)),
            #selector(ResultActions.copyDocuments(_:)), #selector(ResultActions.pasteDocuments(_:)), #selector(ResultActions.viewDocument(_:)),
            #selector(ResultActions.editDocument(_:)), #selector(ResultActions.duplicateDocument(_:)), #selector(ResultActions.deleteDocuments(_:)),
            #selector(ResultActions.editValue(_:)), #selector(ResultActions.addField(_:)), #selector(ResultActions.renameField(_:)),
            #selector(ResultActions.removeField(_:)), #selector(ResultActions.addFieldToQuery(_:)), #selector(ResultActions.addFieldToProjection(_:)),
        ]
    }

    /// The table tab in front, when the tab in front is a table's.
    var frontItemsTab: DynamoDBTableTabModel? {
        workspace.selectedTab?.model as? DynamoDBTableTabModel
    }

    /// A table's tab, or an index's, on a connection: the one open already, brought forward, or a new one.
    @discardableResult
    func openItems(of table: String, index: String? = nil, on connection: DynamoDBOpenConnection) -> DynamoDBTableTabModel {
        let identity = index.map { RelationalTabIdentity.make("items", table, $0) } ?? RelationalTabIdentity.make("items", table)
        let app = app
        return workspace.open(identity: identity, in: connection) {
            DynamoDBTableTabModel(connection: connection, table: table, indexName: index, app: app)
        }
    }

    /// A table or an index the explorer's row is.
    private static func itemsTarget(_ row: DynamoDBTreeSelection) -> (table: String, index: String?)? {
        switch row {
        case .table(_, let table): (table, nil)
        case .index(_, let table, let index): (table, index)
        default: nil
        }
    }

    /// What Open Table opens: the tables and indexes the explorer has selected, else the tab in front's table.
    private var itemsTargets: [(table: String, index: String?)] {
        let rows = workspace.selectedTreeRows.compactMap(Self.itemsTarget)
        if !rows.isEmpty { return rows }
        return selectedTable.map { [($0, nil)] } ?? []
    }

    /// Table ▸ Open Table in New Tab (⌘T), and the explorer's Open Table and Open Index: each selected table's items, or
    /// the index's.
    @objc func openSelectedCollection(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        for target in itemsTargets {
            openItems(of: target.table, index: target.index, on: connection)
        }
    }

    /// The explorer's Add Item…: the table's tab, with the item editor open on a new item.
    @objc func addItemToSelectedTable(_ sender: Any?) {
        guard let connection = selectedConnection, let target = itemsTargets.first else { return }
        openItems(of: target.table, on: connection).requestAdd()
    }

    /// Submit Changes (⇧⌘S): the tab in front's pending changes, as a transaction or in batches as it says.
    @objc func submitChanges(_ sender: Any?) {
        guard let tab = frontItemsTab else { return }
        Task { await tab.submitAsking() }
    }

    /// Revert Changes: the tab in front's pending changes, thrown away.
    @objc func revertChanges(_ sender: Any?) {
        frontItemsTab?.revertAll()
    }

    /// Preview Requests…: the requests Submit would send.
    @objc func previewChanges(_ sender: Any?) {
        guard let tab = frontItemsTab else { return }
        DynamoDBPreviewSheet.show(title: "Requests Submit Sends", text: tab.previewText, over: window)
    }
}

extension DynamoDBTableTabModel {
    /// Submits the pending changes, asking first about deletes as the window does (Settings ▸ Safety).
    func submitAsking() async {
        await submit { [weak self] title, message in
            guard let self, let controller = hostWindow?.windowController as? DynamoDBWindowController else { return true }
            return await controller.confirm(.delete, on: connection, title: title, message: message, action: "Delete")
        }
    }
}

extension DynamoDBWorkspaceModel {
    /// Opens a saved request built in a table's tab (`.dynamoDBRequest`) on a connection, in its table's tab, returning
    /// the tab's model; nil for any other query.
    func loadItemsQuery(_ query: SavedQuery, in connection: DynamoDBOpenConnection) -> (any DynamoDBTabModel)? {
        guard case .dynamoDBRequest(let request) = query.body else { return nil }
        let table = request.tableName.isEmpty ? query.target?.collection ?? "" : request.tableName
        guard !table.isEmpty else { return nil }
        let app = app
        let model = open(identity: RelationalTabIdentity.make("items", table), in: connection) {
            DynamoDBTableTabModel(connection: connection, table: table, app: app)
        }
        model.savedQueryID = query.id
        model.load(request)
        return model
    }
}
