import Foundation
import Testing
@testable import PuggleDBKit

/// The UPDATE, DELETE and INSERT statements a table tab's edits are sent as.
@Suite("PostgreSQL row changes")
struct PGRowChangesTests {
    static let orders = PGTableDetails(
        relation: PGRelation(ref: PGRelationRef(database: "shop", schema: "public", name: "orders"), kind: .table),
        columns: [
            PGColumnInfo(name: "id", position: 1, type: PGTestTypes.integer, isNullable: false, identity: .always, isPrimaryKey: true),
            PGColumnInfo(name: "status", position: 2, type: PGType(oid: PGTypeOID.varchar, name: "character varying(10)", category: .text), isNullable: false,
                         defaultExpression: "'new'::character varying"),
            PGColumnInfo(name: "Total", position: 3, type: PGTestTypes.numeric),
            PGColumnInfo(name: "tags", position: 4, type: PGTestTypes.textArray),
            PGColumnInfo(name: "code", position: 5, type: PGType(oid: PGTypeOID.bpchar, name: "character(4)", category: .text)),
            PGColumnInfo(name: "doubled", position: 6, type: PGTestTypes.numeric, generatedExpression: "(\"Total\" * 2)"),
        ],
        constraints: [PGConstraint(name: "orders_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)")]
    )

    private static func key(_ id: String?) -> PGRowChanges.RowKey { PGRowChanges.RowKey(values: ["id": id]) }

    @Test("Deletes, then updates, then inserts: rows found by key, values as parameters cast to their columns' types without length")
    func statements() throws {
        let changes = PGRowChanges(
            updates: [Self.key("2"): ["Total": "9.50", "status": "paid"], Self.key("1"): ["tags": "{a,b}", "code": nil]],
            inserts: [["status": "new", "Total": "3", "id": nil, "doubled": "6"]],
            deletes: [Self.key("7")]
        )
        let statements = try changes.statements(for: Self.orders)
        #expect(statements.map(\.sql) == [
            "DELETE FROM public.orders WHERE id = $1::integer",
            "UPDATE public.orders SET tags = $1::text[], code = $2::bpchar WHERE id = $3::integer RETURNING *",
            #"UPDATE public.orders SET status = $1::character varying, "Total" = $2::numeric WHERE id = $3::integer RETURNING *"#,
            #"INSERT INTO public.orders (status, "Total") VALUES ($1::character varying, $2::numeric) RETURNING *"#,
        ])
        #expect(statements.map(\.parameters) == [["7"], ["{a,b}", nil, "1"], ["paid", "9.50", "2"], ["new", "3"]])
    }

    @Test("INSERT leaves out defaults and generated columns; an identity GENERATED ALWAYS column given a value overrides the system's")
    func inserts() throws {
        let changes = PGRowChanges(inserts: [["id": "10", "status": "x"], ["status": "ignored", "Total": nil], [:]],
                                   insertDefaults: [[], ["status"], []])
        let statements = try changes.statements(for: Self.orders)
        #expect(statements.map(\.sql) == [
            "INSERT INTO public.orders (id, status) OVERRIDING SYSTEM VALUE VALUES ($1::integer, $2::character varying) RETURNING *",
            #"INSERT INTO public.orders ("Total") VALUES ($1::numeric) RETURNING *"#,
            "INSERT INTO public.orders DEFAULT VALUES RETURNING *",
        ])
        #expect(statements.map(\.parameters) == [["10", "x"], [nil], []])
    }

    @Test("A key with several columns, a NULL in a unique key, and columns the table doesn't list")
    func keys() throws {
        var table = Self.orders
        table.constraints = [PGConstraint(name: "u", kind: .unique, columns: ["status", "code"], definition: "UNIQUE (status, code)")]
        table.columns[4].isNullable = false
        let changes = PGRowChanges(updates: [PGRowChanges.RowKey(values: ["status": "a", "code": "b"]): ["extra": "1"]])
        #expect(try changes.statements(for: table).map(\.sql) == ["UPDATE public.orders SET extra = $1 WHERE status = $2::character varying AND code = $3::bpchar RETURNING *"])
        let null = PGRowChanges(deletes: [PGRowChanges.RowKey(values: ["status": "a", "code": nil])])
        #expect(try null.statements(for: table).map(\.sql) == ["DELETE FROM public.orders WHERE status = $1::character varying AND code IS NULL"])
    }

    @Test("Without a row identity, changing or deleting rows throws; adding them still works")
    func noIdentity() throws {
        var table = Self.orders
        table.constraints = []
        #expect(throws: DatabaseError.self) { try PGRowChanges(deletes: [Self.key("1")]).statements(for: table) }
        #expect(throws: DatabaseError.self) { try PGRowChanges(updates: [Self.key("1"): ["status": "x"]]).statements(for: table) }
        #expect(try PGRowChanges(inserts: [["status": "x"]]).statements(for: table).count == 1)
        // A key missing its identity column can't find its row.
        #expect(throws: DatabaseError.self) { try PGRowChanges(deletes: [PGRowChanges.RowKey(values: ["other": "1"])]).statements(for: Self.orders) }
    }

    @Test("The preview has literals in place of parameters, in a transaction")
    func preview() throws {
        let changes = PGRowChanges(updates: [Self.key("1"): ["status": "it's"]], inserts: [["Total": nil]], deletes: [Self.key("3")])
        #expect(try changes.previewSQL(for: Self.orders) == """
        BEGIN;
        DELETE FROM public.orders WHERE id = '3'::integer;
        UPDATE public.orders SET status = 'it''s'::character varying WHERE id = '1'::integer RETURNING *;
        INSERT INTO public.orders ("Total") VALUES (NULL) RETURNING *;
        COMMIT;
        """)
        #expect(try PGRowChanges().previewSQL(for: Self.orders) == "")
    }

    @Test("Casts keep a value whole: no length or precision, character(n) as bpchar, bit(n) as bit varying")
    func castNames() {
        #expect(PGCastTypes.castName("character varying(10)[]") == "character varying[]")
        #expect(PGCastTypes.castName("numeric(10,2)") == "numeric")
        #expect(PGCastTypes.castName("timestamp(3) with time zone") == "timestamp with time zone")
        #expect(PGCastTypes.castName("interval day to second(3)") == "interval day to second")
        #expect(PGCastTypes.castName("character(4)") == "bpchar")
        #expect(PGCastTypes.castName("character(2)[][]") == "bpchar[][]")
        #expect(PGCastTypes.castName("bit(3)") == "bit varying")
        #expect(PGCastTypes.castName(#""My Type(1)""#) == #""My Type(1)""#)
        #expect(PGCastTypes.castName("public.mood") == "public.mood")
    }
}
