import Foundation
import Testing
@testable import PuggleDBKit

/// PostgreSQL’s types, columns and tables as the shared relational layer’s, and back.
@Suite("PostgreSQL types as the shared layer’s", .timeLimit(.minutes(1)))
struct PostgresRelationalTypesTests {
    @Test("Every PostgreSQL category is the shared category of the same name, and comes back: catches a category lost on the way")
    func categories() {
        let all: [PGTypeCategory] = [.boolean, .integer, .decimal, .floatingPoint, .money, .text, .binary, .json, .xml, .uuid, .date, .time, .timestamp,
                                     .interval, .network, .bitString, .geometric, .textSearch, .range, .array, .enumeration, .composite, .other]
        for category in all {
            let shared = RelationalValueCategory(category)
            #expect(shared.rawValue == category.rawValue)
            #expect(PGTypeCategory(shared) == category)
        }
        #expect(PGTypeCategory(.timestampWithTimeZone) == .timestamp)
        #expect(PGTypeCategory(.spatial) == .other && PGTypeCategory(.vector) == .other && PGTypeCategory(.hierarchy) == .other)
    }

    @Test("A type comes back exactly from its shared form, OIDs, element and labels included: catches checks and sorting that need the OID")
    func typesRoundTrip() throws {
        let types = [
            try #require(PGType.builtin(PGTypeOID.int4)),
            try #require(PGType.builtin(1007)),
            PGType(oid: 16_385, name: "public.mood", category: .enumeration, enumLabels: ["sad", "ok", "happy"]),
            PGType(oid: 16_400, name: "public.mood[]", category: .array, elementOID: 16_385),
            PGType(oid: PGTypeOID.numeric, name: "numeric(10,2)", category: .decimal),
        ]
        for type in types {
            #expect(PGType(relational: type.relational) == type)
        }
        let array = try #require(PGType.builtin(1007)).relational
        #expect(array.nativeID == "1007/23" && array.elementName == "integer" && array.category == .array)
        #expect(PGType(relational: RelationalColumnType(name: "nvarchar(40)", category: .text, nativeID: "tds:231")).oid == 0)
    }

    @Test("A result column keeps its name, its type’s OID and name, and its built-in category: catches a grid that can’t type a column")
    func columns() {
        let column = PGColumn(name: "total", tableOID: 16_384, columnNumber: 3, typeOID: PGTypeOID.numeric, typeName: "numeric(10,2)")
        let shared = column.relational
        #expect(shared.name == "total" && shared.type.name == "numeric(10,2)" && shared.type.category == .decimal && shared.type.nativeID == "1700")
        let back = PGColumn(relational: shared)
        #expect(back.name == "total" && back.typeOID == PGTypeOID.numeric && back.typeName == "numeric(10,2)")
        #expect(PGColumn(name: "x", typeOID: 99_999, typeName: "public.thing").relational.type.category == .other)
    }

    @Test("Relations, foreign keys and kinds carry over both ways: catches a drag or a header pointing at the wrong table")
    func relations() {
        let ref = PGRelationRef(database: "shop", schema: "Sales", name: "Order Lines")
        #expect(PGRelationRef(relational: ref.relational) == ref)
        #expect(ref.relational == RelationalObjectRef(database: "shop", schema: "Sales", name: "Order Lines"))
        let target = PGForeignKeyTarget(table: ref, columns: ["order_id", "line"])
        #expect(PGForeignKeyTarget(relational: target.relational) == target)
        for kind in PGRelationKind.allCases {
            #expect(PGRelationKind(kind.relational) == kind)
        }
        #expect(PGRelationKind(.externalTable) == .foreignTable && PGRelationKind(.synonym) == .view)
    }

    @Test("A table’s details carry over both ways with what row changes need: catches edits finding rows by the wrong key")
    func details() {
        let ref = PGRelationRef(database: "shop", schema: "public", name: "orders")
        let details = PGTableDetails(
            relation: PGRelation(ref: ref, kind: .table, oid: 16_384, owner: "pug", estimatedRows: 200),
            columns: [
                PGColumnInfo(name: "id", position: 1, type: PGType.builtin(PGTypeOID.int4)!, isNullable: false, identity: .always, isPrimaryKey: true),
                PGColumnInfo(name: "total", position: 2, type: PGType.builtin(PGTypeOID.numeric)!, generatedExpression: "price * quantity"),
                PGColumnInfo(name: "customer_id", position: 3, type: PGType.builtin(PGTypeOID.int4)!,
                             references: PGForeignKeyTarget(table: PGRelationRef(database: "shop", schema: "public", name: "customers"), columns: ["id"])),
            ],
            constraints: [PGConstraint(name: "orders_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)")],
            indexes: [PGIndex(name: "orders_pkey", keys: ["id"], isUnique: true, isPrimary: true, constraint: "orders_pkey")])
        let shared = details.relational
        #expect(shared.rowIdentity == ["id"] && shared.object.objectID == "16384" && shared.object.estimatedRows == 200)
        #expect(shared.columns[0].identity == .always && shared.columns[1].computedExpression == "price * quantity" && shared.columns[1].isPersisted)
        #expect(shared.columns[2].references?.table.name == "customers" && shared.indexes.first?.isPrimary == true)
        let back = PGTableDetails(relational: shared)
        #expect(back.relation == details.relation && back.columns == details.columns && back.constraints == details.constraints)
        #expect(back.rowIdentity == details.rowIdentity)
    }

    @Test("The shared completion catalog reads as PostgreSQL’s, its default schemas as the search path: catches completions that find nothing")
    func completionCatalog() {
        let orders = RelationalObjectRef(database: "shop", schema: "public", name: "orders")
        let catalog = RelationalCompletionCatalog(database: "shop", schemas: ["public", "analytics"], defaultSchemas: ["public"],
                                                  objects: [RelationalObject(ref: orders, kind: .table)],
                                                  columns: [orders: [RelationalColumnInfo(name: "status", position: 1, type: RelationalColumnType(name: "text", category: .text, nativeID: "25"))]],
                                                  routines: [RelationalRoutine(database: "shop", schema: "public", name: "order_total", routineID: "9", arguments: "id integer", result: "numeric")])
        let postgres = PostgresSQL.CompletionCatalog(relational: catalog)
        #expect(postgres.searchPath == ["public"] && postgres.relations.map(\.ref.name) == ["orders"])
        #expect(postgres.columns[PGRelationRef(relational: orders)]?.first?.type.oid == PGTypeOID.text)
        #expect(postgres.functions.first?.oid == 9 && postgres.functions.first?.signature == "order_total(id integer)")
    }
}
