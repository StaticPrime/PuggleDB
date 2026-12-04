import Foundation
import Testing
@testable import PuggleDBKit

/// DDL against a real server (`PUGGLEDB_LIVE_PG_URI`): every object written out is created again from its DDL in a
/// database of its own, and must come back the same: the same DDL, the same columns, constraints, indexes and
/// triggers.
@Suite("Live: PostgreSQL DDL", .enabled(if: PGLive.isAvailable), .inPGTurns, .timeLimit(.minutes(5)))
struct PGDDLLiveTests {
    /// The objects of a database's own schemas, in a creation order (dependencies are sorted out by retrying), and
    /// how to find each again in another database.
    struct Object: Sendable {
        var ref: PGObjectRef
        /// What to compare: the object's schema and name (and arguments, for functions).
        var key: String
    }

    static func objects(in database: String, session: any PostgresSession) async throws -> [Object] {
        var objects: [Object] = []
        let schemas = try await PostgresCatalog.schemas(in: database, session: session).filter { !$0.isSystem }
        for schema in schemas where schema.name != "public" {
            objects.append(Object(ref: .schema(database: database, name: schema.name), key: "schema " + schema.name))
        }
        // Sequences a column owns are written with their table.
        let owned = Set(try await session.query("""
            SELECT n.nspname || '.' || c.relname FROM pg_catalog.pg_class AS c JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
            JOIN pg_catalog.pg_depend AS d ON d.objid = c.oid AND d.classid = 'pg_catalog.pg_class'::pg_catalog.regclass AND d.deptype IN ('a', 'i')
            WHERE c.relkind = 'S'
            """, in: database).rows.compactMap { $0.first ?? nil })
        for schema in schemas {
            for type in try await PostgresCatalog.types(in: schema.name, database: database, session: session) {
                objects.append(Object(ref: .type(database: database, oid: type.oid), key: "type \(schema.name).\(type.name)"))
            }
            for function in try await PostgresCatalog.functions(in: schema.name, database: database, session: session) {
                objects.append(Object(ref: .function(database: database, oid: function.oid), key: "function \(schema.name).\(function.signature)"))
            }
            let relations = try await PostgresCatalog.relations(in: schema.name, database: database, session: session)
            for relation in relations.sorted(by: { order($0.kind) < order($1.kind) })
            where !owned.contains(schema.name + "." + relation.ref.name) {
                objects.append(Object(ref: .relation(relation.ref), key: "relation \(schema.name).\(relation.ref.name)"))
            }
        }
        return objects
    }

    private static func order(_ kind: PGRelationKind) -> Int {
        switch kind {
        case .sequence: 0
        case .table, .partitionedTable, .foreignTable: 1
        case .view: 2
        case .materializedView: 3
        }
    }

    /// Runs each object's DDL from `source` in `target`, retrying the ones whose dependencies aren't there yet.
    static func replay(_ objects: [Object], from source: any PostgresSession, into target: any PostgresSession, database: String) async throws {
        let connection = try await target.openConnection(to: database)
        _ = try await connection.execute("SET check_function_bodies = off")
        var pending = objects
        var lastErrors: [String] = []
        while !pending.isEmpty {
            var failed: [Object] = []
            lastErrors = []
            for object in pending {
                let ddl = try await PostgresDDL.definition(of: object.ref, session: source)
                do {
                    _ = try await connection.execute(ddl)
                } catch {
                    failed.append(object)
                    lastErrors.append("\(object.key): \(error.localizedDescription)\n\(ddl)")
                }
            }
            if failed.count == pending.count { break }
            pending = failed
        }
        await connection.close()
        #expect(lastErrors.isEmpty, "\(lastErrors.joined(separator: "\n\n"))")
    }

    /// The same object in another database: relations by name, functions and types by schema, name and arguments.
    static func counterpart(of object: Object, in database: String, session: any PostgresSession) async throws -> PGObjectRef? {
        switch object.ref {
        case .relation(let ref): return .relation(PGRelationRef(database: database, schema: ref.schema, name: ref.name))
        case .schema(_, let name): return .schema(database: database, name: name)
        case .function:
            let schema = String(object.key.dropFirst("function ".count).prefix { $0 != "." })
            let functions = try await PostgresCatalog.functions(in: schema, database: database, session: session)
            return functions.first { "function \(schema).\($0.signature)" == object.key }.map { .function(database: database, oid: $0.oid) }
        case .type:
            let schema = String(object.key.dropFirst("type ".count).prefix { $0 != "." })
            let types = try await PostgresCatalog.types(in: schema, database: database, session: session)
            return types.first { "type \(schema).\($0.name)" == object.key }.map { .type(database: database, oid: $0.oid) }
        default: return nil
        }
    }

