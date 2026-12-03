import Foundation
import Observation
import PuggleDBKit
import SwiftUI

/// The New Procedure…, New Function… and Edit… sheets' state: the routine's name, its parameters (a procedure's with
/// their direction) in order, what a function returns, its characteristics and its body, as a `MySQLRoutineDraft`. An
/// existing routine comes in as the server has it, and goes out as the edit that changes it (`MySQLStoredProgramEdit`).
@Observable
final class MySQLRoutineForm {
    struct Parameter: Identifiable, Hashable {
        let id = UUID()
        /// "IN", "OUT" or "INOUT"; a function's are always IN.
        var mode: String
        var name: String
        var type: String
    }

    let database: String
    let kind: RelationalRoutine.Kind
    /// The routine as the server has it, when one is edited.
    let original: MySQLRoutineDefinition?
    @ObservationIgnored let dialect: MySQLDialect
    /// The dialect the body reads in: the session's, or an existing routine's own SQL mode.
    @ObservationIgnored let bodyDialect: MySQLDialect
    let types: [String]
    var name: String
    var parameters: [Parameter] {
        didSet { if parameters != oldValue { bodyModel.recolor() } }
    }
    var returns: String
    var isDeterministic: Bool
    /// "CONTAINS SQL", "NO SQL", "READS SQL DATA" or "MODIFIES SQL DATA".
    var dataAccess: String
    /// "DEFINER" or "INVOKER".
    var securityType: String
    var comment: String
    var body: String
    /// What the binary log asks of whoever makes functions, once read.
    var rules: MySQLStoredProgramRules?
    /// The body's editor.
    @ObservationIgnored private(set) var bodyModel: MySQLStoredProgramBody

    static let modes = ["IN", "OUT", "INOUT"]

    /// What a routine says it does with data, in words; MySQL's own are in the menu too.
    static let dataAccesses: [(id: String, title: String)] = [
        ("CONTAINS SQL", "Doesn’t say (CONTAINS SQL)"), ("READS SQL DATA", "Reads data (READS SQL DATA)"),
        ("MODIFIES SQL DATA", "Changes data (MODIFIES SQL DATA)"), ("NO SQL", "Runs no SQL (NO SQL)"),
    ]

    /// A new routine: a procedure that says nothing about data, as MySQL assumes, or a function that reads it, which the
    /// binary log's rules allow.
    init(_ kind: RelationalRoutine.Kind, in database: String, dialect: MySQLDialect) {
        self.database = database
        self.kind = kind
        self.dialect = dialect
        bodyDialect = dialect
        original = nil
        types = dialect.ddlOptions.columnTypes
        name = ""
        parameters = []
        returns = kind == .procedure ? "" : "int"
        isDeterministic = false
        dataAccess = kind == .procedure ? "CONTAINS SQL" : "READS SQL DATA"
        securityType = "DEFINER"
        comment = ""
        body = kind == .procedure ? "BEGIN\n    \nEND" : "BEGIN\n    RETURN NULL;\nEND"
        bodyModel = MySQLStoredProgramBody(script: "", dialect: dialect, header: { "" }, onChange: { _ in })
        connectBody()
    }

    /// An existing routine, as the server has it.
    init(_ definition: MySQLRoutineDefinition, dialect: MySQLDialect, rules: MySQLStoredProgramRules?) {
        let draft = definition.draft
        database = draft.database
        kind = draft.kind
        original = definition
        self.dialect = dialect
        bodyDialect = dialect.reading(sqlMode: definition.sqlMode)
        types = dialect.ddlOptions.columnTypes
        name = draft.name
        parameters = draft.parameters.map { Parameter(mode: $0.mode ?? "IN", name: $0.name ?? "", type: $0.type) }
        returns = draft.returns
        isDeterministic = draft.isDeterministic
        dataAccess = draft.dataAccess.uppercased()
        securityType = draft.securityType.uppercased()
        comment = draft.comment
        body = draft.body
        self.rules = rules
        bodyModel = MySQLStoredProgramBody(script: "", dialect: dialect, header: { "" }, onChange: { _ in })
        connectBody()
    }

