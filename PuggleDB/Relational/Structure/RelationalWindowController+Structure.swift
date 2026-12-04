import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for objects' structure and definitions (Structure area): Structure and Show DDL (shared
/// with PostgreSQL's windows), Script As ▸ (a script of the selected object, `scriptAs` with the kind as the item's
/// tag, see `scriptKinds`), Show Diagram, New Table…, New View… and New Object ▸ (declared beside the explorer's commands,
/// `RelationalWindowController+NewObject.swift`, with `newObjectKinds`), the structure tab's Add Column…, Add Index…,
/// Review Structure Changes…, Discard Structure Changes and Rebuild Table…, Properties… for an index or statistics,
/// and the diagram's zoom, Arrange Diagram Again and Copy Diagram as Image.
///
/// Commands act on the explorer's selection when it names an object, else on the selected tab's object. Structure tabs
/// with changes not applied ask before the window closes, their connection disconnects or PuggleDB quits, as they do
/// before the tab closes.
extension RelationalWindowController {
    /// The selected tab's structure, if it's one.
    var selectedStructure: RelationalStructureModel? { workspace.selectedTab?.structure }

    /// The selected tab's diagram, if it's one.
    var selectedDiagram: RelationalDiagramModel? { workspace.selectedTab?.model as? RelationalDiagramModel }

    /// The kinds of script Script As ▸ offers, in its order; each item's tag is its index here.
    static let scriptKinds = RelationalScriptKind.allCases

    /// The menu item being checked, while `validateMenuItem` asks about it: Script As ▸ and New Object ▸ items are
    /// enabled by their own kind, which only the item knows.
    private static var validatingStructureItem: NSMenuItem?

    // MARK: What commands act on

    /// The connection the structure commands act on: the explorer's selection's, else the selected tab's.
    var structureConnection: RelationalOpenConnection? {
        guard let connection = selectedConnection, connection.session != nil else { return nil }
        return connection
    }

    /// The table-like object a command acts on: the explorer's selected object (or the one the selected node belongs
    /// to), else the selected tab's.
    var structureObject: RelationalObjectRef? {
        if let selection = workspace.treeSelection, selection.connectionID == structureConnection?.id, let object = selection.object { return object }
        guard let tab = workspace.selectedTab, tab.connection === structureConnection else { return nil }
        if let table = tab.table { return table.object }
        if let structure = tab.structure { return structure.object }
        if let ddl = tab.ddl, case .object(let ref, _) = ddl.target { return ref }
        return nil
    }

    /// The object Show DDL and Script As act on: the explorer's selected node's target, else the selected tab's object.
    var structureTarget: RelationalDefinitionTarget? {
        if let selection = workspace.treeSelection, selection.connectionID == structureConnection?.id, let target = selection.target { return target }
        guard let tab = workspace.selectedTab, tab.connection === structureConnection else { return nil }
        if let structure = tab.structure { return .object(structure.object, structure.kind) }
        if let table = tab.table { return .object(table.object, .table) }
        if let ddl = tab.ddl { return ddl.target }
        return nil
    }

    /// The schema a new object goes in: the explorer's selected schema, or the selected object's, else the kind's usual
    /// one ("dbo" for SQL Server).
    var structureSchema: String {
        if let selection = workspace.treeSelection, let target = selection.target, case .schema(_, let name) = target { return name }
        if let object = structureObject, !object.schema.isEmpty { return object.schema }
        return "dbo"
    }

    // MARK: Validation

