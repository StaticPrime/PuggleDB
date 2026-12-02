import Foundation

// MARK: Changes

/// A change MySQL’s administration offers, as the exact statements it runs: a sheet shows `redactedScript` first (to
/// read, or `script` to copy), `apply` runs it, and the sheet reads the server’s values back afterwards. Every function
/// that changes something on the server (accounts, privileges, settings, killing a session, rotating a log…) returns
/// one of these rather than changing anything itself.
public struct MySQLServerAdminChange: Hashable, Sendable {
    /// What runs, in order, each statement sent on its own (MySQL’s administration statements can’t be rolled back
    /// together, so each one that ran stays applied).
    public var statements: [String]
    /// The database the statements run in; nil runs them with no database.
    public var database: String?
    /// What to know before applying it, each a sentence: “Amazon Aurora applies this after the instance reboots.”
    public var notes: [String]
    /// The literals in the statements that hold a password (`'…'`, as written), which `redactedScript` hides.
    public var secrets: [String]
    /// Why the change can’t run on this server, as a sentence; `apply` throws it before sending anything. Writers set it
    /// for what the server is known to refuse, such as `SET GLOBAL` on Amazon Aurora, so the sheet can show the
    /// sentence instead of an Apply button.
    public var refusal: String?
    /// The sentence `apply` gives when the server answers that the account lacks a privilege (1227 and its kin), in
    /// place of the server’s own message: what’s needed, and on Amazon Aurora what to do instead.
    public var privilegeAdvice: String?
    /// Sentences `apply` gives for other errors, by MySQL error number, in place of the server’s own message: 1238 (a
    /// setting that can’t change while the server runs) for a SET GLOBAL, say.
    public var errorAdvice: [Int: String]

    public init(statements: [String] = [], database: String? = nil, notes: [String] = [], secrets: [String] = [], refusal: String? = nil,
                privilegeAdvice: String? = nil, errorAdvice: [Int: String] = [:]) {
        self.statements = statements
        self.database = database
        self.notes = notes
        self.secrets = secrets
        self.refusal = refusal
        self.privilegeAdvice = privilegeAdvice
        self.errorAdvice = errorAdvice
    }

    /// Nothing to run: the edit changed nothing.
    public var isEmpty: Bool { statements.isEmpty }

    /// The statements as one script, each ending with a semicolon on its own line, exactly as they run: what Copy
    /// copies.
    public var script: String {
        statements.map { $0.hasSuffix(";") ? $0 : $0 + ";" }.joined(separator: "\n")
    }

    /// `script` with each password shown as `'••••••••'`, for the sheet to show on screen.
    public var redactedScript: String {
        secrets.filter { !$0.isEmpty }.sorted { $0.count > $1.count }.reduce(script) { text, secret in
            text.replacingOccurrences(of: secret, with: "'••••••••'")
        }
    }

    /// This change followed by another’s statements, notes and secrets (repeated notes once), run in this change’s
    /// database. The first refusal and privilege advice win.
    public func appending(_ other: MySQLServerAdminChange) -> MySQLServerAdminChange {
        MySQLServerAdminChange(statements: statements + other.statements, database: database ?? other.database,
                         notes: MySQLServerAdmin.unique(notes + other.notes), secrets: MySQLServerAdmin.unique(secrets + other.secrets),
                         refusal: refusal ?? other.refusal, privilegeAdvice: privilegeAdvice ?? other.privilegeAdvice,
                         errorAdvice: errorAdvice.merging(other.errorAdvice) { mine, _ in mine })
    }
}

/// A change that stopped partway: the statement the server refused, why, and how many statements ran before it (those
/// stay applied).
public struct MySQLServerAdminChangeError: LocalizedError, Hashable, Sendable {
    /// What the server said about the statement it refused; its `number` is MySQL’s error number.
    public var serverMessage: RelationalMessage
    /// The refused statement’s place, from 0.
    public var failedStatement: Int
    /// How many statements the change had.
    public var statementCount: Int
    /// The change’s sentence for what the server said (a missing privilege, or an error the change has advice for);
    /// nil when it has none.
    public var advice: String?

    public init(serverMessage: RelationalMessage, failedStatement: Int, statementCount: Int, advice: String? = nil) {
        self.serverMessage = serverMessage
        self.failedStatement = failedStatement
        self.statementCount = statementCount
        self.advice = advice
    }

    /// Whether the server refused it because the account lacks a privilege.
    public var isPrivilegeError: Bool {
        serverMessage.number.map(MySQLServerAdmin.privilegeErrors.contains) ?? false
    }

    /// The advice (or the server’s message), then what was applied before it: “… The first 2 of 3 steps were applied
    /// before it.”
    public var errorDescription: String? {
        let applied: String
        switch failedStatement {
        case 0: applied = statementCount > 1 ? "Nothing was applied: it was the first of \(statementCount) steps." : ""
        case 1: applied = "The first of \(statementCount) steps was applied before it."
        default: applied = "The first \(failedStatement) of \(statementCount) steps were applied before it."
        }
        return [advice ?? serverMessage.message, applied].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

extension MySQLServerAdminChange {
    /// Runs the statements in order on one pooled connection (to `database`, or with none), and returns the messages
    /// the server sent along the way (warnings and notes). Stops at the first statement the server refuses and throws
    /// `MySQLServerAdminChangeError`, which says what was applied before it and gives `privilegeAdvice` when the server said a
    /// privilege was missing (or the `errorAdvice` for the error’s number). Throws `refusal` as a sentence, and refuses on a read-only connection, before anything is
    /// sent.
    @discardableResult
    public func apply(session: any MySQLSession) async throws -> [RelationalMessage] {
        if let refusal { throw DatabaseError.configuration(message: refusal) }
        if session.isReadOnly { throw DatabaseError.readOnly }
        guard !statements.isEmpty else { return [] }
        let statements = statements
        let privilegeAdvice = privilegeAdvice
        let errorAdvice = errorAdvice
        return try await session.withConnection(to: database ?? "") { connection in
            var messages: [RelationalMessage] = []
            for (index, statement) in statements.enumerated() {
                func failure(_ message: RelationalMessage) -> MySQLServerAdminChangeError {
                    var advice: String?
                    if let number = message.number {
                        advice = MySQLServerAdmin.privilegeErrors.contains(number) ? privilegeAdvice ?? errorAdvice[number] : errorAdvice[number]
                    }
                    return MySQLServerAdminChangeError(serverMessage: message, failedStatement: index, statementCount: statements.count, advice: advice)
                }
                do {
                    for try await event in connection.run(statement, parameters: [], options: RelationalExecuteOptions(timeout: MySQLServerAdminChange.timeout)) {
                        guard case .message(let message) = event else { continue }
                        if message.isError { throw failure(message) }
                        messages.append(message)
                    }
                } catch let error as any RelationalServerError {
                    // A client that throws a statement’s error rather than sending it as a message.
                    throw failure(error.serverMessage)
                }
            }
            return messages
        }
    }

    /// How long one statement may run: long enough for OPTIMIZE TABLE on a large table.
    static let timeout: Duration = .seconds(24 * 3600)
}
