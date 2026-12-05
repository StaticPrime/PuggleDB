import Foundation
import Testing
@testable import PuggleDBKit

@Suite("SQLite dumps")
struct SQLiteDumpTests {
    private static let rows = """
        INSERT INTO lines VALUES (1, 1, 'pen'), (1, 2, NULL);
        INSERT INTO notes (rowid, body) VALUES (4, 'four'), (9, x'00ff');
        INSERT INTO odd (_rowid_, rowid, oid) VALUES (5, 'r', 'o');
        INSERT INTO docs (rowid, title, body) VALUES (3, 'Hello', 'hello world');
        INSERT INTO orders (total) VALUES (7); DELETE FROM orders WHERE total = 7;
        PRAGMA user_version = 7; PRAGMA application_id = -42;
        """

    @Test("A dump keeps the database's numbers, and its restore, on a connection of its own, makes the same database")
    func dumpAndRestore() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, folder in
            _ = try await session.execute(Self.rows, in: "main")
            let file = folder.file("shop.sql")
            let steps = LockedValue<[TransferProgress]>([])
            let report = try await RelationalDumpJob(scope: .database("main"), file: file).run(session: session) { step in steps.withLock { $0.append(step) } }
            #expect(report.output == file && !report.wasStopped && report.documents > 5)
            #expect(steps.value.last.map { $0.documents == $0.expectedDocuments && $0.item == nil } == true)
            #expect(try String(contentsOf: file, encoding: .utf8).hasSuffix("PRAGMA user_version = 7;\nPRAGMA application_id = -42;\nCOMMIT;\n"))

            let restored = try await SQLiteConnector().open(try await SQLiteConnector().createDatabase(at: folder.file("restored.sqlite")))
            do {
                let run = try await RelationalScriptRunner(script: .file(file), database: "main").run(session: restored)
                #expect(run.failed == 0 && run.issues.isEmpty)
                for sql in ["SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY type, name", "SELECT name, seq FROM sqlite_sequence",
                            "SELECT * FROM lines", "SELECT rowid, typeof(body), hex(body) FROM notes ORDER BY rowid", "SELECT _rowid_, * FROM odd",
                            "SELECT rowid, * FROM orders", "SELECT rowid, title FROM docs WHERE docs MATCH 'world'", "PRAGMA user_version", "PRAGMA application_id"] {
                    #expect(try await restored.query(sql, in: "main").rows == (try await session.query(sql, in: "main").rows), "\(sql)")
                }
                // The dump turned foreign keys off for the restore's own connection alone.
                #expect(try await restored.query("PRAGMA foreign_keys", in: "main").rows == [["1"]])
            } catch {
                await restored.disconnect()
                throw error
            }
            await restored.disconnect()
        }
    }

    @Test("Some tables, or rows alone, leave the numbers out; a schema's dump ends with them; a stopped dump leaves no file")
    func scopes() async throws {
        try await SQLiteCatalogFixture.withDatabase { session, folder in
            _ = try await session.execute(Self.rows, in: "main")
            func dump(_ name: String, _ scope: RelationalDumpScope, _ options: RelationalScriptOptions) async throws -> String {
                _ = try await RelationalDumpJob(scope: scope, options: options, file: folder.file(name)).run(session: session)
                return try String(contentsOf: folder.file(name), encoding: .utf8)
            }
            let notes = try await dump("notes.sql", .objects([SQLiteCatalogFixture.ref("notes")]), RelationalScriptOptions(data: .schemaAndData))
            #expect(notes.contains("INSERT INTO notes") && !notes.contains("user_version"))
            #expect(!(try await dump("rows.sql", .database("main"), RelationalScriptOptions(data: .dataOnly))).contains("user_version"))
            #expect(try await dump("schema.sql", .database("main"), RelationalScriptOptions()).hasSuffix("END;\nPRAGMA user_version = 7;\nPRAGMA application_id = -42;\n"))

            let stop = TransferStopSignal()
            stop.stop()
            let stopped = try await RelationalDumpJob(scope: .database("main"), file: folder.file("stopped.sql")).run(session: session, stop: stop)
            #expect(stopped.wasStopped && !FileManager.default.fileExists(atPath: folder.file("stopped.sql").path))
        }
    }
}