    /// Whether a structure command can run now; nil for a command that isn't the area's.
    func canPerformStructureCommand(_ action: Selector) -> Bool? {
        let item = Self.validatingStructureItem?.action == action ? Self.validatingStructureItem : nil
        Self.validatingStructureItem = nil
        switch action {
        case #selector(showStructure(_:)):
            return structureConnection != nil && structureObject != nil
        case #selector(showDDL(_:)):
            return structureConnection != nil && structureTarget != nil
        case #selector(scriptAs(_:)):
            guard let connection = structureConnection, let target = structureTarget,
                  let scripting = connection.dialect as? any RelationalScripting else { return false }
            guard let item else { return true }
            return Self.scriptKinds.indices.contains(item.tag) && scripting.scriptKinds(for: target).contains(Self.scriptKinds[item.tag])
        case #selector(showDiagram(_:)):
            return structureConnection != nil && selectedDatabase != nil
        case #selector(newTable(_:)), #selector(addView(_:)):
            return structureConnection.map { !$0.isReadOnly } == true && selectedDatabase != nil
        case #selector(newObject(_:)):
            guard let connection = structureConnection, !connection.isReadOnly, selectedDatabase != nil else { return false }
            guard let kind = item?.representedObject as? String else { return true }
            return canMakeObject(kind, on: connection)
        case #selector(reviewStructureChanges(_:)), #selector(discardStructureChanges(_:)):
            return !(selectedStructure?.edits.isEmpty ?? true) && selectedStructure?.isPlanning == false
        case #selector(rebuildTable(_:)), #selector(addStructureColumn(_:)), #selector(addStructureIndex(_:)):
            return selectedStructure?.canChange == true && selectedStructure?.details != nil
        case #selector(showObjectProperties(_:)):
            return propertiesTarget != nil
        case #selector(zoomDiagramIn(_:)), #selector(zoomDiagramOut(_:)), #selector(zoomDiagramToFit(_:)), #selector(zoomDiagramToActualSize(_:)),
             #selector(arrangeDiagram(_:)), #selector(copyDiagramImage(_:)):
            return selectedDiagram?.layout != nil
        default:
            return nil
        }
    }

    /// Whether New Object ▸ can make a kind of object here now.
    private func canMakeObject(_ kind: String, on connection: RelationalOpenConnection) -> Bool {
        if Self.unusedNewObjectKinds.contains(kind) || !offersNewObject(kind) { return false }
        if Self.ownNewObjectKinds.contains(kind) { return true }
        if kind == "schema" { return canPerform(#selector(newSchema(_:))) }
        guard let structureKind = RelationalStructureKind(connection), structureKind.makes(kind) else { return false }
        if RelationalNewObjectKind.onTable.contains(kind) {
            guard let object = structureObject else { return false }
            return kind == "trigger" || !object.schema.isEmpty || !structureKind.capabilities.contains(.schemas)
        }
        return true
    }

    /// Sets a structure command's item's title just before it shows: Properties… names what it's of, and Script As ▸
    /// remembers its item so only what the selected object can be scripted as is enabled. The title starts as the menu
    /// bar's (`MenuBuilder.followedTitle`).
    func updateStructureItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(scriptAs(_:)), #selector(newObject(_:)):
            Self.validatingStructureItem = menuItem
        case #selector(showObjectProperties(_:)):
            switch propertiesTarget {
            case .index?: menuItem.title = "Index Properties…"
            case .statistics?: menuItem.title = "Statistics Properties…"
            case nil: menuItem.title = "Properties…"
            }
        default:
            break
        }
    }

    /// A shared command (`RelationalWindowController.sharedCommands`) for the selected structure, definition or diagram:
    /// none of them answers one.
    func performStructureCommand(_ action: Selector, sender: Any?) {}

    // MARK: Opening

    /// Table ▸ Structure: the selected table's structure (`RelationalWorkspaceModel.openStructure`).
    @objc func showStructure(_ sender: Any?) {
        guard let connection = structureConnection, let object = structureObject else { return }
        workspace.openStructure(object, in: connection)
    }

    /// Table ▸ Show DDL: the SQL that creates the selected object (`RelationalWorkspaceModel.openDDL`).
    @objc func showDDL(_ sender: Any?) {
        guard let connection = structureConnection, let target = structureTarget else { return }
        workspace.openDDL(target, kind: .create, in: connection)
    }

