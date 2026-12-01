import Foundation

/// SQL Server’s deadlock victims (error 1205): the server rolls the chosen batch’s transaction back and says to run it
/// again. PuggleDB runs its own batches again, a moment apart, when that can’t do anything twice: a batch that only
/// reads, or one statement (not a procedure call or a transaction’s start or end), which the deadlock rolled back whole.
/// Catalog views and database changes take locks that databases being made or dropped elsewhere hold, so these happen
/// on busy servers.
enum SQLServerDeadlockRetry {
    /// SQL Server’s error for a batch chosen as a deadlock’s victim.
    static let victimError = 1205
    /// How many times a batch is run in all.
    static let attempts = 4

    /// Whether the server chose the batch as a deadlock’s victim.
    static func isVictim(_ message: RelationalMessage) -> Bool {
        message.number == victimError
    }

    /// Whether an error is the server choosing the batch as a deadlock’s victim.
    static func isVictim(_ error: any Error) -> Bool {
        (error as? any RelationalServerError).map { isVictim($0.serverMessage) } ?? false
    }

    /// Whether running a batch again after a deadlock can’t do anything twice: it only reads (what a read-only connection
    /// may run), or it’s a single statement that isn’t a procedure call or a transaction’s start or end.
    static func canRepeat(_ sql: String) -> Bool {
        if SQLServerStatementSafety.refusal(forBatch: sql) == nil { return true }
        let list = TSQLTokenList(TSQLSource(sql, clientCommands: false))
        let parser = TSQLStatementParser(list: list)
        let statements = list.batches.flatMap { parser.statements(in: $0) }
        guard statements.count == 1, let statement = statements.first, statement.kind == .simple else { return false }
        let keyword = statement.mainKeyword ?? statement.keyword
        return TSQLStatementParser.starters.contains(keyword) && !["exec", "execute", "begin", "commit", "rollback", "save"].contains(keyword)
    }

    /// How long to wait before an attempt: longer each time, with a little chance in it so two victims don’t meet again.
    static func pause(before attempt: Int) -> Duration {
        .milliseconds(100 * max(attempt - 1, 1) + Int.random(in: 0..<100))
    }

    /// Runs `body`, which runs `sql`, and runs it again when the server chose `sql` as a deadlock’s victim and running it
    /// again can’t do anything twice (`repeatable` says so for a batch the caller knows to be safe), up to `attempts`
    /// times in all.
    static func retrying<T: Sendable>(_ sql: String, repeatable: Bool = false, _ body: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await body()
            } catch let error where attempt < attempts && isVictim(error) && (repeatable || canRepeat(sql)) {
                attempt += 1
                try await Task.sleep(for: pause(before: attempt))
            }
        }
    }
}
