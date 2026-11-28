import Foundation
import Testing
@testable import PuggleDBKit

/// Copies of PostgreSQL tables: definitions made from the catalog's details, rows streamed from one connection's
/// COPY into another's, foreign keys among the copies added last.
@Suite("PostgreSQL table copies")
struct PGTableCopyTests {
    private static let ordersData = Data("1\tAda\t12.50\n2\tGrace\t\\N\n".utf8)
    private static let linesData = Data("10\t1\tsku-1\n11\t2\tsku-2\n12\t2\tsku-3\n".utf8)

    /// A source server holding orders and lines, whose COPY TO STDOUT sends their rows. `reading` sees each statement.
    private func source(chunkSize: Int = .max, reading: @escaping @Sendable (String) -> Void = { _ in }) -> FakePostgresSession {
        FakePostgresSession(profile: PostgresProfile(name: "Source", hosts: [PostgresHost(host: "source.test")]), copyOutData: { sql in
            if sql.hasPrefix("COPY public.orders") { return Self.ordersData }
            if sql.hasPrefix("COPY public.lines") { return Self.linesData }
            return Data()
        }, copyOutChunkSize: chunkSize, respond: { sql, _, _ in
            reading(sql)
            if sql.contains("reltuples") { return [PGResult.rows(["reltuples"], [["-1"]])] }
            if sql.hasPrefix("SELECT count(*)") { return [PGResult.rows(["count"], [["2"]])] }
            return [PGResult()]
        })
    }

    /// A target server where the relations in `existing` are there (by name, with their `relkind`), and `refuse` fails
    /// statements it matches.
    private func target(existing: [String: String] = [:], refuse: @escaping @Sendable (String) -> Bool = { _ in false }) -> FakePostgresSession {
        FakePostgresSession(profile: PostgresProfile(name: "Target", hosts: [PostgresHost(host: "target.test")]), respond: { sql, parameters, _ in
            if refuse(sql) { throw PGError(PGNotice(severity: "ERROR", code: "42501", message: "permission denied for schema sales")) }
            if sql.hasPrefix("SELECT c.relkind") {
                return [PGResult.rows(["relkind"], existing[parameters.last.flatMap { $0 } ?? ""].map { [[$0]] } ?? [])]
            }
            if sql.contains("pg_postmaster_start_time") { return [PGResult.rows(["a", "b", "c"], [["target", "1", "2"]])] }
            return [PGResult()]
        })
    }

    private func copy(_ copy: PGTableCopy, from source: FakePostgresSession, to target: FakePostgresSession, stop: TransferStopSignal = TransferStopSignal(),
                      details: [PGTableDetails] = [PGTransferTest.ordersDetails, PGTransferTest.linesDetails]) async throws -> TransferReport {
        try await copy.run(from: source, to: target, stop: stop, progress: { _ in }, services: PGTransferTest.services(details: details))
    }

