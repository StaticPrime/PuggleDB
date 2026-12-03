import Foundation
import Testing
@testable import PuggleDBKit

/// Scripts run a batch at a time through any relational connection: `GO` batches and repeats, errors at the script’s
/// line, one transaction, read-only refusals, and files read a little at a time.
@Suite("Relational scripts", .timeLimit(.minutes(1)))
struct RelationalScriptRunnerTests {
    /// A session that answers PRINT with its message, RAISERROR with an error on the batch’s second line, and anything
    /// else with a count.
    private static func session(isReadOnly: Bool = false, respond: @escaping @Sendable (String) throws -> [RelationalEvent]? = { _ in nil }) -> ScriptedRelationalSession {
        RelationalTransferTest.session(isReadOnly: isReadOnly) { sql, _ in
            if let events = try respond(sql) { return events }
            if sql.contains("RAISERROR") { return [.message(Scripted.error("Boom.", line: 2))] }
            if sql.hasPrefix("PRINT") { return [.message(Scripted.info("Hello"))] }
            if sql.hasPrefix("SELECT") { return Scripted.resultSet(["n"], [["1"], ["2"]], summary: "") }
            return nil
        }
    }

    private static func run(_ script: String, options: RelationalScriptRunner.Options = .init(), session: ScriptedRelationalSession = session())
        async throws -> (report: TransferReport, batches: [RelationalScriptRunner.BatchResult], session: ScriptedRelationalSession) {
        let batches = LockedValue<[RelationalScriptRunner.BatchResult]>([])
        let report = try await RelationalScriptRunner(script: .text(script), database: "", options: options)
            .run(session: session, batch: { result in batches.withLock { $0.append(result) } })
        return (report, batches.value, session)
    }

    @Test("A script runs batch by batch, GO n running one n times, each with what its statements did: catches a script sent whole or a repeat run once")
    func batches() async throws {
        let (report, batches, session) = try await Self.run("PRINT 'hi'\nGO\nSELECT 1\nGO 3\nUPDATE t SET a = 1\n")
        #expect(session.sentSQL == ["PRINT 'hi'\n", "SELECT 1\n", "SELECT 1\n", "SELECT 1\n", "UPDATE t SET a = 1\n"])
        #expect(batches.map(\.line) == [1, 3, 3, 3, 5] && batches.map(\.repetition) == [1, 1, 2, 3, 1])
        #expect(batches.map(\.summary) == ["done", "(2 rows)", "(2 rows)", "(2 rows)", "(1 row affected)"])
        #expect(batches[0].messages.map(\.message) == ["Hello"])
        #expect(report.documents == 5 && report.failed == 0 && session.calls.allSatisfy { $0.isDedicated && $0.database == "shop" })
    }

    @Test("An error is reported at the script’s line, and the script stops there or goes on as asked: catches errors pointing at the batch’s first line, or a script that ignores Stop on Error")
    func errors() async throws {
        let script = "SELECT 1\nGO\nSELECT 2\nRAISERROR('x', 16, 1)\nGO\nSELECT 3\n"
        let (stopped, batches, _) = try await Self.run(script)
        #expect(stopped.issues == [TransferIssue(location: "line 4", message: "Boom.")] && batches.count == 2 && batches[1].errorLine == 4)
        let (going, all, _) = try await Self.run(script, options: .init(stopsOnError: false))
        #expect(going.documents == 2 && going.failed == 1 && all.count == 3)
    }

    @Test("A script whose task is cancelled while a batch runs isn’t reported as run: catches its last batch counted as done though it was cut short")
    func cancelled() async {
        let session = Self.session { sql in
            // Cancelled just as the last batch’s answer arrives.
            if sql.hasPrefix("UPDATE") { withUnsafeCurrentTask { $0?.cancel() } }
            return nil
        }
        let script = Task { try await Self.run("SELECT 1\nGO\nUPDATE t SET a = 1\n", session: session) }
        await #expect(throws: CancellationError.self) { _ = try await script.value }
    }

