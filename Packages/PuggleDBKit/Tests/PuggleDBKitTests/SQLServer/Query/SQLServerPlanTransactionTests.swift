import Foundation
import Testing
@testable import PuggleDBKit

/// Actual plans on a connection that has a transaction open: the batch runs behind a savepoint that’s rolled back to, so
/// the transaction and its changes stay, or the plan is refused with a sentence where that can’t be done; and a plan
/// that’s stopped still puts the connection back.
@Suite("SQL Server actual plans in an open transaction", .timeLimit(.minutes(1)))
struct SQLServerPlanTransactionTests {
    private static let batch = "UPDATE dbo.Orders SET Total = Total * 2"

    /// A connection with a transaction open, as a console’s is after BEGIN TRANSACTION. Its server answers the check
    /// for the transaction with `state` and `xactAbort`, the batch with rows and its plan, a rollback of the whole
    /// transaction by ending it, and `answer` first where it gives events; `log` has what it’s sent after BEGIN.
    private static func connection(state: String = "1", xactAbort: String = "0", log: SQLServerQueryTestLog,
                                   answer: @escaping @Sendable (String) -> [RelationalEvent]? = { _ in nil }) async throws -> ScriptedRelationalConnection {
        let connection = ScriptedRelationalConnection(database: "shop") { sql, _, _ in
            if sql == "BEGIN TRANSACTION" { return [.transactionStatus(.inTransaction)] }
            log.append(sql)
            if let events = answer(sql) { return events }
            switch sql {
            case SQLServerShowplan.transactionCheck:
                return Scripted.resultSet(["xact_state", "xact_abort"], [[state, xactAbort]])
            case batch:
                return [.rowsAffected(3, summary: "(3 rows affected)")] + SQLServerQueryTestSupport.showplanEvents(SQLServerShowplanFixtures.writtenParallelActual)
            case "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION", "ROLLBACK TRANSACTION", "COMMIT TRANSACTION":
                return [.transactionStatus(.idle)]
            default:
                return []
            }
        }
        _ = try await connection.execute("BEGIN TRANSACTION")
        return connection
    }

