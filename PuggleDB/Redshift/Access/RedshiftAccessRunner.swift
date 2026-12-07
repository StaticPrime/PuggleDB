import AppKit
import PuggleDBKit
import SwiftUI

/// Runs the Access area's changes (users, groups, roles, grants, default privileges, ASSUMEROLE) on a Redshift
/// connection for the shared review sheet (`RelationalChangeState`). What the review shows is what runs, but for
/// passwords: a password's hash shows as dots (`RedshiftAccessChange.hidden`) and runs as made, and a failure's message
/// and the statements it left applied show it hidden too. When Redshift refuses to drop a user, group or role, the
/// failure says what to do (`RedshiftDropRefusal`).
@MainActor
final class RedshiftAccessRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    private let syntax: any RelationalSyntax
    /// Each statement the review shows with a hash hidden, and the statement that runs in its place.
    private var secrets: [String: String] = [:]
    /// The literals that hold hashes, taken out of whatever a failure says.
    private var hiddenLiterals: [String] = []
    /// Who the change drops, for the advice when Redshift refuses.
    var dropping: RedshiftGrantee?

    /// Nil when the connection isn't signed in.
    init?(_ connection: RelationalOpenConnection) {
        guard let dialect = connection.dialect, connection.redshiftSession != nil else { return nil }
        self.connection = connection
        syntax = dialect
    }

    /// A runner for a change whose statements hold passwords' hashes: the review shows them hidden.
    convenience init?(_ connection: RelationalOpenConnection, hiding change: RedshiftAccessChange) {
        self.init(connection)
        for (shown, statement) in zip(change.redactedStatements, change.statements) where shown != statement { secrets[shown] = statement }
        hiddenLiterals = change.secrets.filter { !$0.isEmpty }
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.session != nil }
    var changeSyntax: any RelationalSyntax { syntax }

    func runChange(_ change: RelationalChange) async throws {
        guard let session = connection.session else { throw DatabaseError.connection(message: "“\(name)” isn’t connected.") }
        var sent = change
        sent.statements = change.statements.map { secrets[$0] ?? $0 }
        do {
            try await sent.run(on: session)
        } catch {
            connection.noteFailure(error)
            throw shown(error, change: change, database: change.database.isEmpty ? session.defaultDatabase : change.database)
        }
    }

    /// The failure as the review shows it: hashes hidden, the statements applied as they were shown, and a refused
    /// drop's advice.
    private func shown(_ error: any Error, change: RelationalChange, database: String) -> any Error {
        guard let failure = error as? RelationalChange.Failure else { return error }
        var message = hidingSecrets(failure.message)
        let cause = failure.cause ?? error
        if let dropping, let refusal = RedshiftDropRefusal(cause) {
            message += (message.hasSuffix(".") ? " " : ". ") + refusal.advice(dropping: dropping, in: database)
        }
        let applied = failure.applied.map { applied in Array(change.statements.prefix(applied.count)) }
        return RelationalChange.Failure(message: message, statement: failure.statement, count: failure.count, applied: applied,
                                        rolledBack: failure.rolledBack, cause: cause)
    }

    /// Text with every hash the change holds shown as dots, quoted or not.
    private func hidingSecrets(_ text: String) -> String {
        hiddenLiterals.reduce(text) { text, literal in
            let bare = literal.count > 2 && literal.hasPrefix("'") && literal.hasSuffix("'") ? String(literal.dropFirst().dropLast()) : literal
            return text.replacingOccurrences(of: literal, with: RedshiftAccessChange.hidden).replacingOccurrences(of: bare, with: "••••••••")
        }
    }
}

/// The words the Access area's tools share.
enum RedshiftAccessWords {
    /// "1 user", "3 roles".
    static func plural(_ count: Int, _ noun: String, _ plural: String? = nil) -> String {
        "\(count.formatted()) " + (count == 1 ? noun : plural ?? noun + "s")
    }

    /// "A", "A and B", "A, B and C".
    static func list(_ items: [String]) -> String {
        guard items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + (items.last ?? "")
    }