    /// Table ▸ Script As ▸ CREATE, ALTER, DROP… (the item's tag is the kind's index in `scriptKinds`).
    @objc func scriptAs(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, Self.scriptKinds.indices.contains(item.tag), let connection = structureConnection,
              let target = structureTarget else { return }
        workspace.openDDL(target, kind: Self.scriptKinds[item.tag], in: connection)
    }

    /// Table ▸ Show Diagram: the selected schema's tables (or the selected object's schema's), else the database's,
    /// and their foreign keys (`RelationalWorkspaceModel.openDiagram`).
    @objc func showDiagram(_ sender: Any?) {
        guard let connection = structureConnection, let database = selectedDatabase else { return }
        var schema: String?
        if let selection = workspace.treeSelection, case .schema(_, let name)? = selection.target {
            schema = name
        } else if let object = structureObject, !object.schema.isEmpty, workspace.treeSelection?.kind != "database" {
            schema = object.schema
        }
        workspace.openDiagram(database: database, schema: schema, in: connection)
    }

    // MARK: The structure tab

    /// Table ▸ Review Structure Changes…: the selected structure's pending edits, reviewed as SQL.
    @objc func reviewStructureChanges(_ sender: Any?) {
        selectedStructure?.reviewChanges()
    }

    /// Table ▸ Discard Structure Changes: the selected structure's pending edits, forgotten.
    @objc func discardStructureChanges(_ sender: Any?) {
        selectedStructure?.discardEdits()
    }

    /// Table ▸ Rebuild Table…: the selected structure's columns in a new order, through a rebuild.
    @objc func rebuildTable(_ sender: Any?) {
        selectedStructure?.showRebuildSheet()
    }

    /// Table ▸ Add Column…: a column for the selected structure, kept with its other changes until they're applied.
    @objc func addStructureColumn(_ sender: Any?) {
        guard let structure = selectedStructure else { return }
        structure.section = .columns
        structure.showColumnForm(nil)
    }

    /// Table ▸ Add Index…: an index for the selected structure, kept with its other changes until they're applied.
    @objc func addStructureIndex(_ sender: Any?) {
        guard let structure = selectedStructure else { return }
        structure.section = .indexes
        structure.showsStatistics = false
        structure.showIndexForm()
    }

    /// What Properties… is of: an index or statistics selected in the explorer, or in the selected structure tab.
    enum StructurePropertiesTarget {
        case index(RelationalObjectRef, String)
        case statistics(RelationalObjectRef, String)
    }

    var propertiesTarget: StructurePropertiesTarget? {
        guard structureConnection != nil else { return nil }
        if let selection = workspace.treeSelection, selection.connectionID == structureConnection?.id, let target = selection.target {
            switch target {
            case .index(let ref, let name): return .index(ref, name)
            case .other(let kind, _, _, let name, let parent?) where ["statistics", "statistic"].contains(kind.lowercased()): return .statistics(parent, name)
            default: break
            }
            if selection.kind == "statistic", let object = selection.object { return .statistics(object, selection.node?.title ?? "") }
        }
        if let structure = selectedStructure, structure.section == .indexes {
            if structure.showsStatistics, let name = structure.selectedStatistic { return .statistics(structure.object, name) }
            if !structure.showsStatistics, let name = structure.selectedIndex, structure.details?.indexes.contains(where: { $0.name == name }) == true {
                return .index(structure.object, name)
            }
        }
        return nil
    }

    /// Table ▸ Properties…: the selected index's or statistics' Properties sheet, on the table's structure tab.
    @objc func showObjectProperties(_ sender: Any?) {
        guard let connection = structureConnection, let target = propertiesTarget else { return }
        switch target {
        case .index(let table, let name):
            let structure = workspace.openStructure(table, in: connection)
            whenLoaded(structure) { structure in
                structure.section = .indexes
                structure.showsStatistics = false
                structure.selectedIndex = name
                structure.showIndexProperties(name)
            }
        case .statistics(let table, let name):
            let structure = workspace.openStructure(table, in: connection)
            whenLoaded(structure) { structure in
                structure.section = .indexes
                structure.showsStatistics = true
                structure.selectedStatistic = name
                structure.showStatisticsProperties(name)
            }
        }
    }

