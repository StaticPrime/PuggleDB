import AppKit
import PuggleDBKit

/// The explorer's context menus: what can be done to each kind of row. Most items are the window's commands (they act
/// on the row, which is selected first, and are checked by `PostgresWindowController.canPerformExplorerCommand`); the
/// rest act on the row itself (its `representedObject`).
extension PostgresExplorerController: NSMenuDelegate, NSMenuItemValidation {
    typealias P = PostgresWindowController

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row) as? PostgresTreeItem else { return }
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

    /// The menu for several rows selected together. Tables, views and other relations of one database are exported,
    /// copied, truncated and dropped together (the window's commands, which act on every row selected); any rows
    /// refresh, and have their names copied.
    func buildSeveral(_ menu: NSMenu, rows: [PostgresTreeItem]) {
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
        let relations = rows.compactMap { item -> PGRelation? in if case .relation(_, let relation) = item.kind { relation } else { nil } }
        // Databases told apart scalar by scalar, as PostgreSQL does.
        let places = Set(rows.compactMap { item -> ScalarName? in
            guard case .relation(let id, let relation) = item.kind else { return nil }
            return ScalarName("\(id) \(relation.ref.database)")
        })
        if relations.count == rows.count, places.count == 1 {
            let what = P.severalName(relations.map(\.kind))
            if relations.allSatisfy({ $0.kind.hasRows }) {
                command("Export \(what)…", #selector(P.exportExplorerSelection(_:)), "square.and.arrow.up")
                command("Copy \(what)", #selector(P.copyTables(_:)), "doc.on.doc")
                menu.addItem(.separator())
            }
            local("Refresh", #selector(refreshRowsClicked(_:)), "arrow.clockwise", rows)
            local("Copy Names", #selector(copyText(_:)), nil, relations.map(\.ref.name).joined(separator: "\n"))
            local("Copy Qualified Names", #selector(copyText(_:)), nil, relations.map(\.ref.qualifiedName).joined(separator: "\n"))
            menu.addItem(.separator())
            if relations.allSatisfy({ $0.kind == .table || $0.kind == .partitionedTable }) {
                command("Truncate \(what)…", #selector(P.truncateTable(_:)), "eraser")
            }
            command("Drop \(what)…", #selector(P.dropRelation(_:)), "trash")
        } else {
            local("Refresh", #selector(refreshRowsClicked(_:)), "arrow.clockwise", rows)
        }
    }

    @objc func refreshRowsClicked(_ sender: NSMenuItem) {
        if let rows = sender.representedObject as? [PostgresTreeItem] { refresh(rows) }
    }

    /// Fills `menu` with the row's items (for the context menu, and for the self-test).
    func build(_ menu: NSMenu, for item: PostgresTreeItem) {
        let groups = MenuGroups(menu: menu)
        // The window's commands go to this window's controller, even when another window is key (a right-click
        // doesn't make a window key).
        let window = windowController
        func command(_ title: String, _ action: Selector, _ symbol: String? = nil) {
            let menuItem = Self.item(title, action, symbol)
            menuItem.target = window
            groups.add(menuItem)
        }
        func local(_ title: String, _ action: Selector, _ symbol: String? = nil, _ object: Any? = item) {
            let menuItem = Self.item(title, action, symbol)
            menuItem.target = self
            menuItem.representedObject = object
            groups.add(menuItem)
        }
        func copy(_ title: String, _ text: String) {
            local(title, #selector(copyText(_:)), nil, text)
        }
        func refresh() { local("Refresh", #selector(refreshClicked(_:)), "arrow.clockwise") }
        func transfer() {
            guard let windowController else { return }
            groups.separate()
            let before = menu.numberOfItems
            windowController.addTransferItems(to: menu, for: item)
            if menu.numberOfItems > before {
                // What the hook added is a group of its own.
                if before > 0, menu.item(at: before)?.isSeparatorItem == false { menu.insertItem(.separator(), at: before) }
                groups.separate()
            }
        }

        switch item.kind {
        case .connection(let id):
            refresh()
            command("New Console", #selector(P.newConsole(_:)), "terminal")
            command("New Database…", #selector(P.addDatabase(_:)), "cylinder")
            transfer()
            groups.separate()
            command("Edit Connection…", #selector(P.editSelectedConnection(_:)), "pencil")
            if let connection = workspace.connection(id) {
                copy("Copy Connection String", PostgresConnectionString.format(connection.profile))
            }
            groups.separate()
            command("Disconnect", #selector(P.disconnectSelected(_:)), "eject")
        case .database(_, let name):
            command("New Console", #selector(P.newConsole(_:)), "terminal")
            command("New Schema…", #selector(P.newSchema(_:)), "square.3.layers.3d")
            refresh()
            transfer()
            groups.separate()
            command("Show DDL", #selector(P.showDDL(_:)), "chevron.left.forwardslash.chevron.right")
            copy("Copy Name", name)
            groups.separate()
            command("Drop Database…", #selector(P.dropDatabase(_:)), "trash")
        case .schema(_, _, let schema):
            command("New Table…", #selector(P.newTable(_:)), "tablecells")
            command("New View…", #selector(P.addView(_:)), "eye")
            local("New Console", #selector(newConsoleOnSchema(_:)), "terminal")
            refresh()
            transfer()
            groups.separate()
            command("Show DDL", #selector(P.showDDL(_:)), "chevron.left.forwardslash.chevron.right")
            copy("Copy Name", schema)
            groups.separate()
            command("Drop Schema…", #selector(P.dropSchema(_:)), "trash")
        case .folder(_, _, _, let folder):
            switch folder {
            case .tables: command("New Table…", #selector(P.newTable(_:)), "tablecells")
            case .views: command("New View…", #selector(P.addView(_:)), "eye")
            default: break
            }
            refresh()
            transfer()
        case .relation(_, let relation):
            relationItems(relation, of: item, groups: groups, command: command, local: local, copy: copy, transfer: transfer)
            groups.separate()
            refresh()
        case .function(_, _, let function):
            command("Show DDL", #selector(P.showDDL(_:)), "chevron.left.forwardslash.chevron.right")
            copy("Copy Name", function.name)
            copy("Copy Signature", function.signature)
            transfer()
            groups.separate()
            let what = function.kind == .procedure ? "Procedure" : function.kind == .aggregate ? "Aggregate" : "Function"
            command("Drop \(what)…", #selector(P.dropFunction(_:)), "trash")
            groups.separate()
            refresh()
        case .relationFolder(_, let relation, let folder):
            let isTable = relation.kind == .table || relation.kind == .partitionedTable
            switch folder {
            case .columns where isTable:
                local("Add Column…", #selector(addColumnClicked(_:)), "plus")
            case .constraints where isTable:
                local("Add Foreign Key…", #selector(addForeignKeyClicked(_:)), "key")
                local("Add Check Constraint…", #selector(addCheckClicked(_:)), "checkmark.shield")
                local("Add Unique Constraint…", #selector(addUniqueClicked(_:)), "checkmark.seal")
            case .indexes:
                local("Add Index…", #selector(addIndexClicked(_:)), "plus")
            default:
                break
            }
            if folder != .partitions { command("Open Structure", #selector(P.showStructure(_:)), "list.bullet.rectangle") }
            transfer()
            groups.separate()
            refresh()
        case .column(_, let relation, let column, _):
            let isTable = relationKind(relation, of: item) == .table || relationKind(relation, of: item) == .partitionedTable
            if isTable { local("Edit Column…", #selector(editColumnClicked(_:)), "pencil") }
            local("Show in Structure", #selector(showInStructureClicked(_:)), "list.bullet.rectangle")
            copy("Copy Name", column.name)
            transfer()
            if isTable {
                groups.separate()
                local("Drop Column…", #selector(dropColumnClicked(_:)), "trash")
            }
        case .constraint(_, let relation, let constraint):
            local("Show DDL", #selector(showDDLClicked(_:)), "chevron.left.forwardslash.chevron.right")
            local("Show in Structure", #selector(showInStructureClicked(_:)), "list.bullet.rectangle")
            copy("Copy Name", constraint.name)
            copy("Copy Definition", constraint.definition)
            transfer()
            if relationKind(relation, of: item) != .view {
                groups.separate()
                local("Drop Constraint…", #selector(dropConstraintClicked(_:)), "trash")
            }
        case .index(_, _, let index):
            local("Show DDL", #selector(showDDLClicked(_:)), "chevron.left.forwardslash.chevron.right")
            local("Show in Structure", #selector(showInStructureClicked(_:)), "list.bullet.rectangle")
            local("Reindex…", #selector(reindexClicked(_:)), "arrow.triangle.2.circlepath")
            copy("Copy Name", index.name)
            copy("Copy Definition", index.definition)
            transfer()
            if index.constraint == nil {
                groups.separate()
                local("Drop Index…", #selector(dropIndexClicked(_:)), "trash")
            }
        case .trigger(_, _, let trigger):
            local("Show DDL", #selector(showDDLClicked(_:)), "chevron.left.forwardslash.chevron.right")
            local("Show in Structure", #selector(showInStructureClicked(_:)), "list.bullet.rectangle")
            copy("Copy Name", trigger.name)
            copy("Copy Definition", trigger.definition)
            transfer()
            groups.separate()
            local("Drop Trigger…", #selector(dropTriggerClicked(_:)), "trash")
        case .message(_, _, let retry):
            if retry != nil { local("Try Again", #selector(refreshClicked(_:))) }
        }
    }

    /// A table's, view's, materialized view's or sequence's items.
    private func relationItems(_ relation: PGRelation, of item: PostgresTreeItem, groups: MenuGroups, command: (String, Selector, String?) -> Void,
                               local: (String, Selector, String?, Any?) -> Void, copy: (String, String) -> Void, transfer: () -> Void) {
        let kind = relation.kind
        let isTable = kind == .table || kind == .partitionedTable
        if kind.hasRows { local("Open", #selector(openClicked(_:)), "macwindow.badge.plus", item) }
        if kind != .sequence { command("Structure", #selector(P.showStructure(_:)), "list.bullet.rectangle") }
        command("Show DDL", #selector(P.showDDL(_:)), "chevron.left.forwardslash.chevron.right")
        if kind != .sequence {
            let generate = NSMenuItem(title: "Generate SQL", action: nil, keyEquivalent: "")
            generate.image = NSImage(systemSymbolName: "text.badge.plus", accessibilityDescription: nil)
            let submenu = NSMenu(title: "Generate SQL")
            let kinds: [PostgresSQLTemplates.Kind] = kind == .materializedView ? [.select] : PostgresSQLTemplates.Kind.allCases
            for template in kinds {
                let menuItem = NSMenuItem(title: template.rawValue, action: #selector(generateSQLClicked(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.representedObject = GenerateRequest(relation: relation, kind: template)
                submenu.addItem(menuItem)
            }
            generate.submenu = submenu
            groups.add(generate)
        }
        transfer()
        groups.separate()
        copy("Copy Name", relation.ref.name)
        copy("Copy Qualified Name", relation.ref.qualifiedName)
        groups.separate()
        command("Rename…", #selector(P.renameRelation(_:)), "pencil")
        if kind == .materializedView {
            command("Refresh Materialized View…", #selector(P.refreshMaterializedView(_:)), "arrow.triangle.2.circlepath")
        }
        if isTable || kind == .materializedView {
            let maintenance = NSMenuItem(title: "Maintenance", action: nil, keyEquivalent: "")
            maintenance.image = NSImage(systemSymbolName: "wrench.and.screwdriver", accessibilityDescription: nil)
            let submenu = NSMenu(title: "Maintenance")
            for (title, action) in [("Vacuum…", #selector(P.vacuumTable(_:))), ("Analyze…", #selector(P.analyzeTable(_:))),
                                    ("Reindex…", #selector(P.reindexTable(_:)))] {
                let menuItem = Self.item(title, action, nil)
                menuItem.target = windowController
                submenu.addItem(menuItem)
            }
            maintenance.submenu = submenu
            groups.add(maintenance)
        }
        if isTable { command("Truncate…", #selector(P.truncateTable(_:)), "eraser") }
        command("Drop \(kind.displayName)…", #selector(P.dropRelation(_:)), "trash")
    }

    private static func item(_ title: String, _ action: Selector, _ symbol: String?) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        if let symbol { menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return menuItem
    }

    /// What Generate SQL makes, for which relation.
    final class GenerateRequest: NSObject {
        let relation: PGRelation
        let kind: PostgresSQLTemplates.Kind

        init(relation: PGRelation, kind: PostgresSQLTemplates.Kind) {
            self.relation = relation
            self.kind = kind
        }
    }

    /// Adds items in groups, with a separator between groups that aren't empty.
    final class MenuGroups {
        let menu: NSMenu
        private var startsGroup = false

        init(menu: NSMenu) {
            self.menu = menu
        }

        func add(_ item: NSMenuItem) {
            if startsGroup, menu.numberOfItems > 0, menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
            startsGroup = false
            menu.addItem(item)
        }

        func separate() { startsGroup = true }
    }

    // MARK: Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(editColumnClicked(_:)), #selector(dropColumnClicked(_:)), #selector(addColumnClicked(_:)), #selector(addIndexClicked(_:)),
             #selector(addForeignKeyClicked(_:)), #selector(addCheckClicked(_:)), #selector(addUniqueClicked(_:)),
             #selector(dropConstraintClicked(_:)), #selector(dropIndexClicked(_:)), #selector(dropTriggerClicked(_:)), #selector(reindexClicked(_:)):
            guard let item = menuItem.representedObject as? PostgresTreeItem, let id = item.connectionID,
                  let connection = workspace.connection(id) else { return false }
            return connection.session != nil && !connection.isReadOnly
        case #selector(newConsoleOnSchema(_:)), #selector(openClicked(_:)), #selector(showDDLClicked(_:)), #selector(generateSQLClicked(_:)):
            let id = (menuItem.representedObject as? PostgresTreeItem)?.connectionID ?? workspace.treeSelection?.connectionID
            return id.flatMap { workspace.connection($0)?.session } != nil
        default:
            return true
        }
    }

    // MARK: What the rows' own items do

    /// The row a menu item stands for: its own, or the one selected.
    private func row(_ sender: NSMenuItem) -> PostgresTreeItem? {
        sender.representedObject as? PostgresTreeItem ?? selectedItem
    }

    private func relationKind(_ relation: PGRelationRef, of item: PostgresTreeItem) -> PGRelationKind? {
        item.connectionID.flatMap { workspace.relation(relation, in: $0)?.kind }
    }

    /// The table's details, its connection and the window, for a change to its structure.
    private func structureContext(_ item: PostgresTreeItem) -> (PGTableDetails, PostgresOpenConnection)? {
        let relation: PGRelationRef
        switch item.kind {
        case .relationFolder(_, let table, _): relation = table.ref
        case .column(_, let table, _, _), .constraint(_, let table, _), .index(_, let table, _), .trigger(_, let table, _): relation = table
        default: return nil
        }
        guard let id = item.connectionID, let connection = workspace.connection(id),
              let details = workspace.schemaNode(of: relation, in: id)?.details[ScalarName(relation.name)] else { return nil }
        return (details, connection)
    }

    /// After a change from the explorer: the table's rows here, its structure tabs and DDL read it again.
    private func changed(_ details: PGTableDetails, _ connection: PostgresOpenConnection) -> PostgresStructureActions.Done {
        { [weak self] _ in self?.workspace.structureChanged(details.relation.ref, in: connection) }
    }

    private var hostWindow: NSWindow? { workspace.hostWindow ?? view.window }

    @objc func refreshClicked(_ sender: NSMenuItem) {
        if let item = row(sender) { refresh(item) }
    }

    @objc func copyText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func openClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), case .relation(let id, let relation) = item.kind, relation.kind.hasRows,
              let connection = workspace.connection(id) else { return }
        workspace.openTable(relation.ref, in: connection)
    }

    /// New Console on a schema: a console that starts by putting the schema first in the search path.
    @objc func newConsoleOnSchema(_ sender: NSMenuItem) {
        guard let item = row(sender), case .schema(let id, let database, let schema) = item.kind, let connection = workspace.connection(id) else { return }
        workspace.openConsole(in: connection, database: database, script: PostgresSQLTemplates.searchPath(schema))
    }

    @objc func generateSQLClicked(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? GenerateRequest, let item = selectedItem, let id = item.connectionID,
              let connection = workspace.connection(id), let session = connection.session else { return }
        let relation = request.relation.ref
        if let details = workspace.schemaNode(of: relation, in: id)?.details[ScalarName(relation.name)] {
            openTemplate(request.kind, details.columns, details.rowIdentity, relation: relation, connection: connection)
            return
        }
        Task {
            do {
                let details = try await (connection.catalog?.details ?? PostgresExplorerCatalog.live.details)(relation, session)
                openTemplate(request.kind, details.columns, details.rowIdentity, relation: relation, connection: connection)
            } catch {
                tell("The columns of \(relation.qualifiedName) couldn’t be read.", OpenConnection.message(error), over: hostWindow)
            }
        }
    }

    private func openTemplate(_ kind: PostgresSQLTemplates.Kind, _ columns: [PGColumnInfo], _ key: [String], relation: PGRelationRef,
                              connection: PostgresOpenConnection) {
        workspace.openConsole(in: connection, database: relation.database,
                              script: PostgresSQLTemplates.template(kind, for: relation, columns: columns, key: key))
    }

    @objc func showDDLClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), let id = item.connectionID, let connection = workspace.connection(id) else { return }
        switch item.kind {
        case .constraint(_, let relation, let constraint):
            workspace.openDDL(.constraint(relation, name: constraint.name), named: constraint.name, schema: relation.schema, in: connection)
        case .index(_, let relation, let index):
            workspace.openDDL(.index(relation, name: index.name), named: index.name, schema: relation.schema, in: connection)
        case .trigger(_, let relation, let trigger):
            workspace.openDDL(.trigger(relation, name: trigger.name), named: trigger.name, schema: relation.schema, in: connection)
        default:
            windowController?.showDDL(sender)
        }
    }

    @objc func showInStructureClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), let id = item.connectionID, let connection = workspace.connection(id) else { return }
        switch item.kind {
        case .column(_, let relation, let column, _):
            workspace.openStructure(relation, in: connection).structure?.select(.columns, column.name)
        case .constraint(_, let relation, let constraint):
            workspace.openStructure(relation, in: connection).structure?.select(.constraints, constraint.name)
        case .index(_, let relation, let index):
            workspace.openStructure(relation, in: connection).structure?.select(.indexes, index.name)
        case .trigger(_, let relation, let trigger):
            workspace.openStructure(relation, in: connection).structure?.select(.triggers, trigger.name)
        default:
            break
        }
    }

    @objc func addColumnClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), let (details, connection) = structureContext(item) else { return }
        PostgresStructureActions.addColumn(to: details, connection: connection, over: hostWindow, done: changed(details, connection))
    }

    @objc func editColumnClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), case .column(_, _, let column, _) = item.kind, let (details, connection) = structureContext(item) else { return }
        PostgresStructureActions.editColumn(column, of: details, connection: connection, over: hostWindow, done: changed(details, connection))
    }

    @objc func dropColumnClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), case .column(_, _, let column, _) = item.kind, let (details, connection) = structureContext(item) else { return }
        PostgresStructureActions.dropColumn(column, of: details, connection: connection, over: hostWindow, done: changed(details, connection))
    }

    @objc func addIndexClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), let (details, connection) = structureContext(item) else { return }
        PostgresStructureActions.addIndex(to: details, connection: connection, over: hostWindow, done: changed(details, connection))
    }

    @objc func dropIndexClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), case .index(_, _, let index) = item.kind, let (details, connection) = structureContext(item) else { return }
        PostgresStructureActions.dropIndex(index, of: details, connection: connection, over: hostWindow, done: changed(details, connection))
    }

    @objc func reindexClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), case .index(let id, let relation, let index) = item.kind, let connection = workspace.connection(id) else { return }
        windowController?.reindex(.index(relation, name: index.name), named: index.name, on: connection)
    }

    @objc func addForeignKeyClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), let (details, connection) = structureContext(item) else { return }
        PostgresStructureActions.addForeignKey(to: details, connection: connection, over: hostWindow, done: changed(details, connection))
    }

    @objc func addCheckClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), let (details, connection) = structureContext(item) else { return }
        PostgresStructureActions.addConstraint(.check, to: details, connection: connection, over: hostWindow, done: changed(details, connection))
    }

    @objc func addUniqueClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), let (details, connection) = structureContext(item) else { return }
        PostgresStructureActions.addConstraint(.unique, to: details, connection: connection, over: hostWindow, done: changed(details, connection))
    }

    @objc func dropConstraintClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), case .constraint(_, _, let constraint) = item.kind, let (details, connection) = structureContext(item) else {
            return
        }
        PostgresStructureActions.dropConstraint(constraint, of: details, connection: connection, over: hostWindow, done: changed(details, connection))
    }

    @objc func dropTriggerClicked(_ sender: NSMenuItem) {
        guard let item = row(sender), case .trigger(_, _, let trigger) = item.kind, let (details, connection) = structureContext(item) else { return }
        PostgresStructureActions.dropTrigger(trigger, of: details, connection: connection, over: hostWindow, done: changed(details, connection))
    }
}