    @Test("An actual plan in an open transaction runs behind a savepoint and rolls back to it, and the transaction stays open: catches the console’s transaction and its changes rolled back by the plan")
    func savepoint() async throws {
        let log = SQLServerQueryTestLog()
        let connection = try await Self.connection(log: log)
        let explanation = try await SQLServerShowplan.explain(Self.batch, analyze: true, on: connection)
        #expect(log.entries == [SQLServerShowplan.transactionCheck, "SAVE TRANSACTION puggledb_plan", "SET STATISTICS XML ON", Self.batch,
                                "SET STATISTICS XML OFF", "ROLLBACK TRANSACTION puggledb_plan"])
        #expect(SQLServerDialect(server: nil).explainScript(for: Self.batch, analyze: true, inTransaction: true) == Array(log.entries.dropFirst()))
        #expect(explanation.plan.isActual && explanation.wasRolledBack)
        #expect(await connection.transactionStatus == .inTransaction)
        // An estimated plan runs nothing, so it needs no savepoint.
        let estimated = SQLServerQueryTestLog()
        let other = try await Self.connection(log: estimated) { $0 == Self.batch ? SQLServerQueryTestSupport.showplanEvents(SQLServerShowplanFixtures.writtenParallelActual) : nil }
        _ = try await SQLServerShowplan.explain(Self.batch, analyze: false, on: other)
        #expect(estimated.entries == ["SET SHOWPLAN_XML ON", Self.batch, "SET SHOWPLAN_XML OFF"])
    }

    @Test("An actual plan is refused, saying why, where it couldn’t go back to the savepoint, and nothing runs: catches a doomed transaction, XACT_ABORT ON or a batch’s own COMMIT ending the console’s transaction")
    func refusals() async throws {
        let failed = "The connection’s transaction failed, so an actual plan can’t run inside it. Roll the transaction back first."
        let cases: [(state: String, xactAbort: String, batch: String, sentence: String, sent: [String])] = [
            ("-1", "0", Self.batch, failed, [SQLServerShowplan.transactionCheck]),
            ("1", "16384", Self.batch, "XACT_ABORT is on for this connection, so an error in the batch would roll back the whole transaction open on it, not only the "
                + "batch. Set XACT_ABORT OFF, or commit or roll back first, then show the actual plan.", [SQLServerShowplan.transactionCheck]),
            ("1", "0", "UPDATE dbo.Orders SET Total = 0;\nCOMMIT TRANSACTION;", "The batch’s COMMIT TRANSACTION would act on the transaction open on this "
                + "connection, so the actual plan couldn’t roll back to before the batch. Commit or roll back first, then show the actual plan.", []),
            ("1", "0", "IF @@ROWCOUNT = 0 BEGIN ROLLBACK END", "The batch’s ROLLBACK would act on the transaction open on this connection, so the actual plan "
                + "couldn’t roll back to before the batch. Commit or roll back first, then show the actual plan.", []),
            ("1", "0", "SET NOCOUNT, XACT_ABORT ON; UPDATE dbo.Orders SET Total = 0", "The batch sets XACT_ABORT ON, so an error in it would roll back the whole "
                + "transaction open on this connection, not only the batch. Commit or roll back first, then show the actual plan.", []),
            ("1", "0", "BACKUP DATABASE shop TO DISK = N'/tmp/shop.bak'", "SQL Server doesn’t run BACKUP inside a transaction, and an actual plan runs the batch "
                + "inside one, so it can’t be made of this batch.", []),
        ]
        for item in cases {
            let log = SQLServerQueryTestLog()
            let connection = try await Self.connection(state: item.state, xactAbort: item.xactAbort, log: log)
            do {
                _ = try await SQLServerShowplan.explain(item.batch, analyze: true, on: connection)
                Issue.record("\(item.batch) was explained.")
            } catch let error as SQLServerPlanError {
                #expect(error.message == item.sentence)
            }
            #expect(log.entries == item.sent, "\(item.batch)")
            #expect(await connection.transactionStatus == .inTransaction)
        }
        // A transaction the client knows has failed is refused before anything is sent.
        let sent = SQLServerQueryTestLog()
        let failing = ScriptedRelationalConnection(database: "shop") { sql, _, _ in
            sent.append(sql)
            return sql == "BEGIN TRANSACTION" ? [.transactionStatus(.failed)] : []
        }
        let refusal = try await Self.refusal(of: Self.batch, on: failing)
        #expect(refusal == failed && sent.entries == ["BEGIN TRANSACTION"])
        // Statements SQL Server runs only outside a transaction are refused without one too, since the plan makes its own.
        let idle = ScriptedRelationalConnection(database: "shop") { _, _, _ in [] }
        let alter = try await Self.refusal(of: "ALTER DATABASE shop SET RECOVERY SIMPLE", on: idle, beginning: false)
        #expect(alter == "SQL Server doesn’t run ALTER DATABASE inside a transaction, and an actual plan runs the batch inside one, so it can’t be made of this batch.")
    }

    /// The sentence an actual plan of `batch` is refused with, after BEGIN TRANSACTION when `beginning`.
    private static func refusal(of batch: String, on connection: ScriptedRelationalConnection, beginning: Bool = true) async throws -> String? {
        if beginning { _ = try await connection.execute("BEGIN TRANSACTION") }
        do {
            _ = try await SQLServerShowplan.explain(batch, analyze: true, on: connection)
            return nil
        } catch let error as SQLServerPlanError {
            return error.message
        }
    }

    @Test("A batch that ends or dooms the transaction while it runs says the plan couldn’t roll back to before it: catches a plan shown as rolled back when the console’s changes are gone")
    func lostTransaction() async throws {
        let log = SQLServerQueryTestLog()
        let doomed = Scripted.error("The current transaction cannot be committed and cannot be rolled back to a savepoint. Roll back the entire transaction.",
                                    number: 3931)
        let connection = try await Self.connection(log: log) { sql in
            sql == "ROLLBACK TRANSACTION puggledb_plan" ? [.message(doomed)] : nil
        }
        do {
            _ = try await SQLServerShowplan.explain(Self.batch, analyze: true, on: connection)
            Issue.record("A plan whose rollback failed was shown as rolled back.")
        } catch let error as SQLServerPlanError {
            #expect(error.message.hasPrefix("The batch ran, but PuggleDB couldn’t roll back to before it: the transaction open on this connection has ended, "
                + "or can only be rolled back. Check it before going on."))
        }
        // A distributed transaction takes no savepoints.
        let distributed = try await Self.connection(log: SQLServerQueryTestLog()) { sql in
            sql == "SAVE TRANSACTION puggledb_plan" ? [.message(Scripted.error("Cannot use SAVE TRANSACTION within a distributed transaction.", number: 627))] : nil
        }
        let refusal = try await Self.refusal(of: Self.batch, on: distributed, beginning: false)
        #expect(refusal == "The transaction open on this connection is a distributed one, which takes no savepoints, so an actual plan can’t run inside it. "
            + "Commit or roll back first, then show the actual plan.")
    }

    @Test("A plan stopped while its batch runs still turns STATISTICS XML off and rolls back, then says it was stopped: catches a console left in a transaction with STATISTICS XML on")
    func stopped() async throws {
        let log = SQLServerQueryTestLog()
        // Runs are read an event at a time, and the task reading the batch is cancelled at its first event.
        let connection = ScriptedRelationalConnection(database: "shop", cancelsAfter: 1) { sql, _, _ in
            log.append(sql)
            return sql == Self.batch ? [.rowsAffected(3, summary: "(3 rows affected)")] + SQLServerQueryTestSupport.showplanEvents(SQLServerShowplanFixtures.writtenParallelActual) : []
        }
        let plan = Task { try await SQLServerShowplan.explain(Self.batch, analyze: true, on: connection) }
        await #expect(throws: CancellationError.self) { _ = try await plan.value }
        #expect(log.entries == ["BEGIN TRANSACTION", "SET STATISTICS XML ON", Self.batch, "SET STATISTICS XML OFF", "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION"])
    }
}