    /// Details without what differs between two copies of a table: OIDs, sizes, estimates, scans, the database.
    static func comparable(_ details: PGTableDetails) -> PGTableDetails {
        var copy = details
        copy.relation.oid = 0
        copy.relation.estimatedRows = 0
        copy.relation.totalSize = nil
        copy.relation.ref.database = ""
        copy.tableSize = nil
        copy.indexesSize = nil
        copy.indexes = copy.indexes.map { index in
            var index = index
            index.size = nil
            index.scans = nil
            return index
        }
        copy.columns = copy.columns.map { column in
            var column = column
            column.type.oid = column.type.oid < 16_384 ? column.type.oid : 0
            column.type.elementOID = column.type.elementOID.map { $0 < 16_384 ? $0 : 0 }
            column.references?.table.database = ""
            return column
        }
        copy.constraints = copy.constraints.map { constraint in
            var constraint = constraint
            constraint.foreignKey?.table.database = ""
            return constraint
        }
        copy.referencedBy = copy.referencedBy.map { reference in
            var reference = reference
            reference.table.database = ""
            return reference
        }
        return copy
    }

    /// Replays every object of `source` in a new database and checks each comes back the same.
    static func roundTrip(_ source: any PostgresSession, _ sourceDatabase: String, prepare: String? = nil) async throws {
        let objects = try await objects(in: sourceDatabase, session: source)
        #expect(!objects.isEmpty)
        try await PGLive.withScratchDatabase { target, targetDatabase in
            if let prepare { _ = try await target.execute(prepare, in: targetDatabase) }
            try await replay(objects, from: source, into: target, database: targetDatabase)
            for object in objects {
                guard let copy = try await counterpart(of: object, in: targetDatabase, session: target) else {
                    Issue.record("\(object.key) didn't come back.")
                    continue
                }
                let original = try await PostgresDDL.definition(of: object.ref, session: source)
                let recreated = try await PostgresDDL.definition(of: copy, session: target)
                #expect(recreated == original, "\(object.key)")
                #expect(original.hasSuffix(";\n"), "\(object.key)")
                if case .relation(let ref) = object.ref, case .relation(let copyRef) = copy {
                    let before = comparable(try await PostgresCatalog.details(of: ref, session: source))
                    let after = comparable(try await PostgresCatalog.details(of: copyRef, session: target))
                    #expect(after == before, "\(object.key)")
                }
            }
            // The same objects, nothing more.
            let recreatedKeys = try await Self.objects(in: targetDatabase, session: target).map(\.key)
            #expect(recreatedKeys.sorted() == objects.map(\.key).sorted())
        }
    }

    @Test("Every object of the pug shop is created again from its DDL and comes back the same")
    func sampleRoundTrip() async throws {
        try await PGLive.withSampleDatabase { session, database in
            try await Self.roundTrip(session, database)
        }
    }