    /// Whether any of `values` holds the search text (all do for an empty search).
    static func matches(_ search: String, _ values: String...) -> Bool {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(text) }
    }

    /// Puts text on the pasteboard.
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// What went wrong, in Redshift's words, with what to do when it was a privilege the session's user doesn't have.
    static func message(_ error: any Error) -> String {
        let text = OpenConnection.message(error)
        let server = (error as? any RelationalServerError)?.serverMessage
        guard server?.code == "42501" || text.localizedCaseInsensitiveContains("permission denied") else { return text }
        return text + (text.hasSuffix(".") ? " " : ". ")
            + "Users, groups and roles are made and changed by a superuser, or a user whose role has the system privilege for it (CREATE USER, CREATE ROLE…); privileges are granted by the object’s owner, a superuser, or a user who was given them WITH GRANT OPTION."
    }

    /// The note under a name typed with capitals or other characters Redshift folds or quotes: how Redshift keeps it.
    static func nameNote(_ typed: String, kept: String, what: String) -> String? {
        let trimmed = typed.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != kept else { return nil }
        return "Redshift keeps the \(what) as “\(kept)”."
    }

    /// The symbol a kind of grantee shows with.
    static func symbol(of kind: RedshiftGrantee.Kind) -> String {
        switch kind {
        case .user, .globalUser: "person"
        case .group, .globalGroup: "person.3"
        case .role: "person.badge.key"
        case .public: "globe"
        case .adminsOfAccount: "building.2"
        }
    }

    /// The symbol a kind of object shows with.
    static func symbol(of type: RedshiftGrantObjectType) -> String {
        switch type.level {
        case .database: "cylinder"
        case .schema: "folder"
        case .databaseObject: type == .datashare ? "square.and.arrow.up" : "chevron.left.forwardslash.chevron.right"
        case .schemaObject:
            if type == .function || type == .procedure { "function" } else if type == .model { "brain" } else if type.title.lowercased().contains("view") {
                "eye"
            } else { "tablecells" }
        }
    }
}

// MARK: Shared views

/// A label and its value on one line, for the access tools' facts.
struct RedshiftAccessFactRow: View {
    let label: String
    let value: String
    var isCode = false
    var help: String?
    var labelWidth: CGFloat = 150

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: labelWidth, alignment: .trailing)
            Text(value.isEmpty ? "—" : value)
                .font(isCode ? .code(12) : .db(12))
                .foregroundStyle(value.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                .textSelection(.enabled)
                .lineLimit(4)
                .help(help ?? value)
            Spacer(minLength: 0)
        }
    }
}

/// A titled group of facts or rows.
struct RedshiftAccessSection<Content: View, Trailing: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.db(13, .semibold))
                if let subtitle { Text(subtitle).font(.db(11)).foregroundStyle(Theme.textTertiary) }
                Spacer(minLength: 8)
                trailing()
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }
}

extension RedshiftAccessSection where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, subtitle: subtitle, trailing: { EmptyView() }, content: content)
    }
}

/// What shows where a list would be: a spinner while it's read, why it couldn't be, or that it's empty.
struct RedshiftAccessLoadOverlay: View {
    let isLoading: Bool
    let isEmpty: Bool
    var problem: String?
    let emptySymbol: String
    let emptyTitle: String
    let emptyMessage: String

    var body: some View {
        if isLoading && isEmpty {
            ProgressView("Asking Redshift…").controlSize(.small)
        } else if let problem, isEmpty {
            EmptyStateView(symbol: "exclamationmark.triangle", title: "Couldn’t Read It", message: problem)
        } else if isEmpty && !isLoading {
            EmptyStateView(symbol: emptySymbol, title: emptyTitle, message: emptyMessage)
        }
    }
}

/// A sentence on why something can't be read or done, in a box.
struct RedshiftAccessProblemBox: View {
    let text: String
    var symbol = "exclamationmark.triangle.fill"
    var color: Color = Theme.warning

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

/// A grantee as the lists show it: its kind's symbol and its name.
struct RedshiftAccessGranteeLabel: View {
    let grantee: RedshiftGrantee

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: RedshiftAccessWords.symbol(of: grantee.kind)).font(.system(size: 11)).foregroundStyle(Theme.accent)
                .accessibilityLabel(grantee.kind.title)
            Text(grantee.kind == .public ? "PUBLIC" : grantee.displayName).font(.code(12)).lineLimit(1).truncationMode(.middle)
        }
        .help(grantee.kind == .public ? "Every user, those made later too" : grantee.kind.title + " " + grantee.displayName)
    }
}

/// Picks a grantee: its kind (user, group, role, PUBLIC) and a name of that kind.
struct RedshiftAccessGranteePicker: View {
    @Binding var kind: RedshiftGrantee.Kind
    @Binding var name: String
    let kinds: [RedshiftGrantee.Kind]
    let names: (RedshiftGrantee.Kind) -> [String]

    var body: some View {
        HStack(spacing: 8) {
            Picker("Kind", selection: $kind) {
                ForEach(kinds, id: \.self) { kind in Text(kind == .public ? "Everyone (PUBLIC)" : kind.title).tag(kind) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Kind of grantee")
            if kind != .public {
                let choices = names(kind)
                Picker("Name", selection: $name) {
                    Text("Choose…").tag("")
                    ForEach(choices, id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
                .frame(minWidth: 180)
                .accessibilityLabel("Grantee")
            }
        }
    }
}
