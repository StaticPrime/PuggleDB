import Foundation
import Testing
@testable import PuggleDBKit

/// Names, strings and settings that hold SQL's own words, on a real server (`PUGGLEDB_LIVE_PG_URI`): a dump and its
/// restore, Script As, a row's edit, a filter and a script keep them as the server reads them. Each test works in a
/// database of its own.
@Suite("Live: PostgreSQL names and strings that hold SQL's words", .enabled(if: PGLive.isAvailable), .inPGTurns, .serialized, .timeLimit(.minutes(3)))
struct PGWordsInNamesLiveTests {
    private static func rows(_ sql: String, session: any PostgresSession, database: String) async throws -> [[String?]] {
        try await session.query(sql, in: database).rows
    }

    @Test("A database whose names hold OWNER TO, ON ONLY and AS IDENTITY, with a generated column's string holding a parenthesis, dumps and restores as itself: catches a domain's check left out, an index or a column renamed, and a CREATE TABLE refused")
    func dumpAndRestore() async throws {
        try await PGLive.withScratchDatabase { session, database in
            for sql in [
                "CREATE DOMAIN public.positive AS integer",
                "ALTER DOMAIN public.positive ADD CONSTRAINT \"positive OWNER TO nobody\" CHECK (VALUE > 0) NOT VALID",
                "CREATE TABLE public.\"p ON ONLY q\" (at date, n public.positive) PARTITION BY RANGE (at)",
                "CREATE TABLE public.p2026 PARTITION OF public.\"p ON ONLY q\" FOR VALUES FROM ('2026-01-01') TO ('2027-01-01')",
                "CREATE INDEX \"i ON ONLY j\" ON public.\"p ON ONLY q\" (at)",
                "INSERT INTO public.\"p ON ONLY q\" VALUES ('2026-05-01', 1)",
                """
                CREATE TABLE public.tickets ("id AS IDENTITY" integer GENERATED ALWAYS AS IDENTITY (START WITH 5), code text,
                    label varchar(10) GENERATED ALWAYS AS ((code || '(')::varchar(10)) STORED)
                """,
                "INSERT INTO public.tickets (code) VALUES ('a'), ('b')",
            ] {
                _ = try await session.execute(sql, in: database)
            }
            // Script As ▸ CREATE of the partitioned table's index.
            let parent = PGRelationRef(database: database, schema: "public", name: "p ON ONLY q")
            #expect(try await PostgresDDL.definition(of: .index(parent, name: "i ON ONLY j"), session: session)
                    == "CREATE INDEX \"i ON ONLY j\" ON public.\"p ON ONLY q\" USING btree (at);\n")

            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("words.sql")
            let report = try await PGDumpJob(scope: .database(database), file: file).run(session: session)
            #expect(report.issues.isEmpty, "\(report.issues)")
            try await PGLive.withScratchDatabase { other, target in
                let connection = try await other.openConnection(to: target)
                let restored = try await PGScriptRunner(options: .init(stopsOnError: true)).run(.file(file), on: connection)
                await connection.close()
                #expect(restored.failed == 0, "\(restored.issues)")
                #expect(try await Self.rows("SELECT conname::text, convalidated::text FROM pg_catalog.pg_constraint WHERE contypid = 'public.positive'::regtype",
                                            session: other, database: target) == [["positive OWNER TO nobody", "false"]])
                #expect(try await Self.rows("SELECT indexname::text FROM pg_catalog.pg_indexes WHERE schemaname = 'public' AND tablename = 'p ON ONLY q'",
                                            session: other, database: target) == [["i ON ONLY j"]])
                // Made without ONLY, the index reaches the partition too.
                #expect(try await Self.rows("SELECT count(*)::text FROM pg_catalog.pg_indexes WHERE schemaname = 'public' AND tablename = 'p2026'",
                                            session: other, database: target) == [["1"]])
                #expect(try await Self.rows("SELECT \"id AS IDENTITY\"::text, code, label FROM public.tickets ORDER BY 1", session: other, database: target)
                        == [["5", "a", "a("], ["6", "b", "b("]])
                _ = try await other.execute("INSERT INTO public.tickets (code) VALUES ('c')", in: target)
                #expect(try await Self.rows("SELECT max(\"id AS IDENTITY\")::text FROM public.tickets", session: other, database: target) == [["7"]])
            }
        }
    }

    @Test("A row's edit and a filter cast values to a type whose quoted name holds two spaces by that name: catches the edit sent to a type that isn't there")
    func typeNamedWithSpaces() async throws {
        try await PGLive.withScratchDatabase { session, database in
            for sql in ["CREATE TYPE public.\"my  mood\" AS ENUM ('sad', 'ok')", "CREATE TABLE public.moods (id integer PRIMARY KEY, mood public.\"my  mood\", past public.\"my  mood\"[])",
                        "INSERT INTO public.moods VALUES (1, 'sad', '{sad}')"] {
                _ = try await session.execute(sql, in: database)
            }
            let ref = PGRelationRef(database: database, schema: "public", name: "moods")
            let details = try await PostgresCatalog.details(of: ref, session: session)
            let edit = PGRowChanges(updates: [PGRowChanges.RowKey(values: .byName(["id": "1"])): .byName(["mood": "ok", "past": "{sad,ok}"])])
            for statement in try edit.statements(for: details) {
                _ = try await session.query(statement.sql, parameters: statement.parameters, in: database)
            }
            #expect(try await Self.rows("SELECT mood::text, past::text FROM public.moods", session: session, database: database) == [["ok", "{sad,ok}"]])
            let types = Dictionary(details.columns.map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
            let builder = PGQueryBuilder(root: PGConditionGroup(items: [.condition(PGCondition(column: "past", op: .containsValue, values: ["ok"]))]))
            #expect(try await Self.rows(builder.tableQuery(for: ref, types: types).countSQL, session: session, database: database) == [["1"]])
        }
    }

    @Test("A script that turns standard_conforming_strings off and on by its quoted name has its strings read as the server reads them: catches a statement split at an escaped quote and refused")
    func quotedSetting() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute("CREATE TABLE public.notes (note text)", in: database)
            let script = "SET \"standard_conforming_strings\" = off;\nINSERT INTO public.notes SELECT 'it\\'s; here';\n"
                + "SET \"STANDARD_CONFORMING_STRINGS\" TO on;\nINSERT INTO public.notes SELECT 'C:\\temp';\n"
            let connection = try await session.openConnection(to: database)
            let report = try await PGScriptRunner(options: .init(stopsOnError: true)).run(.text(script), on: connection)
            await connection.close()
            #expect(report.failed == 0, "\(report.issues)")
            #expect(try await Self.rows("SELECT note FROM public.notes ORDER BY note COLLATE \"C\"", session: session, database: database) == [["C:\\temp"], ["it's; here"]])
        }
    }
}