    @Test("Unusual definitions come back the same: quoted names, collations, storage, row security, inheritance, typed and unlogged tables, sub-partitions, aggregates, odd domains and ranges")
    func unusualRoundTrip() async throws {
        try await PGLive.withScratchDatabase { session, database in
            let version = session.serverVersion.number
            _ = try await session.execute("""
                CREATE SCHEMA "Sales Area";
                CREATE TYPE "Sales Area"."Mood" AS ENUM ('it''s fine', 'Grand', 'meh');
                CREATE DOMAIN "Sales Area".positive_amount AS numeric(12,2) DEFAULT 1 NOT NULL CONSTRAINT positive CHECK (VALUE > 0);
                ALTER DOMAIN "Sales Area".positive_amount ADD CONSTRAINT not_huge CHECK (VALUE < 1000000) NOT VALID;
                COMMENT ON CONSTRAINT positive ON DOMAIN "Sales Area".positive_amount IS 'More than nothing.';
                CREATE TYPE "Sales Area".float_range AS RANGE (SUBTYPE = float8, SUBTYPE_DIFF = float8mi);
                CREATE TYPE "Sales Area".pair AS (left_value integer, "Right Value" text COLLATE "C");
                CREATE FUNCTION "Sales Area".add_up(integer, integer) RETURNS integer LANGUAGE sql IMMUTABLE AS 'SELECT $1 + $2';
                CREATE AGGREGATE "Sales Area".total(integer) (SFUNC = "Sales Area".add_up, STYPE = integer, INITCOND = '0', PARALLEL = SAFE);
                CREATE TABLE "Sales Area"."Order Lines" (
                    "Line No" integer GENERATED BY DEFAULT AS IDENTITY (START WITH 100 INCREMENT BY 5 CACHE 2) PRIMARY KEY,
                    "user" text COLLATE "C" NOT NULL,
                    mood "Sales Area"."Mood" DEFAULT 'it''s fine',
                    amount "Sales Area".positive_amount,
                    note varchar(40)
                ) WITH (fillfactor = 70, autovacuum_enabled = false);
                ALTER TABLE "Sales Area"."Order Lines" ADD CONSTRAINT "Note Short" CHECK (length(note) < 30) NOT VALID;
                COMMENT ON COLUMN "Sales Area"."Order Lines"."user" IS 'Who wrote it; it''s "theirs".';
                CREATE UNIQUE INDEX "Lines by User" ON "Sales Area"."Order Lines" ("user") WHERE mood <> 'meh';
                CREATE INDEX lines_by_note ON "Sales Area"."Order Lines" (note DESC NULLS LAST);
                ALTER TABLE "Sales Area"."Order Lines" CLUSTER ON lines_by_note;
                ALTER TABLE "Sales Area"."Order Lines" ENABLE ROW LEVEL SECURITY;
                ALTER TABLE "Sales Area"."Order Lines" FORCE ROW LEVEL SECURITY;
                CREATE POLICY own_lines ON "Sales Area"."Order Lines" AS RESTRICTIVE FOR SELECT TO PUBLIC USING ("user" = current_user);
                CREATE POLICY add_lines ON "Sales Area"."Order Lines" FOR INSERT WITH CHECK (amount > 0);
                ALTER TABLE "Sales Area"."Order Lines" REPLICA IDENTITY FULL;
                CREATE FUNCTION "Sales Area".stamp() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$;
                CREATE TRIGGER "Stamp It" AFTER INSERT OR UPDATE OF note ON "Sales Area"."Order Lines"
                    FOR EACH ROW WHEN (NEW.note IS NOT NULL) EXECUTE FUNCTION "Sales Area".stamp();
                ALTER TABLE "Sales Area"."Order Lines" DISABLE TRIGGER "Stamp It";
                CREATE TABLE "Sales Area".parent_rows (id serial PRIMARY KEY, label text);
                CREATE TABLE "Sales Area".child_rows (extra integer CHECK (extra > 0)) INHERITS ("Sales Area".parent_rows);
                CREATE TABLE "Sales Area".pairs OF "Sales Area".pair (left_value WITH OPTIONS DEFAULT 7 NOT NULL, PRIMARY KEY (left_value));
                ALTER TABLE "Sales Area".pairs ADD CONSTRAINT pairs_line_fkey FOREIGN KEY (left_value) REFERENCES "Sales Area"."Order Lines" ("Line No") NOT VALID;
                CREATE UNLOGGED TABLE "Sales Area".scratch (key text PRIMARY KEY, seen timestamptz DEFAULT now());
                CREATE SEQUENCE "Sales Area".ticket AS smallint INCREMENT BY -1 START WITH -10 MINVALUE -1000 MAXVALUE -1 CYCLE;
                CREATE TABLE "Sales Area".ledger (
                    id bigint NOT NULL, region text NOT NULL, booked date NOT NULL, amount numeric, PRIMARY KEY (id, region, booked)
                ) PARTITION BY LIST (region);
                CREATE TABLE "Sales Area".ledger_north PARTITION OF "Sales Area".ledger FOR VALUES IN ('north', 'arctic') PARTITION BY RANGE (booked);
                CREATE TABLE "Sales Area".ledger_north_2026 PARTITION OF "Sales Area".ledger_north FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');
                CREATE TABLE "Sales Area".ledger_rest PARTITION OF "Sales Area".ledger DEFAULT;
                ALTER TABLE "Sales Area".ledger_rest ADD CONSTRAINT rest_positive CHECK (amount >= 0);
                CREATE INDEX ledger_booked ON "Sales Area".ledger (booked);
                CREATE VIEW "Sales Area".checked_lines WITH (security_barrier = true) AS
                    SELECT "Line No", "user", note FROM "Sales Area"."Order Lines" WHERE note IS NOT NULL WITH LOCAL CHECK OPTION;
                ALTER VIEW "Sales Area".checked_lines ALTER COLUMN note SET DEFAULT 'none';
                COMMENT ON VIEW "Sales Area".checked_lines IS 'Lines with a note.';
                CREATE MATERIALIZED VIEW "Sales Area".mood_counts AS SELECT mood, count(*) AS lines FROM "Sales Area"."Order Lines" GROUP BY mood WITH NO DATA;
                """, in: database)
            if version >= 140_000 {
                _ = try await session.execute("CREATE TYPE \"Sales Area\".span AS RANGE (SUBTYPE = date, MULTIRANGE_TYPE_NAME = \"Sales Area\".spans)",
                                              in: database)
            }
            if version >= 180_000 {
                _ = try await session.execute("ALTER TABLE \"Sales Area\".scratch ADD COLUMN key_length integer GENERATED ALWAYS AS (length(key)) VIRTUAL",
                                              in: database)
                let scratch = try await PostgresDDL.definition(of: .relation(PGRelationRef(database: database, schema: "Sales Area", name: "scratch")),
                                                               session: session)
                #expect(scratch.contains("    key_length integer GENERATED ALWAYS AS (length(key)) VIRTUAL,\n"))
            }
            // A foreign table, where the server has file_fdw (its functions are the extension's, and stay out of the lists).
            let foreignServer = "CREATE EXTENSION IF NOT EXISTS file_fdw; CREATE SERVER pug_files FOREIGN DATA WRAPPER file_fdw;"
            let hasForeignTables = (try? await session.execute(foreignServer, in: database)) != nil
            if hasForeignTables {
                _ = try await session.execute("""
                    CREATE FOREIGN TABLE "Sales Area".imported (id integer OPTIONS (force_not_null 'true'), label text NOT NULL)
                        SERVER pug_files OPTIONS (filename '/dev/null', format 'csv');
                    COMMENT ON FOREIGN TABLE "Sales Area".imported IS 'Nothing to import.';
                    """, in: database)
                let functions = try await PostgresCatalog.functions(in: "public", database: database, session: session)
                #expect(functions.isEmpty)
                let ddl = try await PostgresDDL.definition(of: .relation(PGRelationRef(database: database, schema: "Sales Area", name: "imported")),
                                                           session: session)
                #expect(ddl.hasPrefix("""
                    CREATE FOREIGN TABLE "Sales Area".imported (
                        id integer OPTIONS (force_not_null 'true'),
                        label text NOT NULL
                    )
                    SERVER pug_files
                    OPTIONS (filename '/dev/null', format 'csv');
                    """))
            }
            let lines = try await PostgresDDL.definition(of: .relation(PGRelationRef(database: database, schema: "Sales Area", name: "Order Lines")),
                                                         session: session)
            #expect(lines.contains("ALTER TABLE ONLY \"Sales Area\".\"Order Lines\" ADD CONSTRAINT \"Note Short\" CHECK ((length((note)::text) < 30)) NOT VALID;"))
            #expect(lines.contains("CREATE POLICY own_lines ON \"Sales Area\".\"Order Lines\" AS RESTRICTIVE FOR SELECT USING ((\"user\" = CURRENT_USER));"))
            #expect(lines.contains("ALTER TABLE \"Sales Area\".\"Order Lines\" DISABLE TRIGGER \"Stamp It\";"))
            try await Self.roundTrip(session, database, prepare: hasForeignTables ? foreignServer : nil)
        }
    }

    @Test("Indexes, triggers and constraints are written on their own, and make themselves again")
    func partsOnTheirOwn() async throws {
        try await PGLive.withSampleDatabase { session, database in
            let orders = PGRelationRef(database: database, schema: "public", name: "orders")
            let products = PGRelationRef(database: database, schema: "public", name: "products")
            let reviews = PGRelationRef(database: database, schema: "public", name: "reviews")
            let events = PGRelationRef(database: database, schema: "public", name: "events")
            let parts: [(PGObjectRef, String)] = [
                (.index(orders, name: "orders_open_idx"), "DROP INDEX public.orders_open_idx"),
                (.index(events, name: "events_kind_occurred_at_idx"), "DROP INDEX public.events_kind_occurred_at_idx"),
                (.trigger(products, name: "products_set_updated_at"), "DROP TRIGGER products_set_updated_at ON public.products"),
                (.constraint(reviews, name: "reviews_rating_check"), "ALTER TABLE public.reviews DROP CONSTRAINT reviews_rating_check"),
                (.constraint(orders, name: "orders_customer_id_fkey"), "ALTER TABLE public.orders DROP CONSTRAINT orders_customer_id_fkey"),
            ]
            for (part, drop) in parts {
                let ddl = try await PostgresDDL.definition(of: part, session: session)
                _ = try await session.execute(drop + ";\n" + ddl, in: database)
                #expect(try await PostgresDDL.definition(of: part, session: session) == ddl)
            }
            let index = try await PostgresDDL.definition(of: .index(events, name: "events_kind_occurred_at_idx"), session: session)
            #expect(index == "CREATE INDEX events_kind_occurred_at_idx ON public.events USING btree (kind, occurred_at DESC);\n")
            let constraint = try await PostgresDDL.definition(of: .constraint(reviews, name: "reviews_rating_check"), session: session)
            #expect(constraint == """
                ALTER TABLE public.reviews ADD CONSTRAINT reviews_rating_check CHECK (((rating >= 1) AND (rating <= 5)));

                COMMENT ON CONSTRAINT reviews_rating_check ON public.reviews IS 'Ratings are 1 to 5 paws.';

                """)
            // The partitions got their indexes back from the parent's.
            let partition = try await PostgresCatalog.details(of: PGRelationRef(database: database, schema: "public", name: "events_2026_03"), session: session)
            #expect(partition.indexes.count == 2)
        }
    }

    @Test("A role's attributes, memberships, settings and comment come back from its DDL")
    func roleRoundTrip() async throws {
        let admin = try await PGLive.session()
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let group = "puggledb_group_\(suffix)"
        let role = "puggledb_Role \(suffix)"
        let quotedRole = PostgresSQL.quoteIdentifier(role)
        let database = admin.profile.initialDatabase
        func drop() async {
            _ = try? await admin.execute("DROP ROLE IF EXISTS \(quotedRole); DROP ROLE IF EXISTS \(group)", in: database)
        }
        do {
            _ = try await admin.execute("""
                CREATE ROLE \(group) NOLOGIN;
                CREATE ROLE \(quotedRole) LOGIN CREATEDB NOINHERIT CONNECTION LIMIT 3 VALID UNTIL '2030-01-01 00:00:00+00';
                GRANT \(group) TO \(quotedRole) WITH ADMIN OPTION;
                ALTER ROLE \(quotedRole) SET search_path TO "Sales Area", public;
                ALTER ROLE \(quotedRole) SET work_mem TO '8MB';
                ALTER ROLE \(quotedRole) IN DATABASE \(PostgresSQL.quoteIdentifier(database)) SET statement_timeout TO '5s';
                COMMENT ON ROLE \(quotedRole) IS 'Made by a test; it''s gone after.';
                """, in: database)
            let ddl = try await PostgresDDL.definition(of: .role(role), session: admin)
            #expect(ddl.hasPrefix("CREATE ROLE \(quotedRole) WITH NOSUPERUSER CREATEDB NOCREATEROLE NOINHERIT LOGIN NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 3 VALID UNTIL '2030-01-01"))
            #expect(ddl.contains("GRANT \(group) TO \(quotedRole) WITH ADMIN OPTION"))
            #expect(ddl.contains("ALTER ROLE \(quotedRole) SET search_path TO 'Sales Area', 'public';"))
            #expect(!ddl.lowercased().contains("password"))
            _ = try await admin.execute("DROP ROLE \(quotedRole)", in: database)
            _ = try await admin.execute(ddl, in: database)
            #expect(try await PostgresDDL.definition(of: .role(role), session: admin) == ddl)
        } catch {
            await drop()
            await admin.disconnect()
            throw error
        }
        await drop()
        await admin.disconnect()
    }

    @Test("A database's DDL makes a database with the same encoding, locale, limits and settings")
    func databaseRoundTrip() async throws {
        try await PGLive.withScratchDatabase { session, database in
            let admin = try await PGLive.session()
            let copy = database + "_copy"
            do {
                _ = try await admin.execute("""
                    ALTER DATABASE \(database) CONNECTION LIMIT 7;
                    ALTER DATABASE \(database) SET work_mem TO '16MB';
                    COMMENT ON DATABASE \(database) IS 'A scratch database.';
                    """, in: admin.profile.initialDatabase)
                let ddl = try await PostgresDDL.definition(of: .database(database), session: admin)
                #expect(ddl.hasPrefix("CREATE DATABASE \(database) WITH\n    TEMPLATE = template0\n    ENCODING = "))
                #expect(ddl.contains("CONNECTION LIMIT = 7"))
                // CREATE DATABASE runs by itself, outside a transaction.
                let statements = ddl.replacingOccurrences(of: database, with: copy).components(separatedBy: ";\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                for statement in statements where !statement.isEmpty {
                    _ = try await admin.execute(statement, in: admin.profile.initialDatabase)
                }
                let copied = try await PostgresDDL.definition(of: .database(copy), session: admin)
                #expect(copied == ddl.replacingOccurrences(of: database, with: copy))
            } catch {
                _ = try? await admin.execute("DROP DATABASE IF EXISTS \(copy)", in: admin.profile.initialDatabase)
                await admin.disconnect()
                throw error
            }
            _ = try? await admin.execute("DROP DATABASE IF EXISTS \(copy)", in: admin.profile.initialDatabase)
            await admin.disconnect()
        }
    }

    @Test("Schemas, extensions and sequences on their own, and objects that aren't there")
    func smallObjects() async throws {
        try await PGLive.withSampleDatabase { session, database in
            #expect(try await PostgresDDL.definition(of: .schema(database: database, name: "analytics"), session: session) == """
                CREATE SCHEMA analytics AUTHORIZATION \(PostgresSQL.quoteIdentifier(session.user));

                COMMENT ON SCHEMA analytics IS 'Reports made from the shop''s orders.';

                """)
            let plpgsql = try await PostgresDDL.definition(of: .extensionNamed(database: database, name: "plpgsql"), session: session)
            #expect(plpgsql.hasPrefix("CREATE EXTENSION IF NOT EXISTS plpgsql WITH SCHEMA pg_catalog VERSION '"))
            _ = try await session.execute(plpgsql, in: database)
            let identity = try await PostgresDDL.definition(of: .relation(PGRelationRef(database: database, schema: "public", name: "customers_id_seq")),
                                                            session: session)
            #expect(identity == "ALTER TABLE public.customers ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (SEQUENCE NAME public.customers_id_seq);\n")
            let serial = try await PostgresDDL.definition(of: .relation(PGRelationRef(database: database, schema: "public", name: "products_id_seq")),
                                                          session: session)
            #expect(serial.contains("ALTER SEQUENCE public.products_id_seq OWNED BY public.products.id;"))
            let invoice = try await PostgresDDL.definition(of: .relation(PGRelationRef(database: database, schema: "public", name: "invoice_number")),
                                                           session: session)
            #expect(invoice.hasPrefix("CREATE SEQUENCE public.invoice_number\n    START WITH 10001\n"))
            // DDL reads with no search path, for its transaction only: the pooled connections keep theirs.
            let before = try await session.query("SHOW search_path", in: database).rows.first?.first ?? nil
            _ = try await withThrowingTaskGroup(of: String.self) { group in
                for _ in 0..<4 {
                    group.addTask { try await PostgresDDL.definition(of: .relation(PGRelationRef(database: database, schema: "public", name: "orders")),
                                                                    session: session) }
                }
                return try await group.reduce(into: [String]()) { $0.append($1) }
            }
            for _ in 0..<4 {
                #expect(try await session.query("SHOW search_path", in: database).rows.first?.first ?? nil == before)
            }
            let orders = try await PostgresCatalog.columns(of: PGRelationRef(database: database, schema: "public", name: "orders"), session: session)
            #expect(orders.first { $0.name == "invoice_number" }?.defaultExpression == "nextval('invoice_number'::regclass)")
            for missing: PGObjectRef in [.relation(PGRelationRef(database: database, schema: "public", name: "nope")), .schema(database: database, name: "nope"),
                                         .function(database: database, oid: 1), .type(database: database, oid: 1), .role("puggledb_nobody"),
                                         .database("puggledb_nothing"), .extensionNamed(database: database, name: "nope"),
                                         .index(PGRelationRef(database: database, schema: "public", name: "orders"), name: "nope")] {
                await #expect(throws: PGError.self, "\(missing)") { _ = try await PostgresDDL.definition(of: missing, session: session) }
            }
        }
    }
}
