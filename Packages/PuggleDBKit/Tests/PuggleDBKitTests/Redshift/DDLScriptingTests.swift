import Foundation
import Testing
@testable import PuggleDBKit

/// Script As, Generate Scripts and dependencies for Amazon Redshift, with the catalog's statements, details and grants
/// given by the test, and rows from a scripted session.
@Suite("Redshift DDL scripting")
struct RedshiftDDLScriptingTests {
    let orders = RelationalObjectRef(database: "dev", schema: "sales", name: "orders")
    let customers = RelationalObjectRef(database: "dev", schema: "sales", name: "customers")
    let recent = RelationalObjectRef(database: "dev", schema: "sales", name: "recent")
    let busy = RelationalObjectRef(database: "dev", schema: "sales", name: "busy")
    let tax = RelationalRoutine(database: "dev", schema: "sales", name: "tax", kind: .function, arguments: "amount numeric(12,2), region varchar")
    let refresh = RelationalRoutine(database: "dev", schema: "sales", name: "refresh_all", kind: .procedure,
                                    arguments: "days IN integer, total OUT bigint, note INOUT varchar(256)")

    static let ordersShown = """
        CREATE TABLE sales.orders (
            id bigint NOT NULL identity(1, 1) ENCODE az64,
            customer_id integer ENCODE az64 REFERENCES sales.customers(id),
            note character varying(100) ENCODE lzo,
            PRIMARY KEY (id)
        )
        DISTSTYLE AUTO;
        """
    static let customersShown = "CREATE TABLE sales.customers (\n    id integer NOT NULL ENCODE az64,\n    name character varying(40) ENCODE lzo,\n    PRIMARY KEY (id)\n)\nDISTSTYLE AUTO;"

