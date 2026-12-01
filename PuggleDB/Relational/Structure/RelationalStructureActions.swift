import AppKit
import PuggleDBKit
import SwiftUI

// MARK: Reviewing and applying edits

extension RelationalStructureModel {
    /// Review Changes…: the plan the kind makes of the pending edits, in the review sheet (a rebuild’s, when they can’t
    /// be made in place).
    func reviewChanges() {
        guard !edits.isEmpty else { return }
        review(edits, includesPending: true)
    }

    /// Plans edits (reading from the server what the plan needs) and shows the review sheet.
    func review(_ edits: [RelationalTableEdit], includesPending: Bool) {
        guard let details, let session = connection.session, let kind = structureKind else { return }
        planTask?.cancel()
        isPlanning = true
        notice = nil
        planTask = Task { [weak self] in
            do {
                let plan = try await kind.plan(edits, for: details, session: session)
                guard let self, !Task.isCancelled else { return }
                isPlanning = false
                presentReview(of: plan, edits: edits, includesPending: includesPending, kind: kind)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isPlanning = false
                if connection.noteFailure(error) { return }
                notice = ("The changes couldn’t be planned: " + OpenConnection.message(error), true)
            }
        }
    }

    /// The review sheet for a plan of edits: a rebuild’s (destructive, its name typed to confirm, with what it makes
    /// again or loses) when the plan rebuilds the table.
    @discardableResult
    func presentReview(of plan: RelationalChangePlan, edits: [RelationalTableEdit], includesPending: Bool, kind: RelationalStructureKind)
        -> RelationalChangeState? {
        guard !plan.statements.isEmpty else {
            let title = plan.requiresRebuild ? "“\(object.name)” can’t be rebuilt" : "There’s nothing to change"
            tell(title, plan.notes.joined(separator: "\n\n"), over: hostWindow)
            return nil
        }
        guard let runner = RelationalConnectionChangeRunner(connection) else { return nil }
        let change = kind.change(for: plan, database: object.database)
        let destructive = plan.requiresRebuild || edits.contains(where: RelationalStructureWords.isDestructive)
        let described = edits.filter { if case .moveColumn = $0 { false } else { true } }.map { "• " + RelationalStructureWords.describe($0) }
        let moves = edits.contains { if case .moveColumn = $0 { true } else { false } }
        let title: String
        let message: String
        if plan.requiresRebuild {
            title = "Rebuild \(object.displayName)?"
            let lines = (moves ? ["• Put the columns in a new order"] : []) + described
            message = (lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n\n")
                + "These changes can’t be made in place, so the table is rebuilt: its rows are copied into a new table with the changes, and the old one "
                + "is dropped, all in one transaction. Read the whole script before running it."
        } else {
            title = edits.count == 1 ? "Apply 1 change to \(object.displayName)?" : "Apply \(edits.count) changes to \(object.displayName)?"
            message = described.joined(separator: "\n")
        }
        let confirmName: String? = plan.requiresRebuild ? (connection.isProduction ? connection.name : object.name)
            : (connection.isProduction && destructive ? connection.name : nil)
        let state = RelationalChangeState(title: title, message: message, actionTitle: plan.requiresRebuild ? "Rebuild Table" : "Apply Changes",
                                          isDestructive: destructive, connection: runner, change: change, confirmName: confirmName,
                                          notes: plan.notes)
        state.notesTitle = plan.requiresRebuild ? "What’s made again or lost" : "What to know"
        state.isLarge = plan.requiresRebuild || plan.statements.count > 8
        let count = edits.count
        state.onDone = { [weak self] in
            guard let self else { return }
            if includesPending { self.edits = [] } else { self.edits.removeAll { edits.contains($0) } }
            changed(plan.requiresRebuild ? "Rebuilt \(object.displayName)." : count == 1 ? "Applied the change." : "Applied \(count) changes.")
        }
        state.onPartlyApplied = { [weak self] in self?.load() }
        state.present(over: hostWindow)
        return state
    }

    /// After a change: says what was done, reads the table again, and has the explorer read it again too.
    func changed(_ message: String) {
        notice = (message, false)
        load()
        RelationalStructureRefresh.objectChanged(object, on: connection)
    }

    /// Shows the review sheet for statements that change the table at once (a setting, a trigger, statistics).
    @discardableResult
    func presentChange(_ statements: [String], together: Bool = true, title: String, message: String, action: String, destructive: Bool = false,
                       notes: [String] = [], done: String) -> RelationalChangeState? {
        guard !statements.isEmpty, let kind = structureKind, let runner = RelationalConnectionChangeRunner(connection) else { return nil }
        let change = kind.change(statements, together: together, database: object.database)
        let state = RelationalChangeState(title: title, message: message, actionTitle: action, isDestructive: destructive, connection: runner, change: change,
                                          confirmName: connection.isProduction && destructive ? connection.name : nil, notes: notes)
        state.onDone = { [weak self] in self?.changed(done) }
        state.onPartlyApplied = { [weak self] in self?.load() }
        state.present(over: hostWindow)
        return state
    }

    // MARK: Settings

    /// Changes a Storage or Options setting to one of its choices, through the review sheet.
    @discardableResult
    func change(_ setting: RelationalStructureSetting, to choiceID: String) -> RelationalChangeState? {
        guard choiceID != setting.current, canRunChanges, let choice = setting.choices.first(where: { $0.id == choiceID }) else { return nil }
        let was = setting.currentChoice?.title ?? setting.current
        return presentChange(choice.statements, together: !setting.runsAlone, title: "Change “\(setting.title)” to “\(choice.title)”?",
                             message: "\(setting.title) of \(object.displayName) goes from “\(was)” to “\(choice.title)”.", action: "Change",
                             notes: setting.note.map { [$0] } ?? [], done: "“\(setting.title)” is now “\(choice.title)”.")
    }

    /// Edit Description…: the table’s description, kept as an edit until the changes are applied.
    func editTableDescription() {
        let current = preview?.comment ?? ""
        Task {
            guard let text = await askForText("Describe \(object.displayName)", "The description is kept with the table, for people reading its structure.",
                                              value: current, placeholder: "What the table holds", action: "Set Description", over: hostWindow) else { return }
            setTableComment(text)
        }
    }

    // MARK: Triggers

    /// Turns a trigger on or off, through the review sheet.
    @discardableResult
    func toggleTrigger(_ name: String) -> RelationalChangeState? {
        guard let trigger = details?.triggers.first(where: { $0.name == name }),
              let statements = structureKind?.triggerStatements(name, of: object, enable: !trigger.isEnabled) else { return nil }
        let enable = !trigger.isEnabled
        return presentChange(statements, title: "\(enable ? "Enable" : "Disable") the trigger “\(name)”?",
                             message: enable ? "It runs again when \(object.displayName)’s rows change."
                                 : "It stops running when \(object.displayName)’s rows change, until it’s enabled again.",
                             action: enable ? "Enable" : "Disable", done: "The trigger “\(name)” is \(enable ? "enabled" : "disabled").")
    }

    /// Drops a trigger, through the review sheet.
    @discardableResult
    func dropTrigger(_ name: String) -> RelationalChangeState? {
        guard let dialect = connection.dialect else { return nil }
        return presentChange(dialect.drop(.trigger(object, name), cascade: false), title: "Drop the trigger “\(name)”?",
                             message: "It stops running and is gone; its definition can’t be brought back.", action: "Drop Trigger", destructive: true,
                             done: "Dropped the trigger “\(name)”.")
    }

    /// New Trigger…: a console with the kind’s trigger template for this table.
    func newTrigger() {
        guard let text = structureKind?.template("trigger", schema: object.schema, table: object) else { return }
        connection.workspace?.openConsole(in: connection, database: object.database, script: text)
    }

    // MARK: Statistics

    /// Drops a statistic, through the review sheet.
    @discardableResult
    func dropStatistics(_ name: String) -> RelationalChangeState? {
        guard let statements = structureKind?.statisticsStatements(.drop(name), on: object) else { return nil }
        return presentChange(statements, title: "Drop the statistics “\(name)”?",
                             message: "Queries are planned without them; the server makes its own again where it needs them.", action: "Drop Statistics",
                             destructive: true, done: "Dropped the statistics “\(name)”.")
    }

    // MARK: Elsewhere

    /// Show DDL: the object’s CREATE script.
    func showDDL() {
        connection.workspace?.openDDL(.object(object, kind), in: connection)
    }

    /// A part’s script in a definition tab (an index’s, a trigger’s, a constraint’s).
    func showDDL(_ target: RelationalDefinitionTarget) {
        connection.workspace?.openDDL(target, in: connection)
    }

    func openRows() {
        connection.workspace?.openTable(object, in: connection)
    }

    func openStructure(of table: RelationalObjectRef) {
        connection.workspace?.openStructure(table, in: connection)
    }

    /// The diagram of the object’s schema.
    func showDiagram() {
        connection.workspace?.openDiagram(database: object.database, schema: object.schema, in: connection)
    }

    /// The target a key or constraint is scripted by.
    func constraintTarget(_ name: String) -> RelationalDefinitionTarget {
        .other(kind: "constraint", database: object.database, schema: object.schema, name: name, parent: object)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: The explorer

/// Has the explorer read again what the structure area changed or made: a table’s own folders (its columns, keys,
/// indexes…), or the folders that list a database’s objects.
@MainActor
enum RelationalStructureRefresh {
    /// The folders kinds list a database’s objects in.
    static let objectFolders: Set<String> = [
        "tables", "views", "synonyms", "sequences", "types", "userDefinedDataTypes", "userDefinedTableTypes", "storedProcedures", "procedures",
        "functions", "scalarValuedFunctions", "tableValuedFunctions", "programmability", "schemas", "schema", "databaseTriggers",
    ]

    /// Forgets the children of an object’s own nodes (its columns, keys, indexes, triggers, statistics…), so the
    /// explorer reads them again as it shows them.
    static func objectChanged(_ object: RelationalObjectRef, on connection: RelationalOpenConnection) {
        let known = (connection.explorerRoots ?? []) + connection.explorerChildren.values.flatMap { $0 }
        let own = known.filter { node in
            guard let ref = node.object else { return false }
            return ref.database.caseInsensitiveCompare(object.database) == .orderedSame && ref.schema.caseInsensitiveCompare(object.schema) == .orderedSame
                && ref.name.caseInsensitiveCompare(object.name) == .orderedSame
        }
        for id in Set(own.map(\.id)) where connection.explorerChildren[id] != nil {
            connection.forgetChildren(of: id)
        }
    }

    /// Forgets the children of the nodes that list a database’s objects, so a new object shows.
    static func objectsChanged(in database: String, on connection: RelationalOpenConnection) {
        let known = (connection.explorerRoots ?? []) + connection.explorerChildren.values.flatMap { $0 }
        let listing = known.filter { node in
            objectFolders.contains(node.kind) && node.database?.caseInsensitiveCompare(database) == .orderedSame
        }
        for id in Set(listing.map(\.id)) where connection.explorerChildren[id] != nil {
            connection.forgetChildren(of: id)
        }
    }
}
