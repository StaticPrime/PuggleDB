import Foundation
import Observation
import PuggleDBKit
import SwiftUI

/// The New Trigger… and Edit Trigger… sheets' state: the table it's on, when it runs (before or after each row is added,
/// changed or deleted), its place among the table's triggers for the same moment, its name and its body, as a
/// `MySQLTriggerDraft`. An existing trigger comes in as the server has it, and goes out as the edit that changes it
/// (`MySQLStoredProgramEdit`).
@Observable
final class MySQLTriggerForm {
    let database: String
    /// The trigger as the server has it, when one is edited.
    let original: MySQLTriggerDefinition?
    @ObservationIgnored let dialect: MySQLDialect
    /// The dialect the body reads in: the session's, or an existing trigger's own SQL mode.
    @ObservationIgnored let bodyDialect: MySQLDialect
    /// The database's tables, once read.
    private(set) var tables: [RelationalObjectRef] = []
    /// The table it's on; nil until one is chosen.
    var table: RelationalObjectRef? {
        didSet {
            guard table != oldValue else { return }
            others = []
            order = nil
            bodyModel.rowColumns = []
            suggestName()
            loadTable()
        }
    }
    var name: String
    /// "BEFORE" or "AFTER".
    var timing: String { didSet { if timing != oldValue { momentChanged() } } }
    /// "INSERT", "UPDATE" or "DELETE".
    var event: String { didSet { if event != oldValue { momentChanged() } } }
    /// Its place among the table's triggers for the same moment; nil for after them all.
    var order: MySQLTriggerDraft.Order?
    /// The table's other triggers, once read.
    private(set) var others: [MySQLTriggerInfo] = []
    var body: String
    /// What the binary log asks of whoever makes triggers, once read.
    private(set) var rules: MySQLStoredProgramRules?
    /// The body's editor.
    @ObservationIgnored private(set) var bodyModel: MySQLStoredProgramBody
    /// The name the form suggested last, replaced while it's still the one there.
    @ObservationIgnored private var suggestedName = ""
    @ObservationIgnored private weak var connection: RelationalOpenConnection?

    static let timings = ["BEFORE", "AFTER"]
    static let events = ["INSERT", "UPDATE", "DELETE"]

    /// A new trigger, on `table` when one is selected.
    init(on table: RelationalObjectRef?, in database: String, dialect: MySQLDialect) {
        self.database = database
        self.dialect = dialect
        bodyDialect = dialect
        original = nil
        self.table = table
        name = ""
        timing = "BEFORE"
        event = "INSERT"
        body = "BEGIN\n    \nEND"
        bodyModel = MySQLStoredProgramBody(script: "", dialect: dialect, header: { "" }, onChange: { _ in })
        connectBody()
        suggestName()
    }

    /// An existing trigger, as the server has it.
    init(_ definition: MySQLTriggerDefinition, dialect: MySQLDialect, rules: MySQLStoredProgramRules?) {
        let draft = definition.draft
        database = draft.table.database
        self.dialect = dialect
        bodyDialect = dialect.reading(sqlMode: definition.sqlMode)
        original = definition
        table = draft.table
        name = draft.name
        timing = draft.timing.uppercased()
        event = draft.event.uppercased()
        order = draft.order
        others = definition.others
        body = draft.body
        self.rules = rules
        bodyModel = MySQLStoredProgramBody(script: "", dialect: dialect, header: { "" }, onChange: { _ in })
        connectBody()
    }

    private func connectBody() {
        bodyModel = MySQLStoredProgramBody(script: body, dialect: bodyDialect, header: { [weak self] in self?.draft.header ?? "" },
                                           onChange: { [weak self] text in if self?.body != text { self?.body = text } })
    }

    // MARK: Reading

    /// Reads the tables a new trigger can be on, the table's triggers and columns, and what the body's completions offer.
    func load(on connection: RelationalOpenConnection) {
        self.connection = connection
        guard let session = connection.session else { return }
        bodyModel.loadCatalog(of: database, session: session)
        loadTable()
        guard original == nil else { return }
        let reader = MySQLCatalogReader(server: dialect.server)
        Task { [weak self, database] in
            guard let objects = try? await reader.allObjects(in: database, session: session), let self else { return }
            tables = objects.filter { $0.kind == .table && !$0.traits.contains(.system) }.map(\.ref)
            // A view selected as the sheet opened: MySQL's views have no triggers, so a table is still to choose.
            if let table, !tables.contains(table) { self.table = nil }
        }
    }

    /// Reads the table's other triggers (for a new one; an existing one brings its own) and its columns.
    private func loadTable() {
        guard let table, let session = connection?.session else { return }
        let reader = MySQLCatalogReader(server: dialect.server)
        Task { [weak self] in
            let columns = (try? await reader.columns(of: table, session: session)) ?? []
            guard let self, self.table == table else { return }
            bodyModel.rowColumns = columns
            guard original == nil, let triggers = try? await reader.triggers(in: table.database, table: table.name, session: session), self.table == table else { return }
            others = triggers
        }
    }

    /// `orders_before_insert`, while nobody has typed a name of their own.
    private func suggestName() {
        guard original == nil, name.isEmpty || name == suggestedName else { return }
        suggestedName = table.map { "\($0.name)_\(timing.lowercased())_\(event.lowercased())" } ?? ""
        name = suggestedName
    }

    /// The timing or the event changed: the places offered are another moment's.
    private func momentChanged() {
        suggestName()
        if let original, original.draft.timing == timing, original.draft.event == event {
            order = original.draft.order
        } else {
            order = nil
        }
    }

