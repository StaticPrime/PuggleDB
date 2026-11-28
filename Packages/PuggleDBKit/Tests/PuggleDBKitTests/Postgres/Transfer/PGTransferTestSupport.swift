import Foundation
import Testing
@testable import PuggleDBKit

/// Helpers shared by the PostgreSQL transfer suites: a stand-in for the catalog and the query builder, and a table
/// of every kind of value.
enum PGTransferTest {
    static let orders = PGRelationRef(database: "shop", schema: "public", name: "orders")
    static let lines = PGRelationRef(database: "shop", schema: "public", name: "lines")

    /// The catalog as these details, definitions and listings say, and a table tab's SQL written plainly.
    static func services(details: [PGTableDetails] = [], definitions: [PGObjectRef: String] = [:], schemas: [PGSchema] = [],
                         relations: [String: [PGRelation]] = [:], functions: [String: [PGFunction]] = [:], types: [String: [PGUserType]] = [:],
                         extensions: [PGExtension] = []) -> PGTransferServices {
        let byRef = Dictionary(details.map { ($0.relation.ref, $0) }, uniquingKeysWith: { first, _ in first })
        @Sendable func missing(_ ref: PGRelationRef) -> PGError {
            PGError(PGNotice(severity: "ERROR", code: "42P01", message: "relation \"\(ref.qualifiedName)\" does not exist"))
        }
        return PGTransferServices(
            columns: { ref, _ in byRef[PGRelationRef(database: ref.database, schema: ref.schema, name: ref.name)]?.columns ?? [] },
            details: { ref, _ in
                guard let found = byRef[ref] else { throw missing(ref) }
                return found
            },
            definition: { object, _ in
                guard let text = definitions[object] else { throw PGError(PGNotice(severity: "ERROR", code: "42704", message: "no definition")) }
                return text
            },
            schemas: { _, _ in schemas },
            relations: { schema, _, _ in relations[schema] ?? [] },
            functions: { schema, _, _ in functions[schema] ?? [] },
            types: { schema, _, _ in types[schema] ?? [] },
            extensions: { _, _ in extensions },
            selectSQL: { query in
                "SELECT * FROM " + query.relation.qualifiedName + (query.whereClause.isEmpty ? "" : " WHERE " + query.whereClause)
                    + (query.orderBy.isEmpty ? "" : " ORDER BY " + query.orderBy)
            },
            countSQL: { query in
                "SELECT count(*) FROM " + query.relation.qualifiedName + (query.whereClause.isEmpty ? "" : " WHERE " + query.whereClause)
            }
        )
    }

    static func column(_ name: String, _ oid: UInt32, _ typeName: String) -> PGColumn {
        PGColumn(name: name, typeOID: oid, typeName: typeName)
    }

    /// An orders result: numbers, text that needs quoting, NULLs, an empty string, NaN, booleans, jsonb with a line
    /// break, a timestamp.
    static let columns = [
        column("id", PGTypeOID.int4, "integer"),
        column("name", PGTypeOID.text, "text"),
        column("total", PGTypeOID.numeric, "numeric(10,2)"),
        column("paid", PGTypeOID.bool, "boolean"),
        column("data", PGTypeOID.jsonb, "jsonb"),
        column("placed", PGTypeOID.timestamptz, "timestamp with time zone"),
    ]

    static let rows: [PGRow] = [
        ["1", "Ada", "12.50", "t", "{\"a\": [1, 2]}", "2024-03-01 14:05:00+00"],
        ["2", "say \"hi\", ok", nil, "f", nil, nil],
        ["3", "", "NaN", nil, "{\"b\":\n {\"c\": null}}", "2024-03-02 00:00:00+00"],
    ]

    static var result: PGResult { PGResult(columns: columns, rows: rows, commandTag: "SELECT 3") }

    /// A column of a table, as the catalog describes it.
    static func info(_ name: String, _ position: Int, _ oid: UInt32, _ typeName: String, nullable: Bool = true, defaultExpression: String? = nil,
                     identity: PGColumnInfo.Identity = .none, generated: String? = nil, comment: String? = nil) -> PGColumnInfo {
        PGColumnInfo(name: name, position: position, type: PGType(oid: oid, name: typeName, category: .other), isNullable: nullable,
                     defaultExpression: defaultExpression, identity: identity, generatedExpression: generated, comment: comment)
    }

    /// `public.orders` (id serial, name, total) and `public.lines`, whose order_id refers to it.
    static var ordersDetails: PGTableDetails {
        PGTableDetails(
            relation: PGRelation(ref: orders, kind: .table, oid: 16_400, owner: "app", comment: "Every order"),
            columns: [
                info("id", 1, PGTypeOID.int4, "integer", nullable: false, defaultExpression: "nextval('orders_id_seq'::regclass)"),
                info("name", 2, PGTypeOID.text, "text", comment: "Who ordered"),
                info("total", 3, PGTypeOID.numeric, "numeric(10,2)", defaultExpression: "0"),
                info("doubled", 4, PGTypeOID.numeric, "numeric", generated: "(total * 2)"),
            ],
            constraints: [
                PGConstraint(name: "orders_total_check", kind: .check, columns: ["total"], definition: "CHECK ((total >= (0)::numeric))"),
                PGConstraint(name: "orders_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)"),
            ],
            indexes: [
                PGIndex(name: "orders_pkey", keys: ["id"], isUnique: true, isPrimary: true, definition: "CREATE UNIQUE INDEX orders_pkey ON public.orders USING btree (id)"),
                PGIndex(name: "orders_name_idx", keys: ["name"], definition: "CREATE INDEX orders_name_idx ON public.orders USING btree (name)"),
            ]
        )
    }

    static var linesDetails: PGTableDetails {
        PGTableDetails(
            relation: PGRelation(ref: lines, kind: .table, oid: 16_410, owner: "app"),
            columns: [
                info("id", 1, PGTypeOID.int8, "bigint", nullable: false, identity: .always),
                info("order_id", 2, PGTypeOID.int4, "integer", nullable: false),
                info("sku", 3, PGTypeOID.text, "text"),
            ],
            constraints: [
                PGConstraint(name: "lines_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)"),
                PGConstraint(name: "lines_order_id_fkey", kind: .foreignKey, columns: ["order_id"],
                             definition: "FOREIGN KEY (order_id) REFERENCES orders(id) ON DELETE CASCADE",
                             foreignKey: PGForeignKeyTarget(table: orders, columns: ["id"]), onDelete: .cascade),
            ],
            indexes: [PGIndex(name: "lines_pkey", keys: ["id"], isUnique: true, isPrimary: true, definition: "CREATE UNIQUE INDEX lines_pkey ON public.lines USING btree (id)")]
        )
    }

    /// The text of what a COPY into `sql` received, for the statement that starts with `prefix`.
    static func copied(_ session: FakePostgresSession, _ prefix: String) -> String? {
        session.copied.first { $0.key.hasPrefix(prefix) }.map { String(decoding: $0.value, as: UTF8.self) }
    }
}
