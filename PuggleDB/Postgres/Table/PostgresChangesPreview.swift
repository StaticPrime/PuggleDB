import AppKit
import PuggleDBKit
import SwiftUI

/// Preview SQL: the statements Submit sends for a table tab's changes, between BEGIN and COMMIT, with their values
/// written in, to read or copy before sending them.
@MainActor
enum PostgresChangesPreview {
    private static var open: [NSWindowController] = []

    /// Whether the preview is showing (for the self-test).
    static var isShown: Bool { !open.isEmpty }

    static func show(for model: PostgresTableModel, over window: NSWindow?) {
        let sql: String
        let problem: String?
        do {
            sql = try model.previewSQL()
            problem = sql.isEmpty ? "Nothing is waiting to be submitted." : nil
        } catch {
            sql = ""
            problem = OpenConnection.message(error)
        }
        let closer = SheetCloser()
        let host = NSHostingController(rootView: PostgresChangesPreviewView(model: model, sql: sql, problem: problem, closer: closer))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Preview SQL"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 720, height: 440))
        sheet.minSize = NSSize(width: 480, height: 280)
        let controller = NSWindowController(window: sheet)
        closer.window = sheet
        open.append(controller)
        if let window {
            window.beginSheet(sheet) { _ in
                open.removeAll { $0 === controller }
            }
        } else {
            sheet.center()
            controller.showWindow(nil)
        }
    }
}

private struct PostgresChangesPreviewView: View {
    let model: PostgresTableModel
    let sql: String
    let problem: String?
    let closer: SheetCloser

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.plaintext").foregroundStyle(Theme.accent)
                Text("What Submit sends to \(model.relation.qualifiedName), in one transaction")
                    .font(.db(12.5, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(Theme.bar)
            Divider()
            if let problem {
                EmptyStateView(symbol: "doc.plaintext", title: "No SQL to Show", message: problem)
                    .background(Theme.surface)
            } else {
                PostgresReadOnlySQLView(sql: sql)
            }
            Divider()
            HStack(spacing: 8) {
                Text("Each UPDATE and DELETE must change exactly one row, or nothing is saved.")
                    .font(.db(11))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(2)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(sql, forType: .string)
                }
                .disabled(sql.isEmpty)
                Button("Close") { closer.close() }
                    .keyboardShortcut(.cancelAction)
                Button("Submit") {
                    Task {
                        if await model.submit() { closer.close() }
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(sql.isEmpty || model.isSubmitting)
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(Theme.bar)
        }
        .frame(minWidth: 480, minHeight: 280)
    }
}
