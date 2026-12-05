import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The PostgreSQL window's commands for what the explorer has selected: making, renaming, emptying and dropping
/// databases, schemas, tables, views and functions, their structure and DDL tabs, and maintenance. Each change is
/// shown as SQL before it runs (`PostgresChangeState`). Menu items reach these through the responder chain; Add
/// Database…, Drop Database… and Add View… share their selectors with a MongoDB window's.
extension PostgresWindowController {
    // MARK: What the commands act on

    /// The connection and the explorer's selection the commands act on; without a selection, the selected tab's
    /// connection (or the only one there is).
    var explorerTarget: (connection: PostgresOpenConnection, selection: PostgresTreeSelection?)? {
        if let selection = workspace.treeSelection, let connection = workspace.connection(selection.connectionID) {
            return (connection, selection)
        }
        return selectedConnection.map { ($0, nil) }
    }

    /// The table, view, materialized view or sequence the commands act on: the explorer's, else the selected tab's.
    var targetRelation: (connection: PostgresOpenConnection, relation: PGRelationRef, kind: PGRelationKind?)? {
        let pair: (PostgresOpenConnection, PGRelationRef)?
        if let target = explorerTarget, let selection = target.selection {
            pair = selection.relation.map { (target.connection, $0) }
        } else if let tab = workspace.selectedTab, let relation = tab.relation {
            pair = (tab.connection, relation)
        } else {
            pair = nil
        }
        guard let (connection, relation) = pair else { return nil }
        return (connection, relation, kind(of: relation, in: connection))
    }

    /// A relation's kind, as the explorer listed it or a structure tab read it.
    func kind(of relation: PGRelationRef, in connection: PostgresOpenConnection) -> PGRelationKind? {
        if let kind = workspace.relation(relation, in: connection.id)?.kind { return kind }
        return workspace.tabs.lazy.compactMap { tab in tab.structure.flatMap { $0.relation == relation ? $0.details?.relation.kind : nil } }.first
    }

    /// The object Show DDL shows for the selection, with its name and schema.
    var ddlTarget: (connection: PostgresOpenConnection, object: PGObjectRef, name: String, schema: String?)? {
        guard let target = explorerTarget, let selection = target.selection else {
            guard let relation = targetRelation else { return nil }
            return (relation.connection, .relation(relation.relation), relation.relation.name, relation.relation.schema)
        }
        switch selection {
        case .database(_, let name):
            return (target.connection, .database(name), name, nil)
        case .schema(_, let database, let schema):
            return (target.connection, .schema(database: database, name: schema), schema, nil)
        case .relation(_, let relation):
            return (target.connection, .relation(relation), relation.name, relation.schema)
        case .function(_, let database, let schema, let oid):
            let name = target.connection.database(database)?.schema(schema)?.functions?.first { $0.oid == oid }?.name ?? "function"
            return (target.connection, .function(database: database, oid: oid), name, schema)
        case .connection, .folder:
            return nil
        }
    }

    /// The function the explorer has selected.
    var targetFunction: (connection: PostgresOpenConnection, function: PGFunction, database: String)? {
        guard let target = explorerTarget, case .function(_, let database, let schema, let oid)? = target.selection,
              let function = target.connection.database(database)?.schema(schema)?.functions?.first(where: { $0.oid == oid }) else { return nil }
        return (target.connection, function, database)
    }

    private static func isWritable(_ connection: PostgresOpenConnection?) -> Bool {
        connection.map { $0.session != nil && !$0.isReadOnly } ?? false
    }

    func canPerformExplorerCommand(_ action: Selector) -> Bool? {
        let target = explorerTarget
        let writable = Self.isWritable(target?.connection)
        let relation = targetRelation
        let relationWritable = Self.isWritable(relation?.connection)
        let kind = relation?.kind
        switch action {
        case #selector(addDatabase(_:)):
            return writable
        case #selector(dropDatabase(_:)), #selector(newSchema(_:)):
            return writable && target?.selection?.database != nil
        case #selector(dropSchema(_:)), #selector(newTable(_:)), #selector(addView(_:)):
            return writable && target?.selection?.schema != nil
        case #selector(showStructure(_:)):
            return relation?.connection.session != nil && kind != .sequence
        case #selector(showDDL(_:)):
            return ddlTarget?.connection.session != nil
        case #selector(renameRelation(_:)), #selector(dropRelation(_:)):
            return relationWritable && kind != nil
        case #selector(truncateTable(_:)):
            return relationWritable && (kind == .table || kind == .partitionedTable)
        case #selector(renameTable(_:)), #selector(dropTable(_:)):
            return relationWritable && (kind == .table || kind == .partitionedTable || kind == .foreignTable)
        case #selector(refreshMaterializedView(_:)):
            return relationWritable && kind == .materializedView
        case #selector(vacuumTable(_:)), #selector(analyzeTable(_:)), #selector(reindexTable(_:)):
            return relationWritable && (kind == .table || kind == .partitionedTable || kind == .materializedView)
        case #selector(dropFunction(_:)):
            return Self.isWritable(targetFunction?.connection)
        default:
            return nil
        }
    }

