import AppKit
import PuggleDBKit
import SwiftUI

/// MySQL's sheets for procedures, functions and triggers: New Procedure…, New Function… and New Trigger… show the CREATE
/// they run under their form and run it with their action button; Edit… opens an existing one as the server has it, and
/// its Review SQL page shows what the edit runs (an ALTER, or a DROP and a CREATE: MySQL has no CREATE OR REPLACE for
/// these), exactly what's dropped, and what's worth knowing, before anything runs. The statements, and what keeps the old
/// one when MySQL refuses the new one, are the Kit's (`MySQLRoutineDraft`, `MySQLTriggerDraft`, `MySQLStoredProgramEdit`).
@MainActor
enum MySQLStoredProgramSheets {
    // MARK: New

    /// New Procedure… or New Function…, in `database`.
    static func newRoutine(_ kind: RelationalRoutine.Kind, in database: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let dialect = connection.dialect as? MySQLDialect, let runner = RelationalConnectionChangeRunner(connection) else { return }
        let form = MySQLRoutineForm(kind, in: database, dialect: dialect)
        let title = "New " + form.kindTitle
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let change = dialect.structureChange(dialect.createRoutine(form.draft), together: false, database: database)
            let state = RelationalChangeState(title: title, message: "", actionTitle: "Create \(form.kindTitle)", connection: runner, change: change)
            state.onDone = { refresh(database, on: connection) }
            return state
        }
        form.load(on: connection)
        RelationalFormFlow.present(title, over: window, flow: flow, form: form, resizable: true) {
            MySQLRoutineView(form: form, flow: flow, dialect: dialect, title: title, subtitle: form.subtitle)
        }
    }

    /// New Trigger…, on `table` (or the one chosen in the sheet), in `database`.
    static func newTrigger(on table: RelationalObjectRef?, in database: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let dialect = connection.dialect as? MySQLDialect, let runner = RelationalConnectionChangeRunner(connection) else { return }
        // The table of the tab in front may be another database's than the one selected.
        let form = MySQLTriggerForm(on: table.flatMap { $0.database == database ? $0 : nil }, in: database, dialect: dialect)
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let change = dialect.structureChange(dialect.createTrigger(form.draft), together: false, database: database)
            let state = RelationalChangeState(title: "New Trigger", message: "", actionTitle: "Create Trigger", connection: runner, change: change)
            let table = form.draft.table
            state.onDone = { refresh(database, triggersOf: table, on: connection) }
            return state
        }
        form.load(on: connection)
        RelationalFormFlow.present("New Trigger", over: window, flow: flow, form: form, resizable: true) {
            MySQLTriggerView(form: form, flow: flow, dialect: dialect, title: "New Trigger", subtitle: form.subtitle)
        }
    }

    // MARK: Edit

    /// Whether Edit… opens what a target names: a procedure, a function or a trigger.
    static func edits(_ target: RelationalDefinitionTarget) -> Bool {
        switch target {
        case .routine(let routine): routine.kind == .procedure || routine.kind == .function
        case .trigger: true
        default: false
        }
    }

    /// Edit Procedure…, Edit Function… or Edit Trigger…: reads it as the server has it, then opens its sheet; says why
    /// when it can't be read (an account that may not see it, a routine in another language).
    static func edit(_ target: RelationalDefinitionTarget, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard edits(target), let session = connection.session, let dialect = connection.dialect as? MySQLDialect else { return }
        let reader = MySQLCatalogReader(server: dialect.server)
        Task {
            do {
                // The binary log's rules are read too: an edit that drops a function or trigger MySQL won't let the
                // account make again must not drop it.
                let rules = try? await MySQLStoredProgramRules.read(session: session)
                switch target {
                case .routine(let routine):
                    let definition = try await reader.routineDefinition(routine, session: session)
                    present(MySQLRoutineForm(definition, dialect: dialect, rules: rules), on: connection, dialect: dialect, over: window)
                case .trigger(let table, let name):
                    let definition = try await reader.triggerDefinition(name, on: table, session: session)
                    present(MySQLTriggerForm(definition, dialect: dialect, rules: rules), on: connection, dialect: dialect, over: window)
                default:
                    break
                }
            } catch {
                if connection.noteFailure(error) { return }
                tell("“\(target.name)” couldn’t be opened to edit.", OpenConnection.message(error), over: window)
            }
        }
    }

    /// A routine's Edit sheet.
    static func present(_ form: MySQLRoutineForm, on connection: RelationalOpenConnection, dialect: MySQLDialect, over window: NSWindow?) {
        guard let runner = RelationalConnectionChangeRunner(connection) else { return }
        let database = form.database
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil, let edit = form.edit, !edit.statements.isEmpty else { return nil }
            return review(of: edit, dialect: dialect, runner: runner) { refresh(database, on: connection) }
        }
        form.load(on: connection)
        RelationalFormFlow.present("Edit \(form.kindTitle)", over: window, flow: flow, form: form, resizable: true) {
            MySQLRoutineView(form: form, flow: flow, dialect: dialect, title: "Edit \(form.kindTitle) “\(form.name)”", subtitle: form.subtitle)
        }
    }

    /// A trigger's Edit sheet.
    static func present(_ form: MySQLTriggerForm, on connection: RelationalOpenConnection, dialect: MySQLDialect, over window: NSWindow?) {
        guard let runner = RelationalConnectionChangeRunner(connection) else { return }
        let (database, table) = (form.database, form.draft.table)
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil, let edit = form.edit, !edit.statements.isEmpty else { return nil }
            return review(of: edit, dialect: dialect, runner: runner) { refresh(database, triggersOf: table, on: connection) }
        }
        form.load(on: connection)
        RelationalFormFlow.present("Edit Trigger", over: window, flow: flow, form: form, resizable: true) {
            MySQLTriggerView(form: form, flow: flow, dialect: dialect, title: "Edit Trigger “\(form.name)”", subtitle: form.subtitle)
        }
    }

    /// The review of an edit: its statements, and what's worth knowing. One that drops something is destructive, and on a
    /// production connection confirmed by typing the connection's name. `refresh` has what shows the object read it again,
    /// once the edit is made or has stopped part way.
    static func review(of edit: MySQLStoredProgramEdit, dialect: MySQLDialect, runner: RelationalConnectionChangeRunner,
                       refresh: @escaping () -> Void) -> RelationalChangeState {
        var change = dialect.structureChange(edit.statements, together: false, database: edit.database)
        change.setup = edit.setup
        let drops = edit.dropped != nil
        if drops { change.runNote = "The statements run in order on one connection, and MySQL commits each as it runs." }
        let verb = switch edit.way {
        case .rename: "Make the \(edit.what) “\(edit.name)” under a new name?"
        case .replace: "Drop the \(edit.what) “\(edit.name)” and make it again?"
        case .alter, .nothing: "Change the \(edit.what) “\(edit.name)”?"
        }
        let state = RelationalChangeState(title: verb, message: "", actionTitle: "Apply Changes", isDestructive: drops,
                                          connection: MySQLStoredProgramRunner(runner, edit: edit, onStopped: refresh), change: change,
                                          confirmName: drops && runner.isProduction ? runner.name : nil, notes: edit.notes)
        state.isLarge = true
        state.onDone = refresh
        return state
    }

    // MARK: Afterwards

    /// Has the explorer read a database's folders again, and the open structure tabs of a table whose triggers changed.
    static func refresh(_ database: String, triggersOf table: RelationalObjectRef? = nil, on connection: RelationalOpenConnection) {
        RelationalStructureRefresh.objectsChanged(in: database, on: connection)
        for tab in connection.workspace?.tabs ?? [] where tab.connection === connection {
            if let table, let structure = tab.structure, structure.object == table { structure.load() }
            if let ddl = tab.ddl, ddl.database == database, edits(ddl.target) { ddl.load() }
        }
    }
}

