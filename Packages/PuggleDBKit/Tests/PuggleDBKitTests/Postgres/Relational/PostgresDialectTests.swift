import Foundation
import Testing
@testable import PuggleDBKit

/// PostgreSQL’s SQL and values behind the shared protocols: each member must say exactly what PostgreSQL’s own code
/// says, since PostgreSQL’s windows now read and write through them.
@Suite("PostgreSQL dialect for the shared views", .timeLimit(.minutes(1)))
struct PostgresDialectTests {
    let dialect = PostgresDialect()
    let values = PostgresValueSemantics()

    // MARK: Values

    @Test("Values show, sort and check as PGValues does, each type read back from its shared form: catches a grid that shows t for true")
    func valueSemantics() throws {
        let bool = try #require(PGType.builtin(PGTypeOID.bool))
        let int = try #require(PGType.builtin(PGTypeOID.int4))
        let json = try #require(PGType.builtin(PGTypeOID.jsonb))
        let bytea = try #require(PGType.builtin(PGTypeOID.bytea))
        #expect(values.display("t", type: bool.relational, limit: 500) == "true")
        #expect(values.display(#"{"a": 1}"#, type: json.relational, limit: 500) == PGValues.display(#"{"a": 1}"#, type: json, limit: 500))
        #expect(values.display("\\x0102", type: bytea.relational, limit: 500) == PGValues.display("\\x0102", type: bytea, limit: 500))
        #expect(values.compare("9", "10", type: int.relational) == .orderedAscending)
        #expect(values.compare(nil, "10", type: int.relational) == .orderedDescending)
        #expect(values.problem(with: "twelve", for: int.relational) == PGValues.problem(with: "twelve", for: int))
        #expect(values.problem(with: "12", for: int.relational) == nil)
    }

    @Test("JSON is laid out to edit and everything else, XML too, starts as it is: catches the value editor changing an XML value")
    func editingText() throws {
        let json = try #require(PGType.builtin(PGTypeOID.json)).relational
        let xml = try #require(PGType.builtin(PGTypeOID.xml)).relational
        #expect(values.editingText(#"{"a":1}"#, type: json) == PGValues.prettyJSON(#"{"a":1}"#))
        #expect(values.editingText("<a><b/></a>", type: xml) == "<a><b/></a>")
        #expect(values.editingText(nil, type: json).isEmpty)
    }

    @Test("bytea reads in hex or the escape format, and is written as hex: catches a file loaded into a cell in the wrong form")
    func bytes() throws {
        let bytea = try #require(PGType.builtin(PGTypeOID.bytea)).relational
        #expect(values.bytes(of: "\\x01ff", type: bytea) == Data([0x01, 0xFF]))
        #expect(values.text(ofBytes: Data([0x01, 0xFF, 0x7A]), type: bytea) == "\\x01ff7a")
        #expect(values.bytes(of: values.text(ofBytes: Data([9, 8, 7]), type: bytea), type: bytea) == Data([9, 8, 7]))
    }

    // MARK: Syntax

    @Test("Names and literals are quoted as PostgreSQL quotes them, a name without a schema alone: catches copies naming “”.my_table")
    func quoting() {
        #expect(dialect.quoteIdentifier("Order Lines") == "\"Order Lines\"" && dialect.quoteIdentifier("orders") == "orders")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "d", schema: "Sales", name: "orders")) == "\"Sales\".orders")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "", schema: "", name: "my_table")) == "my_table")
        #expect(dialect.stringLiteral("it's") == "'it''s'")
        #expect(dialect.typedLiteral("42", type: RelationalColumnType(name: "integer")) == "'42'::integer" && dialect.typedLiteral(nil, type: RelationalColumnType(name: "integer")) == "NULL")
    }