    @Test("Tables are made from their details, filled with COPY, given their keys and indexes, and joined by their foreign keys last: catches a serial column left pointing at the source's sequence")
    func createsAndCopies() async throws {
        let source = source()
        let target = target()
        let job = PGTableCopy(sources: [PGTransferTest.lines, PGTransferTest.orders], targetDatabase: "warehouse", targetSchema: "sales")
        let report = try await copy(job, from: source, to: target)
        #expect(report.failed == 0 && report.issues.isEmpty)
        #expect(report.parts.map(\.name) == ["sales.orders", "sales.lines"])
        #expect(report.parts.map(\.documents) == [2, 3] && report.documents == 5)
        #expect(source.executed.map(\.sql).contains("COPY public.orders (id, name, total) TO STDOUT"))
        #expect(target.copied["COPY sales.orders (id, name, total) FROM STDIN"] == Self.ordersData)
        #expect(target.copied["COPY sales.lines (id, order_id, sku) FROM STDIN"] == Self.linesData)
        let statements = target.executed.filter { !$0.sql.hasPrefix("SELECT c.relkind") && !$0.sql.hasPrefix("SELECT 1 FROM") }.map(\.sql)
        #expect(statements == [
            "BEGIN",
            "CREATE SEQUENCE sales.orders_id_seq",
            """
            CREATE TABLE sales.orders (
                id integer DEFAULT nextval('sales.orders_id_seq'::regclass) NOT NULL,
                name text,
                total numeric(10,2) DEFAULT 0,
                doubled numeric GENERATED ALWAYS AS (total * 2) STORED
            );
            """,
            "ALTER SEQUENCE sales.orders_id_seq OWNED BY sales.orders.id",
            "COMMENT ON TABLE sales.orders IS 'Every order'",
            "COMMENT ON COLUMN sales.orders.name IS 'Who ordered'",
            "COPY sales.orders (id, name, total) FROM STDIN",
            "ALTER TABLE ONLY sales.orders ADD CONSTRAINT orders_pkey PRIMARY KEY (id);",
            "ALTER TABLE ONLY sales.orders ADD CONSTRAINT orders_total_check CHECK ((total >= (0)::numeric));",
            "CREATE INDEX orders_name_idx ON sales.orders USING btree (name);",
            "SELECT pg_catalog.setval('sales.orders_id_seq', greatest(max(id), 1), true) FROM sales.orders HAVING max(id) IS NOT NULL",
            "COMMIT",
            "BEGIN",
            "CREATE TABLE sales.lines (\n    id bigint GENERATED ALWAYS AS IDENTITY NOT NULL,\n    order_id integer NOT NULL,\n    sku text\n);",
            "COPY sales.lines (id, order_id, sku) FROM STDIN",
            "ALTER TABLE ONLY sales.lines ADD CONSTRAINT lines_pkey PRIMARY KEY (id);",
            "SELECT pg_catalog.setval(pg_catalog.pg_get_serial_sequence('sales.lines', 'id'), greatest(max(id), 1), true) FROM sales.lines HAVING max(id) IS NOT NULL",
            "COMMIT",
            "ALTER TABLE ONLY sales.lines ADD CONSTRAINT lines_order_id_fkey FOREIGN KEY (order_id) REFERENCES sales.orders(id) ON DELETE CASCADE;",
        ])
    }

    @Test("A copy under another name in the same schema renames its keys, indexes and sequence, and a copy onto itself is refused: catches orders_pkey made twice in one schema")
    func duplicate() async throws {
        let session = target()
        let job = PGTableCopy(sources: [PGTransferTest.orders], targetDatabase: "shop", targetSchema: "public", renames: [PGTransferTest.orders: "orders_copy"])
        _ = try await copy(job, from: session, to: session)
        let statements = session.executed.map(\.sql)
        #expect(statements.contains("CREATE SEQUENCE public.orders_copy_id_seq"))
        #expect(statements.contains("ALTER TABLE ONLY public.orders_copy ADD CONSTRAINT orders_copy_pkey PRIMARY KEY (id);"))
        #expect(statements.contains("CREATE INDEX orders_copy_name_idx ON public.orders_copy USING btree (name);"))
        #expect(statements.contains("COPY public.orders (id, name, total) TO STDOUT"))

        let onto = PGTableCopy(sources: [PGTransferTest.orders], targetDatabase: "shop", targetSchema: "public")
        await #expect(throws: TransferError("public.orders can’t be copied onto itself. Choose another name, schema or database for the copy.")) {
            try await self.copy(onto, from: session, to: session)
        }
        let twice = PGTableCopy(sources: [PGTransferTest.orders, PGTransferTest.lines], targetDatabase: "x", targetSchema: "public",
                                renames: [PGTransferTest.lines: "orders"])
        await #expect(throws: TransferError.self) { try await self.copy(twice, from: self.source(), to: self.target()) }
    }

    @Test("Tables already there are appended to with the columns both have, emptied together, or replaced: catches a TRUNCATE refused for a foreign key among the copied tables")
    func existingTables() async throws {
        let warehouseOrders = PGTableDetails(relation: PGRelation(ref: PGRelationRef(database: "warehouse", schema: "sales", name: "orders"), kind: .table),
                                             columns: [PGTransferTest.info("name", 1, PGTypeOID.text, "text"), PGTransferTest.info("id", 2, PGTypeOID.int4, "integer")])
        let warehouseLines = PGTableDetails(relation: PGRelation(ref: PGRelationRef(database: "warehouse", schema: "sales", name: "lines"), kind: .table),
                                            columns: PGTransferTest.linesDetails.columns)
        let details = [PGTransferTest.ordersDetails, PGTransferTest.linesDetails, warehouseOrders, warehouseLines]
        let sources = [PGTransferTest.orders, PGTransferTest.lines]

        let appended = target(existing: ["orders": "r", "lines": "r"])
        _ = try await copy(PGTableCopy(sources: sources, targetDatabase: "warehouse", targetSchema: "sales"), from: source(), to: appended, details: details)
        #expect(appended.executed.map(\.sql).contains("COPY sales.orders (id, name) FROM STDIN"))
        #expect(!appended.executed.contains { $0.sql.hasPrefix("CREATE") || $0.sql.hasPrefix("ALTER") })

        let emptied = target(existing: ["orders": "r", "lines": "r"])
        _ = try await copy(PGTableCopy(sources: sources, targetDatabase: "warehouse", targetSchema: "sales", existing: .truncate), from: source(), to: emptied,
                           details: details)
        #expect(emptied.executed.map(\.sql).contains("TRUNCATE sales.orders, sales.lines"))

        let replaced = target(existing: ["orders": "r", "lines": "r"])
        _ = try await copy(PGTableCopy(sources: sources, targetDatabase: "warehouse", targetSchema: "sales", existing: .replace), from: source(), to: replaced,
                           details: details)
        let statements = replaced.executed.map(\.sql)
        #expect(statements.contains("DROP TABLE sales.orders, sales.lines"))
        #expect(statements.contains { $0.hasPrefix("CREATE TABLE sales.orders") })

        let view = target(existing: ["orders": "v"])
        let report = try await copy(PGTableCopy(sources: [PGTransferTest.orders], targetDatabase: "warehouse", targetSchema: "sales"), from: source(), to: view)
        #expect(report.failed == 1)
        #expect(report.issues.first?.message == "sales.orders is a view, so rows can’t be copied into it. Replace it, or choose another name.")
    }

    @Test("A table that fails is an issue and the rest are copied, without foreign keys to the one that failed: catches one refused table ending the copy")
    func failingTable() async throws {
        let target = target(refuse: { $0.hasPrefix("CREATE TABLE sales.orders") })
        let report = try await copy(PGTableCopy(sources: [PGTransferTest.orders, PGTransferTest.lines], targetDatabase: "warehouse", targetSchema: "sales"),
                                    from: source(), to: target)
        #expect(report.failed == 1 && report.documents == 3)
        #expect(report.issues == [TransferIssue(location: "public.orders", message: "permission denied for schema sales")])
        #expect(target.executed.map(\.sql).contains("ROLLBACK"))
        #expect(!target.executed.contains { $0.sql.contains("FOREIGN KEY") })

        let readOnly = FakePostgresSession(profile: PostgresProfile(name: "Read", isReadOnly: true))
        await #expect(throws: DatabaseError.readOnly) {
            try await self.copy(PGTableCopy(sources: [PGTransferTest.orders], targetDatabase: "x", targetSchema: "y"), from: self.source(), to: readOnly)
        }
    }

    @Test("A view's copy is a plain table of its columns, filled from a SELECT: catches COPY run on a view, which the server refuses")
    func viewSource() async throws {
        let view = PGRelationRef(database: "shop", schema: "public", name: "big_orders")
        let details = PGTableDetails(relation: PGRelation(ref: view, kind: .view), columns: [PGTransferTest.info("id", 1, PGTypeOID.int4, "integer")],
                                     viewDefinition: " SELECT id FROM orders WHERE total > 100;")
        let source = source()
        let target = target()
        _ = try await copy(PGTableCopy(sources: [view], targetDatabase: "warehouse", targetSchema: "sales"), from: source, to: target, details: [details])
        #expect(source.executed.map(\.sql).contains("COPY (SELECT id FROM public.big_orders) TO STDOUT"))
        #expect(target.executed.map(\.sql).contains("CREATE TABLE sales.big_orders (\n    id integer\n);"))
    }

    @Test("A stop ends a table's copy after its last whole row, and what went in is kept: catches a row cut in half")
    func stopping() async throws {
        let stop = TransferStopSignal()
        // Stopped as the rows start coming, five bytes at a time: the first whole row still goes in.
        let source = source(chunkSize: 5, reading: { sql in if sql.hasPrefix("COPY") { stop.stop() } })
        let target = target()
        let report = try await copy(PGTableCopy(sources: [PGTransferTest.lines], targetDatabase: "warehouse", targetSchema: "sales"), from: source, to: target,
                                    stop: stop)
        #expect(report.wasStopped && report.documents == 1)
        let received = target.copied["COPY sales.lines (id, order_id, sku) FROM STDIN"] ?? Data()
        #expect(received == Data("10\t1\tsku-1\n".utf8))
        #expect(target.executed.map(\.sql).last == "COMMIT")
    }

    @Test("Definitions are written for another table's name: indexes, foreign keys, renamed names and defaults: catches a quoted name cut at its dot")
    func definitions() {
        #expect(PGTableDefinition.index("CREATE UNIQUE INDEX \"Odd.Name\" ON ONLY \"My Schema\".\"T.1\" USING btree (lower(a)) INCLUDE (b) WHERE (c > 0)",
                                        named: "copy_idx", on: "s.t") == "CREATE UNIQUE INDEX copy_idx ON s.t USING btree (lower(a)) INCLUDE (b) WHERE (c > 0);")
        #expect(PGTableDefinition.index("not an index", named: "x", on: "t") == nil)
        #expect(PGTableDefinition.foreignKey("FOREIGN KEY (a) REFERENCES \"Odd\".\"x.y\"(id) MATCH FULL", referencing: "s.t") == "FOREIGN KEY (a) REFERENCES s.t(id) MATCH FULL")
        #expect(PGTableDefinition.renamed("orders_pkey", from: "orders", to: "orders_copy") == "orders_copy_pkey")
        #expect(PGTableDefinition.renamed("pk_orders", from: "orders", to: "orders_copy") == "orders_copy_pk_orders")
        #expect(PGTableDefinition.renamed("orders_pkey", from: "orders", to: "orders") == "orders_pkey")
        #expect(PGTableDefinition.clipped(String(repeating: "é", count: 40)).utf8.count == 62)
        #expect(PGTableDefinition.sequence(inDefault: "nextval('\"Odd\"\"Seq\"'::regclass)") == "\"Odd\"\"Seq\"")
        #expect(PGTableDefinition.sequence(inDefault: "now()") == nil)
        let column = PGColumnInfo(name: "Total", position: 1, type: PGType(oid: PGTypeOID.numeric, name: "numeric(10,2)", category: .decimal), isNullable: false,
                                  defaultExpression: "0", collation: "C")
        #expect(PGTableDefinition.column(column) == "\"Total\" numeric(10,2) COLLATE \"C\" DEFAULT 0 NOT NULL")
        #expect(PGTableDefinition.column(column, defaultExpression: "") == "\"Total\" numeric(10,2) COLLATE \"C\" NOT NULL")
    }
}
