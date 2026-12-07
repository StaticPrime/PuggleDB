import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift operations: Cancel and Terminate")
struct RedshiftOpsStopTests {
    static let query = RedshiftOpsQuery(queryID: 501, sessionID: 1073840810, userID: 101, user: "bob", database: "dev", status: "running",
                                        text: "select * from sales",
                                        live: RedshiftOpsQuery.Live(processID: 1073840999, clusterQueryID: 88))

    @Test("CANCEL takes STV_RECENTS' process on a provisioned cluster and SYS_QUERY_HISTORY's session on Serverless, each falling back to the other")
    func processIDs() {
        #expect(RedshiftOpsStop.processIDSource(for: .provisioned) == .clusterProcess)
        #expect(RedshiftOpsStop.processIDSource(for: .serverless) == .sessionID)
        #expect(RedshiftOpsStop.processID(of: Self.query, deployment: .provisioned) == 1073840999)
        #expect(RedshiftOpsStop.processID(of: Self.query, deployment: .serverless) == 1073840810)
        var historyOnly = Self.query
        historyOnly.live = nil
        #expect(RedshiftOpsStop.processID(of: historyOnly, deployment: .provisioned) == 1073840810)
        #expect(RedshiftOpsStop.processID(of: RedshiftOpsQuery(queryID: 1), deployment: .serverless) == nil)
    }

    @Test("Cancel is CANCEL with the number and an optional message literal, Terminate is PG_TERMINATE_BACKEND, and the superuser queue wraps either: catches a message ending its literal early")
    func statements() {
        #expect(RedshiftOpsStop.cancelSQL(processID: 802) == "CANCEL 802")
        #expect(RedshiftOpsStop.cancelSQL(processID: 802, message: #"it's \ done"#) == #"CANCEL 802 'it''s \\ done'"#)
        #expect(RedshiftOpsStop.terminateSQL(processID: 8585) == "SELECT PG_TERMINATE_BACKEND(8585)")
        #expect(RedshiftOpsStop.statements(.cancel, processID: 1, superuserQueue: true) == ["SET query_group TO 'superuser'", "CANCEL 1", "RESET query_group"])
        #expect(RedshiftOpsStop.statements(.terminate, processID: 2) == ["SELECT PG_TERMINATE_BACKEND(2)"])
        #expect(RedshiftOpsStop.offersSuperuserQueue(deployment: .provisioned, viewer: OpsScript.superAlice))
        #expect(!RedshiftOpsStop.offersSuperuserQueue(deployment: .serverless, viewer: OpsScript.superAlice))
        #expect(!RedshiftOpsStop.offersSuperuserQueue(deployment: .provisioned, viewer: OpsScript.alice))
    }

    @Test("Cancel's review says the transaction stays open, and what it takes to cancel another user's query: catches a cancel read as a rollback")
    func cancelReview() throws {
        let review = try #require(RedshiftOpsStop.cancelReview(Self.query, deployment: .provisioned, viewer: OpsScript.alice))
        #expect(review.processID == 1073840999 && review.statements == ["CANCEL 1073840999"])
        #expect(review.summary == "Cancels the statement session 1073840999 is running for bob in dev.")
        #expect(review.statementText == "select * from sales")
        #expect(review.notes.first == RedshiftOpsStop.cancelLeavesTransactionNote && review.notes.first?.contains("ROLLBACK or ABORT") == true)
        #expect(review.notes.contains { $0.contains("takes a superuser, or the CANCEL privilege") })
        let mine = try #require(RedshiftOpsStop.cancelReview(Self.query, deployment: .serverless, viewer: OpsScript.superAlice, isOwnConsole: true))
        #expect(mine.processID == 1073840810 && mine.notes.contains("This statement is running in one of your own consoles."))
        #expect(!mine.notes.contains { $0.contains("CANCEL privilege") })
        var queued = Self.query
        queued.status = "queued"
        #expect(RedshiftOpsStop.cancelReview(queued, deployment: .provisioned, viewer: OpsScript.superAlice)?.summary.contains("has waiting in a queue") == true)
    }

    @Test("Terminate's review says the transaction rolls back, its locks go and its program loses the connection")
    func terminateReview() {
        let session = RedshiftOpsSession(sessionID: 1073840810, userID: 101, user: "bob", database: "dev")
        let review = RedshiftOpsStop.terminateReview(processID: 1073840810, session: session, running: [Self.query], viewer: OpsScript.alice)
        #expect(review.title == "Terminate session 1073840810?" && review.summary == "Ends session 1073840810 for bob in dev, as if its connection were cut.")
        #expect(review.notes[0].contains("rolled back") && review.notes[0].contains("locks are released") && review.notes[1].contains("connect again"))
        #expect(review.notes.contains("Terminating another user’s session takes a superuser.") && review.statementText == "select * from sales")
        let system = RedshiftOpsStop.terminateReview(processID: 9, session: RedshiftOpsSession(sessionID: 9, userID: 1, user: "rdsdb"),
                                                     viewer: OpsScript.superAlice, superuserQueue: true)
        #expect(system.notes.contains { $0.contains("Redshift’s own") } && system.statements.count == 3)
    }

    @Test("A stop that failed says why in Redshift's words, with what it means")
    func failures() {
        let gone = RelationalStatementError(RelationalMessage(severity: .error, code: "XX000", message:
            "Session 1234 does not exist. The session PID might have changed. Check the stl_restarted_sessions system table for details."))
        #expect(RedshiftOpsStop.failure(gone, action: .cancel).hasPrefix("That session has ended, or Redshift restarted it under a new process ID."))
        let denied = RelationalStatementError(RelationalMessage(severity: .error, code: "42501", message: "permission denied"))
        #expect(RedshiftOpsStop.failure(denied, action: .terminate) == "permission denied Terminating another user’s session takes a superuser.")
        #expect(RedshiftOpsStop.success(.cancel, processID: 5).contains("still has to end it with ROLLBACK or ABORT"))
    }

    @Test("A stop through the superuser queue runs on a connection of its own, closed afterwards even when it fails; otherwise on a pooled one: catches a pooled connection left in the superuser queue; given no database, each runs in the session's default, as a session takes \"\" for a name")
    func perform() async throws {
        let session = OpsScript.session([
            "CANCEL 7": OpsScript.error("XX000", "Session 7 does not exist."),
            "SET query_group": [Scripted.affected(0)],
            "RESET query_group": [Scripted.affected(0)],
            "PG_TERMINATE_BACKEND(8)": Scripted.resultSet(["pg_terminate_backend"], [["1"]]),
        ])
        await #expect(throws: RelationalStatementError.self) {
            try await RedshiftOpsStop.perform(.cancel, processID: 7, superuserQueue: true, on: session)
        }
        #expect(session.calls.map(\.sql) == ["SET query_group TO 'superuser'", "CANCEL 7"] && session.calls.allSatisfy(\.isDedicated))
        #expect(session.openedConnections.count == 1 && session.openedConnections[0].isClosed)
        try await RedshiftOpsStop.perform(.terminate, processID: 8, on: session)
        #expect(session.calls.last?.sql == "SELECT PG_TERMINATE_BACKEND(8)" && session.calls.last?.isDedicated == false)
        #expect(session.calls.map(\.database) == ["dev", "dev", "dev"])
        _ = try? await RedshiftOpsViewer.read(on: session)
        #expect(session.calls.last?.database == "dev")
    }
}
