import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift scripts in one transaction", .timeLimit(.minutes(1)))
struct RedshiftScriptTransactionsTests {
    static let oneTransaction = RelationalScriptRunner.Options(singleTransaction: true)

    /// What a script run in one transaction on Redshift is refused with before anything is sent; nil when it runs.
    static func refusal(_ script: String) throws -> String? {
        try RelationalScriptRunner(script: .text(script), database: "dev", options: oneTransaction).singleTransactionRefusal(dialect: RedshiftTransferTest.dialect)
    }

    static let truncateOnLine2 = "Amazon Redshift can’t run this file in one transaction: TRUNCATE commits the transaction it runs in, with everything before it "
        + "(line 2). Run it statement by statement instead, without one transaction, or take that statement out and run it on its own."

    @Test("TRUNCATE commits the transaction it runs in, so a script with one is refused in one transaction, naming it and its line, and saying how to run the file instead")
    func truncate() throws {
        #expect(try Self.refusal("DELETE FROM public.events WHERE kind = 'test';\nTRUNCATE public.events;\nINSERT INTO public.events VALUES (1);\n")
                    == Self.truncateOnLine2)
    }

    @Test("VACUUM can't run inside a transaction block, so it's refused too: each kind of statement with its lines, in the script's order")
    func vacuum() throws {
        let script = "TRUNCATE public.a;\n\nVACUUM public.a;\nTRUNCATE TABLE public.b;\nVACUUM DELETE ONLY public.b TO 75 PERCENT;\nSELECT 1;\n"
        #expect(try Self.refusal(script)
                    == "Amazon Redshift can’t run this file in one transaction: TRUNCATE commits the transaction it runs in, with everything before it "
                    + "(lines 1 and 4); VACUUM can’t run inside a transaction block (lines 3 and 5). Run it statement by statement instead, without one "
                    + "transaction, or take those statements out and run them on their own.")
    }

    @Test("CREATE DATABASE, CREATE DATABASE … FROM DATASHARE and DROP DATABASE are refused, and so is the rest of RedshiftDDLTransactions' list, each named as it names them")
    func databases() throws {
        let script = """
            CREATE DATABASE sales;
            CREATE DATABASE shared_sales FROM DATASHARE salesshare OF NAMESPACE '13b8833d-17c6-4f16-8fe4-1a018f5ed00d';
            DROP DATABASE old_sales;
            ALTER TABLE public.events APPEND FROM public.staged_events;
            ALTER TABLE public.events ALTER COLUMN note TYPE varchar(512);
            CREATE EXTERNAL TABLE spectrum.sales (id integer) STORED AS PARQUET LOCATION 's3://pugshop-lake/sales/';
            """
        #expect(try Self.refusal(script)
                    == "Amazon Redshift can’t run this file in one transaction: CREATE DATABASE can’t run inside a transaction block (lines 1 and 2); "
                    + "DROP DATABASE can’t run inside a transaction block (line 3); ALTER TABLE … APPEND can’t run inside a transaction block (line 4); "
                    + "ALTER TABLE … ALTER COLUMN … TYPE can’t run inside a transaction block (line 5); CREATE EXTERNAL TABLE can’t run inside a "
                    + "transaction block (line 6). Run it statement by statement instead, without one transaction, or take those statements out and run "
                    + "them on their own.")
    }

    @Test("A script with none of them runs in one transaction as before, and words in comments, strings, an INSERT's rows and a procedure's body don't count")
    func clean() throws {
        #expect(try Self.refusal("CREATE TABLE public.events (id bigint, note varchar(256));\nINSERT INTO public.events VALUES (1, 'one');\n"
                                 + "DELETE FROM public.events WHERE id = 2;\nANALYZE public.events;\n") == nil)
        let hidden = """
            -- TRUNCATE public.events; COMMIT;
            /* VACUUM public.events; CREATE DATABASE sales; /* nested: DROP DATABASE sales; BEGIN; */ still a comment; */
            SELECT 'TRUNCATE public.events; VACUUM; BEGIN; COMMIT;' AS words;
            SELECT 'it\\'s; TRUNCATE public.events;' AS note;
            INSERT INTO public.notes VALUES ('it\\'s; TRUNCATE public.events;'), ('VACUUM; CREATE DATABASE sales;');
            UPDATE public.notes SET body = 'VACUUM' /* TRUNCATE x; */ WHERE id = 1; -- CREATE DATABASE y;
            CREATE OR REPLACE PROCEDURE public.reload() AS $$
            BEGIN
              TRUNCATE public.events;
              VACUUM public.events;
            END;
            $$ LANGUAGE plpgsql;
            """
        #expect(try Self.refusal(hidden) == nil)
    }

    @Test("The script's own BEGIN, START TRANSACTION, COMMIT, END, ROLLBACK and ABORT are refused too, in any case and with their options, in Redshift's words, and are only to be taken out")
    func transactionStatements() throws {
        #expect(try Self.refusal("BEGIN;\nINSERT INTO public.events VALUES (1);\nCOMMIT;\n")
                    == "Amazon Redshift can’t run this file in one transaction: BEGIN starts a transaction, and the file already runs in one (line 1); "
                    + "COMMIT closes the transaction the file runs in, keeping everything before it (line 3). Run it statement by statement instead, "
                    + "without one transaction, or take those statements out.")
        let script = """
            begin transaction isolation level serializable read write;
            DELETE FROM public.events WHERE id = 1;
            end transaction;
            START TRANSACTION READ ONLY;
            SELECT count(*) FROM public.events;
            rollback work;
            Start /* a comment between */ Transaction;
            commit;
            abort;
            """
        #expect(try Self.refusal(script)
                    == "Amazon Redshift can’t run this file in one transaction: BEGIN starts a transaction, and the file already runs in one (line 1); "
                    + "END closes the transaction the file runs in, keeping everything before it (line 3); START TRANSACTION starts a transaction, and "
                    + "the file already runs in one (lines 4 and 7); ROLLBACK stops the transaction the file runs in, undoing everything before it "
                    + "(line 6); COMMIT closes the transaction the file runs in, keeping everything before it (line 8); ABORT stops the transaction the "
                    + "file runs in, undoing everything before it (line 9). Run it statement by statement instead, without one transaction, or take "
                    + "those statements out.")
        #expect(try Self.refusal("ROLLBACK;\n") == "Amazon Redshift can’t run this file in one transaction: ROLLBACK stops the transaction the file runs "
                    + "in, undoing everything before it (line 1). Run it statement by statement instead, without one transaction, or take that statement out.")
        #expect(try Self.refusal("BEGIN;\nTRUNCATE public.events;\nCOMMIT;\n")
                    == "Amazon Redshift can’t run this file in one transaction: BEGIN starts a transaction, and the file already runs in one (line 1); "
                    + "TRUNCATE commits the transaction it runs in, with everything before it (line 2); COMMIT closes the transaction the file runs in, "
                    + "keeping everything before it (line 3). Run it statement by statement instead, without one transaction, or take those statements "
                    + "out and run them on their own.")
        #expect(try RelationalScriptRunner(script: .text("BEGIN;\nINSERT INTO t VALUES (1);\nCOMMIT;\n"), database: "", options: Self.oneTransaction)
                    .singleTransactionRefusal(dialect: SQLiteDialect()) == nil)
    }

    @Test("Past ten lines for one kind of statement, the rest are counted")
    func manyLines() throws {
        let script = (1...13).map { "TRUNCATE public.t\($0);" }.joined(separator: "\n")
        #expect(try Self.refusal(script)
                    == "Amazon Redshift can’t run this file in one transaction: TRUNCATE commits the transaction it runs in, with everything before it "
                    + "(lines 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 and 3 more). Run it statement by statement instead, without one transaction, or take those "
                    + "statements out and run them on their own.")
    }

    @Test("Refused before anything is sent: no connection opens and not even BEGIN goes, for text and a file read a piece at a time; without one transaction the same script runs, TRUNCATE and all; other kinds aren't checked")
    func nothingSent() async throws {
        let script = "INSERT INTO public.events VALUES (1);\nTRUNCATE public.events;\nINSERT INTO public.events VALUES (2);\n"
        let session = RedshiftTransferTest.session()
        #expect(try RelationalScriptRunner(script: .text(script), database: "dev", options: Self.oneTransaction).refusal(for: RedshiftTransferTest.dialect)
                    == Self.truncateOnLine2)
        await #expect(throws: TransferError(Self.truncateOnLine2)) {
            _ = try await RelationalScriptRunner(script: .text(script), database: "dev", options: Self.oneTransaction).run(session: session)
        }
        try await RelationalTransferTest.withFolder { folder in
            let file = try RelationalTransferTest.file("reload.sql", script, in: folder)
            let runner = RelationalScriptRunner(script: .file(file), database: "dev", options: Self.oneTransaction)
            #expect(try runner.singleTransactionRefusal(dialect: RedshiftTransferTest.dialect, chunkSize: 16) == Self.truncateOnLine2)
            await #expect(throws: TransferError(Self.truncateOnLine2)) { _ = try await runner.run(session: session) }
        }
        #expect(session.calls.isEmpty && session.openedConnections.isEmpty, "\(session.calls.map(\.sql))")

        let report = try await RelationalScriptRunner(script: .text(script), database: "dev").run(session: session)
        #expect(report.documents == 3 && report.failed == 0, "\(report.issues)")
        #expect(RedshiftTransferTest.statements(session)
                    == ["INSERT INTO public.events VALUES (1)", "TRUNCATE public.events", "INSERT INTO public.events VALUES (2)"])
        #expect(try RelationalScriptRunner(script: .text(script), database: "", options: Self.oneTransaction).singleTransactionRefusal(dialect: SQLiteDialect())
                    == nil)
    }

    @Test("Stopped while the script is read, the run isn't refused but stops before its first statement, sending none of it")
    func stopped() async throws {
        let stop = TransferStopSignal()
        stop.stop()
        let runner = RelationalScriptRunner(script: .text("TRUNCATE public.events;\nINSERT INTO public.events VALUES (1);\n"), database: "dev",
                                            options: Self.oneTransaction)
        #expect(try runner.refusal(for: RedshiftTransferTest.dialect, stop: stop) == nil)
        let session = RedshiftTransferTest.session()
        let report = try await runner.run(session: session, stop: stop)
        #expect(report.wasStopped && report.documents == 0 && report.failed == 0 && RedshiftTransferTest.statements(session).isEmpty,
                "\(session.calls.map(\.sql))")
    }
}
