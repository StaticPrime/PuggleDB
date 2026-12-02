import AppKit
import PuggleDBKit

/// What MySQL adds to the shared structure, definition and diagram tabs (Structure area): those tabs are the shared
/// `RelationalStructureModel`, `RelationalDDLModel` and `RelationalDiagramModel`, writing their SQL through the dialect's
/// DDL writer and its structure support (`MySQLStructureDialect.swift`: change plans that name INSTANT, INPLACE or COPY,
/// storage and options, index visibility, templates, diagrams), and their commands (Structure, Show DDL, Script As ▸,
/// New Object ▸, Add Column…, Show Diagram) are the shared ones.
///
/// MySQL's own: New Table… and New View… open MySQL's sheets (a `MySQLTableDraft` with its key, AUTO_INCREMENT, engine and
/// collation; a view's algorithm, privileges and check option), and Table ▸ New Event…, Enable Event and Disable Event
/// work on events, each showing its SQL first. New Object ▸ Procedure…, Function… and Trigger… open templates made for
/// whoever runs them in a console.
extension MySQLWindowController {
    /// Whether one of MySQL's own structure commands can run now; nil for a command that isn't the area's.
    func canPerformMySQLStructureCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(newEvent(_:)):
            return structureConnection.map { !$0.isReadOnly } == true && selectedDatabase != nil
        case #selector(enableEvent(_:)), #selector(disableEvent(_:)):
            guard let (connection, node) = explorerNode, node.kind == MySQLExplorerKind.event.rawValue, connection.session != nil,
                  !connection.isReadOnly else { return false }
            let isEnabled = node.values["status"] == "ENABLED"
            return action == #selector(enableEvent(_:)) ? !isEnabled : isEnabled
        default:
            return nil
        }
    }

    /// Sets one of the area's items' titles just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateMySQLStructureItem(_ menuItem: NSMenuItem) {}

    /// The shared structure commands a MySQL window has no use for, hidden from its menu bar. None.
    static var mySQLStructureUnusedCommands: Set<Selector> { [] }

    /// The inspector panes and drawer panels the area adds to a MySQL window.
    var mySQLStructurePanels: [RelationalPanel] { [] }

    /// Table ▸ New Event…, Enable Event and Disable Event.
    static var mySQLStructureMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("New Event…", #selector(newEvent(_:)), symbol: "calendar.badge.clock")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Enable Event", #selector(enableEvent(_:)), symbol: "play.circle")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Disable Event", #selector(disableEvent(_:)), symbol: "pause.circle")),
        ]
    }

    /// Toolbar buttons the area adds.
    var mySQLStructureToolbarButtons: [RelationalToolbarButton] { [] }

    // MARK: New objects

    /// Table ▸ New Table…: MySQL's sheet, in the selected database.
    override func newTable(_ sender: Any?) {
        guard let connection = structureConnection, !connection.isReadOnly, let database = selectedDatabase else { return }
        MySQLObjectSheets.newTable(in: database, on: connection, over: presentingWindow)
    }

    /// Table ▸ New View…: MySQL's sheet, in the selected database.
    override func addView(_ sender: Any?) {
        guard let connection = structureConnection, !connection.isReadOnly, let database = selectedDatabase else { return }
        MySQLObjectSheets.newView(in: database, on: connection, over: presentingWindow)
    }

    /// Table ▸ New Event…: an event in the selected database.
    @objc func newEvent(_ sender: Any?) {
        guard let connection = structureConnection, !connection.isReadOnly, let database = selectedDatabase else { return }
        MySQLObjectSheets.newEvent(in: database, on: connection, over: presentingWindow)
    }

    // MARK: Events

    /// Table ▸ Enable Event: the selected event runs on its schedule again (ALTER EVENT … ENABLE).
    @objc func enableEvent(_ sender: Any?) { setSelectedEvent(enabled: true) }

    /// Table ▸ Disable Event: the selected event stops running until it's turned on again (ALTER EVENT … DISABLE).
    @objc func disableEvent(_ sender: Any?) { setSelectedEvent(enabled: false) }

    private func setSelectedEvent(enabled: Bool) {
        guard let (connection, node) = explorerNode, node.kind == MySQLExplorerKind.event.rawValue, let database = node.database,
              let dialect = connection.dialect, let runner = RelationalExplorerChangeRunner(connection) else { return }
        let name = node.values["name"] ?? node.title
        let statement = MySQLEventDraft.enable(enabled, database: database, name: name)
        let change = RelationalChange(dialectStatements: [statement], mode: .eachOnItsOwn, database: database, dialect: dialect)
        let state = RelationalChangeState(title: enabled ? "Turn on the event “\(name)”" : "Turn off the event “\(name)”",
                                          message: enabled ? "It runs on its schedule again, while the server’s event scheduler is on."
                                              : "It stays in \(database), but doesn’t run until it’s turned on again.",
                                          actionTitle: enabled ? "Enable Event" : "Disable Event", connection: runner, change: change)
        state.onDone = { RelationalStructureRefresh.objectsChanged(in: database, on: connection) }
        state.present(over: presentingWindow)
    }
}
