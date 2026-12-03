import Foundation
import Testing
@testable import PuggleDBKit

/// Running a script on MySQL statement by statement: DELIMITER blocks, the first failure and what ran before it, the
/// packet limit, read-only connections, stops, files read a piece at a time, and the script task.
@Suite("MySQL script restore", .timeLimit(.minutes(1)))
struct MySQLScriptRestoreTests {
    static let script = """
        CREATE TABLE t (a int);
        INSERT INTO t VALUES (1);
        DELIMITER ;;
        CREATE PROCEDURE p()
        BEGIN
          INSERT INTO t VALUES (2);
          SELECT 'a;b';
        END;;
        DELIMITER ;
        CALL p();
        """

    /// A session whose statements succeed unless they hold "fail" (an error) or are refused by size.
    static func session(isReadOnly: Bool = false, maxPacket: Int = 64 << 20) -> ScriptedMySQLTransferSession {
        ScriptedMySQLTransferSession(isReadOnly: isReadOnly) { sql, _, _ in
            if sql.hasPrefix("SELECT @@max_allowed_packet") { return Scripted.resultSet(["@@max_allowed_packet", "@@innodb_rollback_on_timeout"], [[String(maxPacket), "0"]]) }
            if sql.contains("fail") { return [.message(MySQLTransferTest.error("Table 'shop.fail' doesn't exist", number: 1146, state: "42S02"))] }
            return [Scripted.affected(1)]
        }
    }

    /// The statements a session’s restore sent, without its own question about the packet limit.
    static func sent(_ session: ScriptedMySQLTransferSession) -> [String] {
        session.dedicatedSQL.filter { !$0.hasPrefix("SELECT @@") }
    }

