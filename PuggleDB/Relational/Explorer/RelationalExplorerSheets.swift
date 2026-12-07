import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The explorer's changes, each a sheet that shows its SQL before it runs (`RelationalChangeState`, `RelationalFormFlow`):
/// New Database…, Drop Database…, New Schema…, Drop Schema…, Rename…, Drop… (with what depends on it), Truncate… and
/// Duplicate Table…. The SQL comes from the kind's dialect: its own plans where it has them (`RelationalExplorerPlanning`,
/// which read the server), else its `RelationalDDLWriting`. Dropping a database, a schema or a table, truncating, and any
/// drop on a production connection, are confirmed by typing a name. Once a change is made, the explorer reads again what
/// it changed, and tabs showing what's gone close.
extension RelationalWindowController {
    // MARK: Databases

    /// The database a connection runs statements about the whole server in: the kind's (`master`), else the one it
    /// opens.
    func serverDatabase(of connection: RelationalOpenConnection) -> String {
        (connection.dialect as? any RelationalExplorerPlanning)?.explorerServerDatabase ?? connection.session?.defaultDatabase ?? connection.initialDatabase
    }

    /// Connection ▸ New Database…: its name and collation, and the CREATE DATABASE it runs, on its own.
    @objc func addDatabase(_ sender: Any?) {
        guard let connection = selectedConnection, Self.isWritable(connection), let dialect = connection.dialect,
              let runner = RelationalExplorerChangeRunner(connection) else { return }
        let form = RelationalExplorerNameForm(what: "database", existing: Set((connection.databases ?? []).map { $0.name.lowercased() }),
                                              maxLength: dialect.ddlOptions.maxIdentifierLength)
        let home = serverDatabase(of: connection)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak self, weak form] in
            guard let form, form.problem == nil else { return nil }
            let name = form.trimmedName
            let state = RelationalChangeState(title: "Create the database “\(name)”", message: "On \(connection.name).", actionTitle: "Create Database",
                                              connection: runner, change: form.databaseChange(dialect: dialect, database: home))
            state.onDone = { [weak self] in self?.databaseCreated(name, on: connection) }
            return state
        }
        RelationalFormFlow.present("New Database", over: window, flow: flow, form: form) {
            RelationalNewDatabaseView(form: form, flow: flow, dialect: dialect, database: home, connectionName: connection.name)
        }
    }

    /// After a database is made: the explorer lists it, and selects it.
    private func databaseCreated(_ name: String, on connection: RelationalOpenConnection) {
        explorer.noteDatabasesChanged(on: connection)
        Task {
            for _ in 0..<100 {
                if let node = explorer.loadedNodes(in: connection).first(where: { $0.kind == RelationalExplorerKinds.database && $0.database == name }) {
                    await explorer.reveal(node, in: connection)
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Connection ▸ Drop Database…: the database and everything in it, confirmed by typing its name.
    @objc func dropDatabase(_ sender: Any?) {
        guard let (connection, node) = explorerNode, node.kind == RelationalExplorerKinds.database, Self.isWritable(connection) else { return }
        presentDrop([node], on: connection)
    }

    // MARK: Schemas

    /// Connection ▸ New Schema…: its name and owner, and the CREATE SCHEMA it runs, in the selected database.
    @objc func newSchema(_ sender: Any?) {
        guard let connection = selectedConnection, Self.isWritable(connection), let dialect = connection.dialect,
              let database = workspace.treeSelection?.database, let runner = RelationalExplorerChangeRunner(connection) else { return }
        let form = RelationalExplorerNameForm(what: "schema", existing: [], maxLength: dialect.ddlOptions.maxIdentifierLength)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak self, weak form] in
            guard let form, form.problem == nil else { return nil }
            let name = form.trimmedName
            let state = RelationalChangeState(title: "Create the schema “\(name)”", message: "In \(database), on \(connection.name).",
                                              actionTitle: "Create Schema", connection: runner, change: form.schemaChange(dialect: dialect, database: database))
            state.onDone = { [weak self] in
                guard let self else { return }
                explorer.noteCatalogChange(on: connection, database: database)
                Task { await self.revealTarget(.schema(database: database, name: name), in: connection) }
            }
            return state
        }
        RelationalFormFlow.present("New Schema", over: window, flow: flow, form: form) {
            RelationalNewSchemaView(form: form, flow: flow, dialect: dialect, database: database)
        }
    }

    /// Connection ▸ Drop Schema…: an empty schema, confirmed by typing its name.
    @objc func dropSchema(_ sender: Any?) {
        guard let (connection, node) = explorerNode, node.kind == RelationalExplorerKinds.schema, Self.isWritable(connection) else { return }
        presentDrop([node], on: connection)
    }

    // MARK: Renaming

    /// Table ▸ Rename Table… (Rename View…, Rename Procedure…, whatever's selected): the new name, then the statements
    /// that rename it, with what still uses the old name.
    @objc func renameTable(_ sender: Any?) {
        guard let (connection, node) = explorerNode, let target = ddlTarget(of: node), Self.isWritable(connection), Self.canRename(node, on: connection),
              let dialect = connection.dialect, let runner = RelationalExplorerChangeRunner(connection) else { return }
        let kindName = RelationalExplorerNames.kindName(of: node)
        let original = target.name
        let form = RelationalExplorerNameForm(what: kindName.lowercased(), existing: [], maxLength: dialect.ddlOptions.maxIdentifierLength, original: original)
        let isDatabase = node.kind == RelationalExplorerKinds.database
        let database = isDatabase ? serverDatabase(of: connection) : target.database ?? node.database ?? connection.initialDatabase
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak self, weak form] in
            guard let form, form.problem == nil, let session = connection.session else { return nil }
            let name = form.trimmedName
            let plan = RelationalExplorerPlanBox()
            let state = RelationalChangeState(
                title: "Rename the \(kindName.lowercased()) “\(original)” to “\(name)”",
                message: isDatabase ? "Connections that open it by its old name must be changed." : "Its tabs close. SQL saved elsewhere keeps the old name.",
                actionTitle: "Rename", connection: runner, warning: "Writing the statements…"
            ) { _ in plan.change ?? RelationalChange(statements: [], database: database) }
            state.onDone = { [weak self] in self?.renamed(node, to: name, on: connection) }
            Task {
                do {
                    let changePlan: RelationalChangePlan
                    if let planner = dialect as? any RelationalExplorerPlanning {
                        changePlan = try await planner.explorerRenamePlan(target, to: name, session: session)
                    } else if case .object(let ref, let kind) = target {
                        changePlan = RelationalChangePlan(statements: dialect.rename(ref, kind: kind, to: name))
                    } else {
                        throw DatabaseError.configuration(message: "PuggleDB can’t rename a \(kindName.lowercased()) on \(connection.kind.displayName).")
                    }
                    plan.change = RelationalChange(dialectStatements: changePlan.statements, mode: changePlan.runsInTransaction ? .together : .eachOnItsOwn,
                                                   database: database, dialect: dialect)
                    state.warning = changePlan.notes.isEmpty ? nil : changePlan.notes.joined(separator: " ")
                } catch {
                    state.warning = "The rename couldn’t be written: " + OpenConnection.message(error)
                }
            }
            return state
        }
        RelationalFormFlow.present("Rename", over: window, flow: flow, form: form) {
            RelationalRenameView(form: form, flow: flow, syntax: dialect, kindName: kindName, place: node.database.map { "In \($0), on \(connection.name)." }
                ?? "On \(connection.name).")
        }
    }

    /// After a rename: tabs on the old name close, the explorer reads the node's folder again and selects the new name.
    private func renamed(_ node: RelationalExplorerNode, to name: String, on connection: RelationalOpenConnection) {
        closeTabs(showing: [node], on: connection)
        if node.kind == RelationalExplorerKinds.database {
            explorer.noteDatabasesChanged(on: connection)
            return
        }
        refreshParent(of: node, on: connection)
        if let target = node.target.flatMap({ Self.target($0, renamedTo: name) }) {
            Task { await revealTarget(target, in: connection) }
        }
    }

    /// What a target is called once it's renamed; nil for one that can't be.
    static func target(_ target: RelationalDefinitionTarget, renamedTo name: String) -> RelationalDefinitionTarget? {
        switch target {
        case .object(let ref, let kind):
            return .object(RelationalObjectRef(database: ref.database, schema: ref.schema, name: name), kind)
        case .index(let ref, _):
            return .index(ref, name)
        case .trigger(let ref, _):
            return .trigger(ref, name)
        case .other(let kind, let database, let schema, _, let parent):
            return .other(kind: kind, database: database, schema: schema, name: name, parent: parent)
        case .routine(let routine):
            var renamed = routine
            renamed.name = name
            return .routine(renamed)
        case .schema:
            return nil
        }
    }

    // MARK: Dropping

    /// Table ▸ Drop Table… (Drop View…, Drop Procedure…, Drop 3 Objects…): what depends on them, the statements that drop
    /// them in a safe order, and the choices that change them.
    @objc func dropTable(_ sender: Any?) {
        guard let (connection, nodes) = explorerTargets, !nodes.isEmpty, Self.isWritable(connection), nodes.allSatisfy(Self.canDrop) else { return }
        presentDrop(nodes, on: connection)
    }

    /// The drop sheet for nodes on a connection. It opens at once, and fills in its statements, what depends on what's
    /// dropped and its choices as the kind's dialect reads them.
    func presentDrop(_ nodes: [RelationalExplorerNode], on connection: RelationalOpenConnection) {
        guard let dialect = connection.dialect, let session = connection.session, let runner = RelationalExplorerChangeRunner(connection) else { return }
        let targets = nodes.compactMap(ddlTarget(of:))
        guard !targets.isEmpty else { return }
        let first = nodes[0]
        let kindName = RelationalExplorerNames.kindName(of: first)
        let isDatabase = first.kind == RelationalExplorerKinds.database
        let isSchema = first.kind == RelationalExplorerKinds.schema
        let isTable = nodes.allSatisfy { if case .object(_, .table)? = $0.target { true } else { false } }
        let database = isDatabase ? serverDatabase(of: connection) : targets[0].database ?? first.database ?? connection.initialDatabase
        let name = RelationalExplorerNames.plain(first)
        let title = nodes.count == 1 ? "Drop the \(kindName.lowercased()) “\(name)”?" : "Drop \(nodes.count) \(isTable ? "tables" : "objects")?"
        let hasIndexesAndTriggers = RelationalSheetWords.haveIndexesAndTriggers(dialect)
        let tablesUndo = RelationalSheetWords.tableDropUndoSentence(dialect, tables: nodes.count)
        let message: String = if isDatabase {
            "Every \(dialect.capabilities.contains(.schemas) ? "schema, table" : "table") and row in it is deleted from \(connection.name). This can’t be undone."
        } else if isSchema, connection.kind == .snowflake {
            "Snowflake drops a schema with everything in it: its tables, views, stages and the rest. This can’t be undone here."
        } else if isSchema, connection.kind == .redshift {
            "Redshift drops only an empty schema, unless “Drop what depends on it too” is chosen: then everything in it goes with it. This can’t be undone."
        } else if isSchema {
            "SQL Server, like most databases, drops only an empty schema: what’s in it must be moved or dropped first. This can’t be undone."
        } else if isTable, hasIndexesAndTriggers {
            (nodes.count == 1 ? "The table, its rows, indexes and triggers are" : "The tables, their rows, indexes and triggers are")
                + " deleted from \(database). " + tablesUndo
        } else if isTable {
            (nodes.count == 1 ? "The table and its rows are" : "The tables and their rows are") + " deleted from \(database). " + tablesUndo
        } else {
            (nodes.count == 1 ? "It’s" : "They’re") + " deleted from \(database). Script As ▸ CREATE first keeps a copy of the definition."
        }
        let confirmName: String? = if nodes.count == 1, isDatabase || isSchema || isTable || connection.isProduction { name } else if connection.isProduction {
            connection.name
        } else { nil }
        let box = RelationalExplorerDropBox()
        let state = RelationalChangeState(title: title, message: message, actionTitle: isDatabase ? "Drop Database" : "Drop", isDestructive: true,
                                          connection: runner, confirmName: confirmName, warning: "Reading what depends on it…") { options in
            box.change(for: options, database: database, dialect: dialect)
        }
        state.onDone = { [weak self] in self?.dropped(nodes, on: connection) }
        state.present(over: window)
        Task {
            do {
                try await box.plan(targets, isDatabase: isDatabase, connection: connection, session: session, dialect: dialect)
                state.options = box.offeredOptions(isDatabase: isDatabase, isAzureLike: !dialect.capabilities.contains(.switchesDatabases), dialect: dialect)
                state.warning = box.warning(for: targets)
            } catch {
                if connection.noteFailure(error) { return }
                state.warning = "What to drop couldn’t be worked out: " + OpenConnection.message(error)
            }
        }
    }

    /// After a drop: tabs on what's gone close, and the explorer reads again the folders that held it.
    private func dropped(_ nodes: [RelationalExplorerNode], on connection: RelationalOpenConnection) {
        closeTabs(showing: nodes, on: connection)
        if nodes.contains(where: { $0.kind == RelationalExplorerKinds.database }) {
            workspace.closeTabs { Self.isInDatabase($0, of: nodes, on: connection) }
            explorer.noteDatabasesChanged(on: connection)
            explorer.select([.connection(connection.id)])
            return
        }
        let parent = explorer.path(to: nodes[0], in: connection)?.dropLast().last
        for node in nodes { refreshParent(of: node, on: connection) }
        if let parent { explorer.select([.node(connection.id, parent)]) }
    }

    /// Whether a tab on `connection` shows something in one of the databases `nodes` stand for, by the server's rule for
    /// database names (`RelationalDatabaseNames`): dropping one of two MySQL databases whose names differ only in how an
    /// accent is written closes only its own tabs.
    static func isInDatabase(_ tab: RelationalTab, of nodes: [RelationalExplorerNode], on connection: RelationalOpenConnection) -> Bool {
        guard tab.connection === connection, let database = tab.database else { return false }
        return nodes.contains { node in
            node.database.map { RelationalDatabaseNames.areSame($0, database, kind: connection.kind, dialect: connection.dialect) } ?? false
        }
    }

    // MARK: Truncating

    /// Table ▸ Truncate Table…: every row of the selected tables deleted at once, their structure kept; confirmed by
    /// typing the table's name. With several tables, Run waits until the foreign keys that point at them are read:
    /// where they point from others among them, a kind that can empty them anyway does (`RelationalLinkedTruncating`),
    /// and otherwise the review says the server won't.
    @objc func truncateTable(_ sender: Any?) {
        guard let (connection, nodes) = explorerTargets, Self.isWritable(connection), let dialect = connection.dialect, let session = connection.session,
              let runner = RelationalExplorerChangeRunner(connection) else { return }
        let refs = nodes.compactMap { node -> RelationalObjectRef? in if case .object(let ref, .table)? = node.target { ref } else { nil } }
        guard !refs.isEmpty, refs.count == nodes.count else { return }
        let database = refs[0].database
        let options = dialect.ddlOptions.truncateOptions.map { RelationalChangeOption(id: $0, title: $0, isOn: false) }
        let one = refs.count == 1
        let kept = RelationalSheetWords.haveIndexesAndTriggers(dialect) ? "columns, indexes and the rest" : "columns and the rest"
        let linking = dialect as? any RelationalLinkedTruncating
        let read = RelationalTruncateBox(isRead: one)
        let state = RelationalChangeState(
            title: one ? "Delete every row in “\(refs[0].name)”?" : "Delete every row in \(refs.count) tables?",
            message: (one ? "\(refs[0].displayName) is emptied at once; its \(kept) stay."
                : "\(refs.map(\.displayName).joined(separator: ", ")) are emptied at once; their \(kept) stay.") + " This can’t be undone.",
            actionTitle: "Truncate", isDestructive: true, connection: runner, options: options,
            confirmName: one ? refs[0].name : (connection.isProduction ? connection.name : nil),
            warning: one ? nil : "Reading the foreign keys that point at them…"
        ) { chosen in
            guard read.isRead else { return RelationalChange(statements: [], database: database) }
            let picked = Set(chosen.filter(\.value).map(\.key))
            let linked = read.isLinked ? linking?.truncateLinked(refs, options: picked, pointedAtFromElsewhere: read.isPointedAtFromElsewhere) : nil
            return RelationalChange(dialectStatements: linked?.statements ?? dialect.truncate(refs, options: picked), mode: .together, database: database,
                                    dialect: dialect)
        }
        state.onDone = { [weak self] in
            guard let self else { return }
            for node in nodes { refreshParent(of: node, on: connection) }
            for tab in workspace.tabs where tab.connection === connection && refs.contains(where: { $0 == tab.table?.object }) { tab.model.refresh() }
        }
        state.present(over: window)
        // Foreign keys from tables left alone stop the server's TRUNCATE: say so before it's tried. Those from tables
        // emptied with them stop it too, unless the kind empties them anyway.
        Task {
            var elsewhere: [String] = []
            var among: [String] = []
            for ref in refs {
                guard let details = try? await dialect.catalog.details(of: ref, session: session) else { continue }
                for reference in details.referencedBy where reference.table != ref {
                    let name = "\(reference.table.displayName) (\(reference.constraint))"
                    if refs.contains(reference.table) { among.append(name) } else { elsewhere.append(name) }
                }
            }
            let linked = among.isEmpty ? nil : linking?.truncateLinked(refs, options: [], pointedAtFromElsewhere: !elsewhere.isEmpty)
            read.isLinked = linked != nil
            read.isPointedAtFromElsewhere = !elsewhere.isEmpty
            read.isRead = true
            let stopping = elsewhere + (linked == nil ? among : [])
            var sentences: [String] = []
            if !stopping.isEmpty {
                let keys = RelationalExplorerNames.list(stopping)
                sentences.append(linking?.truncateStoppedSentence(listing: keys, one: one)
                    ?? "Foreign keys point at \(one ? "it" : "them") from " + keys
                    + ", so the server won’t truncate \(one ? "it" : "them") while they’re there. Deleting the rows, or dropping those keys first, gets around it.")
            }
            if let note = linked?.note { sentences.append(note) }
            state.warning = sentences.isEmpty ? nil : sentences.joined(separator: " ")
        }
    }

    // MARK: Duplicating

    /// Table ▸ Duplicate Table…: a copy of the selected table beside it, under a new name, with its keys, checks and
    /// indexes, and its rows if wanted, made by statements that run in one transaction.
    @objc func duplicateTable(_ sender: Any?) {
        guard let (connection, node) = explorerNode, case .object(let ref, .table)? = node.target, Self.isWritable(connection), let dialect = connection.dialect,
              let session = connection.session, let runner = RelationalExplorerChangeRunner(connection) else { return }
        let identity = (dialect as? any RelationalExplorerPlanning)?.explorerIdentityInsert(for: RelationalObjectRef(database: ref.database, schema: ref.schema,
                                                                                                                       name: ref.name + "_copy"))
        let form = RelationalDuplicateForm(source: ref, maxLength: dialect.ddlOptions.maxIdentifierLength, keepsIdentityAvailable: identity != nil,
                                           identityName: RelationalTransferChoices.choices(for: connection.kind).identityName)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak self, weak form] in
            guard let form, form.problem == nil else { return nil }
            let target = RelationalObjectRef(database: ref.database, schema: ref.schema, name: form.trimmedName)
            let plan = RelationalExplorerPlanBox()
            let state = RelationalChangeState(
                title: "Duplicate “\(ref.displayName)” as “\(target.displayName)”",
                message: form.copiesRows ? "The copy gets the table’s columns, keys, checks and indexes, and its rows." : "The copy gets the table’s columns, keys, checks and indexes, without its rows.",
                actionTitle: "Duplicate", connection: runner, warning: "Writing the statements…"
            ) { _ in plan.change ?? RelationalChange(statements: [], database: ref.database) }
            state.onDone = { [weak self] in
                guard let self else { return }
                refreshParent(of: node, on: connection)
                Task { await self.revealObject(target, in: connection) }
            }
            let copiesRows = form.copiesRows
            let keepsIdentity = form.keepsIdentity
            Task {
                do {
                    let details = try await dialect.catalog.details(of: ref, session: session)
                    let identityStatements = keepsIdentity ? (dialect as? any RelationalExplorerPlanning)?.explorerIdentityInsert(for: target) : nil
                    let statements = RelationalTableDuplicate.statements(copying: details, to: target, rows: copiesRows, identity: identityStatements,
                                                                          dialect: dialect)
                    plan.change = RelationalChange(dialectStatements: statements, mode: .together, database: ref.database, dialect: dialect)
                    state.warning = nil
                } catch {
                    if connection.noteFailure(error) { return }
                    state.warning = "The copy couldn’t be written: " + OpenConnection.message(error)
                }
            }
            return state
        }
        RelationalFormFlow.present("Duplicate Table", over: window, flow: flow, form: form) {
            RelationalDuplicateView(form: form, flow: flow, syntax: dialect)
        }
    }

    // MARK: After a change

    /// Closes the tabs showing what nodes stand for: their tables, structures and definitions.
    func closeTabs(showing nodes: [RelationalExplorerNode], on connection: RelationalOpenConnection) {
        let objects = Set(nodes.compactMap { $0.target?.objectRef })
        let targets = Set(nodes.compactMap(\.target))
        workspace.closeTabs { tab in
            guard tab.connection === connection else { return false }
            if let object = tab.table?.object ?? tab.structure?.object, objects.contains(object) { return true }
            if let ddl = tab.ddl, targets.contains(ddl.target) { return true }
            return false
        }
    }

    /// The explorer reads again the folder a node is in (or the node's own children when it can't be placed).
    func refreshParent(of node: RelationalExplorerNode, on connection: RelationalOpenConnection) {
        if let parent = explorer.path(to: node, in: connection)?.dropLast().last {
            explorer.forgetSubtree(of: parent.id, in: connection)
        } else if let database = node.database {
            explorer.noteCatalogChange(on: connection, database: database)
        }
    }
}

