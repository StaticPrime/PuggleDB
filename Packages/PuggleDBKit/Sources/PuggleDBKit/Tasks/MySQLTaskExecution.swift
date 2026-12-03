import Foundation

/// The relational tasks on Amazon Aurora MySQL and MySQL connections. Exports and imports are the shared jobs (an import
/// bulk-loads through MySQL’s dialect); copies and dumps are MySQL’s own, which the shared jobs hand MySQL sessions to;
/// scripts run statement by statement, and a failure says how much ran before it (or was undone with the transaction the
/// server ended).
extension TaskExecution {
    /// Every relational session a task gets passes through here. MySQL’s jobs are built, so nothing is refused; the
    /// check stays where the relational jobs reach their sessions, for whatever a kind needs refused before a run.
    func refuseUnbuiltMySQLTasks(_ session: any RelationalSession) throws {}

    /// An Amazon Aurora MySQL or MySQL session for a connection, for MySQL’s own tasks; a connection of another kind
    /// fails the run.
    func mySQLSession(_ id: ConnectionProfile.ID) async throws -> any MySQLSession {
        guard let session = try await relationalSession(id) as? any MySQLSession else {
            throw TransferError("Its connection isn’t an Amazon Aurora MySQL or MySQL connection.")
        }
        return session
    }

    /// A script task on an Amazon Aurora MySQL or MySQL connection: run statement by statement (`MySQLScriptRestore`),
    /// each statement’s messages and outcome kept as the run’s output, and a failure that stops the run described with
    /// what ran before it.
    func mySQLScript(_ task: RelationalScriptTask, session: any RelationalSession) async throws -> TaskJobResult {
        let options = MySQLScriptRestore.Options(stopsOnError: task.stopsOnError, singleTransaction: task.singleTransaction)
        let output = LockedValue(TaskOutput())
        let statement: @Sendable (RelationalScriptRunner.BatchResult) -> Void = { result in
            output.withLock { output in
                for line in TaskRelational.outputLines(result) { output.append(line) }
            }
        }
        let outcome: MySQLScriptRestore.Outcome
        switch task.script {
        case .text(let text):
            outcome = try await MySQLScriptRestore(script: .text(text), database: task.database, options: options)
                .run(session: session, stop: stop, statement: statement, progress: progress)
        case .file(let location):
            outcome = try await location.withAccess { url in
                try await MySQLScriptRestore(script: .file(url), database: task.database, options: options)
                    .run(session: session, stop: stop, statement: statement, progress: progress)
            }
        }
        var result = TaskJobResult(outcome.report)
        result.output = output.value.text
        if !outcome.wasStopped, outcome.firstFailure != nil, task.stopsOnError || outcome.endedTransaction {
            result.outcome = .failed(outcome.summary)
        }
        return result
    }
}