    @Test("An error from inside a procedure points at the batch, and one that gives a character points at its line: catches a line number from somewhere else")
    func errorLines() {
        let batch = RelationalBatch(text: "SELECT 1\nEXEC p\n", range: NSRange(location: 0, length: 0), startLine: 10)
        #expect(RelationalScriptRunning.line(of: RelationalMessage(severity: .error, message: "x", line: 7, procedure: "p"), in: batch) == 10)
        #expect(RelationalScriptRunning.line(of: RelationalMessage(severity: .error, message: "x", line: 2), in: batch) == 11)
        #expect(RelationalScriptRunning.line(of: RelationalMessage(severity: .error, message: "x", position: 12), in: batch) == 11)
        #expect(RelationalScriptRunning.text(of: RelationalMessage(severity: .error, message: "Bad.", detail: "More.", hint: "Try.")) == "Bad.\nMore.\nHint: Try.")
    }

    @Test("In one transaction, a failure rolls everything back when the script stops, and a failure the server ends the transaction for stops it: catches half a script kept")
    func singleTransaction() async throws {
        let (_, _, committed) = try await Self.run("SELECT 1\nGO\nSELECT 2\n", options: .init(singleTransaction: true))
        #expect(committed.sentSQL.first == "BEGIN TRANSACTION" && committed.sentSQL.last == "COMMIT TRANSACTION")
        let (_, _, rolledBack) = try await Self.run("SELECT 1\nGO\nRAISERROR\n", options: .init(singleTransaction: true))
        #expect(rolledBack.sentSQL.last == "ROLLBACK TRANSACTION")
        let ending = Self.session { sql in
            sql.contains("DEADLOCK") ? [.message(Scripted.error("Chosen as the deadlock victim.", number: 1205, level: 13)), .transactionStatus(.idle)] : nil
        }
        let (report, batches, session) = try await Self.run("SELECT 1\nGO\nDEADLOCK\nGO\nSELECT 3\n", options: .init(stopsOnError: false, singleTransaction: true), session: ending)
        #expect(batches.map(\.endedTransaction) == [false, true] && !session.sentSQL.contains("SELECT 3\n"))
        #expect(report.issues.map(\.message) == ["Chosen as the deadlock victim.", "The server ended the script’s transaction here, so nothing before it was kept."])
        #expect(!session.sentSQL.contains("ROLLBACK TRANSACTION") && !session.sentSQL.contains("COMMIT TRANSACTION"))
    }

    @Test("A read-only connection refuses a batch that changes data without sending it: catches a write slipping through a script")
    func readOnly() async throws {
        let (report, batches, session) = try await Self.run("SELECT 1\nGO\nDELETE FROM t\n", options: .init(stopsOnError: false), session: Self.session(isReadOnly: true))
        #expect(session.sentSQL == ["SELECT 1\n"] && batches[1].error == "This connection is read-only, so it can’t run DELETE." && report.failed == 1)
    }