// MARK: Plans read as the sheets show

/// A change the review sheet runs once it's been written (an async plan): empty until then, so Run waits.
final class RelationalExplorerPlanBox {
    var change: RelationalChange?
}

/// What Truncate… has read of the foreign keys that point at several tables: until they're read, its review has no
/// statements, so Run waits.
final class RelationalTruncateBox {
    var isRead: Bool
    /// Foreign keys point at some of them from others among them, and the kind empties them anyway
    /// (`RelationalLinkedTruncating`).
    var isLinked = false
    /// Foreign keys in tables left alone point at them too.
    var isPointedAtFromElsewhere = false

    init(isRead: Bool) {
        self.isRead = isRead
    }
}

/// What a drop sheet runs: the plan for each set of choices, read when the sheet opens.
final class RelationalExplorerDropBox {
    private var plans: [RelationalExplorerDropOptions: RelationalExplorerDropPlan] = [:]
    private var note: String?

    /// The change for the choices made in the sheet ("fks", "close", "cascade").
    func change(for choices: [String: Bool], database: String, dialect: any RelationalDialect) -> RelationalChange {
        let options = Self.options(choices)
        guard let plan = plans[options] ?? plans[RelationalExplorerDropOptions()] else { return RelationalChange(statements: [], database: database) }
        var change = RelationalChange(dialectStatements: plan.statements, mode: plan.runsInTransaction ? .together : .eachOnItsOwn, database: database,
                                      dialect: dialect)
        if let note = plan.runNote { change.runNote = note }
        return change
    }