    // MARK: The toolbar

    /// The toolbar's buttons follow the explorer, the tabs and the connections: AppKit checks them again only after
    /// an event, and a connection finishes connecting without one.
    func followToolbar() {
        withObservationTracking {
            _ = workspace.treeRevision
            _ = workspace.treeSelection
            _ = workspace.treeSelections
            _ = workspace.selectedTabID
            _ = workspace.connections.count
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.window?.toolbar?.validateVisibleItems()
                self?.followToolbar()
            }
        }
    }

    // MARK: Databases

    /// New Database… (Connection ▸ Add Database…): the database's name, owner, encoding and template.
    @objc func addDatabase(_ sender: Any?) {
        guard let connection = explorerTarget?.connection, Self.isWritable(connection) else { return }
        PostgresCreateSheets.newDatabase(connection: connection, over: window) { [weak self, weak connection] name in
            guard let connection else { return }
            Task {
                await connection.loadDatabases()
                if connection.database(name) != nil {
                    self?.workspace.treeSelection = .database(connection.id, name)
                } else {
                    tell("The database “\(name)” was created.",
                         "This connection lists only its own database. Edit the connection to list every database, to see it here.", over: self?.window)
                }
            }
        }
    }

    /// Drop Database…: typed confirmation, and it runs on its own, outside a transaction, from another database.
    @objc func dropDatabase(_ sender: Any?) {
        guard let target = explorerTarget, let name = target.selection?.database, Self.isWritable(target.connection),
              let session = target.connection.session else { return }
        let connection = target.connection
        // Names compared scalar by scalar: a database whose name differs only in how an accent is written is another one.
        let home = [connection.profile.initialDatabase, "postgres", "template1"].first { !ScalarName.same($0, name) } ?? "postgres"
        let canForce = session.serverVersion.number >= 130_000
        let state = PostgresChangeState(
            title: "Drop the database “\(name)”?",
            message: "Every schema, table and row in it is deleted from \(connection.name). This can’t be undone.",
            actionTitle: "Drop Database", isDestructive: true, connection: connection,
            options: canForce ? [PostgresChangeOption(id: "force", title: "Disconnect everyone using it first (WITH (FORCE))",
                                                      help: "PostgreSQL won’t drop a database while anyone is connected to it.", isOn: false)] : [],
            confirmName: name,
            warning: ScalarName.same(name, connection.profile.initialDatabase)
                ? "It’s the database this connection opens first: once it’s gone, edit the connection to open another." : nil
        ) { options in
            PostgresChange(statements: [PostgresChangeSQL.dropDatabase(name, force: options["force"] == true)], mode: .eachOnItsOwn, database: home)
        }
        state.onDone = { [weak self, weak connection] in
            guard let self, let connection else { return }
            workspace.closeTabs(inDatabase: name, in: connection)
            workspace.treeSelection = .connection(connection.id)
            Task { await connection.loadDatabases() }
        }
        state.present(over: window)
        // Who else is connected decides whether it can go: PuggleDB's own connections (the explorer's) are closed
        // for it; anyone else's are the person's to decide on.
        Task { [weak state] in
            let sql = """
                SELECT count(*) FILTER (WHERE usename = current_user AND application_name = current_setting('application_name')) AS ours,
                       count(*) FILTER (WHERE usename IS DISTINCT FROM current_user OR application_name IS DISTINCT FROM current_setting('application_name')) AS others
                FROM pg_catalog.pg_stat_activity WHERE datname = $1 AND pid <> pg_backend_pid()
                """
            guard let result = try? await session.query(sql, parameters: [name], in: home), let row = result.rows.first, let state else { return }
            let ours = Int(result.value("ours", in: row) ?? "") ?? 0
            let others = Int(result.value("others", in: row) ?? "") ?? 0
            var note: String?
            if others > 0 {
                note = (others == 1 ? "Someone else is" : "\(others) other sessions are")
                    + " connected to it: PostgreSQL won’t drop it unless they’re disconnected first."
            } else if ours > 0, canForce, let index = state.options.firstIndex(where: { $0.id == "force" }) {
                state.options[index].isOn = true
                note = "PuggleDB’s own connections to it are closed first, so it can go."
            } else if ours > 0 {
                note = "PuggleDB’s own connections to it close by themselves within two minutes; it can be dropped then."
            }
            if let note { state.warning = [state.warning, note].compactMap { $0 }.joined(separator: " ") }
        }
    }

    // MARK: Schemas

    @objc func newSchema(_ sender: Any?) {
        guard let target = explorerTarget, let database = target.selection?.database, Self.isWritable(target.connection) else { return }
        let connection = target.connection
        PostgresCreateSheets.newSchema(in: database, connection: connection, over: window) { [weak self, weak connection] name in
            guard let connection else { return }
            Task {
                await connection.database(database)?.loadSchemas()
                self?.workspace.treeSelection = .schema(connection.id, database: database, schema: name)
            }
        }
    }

    /// Drop Schema…: typed confirmation, with a CASCADE choice.
    @objc func dropSchema(_ sender: Any?) {
        guard let target = explorerTarget, let selection = target.selection, let database = selection.database, let schema = selection.schema,
              Self.isWritable(target.connection) else { return }
        let connection = target.connection
        let node = connection.database(database)?.schema(schema)
        let count = (node?.relations?.count ?? 0) + (node?.functions?.count ?? 0)
        let state = PostgresChangeState(
            title: "Drop the schema “\(schema)”?",
            message: count > 0 ? "It holds \(count) \(count == 1 ? "object" : "objects"). This can’t be undone."
                : "This can’t be undone.",
            actionTitle: "Drop Schema", isDestructive: true, connection: connection,
            options: [PostgresChangeOption(id: "cascade", title: "Drop everything in it too (CASCADE)",
                                           help: "Its tables, views, functions and types go with it. Without this, only an empty schema can be dropped.",
                                           isOn: false)],
            confirmName: schema
        ) { options in
            PostgresChange(statements: [PostgresChangeSQL.dropSchema(schema, cascade: options["cascade"] == true)], database: database)
        }
        state.onDone = { [weak self, weak connection] in
            guard let self, let connection else { return }
            workspace.closeTabs(inSchema: schema, database: database, in: connection)
            workspace.treeSelection = .database(connection.id, database)
            Task { await connection.database(database)?.loadSchemas() }
        }
        state.present(over: window)
    }

    // MARK: Tables and views

    @objc func newTable(_ sender: Any?) {
        guard let target = explorerTarget, let selection = target.selection, let database = selection.database, let schema = selection.schema,
              Self.isWritable(target.connection) else { return }
        let connection = target.connection
        PostgresCreateSheets.newTable(in: schema, database: database, connection: connection, over: window) { [weak self, weak connection] relation in
            guard let self, let connection else { return }
            Task {
                await self.workspace.schemaChanged(database: database, schema: schema, in: connection)
                self.workspace.treeSelection = .relation(connection.id, relation)
            }
        }
    }

    /// New View… (Collection ▸ Add View…): a console with CREATE VIEW to finish and run, on the selected table when
    /// there is one.
    @objc func addView(_ sender: Any?) {
        guard let target = explorerTarget, let selection = target.selection, let database = selection.database, let schema = selection.schema else {
            return
        }
        let source = selection.relation ?? target.connection.database(database)?.schema(schema)?.relations(in: .tables).first?.ref
        workspace.openConsole(in: target.connection, database: database, script: PostgresSQLTemplates.createView(in: schema, on: source))
    }

    @objc func showStructure(_ sender: Any?) {
        guard let target = targetRelation, target.kind != .sequence else { return }
        workspace.openStructure(target.relation, in: target.connection)
    }

    @objc func showDDL(_ sender: Any?) {
        guard let target = ddlTarget else { return }
        workspace.openDDL(target.object, named: target.name, schema: target.schema, in: target.connection)
    }

    /// Collection ▸ Rename Table… and Drop Table…: the explorer's Rename… and Drop…, for tables.
    @objc func renameTable(_ sender: Any?) { renameRelation(sender) }
    @objc func dropTable(_ sender: Any?) { dropRelation(sender) }

    /// Rename…: the new name, then the ALTER … RENAME TO it runs.
    @objc func renameRelation(_ sender: Any?) {
        guard let target = targetRelation, let kind = target.kind, Self.isWritable(target.connection) else { return }
        let relation = target.relation
        let connection = target.connection
        let form = PostgresRenameForm(relation: relation, kind: kind,
                                      existing: Set(connection.database(relation.database)?.schema(relation.schema)?.relations?.map(\.ref.name) ?? []))
        let flow = PostgresFormFlow()
        flow.makeChange = { [weak self, weak form, weak connection] in
            guard let form, let connection, form.problem == nil else { return nil }
            let name = form.trimmedName
            let state = PostgresChangeState(
                title: "Rename \(relation.qualifiedName) to “\(name)”",
                message: "Its tabs close. Views and functions that use it follow the new name; SQL saved elsewhere doesn’t.",
                actionTitle: "Rename", connection: connection,
                change: PostgresChange(statements: [PostgresChangeSQL.rename(relation, kind: kind, to: name)], database: relation.database))
            state.onDone = { [weak self, weak connection] in
                guard let self, let connection else { return }
                workspace.closeTabs(on: relation, in: connection)
                Task {
                    await self.workspace.schemaChanged(database: relation.database, schema: relation.schema, in: connection)
                    self.workspace.treeSelection = .relation(connection.id, PGRelationRef(database: relation.database, schema: relation.schema, name: name))
                }
            }
            return state
        }
        PostgresFormFlow.present("Rename", over: window, flow: flow, form: form) {
            PostgresRenameView(form: form, flow: flow)
        }
    }

    /// Truncate…: typed confirmation, with RESTART IDENTITY and CASCADE choices.
    @objc func truncateTable(_ sender: Any?) {
        if workspace.treeSelections.count > 1 {
            if let (connection, relations) = severalRelations, canPerformSeveralRowsCommand(#selector(truncateTable(_:))) == true {
                truncateSeveral(relations, on: connection)
            }
            return
        }
        guard let target = targetRelation, target.kind == .table || target.kind == .partitionedTable, Self.isWritable(target.connection) else { return }
        let relation = target.relation
        let connection = target.connection
        let state = PostgresChangeState(
            title: "Delete every row in “\(relation.name)”?",
            message: "\(relation.qualifiedName) is emptied at once; its columns, indexes and the rest stay. This can’t be undone.",
            actionTitle: "Truncate", isDestructive: true, connection: connection,
            options: [
                PostgresChangeOption(id: "restart", title: "Start its identity columns and sequences over (RESTART IDENTITY)",
                                     help: "The next row added gets the first number again.", isOn: false),
                PostgresChangeOption(id: "cascade", title: "Empty the tables that refer to it too (CASCADE)",
                                     help: "Tables with foreign keys pointing here are emptied with it; without this, they stop the truncate.",
                                     isOn: false),
            ],
            confirmName: relation.name
        ) { options in
            PostgresChange(statements: [PGMaintenance.truncateSQL([relation], restartIdentity: options["restart"] == true,
                                                                  cascade: options["cascade"] == true)], database: relation.database)
        }
        state.onDone = { [weak self, weak connection] in
            guard let self, let connection else { return }
            Task { await self.workspace.schemaChanged(database: relation.database, schema: relation.schema, in: connection) }
        }
        state.present(over: window)
    }

    /// Drop…: with a CASCADE choice; a table's name is typed first. Several relations selected are dropped together.
    @objc func dropRelation(_ sender: Any?) {
        if workspace.treeSelections.count > 1 {
            if let (connection, relations) = severalRelations, !connection.isReadOnly { dropSeveral(relations, on: connection) }
            return
        }
        guard let target = targetRelation, let kind = target.kind, Self.isWritable(target.connection) else { return }
        let relation = target.relation
        let connection = target.connection
        let isTable = kind == .table || kind == .partitionedTable || kind == .foreignTable
        let what = kind.displayName.lowercased()
        let state = PostgresChangeState(
            title: "Drop the \(what) “\(relation.name)”?",
            message: isTable ? "The table, its rows, indexes and triggers are deleted from \(relation.database). This can’t be undone."
                : "It’s deleted from \(relation.database).",
            actionTitle: "Drop", isDestructive: true, connection: connection,
            options: [PostgresChangeOption(id: "cascade", title: "Drop what depends on it too (CASCADE)",
                                           help: "Views that use it and foreign keys that point at it go with it; without this, they stop the drop.",
                                           isOn: false)],
            confirmName: isTable ? relation.name : nil
        ) { options in
            PostgresChange(statements: [PostgresChangeSQL.drop(relation, kind: kind, cascade: options["cascade"] == true)], database: relation.database)
        }
        state.onDone = { [weak self, weak connection] in
            guard let self, let connection else { return }
            workspace.closeTabs(on: relation, in: connection)
            if let folder = PostgresObjectFolder.allCases.first(where: { $0.holds(kind) }) {
                workspace.treeSelection = .folder(connection.id, database: relation.database, schema: relation.schema, folder)
            }
            Task { await self.workspace.schemaChanged(database: relation.database, schema: relation.schema, in: connection) }
        }
        state.present(over: window)
    }

    // MARK: Maintenance

    @objc func refreshMaterializedView(_ sender: Any?) {
        guard let target = targetRelation, target.kind == .materializedView, Self.isWritable(target.connection) else { return }
        let relation = target.relation
        maintenance(on: target.connection, relation: relation, title: "Refresh “\(relation.name)”?",
                    message: "Its query runs again and its rows are replaced with what it returns now.",
                    actionTitle: "Refresh", done: "\(relation.qualifiedName) was refreshed.",
                    options: [PostgresChangeOption(id: "concurrently", title: "Without blocking reads (CONCURRENTLY)",
                                                   help: "Queries can read it while it refreshes. It needs a unique index on the view.", isOn: false)]) {
            PGMaintenance.refreshSQL(relation, concurrently: $0["concurrently"] == true)
        }
    }

    @objc func vacuumTable(_ sender: Any?) {
        guard let target = targetRelation, Self.isWritable(target.connection) else { return }
        let relation = target.relation
        maintenance(on: target.connection, relation: relation, title: "Vacuum “\(relation.name)”?",
                    message: "VACUUM makes the space of deleted and updated rows usable again.", actionTitle: "Vacuum",
                    done: "\(relation.qualifiedName) was vacuumed.",
                    options: [
                        PostgresChangeOption(id: "analyze", title: "Update the planner’s statistics too (ANALYZE)", isOn: true),
                        PostgresChangeOption(id: "full", title: "Rewrite the table to give space back to the system (FULL)",
                                             help: "Slower, and the table is locked, for reads too, until it’s done.", isOn: false),
                    ]) {
            PGMaintenance.vacuumSQL(relation, full: $0["full"] == true, analyze: $0["analyze"] == true)
        }
    }

    @objc func analyzeTable(_ sender: Any?) {
        guard let target = targetRelation, Self.isWritable(target.connection) else { return }
        let relation = target.relation
        maintenance(on: target.connection, relation: relation, title: "Analyze “\(relation.name)”?",
                    message: "ANALYZE samples its rows so the planner knows what’s in it, and picks better plans.", actionTitle: "Analyze",
                    done: "\(relation.qualifiedName) was analyzed.", options: []) { _ in
            PGMaintenance.analyzeSQL(relation)
        }
    }

    @objc func reindexTable(_ sender: Any?) {
        guard let target = targetRelation, Self.isWritable(target.connection) else { return }
        reindex(.relation(target.relation), named: target.relation.qualifiedName, on: target.connection)
    }

    /// Reindex… for a table (its every index) or one index.
    func reindex(_ object: PGObjectRef, named name: String, on connection: PostgresOpenConnection) {
        let relation: PGRelationRef
        switch object {
        case .relation(let table), .index(let table, _): relation = table
        default: return
        }
        let isIndex = if case .index = object { true } else { false }
        maintenance(on: connection, relation: relation, title: "Rebuild \(isIndex ? "the index “\(name)”" : "the indexes of “\(relation.name)”")?",
                    message: "REINDEX builds \(isIndex ? "it" : "them") again from the table’s rows: useful when an index has grown bloated or is invalid.",
                    actionTitle: "Reindex", done: isIndex ? "The index “\(name)” was rebuilt." : "The indexes of \(relation.qualifiedName) were rebuilt.",
                    options: [PostgresChangeOption(id: "concurrently", title: "Without locking out writes (CONCURRENTLY)",
                                                   help: "Slower, but the table can be written to meanwhile.", isOn: false)]) {
            PGMaintenance.reindexSQL(object, concurrently: $0["concurrently"] == true)
        }
    }

    /// A maintenance statement, reviewed, then run on its own; an alert says when it's done.
    private func maintenance(on connection: PostgresOpenConnection, relation: PGRelationRef, title: String, message: String, actionTitle: String,
                             done: String, options: [PostgresChangeOption], statement: @escaping ([String: Bool]) -> String) {
        let state = PostgresChangeState(title: title, message: message, actionTitle: actionTitle, connection: connection, options: options) {
            PostgresChange(statements: [statement($0)], mode: .eachOnItsOwn, database: relation.database)
        }
        state.onDone = { [weak self, weak connection] in
            guard let self, let connection else { return }
            tell(done, "", over: window)
            workspace.structureChanged(relation, in: connection)
            Task { await self.workspace.schemaChanged(database: relation.database, schema: relation.schema, in: connection) }
        }
        state.present(over: window)
    }

    // MARK: Functions

    @objc func dropFunction(_ sender: Any?) {
        guard let target = targetFunction, Self.isWritable(target.connection) else { return }
        let function = target.function
        let connection = target.connection
        let database = target.database
        let what = function.kind == .procedure ? "procedure" : function.kind == .aggregate ? "aggregate" : "function"
        let state = PostgresChangeState(
            title: "Drop the \(what) “\(function.signature)”?",
            message: "It’s deleted from \(function.schema). This can’t be undone, but its DDL can be run again.",
            actionTitle: "Drop", isDestructive: true, connection: connection,
            options: [PostgresChangeOption(id: "cascade", title: "Drop what uses it too (CASCADE)",
                                           help: "Triggers that run it and defaults that call it go with it.", isOn: false)]
        ) { options in
            PostgresChange(statements: [PostgresChangeSQL.drop(function, cascade: options["cascade"] == true)], database: database)
        }
        state.onDone = { [weak self, weak connection] in
            guard let self, let connection else { return }
            workspace.closeTabs { $0.connection.id == connection.id && $0.ddl?.object == .function(database: database, oid: function.oid) }
            workspace.treeSelection = .folder(connection.id, database: database, schema: function.schema, .functions)
            Task { await self.workspace.schemaChanged(database: database, schema: function.schema, in: connection) }
        }
        state.present(over: window)
    }
}

