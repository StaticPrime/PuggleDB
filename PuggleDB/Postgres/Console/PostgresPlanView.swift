import AppKit
import PuggleDBKit
import SwiftUI

/// The Plan pane: how PostgreSQL runs the statement at the caret. EXPLAIN's plan as a tree of its steps (the shared
/// `RelationalPlanView`), each with the table it reads, the rows it expected and (with ANALYZE) the rows it found, its
/// loops and buffers, and a bar for the time it took of its own; full table scans are flagged. Planning and execution
/// time sit on top, and the plan as the server sent it is a switch away (View JSON).
struct PostgresPlanView: View {
    let model: PostgresConsoleModel
    @State private var showsJSON = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    model.explain(analyze: false)
                } label: {
                    Label("Explain", systemImage: "list.bullet.indent")
                }
                .controlSize(.small)
                .help("Plan the statement at the cursor without running it (⇧⌘E)")
                Button("Explain Analyze") { model.explain(analyze: true) }
                    .controlSize(.small)
                    .help("Run the statement and show what each step found and took (⌥⇧⌘E). A statement that changes data is rolled back.")
                if model.activity == .explaining {
                    ProgressView().controlSize(.small)
                    Button("Stop") { model.stop() }.controlSize(.small)
                }
                if let statement = model.plan?.statement, !statement.isEmpty {
                    Text(statement)
                        .font(.code(11))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, 4)
                }
                Spacer(minLength: 8)
                Toggle("View JSON", isOn: $showsJSON)
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .disabled(model.plan?.plan == nil)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            Divider()
            if let state = model.plan, let error = state.error {
                EmptyStateView(symbol: "xmark.octagon", title: state.analyze ? "Explain Analyze Failed" : "Explain Failed", message: error)
            } else if let state = model.plan, let plan = state.plan {
                if showsJSON {
                    CodeEditor(text: .constant(PGValues.prettyJSON(plan.json)), isEditable: false, wraps: false)
                } else {
                    RelationalPlanView(plan: plan.relational, analyzed: state.analyze, rolledBack: state.rolledBack, words: .postgreSQL)
                }
            } else {
                EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "Explain a Statement",
                               message: "See how PostgreSQL runs the statement at the cursor: the steps of its plan and the rows each expects. Explain Analyze runs it too, and shows what each step found and took.",
                               buttonTitle: "Explain") { model.explain(analyze: false) }
            }
        }
        .background(Theme.surface)
    }
}
