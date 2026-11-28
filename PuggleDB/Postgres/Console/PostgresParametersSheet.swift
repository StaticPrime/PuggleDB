import AppKit
import PuggleDBKit
import SwiftUI

/// Asks for the values of a statement's parameters before it runs: `$1`, `$2`… and `:name` (values, sent apart from
/// the SQL, each may be NULL), and `:"name"` (a name, written into the statement). The values last given are filled
/// in.
@MainActor
enum PostgresParametersSheet {
    /// The values typed, by "$1", ":name" and ":\"name\"" (nil for NULL); nil when cancelled.
    static func ask(_ request: PostgresParameterRequest, remembered: [String: String?], action: String = "Run",
                    over window: NSWindow?) async -> [String: String?]? {
        await withCheckedContinuation { continuation in
            let state = PostgresParametersState(request: request, remembered: remembered, action: action)
            let closer = SheetCloser()
            var finished = false
            state.finish = { values in
                guard !finished else { return }
                finished = true
                closer.close()
                continuation.resume(returning: values)
            }
            let host = NSHostingController(rootView: PostgresParametersView(state: state))
            let sheet = NSWindow(contentViewController: host)
            sheet.title = "Parameters"
            sheet.styleMask = [.titled]
            closer.window = sheet
            if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        }
    }
}

@MainActor
@Observable
final class PostgresParametersState {
    struct Row: Identifiable {
        let key: String
        /// "$1", ":status", ":\"column\"".
        let label: String
        /// `:"name"`: a name, not a value.
        let isName: Bool
        var text: String
        var isNull: Bool

        var id: String { key }
    }

    var rows: [Row]
    let action: String
    var finish: ([String: String?]?) -> Void = { _ in }

    init(request: PostgresParameterRequest, remembered: [String: String?], action: String) {
        self.action = action
        rows = request.keys.map { key in
            let isName = key.hasPrefix(":\"")
            let value = remembered[key] ?? Optional("")
            return Row(key: key, label: key, isName: isName, text: value ?? "", isNull: !isName && value == nil)
        }
    }

    var hasNames: Bool { rows.contains(where: \.isName) }

    /// A name left empty can't be sent.
    var canRun: Bool { rows.allSatisfy { !$0.isName || !$0.text.trimmingCharacters(in: .whitespaces).isEmpty } }

    func run() {
        guard canRun else { return }
        var values: [String: String?] = [:]
        for row in rows { values[row.key] = row.isNull ? nil : row.text }
        finish(values)
    }
}

private struct PostgresParametersView: View {
    @Bindable var state: PostgresParametersState
    @FocusState private var focused: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Parameters").font(.db(15, .bold))
            Text("The statement uses parameters. Their values are sent apart from the SQL, so nothing in them is read as SQL.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if state.hasNames {
                Text("A name in double quotes, such as :\"column\", stands for a table or column: it’s written into the statement, quoted when it needs to be.")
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