    /// The body's editor writes into the form, and reads the header the form has.
    private func connectBody() {
        bodyModel = MySQLStoredProgramBody(script: body, dialect: bodyDialect,
                                           header: { [weak self] in self.map { $0.draft.header(server: $0.bodyDialect.server) } ?? "" },
                                           onChange: { [weak self] text in if self?.body != text { self?.body = text } })
    }

    /// Reads what the body's completions offer and, for a new function, the binary log's rules.
    func load(on connection: RelationalOpenConnection) {
        guard let session = connection.session else { return }
        bodyModel.loadCatalog(of: database, session: session)
        guard kind != .procedure, rules == nil else { return }
        Task { [weak self] in
            let rules = try? await MySQLStoredProgramRules.read(session: session)
            self?.rules = rules
        }
    }

    // MARK: What it makes

    /// "Procedure" or "Function".
    var kindTitle: String { kind == .procedure ? "Procedure" : "Function" }

    var subtitle: String {
        let what = kindTitle.lowercased()
        guard let original else {
            return kind == .procedure ? "A procedure in \(database), run with CALL. It’s made for you (its definer is the account you’re signed in as)."
                : "A function in \(database), which gives back one value in any expression. It’s made for you (its definer is the account you’re signed in as)."
        }
        return "A \(what) in \(database), made for \(original.definer.isEmpty ? "its definer" : original.definer)."
    }

    /// The routine as the form has it: the names an existing one has stay as they are, spaces and all, until they’re edited,
    /// and those that are typed go without the spaces around them.
    var draft: MySQLRoutineDraft {
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces) }
        let had = Set(original?.draft.parameters.compactMap(\.name) ?? [])
        let drafted = parameters.enumerated().map { index, parameter in
            MySQLRoutineParameter(position: index + 1, mode: kind == .procedure ? parameter.mode : "IN",
                                  name: had.contains(parameter.name) ? parameter.name : trimmed(parameter.name), type: trimmed(parameter.type))
        }
        return MySQLRoutineDraft(database: database, name: name == original?.draft.name ? name : trimmed(name), kind: kind, parameters: drafted,
                                 returns: kind == .procedure ? "" : trimmed(returns), isDeterministic: isDeterministic, dataAccess: dataAccess,
                                 securityType: securityType,
                                 comment: comment == original?.draft.comment ? comment : comment.trimmingCharacters(in: .whitespacesAndNewlines), body: body,
                                 written: original?.draft.written)
    }

    /// How the edit of an existing routine is made; nil for a new one.
    var edit: MySQLStoredProgramEdit? {
        original.map { dialect.editRoutine($0, to: draft) }
    }

    /// Whether an existing routine differs from what the server has.
    var hasChanges: Bool { original.map { $0.draft != draft } ?? true }

    /// Why it can't be made, or changed, as the form has it. An edit that would drop a function MySQL won't let the
    /// account make again says what that needs instead.
    var problem: String? {
        if let problem = draft.problem(server: bodyDialect.server) { return problem }
        guard let rules, hasChanges, let edit, edit.dropped != nil else { return nil }
        return rules.creatorRefusal(of: kind) ?? rules.characteristicsRefusal(of: draft)
    }

    /// What a new function would be refused for, while the form can still change it.
    var advice: String? { original == nil ? rules?.characteristicsRefusal(of: draft) : nil }

    /// The SQL it runs, while nothing keeps it from running; an edit that changes nothing says so.
    func sql(problem: String?, edit: MySQLStoredProgramEdit?) -> String {
        guard let edit else {
            return problem == nil ? dialect.structureChange(dialect.createRoutine(draft), together: false, database: database).script : ""
        }
        if edit.statements.isEmpty { return "-- Nothing has changed." }
        return problem == nil ? (edit.setup + edit.statements).map { $0 + ";" }.joined(separator: "\n") : ""
    }

    // MARK: Parameters

    func addParameter() {
        parameters.append(Parameter(mode: "IN", name: "", type: "int"))
    }

    func removeParameter(_ id: Parameter.ID) {
        parameters.removeAll { $0.id == id }
    }

    /// Moves a parameter a place up (-1) or down (1).
    func moveParameter(_ id: Parameter.ID, by offset: Int) {
        guard let place = parameters.firstIndex(where: { $0.id == id }), parameters.indices.contains(place + offset) else { return }
        parameters.swapAt(place, place + offset)
    }
}

