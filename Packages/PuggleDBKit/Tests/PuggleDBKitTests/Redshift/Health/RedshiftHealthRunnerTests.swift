import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift health runner")
struct RedshiftHealthRunnerTests {
    typealias Rows = RedshiftHealthTestRows

    @Test("Each statement runs alone, in order, on a connection of its own that's closed afterwards, with its notices kept: catches VACUUM sent with another statement, or on a pooled connection")
    func runsAlone() async throws {
        let session = Rows.session { sql, _, _ in
            switch sql {
            case "SET analyze_threshold_percent TO 0": [.rowsAffected(0, summary: "SET")]
            case "ANALYZE VERBOSE t ALL COLUMNS": [.message(Rows.info("analyzing \"public.t\"")), .rowsAffected(0, summary: "ANALYZE")]
            default: [.message(Rows.error("unexpected"))]
            }
        }
        let change = RedshiftHealthChange(statements: ["SET analyze_threshold_percent TO 0", "ANALYZE VERBOSE t ALL COLUMNS"], locks: "")
        let notices = LockedValue<[String]>([])
        let runs = try await RedshiftHealthRunner.run(change, in: "dev", on: session) { message in notices.withLock { $0.append(message.message) } }
        #expect(runs.map(\.statement) == change.statements)
        #expect(runs[1].messages.map(\.message) == [#"analyzing "public.t""#] && runs[1].summaries == ["ANALYZE"])
        #expect(runs[1].lines == [#"analyzing "public.t""#, "ANALYZE"])
        #expect(notices.value == [#"analyzing "public.t""#])
        #expect(session.calls.map(\.isDedicated) == [true, true] && session.calls.map(\.database) == ["dev", "dev"])
        #expect(session.openedConnections.count == 1 && session.openedConnections[0].isClosed)
    }

    @Test("ANALYZE COMPRESSION's rows come back as a result set: catches a utility statement's rows dropped")
    func resultSets() async throws {
        let session = Rows.session { _, _, _ in
            Rows.events(["Table", "Column", "Encoding", "Est_reduction_pct"], [["sales", "qtysold", "az64", "40.96"]])
        }
        let runs = try await RedshiftHealthRunner.run(RedshiftHealthChange(statements: ["ANALYZE COMPRESSION sales"], locks: ""), in: "dev", on: session)
        #expect(RedshiftHealthCompression.suggestions(from: runs[0].results).map(\.encoding) == ["az64"])
    }

    @Test("A refused statement ends the run in the server's words, with the statements before it and its notices: catches the INFO lines lost when VACUUM fails")
    func failure() async throws {
        let session = Rows.session { sql, _, _ in
            sql == "VACUUM SORT ONLY t"
                ? [.message(Rows.info("VACUUM is waiting")), .message(Rows.error("VACUUM is running on another table", code: "XX000"))]
                : [.rowsAffected(0, summary: "SET")]
        }
        let change = RedshiftHealthChange(statements: ["SET wlm_query_slot_count TO 2", "VACUUM SORT ONLY t", "VACUUM DELETE ONLY t"], locks: "")
        do {
            _ = try await RedshiftHealthRunner.run(change, in: "dev", on: session)
            Issue.record("The run should have failed.")
        } catch let error as RedshiftHealthRunError {
            #expect(error.statement == "VACUUM SORT ONLY t" && error.errorDescription == "VACUUM is running on another table")
            #expect(error.completed.map(\.statement) == ["SET wlm_query_slot_count TO 2"] && error.notices.map(\.message) == ["VACUUM is waiting"])
        }
        #expect(session.sentSQL == ["SET wlm_query_slot_count TO 2", "VACUUM SORT ONLY t"])
        let closed = session.openedConnections.allSatisfy(\.isClosed)
        #expect(closed)
    }

    @Test("Nothing runs on a read-only connection, or inside a transaction a statement left open: catches VACUUM sent inside a transaction block")
    func refuses() async throws {
        let readOnly = Rows.session(isReadOnly: true) { _, _, _ in [] }
        await #expect(throws: DatabaseError.readOnly) {
            try await RedshiftHealthRunner.run(RedshiftHealthChange(statements: ["VACUUM"], locks: ""), in: "dev", on: readOnly)
        }
        #expect(readOnly.sentSQL.isEmpty && readOnly.openedConnections.isEmpty)

        let session = Rows.session { sql, _, _ in
            sql == "BEGIN" ? [.transactionStatus(.inTransaction), .rowsAffected(0, summary: "BEGIN")] : [.rowsAffected(0, summary: "VACUUM")]
        }
        await #expect(throws: DatabaseError.self) {
            try await RedshiftHealthRunner.run(RedshiftHealthChange(statements: ["BEGIN", "VACUUM"], locks: ""), in: "dev", on: session)
        }
        let closed = session.openedConnections.allSatisfy(\.isClosed)
        #expect(session.sentSQL == ["BEGIN"] && closed)
    }

    @Test("A change without statements opens nothing: catches an idle connection opened on Serverless for nothing")
    func empty() async throws {
        let session = Rows.session { _, _, _ in [] }
        #expect(try await RedshiftHealthRunner.run(RedshiftHealthChange(statements: [], locks: ""), in: "dev", on: session).isEmpty)
        #expect(session.openedConnections.isEmpty)
    }
}
