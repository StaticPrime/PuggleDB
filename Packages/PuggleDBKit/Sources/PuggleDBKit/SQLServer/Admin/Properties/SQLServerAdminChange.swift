import Foundation

// MARK: Changes

/// A change the server administration offers, as the exact T-SQL it runs: a sheet shows `script` first (to read or
/// copy), `apply` runs it, and the sheet reads the server’s values back afterwards. Every function that changes
/// something on the server (logins, permissions, settings, database options, index maintenance…) returns one of these
/// rather than changing anything itself.
public struct SQLServerAdminChange: Hashable, Sendable {
    /// What runs, in order. Each batch is sent on its own, so a statement that must start a batch (CREATE SCHEMA) or
    /// can’t run inside a transaction (ALTER DATABASE, DBCC, RECONFIGURE) can follow another.
    public var batches: [String]
    /// The database the batches run in; nil runs them in the session’s default database. Server-level changes name
    /// `master`.
    public var database: String?
    /// What to know before applying it, each a sentence: “SQL Server applies this when it restarts.”
    public var notes: [String]
    /// The literals in the batches that hold a password or a secret (`N'…'`, as written), which `redactedScript`
    /// hides.
    public var secrets: [String]

    public init(batches: [String] = [], database: String? = nil, notes: [String] = [], secrets: [String] = []) {
        self.batches = batches
        self.database = database
        self.notes = notes
        self.secrets = secrets
    }

    /// Nothing to run: the edit changed nothing.
    public var isEmpty: Bool { batches.isEmpty }

    /// The batches as one script, separated by `GO` lines, exactly as they run: what Copy copies.
    public var script: String {
        batches.joined(separator: "\nGO\n")
    }

    /// `script` with each password and secret shown as `N'••••••••'`, for the sheet to show on screen.
    public var redactedScript: String {
        secrets.filter { !$0.isEmpty }.sorted { $0.count > $1.count }.reduce(script) { text, secret in
            text.replacingOccurrences(of: secret, with: "N'••••••••'")
        }
    }

    /// This change followed by another’s batches, notes and secrets (repeated notes once), run in this change’s
    /// database.
    public func appending(_ other: SQLServerAdminChange) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: batches + other.batches, database: database ?? other.database,
                             notes: SQLServerServerAdmin.unique(notes + other.notes), secrets: SQLServerServerAdmin.unique(secrets + other.secrets))
    }
}

/// A change that stopped partway: the batch the server refused, why, and how many batches ran before it (those stay
/// applied, since most administration statements can’t be rolled back together).
public struct SQLServerAdminChangeError: LocalizedError, Hashable, Sendable {
    /// What the server said about the batch it refused.
    public var serverMessage: RelationalMessage
    /// The refused batch’s place, from 0.
    public var failedBatch: Int
    /// How many batches the change had.
    public var batchCount: Int

    public init(serverMessage: RelationalMessage, failedBatch: Int, batchCount: Int) {
        self.serverMessage = serverMessage
        self.failedBatch = failedBatch
        self.batchCount = batchCount
    }

    /// The server’s message, then what was applied before it: “… The first 2 of 3 steps were applied before it.”
    public var errorDescription: String? {
        let applied: String
        switch failedBatch {
        case 0: applied = batchCount > 1 ? "Nothing was applied: it was the first of \(batchCount) steps." : ""
        case 1: applied = "The first of \(batchCount) steps was applied before it."
        default: applied = "The first \(failedBatch) of \(batchCount) steps were applied before it."
        }
        return [serverMessage.message, applied].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

extension SQLServerAdminChange {
    /// Runs the batches in order on one pooled connection to `database` (the session’s default without one), and
    /// returns the messages the server sent (PRINT output, “Configuration option … changed”). Stops at the first batch
    /// the server refuses and throws `SQLServerAdminChangeError`, which says what was applied before it. A batch the
    /// server chose as a deadlock’s victim runs again when that can’t do anything twice (`SQLServerDeadlockRetry`), as
    /// a database being made elsewhere can cause. Refused on a read-only connection before anything is sent.
    @discardableResult
    public func apply(session: any SQLServerSession) async throws -> [RelationalMessage] {
        if session.isReadOnly { throw DatabaseError.readOnly }
        guard !batches.isEmpty else { return [] }
        let batches = batches
        return try await session.withConnection(to: database ?? session.defaultDatabase) { connection in
            var messages: [RelationalMessage] = []
            for (index, batch) in batches.enumerated() {
                var attempt = 1
                while true {
                    var said: [RelationalMessage] = []
                    var deadlocked = false
                    for try await event in connection.run(batch, parameters: [], options: RelationalExecuteOptions(timeout: SQLServerAdminChange.timeout)) {
                        guard case .message(let message) = event, !deadlocked else { continue }
                        if message.isError {
                            // The server ended the batch and rolled it back; it’s run again once the stream ends.
                            if SQLServerDeadlockRetry.isVictim(message), attempt < SQLServerDeadlockRetry.attempts, SQLServerDeadlockRetry.canRepeat(batch) {
                                deadlocked = true
                                continue
                            }
                            throw SQLServerAdminChangeError(serverMessage: message, failedBatch: index, batchCount: batches.count)
                        }
                        said.append(message)
                    }
                    // Stopped between its events, a run ends without an error, and the next one wouldn’t be sent.
                    try Task.checkCancellation()
                    guard deadlocked else {
                        messages += said
                        break
                    }
                    attempt += 1
                    try await Task.sleep(for: SQLServerDeadlockRetry.pause(before: attempt))
                }
            }
            return messages
        }
    }

    /// How long one batch may run: long enough for an index rebuild or an integrity check of a large database.
    static let timeout: Duration = .seconds(24 * 3600)
}
