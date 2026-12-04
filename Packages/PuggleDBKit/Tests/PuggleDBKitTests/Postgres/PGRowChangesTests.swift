import Foundation
import Testing
@testable import PuggleDBKit

extension Dictionary where Key == ScalarName {
    /// Values by column name written out in a test, each name as it's written: `.byName(["id": "1"])`.
    static func byName(_ pairs: KeyValuePairs<String, Value>) -> Self {
        Dictionary(pairs.map { (ScalarName($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
    }
}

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

    private static func key(_ id: String?) -> PGRowChanges.RowKey { PGRowChanges.RowKey(values: .byName(["id": id])) }

    @Test("Deletes, then updates, then inserts: rows found by key, values as parameters cast to their columns' types without length")
    func statements() throws {
        let changes = PGRowChanges(
            updates: [Self.key("2"): .byName(["Total": "9.50", "status": "paid"]), Self.key("1"): .byName(["tags": "{a,b}", "code": nil])],
            inserts: [.byName(["status": "new", "Total": "3", "id": nil, "doubled": "6"])],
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
        let changes = PGRowChanges(inserts: [.byName(["id": "10", "status": "x"]), .byName(["status": "ignored", "Total": nil]), [:]],
                                   insertDefaults: [[], [ScalarName("status")], []])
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
        let changes = PGRowChanges(updates: [PGRowChanges.RowKey(values: .byName(["status": "a", "code": "b"])): .byName(["extra": "1"])])
        #expect(try changes.statements(for: table).map(\.sql) == ["UPDATE public.orders SET extra = $1 WHERE status = $2::character varying AND code = $3::bpchar RETURNING *"])
        let null = PGRowChanges(deletes: [PGRowChanges.RowKey(values: .byName(["status": "a", "code": nil]))])
        #expect(try null.statements(for: table).map(\.sql) == ["DELETE FROM public.orders WHERE status = $1::character varying AND code IS NULL"])
    }

    @Test("Without a row identity, changing or deleting rows throws; adding them still works")
    func noIdentity() throws {
        var table = Self.orders
        table.constraints = []
        #expect(throws: DatabaseError.self) { try PGRowChanges(deletes: [Self.key("1")]).statements(for: table) }
        #expect(throws: DatabaseError.self) { try PGRowChanges(updates: [Self.key("1"): .byName(["status": "x"])]).statements(for: table) }
        #expect(try PGRowChanges(inserts: [.byName(["status": "x"])]).statements(for: table).count == 1)
        // A key missing its identity column can't find its row.
        #expect(throws: DatabaseError.self) { try PGRowChanges(deletes: [PGRowChanges.RowKey(values: .byName(["other": "1"]))]).statements(for: Self.orders) }
    }

    /// Two columns whose names differ only in how an accent is written, text and numeric, with `note` between them.
    private static let composed = "pr" + EquivalentNames.composed + "x"
    private static let decomposed = "pr" + EquivalentNames.decomposed + "x"
    private static let twins = PGTableDetails(
        relation: PGRelation(ref: PGRelationRef(database: "shop", schema: "public", name: "t"), kind: .table),
        columns: [
            PGColumnInfo(name: "id", position: 1, type: PGTestTypes.integer, isNullable: false, isPrimaryKey: true),
            PGColumnInfo(name: composed, position: 2, type: PGTestTypes.text),
            PGColumnInfo(name: "note", position: 3, type: PGTestTypes.text),
            PGColumnInfo(name: decomposed, position: 4, type: PGTestTypes.numeric),
        ],
        constraints: [PGConstraint(name: "t_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)")]
    )
    private static let quotedComposed = PostgresSQL.quoteIdentifier(composed)
    private static let quotedDecomposed = PostgresSQL.quoteIdentifier(decomposed)

    @Test("Of two columns whose names differ only in how an accent is written, the one changed is cast to its own type, and placed by its own position")
    func accentTwinColumns() throws {
        let update = try PGRowChanges(updates: [Self.key("1"): .byName([Self.decomposed: "9.50", "note": "x"])]).statements(for: Self.twins)
        #expect(EquivalentNames.bytes(update.map(\.sql))
            == EquivalentNames.bytes(["UPDATE public.t SET note = $1::text, \(Self.quotedDecomposed) = $2::numeric WHERE id = $3::integer RETURNING *"]))
        let insert = try PGRowChanges(inserts: [.byName([Self.composed: "a", "note": "b"])]).statements(for: Self.twins)
        #expect(EquivalentNames.bytes(insert.map(\.sql))
            == EquivalentNames.bytes(["INSERT INTO public.t (\(Self.quotedComposed), note) VALUES ($1::text, $2::text) RETURNING *"]))
    }

    @Test("Both of two columns whose names differ only in how an accent is written, edited in one row, are written with their own values, and so are both in a new row, or the one not left to its default: catches one edit dropped")
    func accentTwinEdits() throws {
        let (composed, decomposed) = (ScalarName(Self.composed), ScalarName(Self.decomposed))
        let update = try PGRowChanges(updates: [Self.key("1"): [decomposed: "2.5", composed: "a"]]).statements(for: Self.twins)
        #expect(EquivalentNames.bytes(update.map(\.sql)) == EquivalentNames.bytes([
            "UPDATE public.t SET \(Self.quotedComposed) = $1::text, \(Self.quotedDecomposed) = $2::numeric WHERE id = $3::integer RETURNING *",
        ]))
        #expect(update.map(\.parameters) == [["a", "2.5", "1"]])
        let insert = try PGRowChanges(inserts: [[composed: "a", decomposed: "2.5"], [composed: "b", decomposed: "3"]],
                                      insertDefaults: [[], [composed]]).statements(for: Self.twins)
        #expect(EquivalentNames.bytes(insert.map(\.sql)) == EquivalentNames.bytes([
            "INSERT INTO public.t (\(Self.quotedComposed), \(Self.quotedDecomposed)) VALUES ($1::text, $2::numeric) RETURNING *",
            "INSERT INTO public.t (\(Self.quotedDecomposed)) VALUES ($1::numeric) RETURNING *",
        ]))
        #expect(insert.map(\.parameters) == [["a", "2.5"], ["3"]])
    }

    @Test("Rows whose keys differ only in how an accent is written are two rows, each deleted or changed by its own key: catches one row's change taking the other's place")
    func accentTwinKeys() throws {
        let table = PGTableDetails(
            relation: PGRelation(ref: PGRelationRef(database: "shop", schema: "public", name: "k"), kind: .table),
            columns: [PGColumnInfo(name: "name", position: 1, type: PGTestTypes.text, isNullable: false, isPrimaryKey: true),
                      PGColumnInfo(name: "note", position: 2, type: PGTestTypes.text)],
            constraints: [PGConstraint(name: "k_pkey", kind: .primaryKey, columns: ["name"], definition: "PRIMARY KEY (name)")]
        )
        let (composed, decomposed) = ("caf" + EquivalentNames.composed, "caf" + EquivalentNames.decomposed)
        let one = PGRowChanges.RowKey(values: .byName(["name": composed]))
        let other = PGRowChanges.RowKey(values: .byName(["name": decomposed]))
        #expect(one != other && Set([one, other]).count == 2)
        let again = PGRowChanges.RowKey(values: .byName(["name": "caf" + EquivalentNames.composed]))
        #expect(one == again && one.hashValue == again.hashValue)
        let statements = try PGRowChanges(updates: [one: .byName(["note": "a"]), other: .byName(["note": "b"])], deletes: [one, other]).statements(for: table)
        #expect(statements.map(\.sql) == [
            "DELETE FROM public.k WHERE name = $1::text",
            "DELETE FROM public.k WHERE name = $1::text",
            "UPDATE public.k SET note = $1::text WHERE name = $2::text RETURNING *",
            "UPDATE public.k SET note = $1::text WHERE name = $2::text RETURNING *",
        ])
        // Each in the same order every time: of two keys that differ only in how an accent is written, the smaller bytes first.
        #expect(EquivalentNames.bytes(statements.map { $0.parameters.compactMap { $0 }.joined(separator: "|") })
            == EquivalentNames.bytes([decomposed, composed, "b|" + decomposed, "a|" + composed]))
    }

    @Test("The preview has literals in place of parameters, in a transaction")
    func preview() throws {
        let changes = PGRowChanges(updates: [Self.key("1"): .byName(["status": "it's"])], inserts: [.byName(["Total": nil])], deletes: [Self.key("3")])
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

    @Test("Spaces inside a quoted type name are kept in a cast, and only runs outside quotes become one: catches a value cast to another type than its column's")
    func castNameSpaces() {
        #expect(PGCastTypes.castName(#"public."my  type""#) == #"public."my  type""#)
        #expect(PGCastTypes.castName(#""a  ""  b"(3)[]"#) == #""a  ""  b"[]"#)
        #expect(PGCastTypes.castName("timestamp(3)  with  time zone") == "timestamp with time zone")
        #expect(PGCastTypes.castName(#""x  y"  []"#) == #""x  y"[]"#)
    }
}
