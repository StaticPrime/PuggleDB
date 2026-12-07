import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// What a COPY did, in a tab of its own: a load's files with each one's status, rows parsed and loaded, errors and the
/// first error (where it was, and the column); an unload's files written with their rows and sizes; a check's errors, or
/// the rows it would load; or Snowflake's sentence when there was nothing to do. The COPY's SQL shows above, and a
/// sentence sums it up.
@Observable
final class SnowflakeCopyResultsModel: RelationalTabModel {
    let connection: RelationalOpenConnection
    let result: SnowflakeCopyResult
    let sql: String
    /// "Load into ORDERS", "Unload to @RAW/exports/".
    let title: String
    let ranAt = Date()
    @ObservationIgnored weak var hostWindow: NSWindow?

    init(connection: RelationalOpenConnection, result: SnowflakeCopyResult, sql: String, title: String) {
        self.connection = connection
        self.result = result
        self.sql = sql
        self.title = title
    }

    /// Opens the results of a COPY that just ran in a new tab.
    @discardableResult
    static func open(_ result: SnowflakeCopyResult, sql: String, title: String, on connection: RelationalOpenConnection) -> SnowflakeCopyResultsModel? {
        guard let workspace = connection.workspace else { return nil }
        let model = SnowflakeCopyResultsModel(connection: connection, result: result, sql: sql, title: title)
        workspace.add(model)
        return model
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { title }
    var tabSymbol: String {
        switch result.kind {
        case .unload: "tray.and.arrow.up"
        case .errors, .rows: "checklist"
        default: "tray.and.arrow.down"
        }
    }

    func makeView(app: AppModel) -> AnyView { AnyView(SnowflakeCopyResultsView(model: self)) }

    func close() {}

    /// Whether anything went wrong: a file that failed or was skipped, or errors a check found.
    var hasFailures: Bool {
        result.files.contains { !$0.succeeded } || !result.errors.isEmpty
    }

    /// What the tool header calls it.
    var toolName: String {
        switch result.kind {
        case .load: "Load Results"
        case .unload: "Unload Results"
        case .errors, .rows: "Check Results"
        case .message: "COPY"
        }
    }

    /// Copies the results as tab-separated text, a line a file (or error).
    func copyResults() {
        let lines: [String] = switch result.kind {
        case .load:
            [["File", "Status", "Rows Parsed", "Rows Loaded", "Errors", "First Error", "Line", "Character", "Column"].joined(separator: "\t")]
                + result.files.map { file in
                    [file.file, file.statusText, Self.number(file.rowsParsed), Self.number(file.rows), Self.number(file.errorsSeen), file.firstError,
                     Self.number(file.firstErrorLine), Self.number(file.firstErrorCharacter), file.firstErrorColumn].joined(separator: "\t")
                }
        case .unload:
            [["File", "Rows", "Bytes"].joined(separator: "\t")] + result.files.map { [$0.file, Self.number($0.rows), Self.number($0.size)].joined(separator: "\t") }
        case .errors:
            [["Error", "File", "Line", "Character", "Category", "Code", "Column", "Row", "Rejected Record"].joined(separator: "\t")]
                + result.errors.map { error in
                    [error.error, error.file, Self.number(error.line), Self.number(error.character), error.category, error.code, error.column,
                     Self.number(error.rowNumber), error.rejectedRecord].joined(separator: "\t")
                }
        case .rows:
            [result.columns.joined(separator: "\t")] + result.rows.map { row in row.map { $0 ?? "NULL" }.joined(separator: "\t") }
        case .message:
            [result.summary]
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }

    static func number(_ value: Int64?) -> String {
        value.map { $0.formatted() } ?? ""
    }
}

struct SnowflakeCopyResultsView: View {
    let model: SnowflakeCopyResultsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: nil,
                                 item: (symbol: model.tabSymbol, name: model.title), tool: model.toolName) {
                BarButton(symbol: "doc.on.doc", help: "Copy the results as tab-separated text") { model.copyResults() }
            }
            Divider()
            SnowflakeStageNote(text: model.result.summary + " Ran " + model.ranAt.formatted(date: .omitted, time: .shortened) + ".",
                               isError: model.hasFailures)
            Divider()
            RelationalSQLText(text: model.sql, syntax: SnowflakeDialect(), showsLineNumbers: false, wraps: true, fontSize: 12, accessibilityLabel: "The COPY")
                .frame(height: min(max(RelationalSQLText.height(of: model.sql, width: 700), 40), 120))
                .background(Theme.bar)
            Divider()
            content
        }
        .background(Theme.surface)
    }

    @ViewBuilder
    private var content: some View {
        switch model.result.kind {
        case .load: loadTable
        case .unload: unloadTable
        case .errors: errorTable
        case .rows: RelationalTransferRowsPreview(columns: model.result.columns, rows: model.result.rows).background(Theme.canvas)
        case .message:
            EmptyStateView(symbol: "tray", title: "Nothing to Show", message: model.result.summary).background(Theme.canvas)
        }
    }

    private var loadTable: some View {
        Table(model.result.files) {
            TableColumn("File") { file in Text(file.file).font(.code(12)).lineLimit(1).truncationMode(.middle).help(file.file) }
                .width(min: 160, ideal: 280)
            TableColumn("Status") { file in
                Label(file.statusText, systemImage: file.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.db(12))
                    .foregroundStyle(file.succeeded ? Theme.success : Theme.danger)
            }
            .width(min: 80, ideal: 110)
            TableColumn("Rows Parsed") { file in Text(SnowflakeCopyResultsModel.number(file.rowsParsed)).font(.db(12)).monospacedDigit() }
                .width(min: 60, ideal: 80)
            TableColumn("Rows Loaded") { file in Text(SnowflakeCopyResultsModel.number(file.rows)).font(.db(12)).monospacedDigit() }
                .width(min: 60, ideal: 80)
            TableColumn("Errors") { file in
                Text(SnowflakeCopyResultsModel.number(file.errorsSeen) + (file.errorLimit.map { " of " + $0.formatted() + " allowed" } ?? ""))
                    .font(.db(12)).monospacedDigit().foregroundStyle((file.errorsSeen ?? 0) > 0 ? Theme.danger : Theme.textSecondary)
            }
            .width(min: 60, ideal: 110)
            TableColumn("First Error") { file in Text(file.firstError).font(.db(12)).lineLimit(2).help(file.firstError).textSelection(.enabled) }
                .width(min: 120, ideal: 280)
            TableColumn("Line") { file in Text(SnowflakeCopyResultsModel.number(file.firstErrorLine)).font(.db(12)).monospacedDigit() }
                .width(min: 36, ideal: 50)
            TableColumn("Character") { file in Text(SnowflakeCopyResultsModel.number(file.firstErrorCharacter)).font(.db(12)).monospacedDigit() }
                .width(min: 36, ideal: 60)
            TableColumn("Column") { file in Text(file.firstErrorColumn).font(.code(11.5)).lineLimit(1).help(file.firstErrorColumn) }
                .width(min: 60, ideal: 140)
        }
        .accessibilityLabel("Files loaded")
    }

    private var unloadTable: some View {
        Group {
            if model.result.files.isEmpty {
                EmptyStateView(symbol: "tray.and.arrow.up", title: "Unloaded", message: model.result.summary).background(Theme.canvas)
            } else {
                Table(model.result.files) {
                    TableColumn("File") { file in Text(file.file).font(.code(12)).lineLimit(1).truncationMode(.middle).help(file.file) }
                        .width(min: 200, ideal: 420)
                    TableColumn("Rows") { file in Text(SnowflakeCopyResultsModel.number(file.rows)).font(.db(12)).monospacedDigit() }
                        .width(min: 60, ideal: 100)
                    TableColumn("Size") { file in Text(file.size.map(SnowflakeStageText.bytes) ?? "").font(.db(12)).monospacedDigit() }
                        .width(min: 60, ideal: 100)
                }
                .accessibilityLabel("Files written")
            }
        }
    }

    private var errorTable: some View {
        Table(model.result.errors) {
            TableColumn("Error") { error in Text(error.error).font(.db(12)).lineLimit(2).help(error.error).textSelection(.enabled) }
                .width(min: 160, ideal: 300)
            TableColumn("File") { error in Text(error.file).font(.code(12)).lineLimit(1).truncationMode(.middle).help(error.file) }
                .width(min: 100, ideal: 200)
            TableColumn("Line") { error in Text(SnowflakeCopyResultsModel.number(error.line)).font(.db(12)).monospacedDigit() }
                .width(min: 36, ideal: 50)
            TableColumn("Character") { error in Text(SnowflakeCopyResultsModel.number(error.character)).font(.db(12)).monospacedDigit() }
                .width(min: 36, ideal: 60)
            TableColumn("Category") { error in Text(error.category).font(.db(12)) }
                .width(min: 60, ideal: 90)
            TableColumn("Column") { error in Text(error.column).font(.code(11.5)).lineLimit(1).help(error.column) }
                .width(min: 60, ideal: 120)
            TableColumn("Row") { error in Text(SnowflakeCopyResultsModel.number(error.rowNumber)).font(.db(12)).monospacedDigit() }
                .width(min: 36, ideal: 50)
            TableColumn("Rejected Record") { error in Text(error.rejectedRecord).font(.code(11.5)).lineLimit(1).help(error.rejectedRecord) }
                .width(min: 100, ideal: 240)
        }
        .accessibilityLabel("Errors found")
    }
}