    /// Runs `body` once a structure tab has read its table (at once when it has).
    private func whenLoaded(_ structure: RelationalStructureModel, _ body: @escaping (RelationalStructureModel) -> Void) {
        if structure.details == nil, !structure.isLoading { structure.load() }
        guard structure.details == nil else {
            body(structure)
            return
        }
        Task { [weak structure] in
            for _ in 0..<200 {
                guard let structure else { return }
                if structure.details != nil {
                    body(structure)
                    return
                }
                if structure.loadError != nil { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    // MARK: The diagram

    /// View ▸ Zoom In (the diagram in front).
    @objc func zoomDiagramIn(_ sender: Any?) { selectedDiagram?.zoomIn() }

    /// View ▸ Zoom Out.
    @objc func zoomDiagramOut(_ sender: Any?) { selectedDiagram?.zoomOut() }

    /// View ▸ Zoom to Fit.
    @objc func zoomDiagramToFit(_ sender: Any?) { selectedDiagram?.zoomToFit() }

    /// View ▸ Actual Size.
    @objc func zoomDiagramToActualSize(_ sender: Any?) { selectedDiagram?.zoomToActualSize() }

    /// View ▸ Arrange Diagram Again.
    @objc func arrangeDiagram(_ sender: Any?) { selectedDiagram?.arrangeAgain() }

    /// Edit ▸ Copy Diagram as Image.
    @objc func copyDiagramImage(_ sender: Any?) { selectedDiagram?.copyImage() }

    // MARK: New objects

    /// New Table… (`newTable`): a new table in the selected database and schema.
    func structureNewTable(_ sender: Any?) {
        guard let connection = structureConnection, let database = selectedDatabase else { return }
        RelationalNewObjects.newTable(in: database, schema: structureSchema, on: connection, over: presentingWindow)
    }

    /// New View… (`addView`): a new view in the selected database and schema.
    func structureNewView(_ sender: Any?) {
        guard let connection = structureConnection, let database = selectedDatabase else { return }
        RelationalNewObjects.newView(in: database, schema: structureSchema, on: connection, over: presentingWindow)
    }

    /// New Object ▸ a kind (`newObject`): a new object of the kind in the item's `representedObject` (see
    /// `newObjectKinds`), in the selected database and schema, or on the selected table.
    func structureNewObject(_ sender: Any?) {
        guard let kind = (sender as? NSMenuItem)?.representedObject as? String, let connection = structureConnection,
              let database = selectedDatabase else { return }
        if kind == "schema" {
            newSchema(sender)
            return
        }
        if Self.ownNewObjectKinds.contains(kind) {
            makeOwnObject(kind, in: database, table: structureObject, on: connection)
            return
        }
        RelationalNewObjects.newObject(kind, in: database, schema: structureSchema, table: structureObject, on: connection, workspace: workspace,
                                       over: presentingWindow)
    }

    // MARK: Closing and quitting

    /// Before the window closes: structure tabs with changes that haven't been applied ask whether to forget them. False
    /// when it asked (it closes the window itself once answered, so the window's other questions come after).
    func structuresAllowClose(_ sender: NSWindow) -> Bool {
        let edited = workspace.tabs.compactMap(\.structure).filter { !$0.edits.isEmpty }
        guard !edited.isEmpty else { return true }
        askToDiscardStructureChanges(edited, when: "Close the window", over: sender) { sender.performClose(nil) }
        return false
    }

    /// Before a connection disconnects: its structure tabs' changes that haven't been applied are confirmed, then
    /// `disconnect` goes ahead.
    func confirmDiscardingStructureChanges(of id: ConnectionProfile.ID, then disconnect: @escaping () -> Void) {
        let edited = workspace.tabs.filter { $0.connection.id == id }.compactMap(\.structure).filter { !$0.edits.isEmpty }
        guard !edited.isEmpty, let window = presentingWindow else { return disconnect() }
        askToDiscardStructureChanges(edited, when: "Disconnect", over: window, then: disconnect)
    }

    /// Asks whether to forget the changes waiting in some structure tabs before `action`; `proceed` runs once they're
    /// forgotten.
    private func askToDiscardStructureChanges(_ edited: [RelationalStructureModel], when action: String, over window: NSWindow,
                                              then proceed: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = RelationalStructureModel.discardQuestion(edited, before: action)
        alert.informativeText = "The changes haven’t been applied to the server. They’re forgotten when the tabs close."
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            for structure in edited { structure.discardEdits() }
            proceed()
        }
    }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the structure area offers.
    var structurePanels: [RelationalPanel] { [] }

    /// Menu items the structure area adds beyond the menu bar's own (they go at the end of their menus).
    static var structureMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Add Column…", #selector(addStructureColumn(_:)), symbol: "plus")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Add Index…", #selector(addStructureIndex(_:)))),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Review Structure Changes…", #selector(reviewStructureChanges(_:)),
                                                                        symbol: "doc.text.magnifyingglass")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Discard Structure Changes", #selector(discardStructureChanges(_:)))),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Rebuild Table…", #selector(rebuildTable(_:)), symbol: "arrow.triangle.2.circlepath")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Properties…", #selector(showObjectProperties(_:)), symbol: "info.circle")),
            MenuBuilder.Extra(menu: .view, item: MenuBuilder.item("Zoom In", #selector(zoomDiagramIn(_:)), symbol: "plus.magnifyingglass")),
            MenuBuilder.Extra(menu: .view, item: MenuBuilder.item("Zoom Out", #selector(zoomDiagramOut(_:)), symbol: "minus.magnifyingglass")),
            MenuBuilder.Extra(menu: .view, item: MenuBuilder.item("Zoom to Fit", #selector(zoomDiagramToFit(_:)))),
            MenuBuilder.Extra(menu: .view, item: MenuBuilder.item("Actual Size", #selector(zoomDiagramToActualSize(_:)))),
            MenuBuilder.Extra(menu: .view, item: MenuBuilder.item("Arrange Diagram Again", #selector(arrangeDiagram(_:)))),
            MenuBuilder.Extra(menu: .edit, item: MenuBuilder.item("Copy Diagram as Image", #selector(copyDiagramImage(_:)))),
        ]
    }

    /// Toolbar buttons the structure area adds.
    var structureToolbarButtons: [RelationalToolbarButton] { [] }
}

extension RelationalStructureModel {
    /// The question before `action` forgets the changes waiting in some structure tabs: “Close the window without
    /// applying the structure changes to Orders?”
    static func discardQuestion(_ edited: [RelationalStructureModel], before action: String) -> String {
        edited.count == 1 ? "\(action) without applying the structure changes to \(edited[0].object.name)?"
            : "\(action) without applying the structure changes to \(edited.count) tables?"
    }

    /// What PuggleDB asks before it quits with structure changes that haven't been applied in a SQL window; nil when
    /// there are none.
    static func quittingQuestion(_ app: AppModel) -> (title: String, message: String)? {
        let edited = app.relationalWindows.flatMap { $0.workspace.tabs.compactMap(\.structure) }.filter { !$0.edits.isEmpty }
        guard !edited.isEmpty else { return nil }
        return (discardQuestion(edited, before: "Quit"),
                "The changes haven’t been applied to the server. They’re forgotten when PuggleDB quits. To keep them, cancel and apply them first.")
    }

    /// Asks before PuggleDB quits with structure changes that haven't been applied. Nil when there are none.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply? {
        guard let question = quittingQuestion(app) else { return nil }
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.message
        alert.addButton(withTitle: "Quit").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}