    @Test("A file is read a little at a time with batches, lines and characters cut across reads put back together: catches a dump restored with wrong lines or broken text")
    func fileInChunks() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let script = "PRINT 'é one'\nGO\nSELECT 2\nSELECT 3\nGO 2\n-- ünïcode ✓\nRAISERROR\n"
            let file = try RelationalTransferTest.file("s.sql", script, in: folder)
            let session = Self.session()
            let batches = LockedValue<[RelationalScriptRunner.BatchResult]>([])
            for size in [1, 5, 7, 64] {
                batches.set([])
                let connection = try await session.openConnection(to: "shop")
                var running = RelationalScriptRunning(options: .init(stopsOnError: false), connection: connection, dialect: session.dialect, isReadOnly: false,
                                                      stop: TransferStopSignal(), batch: { result in batches.withLock { $0.append(result) } }, progress: { _ in })
                let report = try await running.run(.file(file), chunkSize: size)
                #expect(batches.value.map(\.line) == [1, 3, 3, 6], "chunks of \(size)")
                #expect(report.issues == [TransferIssue(location: "line 7", message: "Boom.")], "chunks of \(size)")
            }
            #expect(session.sentSQL.contains("PRINT 'é one'\n") && session.sentSQL.contains("-- ünïcode ✓\nRAISERROR\n"))
        }
    }

    @Test("A script that can’t be split fails with the dialect’s sentence, a timeout fails its batch, and a lost connection ends the run: catches scripts that hang or crash on bad input")
    func failures() async throws {
        await #expect(throws: TransferError.self) { _ = try await Self.run("SELECT 1\nGO x\n") }
        let slow = Self.session { sql in
            if sql.contains("WAITFOR") { throw RelationalStatementError(Scripted.error("The statement ran out of time."), isTimeout: true) }
            if sql.contains("LOST") { throw DatabaseError.connection(message: "The connection was lost.") }
            return nil
        }
        let (report, _, _) = try await Self.run("WAITFOR DELAY '1:00'\nGO\nSELECT 1\n", options: .init(stopsOnError: false), session: slow)
        #expect(report.failed == 1 && report.documents == 1 && report.issues.first?.message == "The statement ran out of time.")
        await #expect(throws: DatabaseError.self) { _ = try await Self.run("LOST\n", session: slow) }
    }

    @Test("Stop ends the script before its next batch, keeping what ran: catches a stop that waits for the end")
    func stop() async throws {
        let stop = TransferStopSignal()
        let session = Self.session { sql in
            if sql.hasPrefix("SELECT 1") { stop.stop() }
            return nil
        }
        let report = try await RelationalScriptRunner(script: .text("SELECT 1\nGO\nSELECT 2\n"), database: "archive").run(session: session, stop: stop)
        #expect(report.wasStopped && report.documents == 1 && session.sentSQL == ["SELECT 1\n"] && session.calls.first?.database == "archive")
    }

    @Test("Bytes cut in the middle of a UTF-8 character wait for the rest: catches text broken at a read’s edge")
    func completePrefix() {
        let bytes = Array("aé✓".utf8)
        #expect(RelationalBatchReader.completePrefix(bytes) == bytes.count)
        #expect(RelationalBatchReader.completePrefix(Array(bytes.dropLast())) == 3)
        #expect(RelationalBatchReader.completePrefix(Array(bytes.prefix(2))) == 1)
        #expect(RelationalBatchReader.completePrefix([]) == 0)
    }
}

/// Dumps of a database, schemas or tables through the kind’s Generate Scripts.
@Suite("Relational dumps", .timeLimit(.minutes(1)))
struct RelationalDumpTests {
    private static func dialect() -> TransferTestDialect {
        let dialect = TransferTestDialect()
        dialect.tables.add(RelationalTransferTest.ordersTable())
        dialect.tables.add(RelationalTransferTest.customersTable())
        let sales = RelationalObjectRef(database: "shop", schema: "sales", name: "totals")
        dialect.tables.add(RelationalTableDetails(object: RelationalObject(ref: sales, kind: .view), columns: []))
        let history = RelationalObjectRef(database: "shop", schema: "dbo", name: "orders_history")
        dialect.tables.add(RelationalTableDetails(object: RelationalObject(ref: history, kind: .table, traits: .historyTable), columns: []))
        dialect.tables.setSchemas([RelationalSchema(name: "dbo"), RelationalSchema(name: "sales"), RelationalSchema(name: "sys", isSystem: true)], in: "shop")
        dialect.tables.setRoutines([RelationalRoutine(database: "shop", schema: "sales", name: "report", kind: .procedure)], in: "shop")
        return dialect
    }