    private static func options(_ choices: [String: Bool]) -> RelationalExplorerDropOptions {
        RelationalExplorerDropOptions(dropsReferencingForeignKeys: choices["fks"] == true, closesConnections: choices["close"] == true,
                                      cascade: choices["cascade"] == true)
    }

    /// Reads the plans: the kind's own (for each choice that matters), else the dialect's DROP statements with the
    /// dependents `RelationalScripting` finds and the foreign keys the catalog lists.
    func plan(_ targets: [RelationalDefinitionTarget], isDatabase: Bool, connection: RelationalOpenConnection, session: any RelationalSession,
              dialect: any RelationalDialect) async throws {
        if let planner = dialect as? any RelationalExplorerPlanning {
            let base = try await planner.explorerDropPlan(targets, options: RelationalExplorerDropOptions(), session: session)
            plans[RelationalExplorerDropOptions()] = base
            if !base.referencingForeignKeys.isEmpty {
                let options = RelationalExplorerDropOptions(dropsReferencingForeignKeys: true)
                plans[options] = try await planner.explorerDropPlan(targets, options: options, session: session)
            }
            if isDatabase {
                let options = RelationalExplorerDropOptions(closesConnections: true)
                plans[options] = try await planner.explorerDropPlan(targets, options: options, session: session)
            }
            return
        }
        var dependents: [RelationalDefinitionTarget] = []
        var usedBy: [RelationalDefinitionTarget: [RelationalDefinitionTarget]] = [:]
        if let scripting = dialect as? any RelationalScripting {
            for target in targets {
                let found = try await scripting.dependencies(of: target, session: session)
                usedBy[target] = found.usedBy
                dependents += found.usedBy.filter { !targets.contains($0) && !dependents.contains($0) }
                note = found.note ?? note
            }
        }
        var referencing: [RelationalConstraintReference] = []
        let tables = targets.compactMap { target -> RelationalObjectRef? in if case .object(let ref, .table) = target { ref } else { nil } }
        for table in tables {
            guard let details = try? await dialect.catalog.details(of: table, session: session) else { continue }
            referencing += details.referencedBy.filter { !tables.contains($0.table) }
        }
        let ordered = Self.usersFirst(targets, usedBy: usedBy)
        // A dialect whose database drops some objects only outside a transaction, which their DROP statements don't
        // show (Redshift's external tables), says so from the targets: then each statement runs on its own, and the
        // review says why when the dialect does.
        let isolation = dialect as? any RelationalStatementIsolation
        let dropsOneAtATime = isolation?.dropsOneAtATime(targets) ?? false
        for cascade in dialect.ddlOptions.dropsCascade ? [false, true] : [false] {
            let statements = ordered.flatMap { dialect.drop($0.dropTarget, cascade: cascade) }
            plans[RelationalExplorerDropOptions(cascade: cascade)] = RelationalExplorerDropPlan(
                statements: statements, dependents: dependents, referencingForeignKeys: referencing, runsInTransaction: !isDatabase && !dropsOneAtATime,
                runNote: dropsOneAtATime && !isDatabase ? isolation?.dropOneAtATimeNote(targets, statementCount: statements.count) : nil)
        }
    }

