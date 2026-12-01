import Foundation

/// The relational tasks on Amazon Aurora MySQL and MySQL connections.
extension TaskExecution {
    /// Refuses a run on an Amazon Aurora MySQL or MySQL connection with a sentence, until MySQL’s transfers are built:
    /// the relational jobs would otherwise reach MySQL code that isn’t there yet. Every relational session a task gets
    /// passes through here; sessions of other kinds pass untouched.
    func refuseUnbuiltMySQLTasks(_ session: any RelationalSession) throws {
        guard session.kind.windowKind == .mySQL else { return }
        throw TransferError("Tasks for \(session.kind.displayName) connections aren’t built yet.")
    }

    /// An Amazon Aurora MySQL or MySQL session for a connection, for MySQL’s own tasks; a connection of another kind
    /// fails the run.
    func mySQLSession(_ id: ConnectionProfile.ID) async throws -> any MySQLSession {
        guard let session = try await relationalSession(id) as? any MySQLSession else {
            throw TransferError("Its connection isn’t an Amazon Aurora MySQL or MySQL connection.")
        }
        return session
    }
}
