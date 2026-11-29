import AppKit
import PuggleDBKit
import SwiftUI

/// What Preview SQL works on: a table tab with changes waiting. Every SQL kind’s table model conforms.
@MainActor
protocol RelationalChangesSubmitting: AnyObject {
    /// The table the changes go to, as SQL names it (“public.orders”, “[dbo].[Orders]”).
    var changesTarget: String { get }
    /// The kind’s SQL, for coloring the statements.
    var changesSyntax: any RelationalSyntax { get }
    var isSubmitting: Bool { get }
    /// The statements Submit sends, with their values written in, inside the transaction’s own; “” for none.
    func previewSQL() throws -> String
    /// Sends the changes; true when everything was saved.
    func submit() async -> Bool
}

/// Preview SQL: the statements Submit sends for a table tab’s changes, in their transaction, with their values written
/// in, to read or copy before sending them.
@MainActor
enum RelationalChangesPreview {
    private static var open: [NSWindowController] = []

    /// Whether the preview is showing (for the self-tests).
    static var isShown: Bool { !open.isEmpty }

    static func show(for model: any RelationalChangesSubmitting, over window: NSWindow?) {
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
        let host = NSHostingController(rootView: RelationalChangesPreviewView(model: model, sql: sql, problem: problem, closer: closer))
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

/// The preview’s sheet: the SQL, then Copy, Close and Submit.
private struct RelationalChangesPreviewView: View {
    let model: any RelationalChangesSubmitting
    let sql: String
    let problem: String?
    let closer: SheetCloser

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.plaintext").foregroundStyle(Theme.accent)
                Text("What Submit sends to \(model.changesTarget), in one transaction")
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
                RelationalReadOnlySQLView(sql: sql, syntax: model.changesSyntax)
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
