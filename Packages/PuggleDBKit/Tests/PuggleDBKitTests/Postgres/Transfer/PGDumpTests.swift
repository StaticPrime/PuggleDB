import Foundation
import Testing
@testable import PuggleDBKit

/// Dumps of PostgreSQL databases, schemas and tables as scripts: what they hold, in what order, and that they read back
/// as the statements and copies they were written as.
@Suite("PostgreSQL dumps")
struct PGDumpTests {
    static let events = PGRelationRef(database: "shop", schema: "public", name: "events")
    static let events2024 = PGRelationRef(database: "shop", schema: "public", name: "events_2024")
    static let totals = PGRelationRef(database: "shop", schema: "public", name: "order_totals")
    static let makeSKU = PGFunction(schema: "public", name: "make_sku", oid: 17_001, kind: .function, arguments: "", result: "text", language: "sql")
    static let orderTotal = PGFunction(schema: "public", name: "order_total", oid: 17_000, kind: .function, arguments: "order_id integer", result: "numeric", language: "sql")
    static let audit = PGFunction(schema: "public", name: "audit", oid: 17_002, kind: .function, arguments: "", result: "trigger", language: "plpgsql")
    static let mood = PGUserType(schema: "public", name: "mood", oid: 17_100, kind: .enumeration)

    static let ordersData = Data("1\tAda\t12.50\tok\n2\tGrace\t\\N\t\\N\n".utf8)
    static let linesData = Data("10\t1\tsku-1\n11\t2\tsku-2\n".utf8)
    static let eventsData = Data("1\t2024-05-01\n".utf8)

    /// orders (serial id, a trigger), lines (identity id, a default calling make_sku, a foreign key to orders), a view
    /// calling order_total, an enum, and events partitioned by date with one partition.
    static var catalog: PGTransferServices {
        var orders = PGTransferTest.ordersDetails
        orders.columns.append(PGTransferTest.info("mood", 5, 17_100, "public.mood"))
        orders.triggers = [PGTrigger(name: "orders_audit", definition: "CREATE TRIGGER orders_audit AFTER INSERT ON public.orders FOR EACH ROW EXECUTE FUNCTION public.audit()",
                                     function: "audit")]
        var lines = PGTransferTest.linesDetails
        lines.columns[2].defaultExpression = "public.make_sku()"
        let events = PGTableDetails(
            relation: PGRelation(ref: Self.events, kind: .partitionedTable, oid: 16_500),
            columns: [PGTransferTest.info("id", 1, PGTypeOID.int4, "integer"), PGTransferTest.info("at", 2, PGTypeOID.date, "date", nullable: false)],
            indexes: [PGIndex(name: "events_at_idx", keys: ["at"], definition: "CREATE INDEX events_at_idx ON ONLY public.events USING btree (at)")]
        )
        let partition = PGTableDetails(
            relation: PGRelation(ref: Self.events2024, kind: .table, oid: 16_510, partitionOf: "events"),
            columns: events.columns,
            indexes: [PGIndex(name: "events_2024_at_idx", keys: ["at"], definition: "CREATE INDEX events_2024_at_idx ON public.events_2024 USING btree (at)")]
        )
        let totals = PGTableDetails(relation: PGRelation(ref: Self.totals, kind: .view, oid: 16_600, comment: "Totals"),
                                    columns: [PGTransferTest.info("id", 1, PGTypeOID.int4, "integer"), PGTransferTest.info("total", 2, PGTypeOID.numeric, "numeric")],
                                    viewDefinition: " SELECT id,\n    public.order_total(id) AS total\n   FROM public.orders;")
        func relation(_ details: PGTableDetails) -> PGRelation { details.relation }
        return PGTransferTest.services(
            details: [orders, lines, events, partition, totals],
            definitions: [
                .type(database: "shop", oid: 17_100): "CREATE TYPE public.mood AS ENUM ('sad', 'ok', 'happy');\nALTER TYPE public.mood OWNER TO app;\n",
                .function(database: "shop", oid: 17_000): "CREATE OR REPLACE FUNCTION public.order_total(order_id integer)\n RETURNS numeric\n LANGUAGE sql\n STABLE\n"
                    + "AS $function$SELECT count(*)::numeric FROM public.lines WHERE lines.order_id = order_total.order_id$function$\n",
                .function(database: "shop", oid: 17_001): "CREATE OR REPLACE FUNCTION public.make_sku()\n RETURNS text\n LANGUAGE sql\nAS $function$SELECT 'sku-' || 1$function$\n",
                .function(database: "shop", oid: 17_002): "CREATE OR REPLACE FUNCTION public.audit()\n RETURNS trigger\n LANGUAGE plpgsql\nAS $function$BEGIN RETURN NEW; END;$function$\n",
            ],
            schemas: [PGSchema(name: "pg_catalog", isSystem: true), PGSchema(name: "public", owner: "pg_database_owner"), PGSchema(name: "sales", owner: "app", comment: "Sales data")],
            relations: ["public": [relation(orders), relation(lines), relation(events), relation(partition), relation(totals),
                                   PGRelation(ref: PGRelationRef(database: "shop", schema: "public", name: "orders_id_seq"), kind: .sequence)]],
            functions: ["public": [Self.orderTotal, Self.makeSKU, Self.audit]],
            types: ["public": [Self.mood]],
            extensions: [PGExtension(name: "citext", version: "1.6", schema: "public"), PGExtension(name: "plpgsql", version: "1.0", schema: "pg_catalog")]
        )
    }

