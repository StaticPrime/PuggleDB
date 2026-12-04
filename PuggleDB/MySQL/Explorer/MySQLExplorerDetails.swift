import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Details pane's MySQL sections, under the Properties (which are MySQL's own rows too, `MySQLExplorerFacts`): for a
/// table, view or routine its lists (columns, indexes, foreign keys, checks, triggers, partitions; parameters), each of a
/// table's parts showing in the sidebar when it's clicked; for a routine, trigger or event the SQL mode it runs with; for
/// a view, trigger or event its SQL; for what MySQL keeps a comment on (tables, columns, routines, events), its comment to
/// change, the SQL shown before it runs; and for the connection what the server said about itself. The same on MySQL and
/// Amazon Aurora MySQL.
struct MySQLExplorerDetails: View {
    let selection: RelationalTreeSelection
    let connection: RelationalOpenConnection
    @Bindable var model: MySQLExplorerDetailsModel
    weak var window: MySQLWindowController?
    private let lists: [MySQLExplorerList]
    private let code: (title: String, text: String)?

    /// The sections for a selection; nil when it has none (yet).
    init?(selection: RelationalTreeSelection, connection: RelationalOpenConnection, window: MySQLWindowController) {
        self.selection = selection
        self.connection = connection
        self.window = window
        let model = MySQLExplorerDetailsModel.of(window.workspace)
        self.model = model
        let subject = model.subject(for: selection)
        if let node = selection.node {
            lists = MySQLExplorerFacts.lists(of: node, subject: subject)
            code = MySQLExplorerFacts.code(of: node, subject: subject)
            if lists.isEmpty, code == nil, model.savedComment(for: selection) == nil { return nil }
        } else {
            guard let server = connection.mySQLServerInfo else { return nil }
            lists = [MySQLExplorerFacts.sqlMode(server.sqlMode)].filter { !$0.items.isEmpty }
            code = nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if selection.node == nil, let server = connection.mySQLServerInfo {
                RelationalDetailsSection(title: connection.isAurora ? "Amazon Aurora MySQL" : connection.mySQLServerName) {
                    RelationalPropertyGrid(rows: MySQLExplorerFacts.server(server, aurora: window?.mySQL.auroraInstance(of: connection)))
                }
            }
            if let node = selection.node, model.savedComment(for: selection) != nil { commentSection(node) }
            ForEach(lists) { list in
                listSection(list)
            }
            if let code {
                RelationalDetailsSection(title: code.title) {
                    Text(code.text)
                        .font(.code(11))
                        .foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                        .lineLimit(40)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                }
            }
        }
    }

    // MARK: The comment