    @Test("Tokens are PostgreSQL’s, each kind the shared one of the same name: catches SQL colored wrongly in the shared editor")
    func tokens() {
        let sql = "SELECT count(*)::int FROM \"Orders\" WHERE id = $1 -- note"
        let kinds = dialect.tokens(in: sql).map(\.kind)
        let expected = PostgresSQL.tokens(in: sql).map { PostgresDialect.kind(of: $0.kind) }
        #expect(kinds == expected)
        #expect(kinds.contains(.keyword) && kinds.contains(.function) && kinds.contains(.type) && kinds.contains(.quotedIdentifier)
                    && kinds.contains(.parameter) && kinds.contains(.comment))
        #expect(dialect.tokens(in: sql).map(\.range) == PostgresSQL.tokens(in: sql).map(\.range))
    }

    @Test("Statements, the one at the cursor, and a script as one batch: catches Run tinting a statement it won’t run")
    func statements() throws {
        let script = "SELECT 1;\n\nSELECT 2;\nSELECT 3;"
        #expect(dialect.statements(in: script) == PostgresSQL.statements(in: script))
        for location in [0, 9, 10, 11, 20, (script as NSString).length] {
            #expect(dialect.statement(at: location, in: script) == PostgresSQL.statement(at: location, in: script))
        }
        let batches = try dialect.batches(in: script)
        #expect(batches.count == 1 && batches.first?.text == script && batches.first?.range == NSRange(location: 0, length: (script as NSString).length))
        #expect(try dialect.batches(in: "  \n").isEmpty && dialect.batch(at: 3, in: script)?.text == script)
    }

    @Test("Parameters are $n, :name and :\"name\" in the console’s order, and prepare sends them as the console does: catches values sent to the wrong place")
    func parameters() {
        let sql = "SELECT :\"column\" FROM customers WHERE id = $1 AND name = :name"
        #expect(dialect.parameterNames(in: sql) == ["$1", ":name", ":\"column\""])
        let prepared = dialect.prepare(sql, values: ["$1": "3", ":name": "Sofia", ":\"column\"": "email"])
        #expect(prepared.sql == "SELECT email FROM customers WHERE id = $1 AND name = $2")
        #expect(prepared.parameters.map(\.value) == ["3", "Sofia"] && prepared.parameters.map(\.name) == [nil, ":name"])
        let nulls = dialect.prepare("SELECT $1::int", values: ["$1": nil])
        #expect(nulls.parameters.count == 1 && nulls.parameters.first?.value == nil)
    }

    @Test("Changes and read-only refusals, Format and a filter clause’s problems are PostgreSQL’s: catches a read-only connection running an UPDATE")
    func checks() {
        #expect(dialect.changesData("UPDATE orders SET note = 'x'") && !dialect.changesData("SELECT 1"))
        #expect(dialect.readOnlyRefusal("DELETE FROM orders")?.contains("read-only") == true && dialect.readOnlyRefusal("SELECT 1") == nil)
        #expect(dialect.format("select id,name from customers") == PostgresSQL.format("select id,name from customers"))
        #expect(dialect.clauseProblem(in: "status = (") != nil && dialect.clauseProblem(in: "status = 'shipped'") == nil)
        #expect(dialect.clauseProblem(in: "id = 1; DROP TABLE orders")?.message == PGTableQuerySQL.problem(in: "id = 1; DROP TABLE orders")?.0)
    }

    @Test("Completions come from the shared catalog, with the objects whose columns are missing: catches a console that never offers columns")
    func completions() {
        let customers = RelationalObjectRef(database: "shop", schema: "public", name: "customers")
        let catalog = RelationalCompletionCatalog(database: "shop", schemas: ["public"], defaultSchemas: ["public"],
                                                  objects: [RelationalObject(ref: customers, kind: .table)])
        let found = dialect.completions(in: "SELECT * FROM cus", cursor: 17, catalog: catalog)
        #expect(found.completions.items.contains { $0.text == "customers" })
        let columns = dialect.completions(in: "SELECT c. FROM customers c", cursor: 9, catalog: catalog)
        #expect(columns.missingColumns == [customers])
    }

    // MARK: Table queries

    @Test("A table query’s page, count and SELECT are PGTableQuery’s: catches pages that overlap")
    func tableQueries() {
        let object = RelationalObjectRef(database: "shop", schema: "public", name: "orders")
        let query = RelationalTableQuery(object: object, whereClause: "status = 'paid'", orderBy: "id DESC", columns: ["id", "status"])
        let postgres = PGTableQuery(relation: PGRelationRef(relational: object), whereClause: "status = 'paid'", orderBy: "id DESC", columns: ["id", "status"])
        #expect(dialect.pageSQL(query, offset: 50, limit: 50, identity: ["id"]) == postgres.pageSQL(offset: 50, limit: 50, identity: ["id"]))
        #expect(dialect.countSQL(query) == postgres.countSQL && dialect.selectSQL(query) == postgres.selectSQL)
    }

    @Test("The builder’s WHERE, ORDER BY and columns are written and read as PostgreSQL’s writers do: catches the builder and the filter bar disagreeing")
    func builder() throws {
        let enumType = PGType(oid: 16_385, name: "order_status", category: .enumeration, enumLabels: ["paid", "shipped"])
        let types = ["status": enumType, "customer_id": try #require(PGType.builtin(PGTypeOID.int4))]
        var builder = RelationalQueryBuilder()
        builder.add(RelationalCondition(column: "status", op: .equals, values: ["shipped"]))
        builder.add(RelationalCondition(column: "customer_id", op: .isIn, values: ["3", "7"]))
        builder.sortBy("ordered_at", ascending: false)
        builder.columns = [RelationalSelectColumn(column: "Order Date"), RelationalSelectColumn(column: "")]
        #expect(dialect.whereClause(builder.root, types: types.mapValues(\.relational)) == builder.whereClause(types: types))
        #expect(dialect.orderByClause(builder.sort) == builder.postgresOrderByClause())
        #expect(dialect.selectList(builder.columns) == ["\"Order Date\""])
        #expect(dialect.conditionOperators == RelationalConditionOperator.allCases)
        let read = dialect.readConditions("status = 'delivered' OR note IS NOT NULL")
        #expect(read.match == .any && read.items.compactMap(\.condition).map(\.column) == ["status", "note"])
        #expect(dialect.readSort("customer_id, ordered_at DESC").map(\.column) == ["customer_id", "ordered_at"])
    }

    @Test("Row changes are PGRowChanges’ statements, with their values as parameters or written in: catches a submit that sends other SQL")
    func rowChanges() throws {
        let ref = PGRelationRef(database: "shop", schema: "public", name: "notes")
        let table = PGTableDetails(relation: PGRelation(ref: ref, kind: .table), columns: [
            PGColumnInfo(name: "id", position: 1, type: try #require(PGType.builtin(PGTypeOID.int4)), isNullable: false, isPrimaryKey: true),
            PGColumnInfo(name: "body", position: 2, type: try #require(PGType.builtin(PGTypeOID.text))),
        ], constraints: [PGConstraint(name: "notes_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)")])
        var changes = RelationalRowChanges()
        changes.updates = [RelationalRowChanges.RowKey(values: ["id": "1"]): ["body": "changed"]]
        changes.inserts = [["body": "new"]]
        changes.insertDefaults = [["id"]]
        let shared = try dialect.rowChangeStatements(changes, table: table.relational, literals: false)
        let postgres = try changes.statements(for: table)
        #expect(shared.map(\.sql) == postgres.map(\.sql))
        #expect(shared.map { $0.parameters.map(\.value) } == postgres.map(\.parameters))
        let literal = try dialect.rowChangeStatements(changes, table: table.relational, literals: true)
        #expect(literal.allSatisfy(\.parameters.isEmpty) && literal.first?.sql.contains("'changed'") == true)
        #expect(throws: (any Error).self) {
            var orphan = RelationalRowChanges()
            orphan.deletes = [RelationalRowChanges.RowKey(values: ["id": "1"])]
            var keyless = table
            keyless.constraints = []
            _ = try dialect.rowChangeStatements(orphan, table: keyless.relational, literals: false)
        }
        #expect(dialect.transactionVerbs == ("BEGIN", "COMMIT", "ROLLBACK"))
    }

    @Test("Copied INSERTs read exactly as PGRowsText writes them, a row each or several to a statement: catches copies that change form")
    func inserts() {
        let columns = [PGColumn(name: "id", typeOID: PGTypeOID.int4), PGColumn(name: "name", typeOID: PGTypeOID.text), PGColumn(name: "paid", typeOID: PGTypeOID.bool)]
        let rows: [PGRow] = [["1", "Ann's", "t"], ["2", nil, "f"], ["3", "Bo", nil]]
        let ref = PGRelationRef(database: "shop", schema: "public", name: "customers")
        let shared = dialect.insertStatements(into: ref.relational, columns: columns.map(\.relational), rows: rows, rowsPerStatement: 1)
        #expect(shared.joined(separator: "\n") == PGRowsText.text(columns: columns, rows: rows, format: .sqlInsert, table: ref))
        let unnamed = dialect.insertStatements(into: RelationalObjectRef(database: "", schema: "", name: "my_table"), columns: columns.map(\.relational),
                                               rows: rows, rowsPerStatement: 1)
        #expect(unnamed.joined(separator: "\n") == PGRowsText.text(columns: columns, rows: rows, format: .sqlInsert))
        let grouped = dialect.insertStatements(into: ref.relational, columns: columns.map(\.relational), rows: rows, rowsPerStatement: 2)
        #expect(grouped == ["INSERT INTO public.customers (id, name, paid) VALUES (1, 'Ann''s', true), (2, NULL, false);",
                            "INSERT INTO public.customers (id, name, paid) VALUES (3, 'Bo', NULL);"])
    }

    // MARK: Plans

    @Test("Explain runs EXPLAIN (FORMAT JSON), and its result reads as the shared plan: catches a plan pane that stays empty")
    func explain() throws {
        #expect(dialect.explainScript(for: "SELECT 1;", analyze: true) == [PGExplainPlan.explainSQL(for: "SELECT 1;", analyze: true)])
        let url = try #require(Bundle.module.url(forResource: "index-scan", withExtension: "json", subdirectory: "Fixtures/PostgresExplain"))
        let json = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        let column = RelationalColumn(name: "QUERY PLAN", type: RelationalColumnType(name: "json", category: .json))
        let plan = try dialect.plan(from: [RelationalResult(columns: [column], rows: [[json]])], analyze: true)
        #expect(plan.statements.count == 1 && plan.root?.index == "orders_pkey" && plan.sourceFormat == .json && plan.source == json)
        #expect(throws: (any Error).self) { _ = try dialect.plan(from: [], analyze: false) }
    }
}
