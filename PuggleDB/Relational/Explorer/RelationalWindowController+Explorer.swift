import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL window's commands for what the explorer has selected (Explorer area): opening a table (⌘T), making and
/// dropping databases and schemas, renaming, truncating, duplicating and dropping tables and every other kind of object
/// (Rename Table… and Drop Table… take their names from what's selected: "Drop Procedure…"), Select Top Rows, Modify in
/// Console, Show Dependencies and Copy Qualified Name, plus Find in Explorer (⌥⌘F), Filter Explorer… and Reveal in
/// Sidebar (⇧⌘J). Those PostgreSQL's windows have too share their selectors. Every change shows its SQL before it runs
/// (`RelationalChangeState`), and the explorer reads again what it changed. The explorer's inspector pane ("Details":
/// the selected node's properties, description and dependencies) is the area's too. New Object ▸, New Table… and New
/// View… are Structure's (`RelationalWindowController+NewObject`).
extension RelationalWindowController {
    // MARK: What the commands act on

    /// The explorer's selected rows: several, or the one.
    var explorerSelections: [RelationalTreeSelection] {
        workspace.treeSelections.isEmpty ? workspace.treeSelection.map { [$0] } ?? [] : workspace.treeSelections
    }

    /// The selected nodes (connections left out), each with its connection.
    var explorerNodes: [(connection: RelationalOpenConnection, node: RelationalExplorerNode)] {
        explorerSelections.compactMap { selection in
            guard let node = selection.node, let connection = workspace.connection(selection.connectionID) else { return nil }
            return (connection, node)
        }
    }

    /// The one node selected, with its connection; nil when several rows or none are.
    var explorerNode: (connection: RelationalOpenConnection, node: RelationalExplorerNode)? {
        let selections = explorerSelections
        guard selections.count == 1 else { return nil }
        return explorerNodes.first
    }

    /// The selected nodes' targets, when they're all on one connection.
    var explorerTargets: (connection: RelationalOpenConnection, nodes: [RelationalExplorerNode])? {
        let nodes = explorerNodes
        guard let first = nodes.first, nodes.allSatisfy({ $0.connection === first.connection }) else { return nil }
        return (first.connection, nodes.map(\.node))
    }

    /// Connected, and not read-only.
    static func isWritable(_ connection: RelationalOpenConnection?) -> Bool {
        connection.map { $0.session != nil && !$0.isReadOnly } ?? false
    }

    /// A target whose definition is code that can be changed in a console: a view, a routine, a trigger.
    static func isModifiable(_ target: RelationalDefinitionTarget) -> Bool {
        switch target {
        case .object(_, let kind): kind == .view || kind == .materializedView
        case .routine, .trigger: true
        case .other(let kind, _, _, _, _): ["databaseTrigger", "serverTrigger"].contains(kind)
        case .schema, .index: false
        }
    }

    /// Whether a node can be renamed: by the kind's own plans (anything but a schema), else a table-like object.
    static func canRename(_ node: RelationalExplorerNode, on connection: RelationalOpenConnection) -> Bool {
        guard let target = node.target, let dialect = connection.dialect else { return false }
        if dialect is any RelationalExplorerPlanning {
            if case .schema = target { return false }
            return true
        }
        if case .object = target { return true }
        return false
    }

    /// Whether a node can be dropped from the explorer: anything with a definition but a column (the structure tab
    /// drops those).
    static func canDrop(_ node: RelationalExplorerNode) -> Bool {
        node.target != nil && node.kind != RelationalExplorerKinds.column
    }

    /// Whether a database is the system's (master, msdb…): it can't be dropped.
    private func isSystemDatabase(_ name: String, on connection: RelationalOpenConnection) -> Bool {
        connection.database(name)?.isSystem == true
    }

    // MARK: Validation

