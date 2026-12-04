import Foundation
import Testing
@testable import PuggleDBKit

/// Answers each catalog query from canned results, by the query's exact text; anything else gets an empty result.
private func catalogSession(version: Int = 170_002, _ answers: [String: PGResult]) -> FakePostgresSession {
    FakePostgresSession(version: version, respond: { sql, _, _ in
        [answers[sql] ?? PGResult()]
    })
}

/// Reading the catalog's rows: what each query's columns become, in which order, with which parameters.
@Suite("PostgreSQL catalog rows")
struct PGCatalogTests {
    @Test("Schemas are the system's by their names: pg_ ones and information_schema")
    func schemas() async throws {
        let session = catalogSession([PGCatalogSQL.schemas: .rows(["name", "owner", "comment"], [
            ["analytics", "pug", "Reports"], ["information_schema", "postgres", nil], ["pg_catalog", "postgres", "system catalog schema"],
            ["pg_temp_3", "postgres", nil], ["pg_toast", "postgres", nil], ["public", "pg_database_owner", "standard public schema"],
        ])])
        let schemas = try await PostgresCatalog.schemas(in: "shop", session: session)
        #expect(schemas.map(\.name) == ["analytics", "information_schema", "pg_catalog", "pg_temp_3", "pg_toast", "public"])
        #expect(schemas.map(\.isSystem) == [false, true, true, true, true, false])
        #expect(schemas[0] == PGSchema(name: "analytics", owner: "pug", comment: "Reports", isSystem: false))
        #expect(session.executed.map(\.database) == ["shop"])
        #expect(PostgresCatalog.isSystemSchema("pg_toast_temp_1") && !PostgresCatalog.isSystemSchema("pgsql") && !PostgresCatalog.isSystemSchema("Public"))
    }

