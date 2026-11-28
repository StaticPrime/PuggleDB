import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Where a form sheet is: filling in the form, or reviewing the SQL it makes before running it.
@Observable
final class PostgresFormFlow {
    /// The form shown, for the self-test.
    static weak var shown: PostgresFormFlow?

    /// The review of the SQL, once Review SQL… is clicked.
    var review: PostgresChangeState?
    /// A create dialog's own run: its change, running or failed.
    var running: PostgresChangeState?
    @ObservationIgnored var close: () -> Void = {}
    /// The form's own state (`PostgresColumnForm`, `PostgresNewTableForm`…), for the self-test.
    @ObservationIgnored var form: AnyObject?
    /// Makes the change from what's in the form (set by the form).
    @ObservationIgnored var makeChange: () -> PostgresChangeState? = { nil }

    /// Review SQL…: the change, shown as SQL on the sheet's second page.
    func showReview() {
        guard let change = makeChange() else { return }
        change.close = { [weak self] in self?.close() }
        review = change
    }

    /// A create dialog's Create: runs the change the preview shows; the sheet closes once it's made.
    @discardableResult
    func runNow() async -> Bool {
        guard let change = makeChange() else { return false }
        change.close = { [weak self] in self?.close() }
        running = change
        return await change.run()
    }

    /// Shows a form over `window`.
    static func present<Content: View>(_ title: String, over window: NSWindow?, flow: PostgresFormFlow, form: AnyObject, resizable: Bool = false,
                                       content: () -> Content) {
        shown = flow
        flow.form = form
        let view = content()
        PostgresSheet.present(title, over: window, resizable: resizable) { closer in
            flow.close = { [weak flow] in
                closer.close()
                if PostgresFormFlow.shown === flow { PostgresFormFlow.shown = nil }
            }
            return view
        }
    }
}

/// A sheet with a form that makes a change. A create dialog (`preview` set) shows its SQL under the form and runs it
/// with its action button; any other form goes on to a Review SQL page (Back, Cancel, Run) before anything runs.
struct PostgresFormSheet<Fields: View>: View {
    let title: String
    var subtitle: String?
    @Bindable var flow: PostgresFormFlow
    /// Why the form can't make its change yet, or nil.
    let problem: String?
    /// The create dialog's SQL and action ("Create Table"), or nil for a form that's reviewed first.
    var preview: (sql: String, action: String)?
    var width: CGFloat = 560
    @ViewBuilder let fields: () -> Fields

    var body: some View {
        if let review = flow.review {
            VStack(alignment: .leading, spacing: 0) {
                PostgresReviewPane(state: review)
                    .padding(18)
                Divider()
                PostgresReviewButtons(state: review) { flow.review = nil }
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
                        PostgresSQLText(text: preview.sql, showsLineNumbers: false, wraps: true, fontSize: 12, accessibilityLabel: "SQL preview")
                            .frame(height: min(max(PostgresSQLText.height(of: preview.sql, width: width - 36), 52), 220))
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

/// The types offered for a column: the common ones, then the database's own (enums, domains…), any of which can be
/// typed over.
enum PostgresColumnTypes {
    static let common = ["bigint", "integer", "smallint", "numeric", "numeric(10,2)", "real", "double precision", "boolean", "text",
                         "varchar(255)", "char(1)", "uuid", "date", "time", "timestamp", "timestamptz", "interval", "jsonb", "json",
                         "bytea", "inet", "text[]", "integer[]"]

    /// The common types and the user types of the relation's database that are in `schema` or on the search path.
    static func load(in schema: String, database: String, connection: PostgresOpenConnection) async -> [String] {
        guard let session = connection.session else { return common }
        let own = (try? await PostgresCatalog.types(in: schema, database: database, session: session)) ?? []
        let names = own.filter { $0.kind != .base }.map { $0.schema == "public" ? $0.name : PostgresSQL.quoteIdentifier($0.schema) + "." + $0.name }
        return common + names.filter { !common.contains($0) }
    }

    /// The server's roles that can own things (not PostgreSQL's own pg_ roles), the session's user first.
    static func owners(connection: PostgresOpenConnection, database: String) async -> [String] {
        guard let session = connection.session else { return [] }
        let result = try? await session.query("SELECT rolname FROM pg_catalog.pg_roles WHERE rolname !~ '^pg_' ORDER BY rolname", in: database)
        let roles = result?.rows.compactMap { $0.first ?? nil } ?? []
        return [session.user] + roles.filter { $0 != session.user }
    }
}
