import AppKit
import PuggleDBKit
import SwiftUI

/// Runs the access tools' changes (users, roles, grants) on a Snowflake connection for the shared review sheet
/// (`RelationalChangeState`). Each statement runs on its own, as Snowflake commits DDL and DCL as they run. What the review
/// shows is what runs, but for passwords: they show as dots (`SnowflakeUserChange.hidden`) and run as typed (`secrets`).
/// ADD PROGRAMMATIC ACCESS TOKEN's result is kept (`token`), so its secret can be shown once. When Snowflake refuses a
/// statement for want of a privilege (error 003001), the failure says which role has it.
@MainActor
final class SnowflakeGrantRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    private let syntax: any RelationalSyntax
    /// Each statement the review shows with a password hidden, and the statement that runs in its place.
    var secrets: [String: String] = [:]
    /// The token ADD PROGRAMMATIC ACCESS TOKEN made: its name and secret, once the change has run.
    private(set) var token: (name: String, secret: String)?

    /// Nil when the connection isn't connected.
    init?(_ connection: RelationalOpenConnection) {
        guard let dialect = connection.dialect else { return nil }
        self.connection = connection
        syntax = dialect
    }

    /// A runner for a change to users whose statements hold passwords: the review shows them hidden.
    convenience init?(_ connection: RelationalOpenConnection, hiding change: SnowflakeUserChange) {
        self.init(connection)
        for (shown, statement) in zip(change.redactedStatements, change.statements) where shown != statement { secrets[shown] = statement }
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.session != nil }
    var changeSyntax: any RelationalSyntax { syntax }

    func runChange(_ change: RelationalChange) async throws {
        guard let session = connection.session else { throw DatabaseError.connection(message: "“\(name)” isn’t connected.") }
        let statements = change.statements
        for (index, shown) in statements.enumerated() {
            do {
                let results = try await session.execute((secrets[shown] ?? shown) + ";", in: change.database)
                if let made = results.lazy.compactMap(SnowflakeUserToken.secret(from:)).first { token = made }
            } catch {
                connection.noteFailure(error)
                let failure = RelationalChange.Failure.of(error, at: index, count: statements.count, applied: Array(statements.prefix(index)))
                guard let advice = SnowflakeGrantWords.privilegeAdvice(for: error) else { throw failure }
                throw RelationalChange.Failure(message: failure.message + (failure.message.hasSuffix(".") ? " " : ". ") + advice, statement: failure.statement,
                                               count: failure.count, applied: failure.applied, rolledBack: false, cause: error)
            }
        }
    }
}

/// The words the access tools share.
enum SnowflakeGrantWords {
    /// What to do when Snowflake refused a statement for want of a privilege (error 003001, "Insufficient privileges");
    /// nil for any other error.
    static func privilegeAdvice(for error: any Error) -> String? {
        let message = (error as? any RelationalServerError)?.serverMessage
        guard message?.number == 3001 || (message?.message ?? "").localizedCaseInsensitiveContains("insufficient privileges") else { return nil }
        return "The session’s role can’t do this. Users and roles are made and changed by USERADMIN (or a role with CREATE USER or CREATE ROLE), "
            + "and privileges are granted by SECURITYADMIN (MANAGE GRANTS) or the object’s owner: choose such a role with the toolbar’s Role picker "
            + "or Connection ▸ Use Role…."
    }

    /// "1 user", "3 roles".
    static func plural(_ count: Int, _ noun: String) -> String {
        "\(count.formatted()) \(noun)\(count == 1 ? "" : "s")"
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

    /// A date as SHOW writes it ("2026-12-06 09:12:33.123 -0800"), shortened to its day and minute; as it is when it isn't one.
    static func when(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 16, trimmed.dropFirst(4).first == "-" else { return trimmed }
        return String(trimmed.prefix(16))
    }

    /// The note under a name typed in lower case: Snowflake keeps it as typed, so SQL must quote it ever after.
    static func caseNote(_ name: String, what: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != trimmed.uppercased() else { return nil }
        return "Snowflake keeps the \(what) “\(trimmed)” as typed, lower case and all, so SQL must name it in double quotes. Type it in capitals for a name SQL can write plainly."
    }
}

/// A label and its value on one line, for the access tools' facts.
struct SnowflakeGrantFactRow: View {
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
struct SnowflakeGrantSection<Content: View, Trailing: View>: View {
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

extension SnowflakeGrantSection where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, subtitle: subtitle, trailing: { EmptyView() }, content: content)
    }
}

/// What shows where a list would be: a spinner while it's read, why it couldn't be, or that it's empty.
struct SnowflakeGrantLoadOverlay: View {
    let isLoading: Bool
    let isEmpty: Bool
    var problem: String?
    let emptySymbol: String
    let emptyTitle: String
    let emptyMessage: String

    var body: some View {
        if isLoading && isEmpty {
            ProgressView("Asking Snowflake…").controlSize(.small)
        } else if let problem, isEmpty {
            EmptyStateView(symbol: "exclamationmark.triangle", title: "Couldn’t Read It", message: problem)
        } else if isEmpty && !isLoading {
            EmptyStateView(symbol: emptySymbol, title: emptyTitle, message: emptyMessage)
        }
    }
}

/// A sentence on why something can't be read or done, in a box.
struct SnowflakeGrantProblemBox: View {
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
struct SnowflakeGranteeLabel: View {
    let grantee: SnowflakeGrantee

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: Self.symbol(of: grantee.kind)).font(.system(size: 11)).foregroundStyle(Theme.accent).accessibilityLabel(grantee.kind.title)
            Text(grantee.displayName).font(.code(12)).lineLimit(1).truncationMode(.middle)
        }
        .help(grantee.kind.title + " " + grantee.displayName)
    }

    static func symbol(of kind: SnowflakeGrantee.Kind) -> String {
        switch kind {
        case .role: "person.badge.key"
        case .databaseRole: "cylinder"
        case .user: "person"
        case .share: "square.and.arrow.up"
        case .application, .applicationRole: "app"
        }
    }
}
