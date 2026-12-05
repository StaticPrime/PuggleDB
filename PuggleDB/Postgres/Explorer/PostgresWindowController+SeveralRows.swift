import AppKit
import PuggleDBKit

/// The PostgreSQL window's commands for several rows selected in the explorer (Shift-click, ⌘-click). Export, Copy,
/// Truncate and Drop act on every table, view and other relation selected, when they're all of one database on one
/// connection; Refresh acts on every row. The commands for one object (Structure, Show DDL, Rename, Vacuum, Drop
/// Schema…) wait until one row is selected.
extension PostgresWindowController {
    /// The relations selected when several rows are, and they're all relations of one database on one connected
    /// connection, as the explorer listed them; nil otherwise.
    var severalRelations: (connection: PostgresOpenConnection, relations: [PGRelation])? {
        let rows = workspace.treeSelections
        guard rows.count > 1, let first = rows.first, let database = first.database, let connection = workspace.connection(first.connectionID),
              connection.session != nil else { return nil }
        var relations: [PGRelation] = []
        for row in rows {
            guard case .relation(let id, let ref) = row, id == connection.id, ScalarName.same(ref.database, database),
                  let relation = workspace.relation(ref, in: id) else { return nil }
            relations.append(relation)
        }
        return (connection, relations)
    }

    /// Commands for one object: with several rows selected in the explorer they wait.
    static let singleRowCommands: Set<Selector> = [
        #selector(showStructure(_:)), #selector(showDDL(_:)), #selector(renameRelation(_:)), #selector(renameTable(_:)),
        #selector(refreshMaterializedView(_:)), #selector(vacuumTable(_:)), #selector(analyzeTable(_:)), #selector(reindexTable(_:)),
        #selector(duplicateTable(_:)), #selector(dropDatabase(_:)), #selector(dropSchema(_:)), #selector(dropFunction(_:)),
        #selector(pasteTables(_:)), #selector(paste(_:)), #selector(showPrivileges(_:)),
    ]

    /// Whether a command can run with several rows selected; nil for one that doesn't care (or that the transfer
    /// commands answer), or when one row or none is.
    func canPerformSeveralRowsCommand(_ action: Selector) -> Bool? {
        guard workspace.treeSelections.count > 1 else { return nil }
        if Self.singleRowCommands.contains(action) { return false }
        let several = severalRelations
        let writable = several.map { !$0.connection.isReadOnly } ?? false
        let kinds = several?.relations.map(\.kind) ?? []
        switch action {
        case #selector(exportExplorerSelection(_:)):
            return several != nil && kinds.allSatisfy(\.hasRows)
        case #selector(truncateTable(_:)):
            return writable && kinds.allSatisfy { $0 == .table || $0 == .partitionedTable }
        case #selector(dropTable(_:)):
            return writable && kinds.allSatisfy { $0 == .table || $0 == .partitionedTable || $0 == .foreignTable }
        case #selector(dropRelation(_:)):
            return writable
        default:
            return nil
        }
    }

