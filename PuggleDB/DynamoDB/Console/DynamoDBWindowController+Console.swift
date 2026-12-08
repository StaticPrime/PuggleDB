import AppKit
import PuggleDBKit

/// The PartiQL console's place in a DynamoDB window: File ▸ New PartiQL Console (⌥⌘N) and the toolbar's Console on the
/// selected connection (starting from a SELECT of the table or index selected), the explorer's New PartiQL Console for a
/// connection, table or index, Query ▸ Run as Batch and Run as Transaction, Format PartiQL and Comment or Uncomment
/// Lines, and saved PartiQL queries opened from the Query Manager. Run, Run All, Stop, Save Query, Query History and
/// Show Query Code are the window's shared commands, which the console answers as the selected tab.
extension DynamoDBWindowController {
    /// The console in front, when the selected tab is one.
    var selectedConsole: DynamoDBConsoleModel? { workspace.selectedTab?.model as? DynamoDBConsoleModel }

    static var dynamoDBConsoleMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .query, item: MenuBuilder.item("Run as Batch", #selector(runPartiQLBatch(_:)))),
            MenuBuilder.Extra(menu: .query, item: MenuBuilder.item("Run as Transaction", #selector(runPartiQLTransaction(_:)))),
        ]
    }

    /// The toolbar's Console is the window's own (`ToolbarItem.newConsole`).
    var dynamoDBConsoleToolbarButtons: [RelationalToolbarButton] { [] }

    func canPerformDynamoDBConsoleCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(newConsole(_:)):
            return selectedConnection != nil
        case #selector(runPartiQLBatch(_:)), #selector(runPartiQLTransaction(_:)):
            return selectedConsole.map { !$0.isBusy } ?? false
        case #selector(formatSQL(_:)), #selector(toggleComment(_:)):
            return selectedConsole != nil
        default:
            return nil
        }
    }

    /// Format is Format PartiQL in a DynamoDB window.
    func updateDynamoDBConsoleItem(_ menuItem: NSMenuItem) {
        if menuItem.action == #selector(formatSQL(_:)) { menuItem.title = "Format PartiQL" }
    }

    func dynamoDBConsoleExplorerRows(under parent: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> [DynamoDBExplorerRow] { [] }

    func openDynamoDBConsoleNode(_ node: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> Bool { false }

    /// New PartiQL Console, for a connection, a table or an index (one row).
    func addDynamoDBConsoleItems(for rows: [DynamoDBTreeSelection], connection: DynamoDBOpenConnection, to menu: DynamoDBExplorerMenu) {
        guard rows.count == 1 else { return }
        switch rows[0] {
        case .connection, .table, .index:
            menu.command("New PartiQL Console", #selector(newConsole(_:)), symbol: "terminal", in: .create)
        case .areaRow:
            break
        }
    }

    // MARK: Commands

    /// File ▸ New PartiQL Console (⌥⌘N) and the toolbar's Console: a console on the selected connection, starting from a
    /// SELECT of the table (or index) selected in the explorer.
    @objc func newConsole(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        var table: String?
        var index: String?
        if let selection = workspace.treeSelection, selection.connectionID == connection.id {
            switch selection {
            case .table(_, let name): table = name
            case .index(_, let name, let indexName): (table, index) = (name, indexName)
            case .connection, .areaRow: break
            }
        }
        openConsole(on: connection, table: table, index: index)
    }

    /// Opens a new console on `connection`, starting from a SELECT of `table` (or its `index`) when one is given.
    @discardableResult
    func openConsole(on connection: DynamoDBOpenConnection, table: String? = nil, index: String? = nil, script: String? = nil) -> DynamoDBConsoleModel {
        workspace.openConsole(on: connection, table: table, index: index, script: script)
    }

    /// Query ▸ Run as Batch: the console's selection, or all of it, in one BatchExecuteStatement.
    @objc func runPartiQLBatch(_ sender: Any?) { selectedConsole?.runAsBatch() }

    /// Query ▸ Run as Transaction: the console's selection, or all of it, in one ExecuteTransaction.
    @objc func runPartiQLTransaction(_ sender: Any?) { selectedConsole?.runAsTransaction() }

    /// Query ▸ Format PartiQL (⌥⇧⌘F).
    @objc func formatSQL(_ sender: Any?) { selectedConsole?.formatPartiQL() }

    /// Query ▸ Comment or Uncomment Lines (⌥⌘/).
    @objc func toggleComment(_ sender: Any?) { selectedConsole?.toggleComment() }
}

extension DynamoDBWorkspaceModel {
    /// A new console tab on `connection`, starting from `script`, or from a SELECT of `table` (or its `index`).
    @discardableResult
    func openConsole(on connection: DynamoDBOpenConnection, table: String? = nil, index: String? = nil, script: String? = nil) -> DynamoDBConsoleModel {
        let start = script ?? table.map { table in
            "SELECT * FROM " + DynamoDBPartiQLLiteral.name(table) + (index.map { "." + DynamoDBPartiQLLiteral.name($0) } ?? "")
        } ?? ""
        let model = open(identity: nil, in: connection) {
            DynamoDBConsoleModel(connection: connection, workspace: self, table: table, script: start)
        }
        model.editorSelection = NSRange(location: (start as NSString).length, length: 0)
        return model
    }

    /// A saved PartiQL query opened from the Query Manager: a console with its script, on the table it was saved on.
    func loadConsoleQuery(_ query: SavedQuery, in connection: DynamoDBOpenConnection) -> (any DynamoDBTabModel)? {
        guard case .dynamoDBPartiQL(let text) = query.body else { return nil }
        let model = openConsole(on: connection, table: query.target?.collection, script: text)
        model.markSaved(as: query.id)
        model.editorSelection = NSRange(location: 0, length: 0)
        return model
    }
}
