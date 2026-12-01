import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The console's sheets: values for script variables, Specify Values for a template's parameters, the snippet and
/// template pickers, Session Options and Execute Procedure. Each shows over the window and returns what was chosen,
/// nil when cancelled.
@MainActor
enum RelationalConsoleSheets {
    /// Shows a SwiftUI sheet over a window (on its own when there's none) and waits for its answer.
    static func present<Answer: Sendable, Content: View>(_ title: String, over window: NSWindow?, resizable: Bool = false,
                                               content: (@escaping (Answer?) -> Void) -> Content) async -> Answer? {
        await withCheckedContinuation { continuation in
            let closer = SheetCloser()
            var finished = false
            let finish: (Answer?) -> Void = { answer in
                guard !finished else { return }
                finished = true
                closer.close()
                continuation.resume(returning: answer)
            }
            let host = NSHostingController(rootView: content(finish))
            let sheet = NSWindow(contentViewController: host)
            sheet.title = title
            sheet.styleMask = resizable ? [.titled, .resizable] : [.titled]
            closer.window = sheet
            if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        }
    }

    // MARK: Script variables

    /// Values for the script variables a script uses without setting them, by "$(name)"; nil when cancelled.
    static func askForScriptVariables(_ fields: [RelationalParameterField], remembered: [String: String?], over window: NSWindow?) async -> [String: String?]? {
        await present("Script Variables", over: window) { finish in
            RelationalScriptVariablesView(state: RelationalScriptVariablesState(fields: fields, remembered: remembered), finish: finish)
        }
    }

    // MARK: Templates

    /// Specify Values: a value for each template parameter, by name; nil when cancelled.
    static func specifyValues(_ parameters: [RelationalTemplateParameter], over window: NSWindow?) async -> [String: String]? {
        await present("Specify Values", over: window) { finish in
            RelationalSpecifyValuesView(state: RelationalSpecifyValuesState(parameters: parameters), finish: finish)
        }
    }

    /// The template chosen to start a console from; nil when cancelled.
    static func chooseTemplate(_ templates: [RelationalConsoleTemplate], syntax: any RelationalSyntax, over window: NSWindow?) async
        -> RelationalConsoleTemplate? {
        await present("Templates", over: window, resizable: true) { finish in
            RelationalPickerView(title: "New Console from Template", items: templates.map(RelationalPickerItem.init(template:)), action: "Open",
                                 syntax: syntax) { item in finish(item.flatMap { picked in templates.first { $0.id == picked.id } }) }
        }
    }

    // MARK: Snippets

    /// The snippet chosen to insert; nil when cancelled.
    static func chooseSnippet(_ snippets: [RelationalConsoleSnippet], over window: NSWindow?) async -> RelationalConsoleSnippet? {
        await present("Insert Snippet", over: window, resizable: true) { finish in
            RelationalPickerView(title: "Insert Snippet", items: snippets.map(RelationalPickerItem.init(snippet:)), action: "Insert", syntax: nil) { item in
                finish(item.flatMap { picked in snippets.first { $0.id == picked.id } })
            }
        }
    }

    // MARK: Session options

    /// Session Options: the options chosen to apply; nil when cancelled.
    static func sessionOptions(_ options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value], support: any RelationalConsoleSupport,
                               over window: NSWindow?) async -> [RelationalSessionOption]? {
        await present("Session Options", over: window, resizable: true) { finish in
            RelationalSessionOptionsView(state: RelationalSessionOptionsState(options: options, inEffect: inEffect, support: support), finish: finish)
        }
    }

    // MARK: Execute Procedure

    /// Execute Procedure: what each parameter gets, by name; nil when cancelled.
    static func executeProcedure(_ routine: RelationalRoutine, parameters: [RelationalProcedureParameter], support: any RelationalConsoleSupport,
                                 over window: NSWindow?) async -> [String: RelationalProcedureArgument]? {
        await present("Execute Procedure", over: window, resizable: true) { finish in
            RelationalExecuteProcedureView(state: RelationalExecuteProcedureState(routine: routine, parameters: parameters, support: support), finish: finish)
        }
    }
}

// MARK: - Script variables

/// The Script Variables sheet's rows.
@MainActor
@Observable
final class RelationalScriptVariablesState {
    struct Row: Identifiable {
        let key: String
        var text: String
        var id: String { key }
    }

    var rows: [Row]

    init(fields: [RelationalParameterField], remembered: [String: String?]) {
        rows = fields.map { Row(key: $0.key, text: (remembered[$0.key] ?? nil) ?? "") }
    }

    var values: [String: String?] { Dictionary(uniqueKeysWithValues: rows.map { ($0.key, Optional($0.text)) }) }
}

