import AppKit
import PuggleDBKit
import SwiftUI

/// Runs a change the stage tools make for the shared review sheet (`RelationalChangeState`): each statement on its own,
/// in order, on the connection's session, keeping what each returned (the files REMOVE removed, COPY's results for each
/// file) for the tool to show once it's done. Stop asks Snowflake to stop the statement that's running. A failure says
/// what Snowflake said, "No active warehouse" with the way out.
final class SnowflakeStageChangeRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    private let syntax: any RelationalSyntax
    /// What each statement of the last run returned, in order.
    private(set) var results: [[RelationalResult]] = []
    /// The statements that run in place of those the sheet shows: one with its secrets as typed, by the one shown with
    /// them hidden (`SnowflakeStageDraft.redacted`).
    var hidden: [String: String] = [:]

    /// Nil when the connection isn't open.
    init?(_ connection: RelationalOpenConnection) {
        guard let dialect = connection.dialect else { return nil }
        self.connection = connection
        syntax = dialect
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.snowflakeSession != nil }
    var changeSyntax: any RelationalSyntax { syntax }
    var stopsChanges: Bool { true }

    func runChange(_ change: RelationalChange) async throws {
        guard let session = connection.session else { throw DatabaseError.connection(message: "“\(name)” isn’t connected.") }
        results = []
        let count = change.statements.count
        for (index, statement) in change.statements.enumerated() {
            do {
                try Task.checkCancellation()
                results.append(try await session.execute(hidden[statement] ?? statement, parameters: [], in: change.database, options: RelationalExecuteOptions()))
            } catch {
                _ = connection.noteFailure(error)
                throw RelationalChange.Failure(message: SnowflakeStageText.message(error), statement: index + 1, count: count,
                                               applied: Array(change.statements.prefix(index)), cause: error)
            }
        }
    }

    /// The last result of each statement of the last run, in order.
    var lastResults: [RelationalResult] { results.compactMap(\.last) }
}

/// Words the stage tools share.
enum SnowflakeStageText {
    /// "48 KB", as the Finder writes sizes.
    static func bytes(_ count: Int64) -> String {
        count == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    /// A count with its noun: "1 file", "3 files".
    static func count(_ number: Int, _ one: String, _ many: String) -> String {
        number == 1 ? "1 \(one)" : "\(number.formatted()) \(many)"
    }

    /// A date and time, short.
    static func date(_ date: Date?) -> String {
        date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
    }

    /// Why a tool can't read now.
    static func notConnected(_ connection: RelationalOpenConnection) -> String {
        "“\(connection.name)” isn’t connected. Connect to it in the explorer, then refresh."
    }

    /// An error in a sentence, Snowflake's "No active warehouse" with the way out.
    static func message(_ error: any Error) -> String {
        SnowflakeWords.isNoWarehouse(error) ? SnowflakeWords.noWarehouse : OpenConnection.message(error)
    }
}

/// A sentence worth knowing over a tool's content: what went wrong, or what was done.
struct SnowflakeStageNote: View {
    let text: String
    var isError = true
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? Theme.danger : Theme.success)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.textTertiary)
                    .help("Dismiss")
            }
        }
        .padding(8)
        .background((isError ? Theme.danger : Theme.success).opacity(0.08))
    }
}

/// A label and its value on one line.
struct SnowflakeStageFact: View {
    let label: String
    let value: String
    var isCode = false
    var isDimmed = false
    var labelWidth: CGFloat = 190

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: labelWidth, alignment: .trailing)
            Text(value.isEmpty ? "—" : value)
                .font(isCode ? .code(12) : .db(12))
                .foregroundStyle(value.isEmpty || isDimmed ? Theme.textTertiary : Theme.textPrimary)
                .textSelection(.enabled)
                .lineLimit(4)
                .help(value)
            Spacer(minLength: 0)
        }
    }
}

/// A titled group of facts or fields.
struct SnowflakeStageSection<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.db(13, .semibold))
                if let subtitle { Text(subtitle).font(.db(11)).foregroundStyle(Theme.textTertiary) }
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }
}
