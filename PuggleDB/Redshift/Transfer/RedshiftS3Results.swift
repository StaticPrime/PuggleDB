import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Runs a COPY or an UNLOAD for its review sheet (`RelationalChangeState`) on one of the session's pooled connections to
/// the database the statement names, lent to it alone for the run (`withConnection`): it comes clean, with no
/// transaction open and nothing changed in its session, so the statement runs outside any transaction, and the questions
/// about what it did (`RedshiftS3Runs`) go to the same session, the only one Redshift answers them for: the rows a COPY
/// loaded and the rows it couldn't load, or the rows an UNLOAD wrote. Stop cancels the statement in Redshift.
///
/// What it did opens in a tab (`RedshiftS3ResultsModel`): after a run that worked, and after a COPY that failed on its
/// rows, so the rows Redshift refused can be read while the sheet says why it failed.
final class RedshiftS3Runner: RelationalChangeRunning {
    /// What the statement does.
    enum Work: Sendable {
        /// A COPY into `table`; `noLoad` only checks the files, and `allowsErrors` (MAXERROR above 0) lets rows fail
        /// while the rest load.
        case copy(table: RelationalObjectRef, noLoad: Bool, allowsErrors: Bool)
        /// An UNLOAD to `destination`.
        case unload(destination: String)
    }

    let connection: RelationalOpenConnection
    let work: Work
    private let syntax: any RelationalSyntax
    /// What the last run did, once it ran.
    private(set) var outcome: RedshiftS3Outcome?
    /// The tab the last run's results opened in.
    private(set) var results: RedshiftS3ResultsModel?

    /// Nil when the connection isn't signed in to Redshift.
    init?(_ connection: RelationalOpenConnection, work: Work) {
        guard connection.redshiftSession != nil, let dialect = connection.dialect else { return nil }
        self.connection = connection
        self.work = work
        syntax = dialect
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.redshiftSession != nil }
    var changeSyntax: any RelationalSyntax { syntax }
    var stopsChanges: Bool { true }

    func runChange(_ change: RelationalChange) async throws {
        guard let session = connection.redshiftSession else { throw DatabaseError.connection(message: "“\(name)” isn’t connected.") }
        guard let sql = change.statements.first else { return }
        let work = work
        let deployment = connection.redshiftProfile?.deployment ?? .provisioned
        let outcome: RedshiftS3Outcome
        do {
            outcome = try await session.withConnection(to: change.database) { @Sendable redshift in
                try await withTaskCancellationHandler {
                    switch work {
                    case .copy(_, _, let allowsErrors):
                        try await RedshiftS3Runs.copy(sql, allowsErrors: allowsErrors, deployment: deployment, on: redshift)
                    case .unload:
                        try await RedshiftS3Runs.unload(sql, on: redshift)
                    }
                } onCancel: {
                    Task { await redshift.cancel() }
                }
            }
        } catch {
            if !(error is CancellationError) { _ = connection.noteFailure(error) }
            throw error
        }
        self.outcome = outcome
        if outcome.succeeded || !outcome.loadErrors.isEmpty {
            results = RedshiftS3ResultsModel.open(outcome, work: work, sql: sql, database: change.database, on: connection)
        }
        if case .copy(let table, let noLoad, _) = work, !noLoad, (outcome.rows ?? 0) > 0 {
            RelationalStructureRefresh.objectChanged(table, on: connection)
        }
        guard let failure = outcome.failure else { return }
        let listed = outcome.loadErrors.isEmpty ? "" : " The rows it couldn’t load are listed in the tab “\(results?.tabTitle ?? "")”."
        throw RelationalChange.Failure(message: failure + listed, statement: nil, count: 1, applied: [])
    }
}

/// What a COPY or an UNLOAD did, in a tab of its own: a sentence that sums it up, the statement, and for a COPY the rows
/// Redshift couldn't load (each with its file, line, column, Redshift's error code and reason, and the value as it was).
@Observable
final class RedshiftS3ResultsModel: RelationalTabModel {
    let connection: RelationalOpenConnection
    let outcome: RedshiftS3Outcome
    let work: RedshiftS3Runner.Work
    let sql: String
    let database: String
    let ranAt = Date()
    @ObservationIgnored weak var hostWindow: NSWindow?

    init(connection: RelationalOpenConnection, outcome: RedshiftS3Outcome, work: RedshiftS3Runner.Work, sql: String, database: String) {
        self.connection = connection
        self.outcome = outcome
        self.work = work
        self.sql = sql
        self.database = database
    }

    /// Opens what a COPY or an UNLOAD that just ran did in a new tab.
    @discardableResult
    static func open(_ outcome: RedshiftS3Outcome, work: RedshiftS3Runner.Work, sql: String, database: String,
                     on connection: RelationalOpenConnection) -> RedshiftS3ResultsModel? {
        guard let workspace = connection.workspace else { return nil }
        let model = RedshiftS3ResultsModel(connection: connection, outcome: outcome, work: work, sql: sql, database: database)
        workspace.add(model)
        return model
    }

    var tabArea: RelationalTabArea { .tool }

    /// "COPY into orders", "Check of files for orders", "UNLOAD to s3://pugshop-exports/orders_".
    var tabTitle: String {
        switch work {
        case .copy(let table, let noLoad, _): (noLoad ? "Check of files for " : "COPY into ") + table.name
        case .unload(let destination): "UNLOAD to " + destination
        }
    }