    /// The menu bar's titles for several relations selected: "Truncate 3 Tables…". The title goes back to the menu
    /// bar's own with one selected. Items the menu bar didn't build (the explorer's menus) keep theirs.
    func retitleSeveralRowsItem(_ menuItem: NSMenuItem) {
        guard let followed = MenuBuilder.followedTitle(of: menuItem), let action = menuItem.action else { return }
        let formats: [Selector: String] = [
            #selector(exportDocuments(_:)): "Export %@…", #selector(truncateTable(_:)): "Truncate %@…", #selector(dropTable(_:)): "Drop %@…",
        ]
        guard let format = formats[action] else { return }
        if let (_, relations) = severalRelations, action != #selector(exportDocuments(_:)) || exportsSeveralRelations {
            menuItem.title = String(format: format, Self.severalName(relations.map(\.kind)))
        } else if menuItem.title != followed {
            menuItem.title = followed
        }
    }

    /// "3 Tables", "2 Views", "4 Objects" for relations of several kinds.
    static func severalName(_ kinds: [PGRelationKind]) -> String {
        let count = kinds.count.formatted()
        if kinds.allSatisfy({ $0 == .table || $0 == .partitionedTable || $0 == .foreignTable }) { return "\(count) Tables" }
        if kinds.allSatisfy({ $0 == .view }) { return "\(count) Views" }
        if kinds.allSatisfy({ $0 == .materializedView }) { return "\(count) Materialized Views" }
        if kinds.allSatisfy({ $0 == .sequence }) { return "\(count) Sequences" }
        return "\(count) Objects"
    }

    /// The relations' names in a sentence, with their schemas when they're in more than one: "orders, customers and
    /// returns".
    static func describe(_ refs: [PGRelationRef]) -> String {
        let inSeveralSchemas = refs.map(\.schema).uniqueByScalars().count > 1
        return SeveralRows.list(refs.map { inSeveralSchemas ? $0.schema + "." + $0.name : $0.name })
    }

    // MARK: Export

    /// Export… from the explorer's menu: the relations selected together, whatever has the keyboard; one row's, when
    /// one is selected.
    @objc func exportExplorerSelection(_ sender: Any?) {
        guard workspace.treeSelections.count > 1 else { return export(workspace.treeSelection) }
        exportSeveralRelations()
    }

    /// Opens Export for the relations selected together, a file each; returns its state (for the self-test).
    @discardableResult
    func exportSeveralRelations() -> PostgresExportState? {
        guard let (connection, relations) = severalRelations, relations.allSatisfy(\.kind.hasRows) else { return nil }
        return PostgresExportSheet.show(source: .relations(relations.map(\.ref)), connection: connection, over: window)
    }

    // MARK: Truncate and drop

    /// Truncate… with several tables selected: one TRUNCATE empties them all, after one review, with the RESTART
    /// IDENTITY and CASCADE choices a table's has. Their table tabs read their rows again.
    func truncateSeveral(_ relations: [PGRelation], on connection: PostgresOpenConnection) {
        let refs = relations.map(\.ref)
        let database = refs[0].database
        let state = PostgresChangeState(
            title: "Delete every row in \(refs.count.formatted()) tables?",
            message: "\(Self.describe(refs)) are emptied at once; their columns, indexes and the rest stay. This can’t be undone.",
            actionTitle: "Truncate", isDestructive: true, connection: connection,
            options: [
                PostgresChangeOption(id: "restart", title: "Start their identity columns and sequences over (RESTART IDENTITY)",
                                     help: "The next row added to each gets the first number again.", isOn: false),
                PostgresChangeOption(id: "cascade", title: "Empty the tables that refer to them too (CASCADE)",
                                     help: "Tables with foreign keys pointing at them are emptied with them; without this, they stop the truncate.",
                                     isOn: false),
            ]
        ) { options in
            PostgresChange(statements: [PGMaintenance.truncateSQL(refs, restartIdentity: options["restart"] == true, cascade: options["cascade"] == true)],
                           database: database)
        }
        state.onDone = { [weak self, weak connection] in
            guard let self, let connection else { return }
            for tab in workspace.tabs where tab.connection.id == connection.id {
                if let table = tab.table, let relation = tab.relation, refs.contains(relation) { table.refresh() }
            }
            Task { await self.schemasChanged(refs, in: connection) }
        }
        state.present(over: window)
    }

    /// Drop… with several relations selected: their DROP statements run in one transaction, after one review, with a
    /// CASCADE choice. Their tabs close, and the explorer lists their schemas again.
    func dropSeveral(_ relations: [PGRelation], on connection: PostgresOpenConnection) {
        let refs = relations.map(\.ref)
        let database = refs[0].database
        let what = Self.severalName(relations.map(\.kind))
        let areTables = relations.allSatisfy { [.table, .partitionedTable, .foreignTable].contains($0.kind) }
        // The row last clicked decides which folder is selected once they're gone.
        let primary = workspace.treeSelection?.relation.flatMap { ref in relations.first { $0.ref == ref } } ?? relations[0]
        let state = PostgresChangeState(
            title: "Drop \(what.lowercased())?",
            message: "\(Self.describe(refs)) are deleted from \(database)" + (areTables ? ", with their rows, indexes and triggers." : ".")
                + " This can’t be undone.",
            actionTitle: "Drop \(what)", isDestructive: true, connection: connection,
            options: [PostgresChangeOption(id: "cascade", title: "Drop what depends on them too (CASCADE)",
                                           help: "Views that use them and foreign keys that point at them go with them; without this, they stop the drop.",
                                           isOn: false)]
        ) { options in
            PostgresChange(statements: PostgresChangeSQL.drop(relations.map { ($0.ref, $0.kind) }, cascade: options["cascade"] == true), database: database)
        }
        state.onDone = { [weak self, weak connection] in
            guard let self, let connection else { return }
            for ref in refs { workspace.closeTabs(on: ref, in: connection) }
            if let folder = PostgresObjectFolder.allCases.first(where: { $0.holds(primary.kind) }) {
                workspace.treeSelection = .folder(connection.id, database: database, schema: primary.ref.schema, folder)
            }
            Task { await self.schemasChanged(refs, in: connection) }
        }
        state.present(over: window)
    }

    /// The explorer lists again what's in the schemas the relations are in.
    private func schemasChanged(_ refs: [PGRelationRef], in connection: PostgresOpenConnection) async {
        guard let database = refs.first?.database else { return }
        for schema in refs.map(\.schema).uniqueByScalars() {
            await workspace.schemaChanged(database: database, schema: schema, in: connection)
        }
    }
}