/// The Script Variables sheet: a value for each variable the script uses without setting it with `:setvar`.
private struct RelationalScriptVariablesView: View {
    @Bindable var state: RelationalScriptVariablesState
    let finish: ([String: String?]?) -> Void
    @FocusState private var focused: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Script Variables").font(.db(15, .bold))
            Text("The script uses script variables it doesn’t set. Each value is put in the script as written, wherever the variable appears; "
                + "the console keeps them for its next runs.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                ForEach($state.rows) { $row in
                    GridRow {
                        Text(row.key).font(.code(12, .semibold)).foregroundStyle(Color(nsColor: Theme.keyNS)).gridColumnAlignment(.trailing)
                        TextField("Value", text: $row.text)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(12))
                            .frame(minWidth: 260)
                            .focused($focused, equals: row.key)
                            .onSubmit { finish(state.values) }
                            .accessibilityLabel(row.key)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button("Run") { finish(state.values) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { focused = state.rows.first?.key }
    }
}

// MARK: - Specify Values

/// Specify Values' rows: each parameter, its type, and the value typed (its default to begin with).
@MainActor
@Observable
final class RelationalSpecifyValuesState {
    struct Row: Identifiable {
        let parameter: RelationalTemplateParameter
        var value: String
        var id: String { parameter.name }
    }

    var rows: [Row]

    init(parameters: [RelationalTemplateParameter]) {
        rows = parameters.map { Row(parameter: $0, value: $0.defaultValue) }
    }

    var values: [String: String] { Dictionary(uniqueKeysWithValues: rows.map { ($0.parameter.name, $0.value) }) }
}

/// The Specify Values sheet: Parameter, Type and Value for each of the template's parameters; each is replaced
/// everywhere it's written, its value as typed.
private struct RelationalSpecifyValuesView: View {
    @Bindable var state: RelationalSpecifyValuesState
    let finish: ([String: String]?) -> Void
    @FocusState private var focused: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Specify Values").font(.db(15, .bold))
            Text("Each template parameter is replaced by its value, everywhere the script writes it. Values go in as typed: put quotes around text the "
                + "SQL needs quoted.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Parameter").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                        Text("Type").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                        Text("Value").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                    }
                    ForEach($state.rows) { $row in
                        GridRow {
                            Text(row.parameter.name).font(.code(12, .semibold))
                                .help(row.parameter.count == 1 ? "Written once" : "Written \(row.parameter.count) times")
                            Text(row.parameter.type.isEmpty ? "—" : row.parameter.type).font(.code(12)).foregroundStyle(Theme.textSecondary)
                            TextField("Value", text: $row.value)
                                .textFieldStyle(.roundedBorder)
                                .font(.code(12))
                                .frame(minWidth: 240)
                                .focused($focused, equals: row.id)
                                .accessibilityLabel(row.parameter.name)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 360)
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button("Replace") { finish(state.values) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 600)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { focused = state.rows.first?.id }
    }
}

// MARK: - Pickers

/// One item a picker lists: a snippet or a template.
struct RelationalPickerItem: Identifiable, Hashable {
    let id: String
    let title: String
    let folder: String
    let summary: String
    /// What the preview shows: a template's text, a snippet's shortcut.
    let preview: String
    let detail: String?

    init(template: RelationalConsoleTemplate) {
        id = template.id
        title = template.title
        folder = template.folder
        summary = template.summary
        preview = template.text
        detail = nil
    }

    init(snippet: RelationalConsoleSnippet) {
        id = snippet.id
        title = snippet.title
        folder = snippet.folder
        summary = snippet.summary
        preview = ""
        detail = snippet.surroundsSelection ? "Wraps the selection" : nil
    }
}

/// A searchable list of snippets or templates by folder, the chosen one described (a template's text previewed);
/// Return or the action button takes it.
private struct RelationalPickerView: View {
    let title: String
    let items: [RelationalPickerItem]
    let action: String
    let syntax: (any RelationalSyntax)?
    let finish: (RelationalPickerItem?) -> Void
    @State private var search = ""
    @State private var selection: String?

