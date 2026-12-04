import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog against a real server (`PUGGLEDB_LIVE_PG_URI`, PostgreSQL 12 or later), over the pug shop sample in a
/// database of its own.
@Suite("Live: PostgreSQL catalog", .enabled(if: PGLive.isAvailable), .inPGTurns, .timeLimit(.minutes(3)))
struct PGCatalogLiveTests {
    @Test("Schemas list the shop's and the system's, the system's marked")
    func schemas() async throws {
        try await PGLive.withSampleDatabase { session, database in
            let schemas = try await PostgresCatalog.schemas(in: database, session: session)
            let byName = Dictionary(uniqueKeysWithValues: schemas.map { ($0.name, $0) })
            #expect(byName["public"]?.isSystem == false)
            #expect(byName["analytics"]?.isSystem == false)
            #expect(byName["analytics"]?.comment == "Reports made from the shop's orders.")
            #expect(byName["analytics"]?.owner == session.user)
            for system in ["pg_catalog", "information_schema", "pg_toast"] {
                #expect(byName[system]?.isSystem == true, "\(system)")
            }
            #expect(schemas.map(\.name) == schemas.map(\.name).sorted())
        }
    }

    @Test("Relations come in name order with partitions after their parent, with kinds, estimates, sizes and comments")
    func relations() async throws {
        try await PGLive.withSampleDatabase { session, database in
            let relations = try await PostgresCatalog.relations(in: "public", database: database, session: session)
            #expect(relations.map(\.ref.name) == [
                "big_spenders", "categories", "customers", "customers_id_seq", "events", "events_2026_01", "events_2026_02", "events_2026_03",
                "events_2026_04", "events_2026_05", "events_2026_06", "events_default", "invoice_number", "order_items", "orders",
                "orders_id_seq", "products", "products_id_seq", "promotions", "promotions_id_seq", "reviews", "reviews_id_seq",
            ])
            let byName = Dictionary(uniqueKeysWithValues: relations.map { ($0.ref.name, $0) })
            #expect(byName["big_spenders"]?.kind == .view)
            #expect(byName["big_spenders"]?.totalSize == nil)
            #expect(byName["big_spenders"]?.estimatedRows == -1)
            #expect(byName["events"]?.kind == .partitionedTable)
            #expect(byName["invoice_number"]?.kind == .sequence)
            #expect(byName["invoice_number"]?.comment == "Invoice numbers, given out when an order is paid.")
            #expect(byName["events_2026_03"]?.partitionOf == "events")
            #expect(byName["events"]?.partitionOf == nil)
            // The sample is analyzed as it loads: estimates are the row counts, a partitioned table's its partitions' sum.
            #expect(byName["customers"]?.estimatedRows == 40)
            #expect(byName["order_items"]?.estimatedRows == 600)
            #expect(byName["events"]?.estimatedRows == 300)
            #expect(byName["events_2026_01"]?.estimatedRows == 57)
            #expect((byName["customers"]?.totalSize ?? 0) > 0)
            #expect((byName["events"]?.totalSize ?? 0) >= (byName["events_2026_01"]?.totalSize ?? 0) * 7)
            #expect(byName["customers"]?.comment == "People who shop for their pugs.")
            #expect(byName["customers"]?.owner == session.user)
            #expect((byName["customers"]?.oid ?? 0) >= 16_384)
            #expect(byName["customers"]?.ref == PGRelationRef(database: database, schema: "public", name: "customers"))

