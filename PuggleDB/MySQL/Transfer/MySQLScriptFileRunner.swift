import Foundation
import PuggleDBKit

/// Run SQL File… (and restoring a dump) on Amazon Aurora MySQL and MySQL: `MySQLScriptRestore`, a statement at a time on
/// a connection of its own, DELIMITER blocks kept whole, a statement bigger than the server's max_allowed_packet never
/// sent (the server would drop the connection), and its summary of how much ran when it ends: “All 345 statements ran.”,
/// or where it stopped and what was applied before it.
nonisolated struct MySQLScriptFileRunner: RelationalScriptFileRunning {
    func run(file: URL, database: String, options: RelationalScriptRunner.Options, session: any RelationalSession, stop: TransferStopSignal,
             batch: @escaping @Sendable (RelationalScriptRunner.BatchResult) -> Void,
             progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> (report: TransferReport, summary: String) {
        let restore = MySQLScriptRestore(script: .file(file), database: database,
                                         options: MySQLScriptRestore.Options(stopsOnError: options.stopsOnError, singleTransaction: options.singleTransaction))
        let outcome = try await restore.run(session: session, stop: stop, statement: batch, progress: progress)
        return (outcome.report, outcome.summary)
    }
}