    private var shown: [RelationalPickerItem] {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return items }
        return items.filter { $0.title.localizedCaseInsensitiveContains(text) || $0.folder.localizedCaseInsensitiveContains(text)
            || $0.summary.localizedCaseInsensitiveContains(text) }
    }

    private var folders: [String] { shown.reduce(into: [String]()) { if !$0.contains($1.folder) { $0.append($1.folder) } } }

    private var chosen: RelationalPickerItem? { shown.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.db(15, .bold))
            RelationalSearchField(text: $search, placeholder: "Search", width: 260)
            HStack(alignment: .top, spacing: 12) {
                List(selection: $selection) {
                    ForEach(folders, id: \.self) { folder in
                        Section(folder) {
                            ForEach(shown.filter { $0.folder == folder }) { item in
                                Text(item.title).font(.db(12.5)).tag(item.id)
                            }
                        }
                    }
                }
                .frame(width: 250)
                .accessibilityLabel(title)
                VStack(alignment: .leading, spacing: 8) {
                    if let chosen {
                        Text(chosen.title).font(.db(13, .semibold))
                        Text(chosen.summary).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                        if let detail = chosen.detail { Text(detail).font(.db(11.5)).foregroundStyle(Theme.textTertiary) }
                        if !chosen.preview.isEmpty, let syntax {
                            // Wrapped, so a template's long lines read whole in the narrow preview.
                            RelationalSQLPreview(text: chosen.preview, syntax: syntax, fontSize: 11.5)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.canvas))
                                .accessibilityLabel("Preview")
                        }
                    } else {
                        Text("Choose one to see what it does.").font(.db(12)).foregroundStyle(Theme.textTertiary)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 320)
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(action) { finish(chosen) }.keyboardShortcut(.defaultAction).disabled(chosen == nil)
            }
        }
        .padding(20)
        .frame(minWidth: 680, minHeight: 440)
        .onAppear { selection = items.first?.id }
    }
}

// MARK: - Session options

/// The Session Options sheet's options as they're being changed, and what's in effect.
@MainActor
@Observable
final class RelationalSessionOptionsState {
    var options: [RelationalSessionOption]
    let inEffect: [String: RelationalSessionOption.Value]
    let support: any RelationalConsoleSupport

    init(options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value], support: any RelationalConsoleSupport) {
        self.options = options
        self.inEffect = inEffect
        self.support = support
    }

    var groups: [String] { options.reduce(into: [String]()) { if !$0.contains($1.group) { $0.append($1.group) } } }

    /// The statements applying sends.
    var statements: String { support.setStatements(for: options).joined(separator: "\n") }

    func resetToDefaults() {
        for index in options.indices { options[index].value = options[index].defaultValue }
    }

    var applicationDefaults: (options: [RelationalSessionOption], note: String)? { support.applicationDefaults(options) }
}