    /// Targets in an order they can be dropped in: each after the others among them that use it (a table whose foreign
    /// key points at it, a view, index or trigger on it), since SQLite deletes a table's rows as it drops it, checking
    /// the keys that point at them, and drops its indexes and triggers with it. A cycle keeps the order it's in.
    static func usersFirst(_ targets: [RelationalDefinitionTarget], usedBy: [RelationalDefinitionTarget: [RelationalDefinitionTarget]])
        -> [RelationalDefinitionTarget] {
        var remaining = targets
        var ordered: [RelationalDefinitionTarget] = []
        while !remaining.isEmpty {
            let next = remaining.firstIndex { target in
                !(usedBy[target] ?? []).contains { user in remaining.contains { $0 != target && isSame($0, user) } }
            } ?? 0
            ordered.append(remaining.remove(at: next))
        }
        return ordered
    }

    /// Whether two targets are the same object, also when their names are written in other cases (as SQLite's can be).
    private static func isSame(_ lhs: RelationalDefinitionTarget, _ rhs: RelationalDefinitionTarget) -> Bool {
        if lhs == rhs { return true }
        guard lhs.name.lowercased() == rhs.name.lowercased(), lhs.database?.lowercased() == rhs.database?.lowercased() else { return false }
        switch (lhs, rhs) {
        case (.object, .object), (.routine, .routine), (.schema, .schema), (.index, .index), (.trigger, .trigger): return true
        case (.other(let left, _, _, _, _), .other(let right, _, _, _, _)): return left == right
        default: return false
        }
    }

