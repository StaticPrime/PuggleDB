import Foundation
import Testing
@testable import PuggleDBKit

/// Transfers on a live server (`PUGGLEDB_LIVE_PG_URI`) through PuggleDB's own client: exports read back by imports
/// into tables they make, scripts with copies, rows piped from one connection's COPY into another's, and tasks.
@Suite("PostgreSQL transfers, live", .enabled(if: PGLive.isAvailable), .inPGTurns)
struct PGTransferLiveTests {
    /// A table of every kind of value the transfers must keep: text with tabs, line breaks, quotes and backslashes,
    /// the empty string beside NULL, numbers past a double's digits, booleans, jsonb, arrays, bytes, times.
    static let valuesTable = """
        CREATE TABLE public."Odd Values" (
            id integer PRIMARY KEY,
            label text,
            amount numeric(30,10),
            ratio double precision,
            done boolean,
            doc jsonb,
            tags text[],
            raw bytea,
            at timestamp with time zone,
            day date,
            code uuid
        );
        INSERT INTO public."Odd Values" VALUES
            (1, E'tab\\there\\nnew line "quoted", comma \\\\ backslash', 12345678901234567890.0123456789, 0.1, true, '{"a": [1, {"b": null}]}', '{a,"b c",NULL}',
             '\\x00ff10', '2024-03-01 14:05:09.123456+00', '2024-02-29', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'),
            (2, '', 0, 'NaN', false, '[]', '{}', '\\x', '1970-01-01 00:00:00+00', '0001-01-01', NULL),
            (3, NULL, NULL, '-Infinity', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
            (4, 'null', -1.5, 1e300, true, '"just a string"', '{"{"}', '\\xdeadbeef', '2038-01-19 03:14:08+00', '9999-12-31', '00000000-0000-0000-0000-000000000000');
        """

    /// The values table's columns and types, for imports that make their table.
    static let valuesColumns: [(name: String, type: String)] = [
        ("id", "integer"), ("label", "text"), ("amount", "numeric(30,10)"), ("ratio", "double precision"), ("done", "boolean"), ("doc", "jsonb"),
        ("tags", "text[]"), ("raw", "bytea"), ("at", "timestamp with time zone"), ("day", "date"), ("code", "uuid"),
    ]

    /// The rows of `a` that `b` lacks and the other way round: none when they hold the same rows.
    static func differences(_ a: String, _ b: String, session: any PostgresSession, database: String) async throws -> Int {
        let result = try await session.query("SELECT (SELECT count(*) FROM (TABLE \(a) EXCEPT ALL TABLE \(b)) x) + (SELECT count(*) FROM (TABLE \(b) EXCEPT ALL TABLE \(a)) y)",
                                             in: database)
        return Int(result.rows.first?.first.flatMap { $0 } ?? "-1") ?? -1
    }

    @Test("CSV, TSV, JSON Lines and INSERT exports read back by imports and the script runner as the same rows: catches a value that changes on the way out and back")
    func exportImportRoundTrips() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute(Self.valuesTable, in: database)
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let source = PGRelationRef(database: database, schema: "public", name: "Odd Values")
            let formats: [(PGExportFormat, PGImportFormat, PGImportMethod)] = [
                (.csv(CSVExportOptions()), .csv(delimiter: ",", hasHeader: true, nullText: ""), .copy),
                (.csv(CSVExportOptions(delimiter: "\t", lineEnding: .crlf)), .csv(delimiter: "\t", hasHeader: true, nullText: ""), .insert),
                (.json(lines: true, pretty: false), .json, .copy),
                (.json(lines: false, pretty: true), .json, .insert),
            ]
            for (index, (exportFormat, importFormat, method)) in formats.enumerated() {
                let file = folder.appendingPathComponent("values\(index).\(exportFormat.fileExtension)")
                let exported = try await PGExportJob(source: .relation(source, nil), format: exportFormat, destination: .file(file)).run(session: session)
                #expect(exported.documents == 4)
                let target = PGRelationRef(database: database, schema: "public", name: "back\(index)")
                let imported = try await PGImportJob(file: file, format: importFormat, target: target, createsTable: true, createColumns: Self.valuesColumns,
                                                     method: method).run(session: session)
                #expect(imported.documents == 4 && imported.failed == 0, "\(exportFormat) \(imported.issues)")
                #expect(try await Self.differences(source.qualifiedName, target.qualifiedName, session: session, database: database) == 0, "\(exportFormat)")
            }

