import AppKit
import PuggleDBKit
import SwiftUI

/// Asks for the values of a run's `?` parameters before it's sent: each value is written as PartiQL writes values (or in
/// DynamoDB JSON), sent apart from the statement, and may be NULL. The values last given are filled in.
@MainActor
enum DynamoDBParametersSheet {
    /// The values typed, by `DynamoDBParameterSlot.key` (nil for NULL); nil when cancelled.
    static func ask(_ slots: [DynamoDBParameterSlot], remembered: [String: String?], over window: NSWindow?) async -> [String: String?]? {
        await withCheckedContinuation { continuation in
            let state = DynamoDBParametersState(slots: slots, remembered: remembered)
            let closer = SheetCloser()
            var finished = false
            state.finish = { values in
                guard !finished else { return }
                finished = true
                closer.close()
                continuation.resume(returning: values)
            }
            let host = NSHostingController(rootView: DynamoDBParametersView(state: state))
            let sheet = NSWindow(contentViewController: host)
            sheet.title = "Parameters"
            sheet.styleMask = [.titled]
            closer.window = sheet
            if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        }
    }
}

/// The Parameters sheet's rows and what they hold.
@MainActor
@Observable
final class DynamoDBParametersState {
    /// One parameter's row: what it's called, and what was typed for it.
    struct Row: Identifiable {
        let key: String
        let label: String
        var text: String
        var isNull: Bool

        var id: String { key }
    }

    var rows: [Row]
    var finish: ([String: String?]?) -> Void = { _ in }

    init(slots: [DynamoDBParameterSlot], remembered: [String: String?]) {
        rows = slots.map { slot in
            let value = remembered[slot.key] ?? Optional("")
            return Row(key: slot.key, label: slot.label, text: value ?? "", isNull: value == nil)
        }
    }

    func run() {
        var values: [String: String?] = [:]
        for row in rows { values[row.key] = row.isNull ? nil : row.text }
        finish(values)
    }
}

/// The Parameters sheet: what the values are written as, a row for each `?`, then Cancel and Run.
private struct DynamoDBParametersView: View {
    @Bindable var state: DynamoDBParametersState
    @FocusState private var focused: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Parameters").font(.db(15, .bold))
            Text("The statement uses ? parameters. Their values are sent apart from the PartiQL, so nothing in them is read as PartiQL.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(DynamoDBPartiQLParameterValue.note)
                .font(.db(11.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                ForEach($state.rows) { $row in
                    GridRow {
                        Text(row.label)
                            .font(.code(12, .semibold))
                            .foregroundStyle(Color(nsColor: Theme.boolNS))
                            .gridColumnAlignment(.trailing)
                        TextField("Value", text: $row.text)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(12))
                            .disabled(row.isNull)
                            .focused($focused, equals: row.key)
                            .frame(minWidth: 280)
                            .onSubmit { state.run() }
                            .accessibilityLabel(row.label)
                        Toggle("NULL", isOn: $row.isNull)
                            .toggleStyle(.checkbox)
                            .font(.db(11.5))
                            .help("Send NULL rather than a value")
                    }
                }
            }
            .padding(.vertical, 4)
            HStack {
                Spacer()
                Button("Cancel") { state.finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Run") { state.run() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { focused = state.rows.first?.key }
    }
}