            let analytics = try await PostgresCatalog.relations(in: "analytics", database: database, session: session)
            #expect(analytics.map(\.ref.name) == ["daily_sales"])
            #expect(analytics.first?.kind == .materializedView)
            #expect(analytics.first?.estimatedRows == 149)
        }
    }

    @Test("All relations come at once by schema, the system's included, without sizes")
    func allRelations() async throws {
        try await PGLive.withSampleDatabase { session, database in
            let all = try await PostgresCatalog.allRelations(in: database, session: session)
            let names = Set(all.map { $0.ref.schema + "." + $0.ref.name })
            #expect(names.isSuperset(of: ["public.customers", "public.events_2026_01", "analytics.daily_sales", "pg_catalog.pg_class",
                                          "information_schema.columns"]))
            #expect(all.allSatisfy { $0.totalSize == nil })
            let schemas = all.map(\.ref.schema)
            #expect(schemas == schemas.sorted())
            let publicNames = all.filter { $0.ref.schema == "public" }.map(\.ref.name)
            let inSchema = try await PostgresCatalog.relations(in: "public", database: database, session: session).map(\.ref.name)
            #expect(publicNames == inSchema)
        }
    }

    @Test("Columns carry format_type's names, defaults, identity, generation, keys, references, comments and their types")
    func columns() async throws {
        try await PGLive.withSampleDatabase { session, database in
            func columns(_ name: String) async throws -> [String: PGColumnInfo] {
                let list = try await PostgresCatalog.columns(of: PGRelationRef(database: database, schema: "public", name: name), session: session)
                #expect(list.map(\.position) == Array(1...list.count))
                return Dictionary(uniqueKeysWithValues: list.map { ($0.name, $0) })
            }
            let customers = try await columns("customers")
            #expect(customers["id"]?.identity == .always)
            #expect(customers["id"]?.isPrimaryKey == true)
            #expect(customers["id"]?.isNullable == false)
            #expect(customers["email"]?.type.name == "email_address")
            #expect(customers["email"]?.type.category == .text)
            #expect(customers["country"]?.type.name == "character(2)")
            #expect(customers["country"]?.defaultExpression == "'US'::bpchar")
            #expect(customers["tags"]?.type == PGType(oid: 1009, name: "text[]", category: .array, elementOID: 25))
            #expect(customers["preferences"]?.type.category == .json)
            #expect(customers["loyalty_points"]?.comment == "Points earned on orders, spent on treats.")
            #expect(customers["city"]?.isNullable == true)
            #expect(customers["city"]?.mayBeOmitted == true)
            #expect(customers["name"]?.mayBeOmitted == false)

            let orders = try await columns("orders")
            #expect(orders["id"]?.identity == .byDefault)
            #expect(orders["status"]?.type.category == .enumeration)
            #expect(orders["status"]?.type.enumLabels == ["pending", "paid", "shipped", "delivered", "cancelled"])
            #expect(orders["status"]?.defaultExpression == "'pending'::order_status")
            #expect(orders["customer_id"]?.references == PGForeignKeyTarget(table: PGRelationRef(database: database, schema: "public", name: "customers"),
                                                                            columns: ["id"]))
            #expect(orders["shipping_address"]?.type.category == .composite)
            #expect(orders["invoice_number"]?.defaultExpression == "nextval('invoice_number'::regclass)")

            let items = try await columns("order_items")
            #expect(items["line_total"]?.generatedExpression == "((quantity)::numeric * unit_price)")
            #expect(items["line_total"]?.defaultExpression == nil)
            #expect(items["order_id"]?.isPrimaryKey == true && items["product_id"]?.isPrimaryKey == true)
            #expect(items["unit_price"]?.type.name == "numeric(10,2)")

            let products = try await columns("products")
            #expect(products["id"]?.defaultExpression == "nextval('products_id_seq'::regclass)")
            #expect(products["thumbnail"]?.type.category == .binary)

            let promotions = try await columns("promotions")
            #expect(promotions["price_band"]?.type.category == .range)
            #expect(promotions["valid_during"]?.type.name == "tstzrange")

            await #expect(throws: PGError.self) {
                _ = try await PostgresCatalog.columns(of: PGRelationRef(database: database, schema: "public", name: "nope"), session: session)
            }
        }
    }

    @Test("A column's own collation and quoted names come back as they are")
    func collationsAndOddNames() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute("""
                CREATE SCHEMA "Odd Schema";
                CREATE TABLE "Odd Schema"."Order Lines" ("Line No" integer PRIMARY KEY, code text COLLATE "C", "user" text);
                """, in: database)
            let ref = PGRelationRef(database: database, schema: "Odd Schema", name: "Order Lines")
            let columns = try await PostgresCatalog.columns(of: ref, session: session)
            #expect(columns.map(\.name) == ["Line No", "code", "user"])
            #expect(columns[1].collation == "C")
            #expect(columns[2].collation == nil)
            let relations = try await PostgresCatalog.relations(in: "Odd Schema", database: database, session: session)
            #expect(relations.map(\.ref.name) == ["Order Lines"])
            let details = try await PostgresCatalog.details(of: ref, session: session)
            #expect(details.rowIdentity == ["Line No"])
        }
    }

    @Test("Columns of a whole schema come keyed by relation, views and partitions included")
    func columnsByRelation() async throws {
        try await PGLive.withSampleDatabase { session, database in
            let byRelation = try await PostgresCatalog.columnsByRelation(in: "public", database: database, session: session)
            #expect(byRelation[ScalarName("customers")]?.count == 13)
            #expect(byRelation[ScalarName("big_spenders")]?.map(\.name) == ["id", "name", "email", "orders", "total_spent"])
            #expect(byRelation[ScalarName("events_2026_02")]?.count == 6)
            #expect(byRelation[ScalarName("customers_id_seq")] == nil)
            #expect(byRelation[ScalarName("orders")]?.first { $0.name == "status" }?.type.enumLabels?.first == "pending")
        }
    }

    @Test("Details hold constraints with their actions, indexes, triggers, what refers to the table, and sizes")
    func details() async throws {
        try await PGLive.withSampleDatabase { session, database in
            func ref(_ name: String, _ schema: String = "public") -> PGRelationRef { PGRelationRef(database: database, schema: schema, name: name) }

            let reviews = try await PostgresCatalog.details(of: ref("reviews"), session: session)
            #expect(reviews.constraints.filter { $0.kind != .notNull }.map(\.name) == [
                "reviews_pkey", "reviews_product_id_customer_id_key", "reviews_customer_id_fkey", "reviews_product_id_fkey", "reviews_rating_check",
            ])
            // From PostgreSQL 18 a column's NOT NULL is a constraint too, listed last.
            let notNulls = reviews.constraints.filter { $0.kind == .notNull }
            if session.serverVersion.number >= 180_000 {
                #expect(notNulls.map(\.columns) == [["created_at"], ["id"], ["product_id"], ["rating"], ["title"]])
                #expect(reviews.constraints.suffix(notNulls.count).allSatisfy { $0.kind == .notNull })
            } else {
                #expect(notNulls.isEmpty)
            }
            let byName = Dictionary(uniqueKeysWithValues: reviews.constraints.map { ($0.name, $0) })
            let customerKey = try #require(byName["reviews_customer_id_fkey"])
            #expect(customerKey.kind == .foreignKey)
            #expect(customerKey.foreignKey == PGForeignKeyTarget(table: ref("customers"), columns: ["id"]))
            #expect(customerKey.onDelete == .setNull && customerKey.onUpdate == .noAction)
            #expect(customerKey.definition == "FOREIGN KEY (customer_id) REFERENCES customers(id) ON DELETE SET NULL")
            #expect(byName["reviews_product_id_fkey"]?.onDelete == .cascade)
            #expect(byName["reviews_product_id_customer_id_key"]?.kind == .unique)
            #expect(byName["reviews_product_id_customer_id_key"]?.columns == ["product_id", "customer_id"])
            #expect(byName["reviews_rating_check"]?.kind == .check && byName["reviews_rating_check"]?.comment == "Ratings are 1 to 5 paws.")
            #expect(byName["reviews_rating_check"]?.definition == "CHECK (rating >= 1 AND rating <= 5)")
            #expect(reviews.rowIdentity == ["id"])
            #expect((reviews.tableSize ?? 0) > 0 && (reviews.indexesSize ?? 0) > 0)
            #expect(reviews.viewDefinition == nil)

            let categories = try await PostgresCatalog.details(of: ref("categories"), session: session)
            #expect(categories.constraints.first { $0.kind == .foreignKey }?.isDeferrable == true)
            #expect(categories.referencedBy.map(\.table.name) == ["categories", "products"])

            let customers = try await PostgresCatalog.details(of: ref("customers"), session: session)
            #expect(customers.referencedBy.map(\.constraint) == ["events_customer_id_fkey", "orders_customer_id_fkey", "reviews_customer_id_fkey"])
            #expect(customers.referencedBy.allSatisfy { $0.columns == ["customer_id"] && $0.referencedColumns == ["id"] })
            let indexes = Dictionary(uniqueKeysWithValues: customers.indexes.map { ($0.name, $0) })
            #expect(Set(indexes.keys) == ["customers_email_key", "customers_lower_name_idx", "customers_pkey", "customers_tags_idx"])
            #expect(indexes["customers_pkey"]?.isPrimary == true && indexes["customers_pkey"]?.constraint == "customers_pkey")
            #expect(indexes["customers_email_key"]?.isUnique == true && indexes["customers_email_key"]?.constraint == "customers_email_key")
            #expect(indexes["customers_lower_name_idx"]?.keys == ["lower(name)"])
            #expect(indexes["customers_lower_name_idx"]?.constraint == nil)
            #expect(indexes["customers_tags_idx"]?.method == "gin")
            #expect(indexes["customers_tags_idx"]?.definition == "CREATE INDEX customers_tags_idx ON customers USING gin (tags)")
            #expect(customers.indexes.allSatisfy { $0.isValid && ($0.size ?? 0) > 0 && $0.scans != nil })
            #expect(customers.triggers.map(\.name) == ["customers_set_updated_at"])
            #expect(customers.triggers.first?.function == "public.set_updated_at")
            #expect(customers.triggers.first?.comment == "Keeps updated_at current.")
            #expect(customers.triggers.first?.isEnabled == true)

            let orders = try await PostgresCatalog.details(of: ref("orders"), session: session)
            let open = orders.indexes.first { $0.name == "orders_open_idx" }
            #expect(open?.predicate == "status = ANY (ARRAY['pending'::order_status, 'paid'::order_status])")
            #expect(open?.comment == "Orders still to ship, oldest first.")

            let items = try await PostgresCatalog.details(of: ref("order_items"), session: session)
            #expect(items.indexes.first { $0.name == "order_items_product_id_idx" }?.keys == ["product_id"])
            #expect(items.rowIdentity == ["order_id", "product_id"])

            let products = try await PostgresCatalog.details(of: ref("products"), session: session)
            #expect(products.triggers.first?.definition.contains("WHEN ((old.* IS DISTINCT FROM new.*))") == true
                    || products.triggers.first?.definition.contains("WHEN (old.* IS DISTINCT FROM new.*)") == true)
            #expect(products.indexes.first { $0.name == "products_attributes_idx" }?.definition.contains("jsonb_path_ops") == true)

            let promotions = try await PostgresCatalog.details(of: ref("promotions"), session: session)
            #expect(promotions.constraints.first { $0.name == "promotions_no_overlap" }?.kind == .exclusion)
            #expect(promotions.indexes.first { $0.name == "promotions_no_overlap" }?.method == "gist")

            let events = try await PostgresCatalog.details(of: ref("events"), session: session)
            #expect(events.relation.kind == .partitionedTable)
            #expect(events.indexes.map(\.name) == ["events_kind_occurred_at_idx", "events_pkey"])
            #expect(events.indexes.allSatisfy { ($0.size ?? 0) > 0 })
            #expect((events.tableSize ?? 0) > 0)
            let partition = try await PostgresCatalog.details(of: ref("events_2026_01"), session: session)
            #expect(partition.relation.partitionOf == "events")
            #expect(partition.constraints.contains { $0.kind == .primaryKey })

            let view = try await PostgresCatalog.details(of: ref("big_spenders"), session: session)
            #expect(view.relation.kind == .view)
            #expect(view.viewDefinition?.contains("HAVING sum(i.line_total) > 2000::numeric") == true)
            #expect(view.tableSize == nil && view.indexes.isEmpty && view.rowIdentity.isEmpty)

            let sales = try await PostgresCatalog.details(of: ref("daily_sales", "analytics"), session: session)
            #expect(sales.relation.kind == .materializedView)
            #expect(sales.indexes.map(\.name) == ["daily_sales_day_idx"])
            #expect(sales.viewDefinition?.contains("GROUP BY") == true)

            await #expect(throws: PGError.self) { _ = try await PostgresCatalog.details(of: ref("missing"), session: session) }
        }
    }

    @Test("Functions list kinds, identity arguments, results and languages, without a range's own constructors")
    func functions() async throws {
        try await PGLive.withSampleDatabase { session, database in
            let functions = try await PostgresCatalog.functions(in: "public", database: database, session: session)
            #expect(functions.map(\.name) == ["award_loyalty_points", "customer_lifetime_value", "loyalty_tier", "set_updated_at", "top_products"])
            let byName = Dictionary(uniqueKeysWithValues: functions.map { ($0.name, $0) })
            #expect(byName["award_loyalty_points"]?.kind == .procedure)
            #expect(byName["award_loyalty_points"]?.result == "")
            #expect(byName["award_loyalty_points"]?.comment == "Adds loyalty points to a customer.")
            #expect(byName["customer_lifetime_value"]?.arguments == "p_customer_id integer")
            #expect(byName["customer_lifetime_value"]?.result == "numeric")
            #expect(byName["customer_lifetime_value"]?.language == "sql")
            #expect(byName["customer_lifetime_value"]?.signature == "customer_lifetime_value(p_customer_id integer)")
            #expect(byName["loyalty_tier"]?.language == "plpgsql")
            #expect(byName["set_updated_at"]?.result == "trigger")
            #expect(byName["top_products"]?.result == "TABLE(product_id integer, name text, units_sold bigint)")
            #expect(byName["top_products"]?.arguments == "how_many integer")
            let analytics = try await PostgresCatalog.functions(in: "analytics", database: database, session: session)
            #expect(analytics.map(\.signature) == ["revenue_between(first_day date, last_day date)"])
            let catalog = try await PostgresCatalog.functions(in: "pg_catalog", database: database, session: session)
            #expect(catalog.contains { $0.name == "count" && $0.kind == .aggregate })
            #expect(catalog.contains { $0.name == "row_number" && $0.kind == .window })
        }
    }

    @Test("User types: the enum's labels, the domain's base and check, the composite's attributes, the range's subtype")
    func userTypes() async throws {
        try await PGLive.withSampleDatabase { session, database in
            let types = try await PostgresCatalog.types(in: "public", database: database, session: session)
            #expect(types.map(\.name) == ["address", "email_address", "order_status", "price_range"])
            let byName = Dictionary(uniqueKeysWithValues: types.map { ($0.name, $0) })
            #expect(byName["order_status"]?.kind == .enumeration)
            #expect(byName["order_status"]?.details == ["pending", "paid", "shipped", "delivered", "cancelled"])
            #expect(byName["email_address"]?.kind == .domain)
            #expect(byName["email_address"]?.details.first == "text")
            #expect(byName["email_address"]?.details.last?.hasPrefix("CONSTRAINT email_address_check CHECK (VALUE ~") == true)
            #expect(byName["address"]?.kind == .composite)
            #expect(byName["address"]?.details == ["street text", "city text", "postal_code text", "country character(2)"])
            #expect(byName["price_range"]?.kind == .range)
            #expect(byName["price_range"]?.details.first == "SUBTYPE = numeric")
            #expect(byName["price_range"]?.comment == "Prices from one amount up to another.")
        }
    }

    @Test("Extensions list plpgsql with its version and schema")
    func extensions() async throws {
        try await PGLive.withSampleDatabase { session, database in
            let extensions = try await PostgresCatalog.extensions(in: database, session: session)
            #expect(extensions.contains { $0.name == "plpgsql" && $0.schema == "pg_catalog" && !$0.version.isEmpty })
        }
    }

    @Test("Result column types: built-in ones without a query, user types from the catalog, domains as their base")
    func typesByOID() async throws {
        try await PGLive.withSampleDatabase { session, database in
            let result = try await session.query("""
                SELECT o.id, o.status, o.shipping_address, c.email, c.tags, ARRAY[o.status] AS statuses, p.price_band, now() AS at
                FROM orders o JOIN customers c ON c.id = o.customer_id JOIN promotions p ON true LIMIT 1
                """, in: database)
            let oids = Set(result.columns.map(\.typeOID) + [99_999])
            let types = try await PostgresCatalog.types(oids: oids, database: database, session: session)
            func type(_ column: String) -> PGType? {
                result.columns.first { $0.name == column }.flatMap { types[$0.typeOID] }
            }
            #expect(type("id") == PGType(oid: 23, name: "integer", category: .integer))
            #expect(type("status")?.name == "order_status")
            #expect(type("status")?.enumLabels?.count == 5)
            #expect(type("shipping_address")?.category == .composite)
            // A result describes a domain's column by its base type.
            #expect(type("email") == PGType(oid: 25, name: "text", category: .text))
            let domainOID = try await session.query("SELECT 'public.email_address'::pg_catalog.regtype::pg_catalog.oid AS oid", in: database)
                .rows.first?.first.flatMap { $0 }.flatMap { UInt32($0) } ?? 0
            let domain = try await PostgresCatalog.types(oids: [domainOID], database: database, session: session)[domainOID]
            #expect(domain == PGType(oid: domainOID, name: "email_address", category: .text))
            #expect(type("tags")?.elementOID == 25)
            #expect(type("statuses")?.category == .array)
            #expect(type("statuses")?.elementOID == result.columns.first { $0.name == "status" }?.typeOID)
            #expect(type("statuses")?.name == "order_status[]")
            #expect(type("price_band")?.category == .range)
            #expect(type("at")?.name == "timestamp with time zone")
            #expect(types[99_999] == nil)
            // Every built-in type PuggleDB knows is named as format_type names it.
            let builtins = try await session.query("SELECT oid, pg_catalog.format_type(oid, NULL) AS name FROM pg_catalog.pg_type WHERE oid < 10000",
                                                   in: database)
            for row in builtins.rows {
                guard let oid = UInt32(row[0] ?? ""), let known = PGType.builtin(oid) else { continue }
                #expect(known.name == row[1], "OID \(oid)")
            }
        }
    }

    @Test("An exact count counts every row, and a count past its time limit is cancelled by the server")
    func exactRowCount() async throws {
        try await PGLive.withSampleDatabase { session, database in
            for (name, count) in PGSample.rowCounts {
                let parts = name.split(separator: ".").map(String.init)
                let ref = PGRelationRef(database: database, schema: parts[0], name: parts[1])
                #expect(try await PostgresCatalog.exactRowCount(of: ref, session: session, timeout: .seconds(10)) == Int64(count), "\(name)")
            }
            _ = try await session.execute("CREATE VIEW slow AS SELECT g FROM generate_series(1, 3) AS g WHERE pg_sleep(1) IS NOT NULL", in: database)
            let started = ContinuousClock.now
            do {
                _ = try await PostgresCatalog.exactRowCount(of: PGRelationRef(database: database, schema: "public", name: "slow"), session: session,
                                                            timeout: .milliseconds(300))
                Issue.record("The count should have been cancelled.")
            } catch let error as PGError {
                #expect(error.code == "57014")
            }
            #expect(ContinuousClock.now - started < .seconds(2))
        }
    }
}