/// Session Options: each SET option with its value, what's in effect on the console's session beside it, and the
/// statements Apply sends.
private struct RelationalSessionOptionsView: View {
    @Bindable var state: RelationalSessionOptionsState
    let finish: ([RelationalSessionOption]?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Session Options").font(.db(15, .bold))
            Text("The options the console’s session runs with. Apply sends them at once; they stay with the console until it closes.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    ForEach(state.groups, id: \.self) { group in
                        GridRow {
                            Text(group).font(.db(12, .semibold)).padding(.top, 6)
                            Text("")
                            Text(group == state.groups.first ? "In effect" : "").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary).padding(.top, 6)
                        }
                        ForEach($state.options.filter { $0.wrappedValue.group == group }) { $option in
                            GridRow {
                                Text(option.title).font(.code(12)).help(option.help)
                                control(for: $option)
                                Text(inEffect(option)).font(.code(11.5)).foregroundStyle(differs(option) ? Theme.warning : Theme.textTertiary)
                                    .help(differs(option) ? "The session has another value now: Apply sends this one." : "What the session has now")
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(minHeight: 260)
            if let defaults = state.applicationDefaults {
                Text(defaults.note).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            RelationalSQLPreview(text: state.statements, syntax: (state.support as? any RelationalSyntax) ?? RelationalConsolePlainSyntax.shared, fontSize: 11)
                .frame(height: 84)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.canvas))
                .accessibilityLabel("The statements Apply sends")
            HStack {
                if let defaults = state.applicationDefaults {
                    Button("Match Application Defaults") { state.options = defaults.options }
                        .help("Sets the options as applications usually connect, so a query runs here as it does there")
                }
                Button("Reset to Defaults") { state.resetToDefaults() }
                Button("Copy SQL") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(state.statements, forType: .string)
                }
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button("Apply") { finish(state.options) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 560)
    }

    @ViewBuilder private func control(for option: Binding<RelationalSessionOption>) -> some View {
        switch option.wrappedValue.value {
        case .flag(let on):
            Toggle("", isOn: Binding(get: { on }, set: { option.wrappedValue.value = .flag($0) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .accessibilityLabel(option.wrappedValue.title)
        case .number(let number):
            TextField("", value: Binding(get: { number }, set: { value in
                let range = option.wrappedValue.numberRange ?? Int.min...Int.max
                option.wrappedValue.value = .number(min(max(value, range.lowerBound), range.upperBound))
            }), format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .frame(width: 120)
                .accessibilityLabel(option.wrappedValue.title)
        case .choice(let choice):
            Picker("", selection: Binding(get: { choice }, set: { option.wrappedValue.value = .choice($0) })) {
                ForEach(option.wrappedValue.choices, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel(option.wrappedValue.title)
        }
    }

    private func inEffect(_ option: RelationalSessionOption) -> String {
        if option.aroundRuns { return "Around runs" }
        return state.inEffect[option.id]?.text ?? "—"
    }

    private func differs(_ option: RelationalSessionOption) -> Bool {
        guard !option.aroundRuns, let current = state.inEffect[option.id] else { return false }
        return current != option.value
    }
}

// MARK: - Execute Procedure

/// The Execute Procedure sheet's parameters and what each gets.
@MainActor
@Observable
final class RelationalExecuteProcedureState {
    struct Row: Identifiable {
        let parameter: RelationalProcedureParameter
        var text = ""
        var isNull = false
        var usesDefault: Bool
        var id: String { parameter.name }

        var argument: RelationalProcedureArgument {
            if usesDefault { return .default }
            return isNull ? .null : .value(text)
        }

        /// Its field is empty, and an empty value isn't one of its type (the server would make 0 of it, or refuse it).
        var needsValue: Bool {
            !usesDefault && !isNull && !parameter.isOutput && !parameter.isReadOnly && !parameter.acceptsEmptyValue && text.isEmpty
        }
    }

    let routine: RelationalRoutine
    let support: any RelationalConsoleSupport
    var rows: [Row]

    init(routine: RelationalRoutine, parameters: [RelationalProcedureParameter], support: any RelationalConsoleSupport) {
        self.routine = routine
        self.support = support
        rows = parameters.map { Row(parameter: $0, usesDefault: $0.hasDefault) }
    }

    var arguments: [String: RelationalProcedureArgument] { Dictionary(uniqueKeysWithValues: rows.map { ($0.parameter.name, $0.argument) }) }

    /// The parameters Run waits for: empty, and an empty value isn't one of their types.
    var waitingFor: [String] { rows.filter(\.needsValue).map(\.parameter.name) }

    /// Why Run waits, or nil when it doesn't.
    var waitingNote: String? {
        let names = waitingFor
        guard !names.isEmpty else { return nil }
        let list = ListFormatter.localizedString(byJoining: names)
        return names.count == 1 ? "\(list) needs a value or NULL: an empty one isn’t a value of its type."
            : "\(list) need values or NULL: empty ones aren’t values of their types."
    }

    /// The batch Run runs.
    var script: String { support.executeScript(for: routine, parameters: rows.map(\.parameter), arguments: arguments) }
}

/// Execute Procedure: a value, NULL or the procedure's default for each parameter, the batch that runs it, and Run,
/// which runs it in a new console.
private struct RelationalExecuteProcedureView: View {
    @Bindable var state: RelationalExecuteProcedureState
    let finish: ([String: RelationalProcedureArgument]?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Execute \(state.routine.schema).\(state.routine.name)").font(.db(15, .bold))
            Text(state.rows.isEmpty ? "The procedure takes no parameters." : "Values are written as each parameter’s type needs. Output parameters "
                + "and the return value show after the call.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if !state.rows.isEmpty {
                ScrollView {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                        ForEach($state.rows) { $row in
                            GridRow {
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(row.parameter.name).font(.code(12, .semibold))
                                    Text(row.parameter.typeName + (row.parameter.isOutput ? " OUTPUT" : "")).font(.code(10.5)).foregroundStyle(Theme.textTertiary)
                                }
                                .gridColumnAlignment(.trailing)
                                TextField(row.parameter.isReadOnly ? "Rows are added in the script" : (row.usesDefault ? "The procedure’s default" : "Value"),
                                          text: $row.text)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.code(12))
                                    .frame(minWidth: 220)
                                    .disabled(row.isNull || row.usesDefault || row.parameter.isReadOnly)
                                    .accessibilityLabel(row.parameter.name)
                                Toggle("NULL", isOn: $row.isNull)
                                    .toggleStyle(.checkbox)
                                    .disabled(row.usesDefault || row.parameter.isReadOnly)
                                if row.parameter.hasDefault {
                                    Toggle("Default", isOn: $row.usesDefault)
                                        .toggleStyle(.checkbox)
                                        .help(row.parameter.defaultValue.map { "The procedure’s default: \($0)" } ?? "Leave it out, so the procedure’s default applies")
                                } else {
                                    Text("")
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 240)
            }
            if let note = state.waitingNote {
                Label(note, systemImage: "exclamationmark.circle")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("The batch it runs").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
            RelationalSQLPreview(text: state.script, syntax: (state.support as? any RelationalSyntax) ?? RelationalConsolePlainSyntax.shared, fontSize: 11.5)
                .frame(minHeight: 120)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.canvas))
                .accessibilityLabel("The batch it runs")
            HStack {
                Button("Copy SQL") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(state.script, forType: .string)
                }
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button("Run") { finish(state.arguments) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.waitingFor.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 420)
    }
}
