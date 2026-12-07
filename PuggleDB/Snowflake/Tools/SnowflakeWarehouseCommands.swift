import AppKit
import PuggleDBKit

/// The Snowflake window's operations commands: Connection ▸ Warehouses, Warehouse ▸ (Resume, Suspend, Resize…,
/// Change…, Abort All Queries…, New Warehouse…, Drop Warehouse…), Query History, Running Queries and Time Travel; the
/// Table menu's Clone…, Query As Of… and Data Retention…; the Tools menu's query and restore commands; and the same
/// commands in the explorer's context menus. Each tool opens a tab of its own (`RelationalWorkspaceModel.openTool`),
/// one per connection; each change shows its SQL for review first.
///
/// The warehouse commands act on the warehouse the explorer has selected when the keyboard is there, else on the
/// Warehouses tab's selection, else on the explorer's. Browsing them reads SHOW WAREHOUSES, which wakes none.
extension SnowflakeWindowController {
    /// What the operations tools add to the menu bar.
    static var snowflakeOpsMenuItems: [MenuBuilder.Extra] {
        snowflakeWarehouseMenuItems + snowflakeQueryHistoryMenuItems + snowflakeTimeTravelMenuItems
    }

    /// Whether one of the operations tools' commands can run now; nil for a command that isn't theirs.
    func canPerformSnowflakeOpsCommand(_ action: Selector) -> Bool? {
        canPerformSnowflakeWarehouseCommand(action) ?? canPerformSnowflakeQueryHistoryCommand(action) ?? canPerformSnowflakeTimeTravelCommand(action)
    }