    private func commentSection(_ node: RelationalExplorerNode) -> some View {
        let isWritable = !connection.isReadOnly && connection.session != nil
        return RelationalDetailsSection(title: "Comment") {
            TextEditor(text: $model.comment)
                .font(.db(12))
                .frame(minHeight: 54, maxHeight: 120)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                .disabled(!isWritable)
                .accessibilityLabel("Comment")
            if let problem = model.commentProblem ?? model.typedCommentProblem {
                Text(problem).font(.db(11)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
            if model.comment != model.savedComment(for: selection) {
                HStack {
                    Spacer()
                    if model.isWritingComment { ProgressView().controlSize(.small) }
                    Button("Revert") { model.revertComment() }
                        .controlSize(.small)
                    Button("Review SQL…") { review(node) }
                        .controlSize(.small)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!isWritable || model.isWritingComment || model.typedCommentProblem != nil)
                }
            } else if connection.isReadOnly {
                Text("The connection is read-only.").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    /// Shows the SQL that saves the comment; the pane reads the node again once it has run.
    private func review(_ node: RelationalExplorerNode) {
        Task {
            guard let state = await model.review(node, connection: connection) else { return }
            state.onDone = { [weak window, selection, connection] in
                guard let window else { return }
                let shared = window.workspace.areaState("explorer.details") { RelationalDetailsModel() }
                Task { await shared.load(selection, connection: connection, kind: window, force: true) }
            }
            state.present(over: window?.window)
        }
    }

    // MARK: Lists

    private func listSection(_ list: MySQLExplorerList) -> some View {
        let isExpanded = model.isExpanded(list)
        return VStack(alignment: .leading, spacing: 7) {
            Button {
                model.toggle(list)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text(list.title.uppercased()).font(.db(10.5, .semibold))
                    Text(list.items.count.formatted()).font(.db(10.5)).monospacedDigit()
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.textTertiary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(list.title), \(list.items.count)")
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityAddTraits(.isHeader)
            if isExpanded {
                ForEach(Array(list.items.prefix(Self.mostItems).enumerated()), id: \.offset) { _, item in
                    itemView(item, in: list)
                }
                if list.items.count > Self.mostItems {
                    Text("And \((list.items.count - Self.mostItems).formatted()) more: its structure tab lists them.")
                        .font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    /// The most items a list shows.
    private static let mostItems = 100

    @ViewBuilder
    private func itemView(_ item: MySQLExplorerList.Item, in list: MySQLExplorerList) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            if let target = item.target, let folder = list.folder, let node = selection.node {
                Button {
                    Task { await window?.revealDetail(target, in: folder, of: node, connection: connection) }
                } label: {
                    Text(item.title)
                        .font(.db(12))
                        .foregroundStyle(item.isDimmed ? Theme.textTertiary : Theme.accentText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("Show it in the sidebar")
                .accessibilityHint("Shows it in the sidebar")
            } else {
                Text(item.title)
                    .font(.db(item.detail.isEmpty ? 11 : 12))
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if !item.detail.isEmpty {
                Text(item.detail).font(.db(11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = item.note, !note.isEmpty {
                Text(note).font(.db(11)).foregroundStyle(Theme.textTertiary).textSelection(.enabled).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What the Details pane has read from MySQL about its selection, beyond the shared details: a table's or view's whole
/// details (read once, for the shared pane too), a routine, an event, a database's or an account's facts; and the comment
/// being edited. One per window (`areaState("mysql.explorer.details")`), read as the selection changes
/// (`MySQLWindowController.readExplorerDetails`).
@Observable
final class MySQLExplorerDetailsModel {
    /// What was read.
    enum Subject {
        /// A table or view, for it and everything in it (its columns, indexes, keys, triggers, partitions).
        case table(MySQLTableDetails)
        case routine(MySQLRoutineInfo)
        /// An event, and the event scheduler's state ("ON", "OFF", "DISABLED").
        case event(MySQLEventInfo, scheduler: String?)
        case database(MySQLDatabaseDetails)
        case account(MySQLAccount, settings: MySQLAccountSettings?, server: MySQLServerInfo? = nil)
    }

    /// The selection the rest is for (`RelationalDetailsModel.key`).
    private(set) var key = ""
    private var subject: Subject?
    /// Why it couldn't be read.
    private(set) var problem: String?
    private(set) var isLoading = false
    /// The comment as it's being edited, and as it was read (nil for a node without one to change).
    var comment = ""
    private var savedComment: String?
    /// Why the comment's change couldn't be written.
    private(set) var commentProblem: String?
    /// Why MySQL can't keep the comment as it's typed (it would turn emoji into question marks); nil when it can.
    var typedCommentProblem: String? {
        server?.isMariaDB == true ? MySQLQuoting.commentProblem(comment, server: server) : MySQLQuoting.commentProblem(comment)
    }
    /// The server the selection was read from, so MariaDB's sentences name it.
    private var server: MySQLServerInfo?
    /// The comment's change is being written (a column's is planned from its table).
    private(set) var isWritingComment = false
    /// The lists opened or closed against how they start, by title, for the window.
    private var toggled: Set<String> = []

    /// The window's model.
    static func of(_ workspace: RelationalWorkspaceModel) -> MySQLExplorerDetailsModel {
        workspace.areaState("mysql.explorer.details") { MySQLExplorerDetailsModel() }
    }

    /// What was read for a selection; nil until it's read.
    func subject(for selection: RelationalTreeSelection) -> Subject? {
        key == RelationalDetailsModel.key(selection) ? subject : nil
    }

    /// Why a selection couldn't be read.
    func problem(for selection: RelationalTreeSelection) -> String? {
        key == RelationalDetailsModel.key(selection) ? problem : nil
    }

    /// A selection's comment as it was read; nil when there's none to change.
    func savedComment(for selection: RelationalTreeSelection) -> String? {
        key == RelationalDetailsModel.key(selection) ? savedComment : nil
    }

    // MARK: Reading

    /// Reads what the pane shows for a selection: for a node in a table or view, its details, which are returned for the
    /// shared pane; nil for anything else, or when the connection isn't a MySQL one.
    func load(_ selection: RelationalTreeSelection, connection: RelationalOpenConnection) async throws -> RelationalTableDetails? {
        let key = RelationalDetailsModel.key(selection)
        if key != self.key {
            subject = nil
            savedComment = nil
            comment = ""
            commentProblem = nil
        }
        self.key = key
        problem = nil
        guard let node = selection.node, let session = connection.mySQLSession else { return nil }
        server = session.server
        isLoading = true
        defer { if self.key == key { isLoading = false } }
        do {
            let read = try await read(node, session: session)
            guard self.key == key else { return nil }
            subject = read
            savedComment = MySQLExplorerFacts.comment(of: node, subject: read)
            comment = savedComment ?? ""
            if case .table(let details)? = read { return details.details }
            return nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if self.key == key { problem = OpenConnection.message(error) }
            throw error
        }
    }

    private func read(_ node: RelationalExplorerNode, session: any MySQLSession) async throws -> Subject? {
        let reader = MySQLCatalogReader(server: session.server)
        if let object = node.object { return .table(try await reader.mysqlDetails(of: object, session: session)) }
        switch (MySQLExplorerKind(rawValue: node.kind), node.target) {
        case (.storedProcedure?, .routine(let routine)?), (.function?, .routine(let routine)?):
            return .routine(try await reader.routineInfo(routine, session: session))
        case (.event?, .other(_, let database?, _, let name, _)?):
            let event = try await reader.event(named: name, in: database, session: session)
            let scheduler = try? await session.query("SELECT @@event_scheduler", in: "").rows.first?.first
            return .event(event, scheduler: scheduler ?? nil)
        case (.database?, _):
            guard let name = node.database else { return nil }
            return .database(try await reader.databaseDetails(name, session: session))
        case (.user?, _), (.role?, _):
            guard let user = node.values["user"], let host = node.values["host"] else { return nil }
            let name = MySQLAccountName(user: user, host: host)
            guard let account = try await MySQLAccounts.accounts(session: session).first(where: { $0.name == name }) else { return nil }
            return .account(account, settings: try? await MySQLAccounts.settings(session: session), server: session.server)
        default:
            return nil
        }
    }

    // MARK: The comment

    func revertComment() {
        comment = savedComment ?? ""
        commentProblem = nil
    }

    /// The review of the comment's change, the SQL as it runs: ALTER TABLE, PROCEDURE, FUNCTION or EVENT … COMMENT, or for
    /// a column the change of its definition planned from the table as it is now (with the algorithm MySQL makes it with).
    /// Nil when it can't be written, with the problem said: one MySQL can't keep as it's typed before anything is read or sent.
    func review(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) async -> RelationalChangeState? {
        if let refusal = typedCommentProblem {
            commentProblem = refusal
            return nil
        }
        guard let dialect = connection.dialect as? MySQLDialect, let session = connection.session, let runner = RelationalExplorerChangeRunner(connection),
              let target = node.target, savedComment != nil else { return nil }
        commentProblem = nil
        isWritingComment = true
        defer { isWritingComment = false }
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        var statements: [String]
        var notes: [String] = []
        if case .other(let kind, _, _, let column, let table?) = target, kind == MySQLExplorerKind.column.rawValue {
            do {
                let plan = try await MySQLScripting.changePlan([.setComment(column: column, text: text)], for: table, session: session)
                statements = plan.statements
                if let algorithm = plan.algorithm { notes.append("ALGORITHM = \(algorithm.rawValue)\(plan.lock.map { ", LOCK = \($0.rawValue)" } ?? "").") }
                notes += plan.notes
            } catch {
                if !connection.noteFailure(error) { commentProblem = OpenConnection.message(error) }
                return nil
            }
        } else {
            statements = dialect.setComment(text, on: target)
        }
        let database = target.database ?? node.database ?? connection.initialDatabase
        let title = text.isEmpty ? "Remove the comment of “\(node.title)”" : "Save the comment of “\(node.title)”"
        return RelationalChangeState(title: title, message: "On \(RelationalExplorerNames.kindName(of: node).lowercased()) \(node.title), in \(database).",
                                     actionTitle: "Save", connection: runner,
                                     change: dialect.structureChange(statements, together: false, database: database), notes: notes)
    }

    // MARK: Lists

    /// Whether a list shows its items: every list but a long one of columns starts open.
    func isExpanded(_ list: MySQLExplorerList) -> Bool {
        (list.folder != .columns || list.items.count <= 20) != toggled.contains(list.title)
    }

    func toggle(_ list: MySQLExplorerList) {
        if toggled.remove(list.title) == nil { toggled.insert(list.title) }
    }
}