    /// The choices the plans offer: dropping the foreign keys that point in, closing others' connections to a
    /// database, or CASCADE for kinds that have it.
    func offeredOptions(isDatabase: Bool, isAzureLike: Bool, dialect: any RelationalDialect) -> [RelationalChangeOption] {
        var offered: [RelationalChangeOption] = []
        if plans[RelationalExplorerDropOptions(dropsReferencingForeignKeys: true)] != nil {
            offered.append(RelationalChangeOption(id: "fks", title: "Drop the foreign keys that point at it from other tables too",
                                                  help: "Without this, they stop the drop.", isOn: false))
        }
        if isDatabase, let closing = plans[RelationalExplorerDropOptions(closesConnections: true)],
           closing.statements != plans[RelationalExplorerDropOptions()]?.statements {
            offered.append(RelationalChangeOption(id: "close", title: "Close everyone’s connections to it first",
                                                  help: "A database in use can’t be dropped, and PuggleDB’s own connections to it count too. "
                                                      + "Open transactions on them are rolled back.", isOn: true))
        }
        if plans[RelationalExplorerDropOptions(cascade: true)] != nil {
            offered.append(RelationalChangeOption(id: "cascade", title: "Drop what depends on it too (CASCADE)",
                                                  help: "Views that use it and foreign keys that point at it go with it; without this, they stop the drop.",
                                                  isOn: false))
        }
        return offered
    }