/// Runs an edit of a procedure, function or trigger for the review sheet, as the Kit does
/// (`MySQLStoredProgramEdit.run`): on a connection of its own, the settings it was made under and MySQL's check of the new
/// definition first, and the old one put back when the new one can't be made. A failure says what it left.
final class MySQLStoredProgramRunner: RelationalChangeRunning {
    private let base: RelationalConnectionChangeRunner
    let edit: MySQLStoredProgramEdit
    /// After an edit that stopped with something dropped, made or not known.
    private let onStopped: () -> Void

    init(_ base: RelationalConnectionChangeRunner, edit: MySQLStoredProgramEdit, onStopped: @escaping () -> Void) {
        self.base = base
        self.edit = edit
        self.onStopped = onStopped
    }

    var name: String { base.name }
    var displayColor: ConnectionColor? { base.displayColor }
    var isReadOnly: Bool { base.isReadOnly }
    var isProduction: Bool { base.isProduction }
    var isConnected: Bool { base.isConnected }
    var changeSyntax: any RelationalSyntax { base.changeSyntax }
    /// Stop ends an edit until its first statement has run, and one that’s begun goes on to its end (`edit.run`).
    var stopsChanges: Bool { base.stopsChanges }

    func runChange(_ change: RelationalChange) async throws {
        guard let session = base.connection.session else { throw DatabaseError.connection(message: "“\(name)” isn’t connected.") }
        do {
            try await edit.run(session: session)
        } catch let error as MySQLStoredProgramEditError {
            if error.outcome != .untouched { onStopped() }
            base.connection.noteFailure(error.underlying)
            throw RelationalChange.Failure(message: OpenConnection.message(error), statement: nil, count: edit.statements.count, applied: error.applied,
                                           cause: error.underlying)
        } catch {
            base.connection.noteFailure(error)
            throw error
        }
    }
}

