import AppKit
import PuggleDBKit
import SwiftUI

/// One parameter the Parameters sheet asks for.
struct RelationalParameterField: Hashable, Identifiable {
    /// What its value is remembered and returned by: “$1”, “:name”, “@id”.
    var key: String
    /// What the sheet shows: usually the key.
    var label: String
    /// It stands for a name written into the statement (PostgreSQL’s `:"column"`), not a value: it can’t be NULL, nor
    /// left empty.
    var isName: Bool

    var id: String { key }

    init(key: String, label: String? = nil, isName: Bool = false) {
        self.key = key
        self.label = label ?? key
        self.isName = isName
    }
}

/// Asks for the values of a statement’s parameters before it runs: values sent apart from the SQL (each may be NULL),
/// and names written into it. The values last given are filled in.
@MainActor
enum RelationalParametersSheet {
    /// The values typed, by key (nil for NULL); nil when cancelled. `namesNote` explains the names, when there are
    /// any.
    static func ask(_ fields: [RelationalParameterField], namesNote: String? = nil, remembered: [String: String?], action: String = "Run",
                    over window: NSWindow?) async -> [String: String?]? {
        await withCheckedContinuation { continuation in
            let state = RelationalParametersState(fields: fields, namesNote: namesNote, remembered: remembered, action: action)
            let closer = SheetCloser()
            var finished = false
            state.finish = { values in
                guard !finished else { return }
                finished = true
                closer.close()
                continuation.resume(returning: values)
            }
            let host = NSHostingController(rootView: RelationalParametersView(state: state))
            let sheet = NSWindow(contentViewController: host)
            sheet.title = "Parameters"
            sheet.styleMask = [.titled]
            closer.window = sheet
            if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        }
    }
}

/// The Parameters sheet’s rows and what they hold.
@MainActor
@Observable
final class RelationalParametersState {
    /// One parameter’s row: what it’s called, and what was typed for it.
    struct Row: Identifiable {
        let key: String
        let label: String
        /// A name, not a value.
        let isName: Bool
        var text: String
        var isNull: Bool

        var id: String { key }
    }

    var rows: [Row]
    let action: String
    let namesNote: String?
    var finish: ([String: String?]?) -> Void = { _ in }

    init(fields: [RelationalParameterField], namesNote: String?, remembered: [String: String?], action: String) {
        self.action = action
        self.namesNote = namesNote
        rows = fields.map { field in
            let value = remembered[field.key] ?? Optional("")
            return Row(key: field.key, label: field.label, isName: field.isName, text: value ?? "", isNull: !field.isName && value == nil)
        }
    }

    var hasNames: Bool { rows.contains(where: \.isName) }

    /// A name left empty can’t be sent.
    var canRun: Bool { rows.allSatisfy { !$0.isName || !$0.text.trimmingCharacters(in: .whitespaces).isEmpty } }

    func run() {
        guard canRun else { return }
        var values: [String: String?] = [:]
        for row in rows { values[row.key] = row.isNull ? nil : row.text }
        finish(values)
    }
}

/// The Parameters sheet: a row for each parameter, then Cancel and the action.
private struct RelationalParametersView: View {
    @Bindable var state: RelationalParametersState
    @FocusState private var focused: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Parameters").font(.db(15, .bold))
            Text("The statement uses parameters. Their values are sent apart from the SQL, so nothing in them is read as SQL.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if state.hasNames, let note = state.namesNote {
                Text(note)
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                ForEach($state.rows) { $row in
                    GridRow {
                        Text(row.label)
                            .font(.code(12, .semibold))
                            .foregroundStyle(Color(nsColor: Theme.boolNS))
                            .gridColumnAlignment(.trailing)
                        TextField(row.isName ? "Name" : "Value", text: $row.text)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(12))
                            .disabled(row.isNull)
                            .focused($focused, equals: row.key)
                            .frame(minWidth: 260)
                            .onSubmit { state.run() }
                            .accessibilityLabel(row.label)
                        if row.isName {
                            Text("Name").font(.db(11)).foregroundStyle(Theme.textTertiary)
                        } else {
                            Toggle("NULL", isOn: $row.isNull)
                                .toggleStyle(.checkbox)
                                .font(.db(11.5))
                                .help("Send NULL rather than a value")
                        }
                    }
                }
            }
            .padding(.vertical, 4)
            HStack {
                Spacer()
                Button("Cancel") { state.finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button(state.action) { state.run() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canRun)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { focused = state.rows.first?.key }
    }
}