    /// What the sheet says under the SQL: the plan's notes, what uses what's dropped, the foreign keys that point at
    /// it, and that references in dynamic SQL aren't found.
    func warning(for targets: [RelationalDefinitionTarget]) -> String? {
        guard let plan = plans[RelationalExplorerDropOptions()] else { return nil }
        var sentences = plan.notes
        if !plan.dependents.isEmpty {
            let names = plan.dependents.map(RelationalExplorerNames.describe)
            sentences.append("Used by " + RelationalExplorerNames.list(names) + ": " + (plan.dependents.count == 1 ? "it stops" : "they stop")
                             + " working once \(targets.count == 1 ? "it’s" : "they’re") gone.")
        }
        if !plan.referencingForeignKeys.isEmpty {
            let names = plan.referencingForeignKeys.map { "\($0.table.displayName) (\($0.constraint))" }
            sentences.append("Foreign keys point at it from " + RelationalExplorerNames.list(names) + ".")
        }
        if let note, plan.dependents.isEmpty || !sentences.contains(note) { sentences.append(note) }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }
}

extension RelationalExplorerNames {
    /// "a, b and c", with "and 4 more" past six.
    static func list(_ names: [String]) -> String {
        let shown = names.count > 6 ? Array(names.prefix(5)) + ["\(names.count - 5) more"] : names
        guard shown.count > 1 else { return shown.first ?? "" }
        return shown.dropLast().joined(separator: ", ") + " and " + (shown.last ?? "")
    }