    /// Whether an explorer command can run now; nil for a command that isn't the area's.
    func canPerformExplorerCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(openSelectedCollection(_:)), #selector(selectTopRows(_:)):
            guard let (connection, node) = explorerNode else { return false }
            return connection.session != nil && node.opensAsTable
        case #selector(addDatabase(_:)):
            return Self.isWritable(selectedConnection)
        case #selector(dropDatabase(_:)):
            guard let (connection, node) = explorerNode, node.kind == RelationalExplorerKinds.database, let name = node.database else { return false }
            return Self.isWritable(connection) && !isSystemDatabase(name, on: connection)
        case #selector(newSchema(_:)):
            guard let connection = selectedConnection, Self.isWritable(connection), let dialect = connection.dialect else { return false }
            return dialect.capabilities.contains(.schemas) && workspace.treeSelection?.database != nil
        case #selector(dropSchema(_:)):
            guard let (connection, node) = explorerNode, node.kind == RelationalExplorerKinds.schema else { return false }
            return Self.isWritable(connection)
        case #selector(renameTable(_:)):
            guard let (connection, node) = explorerNode else { return false }
            return Self.isWritable(connection) && Self.canRename(node, on: connection)
        case #selector(dropTable(_:)):
            guard let (connection, nodes) = explorerTargets, !nodes.isEmpty else { return false }
            if nodes.count > 1, nodes.contains(where: { $0.kind == RelationalExplorerKinds.database || $0.kind == RelationalExplorerKinds.schema }) {
                return false
            }
            return Self.isWritable(connection) && nodes.allSatisfy(Self.canDrop)
                && !nodes.contains { $0.kind == RelationalExplorerKinds.database && isSystemDatabase($0.database ?? "", on: connection) }
        case #selector(truncateTable(_:)):
            guard let (connection, nodes) = explorerTargets, !nodes.isEmpty else { return false }
            return Self.isWritable(connection) && nodes.allSatisfy { if case .object(_, .table)? = $0.target { true } else { false } }
        case #selector(duplicateTable(_:)):
            guard let (connection, node) = explorerNode, case .object(_, .table)? = node.target else { return false }
            return Self.isWritable(connection)
        case #selector(modifyInConsole(_:)):
            guard let (connection, node) = explorerNode, let target = node.target else { return false }
            return connection.session != nil && connection.dialect is any RelationalScripting && Self.isModifiable(target)
        case #selector(showDependencies(_:)):
            guard let (connection, node) = explorerNode, node.target != nil, node.kind != RelationalExplorerKinds.database else { return false }
            return connection.session != nil && connection.dialect is any RelationalScripting
        case #selector(copyQualifiedName(_:)):
            return explorerNodes.contains { $0.connection.dialect != nil && (RelationalExplorerNames.hasName($0.node)) }
        case #selector(findInExplorer(_:)), #selector(filterExplorer(_:)):
            return !workspace.connections.isEmpty
        case #selector(revealInSidebar(_:)):
            return revealTarget != nil
        default:
            return nil
        }
    }

    /// Sets an explorer command's item's title just before it shows ("Drop Procedure…" for a procedure, "Drop 3
    /// Objects…" for several). The title starts as the menu bar's (`MenuBuilder.followedTitle`).
    func updateExplorerItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(renameTable(_:)):
            if let (_, node) = explorerNode, node.target != nil {
                menuItem.title = "Rename \(RelationalExplorerNames.kindName(of: node))…"
            }
        case #selector(dropTable(_:)):
            let nodes = explorerNodes.map(\.node)
            if nodes.count == 1, let node = nodes.first, node.target != nil {
                menuItem.title = "Drop \(RelationalExplorerNames.kindName(of: node))…"
            } else if nodes.count > 1 {
                let kinds = Set(nodes.map(RelationalExplorerNames.kindName(of:)))
                menuItem.title = kinds.count == 1 && kinds.first == "Table" ? "Drop \(nodes.count) Tables…" : "Drop \(nodes.count) Objects…"
            }
        case #selector(truncateTable(_:)):
            let count = explorerNodes.count
            if count > 1 { menuItem.title = "Truncate \(count) Tables…" }
        case #selector(openSelectedCollection(_:)):
            if let (_, node) = explorerNode, case .object(_, let kind)? = node.target, kind != .table {
                menuItem.title = "Open \(kind.displayName) in New Tab"
            }
        case #selector(copyQualifiedName(_:)):
            if explorerNodes.count > 1 { menuItem.title = "Copy Qualified Names" }
        default:
            break
        }
    }

    // MARK: Opening

    /// File ▸ Open Table in New Tab (⌘T): the selected table's or view's rows (`RelationalWorkspaceModel.openTable`).
    @objc func openSelectedCollection(_ sender: Any?) {
        guard let (connection, node) = explorerNode, node.opensAsTable, let object = node.object else { return }
        workspace.openTable(object, in: connection)
    }

    /// Table ▸ Select Top Rows: a new console with the selected table's first thousand rows' SELECT, run.
    @objc func selectTopRows(_ sender: Any?) {
        guard let (connection, node) = explorerNode, node.opensAsTable, let object = node.object, let session = connection.session else { return }
        let isView = node.kind == RelationalExplorerKinds.view || { if case .object(_, .view)? = node.target { true } else { false } }()
        Task {
            do {
                let sql: String
                if let planner = session.dialect as? any RelationalExplorerPlanning {
                    sql = try await planner.explorerSelectTopSQL(object, isView: isView, rows: 1000, session: session)
                } else {
                    sql = session.dialect.pageSQL(RelationalTableQuery(object: object), offset: 0, limit: 1000, identity: [])
                }
                workspace.openConsole(in: connection, database: object.database, script: sql)
                // The console that just opened is the selected tab: Run All runs its one statement.
                performSharedCommand(#selector(runScript(_:)), nil)
            } catch {
                if connection.noteFailure(error) { return }
                tell("The rows of \(object.displayName) couldn’t be selected.", OpenConnection.message(error), over: window)
            }
        }
    }

    /// Table ▸ Modify in Console: the selected view's, routine's or trigger's ALTER, in a new console, ready to change
    /// and run.
    @objc func modifyInConsole(_ sender: Any?) {
        guard let (connection, node) = explorerNode, let target = node.target, Self.isModifiable(target), let session = connection.session,
              let scripting = session.dialect as? any RelationalScripting else { return }
        Task {
            do {
                let script = try await scripting.script(.alter, for: target, options: RelationalScriptOptions(), session: session)
                workspace.openConsole(in: connection, database: target.database ?? node.database, script: script)
            } catch {
                if connection.noteFailure(error) { return }
                tell("\(RelationalExplorerNames.plain(node)) couldn’t be scripted for changing.", OpenConnection.message(error), over: window)
            }
        }
    }

    /// Table ▸ Show Dependencies: what the selected object uses and what uses it, followed as far as they go, in a sheet.
    @objc func showDependencies(_ sender: Any?) {
        guard let (connection, node) = explorerNode, let target = node.target, connection.session != nil else { return }
        RelationalDependenciesSheet.present(for: target, named: node.title, connection: connection, window: self)
    }

    /// Table ▸ Copy Qualified Name: the selected objects' quoted, schema-qualified names (a column's with its table's),
    /// one per line.
    @objc func copyQualifiedName(_ sender: Any?) {
        copyQualifiedNames(to: .general)
    }

    /// Copy Qualified Name onto `pasteboard` (the self-tests give one of their own).
    func copyQualifiedNames(to pasteboard: NSPasteboard) {
        let names = explorerNodes.compactMap { pair -> String? in
            guard let dialect = pair.connection.dialect else { return nil }
            return RelationalExplorerNames.qualifiedWithTable(pair.node, syntax: dialect)
        }
        guard !names.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(names.joined(separator: "\n"), forType: .string)
    }

    // MARK: Finding

    /// Edit ▸ Find in Explorer… (⌥⌘F): the explorer's search field, which searches every database.
    @objc func findInExplorer(_ sender: Any?) {
        if split.splitViewItems.first?.isCollapsed == true { split.splitViewItems.first?.animator().isCollapsed = false }
        explorer.focusSearch()
    }

    /// Edit ▸ Filter Explorer…: the filter under the explorer, for the selected connection.
    @objc func filterExplorer(_ sender: Any?) {
        if split.splitViewItems.first?.isCollapsed == true { split.splitViewItems.first?.animator().isCollapsed = false }
        explorer.focusFilter()
    }

    /// What Reveal in Sidebar shows: a search result selected in the explorer, else the object of the tab in front.
    private var revealTarget: (connection: RelationalOpenConnection, node: RelationalExplorerNode?, object: RelationalObjectRef?)? {
        if explorer.search.isActive, let (connection, node) = explorerNode { return (connection, node, nil) }
        guard let tab = workspace.selectedTab, tab.connection.session != nil else { return nil }
        if let object = tab.table?.object ?? tab.structure?.object ?? tab.ddl?.target.objectRef { return (tab.connection, nil, object) }
        return nil
    }

    /// View ▸ Reveal in Sidebar (⇧⌘J): the explorer's selected search result where it is in the tree, or the tab's
    /// table, opened down to and selected.
    @objc func revealInSidebar(_ sender: Any?) {
        guard let target = revealTarget else { return }
        if split.splitViewItems.first?.isCollapsed == true { split.splitViewItems.first?.animator().isCollapsed = false }
        Task {
            if let node = target.node {
                await explorer.reveal(node, in: target.connection)
            } else if let object = target.object {
                await revealObject(object, in: target.connection)
            }
        }
    }

    /// Finds an object's node with the kind's search, and reveals it; false when it isn't found.
    @discardableResult
    func revealObject(_ object: RelationalObjectRef, in connection: RelationalOpenConnection) async -> Bool {
        guard let session = connection.session else { return false }
        let found = (try? await connection.explorerTree(for: session).search(object.name, session: session, limit: 200)) ?? []
        guard let node = found.first(where: { $0.target?.objectRef == object })
            ?? found.first(where: { $0.object == object && ($0.kind == RelationalExplorerKinds.table || $0.kind == RelationalExplorerKinds.view) })
        else { return false }
        return await explorer.reveal(node, in: connection)
    }

    /// Finds a target's node with the kind's search (a dependency, a new schema), and reveals it.
    @discardableResult
    func revealTarget(_ target: RelationalDefinitionTarget, in connection: RelationalOpenConnection) async -> Bool {
        guard let session = connection.session else { return false }
        let found = (try? await connection.explorerTree(for: session).search(target.name, session: session, limit: 200)) ?? []
        guard let node = found.first(where: { $0.target == target })
            ?? found.first(where: { $0.target?.name == target.name && $0.target?.database == target.database && $0.target.map(Self.sameKind(target)) == true })
        else { return false }
        return await explorer.reveal(node, in: connection)
    }

    /// Whether two targets are the same kind of thing (an object, a routine, a schema…).
    private static func sameKind(_ lhs: RelationalDefinitionTarget) -> (RelationalDefinitionTarget) -> Bool {
        { rhs in
            switch (lhs, rhs) {
            case (.object, .object), (.routine, .routine), (.schema, .schema), (.index, .index), (.trigger, .trigger): true
            case (.other(let left, _, _, _, _), .other(let right, _, _, _, _)): left == right
            default: false
            }
        }
    }

    // MARK: What the area adds to the window

    /// The explorer's inspector pane: the selected node's details.
    var explorerPanels: [RelationalPanel] {
        [RelationalPanel(id: "explorer.details", place: .inspector, title: "Details", symbol: "info.circle") { [weak self] workspace, _ in
            AnyView(RelationalDetailsPane(workspace: workspace, window: self))
        }]
    }

    /// Edit ▸ Find in Explorer… (⌥⌘F) and Filter Explorer…, and View ▸ Reveal in Sidebar (⇧⌘J).
    static var explorerMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .edit, item: MenuBuilder.item("Find in Explorer…", #selector(findInExplorer(_:)), "f", [.command, .option],
                                                                  symbol: "magnifyingglass")),
            MenuBuilder.Extra(menu: .edit, item: MenuBuilder.item("Filter Explorer…", #selector(filterExplorer(_:)),
                                                                  symbol: "line.3.horizontal.decrease.circle")),
            MenuBuilder.Extra(menu: .view, item: MenuBuilder.item("Reveal in Sidebar", #selector(revealInSidebar(_:)), "j", [.command, .shift],
                                                                  symbol: "sidebar.left")),
        ]
    }

    /// Toolbar buttons the explorer adds: none (Refresh and Console are the window's).
    var explorerToolbarButtons: [RelationalToolbarButton] { [] }
}

extension RelationalExplorerNames {
    /// Whether a node has a name Copy Qualified Name can write.
    static func hasName(_ node: RelationalExplorerNode) -> Bool {
        node.target != nil || node.kind == RelationalExplorerKinds.column || node.kind == RelationalExplorerKinds.database
    }
}
