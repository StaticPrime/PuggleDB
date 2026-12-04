import Foundation
import Testing
@testable import PuggleDBKit

/// Reading scripts a statement at a time, as bytes arrive, and running them on a connection.
@Suite("PostgreSQL scripts")
struct PGScriptRunnerTests {
    /// What a script holds, as text: "12: SELECT 1;" for a statement on line 12, "copy 3: COPY …" then its data,
    /// "command 5: \connect shop". Read a few bytes at a time, so every piece crosses chunk boundaries.
    private func read(_ script: String, chunkSize: Int = 3) throws -> [String] {
        var reader = PGScriptReader(MemoryChunkSource(Array(script.utf8), chunkSize: chunkSize))
        var items: [String] = []
        while let item = try reader.next() {
            switch item {
            case .statement(let text, let line): items.append("\(line): \(text)")
            case .command(let text, let line): items.append("command \(line): \(text)")
            case .copyFromStdin(let text, let line):
                items.append("copy \(line): \(text)")
                var data: [UInt8] = []
                while let chunk = try reader.copyData(maxBytes: 4) { data += chunk }
                items.append("data: " + String(decoding: data, as: UTF8.self))
            }
        }
        return items
    }

    @Test("Statements end at semicolons outside strings, names, comments and dollar quotes: catches a script cut inside a function body or a string")
    func splitting() throws {
        let script = """
            -- A comment before anything
            SELECT 'a;b', "c;d", E'it\\'s;' FROM t; /* block ; /* nested ; */ still */
            CREATE FUNCTION f() RETURNS int AS $body$ SELECT 1; $body$ LANGUAGE sql;
            SELECT $$x;$$, $1, a$b FROM u
            ;
            SELECT 1 -- trailing ; comment
            ;
            INSERT INTO t VALUES (1); INSERT INTO t VALUES (2);
            SELECT 'unterminated
            """
        #expect(try read(script) == [
            "2: SELECT 'a;b', \"c;d\", E'it\\'s;' FROM t;",
            "3: CREATE FUNCTION f() RETURNS int AS $body$ SELECT 1; $body$ LANGUAGE sql;",
            "4: SELECT $$x;$$, $1, a$b FROM u\n;",
            "6: SELECT 1 -- trailing ; comment\n;",
            "8: INSERT INTO t VALUES (1);",
            "8: INSERT INTO t VALUES (2);",
            "9: SELECT 'unterminated",
        ])
        // Every chunk size gives the same statements.
        for size in [1, 2, 5, 64, 4096] { #expect(try read(script, chunkSize: size) == read(script)) }
    }

    @Test("Parentheses and BEGIN ATOMIC bodies keep their semicolons, and a parameter named begin doesn't count: catches a rule or SQL-standard function body split apart")
    func atomicBodies() throws {
        let script = """
            CREATE RULE r AS ON INSERT TO t DO ALSO (INSERT INTO a VALUES (1); INSERT INTO b VALUES (2));
            CREATE OR REPLACE FUNCTION g(begin int) RETURNS int LANGUAGE sql
            BEGIN ATOMIC
              SELECT CASE WHEN 1 > 0 THEN 1 ELSE 2 END;
              SELECT 3;
            END;
            CREATE PROCEDURE p() LANGUAGE sql AS 'SELECT 1';
            BEGIN;
            SELECT 4;
            END;
            """
        let items = try read(script)
        #expect(items.count == 6)
        #expect(items[0].hasPrefix("1: CREATE RULE r") && items[0].hasSuffix("VALUES (2));"))
        #expect(items[1].hasPrefix("2: CREATE OR REPLACE FUNCTION g(begin int)") && items[1].hasSuffix("SELECT 3;\nEND;"))
        #expect(items[2] == "7: CREATE PROCEDURE p() LANGUAGE sql AS 'SELECT 1';")
        #expect(Array(items[3...]) == ["8: BEGIN;", "9: SELECT 4;", "10: END;"])
    }

    @Test("Backslash commands are their own items, and \\g in a statement ends it: catches a command sent to the server")
    func commands() throws {
        let script = "\\connect shop\nSELECT 1\n\\g\n\\set ON_ERROR_STOP on\nSELECT 2 \\pset x\n, 3;\n"
        #expect(try read(script) == [
            "command 1: \\connect shop",
            "2: SELECT 1",
            "command 4: \\set ON_ERROR_STOP on",
            "command 5: \\pset x",
            "5: SELECT 2 \n, 3;",
        ])
    }

    @Test("A COPY FROM stdin's data runs to its \\. line, a chunk at a time, whatever its lines end with: catches copy data read as SQL")
    func copyData() throws {
        let script = "COPY t (a, b) FROM stdin;\n1\tx;y\n2\t\\N\r\n\\.\nSELECT 1;\ncopy u from STDIN with (format csv); SELECT 2;\n\"a\nb\",c\n"
        #expect(try read(script) == [
            "copy 1: COPY t (a, b) FROM stdin;",
            "data: 1\tx;y\n2\t\\N\r\n",
            "5: SELECT 1;",
            "copy 6: copy u from STDIN with (format csv);",
            // The data runs to the end of the script; the statement after the COPY on its line is read after it.
            "data: \"a\nb\",c\n",
            "6: SELECT 2;",
        ])
        // COPY TO STDOUT and COPY from a file aren't data blocks.
        #expect(try read("COPY (SELECT 1) TO STDOUT;\nCOPY t FROM '/tmp/x';\n") == ["1: COPY (SELECT 1) TO STDOUT;", "2: COPY t FROM '/tmp/x';"])
    }

    @Test("With standard_conforming_strings off, backslashes escape quotes in every string: catches a statement split at an escaped quote")
    func backslashStrings() throws {
        let script = "SELECT 'a\\';\nSET standard_conforming_strings = off;\nSELECT 'c\\';d';\nSET standard_conforming_strings TO 'on';\nSELECT 'e\\';\n"
        #expect(try read(script) == [
            "1: SELECT 'a\\';",
            "2: SET standard_conforming_strings = off;",
            "3: SELECT 'c\\';d';",
            "4: SET standard_conforming_strings TO 'on';",
            "5: SELECT 'e\\';",
        ])
    }

    @Test("The setting's name quoted, in any case, turns backslash escapes off and on as the bare name does: catches a statement split at an escaped quote after SET \"standard_conforming_strings\" = off")
    func quotedSettingName() throws {
        let script = "SET \"standard_conforming_strings\" = off;\nSELECT 'c\\';d';\nSET SESSION \"STANDARD_CONFORMING_STRINGS\" TO \"on\";\nSELECT 'e\\';\n"
            + "SET LOCAL /* strings */ \"Standard_Conforming_Strings\" = 'off';\nSELECT 'f\\';g';\nSET standard_conforming_strings TO DEFAULT;\nSELECT 'h\\';\n"
        #expect(try read(script) == [
            "1: SET \"standard_conforming_strings\" = off;",
            "2: SELECT 'c\\';d';",
            "3: SET SESSION \"STANDARD_CONFORMING_STRINGS\" TO \"on\";",
            "4: SELECT 'e\\';",
            "5: SET LOCAL /* strings */ \"Standard_Conforming_Strings\" = 'off';",
            "6: SELECT 'f\\';g';",
            "7: SET standard_conforming_strings TO DEFAULT;",
            "8: SELECT 'h\\';",
        ])
        // Another setting, or a value that only mentions it, changes nothing.
        let others = "SET \"standard_conforming_strings.x\" = off;\nSELECT 'i\\';\nSET application_name = 'standard_conforming_strings = off';\nSELECT 'j\\';\n"
        #expect(try read(others) == [
            "1: SET \"standard_conforming_strings.x\" = off;",
            "2: SELECT 'i\\';",
            "3: SET application_name = 'standard_conforming_strings = off';",
            "4: SELECT 'j\\';",
        ])
    }

    // MARK: Running

    private func runner(stopsOnError: Bool = true, singleTransaction: Bool = false) -> PGScriptRunner {
        PGScriptRunner(options: PGScriptRunner.Options(stopsOnError: stopsOnError, singleTransaction: singleTransaction))
    }

    private final class Results: Sendable {
        let list = LockedValue<[PGScriptRunner.StatementResult]>([])
        var callback: @Sendable (PGScriptRunner.StatementResult) -> Void { { [list] result in list.withLock { $0.append(result) } } }
        var all: [PGScriptRunner.StatementResult] { list.value }
    }

    @Test("A script runs a statement at a time, its copies sent as copies and its commands skipped: catches copy data sent as statements or \\connect ignored silently")
    func running() async throws {
        let session = FakePostgresSession(respond: { sql, _, _ in
            [PGResult(commandTag: sql.hasPrefix("CREATE") ? "CREATE TABLE" : sql.hasPrefix("INSERT") ? "INSERT 0 1" : "SELECT 1")]
        })
        let connection = try await session.openConnection(to: "shop")
        let script = "\\connect other\nCREATE TABLE t (a int);\nCOPY t (a) FROM stdin;\n1\n2\n\\.\nINSERT INTO t VALUES (3);\nCOPY (SELECT 1) TO STDOUT;\n"
        let results = Results()
        let report = try await runner().run(.text(script), on: connection, statement: results.callback)
        #expect(session.executed.map(\.sql) == ["CREATE TABLE t (a int);", "COPY t (a) FROM stdin;", "INSERT INTO t VALUES (3);", "COPY (SELECT 1) TO STDOUT;"])
        #expect(session.copied["COPY t (a) FROM stdin;"] == Data("1\n2\n".utf8))
        #expect(report.documents == 4 && report.skipped == 1 && report.failed == 0)
        #expect(results.all.map(\.line) == [1, 2, 3, 7, 8])
        #expect(results.all.first?.isSkipped == true && results.all.dropFirst().allSatisfy { !$0.isSkipped })
        #expect(results.all.map(\.commandTag) == ["", "CREATE TABLE", "COPY 2", "INSERT 0 1", "COPY 0"])
        #expect(report.issues.map(\.location) == ["line 1"])
        #expect(report.issues.first?.message.contains("what follows ran in “shop”") == true)
    }

    @Test("A failing statement stops the script, or with stopsOnError off is reported and passed: catches a failure reported on the statement's first line instead of the error's")
    func failures() async throws {
        let session = FakePostgresSession(respond: { sql, _, _ in
            if sql.contains("nope") { throw PGError(PGNotice(severity: "ERROR", code: "42P01", message: "relation \"nope\" does not exist", position: 15)) }
            return [PGResult(commandTag: "SELECT 1")]
        })
        let connection = try await session.openConnection(to: "shop")
        let script = "SELECT 1;\nSELECT a\nFROM nope;\nSELECT 2;\n"
        let results = Results()
        let stopped = try await runner().run(.text(script), on: connection, statement: results.callback)
        #expect(stopped.documents == 1 && stopped.failed == 1)
        #expect(stopped.issues == [TransferIssue(location: "line 3", message: "relation \"nope\" does not exist")])
        #expect(results.all.last == PGScriptRunner.StatementResult(line: 2, commandTag: "", error: "relation \"nope\" does not exist"))
        #expect(session.executed.count == 2)

        let going = try await runner(stopsOnError: false).run(.text(script), on: connection)
        #expect(going.documents == 2 && going.failed == 1)
        #expect(session.executed.count == 5)
    }

    @Test("One transaction is committed, rolled back at a failure that stops it, and kept going with savepoints otherwise: catches every statement after a failure refused")
    func singleTransaction() async throws {
        let session = FakePostgresSession(tracksTransactions: true, respond: { sql, _, _ in
            if sql.contains("bad") { throw PGError(PGNotice(severity: "ERROR", code: "22P02", message: "invalid input")) }
            return [PGResult(commandTag: "INSERT 0 1")]
        })
        let connection = try await session.openConnection(to: "shop")
        let good = try await runner(singleTransaction: true).run(.text("INSERT 1;\nINSERT 2;\n"), on: connection)
        #expect(good.documents == 2)
        #expect(session.executed.map(\.sql) == ["BEGIN", "INSERT 1;", "INSERT 2;", "COMMIT"])

        let failing = FakePostgresSession(tracksTransactions: true, respond: { sql, _, _ in
            if sql.contains("bad") { throw PGError(PGNotice(severity: "ERROR", code: "22P02", message: "invalid input")) }
            return [PGResult(commandTag: "INSERT 0 1")]
        })
        let second = try await failing.openConnection(to: "shop")
        let rolledBack = try await runner(singleTransaction: true).run(.text("INSERT 1;\nINSERT bad;\nINSERT 3;\n"), on: second)
        #expect(rolledBack.failed == 1 && rolledBack.documents == 1)
        #expect(failing.executed.map(\.sql) == ["BEGIN", "INSERT 1;", "INSERT bad;", "ROLLBACK"])
        #expect(await second.transactionStatus == .idle)

        let savepoints = FakePostgresSession(tracksTransactions: true, respond: { sql, _, _ in
            if sql.contains("bad") { throw PGError(PGNotice(severity: "ERROR", code: "22P02", message: "invalid input")) }
            return [PGResult(commandTag: "INSERT 0 1")]
        })
        let third = try await savepoints.openConnection(to: "shop")
        let goingOn = try await runner(stopsOnError: false, singleTransaction: true).run(.text("INSERT bad;\nINSERT 2;\n"), on: third)
        #expect(goingOn.failed == 1 && goingOn.documents == 1)
        #expect(savepoints.executed.map(\.sql) == [
            "BEGIN", "SAVEPOINT puggledb_statement", "INSERT bad;", "ROLLBACK TO SAVEPOINT puggledb_statement",
            "SAVEPOINT puggledb_statement", "INSERT 2;", "RELEASE SAVEPOINT puggledb_statement", "COMMIT",
        ])
    }

    @Test("A script file is read as it runs, and a copy the server refuses leaves its data unread as SQL: catches a refused copy's rows run as statements")
    func fileAndRefusedCopy() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("restore.sql")
        var text = "COPY missing (a) FROM stdin;\n"
        for number in 1...500 { text += "\(number)\n" }
        text += "\\.\nSELECT 'after';\n"
        try Data(text.utf8).write(to: file)
        let session = FakePostgresSession(respond: { sql, _, _ in
            if sql.hasPrefix("COPY missing") { throw PGError(PGNotice(severity: "ERROR", code: "42P01", message: "relation \"missing\" does not exist")) }
            return [PGResult(commandTag: "SELECT 1")]
        })
        let connection = try await session.openConnection(to: "shop")
        let log = ProgressLog()
        let report = try await PGScriptRunner(options: .init(stopsOnError: false)).run(.file(file), on: connection, stop: TransferStopSignal(), statement: { _ in },
                                                                                        progress: log.callback, chunkSize: 7)
        #expect(session.executed.map(\.sql) == ["COPY missing (a) FROM stdin;", "SELECT 'after';"])
        #expect(report.failed == 1 && report.documents == 1)
        #expect(log.last?.bytes == Int64(text.utf8.count) && log.last?.expectedBytes == Int64(text.utf8.count))
    }

    @Test("Stop ends a script before its next statement: catches a stop that waits for the end")
    func stopping() async throws {
        let stop = TransferStopSignal()
        let session = FakePostgresSession(respond: { sql, _, _ in
            if sql.contains("2") { stop.stop() }
            return [PGResult(commandTag: "SELECT 1")]
        })
        let connection = try await session.openConnection(to: "shop")
        let report = try await runner().run(.text("SELECT 1;\nSELECT 2;\nSELECT 3;\n"), on: connection, stop: stop)
        #expect(report.wasStopped && report.documents == 2)
        #expect(session.executed.count == 2)
    }
}