    /// A target in a sentence: "dbo.ActiveCustomers (view)".
    static func describe(_ target: RelationalDefinitionTarget) -> String {
        switch target {
        case .object(let ref, let kind): "\(ref.displayName) (\(kind.displayName.lowercased()))"
        case .routine(let routine):
            "\(routine.schema.isEmpty ? "" : routine.schema + ".")\(routine.name) (\(routine.kind == .procedure ? "procedure" : "function"))"
        case .schema(_, let name): "\(name) (schema)"
        case .index(let ref, let name): "\(name) on \(ref.displayName) (index)"
        case .trigger(let ref, let name): "\(name) on \(ref.displayName) (trigger)"
        case .other(let kind, _, let schema, let name, let parent):
            "\(parent.map { $0.displayName + "." } ?? schema.map { $0 + "." } ?? "")\(name) (\(words(for: kind).lowercased()))"
        }
    }
}

// MARK: Duplicating a table

/// The statements that copy a table under a new name, from its details and the dialect's writers: the table with its
/// columns, its primary key, unique and check constraints (named for the copy), its rows (keeping identity values when
/// the kind lets INSERTs give them), and its other indexes.
enum RelationalTableDuplicate {
    static func statements(copying details: RelationalTableDetails, to target: RelationalObjectRef, rows: Bool,
                           identity: (enable: [String], disable: [String])?, dialect: any RelationalDialect) -> [String] {
        let source = details.object.ref
        let drafts = details.columns.sorted { $0.position < $1.position }.map { column in
            RelationalColumnDraft(name: column.name, type: column.type.name, isNullable: column.isNullable, defaultExpression: column.defaultExpression,
                                  identity: column.identity == .none ? nil : RelationalColumnDraft.Identity(seed: column.identitySeed ?? "1",
                                                                                                             increment: column.identityIncrement ?? "1",
                                                                                                             isAlways: column.identity == .always),
                                  computedExpression: column.computedExpression, isPersisted: column.isPersisted, collation: column.collation,
                                  comment: column.comment)
        }
        let constraints = details.constraints.filter { [.primaryKey, .unique, .check].contains($0.kind) }.map { constraint in
            RelationalConstraintDraft(name: renamed(constraint.name, from: source.name, to: target.name), kind: constraint.kind, columns: constraint.columns,
                                      expression: constraint.kind == .check ? constraint.definition : nil,
                                      isClustered: details.indexes.first { $0.name == constraint.index }.map(\.isClustered))
        }
        var statements: [String]
        if let sqlite = dialect as? SQLiteDialect {
            // SQLite adds a key or a check only by making a table again: the copy is made with them, WITHOUT ROWID and
            // STRICT as its table is.
            let options = SQLiteDialect.tableOptions(of: details.definition)
            statements = sqlite.createTable(target, columns: drafts, constraints: constraints, comment: details.object.comment ?? "",
                                            withoutRowID: options.withoutRowID, isStrict: options.isStrict)
        } else {
            statements = dialect.createTable(target, columns: drafts, comment: details.object.comment ?? "")
            for constraint in constraints { statements += dialect.addConstraint(constraint, to: target) }
        }
        if rows {
            let written = details.columns.filter { $0.computedExpression == nil && !$0.isRowVersion && !$0.isGeneratedAlways }
                .filter { $0.identity == .none || identity != nil }
            let names = written.map { dialect.quoteIdentifier($0.name) }.joined(separator: ", ")
            let keepsIdentity = identity != nil && written.contains { $0.identity != .none }
            if keepsIdentity, let identity { statements += identity.enable }
            if !written.isEmpty {
                statements.append("INSERT INTO \(dialect.qualifiedName(target)) (\(names)) SELECT \(names) FROM \(dialect.qualifiedName(source))")
            }
            if keepsIdentity, let identity { statements += identity.disable }
        }
        for index in details.indexes where index.constraint == nil && index.isValid {
            statements += dialect.createIndex(RelationalIndexDraft(name: renamed(index.name, from: source.name, to: target.name), keys: index.keys,
                                                                   includedColumns: index.includedColumns, isUnique: index.isUnique,
                                                                   isClustered: index.isClustered, method: index.method, predicate: index.predicate),
                                              on: target)
        }
        return statements
    }

    /// A constraint's or index's name for the copy: the table's name in it replaced by the copy's, else the copy's name
    /// added ("PK_Orders" → "PK_Orders_copy", "IX_status" → "IX_status_Orders_copy").
    static func renamed(_ name: String, from source: String, to target: String) -> String {
        if name.range(of: source, options: .caseInsensitive) != nil {
            return name.replacingOccurrences(of: source, with: target, options: .caseInsensitive)
        }
        return name + "_" + target
    }
}

// MARK: Forms

/// A name typed in a sheet (a new database's, schema's, or an object's new name), and what's wrong with it.
@Observable
final class RelationalExplorerNameForm {
    /// What's named, in words: "database", "schema", "procedure".
    let what: String
    /// Names (lower-cased) it mustn't take.
    let existing: Set<String>
    let maxLength: Int
    /// The name it has now, for a rename.
    let original: String
    var name: String
    /// A database's collation, a schema's owner; empty for the server's choice.
    var extra = ""

