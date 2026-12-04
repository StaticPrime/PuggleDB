import AppKit
import PuggleDBKit

/// What MySQL adds to the shared structure, definition and diagram tabs (Structure area): those tabs are the shared
/// `RelationalStructureModel`, `RelationalDDLModel` and `RelationalDiagramModel`, writing their SQL through the dialect's
/// DDL writer and its structure support (`MySQLStructureDialect.swift`: change plans that name INSTANT, INPLACE or COPY,
/// storage and options, index visibility, templates, diagrams), and their commands (Structure, Show DDL, Script As ▸,
/// New Object ▸, Add Column…, Show Diagram) are the shared ones.
///
/// MySQL's own: New Table… and New View… open MySQL's sheets (a `MySQLTableDraft` with its key, AUTO_INCREMENT, engine and
/// collation; a view's algorithm, privileges and check option); New Object ▸ Procedure…, Function… and Trigger… open theirs
/// (`MySQLStoredProgramSheets`), as Edit Procedure…, Edit Function… and Edit Trigger… do for an existing one; and Table ▸
/// New Event…, Enable Event and Disable Event work on events. Each shows its SQL first, and makes what it makes for whoever
/// runs it. Modify in Console opens a procedure's, function's or trigger's DROP and CREATE, since MySQL can't alter one's
/// body.
extension MySQLWindowController {
    /// Whether one of MySQL's own structure commands can run now; nil for a command that isn't the area's.
    func canPerformMySQLStructureCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(editStoredProgram(_:)):
            return storedProgramToEdit != nil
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

    /// Sets one of the area's items' titles just before it shows: Edit… names what's selected ("Edit Procedure…"). The
    /// title starts as the menu bar's (`MenuBuilder.followedTitle`).
    func updateMySQLStructureItem(_ menuItem: NSMenuItem) {
        guard menuItem.action == #selector(editStoredProgram(_:)), let (_, target) = storedProgramToEdit else { return }
        menuItem.title = Self.editTitle(of: target)
    }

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

    // MARK: Procedures, functions and triggers

    /// The kinds of new object MySQL doesn't have, left out of New Object ▸ and the explorer's New ▸ (a schema is the
    /// database, made with New Database…).
    static var mySQLUnusedNewObjectKinds: Set<String> { ["statistics", "sequence", "synonym", "schema", "type"] }

    /// The kinds of new object made in MySQL's own sheets.
    static var mySQLOwnNewObjectKinds: Set<String> { ["procedure", "function", "trigger"] }

    /// New Object ▸ Index… and Trigger… aren't offered on a view, which has no indexes or triggers in MySQL: the explorer's
    /// view or a node of its own (its columns), else the view in the tab in front, as New Object ▸ finds its table
    /// (`structureObject`).
    func offersMySQLObject(_ kind: String) -> Bool {
        guard kind == "index" || kind == "trigger" else { return true }
        if let selection = workspace.treeSelection, selection.connectionID == structureConnection?.id, selection.object != nil {
            return !(selection.node.map(Self.isViews) ?? false)
        }
        guard let tab = workspace.selectedTab, tab.connection === structureConnection else { return true }
        if let structure = tab.structure { return !structure.isView }
        if let table = tab.table { return table.details?.viewDefinition == nil }
        if let ddl = tab.ddl, case .object(_, .view) = ddl.target { return false }
        return true
    }

    /// New Object ▸ Procedure…, Function… or Trigger… (and the explorer's and the structure tab's): MySQL's sheet.
    func makeMySQLObject(_ kind: String, in database: String, table: RelationalObjectRef?, on connection: RelationalOpenConnection) {
        guard !connection.isReadOnly else { return }
        switch kind {
        case "procedure": MySQLStoredProgramSheets.newRoutine(.procedure, in: database, on: connection, over: presentingWindow)
        case "function": MySQLStoredProgramSheets.newRoutine(.function, in: database, on: connection, over: presentingWindow)
        case "trigger": MySQLStoredProgramSheets.newTrigger(on: table, in: database, on: connection, over: presentingWindow)
        default: break
        }
    }

    /// Opens a procedure, function or trigger in its Edit sheet.
    func editMySQLObject(_ target: RelationalDefinitionTarget, on connection: RelationalOpenConnection) {
        guard !connection.isReadOnly else { return }
        MySQLStoredProgramSheets.edit(target, on: connection, over: presentingWindow)
    }

    /// The procedure, function or trigger Edit… opens: the explorer's selected one, else the one whose definition is in
    /// front; nil on a read-only connection.
    var storedProgramToEdit: (connection: RelationalOpenConnection, target: RelationalDefinitionTarget)? {
        guard let connection = structureConnection, !connection.isReadOnly, let target = structureTarget, MySQLStoredProgramSheets.edits(target) else { return nil }
        return (connection, target)
    }

    /// "Edit Procedure…", "Edit Function…" or "Edit Trigger…".
    static func editTitle(of target: RelationalDefinitionTarget) -> String {
        switch target {
        case .routine(let routine): routine.kind == .procedure ? "Edit Procedure…" : "Edit Function…"
        default: "Edit Trigger…"
        }
    }

    /// Table ▸ Edit Procedure… (Edit Function…, Edit Trigger…): the selected one, as the server has it, in its sheet.
    @objc func editStoredProgram(_ sender: Any?) {
        guard let (connection, target) = storedProgramToEdit else { return }
        editMySQLObject(target, on: connection)
    }

    /// Table ▸ Modify in Console: a view's ALTER, as in every SQL window; a procedure's, function's or trigger's DROP and
    /// CREATE, since MySQL can't alter its body.
    override func modifyInConsole(_ sender: Any?) {
        guard let (connection, node) = explorerNode, let target = node.target, MySQLStoredProgramSheets.edits(target), let session = connection.session,
              let scripting = session.dialect as? any RelationalScripting else {
            super.modifyInConsole(sender)
            return
        }
        Task {
            do {
                let script = try await scripting.script(.dropAndCreate, for: target, options: RelationalScriptOptions(), session: session)
                workspace.openConsole(in: connection, database: target.database ?? node.database, script: script)
            } catch {
                if connection.noteFailure(error) { return }
                tell("\(RelationalExplorerNames.plain(node)) couldn’t be scripted for changing.", OpenConnection.message(error), over: window)
            }
        }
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
