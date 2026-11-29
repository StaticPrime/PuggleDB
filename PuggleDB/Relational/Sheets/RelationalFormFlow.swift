import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Where a form sheet is: filling in the form, or reviewing the SQL it makes before running it.
@Observable
final class RelationalFormFlow {
    /// The form shown, for the self-tests.
    static weak var shown: RelationalFormFlow?

    /// The review of the SQL, once Review SQL… is clicked.
    var review: RelationalChangeState?
    /// A create dialog’s own run: its change, running or failed.
    var running: RelationalChangeState?
    @ObservationIgnored var close: () -> Void = {}
    /// The form’s own state (a column form, a new table form…), for the self-tests.
    @ObservationIgnored var form: AnyObject?
    /// Makes the change from what’s in the form (set by the form).
    @ObservationIgnored var makeChange: () -> RelationalChangeState? = { nil }

    /// Review SQL…: the change, shown as SQL on the sheet’s second page.
    func showReview() {
        guard let change = makeChange() else { return }
        change.close = { [weak self] in self?.close() }
        review = change
    }

    /// A create dialog’s Create: runs the change the preview shows; the sheet closes once it’s made.
    @discardableResult
    func runNow() async -> Bool {
        guard let change = makeChange() else { return false }
        change.close = { [weak self] in self?.close() }
        running = change
        return await change.run()
    }

    /// Shows a form over `window`.
    static func present<Content: View>(_ title: String, over window: NSWindow?, flow: RelationalFormFlow, form: AnyObject, resizable: Bool = false,
                                       content: () -> Content) {
        shown = flow
        flow.form = form
        let view = content()
        RelationalSheet.present(title, over: window, resizable: resizable) { closer in
            flow.close = { [weak flow] in
                closer.close()
                if RelationalFormFlow.shown === flow { RelationalFormFlow.shown = nil }
            }
            return view
        }
    }
}

/// A sheet with a form that makes a change. A create dialog (`preview` set) shows its SQL under the form and runs it
/// with its action button; any other form goes on to a Review SQL page (Back, Cancel, Run) before anything runs.
struct RelationalFormSheet<Fields: View>: View {
    let title: String
    var subtitle: String?
    @Bindable var flow: RelationalFormFlow
    /// The kind’s SQL, for coloring the preview.
    let syntax: any RelationalSyntax
    /// Why the form can’t make its change yet, or nil.
    let problem: String?
    /// The create dialog’s SQL and action (“Create Table”), or nil for a form that’s reviewed first.
    var preview: (sql: String, action: String)?
    var width: CGFloat = 560
    @ViewBuilder let fields: () -> Fields

    var body: some View {
        if let review = flow.review {
            VStack(alignment: .leading, spacing: 0) {
                RelationalReviewPane(state: review)
                    .padding(18)
                Divider()
                RelationalReviewButtons(state: review) { flow.review = nil }
                    .padding(14)
            }
            .frame(width: max(width, 600))
        } else {
            form
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.db(15, .bold))
                if let subtitle {
                    Text(subtitle).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                fields()
                if let preview {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("SQL").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                        RelationalSQLText(text: preview.sql, syntax: syntax, showsLineNumbers: false, wraps: true, fontSize: 12, accessibilityLabel: "SQL preview")
                            .frame(height: min(max(RelationalSQLText.height(of: preview.sql, width: width - 36), 52), 220))
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                    }
                }
            }
            .padding(18)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let failure = flow.running?.problem {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                        Text(failure).font(.db(12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack {
                    Spacer()
                    if flow.running?.isRunning == true { ProgressView().controlSize(.small) }
                    Button("Cancel") { flow.close() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(flow.running?.isRunning == true)
                    if let preview {
                        Button(preview.action) { Task { await flow.runNow() } }
                            .keyboardShortcut(.defaultAction)
                            .disabled(problem != nil || flow.running?.isRunning == true)
                    } else {
                        Button("Review SQL…") { flow.showReview() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(problem != nil)
                    }
                }
            }
            .padding(14)
        }
        .frame(width: width)
    }
}