// MARK: - The sheet

/// What the procedure, function and trigger sheets share: the form's fields on the left, the body in the SQL editor on
/// the right over the SQL the sheet runs, what keeps it from running, and its buttons. A new one runs from here; an edit
/// goes on to its review, which adds exactly what's dropped.
struct MySQLStoredProgramFrame<Fields: View>: View {
    let title: String
    let subtitle: String
    @Bindable var flow: RelationalFormFlow
    let bodyModel: MySQLStoredProgramBody
    let dialect: MySQLDialect
    /// Why it can't be made or changed yet, or nil.
    let problem: String?
    /// What to know that doesn't keep it from running, or nil.
    let advice: String?
    /// The SQL as the form has it now.
    let sql: String
    /// The new object's button; nil for an edit, which is reviewed first.
    let createTitle: String?
    /// Whether the form differs from what the server has.
    let hasChanges: Bool
    /// What the edit drops, for its review.
    let dropped: String?
    @ViewBuilder let fields: () -> Fields

    var body: some View {
        Group {
            if let review = flow.review {
                reviewPage(review)
            } else {
                form
            }
        }
        .frame(minWidth: 920, idealWidth: 980, minHeight: 560, idealHeight: 640)
        // A syntax error's line is underlined in the body.
        .onChange(of: flow.running?.problem) { bodyModel.mark(flow.running?.failure?.cause) }
        .onChange(of: flow.review?.problem) { bodyModel.mark(flow.review?.failure?.cause) }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.db(15, .bold)).lineLimit(1)
                Text(subtitle).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)
            Divider()
            HStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) { fields() }
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 440)
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text("What it does").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    RelationalSQLEditor(model: bodyModel)
                        .frame(minHeight: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                    Text("SQL").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary).padding(.top, 7)
                    RelationalSQLText(text: sql, syntax: dialect, showsLineNumbers: false, wraps: true, fontSize: 11.5, accessibilityLabel: "SQL preview")
                        .frame(height: 150)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                }
                .padding(18)
            }
            .frame(maxHeight: .infinity)
            Divider()
            footer
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let advice {
                Label(advice, systemImage: "info.circle.fill").font(.db(11.5)).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let failure = flow.running?.problem {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                    Text(failure).font(.db(12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            HStack {
                Spacer()
                if flow.running?.isRunning == true { ProgressView().controlSize(.small) }
                if createTitle == nil, !hasChanges {
                    Text("Nothing has changed yet.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
                RelationalCancelButton(running: flow.running) { flow.close() }
                if let createTitle {
                    Button(createTitle) { Task { await flow.runNow() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(problem != nil || flow.running?.isRunning == true)
                } else {
                    Button("Review SQL…") { flow.showReview() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(problem != nil || !hasChanges)
                }
            }
        }
        .padding(14)
    }

    private func reviewPage(_ review: RelationalChangeState) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    RelationalReviewPane(state: review)
                    if let dropped { droppedBox(dropped) }
                }
                .padding(18)
            }
            Divider()
            RelationalReviewButtons(state: review) { flow.review = nil }
                .padding(14)
        }
    }

    /// What the edit drops, exactly as the server has it.
    private func droppedBox(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("What’s dropped").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc").font(.db(11))
                }
                .buttonStyle(.borderless)
                .help("Copy what’s dropped, as a script that makes it again")
            }
            RelationalSQLText(text: text, syntax: dialect, showsLineNumbers: false, wraps: true, fontSize: 12, accessibilityLabel: "What’s dropped")
                .frame(height: min(max(RelationalSQLText.height(of: text, width: 900), 52), 240))
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
        }
    }
}

/// A type as the sheets take one: typed, or chosen from MySQL's.
struct MySQLTypeField: View {
    @Binding var type: String
    let types: [String]
    let label: String

    var body: some View {
        HStack(spacing: 2) {
            TextField("Type", text: $type).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel(label).help(type)
            Menu {
                ForEach(types, id: \.self) { name in Button(name) { type = name } }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Choose the type")
            .help("Choose one of MySQL’s types")
        }
    }
}
