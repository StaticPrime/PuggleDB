import AppKit
import PuggleDBKit
import SwiftUI

/// SQLite's own tool tabs, each on one database of a connection (`main`, `temp` or an attached one): what they're
/// called, their symbols, and what makes a tab the same one (`tabIdentity`).
enum SQLiteToolKind: String, CaseIterable {
    case properties
    case settings
    case maintenance

    var title: String {
        switch self {
        case .properties: "Database Properties"
        case .settings: "Database Settings"
        case .maintenance: "Maintenance"
        }
    }

    var symbol: String {
        switch self {
        case .properties: "info.circle"
        case .settings: "slider.horizontal.3"
        case .maintenance: "wrench.and.screwdriver"
        }
    }

    /// "sqlite.settings:main".
    func identity(database: String) -> String { "sqlite." + rawValue + ":" + database }
}

/// A tab of SQLite's own tools: it works on one database of its connection.
protocol SQLiteTool: RelationalDatabaseTabModel {}

extension SQLiteTool {
    var tabArea: RelationalTabArea { .tool }

    /// The connection's session, as SQLite's; nil while the file opens again.
    var session: (any SQLiteSession)? { connection.sqliteSession }

    /// The SQLite window the tab is in, for its sheets and the explorer.
    var windowController: SQLiteWindowController? { hostWindow?.windowController as? SQLiteWindowController }

    /// `temp` lasts as long as its connection, in memory or a temporary file: its settings and maintenance mean little.
    var isTemporary: Bool { database.lowercased() == "temp" }

    /// Why a tool can't read now.
    var notConnected: String { "“\(connection.name)” isn’t open. Connect to it in the explorer, then refresh." }
}

/// Runs a change SQLite's tools make for the shared review sheet (`RelationalChangeState`): the review shows the change's
/// statements, and Run has the Kit make it (`SQLiteMaintenance`, `SQLiteSettings`), which refuses first what SQLite
/// would refuse.
final class SQLiteToolChangeRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    private let syntax: any RelationalSyntax
    private let perform: (any SQLiteSession) async throws -> Void

    /// Nil when the connection isn't open.
    init?(_ connection: RelationalOpenConnection, perform: @escaping (any SQLiteSession) async throws -> Void) {
        guard let dialect = connection.dialect else { return nil }
        self.connection = connection
        syntax = dialect
        self.perform = perform
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.sqliteSession != nil }
    var changeSyntax: any RelationalSyntax { syntax }

    func runChange(_ change: RelationalChange) async throws {
        guard let session = connection.sqliteSession else { throw DatabaseError.connection(message: "“\(name)” isn’t open.") }
        do {
            try await perform(session)
        } catch {
            connection.noteFailure((error as? RelationalChange.Failure)?.cause ?? error)
            throw error
        }
    }
}

/// Sizes in bytes as Finder writes them: "48 KB".
enum SQLiteToolText {
    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    /// A count with its noun: "1 table", "3 tables".
    static func count(_ number: Int, _ one: String, _ many: String) -> String {
        number == 1 ? "1 \(one)" : "\(number.formatted()) \(many)"
    }
}

// MARK: Views

/// A titled group of facts, settings or actions.
struct SQLiteToolSection<Content: View>: View {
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

/// A label and its value on one line.
struct SQLiteFactRow: View {
    let label: String
    let value: String
    var isCode = false
    var labelWidth: CGFloat = 160

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: labelWidth, alignment: .trailing)
            Text(value.isEmpty ? "—" : value)
                .font(isCode ? .code(12) : .db(12))
                .foregroundStyle(value.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                .textSelection(.enabled)
                .lineLimit(3)
                .help(value)
            Spacer(minLength: 0)
        }
    }
}

/// A sentence worth knowing: why something can't run, what a run found.
struct SQLiteToolNote: View {
    let text: String
    var symbol = "xmark.octagon.fill"
    var color: Color = Theme.danger

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.08)))
    }
}

/// What a tool shows before it has read anything: that it's reading, or why it couldn't.
struct SQLiteToolLoading: View {
    let isLoading: Bool
    let problem: String?

    var body: some View {
        Group {
            if let problem, !isLoading {
                EmptyStateView(symbol: "exclamationmark.triangle", title: "Couldn’t Read It", message: problem)
            } else {
                ProgressView("Reading the database…").controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.canvas)
    }
}