            // INSERT statements, run by the script runner into a table of the same shape.
            let inserts = folder.appendingPathComponent("values.sql")
            let target = PGRelationRef(database: database, schema: "public", name: "from_inserts")
            _ = try await session.execute("CREATE TABLE \(target.qualifiedName) (LIKE \(source.qualifiedName))", in: database)
            _ = try await PGExportJob(source: .relation(source, nil), format: .sqlInserts(table: target, rowsPerStatement: 3), destination: .file(inserts)).run(session: session)
            let connection = try await session.openConnection(to: database)
            let ran = try await PGScriptRunner().run(.file(inserts), on: connection)
            await connection.close()
            #expect(ran.documents == 2 && ran.failed == 0, "\(ran.issues)")
            #expect(try await Self.differences(source.qualifiedName, target.qualifiedName, session: session, database: database) == 0)

            // A preview guesses the CSV's types.
            let preview = try PGImportJob.preview(of: folder.appendingPathComponent("values0.csv"), format: .csv(delimiter: ",", hasHeader: true, nullText: ""))
            #expect(preview.columns.first?.guessedType == "integer" && preview.rows.count == 4)
        }
    }

    // MARK: Imports that fail

    @Test("A copy that a row stops names the row in the file and writes nothing, and INSERTs leave out only that row: catches a server's line taken for the file's")
    func importFailures() async throws {
        try await PGLive.withScratchDatabase { session, database in
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("people.csv")
            try Data("id,name\n1,Ada\n\nx,Grace\n3,Linus\n".utf8).write(to: file)
            let target = PGRelationRef(database: database, schema: "public", name: "people")
            let columns: [(name: String, type: String)] = [("id", "integer"), ("name", "text")]
            let copied = try await PGImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: target, createsTable: true,
                                               createColumns: columns).run(session: session)
            #expect(copied.documents == 0 && copied.failed == 1)
            #expect(copied.issues.first?.location == "row 4")
            #expect(copied.issues.first?.message.hasPrefix("invalid input syntax for type integer: \"x\"") == true)
            // The table it made went with the rows.
            #expect(try await session.query("SELECT to_regclass('public.people')::text", in: database).rows.first == [nil])

            let inserted = try await PGImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: target, createsTable: true,
                                                 createColumns: columns, method: .insert).run(session: session)
            #expect(inserted.documents == 2 && inserted.failed == 1)
            #expect(inserted.issues.map(\.location) == ["row 4"])
            #expect(try await session.query("SELECT string_agg(name, ',' ORDER BY id) FROM people", in: database).rows.first == ["Ada,Linus"])
        }
    }

    // MARK: Scripts

    /// The script below for a server of `major` version: SQL-standard function bodies (`BEGIN ATOMIC`) came in
    /// PostgreSQL 14, so older servers get the same function with a quoted body, on the same line.
    static func script(forMajor major: Int) -> String {
        major >= 14 ? script : script.replacingOccurrences(
            of: "CREATE FUNCTION twice(a int) RETURNS int LANGUAGE sql BEGIN ATOMIC SELECT a * 2; END;",
            with: "CREATE FUNCTION twice(a int) RETURNS int LANGUAGE sql AS $$ SELECT a * 2; $$;")
    }

    static let script = """
        SET client_min_messages = warning;
        CREATE TABLE s (id int PRIMARY KEY, body text);
        COPY s (id, body) FROM stdin;
        1\tone
        2\ttwo\\ttab
        \\.
        CREATE FUNCTION twice(a int) RETURNS int LANGUAGE sql BEGIN ATOMIC SELECT a * 2; END;
        CREATE FUNCTION greet(t text) RETURNS text LANGUAGE plpgsql AS $$ BEGIN RETURN 'hi; ' || t; END; $$;
        \\connect elsewhere
        INSERT INTO s VALUES (3, greet('x'));
        SELECT twice(21);
        SELECT *
          FROM nope;
        INSERT INTO s VALUES (4, 'after');
        COPY (SELECT * FROM s) TO STDOUT;
        """

    @Test("A script runs through the client a statement at a time, with its copy's data, its functions' bodies and a failure in its place: catches a body cut at its semicolons")
    func scripts() async throws {
        try await PGLive.withScratchDatabase { session, database in
            let connection = try await session.openConnection(to: database)
            defer { Task { await connection.close() } }
            let results = LockedValue<[PGScriptRunner.StatementResult]>([])
            let report = try await PGScriptRunner(options: .init(stopsOnError: false)).run(.text(Self.script(forMajor: session.serverVersion.major)), on: connection,
                                                                                          statement: { result in results.withLock { $0.append(result) } })
            #expect(report.documents == 9 && report.failed == 1 && report.skipped == 1, "\(report.issues)")
            #expect(report.issues.map(\.location) == ["line 9", "line 13"])
            #expect(results.value.first { $0.error != nil }?.line == 12)
            #expect(results.value.map(\.commandTag).contains("COPY 2"))
            let rows = try await connection.query("SELECT count(*)::text, string_agg(body, '|' ORDER BY id) FROM s")
            #expect(rows.rows.first == ["4", "one|two\ttab|hi; x|after"])
            #expect(try await connection.query("SELECT twice(4)").rows.first == ["8"])

            // One transaction: rolled back at a failure that stops it, kept going behind savepoints otherwise.
            let failing = "CREATE TABLE t2 (a int);\nINSERT INTO t2 VALUES (1);\nSELECT * FROM nope;\nINSERT INTO t2 VALUES (2);\n"
            let stopped = try await PGScriptRunner(options: .init(stopsOnError: true, singleTransaction: true)).run(.text(failing), on: connection)
            #expect(stopped.failed == 1 && stopped.documents == 2)
            #expect(try await connection.query("SELECT to_regclass('t2')::text").rows.first == [nil])
            #expect(await connection.transactionStatus == .idle)
            let goingOn = try await PGScriptRunner(options: .init(stopsOnError: false, singleTransaction: true)).run(.text(failing), on: connection)
            #expect(goingOn.failed == 1 && goingOn.documents == 3)
            #expect(try await connection.query("SELECT count(*)::text FROM t2").rows.first == ["2"])
        }
    }

    // MARK: Pipes and stops

    @Test("Rows piped from one connection's COPY into another's arrive whole and the same, and a stop ends them after a whole row: catches a row cut at a chunk's edge")
    func rowPipe() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute("""
                CREATE TABLE src (id int, body text);
                INSERT INTO src SELECT g, 'row ' || g || E'\\twith a tab, a line break\\nand a backslash \\\\ ' || repeat('x', g % 50) FROM generate_series(1, 100000) g;
                CREATE TABLE dst (LIKE src);
                CREATE TABLE part (LIKE src);
                """, in: database)
            let source = try await session.openConnection(to: database)
            let target = try await session.openConnection(to: database)
            let outcome = try await PGRowPipe.run("COPY src TO STDOUT", from: source, "COPY dst FROM STDIN", into: target, stop: TransferStopSignal()) { _ in }
            #expect(outcome.rows == 100_000 && !outcome.wasStopped)
            #expect(try await Self.differences("src", "dst", session: session, database: database) == 0)

            let stop = TransferStopSignal()
            let stopped = try await PGRowPipe.run("COPY src TO STDOUT", from: source, "COPY part FROM STDIN", into: target, stop: stop) { rows in
                if rows >= 1000 { stop.stop() }
            }
            #expect(stopped.wasStopped && stopped.rows >= 1000 && stopped.rows < 100_000)
            let kept = try await target.query("SELECT count(*)::text, count(*) FILTER (WHERE body LIKE 'row %')::text FROM part")
            #expect(kept.rows.first == ["\(stopped.rows)", "\(stopped.rows)"])
            // Both connections go on being usable.
            #expect(try await source.query("SELECT 1").rows.first == ["1"])
            #expect(try await target.query("SELECT 1").rows.first == ["1"])
            await source.close()
            await target.close()
        }
    }

    @Test("A stopped export leaves no file and its session goes on: catches a stop that leaves the client mid-statement")
    func stoppedExport() async throws {
        try await PGLive.withScratchDatabase { session, database in
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("rows.jsonl")
            let stop = TransferStopSignal()
            let job = PGExportJob(source: .query(sql: "SELECT g, repeat('x', 50) AS pad FROM generate_series(1, 1000000) g", database: database),
                                  format: .json(lines: true, pretty: false), destination: .file(file), batchSize: 1000)
            let report = try await job.run(session: session, stop: stop, progress: { progress in if progress.documents > 0 { stop.stop() } })
            #expect(report.wasStopped && report.output == nil)
            #expect(try TransferTest.fileNames(in: folder).isEmpty)
            #expect(try await session.query("SELECT 2", in: database).rows.first == ["2"])

            // A whole result streams with its rows counted.
            let all = try await PGExportJob(source: .query(sql: "SELECT g FROM generate_series(1, 25000) g", database: database), format: .csv(CSVExportOptions()),
                                            destination: .file(file), batchSize: 1000).run(session: session)
            #expect(all.documents == 25_000 && !all.wasStopped)
            #expect(try String(contentsOf: file, encoding: .utf8).split(separator: "\n").count == 25_001)
        }
    }

    // MARK: Tasks

    @Test("Script, export and import tasks run through live PostgreSQL sessions: catches a task that can't reach its connection's server")
    func tasks() async throws {
        try await PGLive.withScratchDatabase { session, database in
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let id = TaskTest.id("live")
            let runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, postgresSessions: { _ in session }, calendar: TaskTest.newYork)
            let script = TaskDefinition(name: "Make", job: .postgresScript(PGScriptTask(connectionID: id, database: database,
                                                                                        script: .text("CREATE TABLE n (v int);\nINSERT INTO n SELECT generate_series(1, 50);\n"))))
            let made = await runner.run(script, scheduled: false)
            #expect(made.outcome == .succeeded && made.output == "Line 1: CREATE TABLE\nLine 2: INSERT 0 50")

            let file = folder.appendingPathComponent("n.csv")
            let export = TaskDefinition(name: "Export", job: .postgresExport(PGExportTask(
                connectionID: id, source: .relation(PGRelationRef(database: database, schema: "public", name: "n"), nil), format: .csv(CSVExportOptions()),
                destination: try TaskTest.location(file, bookmarksFolder: true))))
            let exported = await runner.run(export, scheduled: false)
            #expect(exported.outcome == .succeeded && exported.documents == 50)

            let importing = TaskDefinition(name: "Import", job: .postgresImport(PGImportTask(
                connectionID: id, source: try TaskTest.location(file), format: .csv(delimiter: ",", hasHeader: true, nullText: ""),
                target: PGRelationRef(database: database, schema: "public", name: "n2"), createsTable: true, createColumns: [PGImportTask.Column(name: "v", type: "integer")])))
            let imported = await runner.run(importing, scheduled: false)
            #expect(imported.outcome == .succeeded && imported.documents == 50)
            #expect(try await Self.differences("n", "n2", session: session, database: database) == 0)
        }
    }
}

