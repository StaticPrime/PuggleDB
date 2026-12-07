import Foundation
@testable import PuggleDBKit

/// What the operations tools' tests answer with: a Redshift session whose runs are answered by matching the SQL sent,
/// and the users PG_USER lists.
enum OpsScript {
    /// alice (100, signed in, a regular user), bob (101) and Redshift's own rdsdb (1).
    static let users = Scripted.resultSet(RedshiftOpsViewer.columns, [["100", "alice", "f", "1"], ["101", "bob", "f", "0"], ["1", "rdsdb", "t", "0"]])

    /// The same users with alice a superuser.
    static let superusers = Scripted.resultSet(RedshiftOpsViewer.columns, [["100", "alice", "t", "1"], ["101", "bob", "f", "0"], ["1", "rdsdb", "t", "0"]])

    static let alice = RedshiftOpsViewer(userID: 100, userName: "alice", isSuperuser: false, userNames: [100: "alice", 101: "bob", 1: "rdsdb"])
    static let superAlice = RedshiftOpsViewer(userID: 100, userName: "alice", isSuperuser: true, userNames: [100: "alice", 101: "bob", 1: "rdsdb"])

    /// An error as Redshift sends one, with its SQLSTATE.
    static func error(_ code: String, _ text: String) -> [RelationalEvent] {
        [.message(RelationalMessage(severity: .error, code: code, message: text))]
    }

    /// A Redshift session answering each run with the first reply whose key the SQL contains, in the order given;
    /// anything else is refused, as a server would.
    static func session(_ replies: KeyValuePairs<String, [RelationalEvent]>) -> ScriptedRelationalSession {
        let table = Array(replies)
        return ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), serverDescription: "Amazon Redshift", serverVersion: "1.0.81111",
                                         user: "alice", defaultDatabase: "dev", databases: [RelationalDatabase(name: "dev")]) { sql, _, _ in
            table.first { sql.contains($0.key) }?.value ?? error("42601", "Not scripted: \(sql)")
        }
    }

    /// Seconds since 1970 as the views' DATE_PART('epoch', …) columns send them.
    static func epoch(_ date: Date) -> String {
        String(format: "%.6f", date.timeIntervalSince1970)
    }

    /// A fixed time: 2026-12-07 09:30:00 UTC.
    static let now = Date(timeIntervalSince1970: 1_796_635_800)
}

/// A Redshift connection whose runs are answered like a scripted one's, with a process ID of its own: for the reads
/// that leave out their own session.
final class OpsRedshiftConnection: RedshiftConnection, @unchecked Sendable {
    let processID: Int32
    private let inner: ScriptedRelationalConnection

    init(processID: Int32, replies: KeyValuePairs<String, [RelationalEvent]>) {
        self.processID = processID
        let table = Array(replies)
        let box = LockedValue<[String]>([])
        inner = ScriptedRelationalConnection(database: "dev") { sql, _, _ in
            box.withLock { $0.append(sql) }
            return table.first { sql.contains($0.key) }?.value ?? OpsScript.error("42601", "Not scripted: \(sql)")
        }
        sent = box
    }

    private let sent: LockedValue<[String]>

    /// The SQL of every run, in order.
    var sentSQL: [String] { sent.value }

    var database: String { inner.database }
    var transactionStatus: RelationalTransactionStatus {
        get async { await inner.transactionStatus }
    }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        inner.run(sql, parameters: parameters, options: options)
    }

    func cancel() async { await inner.cancel() }
    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async { await inner.setMessageHandler(handler) }
    func close() async { await inner.close() }
}