    /// The operations tools' items in the explorer's context menus.
    func addSnowflakeOpsExplorerItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard let kind = SnowflakeExplorerKind(rawValue: node.kind) else { return }
        addSnowflakeWarehouseExplorerItems(kind, node: node, connection: connection, to: menu)
        addSnowflakeTimeTravelExplorerItems(kind, node: node, connection: connection, to: menu)
    }

    /// The signed-in Snowflake connection the tools open on: the explorer's selection's, else the selected tab's, else
    /// the window's only one.
    var snowflakeOpsConnection: RelationalOpenConnection? {
        guard let connection = selectedConnection, connection.snowflakeSession != nil else { return nil }
        return connection
    }

    // MARK: Warehouses

    static var snowflakeWarehouseMenuItems: [MenuBuilder.Extra] {
        typealias F = SnowflakeWindowController
        let submenu = NSMenu(title: "Warehouse")
        [MenuBuilder.item("Resume Warehouse", #selector(F.resumeSnowflakeWarehouse(_:)), symbol: "play.circle"),
         MenuBuilder.item("Suspend Warehouse", #selector(F.suspendSnowflakeWarehouse(_:)), symbol: "pause.circle"),
         MenuBuilder.item("Resize Warehouse…", #selector(F.resizeSnowflakeWarehouse(_:)), symbol: "arrow.up.left.and.arrow.down.right"),
         MenuBuilder.item("Change Warehouse…", #selector(F.changeSnowflakeWarehouse(_:)), symbol: "slider.horizontal.3"),
         MenuBuilder.item("Abort All Queries…", #selector(F.abortSnowflakeWarehouseQueries(_:)), symbol: "xmark.octagon"),
         .separator(),
         MenuBuilder.item("New Warehouse…", #selector(F.newSnowflakeWarehouse(_:)), symbol: "plus"),
         MenuBuilder.item("Drop Warehouse…", #selector(F.dropSnowflakeWarehouse(_:)), symbol: "trash")].forEach(submenu.addItem)
        let warehouse = MenuBuilder.item("Warehouse", nil, symbol: "server.rack")
        warehouse.submenu = submenu
        return [
            MenuBuilder.Extra(menu: .connection, item: .separator()),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Warehouses", #selector(F.showSnowflakeWarehouses(_:)), symbol: "server.rack")),
            MenuBuilder.Extra(menu: .connection, item: warehouse),
        ]
    }

    func canPerformSnowflakeWarehouseCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showSnowflakeWarehouses(_:)):
            return snowflakeOpsConnection != nil
        case #selector(newSnowflakeWarehouse(_:)):
            return snowflakeOpsConnection.map { !$0.isReadOnly } == true
        case #selector(resumeSnowflakeWarehouse(_:)), #selector(suspendSnowflakeWarehouse(_:)), #selector(resizeSnowflakeWarehouse(_:)),
             #selector(changeSnowflakeWarehouse(_:)), #selector(abortSnowflakeWarehouseQueries(_:)), #selector(dropSnowflakeWarehouse(_:)):
            guard let target = snowflakeWarehouseTarget(nil), !target.connection.isReadOnly, target.connection.snowflakeSession != nil else { return false }
            if action == #selector(resumeSnowflakeWarehouse(_:)) { return !target.state.isRunning }
            if action == #selector(suspendSnowflakeWarehouse(_:)) { return target.state != .suspended }
            return true
        default:
            return nil
        }
    }

    private func addSnowflakeWarehouseExplorerItems(_ kind: SnowflakeExplorerKind, node: RelationalExplorerNode, connection: RelationalOpenConnection,
                                                    to menu: RelationalExplorerMenu) {
        switch kind {
        case .warehouses:
            menu.command("Show Warehouses", #selector(showSnowflakeWarehouses(_:)), symbol: "server.rack", in: .open)
            if !connection.isReadOnly { menu.command("New Warehouse…", #selector(newSnowflakeWarehouse(_:)), symbol: "plus", in: .create) }
        case .warehouse:
            let name = node.title
            if !connection.isReadOnly {
                let state = SnowflakeWarehouse.State(node.values["state"] ?? "")
                if !state.isRunning { menu.command("Resume", #selector(resumeSnowflakeWarehouse(_:)), symbol: "play.circle", in: .manage, representedObject: name) }
                if state != .suspended { menu.command("Suspend", #selector(suspendSnowflakeWarehouse(_:)), symbol: "pause.circle", in: .manage, representedObject: name) }
                menu.command("Resize…", #selector(resizeSnowflakeWarehouse(_:)), symbol: "arrow.up.left.and.arrow.down.right", in: .manage, representedObject: name)
                menu.command("Change…", #selector(changeSnowflakeWarehouse(_:)), symbol: "slider.horizontal.3", in: .manage, representedObject: name)
                menu.command("Abort All Queries…", #selector(abortSnowflakeWarehouseQueries(_:)), symbol: "xmark.octagon", in: .manage, representedObject: name)
                menu.command("Drop Warehouse…", #selector(dropSnowflakeWarehouse(_:)), symbol: "trash", in: .remove, representedObject: name)
            }
            menu.command("Show Query History", #selector(showSnowflakeQueryHistory(_:)), symbol: "clock.arrow.circlepath", in: .inspect, representedObject: name)
            menu.command("Show Warehouses", #selector(showSnowflakeWarehouses(_:)), symbol: "server.rack", in: .open)
        default:
            break
        }
    }

    /// The warehouse a command acts on, with its connection and its state as last read: the context menu's row (its
    /// name the item's `representedObject`), else the explorer's selected warehouse when the keyboard is there, else
    /// the Warehouses tab's selection, else the explorer's.
    func snowflakeWarehouseTarget(_ sender: Any?) -> (connection: RelationalOpenConnection, name: String, state: SnowflakeWarehouse.State,
                                                      listed: SnowflakeWarehouse?)? {
        let explorerWarehouse: (connection: RelationalOpenConnection, name: String, state: SnowflakeWarehouse.State, listed: SnowflakeWarehouse?)? = {
            guard let (connection, node) = explorerNode, node.kind == SnowflakeExplorerKind.warehouse.rawValue else { return nil }
            return (connection, node.title, SnowflakeWarehouse.State(node.values["state"] ?? ""), nil)
        }()
        if let name = (sender as? NSMenuItem)?.representedObject as? String, let found = explorerWarehouse, found.name == name { return found }
        if explorerHasKeyboard, let found = explorerWarehouse { return found }
        if let model = workspace.selectedTab?.model as? SnowflakeWarehousesModel, let warehouse = model.selected {
            return (model.connection, warehouse.name, warehouse.state, warehouse)
        }
        return explorerWarehouse
    }

    @objc func showSnowflakeWarehouses(_ sender: Any?) {
        guard let connection = snowflakeOpsConnection else { return }
        openSnowflakeWarehouses(on: connection)
    }

    @discardableResult
    func openSnowflakeWarehouses(on connection: RelationalOpenConnection) -> SnowflakeWarehousesModel {
        workspace.openTool(SnowflakeWarehousesModel.identity, in: connection) { SnowflakeWarehousesModel(connection: connection) }
    }

    @objc func resumeSnowflakeWarehouse(_ sender: Any?) { performSnowflakeWarehouse(.resume, sender) }
    @objc func suspendSnowflakeWarehouse(_ sender: Any?) { performSnowflakeWarehouse(.suspend, sender) }
    @objc func resizeSnowflakeWarehouse(_ sender: Any?) { performSnowflakeWarehouse(.resize, sender) }
    @objc func changeSnowflakeWarehouse(_ sender: Any?) { performSnowflakeWarehouse(.change, sender) }
    @objc func abortSnowflakeWarehouseQueries(_ sender: Any?) { performSnowflakeWarehouse(.abortAllQueries, sender) }
    @objc func dropSnowflakeWarehouse(_ sender: Any?) { performSnowflakeWarehouse(.drop, sender) }

    @objc func newSnowflakeWarehouse(_ sender: Any?) {
        guard let connection = snowflakeOpsConnection, !connection.isReadOnly else { return }
        SnowflakeWarehouseActions.create(on: connection, over: presentingWindow) { [weak self] in self?.snowflakeWarehousesChanged(on: connection) }
    }

    /// Runs a warehouse action on the target: on the warehouse as the Warehouses tab last read it, else as SHOW
    /// WAREHOUSES says now (no warehouse needed).
    private func performSnowflakeWarehouse(_ action: SnowflakeWarehouseActions.Action, _ sender: Any?) {
        guard let target = snowflakeWarehouseTarget(sender), !target.connection.isReadOnly, let session = target.connection.snowflakeSession else { return }
        let connection = target.connection
        let done: () -> Void = { [weak self] in self?.snowflakeWarehousesChanged(on: connection) }
        if let listed = target.listed {
            SnowflakeWarehouseActions.perform(action, on: listed, connection: connection, over: presentingWindow, onDone: done)
            return
        }
        Task {
            do {
                guard let warehouse = try await SnowflakeWarehouses.warehouse(named: target.name, on: session) else {
                    tell("\(target.name) isn’t there any more.", "SHOW WAREHOUSES doesn’t list it: it may have been dropped or renamed, or the role "
                        + "can’t see it.", over: presentingWindow)
                    snowflakeWarehousesChanged(on: connection)
                    return
                }
                SnowflakeWarehouseActions.perform(action, on: warehouse, connection: connection, over: presentingWindow, onDone: done)
            } catch {
                if connection.noteFailure(error) { return }
                tell("\(target.name) couldn’t be read.", OpenConnection.message(error), over: presentingWindow)
            }
        }
    }

    /// After a warehouse changed: the explorer's Warehouses, the Warehouses tab and the session pickers read again.
    func snowflakeWarehousesChanged(on connection: RelationalOpenConnection) {
        explorer.forgetSubtree(of: SnowflakeExplorerKind.warehouses.rawValue, in: connection)
        (workspace.tab(SnowflakeWarehousesModel.identity, in: connection)?.model as? SnowflakeWarehousesModel)?.refresh()
        Task { await sessionModel.refresh(force: true) }
    }
}