    init(what: String, existing: Set<String>, maxLength: Int, original: String = "") {
        self.what = what
        self.existing = existing
        self.maxLength = maxLength
        self.original = original
        name = original
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    var trimmedExtra: String { extra.trimmingCharacters(in: .whitespaces) }

    /// Whether `name` is still the name the object has, scalar for scalar: an untouched name is no new name, even when
    /// white space at its ends makes it another name than the one typed would be (fields trim what's typed).
    private func isOriginal(_ text: String) -> Bool { !original.isEmpty && text.unicodeScalars.elementsEqual(original.unicodeScalars) }

    var problem: String? {
        if isOriginal(self.name) { return "Type its new name." }
        let name = trimmedName
        if name.isEmpty { return original.isEmpty ? "Type a name for the \(what)." : "Type its new name." }
        if isOriginal(name) { return "Type its new name." }
        if name.count > maxLength { return "Names are at most \(maxLength) characters long." }
        if existing.contains(name.lowercased()) { return "There’s already a \(what) named “\(name)”." }
        return nil
    }

    /// CREATE DATABASE, with its collation.
    func databaseChange(dialect: any RelationalDialect, database: String) -> RelationalChange {
        let options = trimmedExtra.isEmpty ? [:] : ["COLLATE": trimmedExtra]
        return RelationalChange(dialectStatements: dialect.createDatabase(trimmedName, options: options), mode: .eachOnItsOwn, database: database,
                                dialect: dialect)
    }

    /// CREATE SCHEMA, owned by the owner given.
    func schemaChange(dialect: any RelationalDialect, database: String) -> RelationalChange {
        RelationalChange(dialectStatements: dialect.createSchema(trimmedName, owner: trimmedExtra), mode: .together, database: database, dialect: dialect)
    }
}

/// Duplicate Table…'s form: the copy's name, and whether it gets the rows (keeping their identity values).
@Observable
final class RelationalDuplicateForm {
    let source: RelationalObjectRef
    let maxLength: Int
    /// The kind lets INSERTs give identity values.
    let keepsIdentityAvailable: Bool
    /// What the kind calls a column that numbers rows: "identity", "AUTO_INCREMENT".
    let identityName: String
    var name: String
    var copiesRows = true
    var keepsIdentity = true

    init(source: RelationalObjectRef, maxLength: Int, keepsIdentityAvailable: Bool, identityName: String = "identity") {
        self.source = source
        self.maxLength = maxLength
        self.keepsIdentityAvailable = keepsIdentityAvailable
        self.identityName = identityName
        name = source.name + "_copy"
    }

    /// Where the copy goes: the table's schema, where it has one, and its database.
    var place: String { "The copy goes beside it, in " + (source.schema.isEmpty ? "" : source.schema + ", in ") + source.database + "." }

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    var problem: String? {
        if trimmedName.isEmpty { return "Type a name for the copy." }
        if trimmedName.caseInsensitiveCompare(source.name) == .orderedSame { return "The copy needs a name of its own." }
        if trimmedName.count > maxLength { return "Names are at most \(maxLength) characters long." }
        return nil
    }
}

private struct RelationalNewDatabaseView: View {
    @Bindable var form: RelationalExplorerNameForm
    @Bindable var flow: RelationalFormFlow
    let dialect: any RelationalDialect
    let database: String
    let connectionName: String

    var body: some View {
        RelationalFormSheet(title: "New Database", subtitle: "On \(connectionName). The server makes its files where it keeps databases.", flow: flow,
                            syntax: dialect, problem: form.problem,
                            preview: (sql: form.problem == nil ? form.databaseChange(dialect: dialect, database: database).script : "", action: "Create Database"),
                            width: 520) {
            FieldRow("Name", width: 80) {
                TextField("shop", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Database name")
            }
            FieldRow("Collation", width: 80) {
                TextField("The server’s default", text: $form.extra).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Collation")
            }
        }
        .font(.db(12))
    }
}

private struct RelationalNewSchemaView: View {
    @Bindable var form: RelationalExplorerNameForm
    @Bindable var flow: RelationalFormFlow
    let dialect: any RelationalDialect
    let database: String

    var body: some View {
        RelationalFormSheet(title: "New Schema", subtitle: "In \(database).", flow: flow, syntax: dialect, problem: form.problem,
                            preview: (sql: form.problem == nil ? form.schemaChange(dialect: dialect, database: database).script : "", action: "Create Schema"),
                            width: 500) {
            FieldRow("Name", width: 80) {
                TextField("sales", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Schema name")
            }
            FieldRow("Owner", width: 80) {
                TextField("You", text: $form.extra).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Owner")
            }
        }
        .font(.db(12))
    }
}

private struct RelationalRenameView: View {
    @Bindable var form: RelationalExplorerNameForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    let kindName: String
    let place: String

    var body: some View {
        RelationalFormSheet(title: "Rename the \(kindName.lowercased()) “\(form.original)”", subtitle: place, flow: flow, syntax: syntax, problem: form.problem,
                            width: 480) {
            FieldRow("New name", width: 80) {
                TextField(form.original, text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("New name")
            }
        }
        .font(.db(12))
    }
}

private struct RelationalDuplicateView: View {
    @Bindable var form: RelationalDuplicateForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Duplicate “\(form.source.displayName)”", subtitle: form.place, flow: flow, syntax: syntax, problem: form.problem, width: 500) {
            FieldRow("Name", width: 80) {
                TextField(form.source.name + "_copy", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Name of the copy")
            }
            Toggle("Copy its rows", isOn: $form.copiesRows).toggleStyle(.checkbox)
            if form.keepsIdentityAvailable {
                Toggle("Keep the rows’ \(form.identityName) values", isOn: $form.keepsIdentity).toggleStyle(.checkbox).disabled(!form.copiesRows)
                    .help("Otherwise the copy numbers its rows itself.")
            }
        }
        .font(.db(12))
    }
}