/// The procedure and function sheets.
struct MySQLRoutineView: View {
    @Bindable var form: MySQLRoutineForm
    let flow: RelationalFormFlow
    let dialect: MySQLDialect
    let title: String
    let subtitle: String
    @FocusState private var isNameFocused: Bool

    var body: some View {
        let (problem, edit) = (form.problem, form.edit)
        MySQLStoredProgramFrame(title: title, subtitle: subtitle, flow: flow, bodyModel: form.bodyModel, dialect: dialect, problem: problem, advice: form.advice,
                                sql: form.sql(problem: problem, edit: edit), createTitle: form.original == nil ? "Create \(form.kindTitle)" : nil,
                                hasChanges: form.hasChanges, dropped: edit?.dropped) {
            FieldRow("Name", width: 84) {
                TextField("\(form.kindTitle) name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).focused($isNameFocused)
                    .accessibilityLabel("\(form.kindTitle) name")
            }
            parameters
            if form.kind != .procedure {
                FieldRow("Returns", width: 84) {
                    MySQLTypeField(type: $form.returns, types: form.types, label: "The type it returns").frame(width: 220)
                }
            }
            FieldRow("Data", width: 84) {
                Picker("What it does with data", selection: $form.dataAccess) {
                    ForEach(MySQLRoutineForm.dataAccesses, id: \.id) { Text($0.title).tag($0.id) }
                }
                .labelsHidden()
                .fixedSize()
            }
            FieldRow("", width: 84) {
                Toggle("Deterministic: the same values always give the same result", isOn: $form.isDeterministic).toggleStyle(.checkbox)
            }
            FieldRow("Runs with", width: 84) {
                Picker("Runs with", selection: $form.securityType) {
                    Text("Its definer’s privileges").tag("DEFINER")
                    Text("The privileges of whoever calls it").tag("INVOKER")
                }
                .labelsHidden()
                .fixedSize()
            }
            FieldRow("Comment", width: 84) {
                TextField("Comment", text: $form.comment, prompt: Text("What it’s for"), axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...3)
                    .accessibilityLabel("Comment")
            }
        }
        .task {
            // The body's editor takes the keyboard as it appears; a new routine starts with its name.
            guard form.original == nil else { return }
            try? await Task.sleep(for: .milliseconds(120))
            isNameFocused = true
        }
    }

    /// The parameters, a row each: a procedure's direction, the name and the type, moved up or down or taken out.
    private var parameters: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Parameters").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            if form.parameters.isEmpty {
                Text(form.kind == .procedure ? "None: it’s called with CALL and empty parentheses." : "None: it’s called with empty parentheses.")
                    .font(.db(11.5)).foregroundStyle(Theme.textTertiary)
            } else {
                ForEach($form.parameters) { $parameter in
                    let place = form.parameters.firstIndex { $0.id == parameter.id } ?? 0
                    HStack(spacing: 5) {
                        if form.kind == .procedure {
                            Picker("Direction", selection: $parameter.mode) {
                                ForEach(MySQLRoutineForm.modes, id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden()
                            .frame(width: 84)
                            .accessibilityLabel("Direction of \(parameter.name)")
                        }
                        TextField("Name", text: $parameter.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Parameter name")
                        MySQLTypeField(type: $parameter.type, types: form.types, label: "Type of \(parameter.name)")
                            .frame(width: form.kind == .procedure ? 140 : 190)
                        IconButton(symbol: "chevron.up", help: "Move the parameter up", size: 18, iconSize: 10, isDisabled: place == 0) {
                            form.moveParameter(parameter.id, by: -1)
                        }
                        IconButton(symbol: "chevron.down", help: "Move the parameter down", size: 18, iconSize: 10,
                                   isDisabled: place == form.parameters.count - 1) { form.moveParameter(parameter.id, by: 1) }
                        IconButton(symbol: "minus.circle", help: "Remove the parameter", size: 18, iconSize: 11) { form.removeParameter(parameter.id) }
                    }
                }
            }
            Button {
                form.addParameter()
            } label: {
                Label("Add Parameter", systemImage: "plus").font(.db(12))
            }
            .buttonStyle(.borderless)
        }
    }
}