// MARK: - Rename

/// Rename…'s form: the new name.
@Observable
final class PostgresRenameForm {
    let relation: PGRelationRef
    let kind: PGRelationKind
    let existing: Set<String>
    var name: String

    init(relation: PGRelationRef, kind: PGRelationKind, existing: Set<String>) {
        self.relation = relation
        self.kind = kind
        self.existing = existing
        name = relation.name
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    /// Whether `text` is the name the relation has, scalar for scalar: an untouched name is no new name, even when white
    /// space at its ends makes it another name than the one typed would be (the field trims what's typed).
    private func isOriginal(_ text: String) -> Bool { text.unicodeScalars.elementsEqual(relation.name.unicodeScalars) }

    var problem: String? {
        if isOriginal(name) { return "Type its new name." }
        if let problem = PostgresChangeSQL.problem(withName: name, what: kind.displayName.lowercased()) { return problem }
        if isOriginal(trimmedName) { return "Type its new name." }
        if existing.contains(trimmedName) { return "\(relation.schema) already has something named “\(trimmedName)”." }
        return nil
    }
}

private struct PostgresRenameView: View {
    @Bindable var form: PostgresRenameForm
    @Bindable var flow: PostgresFormFlow

    var body: some View {
        PostgresFormSheet(title: "Rename the \(form.kind.displayName.lowercased()) “\(form.relation.name)”",
                          subtitle: "In \(form.relation.schema), in \(form.relation.database).", flow: flow, problem: form.problem, width: 460) {
            FieldRow("New name", width: 70) {
                TextField(form.relation.name, text: $form.name).textFieldStyle(.roundedBorder).font(.code(12))
            }
            .font(.db(12))
        }
    }
}