    @Test("A database’s dump scripts its schemas, tables, views and routines but not the system’s or history tables, into the file: catches a dump that misses objects or holds the server’s own")
    func database() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = Self.dialect()
            let file = folder.appendingPathComponent("shop.sql")
            let options = RelationalScriptOptions(checkExistence: true, data: .schemaAndData)
            let report = try await RelationalDumpJob(scope: .database("shop"), options: options, file: file).run(session: RelationalTransferTest.session(dialect: dialect))
            #expect(dialect.scripting.lastTargets == [
                .schema(database: "shop", name: "dbo"), .object(RelationalTransferTest.customers, .table), .object(RelationalTransferTest.orders, .table),
                .schema(database: "shop", name: "sales"), .object(RelationalObjectRef(database: "shop", schema: "sales", name: "totals"), .view),
                .routine(RelationalRoutine(database: "shop", schema: "sales", name: "report", kind: .procedure)),
            ])
            #expect(dialect.scripting.lastOptions == options)
            #expect(try String(contentsOf: file, encoding: .utf8) == dialect.scripting.output && report.output == file && report.documents == 6)
        }
    }

    @Test("Schemas and chosen objects dump as themselves, each object as the kind it is: catches a view scripted as a table")
    func scopes() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = Self.dialect()
            let file = folder.appendingPathComponent("d.sql")
            _ = try await RelationalDumpJob(scope: .schemas(database: "shop", ["sales"]), file: file).run(session: RelationalTransferTest.session(dialect: dialect))
            #expect(dialect.scripting.lastTargets.count == 3)
            let view = RelationalObjectRef(database: "shop", schema: "sales", name: "totals")
            _ = try await RelationalDumpJob(scope: .objects([view, RelationalTransferTest.orders, view]), file: file).run(session: RelationalTransferTest.session(dialect: dialect))
            #expect(dialect.scripting.lastTargets == [.object(view, .view), .object(RelationalTransferTest.orders, .table)])
        }
    }

    @Test("A scope with nothing in it fails with a sentence, and a stop while scripting writes nothing: catches an empty or half-written dump")
    func emptyAndStopped() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let file = folder.appendingPathComponent("d.sql")
            await #expect(throws: TransferError.self) {
                _ = try await RelationalDumpJob(scope: .database("empty"), file: file).run(session: RelationalTransferTest.session(dialect: Self.dialect()))
            }
            let dialect = Self.dialect()
            dialect.scripting.delay = .seconds(30)
            let stop = TransferStopSignal()
            stop.stop()
            let report = try await RelationalDumpJob(scope: .database("shop"), file: file).run(session: RelationalTransferTest.session(dialect: dialect), stop: stop)
            #expect(report.wasStopped && !FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test("A dump writes the script as the dialect hands it over, a piece at a time, ending with a line break, and a stop part way leaves no file: catches a dump held whole in memory")
    func streams() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let dialect = Self.dialect()
            dialect.scripting.pieces = ["CREATE TABLE a (id int)\nGO\n", "INSERT INTO a VALUES (1);", "\nGO"]
            let file = folder.appendingPathComponent("pieces.sql")
            _ = try await RelationalDumpJob(scope: .database("shop"), file: file).run(session: RelationalTransferTest.session(dialect: dialect))
            #expect(try String(contentsOf: file, encoding: .utf8) == "CREATE TABLE a (id int)\nGO\nINSERT INTO a VALUES (1);\nGO\n")
            #expect(dialect.scripting.streamed == 3)
            let stopping = Self.dialect()
            stopping.scripting.pieces = ["CREATE TABLE a (id int)\nGO\n", nil, "more"]
            stopping.scripting.delay = .seconds(30)
            let stop = TransferStopSignal()
            let later = folder.appendingPathComponent("stopped.sql")
            let session = RelationalTransferTest.session(dialect: stopping)
            let run = Task { try await RelationalDumpJob(scope: .database("shop"), file: later).run(session: session, stop: stop) }
            while stopping.scripting.streamed == 0 { try await Task.sleep(for: .milliseconds(10)) }
            stop.stop()
            #expect(try await run.value.wasStopped && !FileManager.default.fileExists(atPath: later.path))
        }
    }
}