    @Test("A script runs statement by statement, a DELIMITER block as one statement without its delimiter, and says all of it ran: catches a procedure split at its semicolons or a DELIMITER line sent to the server")
    func runsStatements() async throws {
        let session = Self.session()
        let lines = LockedValue<[Int]>([])
        let outcome = try await MySQLScriptRestore(script: .text(Self.script), database: "shop").run(session: session, statement: { result in
            lines.withLock { $0.append(result.line) }
        })
        #expect(Self.sent(session) == ["CREATE TABLE t (a int)", "INSERT INTO t VALUES (1)",
                                       "CREATE PROCEDURE p()\nBEGIN\n  INSERT INTO t VALUES (2);\n  SELECT 'a;b';\nEND", "CALL p()"])
        #expect(lines.value == [1, 2, 4, 10])
        #expect(outcome.applied == 4 && outcome.failed == 0 && outcome.firstFailure == nil && outcome.summary == "All 4 statements ran.")
        #expect(session.connections.first?.connection.database == "shop" && session.connections.first?.connection.isClosed == true)
    }

    @Test("A failure stops the script and says what ran before it, with the failing line: catches a restore that stops without saying how far it got")
    func stopsAtFirstFailure() async throws {
        let session = Self.session()
        let text = "CREATE TABLE a (x int);\nCREATE TABLE b (x int);\nINSERT INTO fail VALUES (1);\nCREATE TABLE c (x int);\n"
        let outcome = try await MySQLScriptRestore(script: .text(text), database: "shop").run(session: session)
        #expect(Self.sent(session) == ["CREATE TABLE a (x int)", "CREATE TABLE b (x int)", "INSERT INTO fail VALUES (1)"])
        #expect(outcome.firstFailure == MySQLScriptRestore.Failure(line: 3, message: "Table 'shop.fail' doesn't exist"))
        #expect(outcome.summary == "Stopped at line 3: Table 'shop.fail' doesn't exist. The 2 statements before it were applied, and the rest of the script wasn’t run.")
        #expect(outcome.report.issues == [TransferIssue(location: "line 3", message: "Table 'shop.fail' doesn't exist")])
        let first = try await MySQLScriptRestore(script: .text("INSERT INTO fail VALUES (1);"), database: "shop").run(session: Self.session())
        #expect(first.summary == "Stopped at line 1: Table 'shop.fail' doesn't exist. Nothing before it ran, and the rest of the script wasn’t run.")
    }

    @Test("A script in one transaction starts it again after a structure change commits it, so a later failure rolls back only what came after, and says so: catches statements run one by one after a CREATE, or a failure said to keep nothing")
    func singleTransaction() async throws {
        let session = Self.session()
        let text = "CREATE TABLE a (x int);\nINSERT INTO a VALUES (1);\nINSERT INTO fail VALUES (1);\n"
        let outcome = try await MySQLScriptRestore(script: .text(text), database: "shop", options: MySQLScriptRestore.Options(singleTransaction: true)).run(session: session)
        #expect(Self.sent(session) == ["START TRANSACTION", "CREATE TABLE a (x int)", "START TRANSACTION", "INSERT INTO a VALUES (1)", "INSERT INTO fail VALUES (1)", "ROLLBACK"])
        #expect(outcome.report.issues == [TransferIssue(location: "line 3", message: "Table 'shop.fail' doesn't exist")])
        #expect(outcome.summary == "Stopped at line 3: Table 'shop.fail' doesn't exist. The script’s transaction was rolled back; what MySQL committed before it stays "
            + "(each structure change commits what came before it).")
        let fine = Self.session()
        _ = try await MySQLScriptRestore(script: .text("CREATE TABLE a (x int);\nINSERT INTO a VALUES (1);\n"), database: "shop",
                                         options: MySQLScriptRestore.Options(singleTransaction: true)).run(session: fine)
        #expect(Self.sent(fine).suffix(2) == ["INSERT INTO a VALUES (1)", "COMMIT"])
    }

    @Test("A script in one transaction that goes on after failures stops when the server ends its transaction (a deadlock), whether or not the connection says so, and counts and says what was undone; its task fails: catches undone statements reported as applied, and the rest run outside the transaction")
    func deadlockInTransaction() async throws {
        let refusal = RelationalEvent.message(MySQLTransferTest.error("Deadlock found when trying to get lock; try restarting transaction", number: 1213, state: "40001"))
        for events in [[refusal], [refusal, .transactionStatus(.idle)]] {
            let text = "INSERT INTO a VALUES (1);\nCREATE TABLE b (x int);\nINSERT INTO b VALUES (1);\nINSERT INTO b VALUES (2);\nUPDATE locked SET x = 1;\nINSERT INTO b VALUES (3);\n"
            let options = MySQLScriptRestore.Options(stopsOnError: false, singleTransaction: true)
            let session = Self.deadlocking(events)
            let outcome = try await MySQLScriptRestore(script: .text(text), database: "shop", options: options).run(session: session)
            #expect(session.dedicatedSQL.last == "UPDATE locked SET x = 1", "\(session.dedicatedSQL)")
            // The structure change committed what came before it; the two statements after it were undone.
            #expect(outcome.applied == 2 && outcome.failed == 1 && outcome.report.documents == 2 && outcome.undone == 2)
            #expect(outcome.summary == "Stopped at line 5: Deadlock found when trying to get lock; try restarting transaction. The server ended the script’s transaction there, "
                + "so the 2 statements since the last structure change were undone, and the rest of the script wasn’t run.", "\(outcome.summary)")
            let runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { _ in Self.deadlocking(events) }, calendar: TaskTest.newYork,
                                    now: { TaskTest.runTime })
            let task = RelationalScriptTask(connectionID: TaskTest.id("aurora"), database: "shop", script: .text(text), stopsOnError: false, singleTransaction: true)
            let run = await runner.run(TaskDefinition(name: "Nightly", job: .relationalScript(task)), scheduled: true)
            #expect(run.failure == outcome.summary && run.documents == 2, "\(String(describing: run.outcome))")
        }
    }

    /// A session where statements on `locked` deadlock.
    private static func deadlocking(_ events: [RelationalEvent]) -> ScriptedMySQLTransferSession {
        ScriptedMySQLTransferSession { sql, _, _ in
            if sql.hasPrefix("SELECT @@max_allowed_packet") { return Scripted.resultSet(["@@max_allowed_packet", "@@innodb_rollback_on_timeout"], [[String(64 << 20), "0"]]) }
            return sql.contains("locked") ? events : [Scripted.affected(1)]
        }
    }

    @Test("Going on after failures runs the rest and counts them, naming the first: catches failures hidden by the statements after them")
    func goesOn() async throws {
        let text = "SELECT 1;\nINSERT INTO fail VALUES (1);\nSELECT 2;\nDELETE FROM fail;\n"
        let outcome = try await MySQLScriptRestore(script: .text(text), database: "shop", options: MySQLScriptRestore.Options(stopsOnError: false)).run(session: Self.session())
        #expect(outcome.applied == 2 && outcome.failed == 2)
        #expect(outcome.summary == "2 statements ran and 2 failed, the first at line 2: Table 'shop.fail' doesn't exist.")
    }

    @Test("A statement bigger than max_allowed_packet isn’t sent and fails with a sentence, and the connection goes on: catches a restore whose connection the server drops")
    func packetLimit() async throws {
        let session = Self.session(maxPacket: 100)
        let big = "INSERT INTO t VALUES ('" + String(repeating: "x", count: 200) + "')"
        let outcome = try await MySQLScriptRestore(script: .text("SELECT 1;\n\(big);\nSELECT 2;\n"), database: "shop",
                                                   options: MySQLScriptRestore.Options(stopsOnError: false)).run(session: session)
        #expect(Self.sent(session) == ["SELECT 1", "SELECT 2"])
        #expect(outcome.applied == 2 && outcome.failed == 1)
        #expect(outcome.firstFailure?.message == "This statement is 0.2 KB, more than the server takes in one (max_allowed_packet is 0.1 KB), so it wasn’t sent. "
            + "Split the statement, or let the server take bigger ones. An administrator can raise max_allowed_packet with SET PERSIST max_allowed_packet = "
            + "1073741824 (1 GB, the most it takes).")
    }

    @Test("A read-only connection refuses a write with the dialect’s sentence and never sends it: catches a restore that changes a read-only connection’s data")
    func readOnly() async throws {
        let session = Self.session(isReadOnly: true)
        let outcome = try await MySQLScriptRestore(script: .text("SELECT 1;\nDROP TABLE t;\n"), database: "shop").run(session: session)
        #expect(Self.sent(session) == ["SELECT 1"])
        #expect(outcome.firstFailure == MySQLScriptRestore.Failure(line: 2, message: "This connection is read-only, so it can’t run DROP."))
    }

    @Test("A stop ends the script before its next statement and says how far it got: catches a stop that runs on, or one reported as a failure")
    func stop() async throws {
        let stop = TransferStopSignal()
        let outcome = try await MySQLScriptRestore(script: .text("SELECT 1;\nSELECT 2;\nSELECT 3;\n"), database: "shop").run(session: Self.session(), stop: stop, statement: { result in
            if result.line == 2 { stop.stop() }
        })
        #expect(outcome.applied == 2 && outcome.wasStopped && outcome.summary == "Stopped after 2 statements, as asked; the rest of the script wasn’t run.")
    }

    @Test("A file read a few bytes at a time splits as it would whole, a DELIMITER block cut anywhere kept whole and every line where it was: catches a routine split when a read ends inside it")
    func filesInPieces() throws {
        let dialect = MySQLTransferTestDialect()
        let text = "SELECT 1;\n" + Self.script + "\nDELIMITER //\nCREATE TRIGGER x BEFORE INSERT ON t FOR EACH ROW BEGIN SET @a = 1; SET @b = 2; END//\nDELIMITER ;\nSELECT 'last';\n"
        let whole = try dialect.batches(in: text).map { [$0.text, String($0.startLine)] }
        for size in [3, 7, 16, 41] {
            var reader = RelationalBatchReader(source: MemoryChunkSource(Array(text.utf8), chunkSize: size), dialect: dialect, readSize: size)
            var pieces: [[String]] = []
            while let batch = try reader.next() { pieces.append([batch.text, String(batch.startLine)]) }
            #expect(pieces == whole, "read \(size) bytes at a time")
        }
    }

    @Test("A script task on an Aurora MySQL connection keeps each statement’s outcome as its output, and fails at the first error saying what ran before it: catches a scheduled restore that fails without saying how far it got")
    func scriptTask() async throws {
        let session = Self.session()
        let runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { _ in session }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
        let task = RelationalScriptTask(connectionID: TaskTest.id("aurora"), database: "shop", script: .text("CREATE TABLE a (x int);\nINSERT INTO fail VALUES (1);\nSELECT 1;\n"))
        let run = await runner.run(TaskDefinition(name: "Nightly", job: .relationalScript(task)), scheduled: true)
        #expect(run.output == "Line 1: (1 row affected)\nLine 2: failed: Table 'shop.fail' doesn't exist")
        #expect(run.failure == "Stopped at line 2: Table 'shop.fail' doesn't exist. The statement before it was applied, and the rest of the script wasn’t run.")
        #expect(run.documents == 1 && run.failed == 1)
    }
}