    var ordersDetails: RelationalTableDetails {
        RelationalTableDetails(object: RelationalObject(ref: orders, kind: .table, owner: "ann", comment: "Every order"), columns: [
            RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "bigint", category: .integer), isNullable: false, identity: .always),
            RelationalColumnInfo(name: "customer_id", position: 2, type: RelationalColumnType(name: "integer", category: .integer)),
            RelationalColumnInfo(name: "note", position: 3, type: RelationalColumnType(name: "character varying(100)", category: .text), comment: "Free text"),
        ], constraints: [
            RelationalConstraint(name: "orders_pkey", kind: .primaryKey, columns: ["id"], comment: "One row an order"),
            RelationalConstraint(name: "orders_customer_id_fkey", kind: .foreignKey, columns: ["customer_id"],
                                 foreignKey: RelationalForeignKeyTarget(table: customers, columns: ["id"])),
        ], referencedBy: [RelationalConstraintReference(table: RelationalObjectRef(database: "dev", schema: "sales", name: "lines"), constraint: "lines_order_fkey",
                                                        columns: ["order_id"], referencedColumns: ["id"])])
    }

    var customersDetails: RelationalTableDetails {
        RelationalTableDetails(object: RelationalObject(ref: customers, kind: .table, owner: "admin"), columns: [
            RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "integer", category: .integer), isNullable: false),
            RelationalColumnInfo(name: "name", position: 2, type: RelationalColumnType(name: "character varying(40)", category: .text)),
        ])
    }

    /// The catalog's answers, by object name.
    func sources(grants: [String: [RedshiftGrant]] = [:]) -> RedshiftDDLSources {
        let definitions = [
            "orders": Self.ordersShown,
            "customers": Self.customersShown,
            "recent": "SELECT o.id, c.name FROM sales.orders o JOIN sales.customers c ON c.id = o.customer_id;",
            "busy": "CREATE MATERIALIZED VIEW sales.busy AS SELECT name, count(*) FROM sales.recent GROUP BY name",
            "tax": "CREATE OR REPLACE FUNCTION sales.tax(numeric(12,2), varchar) RETURNS numeric STABLE AS $$ SELECT $1 * 0.2 $$ LANGUAGE sql",
            "refresh_all": "CREATE OR REPLACE PROCEDURE sales.refresh_all(days IN integer, total OUT bigint, note INOUT varchar(256)) AS $$\nBEGIN\n  total := 0;\nEND;\n$$ LANGUAGE plpgsql",
            "sales": "CREATE SCHEMA sales AUTHORIZATION ann QUOTA 50 GB",
        ]
        let details = [
            "orders": ordersDetails,
            "customers": customersDetails,
            "recent": RelationalTableDetails(object: RelationalObject(ref: recent, kind: .view, owner: "bob", comment: "Last week"), columns: [
                RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "bigint", category: .integer)),
                RelationalColumnInfo(name: "name", position: 2, type: RelationalColumnType(name: "character varying(40)", category: .text), comment: "Who"),
            ]),
            "busy": RelationalTableDetails(object: RelationalObject(ref: busy, kind: .materializedView, owner: "ann"), columns: [
                RelationalColumnInfo(name: "name", position: 1, type: RelationalColumnType(name: "character varying(40)", category: .text)),
                RelationalColumnInfo(name: "count", position: 2, type: RelationalColumnType(name: "bigint", category: .integer)),
            ]),
        ]
        return RedshiftDDLSources(definition: { target, _ in
            guard let text = definitions[target.name] else { throw DatabaseError.configuration(message: "No definition of \(target.name).") }
            return text
        }, details: { ref, _ in
            guard let found = details[ref.name] else { throw DatabaseError.configuration(message: "No details of \(ref.name).") }
            return found
        }, grants: { object, _ in grants[object.name] ?? [] }, schemas: { _, _ in
            [RelationalSchema(name: "sales", owner: "ann", comment: "The shop's"), RelationalSchema(name: "public", owner: "rdsdb")]
        })
    }

    func scripter(_ session: ScriptedRelationalSession = ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), respond: { sql, _, _ in
        [.message(Scripted.error("Not scripted: \(sql)"))]
    }), grants: [String: [RedshiftGrant]] = [:]) -> RedshiftScripter {
        RedshiftScripter(dialect: RedshiftDialect(), session: session, sources: sources(grants: grants))
    }

    @Test("Script As offers each kind of object the scripts Redshift takes for it")
    func kinds() {
        #expect(RedshiftScripter.kinds(for: .object(orders, .table)) == [.create, .drop, .dropAndCreate, .select, .insert, .update, .delete])
        #expect(RedshiftScripter.kinds(for: .object(recent, .view)) == [.create, .alter, .drop, .dropAndCreate, .select])
        #expect(RedshiftScripter.kinds(for: .object(busy, .materializedView)) == [.create, .drop, .dropAndCreate, .select])
        #expect(RedshiftScripter.kinds(for: .routine(tax)) == [.create, .alter, .drop, .dropAndCreate, .select])
        #expect(RedshiftScripter.kinds(for: .routine(refresh)) == [.create, .alter, .drop, .dropAndCreate, .execute])
        #expect(RedshiftScripter.kinds(for: .schema(database: "dev", name: "sales")) == [.create, .drop, .dropAndCreate])
        #expect(RedshiftScripter.kinds(for: .schema(database: "dev", name: "pg_catalog")).isEmpty)
        #expect(RedshiftScripter.kinds(for: .object(RelationalObjectRef(database: "dev", schema: "pg_catalog", name: "pg_class"), .table)) == [.select])
        #expect(RedshiftScripter.kinds(for: .index(orders, "i")).isEmpty)
        #expect(RedshiftDialect().scriptKinds(for: .object(orders, .table)) == RedshiftScripter.kinds(for: .object(orders, .table)))
    }

    @Test("CREATE is the catalog's statement, with the owner, comments and grants the options ask for")
    func create() async throws {
        let grants = ["orders": [
            RedshiftGrant(privilege: "SELECT", object: .table(orders), grantee: .user("bob")),
            RedshiftGrant(privilege: "UPDATE", object: .table(orders), column: "note", grantee: .role("clerks")),
        ]]
        let options = RelationalScriptOptions(includePermissions: true, includeOwner: true)
        let script = try await scripter(grants: grants).script(.create, for: .object(orders, .table), options: options)
        #expect(script == """
            CREATE TABLE sales.orders (
                id bigint NOT NULL identity(1, 1) ENCODE az64,
                customer_id integer ENCODE az64 REFERENCES sales.customers(id),
                note character varying(100) ENCODE lzo,
                PRIMARY KEY (id)
            )
            DISTSTYLE AUTO;

            ALTER TABLE sales.orders OWNER TO ann;

            COMMENT ON TABLE sales.orders IS 'Every order';

            COMMENT ON COLUMN sales.orders.note IS 'Free text';

            COMMENT ON CONSTRAINT orders_pkey ON sales.orders IS 'One row an order';

            GRANT SELECT ON TABLE sales.orders TO bob;

            GRANT UPDATE (note) ON TABLE sales.orders TO ROLE clerks;

            """)
        // Definitions only: nothing read but the statement.
        let bare = try await scripter().script(.create, for: .object(orders, .table), options: RelationalScriptOptions(includeExtendedProperties: false))
        #expect(bare == Self.ordersShown + "\n")
        let checked = try await scripter().script(.create, for: .object(orders, .table),
                                                  options: RelationalScriptOptions(checkExistence: true, includeExtendedProperties: false))
        #expect(checked.hasPrefix("CREATE TABLE IF NOT EXISTS sales.orders (\n"))

        let view = try await scripter().script(.create, for: .object(recent, .view), options: RelationalScriptOptions(includeOwner: true))
        #expect(view == """
            CREATE VIEW sales.recent AS
            SELECT o.id, c.name FROM sales.orders o JOIN sales.customers c ON c.id = o.customer_id;

            ALTER TABLE sales.recent OWNER TO bob;

            COMMENT ON VIEW sales.recent IS 'Last week';

            COMMENT ON COLUMN sales.recent.name IS 'Who';

            """)
        let schema = try await scripter().script(.create, for: .schema(database: "dev", name: "sales"), options: RelationalScriptOptions(includeOwner: true))
        #expect(schema == "CREATE SCHEMA sales AUTHORIZATION ann QUOTA 50 GB;\n\nCOMMENT ON SCHEMA sales IS 'The shop''s';\n")
    }

    @Test("ALTER and checked CREATEs replace a view, function or procedure; a CREATE never does; DROP takes IF EXISTS where Redshift does")
    func replacingAndDropping() async throws {
        let plain = RelationalScriptOptions(includeExtendedProperties: false)
        let function = try await scripter().script(.create, for: .routine(tax), options: plain)
        #expect(function == "CREATE FUNCTION sales.tax(numeric(12,2), varchar) RETURNS numeric STABLE AS $$ SELECT $1 * 0.2 $$ LANGUAGE sql;\n")
        let altered = try await scripter().script(.alter, for: .routine(tax), options: plain)
        #expect(altered.hasPrefix("CREATE OR REPLACE FUNCTION sales.tax("))
        let view = try await scripter().script(.alter, for: .object(recent, .view), options: plain)
        #expect(view.hasPrefix("CREATE OR REPLACE VIEW sales.recent AS\nSELECT o.id"))
        let checkedView = try await scripter().script(.create, for: .object(recent, .view), options: RelationalScriptOptions(checkExistence: true, includeExtendedProperties: false))
        #expect(checkedView.hasPrefix("CREATE OR REPLACE VIEW sales.recent AS"))
        let materialized = try await scripter().script(.create, for: .object(busy, .materializedView), options: RelationalScriptOptions(checkExistence: true))
        #expect(materialized == "CREATE MATERIALIZED VIEW sales.busy AS SELECT name, count(*) FROM sales.recent GROUP BY name;\n")

        #expect(try await scripter().script(.drop, for: .object(orders, .table), options: RelationalScriptOptions(checkExistence: true))
            == "DROP TABLE IF EXISTS sales.orders;\n")
        #expect(try await scripter().script(.drop, for: .object(busy, .materializedView), options: plain) == "DROP MATERIALIZED VIEW sales.busy;\n")
        #expect(try await scripter().script(.drop, for: .routine(refresh), options: RelationalScriptOptions(checkExistence: true))
            == "DROP PROCEDURE sales.refresh_all(days IN integer, total OUT bigint, note INOUT varchar(256));\n")
        let both = try await scripter().script(.dropAndCreate, for: .schema(database: "dev", name: "sales"), options: RelationalScriptOptions(checkExistence: true))
        #expect(both == "DROP SCHEMA IF EXISTS sales;\n\nCREATE SCHEMA sales AUTHORIZATION ann QUOTA 50 GB;\n\nCOMMENT ON SCHEMA sales IS 'The shop''s';\n")
        await #expect(throws: DatabaseError.self) {
            try await scripter().script(.execute, for: .object(orders, .table), options: plain)
        }
    }

    @Test("SELECT, INSERT, UPDATE and DELETE templates, a function's SELECT and a procedure's CALL with a parameter for each value")
    func templates() async throws {
        let plain = RelationalScriptOptions()
        #expect(try await scripter().script(.select, for: .object(orders, .table), options: plain) == "SELECT\n  id,\n  customer_id,\n  note\nFROM sales.orders;\n")
        #expect(try await scripter().script(.insert, for: .object(orders, .table), options: plain)
            == "INSERT INTO sales.orders (\n  customer_id,\n  note\n)\nVALUES (\n  <customer_id, integer,>,\n  <note, character varying(100),>\n);\n")
        #expect(try await scripter().script(.update, for: .object(orders, .table), options: plain)
            == "UPDATE sales.orders\nSET\n  customer_id = <customer_id, integer,>,\n  note = <note, character varying(100),>\nWHERE <Search Conditions,,>;\n")
        #expect(try await scripter().script(.delete, for: .object(orders, .table), options: plain) == "DELETE FROM sales.orders\nWHERE <Search Conditions,,>;\n")
        #expect(try await scripter().script(.select, for: .routine(tax), options: plain) == "SELECT sales.tax(<amount, numeric,>, <region, varchar,>);\n")
        #expect(try await scripter().script(.execute, for: .routine(refresh), options: plain) == "CALL sales.refresh_all(<days, integer,>, <note, varchar(256),>);\n")

        #expect(RedshiftRoutineArguments.parse("integer, double precision, text varchar, \"My Day\" date, INOUT f2 character varying(10)") == [
            RedshiftRoutineArguments.Argument(name: nil, mode: "IN", type: "integer"),
            RedshiftRoutineArguments.Argument(name: nil, mode: "IN", type: "double precision"),
            RedshiftRoutineArguments.Argument(name: "text", mode: "IN", type: "varchar"),
            RedshiftRoutineArguments.Argument(name: "My Day", mode: "IN", type: "date"),
            RedshiftRoutineArguments.Argument(name: "f2", mode: "INOUT", type: "character varying(10)"),
        ])
        #expect(RedshiftRoutineArguments.types("days IN integer, total OUT bigint, note INOUT varchar(256)") == "integer, varchar(256)")
    }

    @Test("Generate Scripts writes schemas, tables in their foreign keys' order, their rows, functions, views each after what it reads, and procedures")
    func generateScripts() async throws {
        let session = ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), user: "admin", defaultDatabase: "dev") { sql, _, _ in
            switch sql {
            case "SELECT id, name FROM sales.customers":
                return Scripted.resultSet(["id", "name"], [["1", "Ann's \\ shop"], ["2", nil], ["3", "Cy"]])
            case "SELECT customer_id, note FROM sales.orders":
                return Scripted.resultSet(["customer_id", "note"], [["1", "first"]])
            default:
                return [.message(Scripted.error("Not scripted: \(sql)"))]
            }
        }
        let progress = RedshiftScriptProgress()
        let script = RedshiftScriptPieces()
        try await scripter(session).scriptObjects([
            .object(busy, .materializedView), .routine(refresh), .object(recent, .view), .object(orders, .table), .routine(tax),
            .object(customers, .table), .schema(database: "dev", name: "sales"), .index(orders, "i"),
        ], options: RelationalScriptOptions(includeExtendedProperties: false, data: .schemaAndData, rowsPerInsert: 2), progress: { progress.add($0) },
           write: { await script.append($0) })
        let text = await script.text
        let order = ["CREATE SCHEMA sales", "CREATE TABLE sales.customers", "CREATE TABLE sales.orders", "-- customers", "-- orders",
                     "CREATE FUNCTION sales.tax", "CREATE VIEW sales.recent", "CREATE MATERIALIZED VIEW sales.busy", "CREATE PROCEDURE sales.refresh_all"]
        let places = order.map { text.range(of: $0)?.lowerBound }
        #expect(!places.contains(nil), "\(text)")
        #expect(places.compactMap { $0 } == places.compactMap { $0 }.sorted(), "\(text)")
        #expect(text.contains("""
            -- customers
            INSERT INTO sales.customers (id, name) VALUES (1, 'Ann''s \\\\ shop'), (2, NULL);
            INSERT INTO sales.customers (id, name) VALUES (3, 'Cy');

            """))
        #expect(text.contains("""
            -- orders
            -- “id” is an IDENTITY column, which an INSERT can’t give values: Redshift numbers these rows again.
            INSERT INTO sales.orders (customer_id, note) VALUES (1, 'first');

            """))
        #expect(progress.last == TransferProgress(documents: 9, expectedDocuments: 9))

        // Rows only: the tables' INSERTs, a foreign key's table first, and nothing else.
        let rowsOnly = RedshiftScriptPieces()
        try await scripter(session).scriptObjects([.object(orders, .table), .object(customers, .table), .object(recent, .view)],
                                                  options: RelationalScriptOptions(data: .dataOnly), progress: { _ in }, write: { await rowsOnly.append($0) })
        let rows = await rowsOnly.text
        #expect(!rows.contains("CREATE") && rows.hasPrefix("-- customers\nINSERT INTO sales.customers (id, name) VALUES (1, "), "\(rows)")
        #expect(rows.contains("-- orders\n"))
    }

    @Test("Dependencies: a table's foreign keys' tables, the views over it and the tables pointing at it; a view's tables and views")
    func dependencies() async throws {
        let session = ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), defaultDatabase: "dev") { sql, _, _ in
            if sql.contains("AS view_schema") {
                return Scripted.resultSet(["view_schema", "view_name", "view_owner", "used_schema", "used_name"],
                                          [["sales", "recent", "bob", "sales", sql.contains("'recent'") ? "recent" : "orders"]])
            }
            if sql.contains("AS used_kind") {
                return Scripted.resultSet(["used_schema", "used_name", "used_kind"], [["sales", "customers", "r"], ["sales", "orders", "r"]])
            }
            return [.message(Scripted.error("Not scripted: \(sql)"))]
        }
        let table = try await scripter(session).dependencies(of: .object(orders, .table))
        #expect(table.uses == [.object(customers, .table)])
        #expect(table.usedBy == [.object(RelationalObjectRef(database: "dev", schema: "sales", name: "lines"), .table), .object(recent, .view)])
        #expect(table.note?.hasPrefix("Late-binding views") == true)
        let view = try await scripter(session).dependencies(of: .object(recent, .view))
        #expect(view.uses == [.object(customers, .table), .object(orders, .table)])
        let routine = try await scripter(session).dependencies(of: .routine(tax))
        #expect(routine.uses.isEmpty && routine.usedBy.isEmpty && routine.note != nil)

        // Its keys unreadable: the views over it are still listed, and the note says what's missing.
        var unreadable = sources()
        unreadable.details = { _, _ in throw DatabaseError.configuration(message: "permission denied for relation svv_table_info") }
        let partly = try await RedshiftScripter(dialect: RedshiftDialect(), session: session, sources: unreadable).dependencies(of: .object(orders, .table))
        #expect(partly.uses.isEmpty && partly.usedBy == [.object(recent, .view)])
        #expect(partly.note?.hasPrefix("Its foreign keys couldn’t be read (permission denied for relation svv_table_info), so the tables they link aren’t listed.")
            == true, "\(partly.note ?? "")")
    }
}

/// Generate Scripts' progress, as it was reported.
final class RedshiftScriptProgress: @unchecked Sendable {
    // Unchecked: `reports` is only touched under `lock`.
    private let lock = NSLock()
    private var reports: [TransferProgress] = []

    func add(_ progress: TransferProgress) {
        lock.withLock { reports.append(progress) }
    }

    var last: TransferProgress? { lock.withLock { reports.last } }
}

/// A script gathered from the pieces Generate Scripts writes.
actor RedshiftScriptPieces {
    var text = ""

    func append(_ piece: String) {
        text += piece
    }
}