    /// The server's answers to a dump's own catalog queries, rows and sequence values.
    static func session(canRead: Bool = true, reading: @escaping @Sendable (String) -> Void = { _ in }) -> FakePostgresSession {
        FakePostgresSession(copyOutData: { sql in
            if sql.hasPrefix("COPY public.orders ") { return ordersData }
            if sql.hasPrefix("COPY public.lines ") { return linesData }
            if sql.hasPrefix("COPY public.events_2024 ") { return eventsData }
            return Data()
        }, respond: { sql, _, _ in
            reading(sql)
            if sql == "SHOW search_path" { return [PGResult.rows(["search_path"], [["\"$user\", public"]])] }
            if sql.contains("WITH RECURSIVE tree") {
                return [PGResult.rows(["a", "b", "c", "d", "e", "f", "g", "h"], [
                    ["public", "events", "p", "RANGE (at)", nil, nil, nil, "0"],
                    ["public", "events_2024", "r", nil, "public", "events", "FOR VALUES FROM ('2024-01-01') TO ('2025-01-01')", "1"],
                ])]
            }
            if sql.contains("FROM pg_catalog.pg_sequence s") {
                return [PGResult.rows(Array(repeating: "x", count: 15), [
                    ["public", "orders_id_seq", "integer", "1", "1", "1", "2147483647", "1", "false", "a", "public", "orders", "id", nil, "app"],
                    ["public", "lines_id_seq", "bigint", "10", "1", "1", "9223372036854775807", "1", "false", "i", "public", "lines", "id", nil, "app"],
                ])]
            }
            if sql.contains("NOT con.conislocal") { return [PGResult.rows(["a", "b", "c"], [["public", "events_2024", "events_2024_at_idx"]])] }
            if sql.contains("FROM pg_catalog.pg_rewrite r") { return [PGResult.rows(["a", "b", "c", "d"], [["r", "16600", "f", "17000"], ["r", "16600", "r", "16400"]])] }
            if sql.contains("FROM pg_catalog.pg_attrdef ad") { return [PGResult.rows(["a", "b", "c", "d", "e"], [["default", "public", "lines", "sku", "17001"]])] }
            if sql.contains("c.relacl::text") { return [PGResult.rows(["a", "b", "c"], [["16400", "app", "{app=arwdDxtm/app,reporting=r/app}"], ["17000", "app", nil]])] }
            if sql.contains("aclexplode(c.relacl)") { return [PGResult.rows(["a", "b", "c", "d"], [["16400", "reporting", "SELECT", "false"]])] }
            if sql.contains("has_table_privilege") || sql.contains("has_sequence_privilege") { return [PGResult.rows(["may"], [[canRead ? "true" : "false"]])] }
            if sql.hasPrefix("SELECT last_value") { return [PGResult.rows(["last_value", "is_called"], [[sql.contains("orders") ? "42" : "11", "true"]])] }
            if sql.contains("reltuples") { return [PGResult.rows(["reltuples"], [["-1"]])] }
            if sql.hasPrefix("SELECT count(*)") { return [PGResult.rows(["count"], [["2"]])] }
            if sql.hasPrefix("SELECT id, order_id, sku FROM ONLY public.lines") {
                return [PGResult(columns: [], rows: [["10", "1", "sku-1"], ["11", "2", "it's"]], commandTag: "SELECT 2")]
            }
            return [PGResult()]
        })
    }