    // MARK: What it makes

    var subtitle: String {
        guard let original else {
            return "A trigger runs by itself as a table’s rows are added, changed or deleted. It’s made for you, and runs with your privileges."
        }
        return "A trigger on \(original.draft.table.name) in \(database), made for \(original.definer.isEmpty ? "its definer" : original.definer)."
    }

    /// What the trigger's rows are called in its body, and what it can do with them.
    var rowHelp: String {
        switch (timing, event) {
        case ("BEFORE", "INSERT"): "NEW is the row about to be added: SET NEW.column = … changes it."
        case ("BEFORE", "UPDATE"): "OLD is the row as it is, NEW as it’s about to be: SET NEW.column = … changes it."
        case ("AFTER", "INSERT"): "NEW is the row that was added."
        case ("AFTER", "UPDATE"): "OLD is the row as it was, NEW as it is now."
        case ("BEFORE", _): "OLD is the row about to be deleted."
        default: "OLD is the row that was deleted."
        }
    }

    /// The places among the table's other triggers for the same moment, in firing order: before the first, or after one.
    /// Empty without any.
    var orders: [(order: MySQLTriggerDraft.Order, title: String)] {
        let beside = others.filter { $0.timing.uppercased() == timing && $0.event.uppercased() == event }.sorted { $0.order < $1.order }
        guard let first = beside.first else { return [] }
        return [(.precedes(first.name), "First, before \(first.name)")] + beside.map { (.follows($0.name), "After \($0.name)") }
    }

    /// The trigger as the form has it: an existing one’s name stays as it is, spaces and all, until it’s edited.
    var draft: MySQLTriggerDraft {
        MySQLTriggerDraft(table: table ?? RelationalObjectRef(database: database, schema: "", name: ""),
                          name: name == original?.draft.name ? name : name.trimmingCharacters(in: .whitespaces),
                          timing: timing, event: event, order: order, body: body)
    }

    /// How the edit of an existing trigger is made; nil for a new one.
    var edit: MySQLStoredProgramEdit? {
        original.map { dialect.editTrigger($0, to: draft) }
    }

    /// Whether an existing trigger differs from what the server has.
    var hasChanges: Bool { original.map { $0.draft != draft } ?? true }

    /// Why it can't be made, or changed, as the form has it. An edit would drop a trigger MySQL won't let the account make
    /// again: it says what that needs instead.
    var problem: String? {
        if let problem = draft.problem(server: bodyDialect.server) { return problem }
        return original != nil && hasChanges ? rules?.creatorRefusal(of: nil) : nil
    }

    /// The SQL it runs, while nothing keeps it from running; an edit that changes nothing says so.
    func sql(problem: String?, edit: MySQLStoredProgramEdit?) -> String {
        guard let edit else {
            return problem == nil ? dialect.structureChange(dialect.createTrigger(draft), together: false, database: database).script : ""
        }
        if edit.statements.isEmpty { return "-- Nothing has changed." }
        return problem == nil ? (edit.setup + edit.statements).map { $0 + ";" }.joined(separator: "\n") : ""
    }
}

/// The trigger sheets.
struct MySQLTriggerView: View {
    @Bindable var form: MySQLTriggerForm
    let flow: RelationalFormFlow
    let dialect: MySQLDialect
    let title: String
    let subtitle: String
    @FocusState private var isNameFocused: Bool

    var body: some View {
        let (problem, edit) = (form.problem, form.edit)
        MySQLStoredProgramFrame(title: title, subtitle: subtitle, flow: flow, bodyModel: form.bodyModel, dialect: dialect, problem: problem, advice: nil,
                                sql: form.sql(problem: problem, edit: edit), createTitle: form.original == nil ? "Create Trigger" : nil, hasChanges: form.hasChanges,
                                dropped: edit?.dropped) {
            FieldRow("Table", width: 84) {
                if form.original != nil {
                    Text(form.table?.name ?? "").font(.code(12))
                } else {
                    Picker("Table", selection: $form.table) {
                        if form.table == nil { Text("Choose a table").tag(RelationalObjectRef?.none) }
                        if let table = form.table, !form.tables.contains(table) { Text(table.name).tag(RelationalObjectRef?.some(table)) }
                        ForEach(form.tables, id: \.self) { table in Text(table.name).tag(RelationalObjectRef?.some(table)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Table")
                }
            }
            FieldRow("Name", width: 84) {
                TextField("Trigger name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).focused($isNameFocused)
                    .accessibilityLabel("Trigger name")
            }
            FieldRow("Runs", width: 84) {
                Picker("Runs", selection: $form.timing) {
                    ForEach(MySQLTriggerForm.timings, id: \.self) { Text($0.capitalized).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .accessibilityLabel("Runs before or after")
            }
            FieldRow("Each row’s", width: 84) {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Each row’s", selection: $form.event) {
                        ForEach(MySQLTriggerForm.events, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    .accessibilityLabel("Each row’s")
                    Text(form.rowHelp).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !form.orders.isEmpty {
                FieldRow("Order", width: 84) {
                    Picker("Order", selection: $form.order) {
                        Text("After the table’s other triggers").tag(MySQLTriggerDraft.Order?.none)
                        ForEach(form.orders, id: \.order) { choice in Text(choice.title).tag(MySQLTriggerDraft.Order?.some(choice.order)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Order")
                }
            }
        }
        .task {
            // The body's editor takes the keyboard as it appears; a new trigger starts with its name.
            guard form.original == nil else { return }
            try? await Task.sleep(for: .milliseconds(120))
            isNameFocused = true
        }
    }
}