/// Round trips on a live server that need the catalog: tables copied between databases, imports into tables that are
/// there, and a database dumped and restored into another, each compared row for row and by the catalog.
@Suite("PostgreSQL transfers with the catalog, live", .enabled(if: PGLive.isAvailable), .inPGTurns)
struct PGTransferCatalogLiveTests {
    @Test("An import into a table that's there matches the file's columns by name and leaves its generated column alone: catches a file's column order taken for the table's")
    func importIntoExistingTable() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute("CREATE TABLE people (id int PRIMARY KEY, name text, doubled int GENERATED ALWAYS AS (id * 2) STORED)", in: database)
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("people.csv")
            try Data("name,id\nAda,1\nGrace,2\n".utf8).write(to: file)
            let target = PGRelationRef(database: database, schema: "public", name: "people")
            let report = try await PGImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: target).run(session: session)
            #expect(report.documents == 2 && report.failed == 0)
            #expect(try await session.query("SELECT string_agg(id || name || doubled, ',' ORDER BY id) FROM people", in: database).rows.first == ["1Ada2,2Grace4"])
        }
    }

    /// orders (serial, check, comment, generated column, index) and lines (identity, foreign key to orders), filled.
    static let shopTables = """
        CREATE TABLE orders (id serial PRIMARY KEY, name text NOT NULL, total numeric(10,2) DEFAULT 0 CHECK (total >= 0),
                             doubled numeric GENERATED ALWAYS AS (total * 2) STORED);
        COMMENT ON TABLE orders IS 'Every order';
        CREATE INDEX orders_name_idx ON orders (lower(name));
        CREATE TABLE lines (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, order_id integer NOT NULL REFERENCES orders (id) ON DELETE CASCADE, sku text UNIQUE);
        INSERT INTO orders (name, total) SELECT 'order ' || n, n FROM generate_series(1, 2500) n;
        INSERT INTO lines (order_id, sku) SELECT (n % 2500) + 1, 'sku-' || n FROM generate_series(1, 5000) n;
        """

    @Test("Tables copied into another database hold the same rows, keys, indexes and foreign keys, and their sequences go on past the rows: catches a copy whose next row clashes with a copied one")
    func copyBetweenDatabases() async throws {
        try await PGLive.withScratchDatabase { source, sourceDatabase in
            _ = try await source.execute(Self.shopTables, in: sourceDatabase)
            try await PGLive.withScratchDatabase { target, targetDatabase in
                _ = try await target.execute("CREATE SCHEMA sales", in: targetDatabase)
                let refs = ["lines", "orders"].map { PGRelationRef(database: sourceDatabase, schema: "public", name: $0) }
                let report = try await PGTableCopy(sources: refs, targetDatabase: targetDatabase, targetSchema: "sales").run(from: source, to: target)
                #expect(report.failed == 0 && report.issues.isEmpty)
                #expect(report.documents == 7500)
                let counts = try await target.query("SELECT (SELECT count(*) FROM sales.orders), (SELECT count(*) FROM sales.lines)", in: targetDatabase)
                #expect(counts.rows.first == ["2500", "5000"])
                let constraints = try await target.query("""
                    SELECT conrelid::regclass::text, contype::text, pg_get_constraintdef(oid) FROM pg_constraint
                    WHERE connamespace = 'sales'::regnamespace ORDER BY 1, 2, 3
                    """, in: targetDatabase)
                #expect(constraints.rows.map { $0.compactMap { $0 }.joined(separator: " ") } == [
                    "sales.lines f FOREIGN KEY (order_id) REFERENCES sales.orders(id) ON DELETE CASCADE",
                    "sales.lines p PRIMARY KEY (id)",
                    "sales.lines u UNIQUE (sku)",
                    "sales.orders c CHECK ((total >= (0)::numeric))",
                    "sales.orders p PRIMARY KEY (id)",
                ])
                let next = try await target.query("INSERT INTO sales.orders (name) VALUES ('next') RETURNING id", in: targetDatabase)
                #expect(next.rows.first == ["2501"])
                let index = try await target.query("SELECT indexdef FROM pg_indexes WHERE schemaname = 'sales' AND indexname = 'orders_name_idx'", in: targetDatabase)
                #expect(index.rows.first == ["CREATE INDEX orders_name_idx ON sales.orders USING btree (lower(name))"])
            }
        }
    }

    /// A database worth restoring: a schema of its own, an enum and a domain, tables with every key, a partitioned
    /// table, a view calling a function, a materialized view, a trigger, comments.
    static let fullDatabase = shopTables + """
        CREATE SCHEMA sales;
        COMMENT ON SCHEMA sales IS 'Sales data';
        CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy');
        CREATE DOMAIN positive AS integer CHECK (VALUE > 0);
        CREATE TABLE sales.feedback (id integer PRIMARY KEY, felt mood, score positive, note text);
        INSERT INTO sales.feedback VALUES (1, 'happy', 5, 'tab\there'), (2, 'sad', 1, NULL);
        CREATE TABLE events (id integer, at date NOT NULL) PARTITION BY RANGE (at);
        CREATE TABLE events_2024 PARTITION OF events FOR VALUES FROM ('2024-01-01') TO ('2025-01-01');
        CREATE TABLE events_2025 PARTITION OF events FOR VALUES FROM ('2025-01-01') TO ('2026-01-01');
        CREATE INDEX events_at_idx ON events (at);
        INSERT INTO events SELECT n, date '2024-06-01' + n FROM generate_series(1, 400) n;
        CREATE FUNCTION line_count(order_id integer) RETURNS bigint LANGUAGE sql STABLE AS 'SELECT count(*) FROM lines WHERE lines.order_id = $1';
        CREATE VIEW order_lines AS SELECT id, line_count(id) AS lines FROM orders;
        CREATE MATERIALIZED VIEW big_orders AS SELECT id, total FROM orders WHERE total > 2000;
        CREATE UNIQUE INDEX big_orders_id ON big_orders (id);
        CREATE FUNCTION touch() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN NEW.total := coalesce(NEW.total, 0); RETURN NEW; END;$$;
        CREATE TRIGGER orders_touch BEFORE INSERT ON orders FOR EACH ROW EXECUTE FUNCTION touch();
        """

    /// What the catalog says of a database's own objects, to compare two databases by.
    private func catalog(_ session: any PostgresSession, _ database: String) async throws -> [String] {
        let queries = [
            """
            SELECT n.nspname || '.' || c.relname || '.' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull::text || ' '
                   || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
            FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE n.nspname IN ('public', 'sales') AND c.relkind IN ('r', 'p', 'v', 'm') AND a.attnum > 0 AND NOT a.attisdropped
            """,
            "SELECT conrelid::regclass::text || ' ' || conname || ' ' || pg_get_constraintdef(oid) FROM pg_constraint WHERE connamespace IN ('public'::regnamespace, 'sales'::regnamespace)",
            "SELECT schemaname || ' ' || indexdef FROM pg_indexes WHERE schemaname IN ('public', 'sales')",
            "SELECT schemaname || '.' || viewname || ' ' || definition FROM pg_views WHERE schemaname IN ('public', 'sales')",
            "SELECT schemaname || '.' || matviewname || ' ' || definition FROM pg_matviews WHERE schemaname IN ('public', 'sales')",
            "SELECT pg_get_functiondef(p.oid) FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace",
            "SELECT pg_get_triggerdef(t.oid) FROM pg_trigger t WHERE NOT t.tgisinternal",
            "SELECT t.typname || ' ' || coalesce(string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder), '') FROM pg_type t LEFT JOIN pg_enum e ON e.enumtypid = t.oid WHERE t.typnamespace = 'public'::regnamespace AND t.typtype IN ('e', 'd') GROUP BY t.typname",
            "SELECT c.relname || ' ' || obj_description(c.oid, 'pg_class') FROM pg_class c WHERE obj_description(c.oid, 'pg_class') IS NOT NULL",
            "SELECT 'next ' || last_value::text FROM public.orders_id_seq",
        ]
        var lines: [String] = []
        for sql in queries {
            lines += try await session.query(sql, in: database).rows.compactMap { $0.first ?? nil }.sorted()
        }
        return lines
    }

    private func counts(_ session: any PostgresSession, _ database: String) async throws -> PGRow {
        try await session.query("""
            SELECT (SELECT count(*) FROM orders), (SELECT count(*) FROM lines), (SELECT count(*) FROM events), (SELECT count(*) FROM events_2025),
                   (SELECT count(*) FROM sales.feedback), (SELECT count(*) FROM big_orders), (SELECT sum(lines) FROM order_lines)
            """, in: database).rows.first ?? []
    }

    @Test("A database dumped and restored into another holds the same objects and rows, as COPY blocks and as INSERTs, and restores again over itself with drops: catches a dump that restores with errors")
    func dumpAndRestore() async throws {
        try await PGLive.withScratchDatabase { source, sourceDatabase in
            _ = try await source.execute(Self.fullDatabase, in: sourceDatabase)
            let folder = try TransferTest.temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let expectedCatalog = try await catalog(source, sourceDatabase)
            let expectedCounts = try await counts(source, sourceDatabase)
            for (asInserts, drops) in [(false, false), (true, true)] {
                let file = folder.appendingPathComponent(asInserts ? "inserts.sql" : "copies.sql")
                let dump = PGDumpJob(scope: .database(sourceDatabase), rowsAsInserts: asInserts, includesDrops: drops, file: file)
                let dumped = try await dump.run(session: source)
                #expect(dumped.issues.isEmpty, "\(dumped.issues)")
                #expect(dumped.documents == 2500 + 5000 + 400 + 2)
                try await PGLive.withScratchDatabase { target, targetDatabase in
                    for _ in 0..<(drops ? 2 : 1) {
                        let connection = try await target.openConnection(to: targetDatabase)
                        let restored = try await PGScriptRunner(options: .init(stopsOnError: true)).run(.file(file), on: connection)
                        await connection.close()
                        #expect(restored.failed == 0, "\(restored.issues)")
                    }
                    #expect(try await counts(target, targetDatabase) == expectedCounts)
                    #expect(try await catalog(target, targetDatabase) == expectedCatalog)
                }
            }
        }
    }
}