    private func dump(_ job: PGDumpJob, session: FakePostgresSession = session(), stop: TransferStopSignal = TransferStopSignal()) async throws -> (TransferReport, String) {
        let report = try await job.run(session: session, stop: stop, progress: { _ in }, services: Self.catalog, now: TaskTest.runTime)
        let text = (try? String(contentsOf: job.file, encoding: .utf8)) ?? ""
        return (report, text)
    }

    /// Whether each of `parts` appears in `text`, in this order.
    private func inOrder(_ text: String, _ parts: [String]) -> Bool {
        var start = text.startIndex
        for part in parts {
            guard let range = text.range(of: part, range: start..<text.endIndex) else { return false }
            start = range.upperBound
        }
        return true
    }

    @Test("A database's dump makes its objects in the dump's order, functions moved before what calls them, partitions after their parents: catches a view made before the function it calls")
    func database() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("shop.sql")
        let (report, text) = try await dump(PGDumpJob(scope: .database("shop"), file: file))
        #expect(report.output == file && report.documents == 5 && !report.wasStopped)
        #expect(report.parts.map(\.name) == ["public.orders", "public.lines", "public.events_2024"])
        #expect(text.hasPrefix("--\n-- PostgreSQL database dump of shop, written by PuggleDB\n-- Server 17.2, 2026-11-28T08:00:00Z\n"))
        #expect(text.contains("SELECT pg_catalog.set_config('search_path', '\"$user\", public', false);"))
        #expect(inOrder(text, [
            "CREATE SCHEMA sales;",
            "COMMENT ON SCHEMA sales IS 'Sales data';",
            "CREATE EXTENSION IF NOT EXISTS citext WITH SCHEMA public;",
            "CREATE TYPE public.mood AS ENUM ('sad', 'ok', 'happy');",
            "CREATE SEQUENCE public.orders_id_seq AS integer START WITH 1 INCREMENT BY 1 MINVALUE 1 MAXVALUE 2147483647 CACHE 1;",
            "CREATE TABLE public.orders (",
            "ALTER SEQUENCE public.orders_id_seq OWNED BY public.orders.id;",
            "CREATE TABLE public.lines (\n    id bigint GENERATED ALWAYS AS IDENTITY (START WITH 10 INCREMENT BY 1 MINVALUE 1 MAXVALUE 9223372036854775807 CACHE 1) NOT NULL,\n    order_id integer NOT NULL,\n    sku text\n);",
            "CREATE TABLE public.events (\n    id integer,\n    at date NOT NULL\n) PARTITION BY RANGE (at);",
            "CREATE TABLE public.events_2024 PARTITION OF public.events FOR VALUES FROM ('2024-01-01') TO ('2025-01-01');",
            "COPY public.orders (id, name, total, mood) FROM stdin;\n1\tAda\t12.50\tok\n2\tGrace\t\\N\t\\N\n\\.\n",
            "COPY public.lines (id, order_id, sku) FROM stdin;\n10\t1\tsku-1\n11\t2\tsku-2\n\\.\n",
            "COPY public.events_2024 (id, at) FROM stdin;\n1\t2024-05-01\n\\.\n",
            "SELECT pg_catalog.setval('public.orders_id_seq', 42, true);",
            "SELECT pg_catalog.setval(pg_catalog.pg_get_serial_sequence('public.lines', 'id'), 11, true);",
            "ALTER TABLE ONLY public.orders ADD CONSTRAINT orders_pkey PRIMARY KEY (id);",
            "ALTER TABLE ONLY public.lines ADD CONSTRAINT lines_order_id_fkey FOREIGN KEY (order_id) REFERENCES orders(id) ON DELETE CASCADE;",
            "CREATE INDEX orders_name_idx ON public.orders USING btree (name);",
            "CREATE INDEX events_at_idx ON public.events USING btree (at);",
            "CREATE OR REPLACE FUNCTION public.order_total(order_id integer)",
            "CREATE VIEW public.order_totals AS\nSELECT id,\n    public.order_total(id) AS total\n   FROM public.orders;",
            "COMMENT ON VIEW public.order_totals IS 'Totals';",
            "CREATE OR REPLACE FUNCTION public.make_sku()",
            "ALTER TABLE ONLY public.lines ALTER COLUMN sku SET DEFAULT public.make_sku();",
            "CREATE TRIGGER orders_audit AFTER INSERT ON public.orders FOR EACH ROW EXECUTE FUNCTION public.audit();",
            "-- The dump ends here.",
        ]))
        // The parts that were left for later, the partition's own copy of its parent's index, owners and drops aren't written.
        #expect(!text.contains("sku text DEFAULT"))
        #expect(!text.contains("events_2024_at_idx"))
        #expect(!text.contains("OWNER TO") && !text.contains("DROP "))
        #expect(!text.contains("plpgsql WITH SCHEMA"))

        // The script reads back as statements and copies, each copy's data intact.
        var reader = PGScriptReader(MemoryChunkSource(Array(text.utf8), chunkSize: 7))
        var copies: [String: Data] = [:]
        var statements = 0
        while let item = try reader.next() {
            switch item {
            case .statement: statements += 1
            case .copyFromStdin(let sql, _):
                var data: [UInt8] = []
                while let chunk = try reader.copyData(maxBytes: 16) { data += chunk }
                copies[sql] = Data(data)
            case .command(let command, _): Issue.record("Unexpected command \(command)")
            }
        }
        #expect(copies["COPY public.orders (id, name, total, mood) FROM stdin;"] == Self.ordersData)
        #expect(copies.count == 3 && statements > 30)
    }

    @Test("Drops come before each CREATE, and owners and privileges at the end, when asked: catches a type's own OWNER TO kept when owners aren't wanted")
    func dropsAndOwners() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, text) = try await dump(PGDumpJob(scope: .database("shop"), includesDrops: true, includesOwnersAndPrivileges: true,
                                                 file: folder.appendingPathComponent("shop.sql")))
        #expect(inOrder(text, [
            "DROP SCHEMA IF EXISTS sales CASCADE;\nCREATE SCHEMA sales;",
            "DROP TYPE IF EXISTS public.mood CASCADE;\nCREATE TYPE public.mood",
            "DROP SEQUENCE IF EXISTS public.orders_id_seq CASCADE;\nCREATE SEQUENCE public.orders_id_seq",
            "DROP TABLE IF EXISTS public.orders CASCADE;\nCREATE TABLE public.orders (",
            "DROP FUNCTION IF EXISTS public.order_total(order_id integer) CASCADE;\nCREATE OR REPLACE FUNCTION public.order_total",
            "DROP VIEW IF EXISTS public.order_totals CASCADE;\nCREATE VIEW public.order_totals",
            "-- Owners and privileges",
            "ALTER SCHEMA sales OWNER TO app;",
            "ALTER TABLE public.orders OWNER TO app;\nREVOKE ALL ON TABLE public.orders FROM PUBLIC;\nGRANT SELECT ON TABLE public.orders TO reporting;",
            "ALTER FUNCTION public.order_total(order_id integer) OWNER TO app;",
        ]))
        #expect(!text.contains("ALTER TYPE public.mood OWNER TO app;\n\n--\n-- Sequence"))
        #expect(!text.contains("ALTER SCHEMA public"))
    }

    @Test("Rows as INSERTs write an identity column's values over its own, and a table that can't be read is an issue: catches a dump that fails at a table it may not read")
    func insertsAndRefusals() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, text) = try await dump(PGDumpJob(scope: .relations([PGTransferTest.lines]), includesDefinitions: false, rowsAsInserts: true,
                                                 file: folder.appendingPathComponent("lines.sql")))
        #expect(text.contains("INSERT INTO public.lines (id, order_id, sku) OVERRIDING SYSTEM VALUE VALUES\n  (10, 1, 'sku-1'),\n  (11, 2, 'it''s');\n"))
        #expect(!text.contains("CREATE TABLE"))

        let (refused, script) = try await dump(PGDumpJob(scope: .relations([PGTransferTest.orders]), file: folder.appendingPathComponent("orders.sql")),
                                               session: Self.session(canRead: false))
        #expect(refused.issues.map(\.message).contains("Its rows weren’t dumped: this role may not read the table."))
        #expect(script.contains("CREATE TABLE public.orders (") && !script.contains("COPY public.orders"))
    }

    @Test("A dump of chosen tables brings a partitioned table's partitions, leaves out foreign keys to tables it doesn't hold, and holds one database: catches a restore failing at a missing table")
    func relations() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (report, text) = try await dump(PGDumpJob(scope: .relations([PGTransferTest.lines, Self.events]), file: folder.appendingPathComponent("some.sql")))
        #expect(text.contains("CREATE TABLE public.events_2024 PARTITION OF public.events"))
        #expect(!text.contains("lines_order_id_fkey"))
        #expect(report.issues.map(\.message).contains("The foreign key “lines_order_id_fkey” refers to a table that isn’t in the dump, so it was left out."))
        #expect(!text.contains("CREATE SCHEMA") && !text.contains("CREATE TYPE") && !text.contains("FUNCTION"))

        let elsewhere = PGRelationRef(database: "archive", schema: "public", name: "orders")
        await #expect(throws: TransferError("A dump holds one database’s objects. Choose tables from one database.")) {
            try await self.dump(PGDumpJob(scope: .relations([PGTransferTest.orders, elsewhere]), file: folder.appendingPathComponent("x.sql")))
        }
        await #expect(throws: TransferError.self) {
            try await self.dump(PGDumpJob(scope: .database("shop"), includesDefinitions: false, includesRows: false, file: folder.appendingPathComponent("y.sql")))
        }
    }

    @Test("A stopped dump leaves no file: catches half a script that would restore half a database")
    func stopping() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let stop = TransferStopSignal()
        let session = Self.session(reading: { sql in if sql.hasPrefix("COPY public.lines") { stop.stop() } })
        let (report, _) = try await dump(PGDumpJob(scope: .database("shop"), file: folder.appendingPathComponent("shop.sql")), session: session, stop: stop)
        #expect(report.wasStopped && report.output == nil)
        #expect(try TransferTest.fileNames(in: folder).isEmpty)
    }

    @Test("A dump's scope reads back as it was saved: catches a dump task's tables lost in the tasks' file")
    func scopeCoding() throws {
        for scope: PGDumpJob.Scope in [.database("shop"), .schemas(database: "shop", ["public", "sales"]), .relations([PGTransferTest.orders])] {
            #expect(try JSONDecoder().decode(PGDumpJob.Scope.self, from: JSONEncoder().encode(scope)) == scope)
        }
    }

    @Test("Names holding OWNER TO, ON ONLY and AS IDENTITY, and a generated column's string holding a parenthesis, are dumped as they are: catches a domain's check left out, an index or a column renamed, and a CREATE TABLE the restore refuses")
    func wordsInNames() async throws {
        let parent = PGRelationRef(database: "shop", schema: "public", name: "p ON ONLY q")
        let tickets = PGRelationRef(database: "shop", schema: "public", name: "tickets")
        let partitioned = PGTableDetails(
            relation: PGRelation(ref: parent, kind: .partitionedTable, oid: 16_700),
            columns: [PGTransferTest.info("at", 1, PGTypeOID.date, "date")],
            indexes: [PGIndex(name: "i ON ONLY j", keys: ["at"], definition: "CREATE INDEX \"i ON ONLY j\" ON ONLY public.\"p ON ONLY q\" USING btree (at)")]
        )
        let table = PGTableDetails(
            relation: PGRelation(ref: tickets, kind: .table, oid: 16_710),
            columns: [
                PGTransferTest.info("id AS IDENTITY", 1, PGTypeOID.int4, "integer", nullable: false, identity: .always),
                PGTransferTest.info("code", 2, PGTypeOID.text, "text"),
                PGTransferTest.info("label", 3, PGTypeOID.varchar, "character varying(10)", generated: "((code || '('::text))::character varying(10)"),
            ]
        )
        let positive = PGUserType(schema: "public", name: "positive", oid: 17_200, kind: .domain)
        let services = PGTransferTest.services(
            details: [partitioned, table],
            definitions: [.type(database: "shop", oid: 17_200): "CREATE DOMAIN public.positive AS integer;\n"
                + "ALTER DOMAIN public.positive ADD CONSTRAINT \"positive OWNER TO nobody\" CHECK ((VALUE > 0)) NOT VALID;\n"
                + "ALTER DOMAIN public.positive /* its owner */ OWNER TO app;\n"],
            schemas: [PGSchema(name: "public", owner: "pg_database_owner")],
            relations: ["public": [partitioned.relation, table.relation]],
            types: ["public": [positive]]
        )
        let session = FakePostgresSession(respond: { sql, _, _ in
            if sql == "SHOW search_path" { return [PGResult.rows(["search_path"], [["public"]])] }
            if sql.contains("WITH RECURSIVE tree") {
                return [PGResult.rows(["a", "b", "c", "d", "e", "f", "g", "h"], [["public", "p ON ONLY q", "p", "RANGE (at)", nil, nil, nil, "0"]])]
            }
            if sql.contains("FROM pg_catalog.pg_sequence s") {
                return [PGResult.rows(Array(repeating: "x", count: 15), [
                    ["public", "tickets_id AS IDENTITY_seq", "integer", "1", "1", "1", "2147483647", "1", "false", "i", "public", "tickets", "id AS IDENTITY", nil, "app"],
                ])]
            }
            if sql.contains("has_table_privilege") || sql.contains("has_sequence_privilege") { return [PGResult.rows(["may"], [["true"]])] }
            if sql.contains("reltuples") { return [PGResult.rows(["reltuples"], [["-1"]])] }
            if sql.hasPrefix("SELECT count(*)") { return [PGResult.rows(["count"], [["0"]])] }
            return [PGResult()]
        })
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let job = PGDumpJob(scope: .database("shop"), file: folder.appendingPathComponent("shop.sql"))
        let report = try await job.run(session: session, stop: TransferStopSignal(), progress: { _ in }, services: services, now: TaskTest.runTime)
        let text = (try? String(contentsOf: job.file, encoding: .utf8)) ?? ""
        #expect(report.issues.isEmpty, "\(report.issues)")
        #expect(text.contains("CREATE DOMAIN public.positive AS integer;"))
        #expect(text.contains("ALTER DOMAIN public.positive ADD CONSTRAINT \"positive OWNER TO nobody\" CHECK ((VALUE > 0)) NOT VALID;"))
        #expect(!text.contains("OWNER TO app"))
        #expect(text.contains("CREATE INDEX \"i ON ONLY j\" ON public.\"p ON ONLY q\" USING btree (at);"))
        #expect(text.contains("CREATE TABLE public.tickets (\n"
            + "    \"id AS IDENTITY\" integer GENERATED ALWAYS AS IDENTITY (START WITH 1 INCREMENT BY 1 MINVALUE 1 MAXVALUE 2147483647 CACHE 1) NOT NULL,\n"))
        #expect(text.contains("    code text,\n    label character varying(10) GENERATED ALWAYS AS (((code || '('::text))::character varying(10)) STORED\n);"))
    }
}