    var tabSymbol: String {
        if case .unload = work { return "tray.and.arrow.up" }
        return "tray.and.arrow.down"
    }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftS3ResultsView(model: self)) }

    func close() {}

    var isCopy: Bool {
        if case .copy = work { return true }
        return false
    }

    /// The sentence over the results: what Redshift loaded or wrote, or that it didn't.
    var summary: String {
        switch work {
        case .copy(let table, let noLoad, _): RedshiftS3Runs.copySummary(outcome, table: table, noLoad: noLoad)
        case .unload(let destination): RedshiftS3Runs.unloadSummary(outcome, destination: destination)
        }
    }

    /// Whether anything went wrong: the statement failed, or rows were left out.
    var hasFailures: Bool { !outcome.succeeded || !outcome.loadErrors.isEmpty }

    /// The rows COPY couldn't load, numbered for the table.
    var loadErrors: [NumberedLoadError] {
        outcome.loadErrors.enumerated().map { NumberedLoadError(id: $0.offset, error: $0.element) }
    }

    struct NumberedLoadError: Identifiable {
        let id: Int
        let error: RedshiftLoadError
    }

    /// Copies the rows COPY couldn't load as tab-separated text, a line a row.
    func copyLoadErrors() {
        let header = ["File", "Line", "Column", "Type", "Position", "Code", "Reason", "Value", "Line Text"].joined(separator: "\t")
        let lines = outcome.loadErrors.map { error in
            [error.file, Self.number(error.line), error.column, error.type, Self.number(error.position), Self.number(error.code), error.message,
             error.rawValue ?? "", error.rawLine ?? ""].joined(separator: "\t")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(([header] + lines).joined(separator: "\n"), forType: .string)
    }

    static func number(_ value: Int?) -> String {
        value.map { $0.formatted() } ?? ""
    }
}

struct RedshiftS3ResultsView: View {
    let model: RedshiftS3ResultsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.database,
                                 item: (symbol: model.tabSymbol, name: model.tabTitle), tool: model.isCopy ? "COPY Results" : "UNLOAD Results") {
                if !model.outcome.loadErrors.isEmpty {
                    BarButton(symbol: "doc.on.doc", help: "Copy the rows Amazon Redshift couldn’t load as tab-separated text") { model.copyLoadErrors() }
                }
            }
            Divider()
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: model.hasFailures ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(model.hasFailures ? Theme.warning : Theme.success)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.summary + " Ran " + model.ranAt.formatted(date: .omitted, time: .shortened) + ".")
                        .font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if let failure = model.outcome.failure {
                        Text(failure).font(.db(11.5)).foregroundStyle(Theme.textSecondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background((model.hasFailures ? Theme.warning : Theme.success).opacity(0.08))
            Divider()
            RelationalSQLText(text: model.sql, syntax: model.connection.dialect ?? RedshiftDialect(), showsLineNumbers: false, wraps: true, fontSize: 12,
                              accessibilityLabel: model.isCopy ? "The COPY" : "The UNLOAD")
                .frame(height: min(max(RelationalSQLText.height(of: model.sql, width: 700), 40), 160))
                .background(Theme.bar)
            Divider()
            content
        }
        .background(Theme.surface)
    }

    @ViewBuilder
    private var content: some View {
        if model.outcome.loadErrors.isEmpty {
            EmptyStateView(symbol: model.tabSymbol, title: model.hasFailures ? "Nothing Done" : model.isCopy ? "Loaded" : "Unloaded",
                           message: model.summary)
                .background(Theme.canvas)
        } else {
            Table(model.loadErrors) {
                TableColumn("File") { row in Text(row.error.file).font(.code(12)).lineLimit(1).truncationMode(.middle).help(row.error.file) }
                    .width(min: 120, ideal: 240)
                TableColumn("Line") { row in Text(RedshiftS3ResultsModel.number(row.error.line)).font(.db(12)).monospacedDigit() }
                    .width(min: 36, ideal: 50)
                TableColumn("Column") { row in Text(row.error.column).font(.code(11.5)).lineLimit(1).help(row.error.column) }
                    .width(min: 60, ideal: 110)
                TableColumn("Type") { row in Text(row.error.type).font(.code(11.5)).lineLimit(1) }
                    .width(min: 50, ideal: 90)
                TableColumn("Code") { row in Text(RedshiftS3ResultsModel.number(row.error.code)).font(.db(12)).monospacedDigit() }
                    .width(min: 36, ideal: 50)
                TableColumn("Reason") { row in Text(row.error.message).font(.db(12)).lineLimit(2).help(row.error.message).textSelection(.enabled) }
                    .width(min: 160, ideal: 300)
                TableColumn("Value") { row in Text(row.error.rawValue ?? "").font(.code(11.5)).lineLimit(1).help(row.error.rawValue ?? "") }
                    .width(min: 60, ideal: 140)
                TableColumn("Line Text") { row in Text(row.error.rawLine ?? "").font(.code(11.5)).lineLimit(1).help(row.error.rawLine ?? "") }
                    .width(min: 100, ideal: 260)
            }
            .accessibilityLabel("Rows Amazon Redshift couldn’t load")
        }
    }
}