    @Test("Relations keep name order with each partition right after its parent, and read estimates, sizes and parents")
    func relations() async throws {
        let sql = PGCatalogSQL.relations(version: 170_002, filter: "n.nspname = $1", sizes: true)
        let columns = ["schema", "oid", "name", "kind", "owner", "estimated_rows", "total_size", "comment", "parent_schema", "parent_name"]
        let session = catalogSession([sql: .rows(columns, [
            ["shop", "100", "a_view", "v", "pug", "-1", nil, "A view", nil, nil],
            ["shop", "101", "b_child_2", "r", "pug", "5", "8192", nil, "shop", "c_parent"],
            ["shop", "102", "b_child_1", "r", "pug", "-1", "8192", nil, "shop", "c_parent"],
            ["shop", "103", "b_grandchild", "r", "pug", "1", "8192", nil, "shop", "b_middle"],
            ["shop", "104", "b_middle", "p", "pug", "1", "8192", nil, "shop", "c_parent"],
            ["shop", "105", "c_parent", "p", "pug", "6", "24576", "Parent", nil, nil],
            ["shop", "106", "d_elsewhere", "r", "pug", "0", "0", nil, "other", "big"],
            ["shop", "107", "e_sequence", "S", "pug", "-1", "8192", nil, nil, nil],
            ["shop", "108", "f_foreign", "f", "pug", "-1", nil, nil, nil, nil],
            ["shop", "109", "g_matview", "m", "pug", "12", "16384", nil, nil, nil],
        ])])
        let relations = try await PostgresCatalog.relations(in: "shop", database: "db", session: session)
        #expect(relations.map(\.ref.name) == ["a_view", "c_parent", "b_child_2", "b_child_1", "b_middle", "b_grandchild", "d_elsewhere",
                                              "e_sequence", "f_foreign", "g_matview"])
        #expect(relations.map(\.kind) == [.view, .partitionedTable, .table, .table, .partitionedTable, .table, .table, .sequence, .foreignTable,
                                          .materializedView])
        #expect(relations[0] == PGRelation(ref: PGRelationRef(database: "db", schema: "shop", name: "a_view"), kind: .view, oid: 100, owner: "pug",
                                           estimatedRows: -1, totalSize: nil, comment: "A view"))
        #expect(relations[2].partitionOf == "c_parent")
        #expect(relations[5].partitionOf == "b_middle")
        #expect(relations[6].partitionOf == "other.big")
        #expect(relations[1].totalSize == 24576 && relations[1].estimatedRows == 6)
        #expect(session.executed.first?.parameters == ["shop"])
        #expect(session.executed.first?.database == "db")
    }

    @Test("Before PostgreSQL 14 a table with no rows and no pages counts as never analyzed")
    func estimatesByVersion() {
        #expect(PGCatalogSQL.estimatedRows(version: 130_000).contains("c.reltuples = 0 AND c.relpages = 0 THEN -1"))
        #expect(!PGCatalogSQL.estimatedRows(version: 140_000).contains("relpages"))
    }

    @Test("All relations group by schema, partitions after their parents in each")
    func allRelations() async throws {
        let sql = PGCatalogSQL.relations(version: 170_002, filter: "c.relpersistence <> 't'", sizes: false)
        let columns = ["schema", "oid", "name", "kind", "owner", "estimated_rows", "total_size", "comment", "parent_schema", "parent_name"]
        let session = catalogSession([sql: .rows(columns, [
            ["analytics", "1", "daily", "m", "pug", "3", nil, nil, nil, nil],
            ["public", "2", "a_part", "r", "pug", "3", nil, nil, "public", "b_parent"],
            ["public", "3", "b_parent", "p", "pug", "3", nil, nil, nil, nil],
        ])])
        let relations = try await PostgresCatalog.allRelations(in: "db", session: session)
        #expect(relations.map { $0.ref.schema + "." + $0.ref.name } == ["analytics.daily", "public.b_parent", "public.a_part"])
        #expect(session.executed.first?.parameters == [])
    }

    private static let columnNames = ["relation", "name", "position", "type_oid", "type_name", "not_null", "default_expression", "identity",
                                      "generated_expression", "collation", "comment", "primary_key", "references_schema", "references_relation",
                                      "references_column"]

    @Test("Columns read identity, generation, keys, references and collations, and look their user types up in one query")
    func columns() async throws {
        let columnsSQL = PGCatalogSQL.columns(filter: "a.attrelid = $1::pg_catalog.regclass")
        let session = catalogSession([
            columnsSQL: .rows(Self.columnNames, [
                ["T", "id", "1", "23", "integer", "t", nil, "a", nil, nil, nil, "t", nil, nil, nil],
                ["T", "email", "2", "16404", "email_address", "t", nil, "", nil, nil, "Where to write", "f", nil, nil, nil],
                ["T", "status", "3", "16392", "order_status", "t", "'pending'::order_status", "", nil, nil, nil, "f", nil, nil, nil],
                ["T", "moods", "4", "16391", "order_status[]", "f", nil, "", nil, nil, nil, "f", nil, nil, nil],
                ["T", "tags", "5", "1009", "text[]", "f", "'{}'::text[]", "", nil, nil, nil, "f", nil, nil, nil],
                ["T", "total", "6", "1700", "numeric(12,2)", "f", nil, "", "(a * b)", nil, nil, "f", nil, nil, nil],
                ["T", "code", "7", "25", "text", "f", nil, "d", nil, "C", nil, "f", nil, nil, nil],
                ["T", "owner_id", "8", "23", "integer", "f", nil, "", nil, nil, nil, "f", "Other Schema", "People", "person id"],
            ]),
            PGCatalogSQL.types: .rows(["oid", "name", "base_oid", "base_kind", "base_category", "element_oid", "labels"], [
                ["16391", "order_status[]", "16391", "b", "A", "16392", nil],
                ["16392", "order_status", "16392", "e", "E", nil, "{pending,paid,\"on hold\"}"],
                ["16404", "email_address", "25", "b", "S", nil, nil],
            ]),
        ])
        let ref = PGRelationRef(database: "db", schema: "Odd", name: "T")
        let columns = try await PostgresCatalog.columns(of: ref, session: session)
        #expect(session.executed.map(\.parameters) == [["\"Odd\".\"T\""], ["{16391,16392,16404}"]])
        #expect(columns.map(\.name) == ["id", "email", "status", "moods", "tags", "total", "code", "owner_id"])
        #expect(columns[0] == PGColumnInfo(name: "id", position: 1, type: PGType(oid: 23, name: "integer", category: .integer), isNullable: false,
                                          identity: .always, isPrimaryKey: true))
        #expect(columns[1].type == PGType(oid: 16404, name: "email_address", category: .text))
        #expect(columns[1].comment == "Where to write")
        #expect(columns[2].type == PGType(oid: 16392, name: "order_status", category: .enumeration, enumLabels: ["pending", "paid", "on hold"]))
        #expect(columns[2].defaultExpression == "'pending'::order_status")
        #expect(columns[3].type == PGType(oid: 16391, name: "order_status[]", category: .array, elementOID: 16392))
        #expect(columns[4].type == PGType(oid: 1009, name: "text[]", category: .array, elementOID: 25))
        #expect(columns[5].generatedExpression == "(a * b)" && columns[5].defaultExpression == nil && columns[5].mayBeOmitted)
        #expect(columns[5].type.name == "numeric(12,2)")
        #expect(columns[6].identity == .byDefault && columns[6].collation == "C")
        #expect(columns[7].references == PGForeignKeyTarget(table: PGRelationRef(database: "db", schema: "Other Schema", name: "People"),
                                                            columns: ["person id"]))
    }

    @Test("Columns of only built-in types need no type query")
    func builtinColumns() async throws {
        let session = catalogSession([PGCatalogSQL.columns(filter: "a.attrelid = $1::pg_catalog.regclass"): .rows(Self.columnNames, [
            ["t", "id", "1", "20", "bigint", "t", nil, "", nil, nil, nil, "t", nil, nil, nil],
        ])])
        let columns = try await PostgresCatalog.columns(of: PGRelationRef(database: "db", schema: "public", name: "t"), session: session)
        #expect(columns.count == 1)
        #expect(session.executed.count == 1)
    }

    @Test("Columns by relation key each column by its relation's name")
    func columnsByRelation() async throws {
        let session = catalogSession([PGCatalogSQL.columns(filter: "n.nspname = $1 AND c.relkind IN ('r', 'p', 'v', 'm', 'f')"): .rows(Self.columnNames, [
            ["a", "x", "1", "23", "integer", "f", nil, "", nil, nil, nil, "f", nil, nil, nil],
            ["a", "y", "2", "25", "text", "f", nil, "", nil, nil, nil, "f", nil, nil, nil],
            ["b", "z", "1", "16", "boolean", "f", nil, "", nil, nil, nil, "f", nil, nil, nil],
        ])])
        let byRelation = try await PostgresCatalog.columnsByRelation(in: "public", database: "db", session: session)
        #expect(byRelation.mapValues { $0.map(\.name) } == [ScalarName("a"): ["x", "y"], ScalarName("b"): ["z"]])
        #expect(session.executed.first?.parameters == ["public"])
    }

    @Test("Columns by relation keep apart two tables whose names differ only in how an accent is written: catches one's columns offered for both, as a String key takes the two for one")
    func columnsByRelationOfAccentTwins() async throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let session = catalogSession([PGCatalogSQL.columns(filter: "n.nspname = $1 AND c.relkind IN ('r', 'p', 'v', 'm', 'f')"): .rows(Self.columnNames, [
            [composed, "x", "1", "23", "integer", "f", nil, "", nil, nil, nil, "f", nil, nil, nil],
            [decomposed, "y", "1", "25", "text", "f", nil, "", nil, nil, nil, "f", nil, nil, nil],
        ])])
        let byRelation = try await PostgresCatalog.columnsByRelation(in: "public", database: "db", session: session)
        #expect(byRelation.count == 2)
        #expect(byRelation[ScalarName(composed)]?.map(\.name) == ["x"])
        #expect(byRelation[ScalarName(decomposed)]?.map(\.name) == ["y"])
    }

    @Test("Object references tell apart names that differ only in how an accent is written, for every kind, as sets and dictionaries do: catches a DDL or privileges tab on one database, schema or role brought forward for the other")
    func objectRefsOfAccentTwins() {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        func table(_ name: String) -> PGRelationRef { PGRelationRef(database: "db", schema: "public", name: name) }
        let pairs: [(PGObjectRef, PGObjectRef)] = [
            (.database(composed), .database(decomposed)),
            (.schema(database: composed, name: "s"), .schema(database: decomposed, name: "s")),
            (.schema(database: "db", name: composed), .schema(database: "db", name: decomposed)),
            (.relation(table(composed)), .relation(table(decomposed))),
            (.function(database: composed, oid: 16_500), .function(database: decomposed, oid: 16_500)),
            (.type(database: composed, oid: 16_500), .type(database: decomposed, oid: 16_500)),
            (.index(table("t"), name: composed), .index(table("t"), name: decomposed)),
            (.trigger(table(composed), name: "t"), .trigger(table(decomposed), name: "t")),
            (.constraint(table("t"), name: composed), .constraint(table("t"), name: decomposed)),
            (.role(composed), .role(decomposed)),
            (.extensionNamed(database: "db", name: composed), .extensionNamed(database: "db", name: decomposed)),
        ]
        for (one, other) in pairs {
            #expect(one != other, "\(one)")
            #expect(Set([one, other]).count == 2, "\(one)")
            #expect(one == one && Set([one, one]).count == 1, "\(one)")
        }
        #expect(PGObjectRef.database("db") != .role("db"))
        #expect(PGObjectRef.function(database: "db", oid: 1) != .type(database: "db", oid: 1))
        #expect(PGObjectRef.function(database: "db", oid: 1) != .function(database: "db", oid: 2))
    }

    @Test("Databases, schemas, columns, constraints, indexes, triggers, extensions, roles, grants, locks and settings whose names differ only in how an accent is written have IDs of their own: catches a table or a list showing one row for both, or selecting the other")
    func idsOfAccentTwins() {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let text = PGTestTypes.text
        let pairs: [(AnyHashable, AnyHashable)] = [
            (PGDatabase(name: composed).id, PGDatabase(name: decomposed).id),
            (PGSchema(name: composed).id, PGSchema(name: decomposed).id),
            (PGColumnInfo(name: composed, position: 1, type: text).id, PGColumnInfo(name: decomposed, position: 2, type: text).id),
            (PGConstraint(name: composed, kind: .check, columns: [], definition: "CHECK (true)").id,
             PGConstraint(name: decomposed, kind: .check, columns: [], definition: "CHECK (true)").id),
            (PGIndex(name: composed, keys: ["id"]).id, PGIndex(name: decomposed, keys: ["id"]).id),
            (PGTrigger(name: composed, definition: "", function: "f").id, PGTrigger(name: decomposed, definition: "", function: "f").id),
            (PGExtension(name: composed, version: "1.0", schema: "public").id, PGExtension(name: decomposed, version: "1.0", schema: "public").id),
            (PGRole(name: composed).id, PGRole(name: decomposed).id),
            (PGGrant(grantee: composed, privilege: "SELECT").id, PGGrant(grantee: decomposed, privilege: "SELECT").id),
            (PGLock(processID: 1, lockType: "relation", mode: "AccessShareLock", isGranted: true, relation: composed).id,
             PGLock(processID: 1, lockType: "relation", mode: "AccessShareLock", isGranted: true, relation: decomposed).id),
            (PGSetting(name: composed, value: "on").id, PGSetting(name: decomposed, value: "on").id),
        ]
        for (one, other) in pairs {
            #expect(one != other && Set([one, other]).count == 2, "\(one)")
        }
        #expect(PGRole(name: composed).id == PGRole(name: "caf\u{E9}").id && PGRole(name: decomposed).id.text.unicodeScalars.count == 5)
    }

    @Test("Result types: built-in ones from PuggleDB's own table, others from one query; unknown ones left out")
    func typesByOID() async throws {
        let session = catalogSession([PGCatalogSQL.types: .rows(["oid", "name", "base_oid", "base_kind", "base_category", "element_oid", "labels"], [
            ["16500", "money_amount", "1700", "b", "N", nil, nil],
            ["16501", "hstore", "16501", "b", "U", nil, nil],
            ["16502", "pair", "16502", "c", "C", nil, nil],
            ["16503", "mood_range", "16503", "r", "R", nil, nil],
            ["16504", "int_list", "1007", "b", "A", "23", nil],
        ])])
        let builtins = try await PostgresCatalog.types(oids: [23, 1184, 3807], database: "db", session: session)
        #expect(session.executed.isEmpty)
        #expect(builtins[1184] == PGType(oid: 1184, name: "timestamp with time zone", category: .timestamp))
        #expect(builtins[3807] == PGType(oid: 3807, name: "jsonb[]", category: .array, elementOID: 3802))
        let types = try await PostgresCatalog.types(oids: [16500, 16501, 16502, 16503, 16504, 16599, 25], database: "db", session: session)
        #expect(session.executed.first?.parameters == ["{16500,16501,16502,16503,16504,16599}"])
        #expect(types[16500] == PGType(oid: 16500, name: "money_amount", category: .decimal))
        #expect(types[16501] == PGType(oid: 16501, name: "hstore", category: .other))
        #expect(types[16502]?.category == .composite)
        #expect(types[16503]?.category == .range)
        #expect(types[16504] == PGType(oid: 16504, name: "int_list", category: .array, elementOID: 23))
        #expect(types[16599] == nil)
        #expect(types[25]?.name == "text")
    }

    @Test("Details read constraint kinds and actions, index keys and constraints, trigger functions and the tables that refer here")
    func details() async throws {
        let relationColumns = ["schema", "oid", "name", "kind", "owner", "estimated_rows", "total_size", "comment", "parent_schema", "parent_name",
                               "view_definition", "table_size", "indexes_size"]
        let session = catalogSession([
            PGCatalogSQL.relation(version: 170_002): .rows(relationColumns, [
                ["shop", "200", "orders", "r", "pug", "200", "131072", "One checkout each.", nil, nil, nil, "65536", "65536"],
            ]),
            PGCatalogSQL.columns(filter: "a.attrelid = $1"): .rows(Self.columnNames, [
                ["orders", "id", "1", "23", "integer", "t", nil, "d", nil, nil, nil, "t", nil, nil, nil],
                ["orders", "code", "2", "25", "text", "t", nil, "", nil, nil, nil, "f", nil, nil, nil],
            ]),
            PGCatalogSQL.constraints: .rows(["name", "kind", "columns", "definition", "foreign_schema", "foreign_relation", "foreign_columns",
                                             "on_update", "on_delete", "deferrable", "validated", "comment"], [
                ["orders_pkey", "p", "{id}", "PRIMARY KEY (id)", nil, nil, "{}", " ", " ", "f", "t", nil],
                ["orders_code_key", "u", "{code}", "UNIQUE (code)", nil, nil, "{}", " ", " ", "f", "t", nil],
                ["orders_customer_fkey", "f", "{customer_id,\"Region\"}", "FOREIGN KEY …", "shop", "customers", "{id,\"Region\"}", "c", "d",
                 "t", "f", "Who ordered"],
                ["orders_check", "c", "{code}", "CHECK (code <> '')", nil, nil, "{}", " ", " ", "f", "t", nil],
                ["orders_no_overlap", "x", "{during}", "EXCLUDE USING gist (during WITH &&)", nil, nil, "{}", " ", " ", "f", "t", nil],
                ["orders_code_not_null", "n", "{code}", "NOT NULL code", nil, nil, "{}", " ", " ", "f", "t", nil],
            ]),
            PGCatalogSQL.indexes: .rows(["name", "method", "is_unique", "is_primary", "is_valid", "predicate", "definition", "keys", "size", "scans",
                                         "comment", "constraint_name"], [
                ["orders_pkey", "btree", "t", "t", "t", nil, "CREATE UNIQUE INDEX orders_pkey ON orders USING btree (id)", "{id}", "16384", "12", nil,
                 "orders_pkey"],
                ["orders_lower_code", "btree", "f", "f", "f", "code <> ''", "CREATE INDEX …", "{\"lower(code)\",\"(id + 1)\"}", "8192", nil,
                 "Codes", nil],
            ]),
            PGCatalogSQL.triggers: .rows(["name", "definition", "function_schema", "function_name", "enabled", "comment"], [
                ["audit", "CREATE TRIGGER audit …", "Audit Area", "Log It", "f", "Logs"],
                ["builtin", "CREATE TRIGGER builtin …", "pg_catalog", "tsvector_update_trigger", "t", nil],
            ]),
            PGCatalogSQL.referencedBy: .rows(["schema", "relation", "name", "columns", "referenced_columns"], [
                ["shop", "order_items", "order_items_order_id_fkey", "{order_id}", "{id}"],
            ]),
        ])
        let details = try await PostgresCatalog.details(of: PGRelationRef(database: "db", schema: "shop", name: "orders"), session: session)
        #expect(session.executed.first?.parameters == ["shop.orders"])
        #expect(session.executed.dropFirst().allSatisfy { $0.parameters == ["200"] })
        #expect(details.relation.oid == 200 && details.tableSize == 65536 && details.indexesSize == 65536 && details.viewDefinition == nil)
        #expect(details.columns.map(\.name) == ["id", "code"])
        #expect(details.constraints.map(\.kind) == [.primaryKey, .unique, .foreignKey, .check, .exclusion, .notNull])
        let foreignKey = details.constraints[2]
        #expect(foreignKey.columns == ["customer_id", "Region"])
        #expect(foreignKey.foreignKey == PGForeignKeyTarget(table: PGRelationRef(database: "db", schema: "shop", name: "customers"), columns: ["id", "Region"]))
        #expect(foreignKey.onUpdate == .cascade && foreignKey.onDelete == .setDefault)
        #expect(foreignKey.isDeferrable && !foreignKey.isValidated && foreignKey.comment == "Who ordered")
        #expect(details.constraints[0].onDelete == nil && details.constraints[0].foreignKey == nil)
        #expect(details.indexes[0] == PGIndex(name: "orders_pkey", keys: ["id"], method: "btree", isUnique: true, isPrimary: true,
                                              definition: "CREATE UNIQUE INDEX orders_pkey ON orders USING btree (id)", size: 16384, scans: 12,
                                              constraint: "orders_pkey"))
        #expect(details.indexes[1].keys == ["lower(code)", "(id + 1)"])
        #expect(details.indexes[1].predicate == "code <> ''" && !details.indexes[1].isValid && details.indexes[1].scans == nil)
        #expect(details.triggers[0] == PGTrigger(name: "audit", definition: "CREATE TRIGGER audit …", function: "\"Audit Area\".\"Log It\"",
                                                 isEnabled: false, comment: "Logs"))
        #expect(details.triggers[1].function == "tsvector_update_trigger")
        #expect(details.referencedBy == [PGConstraintReference(table: PGRelationRef(database: "db", schema: "shop", name: "order_items"),
                                                               constraint: "order_items_order_id_fkey", columns: ["order_id"], referencedColumns: ["id"])])
        #expect(details.rowIdentity == ["id"])
    }

    @Test("Details of a relation that isn't there throw 42P01, and of an index (named like a table) 42809")
    func missingDetails() async throws {
        let session = catalogSession([:])
        do {
            _ = try await PostgresCatalog.details(of: PGRelationRef(database: "db", schema: "public", name: "gone"), session: session)
            Issue.record("Expected an error.")
        } catch let error as PGError {
            #expect(error.code == "42P01")
            #expect(error.message.contains("public.gone"))
        }
        let index = catalogSession([PGCatalogSQL.relation(version: 170_002): .rows(
            ["schema", "oid", "name", "kind", "owner", "estimated_rows", "total_size", "comment", "parent_schema", "parent_name", "view_definition",
             "table_size", "indexes_size"],
            [["public", "9", "orders_pkey", "i", "pug", "-1", "16384", nil, nil, nil, nil, nil, nil]])])
        do {
            _ = try await PostgresCatalog.details(of: PGRelationRef(database: "db", schema: "public", name: "orders_pkey"), session: index)
            Issue.record("Expected an error.")
        } catch let error as PGError {
            #expect(error.code == "42809")
            #expect(error.message == "“public.orders_pkey” isn’t a table, view, materialized view, foreign table or sequence.")
        }
    }

    @Test("Functions read their kinds; user types their details, built from each kind's columns")
    func functionsAndTypes() async throws {
        let session = catalogSession([
            PGCatalogSQL.functions: .rows(["oid", "name", "kind", "arguments", "result", "language", "comment"], [
                ["1", "award", "p", "IN who integer", "", "plpgsql", "Gives points"],
                ["2", "total", "a", "integer", "integer", "internal", nil],
                ["3", "rank_it", "w", "", "bigint", "internal", nil],
                ["4", "tier", "f", "points integer", "text", "sql", nil],
            ]),
            PGCatalogSQL.userTypes(version: 170_002): .rows(["oid", "name", "kind", "comment", "labels", "base_type", "not_null", "default_value", "collation",
                                                             "constraint_names", "constraint_definitions", "attributes", "subtype", "multirange"], [
                ["10", "mood", "e", "How it feels", "{sad,\"so so\",happy}", nil, "f", nil, nil, "{}", "{}", "{}", nil, nil],
                ["11", "amount", "d", nil, "{}", "numeric(12,2)", "t", "0", "C", "{positive,\"\\\"Not Huge\\\"\"}",
                 "{\"CHECK (VALUE > 0)\",\"CHECK (VALUE < 100) NOT VALID\"}", "{}", nil, nil],
                ["12", "pair", "c", nil, "{}", nil, "f", nil, nil, "{}", "{}", "{\"a integer\",\"\\\"B\\\" text\"}", nil, nil],
                ["13", "span", "r", nil, "{}", nil, "f", nil, nil, "{}", "{}", "{}", "date", "spans"],
                ["14", "blob", "b", nil, "{}", nil, "f", nil, nil, "{}", "{}", "{}", nil, nil],
            ]),
        ])
        let functions = try await PostgresCatalog.functions(in: "shop", database: "db", session: session)
        #expect(functions.map(\.kind) == [.procedure, .aggregate, .window, .function])
        #expect(functions[0] == PGFunction(schema: "shop", name: "award", oid: 1, kind: .procedure, arguments: "IN who integer", result: "",
                                           language: "plpgsql", comment: "Gives points"))
        #expect(functions[3].signature == "tier(points integer)")
        let types = try await PostgresCatalog.types(in: "shop", database: "db", session: session)
        #expect(types.map(\.kind) == [.enumeration, .domain, .composite, .range, .base])
        #expect(types[0].details == ["sad", "so so", "happy"] && types[0].comment == "How it feels")
        #expect(types[1].details == ["numeric(12,2)", "COLLATE \"C\"", "DEFAULT 0", "NOT NULL", "CONSTRAINT positive CHECK (VALUE > 0)",
                                     "CONSTRAINT \"Not Huge\" CHECK (VALUE < 100) NOT VALID"])
        #expect(types[2].details == ["a integer", "\"B\" text"])
        #expect(types[3].details == ["SUBTYPE = date", "MULTIRANGE_TYPE_NAME = spans"])
        #expect(types[4].details.isEmpty)
        #expect(session.executed.allSatisfy { $0.parameters == ["shop"] })
    }

    @Test("Extensions and exact counts read their single columns")
    func extensionsAndCounts() async throws {
        let session = catalogSession([
            PGCatalogSQL.extensions: .rows(["name", "version", "schema", "comment"], [["plpgsql", "1.0", "pg_catalog", "PL/pgSQL procedural language"]]),
            "SELECT pg_catalog.count(*) AS count FROM \"Odd\".\"Order Lines\"": .rows(["count"], [["600"]]),
        ])
        #expect(try await PostgresCatalog.extensions(in: "db", session: session)
                == [PGExtension(name: "plpgsql", version: "1.0", schema: "pg_catalog", comment: "PL/pgSQL procedural language")])
        let count = try await PostgresCatalog.exactRowCount(of: PGRelationRef(database: "db", schema: "Odd", name: "Order Lines"), session: session,
                                                            timeout: .seconds(5))
        #expect(count == 600)
    }

    @Test("A reply without a column the reader needs is an invalid reply naming it")
    func missingColumn() async throws {
        let session = catalogSession([PGCatalogSQL.schemas: .rows(["owner"], [["pug"]])])
        await #expect(throws: DatabaseError.invalidReply(InvalidReplyError(field: "name"))) {
            _ = try await PostgresCatalog.schemas(in: "db", session: session)
        }
    }
}
