import Foundation
import Testing
@testable import PuggleDBKit

/// How a run’s events become results: the collector, the `execute` and `stream` conveniences every kind gets, and the
/// session’s pooled runs.
@Suite("Relational runs", .timeLimit(.minutes(1)))
struct RelationalRunTests {
    private static let ids = Scripted.resultSet(["id"], [["1"], ["2"]], types: [RelationalTestTypes.int])

    // MARK: The collector

    @Test("Result sets, counts and messages gather in server order, with the run’s state beside them: catches a count or a message lost between result sets")
    func collectsInOrder() {
        var collector = RelationalResultCollector(clock: nil)
        let events: [RelationalEvent] = Self.ids + [.message(Scripted.info("Done.")), Scripted.affected(3), .returnStatus(2),
                                                    .outputParameters(["@total": "5"]), .outputParameters(["@total": nil, "@name": "a"]),
                                                    .transactionStatus(.inTransaction), .databaseChanged("shop")]
        events.forEach { collector.add($0) }
        let results = collector.finish()
        #expect(results == [Scripted.result(["id"], [["1"], ["2"]], types: [RelationalTestTypes.int]),
                            RelationalResult(rowsAffected: 3, summary: "(3 rows affected)")])
        #expect(collector.messages == [Scripted.info("Done.")] && collector.firstError == nil)
        #expect(collector.returnStatus == 2 && collector.outputParameters == ["@total": nil, "@name": "a"])
        #expect(collector.transactionStatus == .inTransaction && collector.database == "shop")
    }

    @Test("A result set whose end counts more rows than were sent is cut, and its truncated cells keep their places across batches: catches maxRows going unnoticed")
    func cutsAndTruncatedCells() {
        var collector = RelationalResultCollector(clock: nil)
        collector.add(.columns([RelationalColumn(name: "note", type: RelationalTestTypes.nvarchar)]))
        collector.add(.rows(RelationalRowBatch(rows: [["a"], ["b"]], truncatedCells: [RelationalCellIndex(row: 1, column: 0)])))
        collector.add(.rows(RelationalRowBatch(rows: [["c"]], truncatedCells: [RelationalCellIndex(row: 0, column: 0)])))
        collector.add(.resultEnded(rowCount: 10, summary: "(10 rows affected)"))
        let result = collector.finish()[0]
        #expect(result.isCut && result.rowsAffected == 10 && result.rows.count == 3)
        #expect(result.truncatedCells == [RelationalCellIndex(row: 1, column: 0), RelationalCellIndex(row: 2, column: 0)])
    }

    @Test("A result set the run leaves open is kept, counted by its rows, and a new one closes the last: catches rows lost when a server sends no end")
    func openResultSets() {
        var collector = RelationalResultCollector(clock: nil)
        collector.add(.columns([RelationalColumn(name: "a", type: RelationalTestTypes.int)]))
        collector.add(.rows(RelationalRowBatch(rows: [["1"]])))
        collector.add(.columns([RelationalColumn(name: "b", type: RelationalTestTypes.int)]))
        let results = collector.finish()
        #expect(results.map(\.columns.first?.name) == ["a", "b"] && results.map(\.rowsAffected) == [1, 0] && results.allSatisfy { !$0.isCut })
    }

    // MARK: Conveniences

    @Test("execute gathers the whole run, then throws its first error as a server error: catches a batch’s later results run but an error hidden")
    func executeThrowsFirstError() async throws {
        let session = ScriptedRelationalSession { _, _, _ in
            Self.ids + [.message(Scripted.error("Invalid object name 'nope'.", number: 208, line: 2))] + [Scripted.affected(1)]
        }
        let error = await #expect(throws: RelationalStatementError.self) { try await session.execute("SELECT 1", in: "shop") }
        #expect(error?.serverMessage.number == 208 && error?.serverMessage.line == 2 && error?.isTimeout == false)
        #expect(error?.errorDescription == "Invalid object name 'nope'.")
        #expect(session.calls.map(\.database) == ["shop"] && session.calls.map(\.isDedicated) == [false])
    }

    @Test("A run whose task is stopped between its events isn’t taken for one that ended: catches a change’s later statements, or a COMMIT, counted as made though nothing was sent")
    func executeIsStopped() async {
        let connection = ScriptedRelationalConnection(database: "shop") { _, _, _ in
            // Stopped just as the answer arrives.
            withUnsafeCurrentTask { $0?.cancel() }
            return [Scripted.affected(1)]
        }
        let task = Task { try await connection.execute("ALTER TABLE t ADD c INT") }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("execute returns every result, and its messages reach the message handler: catches PRINT output dropped")
    func executeResults() async throws {
        let connection = ScriptedRelationalConnection(database: "shop") { _, _, _ in [.message(Scripted.info("hello"))] + Self.ids }
        let heard = LockedValue<[String]>([])
        await connection.setMessageHandler { message in heard.withLock { $0.append(message.message) } }
        let results = try await connection.execute("PRINT 'hello'; SELECT id FROM t")
        #expect(results.map(\.rows) == [[["1"], ["2"]]] && heard.value == ["hello"])
        #expect(try await connection.query("SELECT id FROM t").rows.count == 2)
    }

    @Test("stream hands over the first result set’s rows in batches and returns its summary: catches a short last batch dropped, or a second result set mixed in")
    func streamBatches() async throws {
        let rows: [RelationalRow] = (1...5).map { [String($0)] }
        let connection = ScriptedRelationalConnection(database: "shop") { _, _, _ in
            Scripted.resultSet(["id"], rows, summary: "(5 rows affected)") + Scripted.resultSet(["other"], [["x"]])
        }
        let columns = LockedValue<[String]>([])
        let batches = LockedValue<[[RelationalRow]]>([])
        let summary = try await connection.stream("SELECT id FROM t", parameters: [], batchSize: 2,
                                                  columns: { list in columns.withLock { $0 += list.map(\.name) } },
                                                  rows: { batch in batches.withLock { $0.append(batch) } })
        #expect(summary == "(5 rows affected)" && columns.value == ["id"])
        #expect(batches.value == [[["1"], ["2"]], [["3"], ["4"]], [["5"]]])
    }

    @Test("A stream whose task is stopped between its events isn’t taken for one that ended: catches an export or a script cut short that looks whole")
    func streamIsStopped() async {
        // Stopped once the columns and the first two rows have come.
        let connection = ScriptedRelationalConnection(database: "shop", cancelsAfter: 2) { _, _, _ in
            Self.ids.prefix(2) + [.rows(RelationalRowBatch(rows: [["3"]])), .resultEnded(rowCount: 3, summary: "(3 rows affected)")]
        }
        let rows = LockedValue<[RelationalRow]>([])
        let task = Task {
            try await connection.stream("SELECT id FROM t", parameters: [], batchSize: 2, columns: { _ in }, rows: { batch in rows.withLock { $0 += batch } })
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(rows.value == [["1"], ["2"]])
    }

    @Test("stream ends with the server’s error: catches an export that finishes quietly after a failed query")
    func streamError() async throws {
        let connection = ScriptedRelationalConnection(database: "shop") { _, _, _ in [.message(Scripted.error("Conversion failed."))] }
        await #expect(throws: RelationalStatementError.self) {
            _ = try await connection.stream("SELECT x", parameters: [], batchSize: 10, columns: { _ in }, rows: { _ in })
        }
    }

    @Test("A session’s pooled run streams the connection’s events, and a lost connection ends it with the error: catches events swallowed by the pool")
    func sessionRun() async throws {
        let session = ScriptedRelationalSession { sql, _, _ in
            guard sql != "fail" else { throw DatabaseError.connection(message: "The connection was lost.") }
            return [.databaseChanged("shop")] + Self.ids
        }
        var events: [RelationalEvent] = []
        for try await event in session.run("USE shop; SELECT id FROM t", parameters: [], in: "master", options: RelationalExecuteOptions()) {
            events.append(event)
        }
        #expect(events == [.databaseChanged("shop")] + Self.ids)
        await #expect(throws: DatabaseError.self) {
            for try await _ in session.run("fail", parameters: [], in: "master", options: RelationalExecuteOptions()) {}
        }
    }

    @Test("The scripted connection applies maxRows and maxValueLength as a client does: catches tests that would pass against a fake no client matches")
    func scriptedOptions() async throws {
        let connection = ScriptedRelationalConnection(database: "shop") { _, _, _ in
            Scripted.resultSet(["note"], [["abcdef"], ["ab"], ["xyz"]], summary: "(3 rows affected)")
        }
        let results = try await connection.execute("SELECT note FROM t", parameters: [], options: RelationalExecuteOptions(maxRows: 2, maxValueLength: 3))
        #expect(results[0].rows == [["abc"], ["ab"]] && results[0].isCut && results[0].rowsAffected == 3)
        #expect(results[0].truncatedCells == [RelationalCellIndex(row: 0, column: 0)])
    }

    @Test("Transaction events change the connection’s status, and a closed connection refuses runs: catches a console that thinks a transaction is still open")
    func scriptedState() async throws {
        let connection = ScriptedRelationalConnection(database: "shop") { sql, _, _ in
            [.transactionStatus(sql == "BEGIN TRANSACTION" ? .inTransaction : .idle)]
        }
        _ = try await connection.execute("BEGIN TRANSACTION")
        #expect(await connection.transactionStatus == .inTransaction)
        _ = try await connection.execute("COMMIT")
        #expect(await connection.transactionStatus == .idle)
        await connection.close()
        await #expect(throws: DatabaseError.self) { try await connection.execute("SELECT 1") }
    }
}
