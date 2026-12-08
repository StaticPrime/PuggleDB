import Foundation
import Testing
@testable import PuggleDBKit

/// DynamoDB's PartiQL for the editor: its tokens, statements split at semicolons outside strings, names and comments,
/// the text each statement is sent as, `?` parameters, which statements change data, Format, filter clauses and
/// completions.
@Suite("DynamoDB PartiQL: syntax")
struct DynamoDBPartiQLSyntaxTests {
    let syntax = DynamoDBPartiQLSyntax()

    /// Each token's kind and text.
    func tokens(_ text: String) -> [(RelationalTokenKind, String)] {
        syntax.tokens(in: text).map { ($0.kind, (text as NSString).substring(with: $0.range)) }
    }

    @Test("Keywords, quoted names, strings with doubled quotes, numbers, parameters, set brackets and comments")
    func coloring() {
        let text = "SELECT \"Name\", size(tags) FROM \"orders\".\"by-total\" WHERE total >= -1.5e2 AND note = 'it''s' AND s = <<'a'>> AND x = ? -- end"
        let kinds = tokens(text)
        #expect(kinds.first! == (.keyword, "SELECT"))
        #expect(kinds.contains { $0 == (.quotedIdentifier, "\"Name\"") })
        #expect(kinds.contains { $0 == (.function, "size") })
        #expect(kinds.contains { $0 == (.identifier, "tags") })
        #expect(kinds.contains { $0 == (.quotedIdentifier, "\"by-total\"") })
        #expect(kinds.contains { $0 == (.number, "1.5e2") })
        #expect(kinds.contains { $0 == (.string, "'it''s'") })
        #expect(kinds.contains { $0 == (.punctuation, "<<") } && kinds.contains { $0 == (.punctuation, ">>") })
        #expect(kinds.contains { $0 == (.parameter, "?") })
        #expect(kinds.last! == (.comment, "-- end"))
        // A word that's a function's name but isn't called is a name.
        #expect(tokens("SELECT size FROM t").contains { $0 == (.identifier, "size") })
        // A backslash is no escape: the string ends at the next quote.
        #expect(tokens("'a\\' b").map(\.1) == ["'a\\'", "b"])
    }

    @Test("Statements split at semicolons outside strings, names and comments, without the semicolon or comments before them")
    func statements() throws {
        let script = "-- first\nSELECT * FROM t WHERE a = ';';\n\nUPDATE \"x;y\" SET b = 1 WHERE k = 'k' /* ; */;\nDELETE FROM t WHERE k = 1"
        let found = syntax.statements(in: script)
        #expect(found.map(\.text) == ["SELECT * FROM t WHERE a = ';'", "UPDATE \"x;y\" SET b = 1 WHERE k = 'k'", "DELETE FROM t WHERE k = 1"])
        #expect(found.map(\.line) == [2, 4, 5])
        let second = (script as NSString).range(of: "SET b")
        #expect(syntax.statement(at: second.location, in: script)?.text.hasPrefix("UPDATE") == true)
        // Just after a statement's semicolon on its line, it's still that statement.
        let afterFirst = (script as NSString).range(of: "';';").location + 4
        #expect(syntax.statement(at: afterFirst, in: script)?.text.hasPrefix("SELECT") == true)
        #expect(syntax.statements(in: " ;; -- nothing\n").isEmpty)
        #expect(try syntax.batches(in: script).count == 3)
    }

    @Test("A statement is sent without its comments and its semicolon")
    func sentText() {
        #expect(DynamoDBPartiQLSyntax.sentText("SELECT * -- all\nFROM t /* x */ WHERE a = '--' ;") == "SELECT *  \nFROM t   WHERE a = '--'")
        #expect(DynamoDBPartiQLSyntax.sentText("  SELECT 1  ") == "SELECT 1")
    }

    @Test("Each ? is a parameter of its own, in order")
    func parameters() {
        #expect(syntax.parameterNames(in: "SELECT * FROM t WHERE a = ? AND b IN [?, ?] AND c = '?'") == ["?1", "?2", "?3"])
        #expect(syntax.parameterNames(in: "SELECT * FROM t").isEmpty)
        let prepared = syntax.prepare("UPDATE t SET a = ? WHERE k = ?", values: ["?1": "5", "?2": nil])
        #expect(prepared.parameters.map(\.value) == ["5", nil])
    }

    @Test("SELECT and EXISTS read; INSERT, UPDATE, DELETE and anything else change data, and a read-only connection refuses them")
    func changes() {
        #expect(!syntax.changesData("SELECT * FROM t; select a from t"))
        #expect(syntax.changesData("SELECT * FROM t; INSERT INTO t VALUE {'k': 1}"))
        #expect(syntax.changesData("CREATE TABLE t"))
        #expect(syntax.readOnlyRefusal("SELECT * FROM t") == nil)
        #expect(syntax.readOnlyRefusal("update t set a = 1 where k = 1") == "This connection is read-only, so it can’t run UPDATE.")
        #expect(syntax.readOnlyRefusal("UPSERT x") == "This connection is read-only, so it runs only SELECT statements.")
    }

    @Test("Format puts keywords in capitals and each clause on a line of its own")
    func format() {
        #expect(syntax.format("select * from \"orders\" where customerId = 'C-1' and total > -5 order by orderDate desc")
            == "SELECT *\nFROM \"orders\"\nWHERE customerId = 'C-1' AND total > -5\nORDER BY orderDate DESC")
        #expect(syntax.format("update \"t\" set a = list_append(a, [1, 2]), b = b - 1 remove c where k = 'x' returning all new *")
            == "UPDATE \"t\"\nSET a = list_append(a, [1, 2]), b = b - 1\nREMOVE c\nWHERE k = 'x'\nRETURNING ALL NEW *")
        #expect(syntax.format("insert into t value {'k' : 'a', 's' : << 'x' , 'y' >>};delete from t where k = 'a'")
            == "INSERT INTO t\nVALUE {'k': 'a', 's': <<'x', 'y'>>};\n\nDELETE FROM t\nWHERE k = 'a'")
        #expect(syntax.format("-- note\nselect * from t") == "-- note\nSELECT *\nFROM t")
        #expect(syntax.format("SELECT 'unclosed") == "SELECT 'unclosed")
    }

    @Test("A filter's condition can't hold a semicolon, a line comment or brackets that don't pair")
    func clauses() {
        #expect(syntax.clauseProblem(in: "a = 1 AND b IN [1, 2]") == nil)
        #expect(syntax.clauseProblem(in: "a = 1; DELETE")?.message == "A semicolon would end the statement here.")
        #expect(syntax.clauseProblem(in: "a = 'x")?.message == "This string isn’t closed.")
        #expect(syntax.clauseProblem(in: "a IN [1, 2)")?.message == "This bracket doesn’t match.")
        #expect(syntax.clauseProblem(in: "a = 1 -- x")?.message.hasPrefix("A comment that runs") == true)
    }

    @Test("Names, strings and literals are written as PartiQL writes them")
    func literals() {
        #expect(syntax.quoteIdentifier("Order \"Lines\"") == "\"Order \"\"Lines\"\"\"")
        #expect(syntax.qualifiedName(RelationalObjectRef(database: "", schema: "orders", name: "by-total")) == "\"orders\".\"by-total\"")
        #expect(syntax.stringLiteral("it's") == "'it''s'")
        #expect(syntax.typedLiteral("12.50", type: RelationalColumnType(name: "Number", category: .decimal)) == "12.50")
        #expect(syntax.typedLiteral("true", type: RelationalColumnType(name: "Boolean", category: .boolean)) == "TRUE")
        #expect(syntax.typedLiteral(nil, type: RelationalColumnType(name: "String", category: .text)) == "NULL")
    }

    // MARK: Completions

    let catalog = DynamoDBPartiQLCatalog(tables: ["customers", "orders"], indexes: ["orders": ["by-total", "status-index"]],
                                         attributes: ["orders": ["customerId", "orderDate", "total"]])

    func complete(_ text: String) -> [String] {
        syntax.completions(in: text, cursor: (text as NSString).length, catalog: catalog).items.map(\.text)
    }

    @Test("Statement starts, tables after FROM, INTO and UPDATE, a table's indexes after its name and a dot, attributes elsewhere")
    func completions() {
        #expect(complete("") == DynamoDBPartiQLCompleter.statementStarts)
        #expect(complete("SEL") == ["SELECT"])
        #expect(complete("SELECT * FROM ") == ["\"customers\"", "\"orders\""])
        #expect(complete("SELECT * FROM o") == ["\"orders\""])
        #expect(complete("SELECT * FROM \"or") == ["\"orders\""])
        #expect(complete("UPDATE ") == ["\"customers\"", "\"orders\""])
        #expect(complete("SELECT * FROM \"orders\".") == ["\"by-total\"", "\"status-index\""])
        #expect(complete("INSERT ") == ["INTO"])
        let inWhere = complete("SELECT * FROM \"orders\" WHERE ")
        #expect(Array(inWhere.prefix(3)) == ["\"customerId\"", "\"orderDate\"", "\"total\""])
        #expect(inWhere.contains("begins_with") && inWhere.contains("BETWEEN"))
        #expect(complete("SELECT * FROM \"orders\" WHERE cus") == ["\"customerId\""])
        let range = syntax.completions(in: "SELECT * FROM \"orders\" WHERE \"cus", cursor: 33, catalog: catalog).range
        #expect(range == NSRange(location: 29, length: 4))
    }
}

/// Statements read into their parts, and whether a SELECT runs as a query or reads the whole table.
@Suite("DynamoDB PartiQL: statements")
struct DynamoDBPartiQLStatementTests {
    @Test("A SELECT's table, index, projection, WHERE clause and ORDER BY")
    func select() {
        let statement = DynamoDBPartiQLStatement("SELECT \"total\", address.city, tags[0] FROM \"orders\".\"by-total\" WHERE customerId = 'C-1' "
            + "AND total BETWEEN 10 AND 20 ORDER BY total DESC;")
        #expect(statement.kind == .select && statement.table == "orders" && statement.index == "by-total" && statement.problem == nil)
        #expect(statement.projection?.compactMap(\.path).map(\.description) == ["total", "address.city", "tags[0]"])
        #expect(statement.orderBy == [DynamoDBPartiQLOrder(path: DynamoDBAttributePath("total"), ascending: false)])
        guard case .and(let parts) = statement.condition else { Issue.record("\(String(describing: statement.condition))"); return }
        #expect(parts.first == .comparison(.path(DynamoDBAttributePath("customerId")), .equal, .value(.string("C-1"))))
        #expect(parts.last == .between(.path(DynamoDBAttributePath("total")), .value(ddN("10")), .value(ddN("20"))))
        #expect(!statement.changesData)
    }

    @Test("An INSERT's item with its parameters, an UPDATE's SET and REMOVE, a DELETE's RETURNING")
    func writes() {
        let insert = DynamoDBPartiQLStatement("INSERT INTO \"orders\" VALUE {'customerId': 'C-9', 'total': ?, 'tags': <<'a', 'b'>>, 'n': -2}")
        #expect(insert.kind == .insert && insert.table == "orders" && insert.parameterCount == 1 && insert.changesData)
        guard case .map(let members) = insert.item else { Issue.record("\(String(describing: insert.item))"); return }
        #expect(members.map(\.name) == ["customerId", "total", "tags", "n"])
        #expect(members[1].value == .parameter(0) && members[2].value == .value(.stringSet(["a", "b"])) && members[3].value == .value(ddN("-2")))
        #expect(insert.item?.value(parameters: [ddN("12.5")]) == .map(["customerId": "C-9", "total": ddN("12.5"), "tags": .stringSet(["a", "b"]),
                                                                        "n": ddN("-2")]))
        let update = DynamoDBPartiQLStatement("UPDATE \"orders\" SET status = 'SHIPPED' SET total = total + 1 REMOVE note, extra.x "
            + "WHERE customerId = 'C-1' AND orderDate = '2026-06-01' RETURNING ALL NEW *")
        #expect(update.kind == .update && update.assignments.map(\.path.description) == ["status", "total"] && update.returning == "ALL NEW *")
        #expect(update.removals.map(\.description) == ["note", "extra.x"])
        #expect(update.assignments[1].value == .arithmetic("+", .path(DynamoDBAttributePath("total")), .value(ddN("1"))))
        let delete = DynamoDBPartiQLStatement("delete from orders where customerId = ? returning all old *")
        #expect(delete.kind == .delete && delete.table == "orders" && delete.returning == "ALL OLD *" && delete.parameterCount == 1)
        let exists = DynamoDBPartiQLStatement("EXISTS(SELECT * FROM \"orders\" WHERE customerId = 'C-1' AND orderDate = 'x')")
        #expect(exists.kind == .exists && exists.table == "orders" && !exists.changesData)
        #expect(DynamoDBPartiQLStatement("GRANT ALL").kind == .unknown)
    }

    @Test("IN lists, NOT, OR, parentheses, IS MISSING and functions")
    func conditions() {
        let statement = DynamoDBPartiQLStatement("SELECT * FROM t WHERE (pk IN [1, 2] OR pk = ?) AND NOT begins_with(sk, 'a') AND x IS NOT MISSING "
            + "AND contains(tags, 'red') AND (y + 1) > 2")
        guard case .and(let parts) = statement.condition else { Issue.record("\(String(describing: statement.condition))"); return }
        #expect(parts.count == 5)
        #expect(parts[0] == .or([.in(.path(DynamoDBAttributePath("pk")), [.value(ddN("1")), .value(ddN("2"))]),
                                  .comparison(.path(DynamoDBAttributePath("pk")), .equal, .parameter(0))]))
        #expect(parts[1] == .not(.function("begins_with", [.path(DynamoDBAttributePath("sk")), .value(.string("a"))])))
        #expect(parts[2] == .not(.isMissing(.path(DynamoDBAttributePath("x")))))
        #expect(parts[3] == .function("contains", [.path(DynamoDBAttributePath("tags")), .value(.string("red"))]))
        #expect(parts[4] == .comparison(.arithmetic("+", .path(DynamoDBAttributePath("y")), .value(ddN("1"))), .greater, .value(ddN("2"))))
    }

    @Test("A SELECT runs as a query with = or IN on the partition key in every case; otherwise it reads the whole table")
    func readPlans() {
        func plan(_ where: String, key: String = "pk") -> DynamoDBPartiQLReadPlan {
            DynamoDBPartiQLStatement("SELECT * FROM \"t\"" + (`where`.isEmpty ? "" : " WHERE " + `where`)).readPlan(partitionKey: key)
        }
        for query in ["pk = 100", "100 = pk", "pk = 100 AND Address = 'x'", "pk = 100 OR pk = 200", "pk IN [100, 300, 234]", "\"pk\" = ?",
                      "(pk = 1 AND a > 2) OR pk = 3"] {
            #expect(plan(query) == .query, "\(query)")
        }
        for scan in ["", "pk > 1", "Total > 500", "Total IN [1, 2]", "pk = 100 OR Address = 'x'", "nested.pk = 1", "NOT pk = 1", "pk = other",
                     "pk <> 1"] {
            #expect(plan(scan).scans, "\(scan)")
        }
        #expect(plan("") == .scan("It has no WHERE clause, so DynamoDB reads every item of t."))
        let index = DynamoDBPartiQLStatement("SELECT * FROM \"orders\".\"status-index\" WHERE total > 5").readPlan(partitionKey: "status")
        #expect(index == .scan("Its WHERE clause doesn’t give the partition key, status, with = or IN, so DynamoDB reads every item of the index "
            + "status-index of orders and keeps those that match."))
        #expect(DynamoDBPartiQLStatement("DELETE FROM t WHERE pk = 1").readPlan(partitionKey: "pk") == .notARead)
    }

    @Test("Literals read and written, and parameters' values as typed")
    func literals() throws {
        let value: DynamoDBValue = .map(["s": "it's", "n": ddN("-1.50"), "b": true, "z": .null, "l": .list([ddN("1"), "x"]),
                                         "ss": .stringSet(["a", "b"]), "ns": .numberSet([DynamoDBNumber("1")!, DynamoDBNumber("2")!])])
        let text = try #require(DynamoDBPartiQLLiteral.text(value))
        #expect(text == "{'s': 'it''s', 'n': -1.50, 'b': TRUE, 'z': NULL, 'l': [1, 'x'], 'ss': <<'a', 'b'>>, 'ns': <<1, 2>>}")
        #expect(try DynamoDBPartiQLLiteral.value(from: text) == value)
        #expect(DynamoDBPartiQLLiteral.text(.binary(Data([1]))) == nil)
        #expect(throws: DynamoDBValueError.self) { try DynamoDBPartiQLLiteral.value(from: "1 2") }
        #expect(throws: DynamoDBValueError.self) { try DynamoDBPartiQLLiteral.value(from: "name") }
        #expect(DynamoDBPartiQLParameterValue.value(from: "42") == ddN("42"))
        #expect(DynamoDBPartiQLParameterValue.value(from: "'42'") == .string("42"))
        #expect(DynamoDBPartiQLParameterValue.value(from: "hello world") == .string("hello world"))
        #expect(DynamoDBPartiQLParameterValue.value(from: "{\"B\": \"AQID\"}") == .binary(Data([1, 2, 3])))
        #expect(DynamoDBPartiQLParameterValue.value(from: "[1, 'a']") == .list([ddN("1"), "a"]))
        #expect(DynamoDBPartiQLParameterValue.value(from: nil) == .null)
        #expect(DynamoDBPartiQLParameterValue.value(from: "true") == .bool(true))
    }
}

/// Items laid out in columns for the console's grid.
@Suite("DynamoDB PartiQL: item columns")
struct DynamoDBItemColumnsTests {
    @Test("Key attributes first, then the rest as first seen; missing attributes are nil; each column knows its types")
    func columns() {
        let items: [DynamoDBItem] = [["total": ddN("12.50"), "customerId": "C-1", "orderDate": "2026-06-01"],
                                     ["customerId": "C-2", "note": "rush", "total": "n/a", "orderDate": "2026-06-02"]]
        let table = DynamoDBItemColumns(items: items, keys: ["customerId", "orderDate", "missing"])
        #expect(table.columns.map(\.name) == ["customerId", "orderDate", "total", "note"])
        #expect(table.columns.map(\.isKey) == [true, true, false, false])
        #expect(table.columns[2].typeName == "Number or String" && table.columns[2].type == nil && table.columns[0].type == .string)
        #expect(table.rows[0][3] == nil && table.rows[1][3] == .string("rush"))
    }

    @Test("Cell text is exact, and reads back as the value for the column's type")
    func cells() {
        let values: [DynamoDBValue] = ["text", ddN("123456789012345678901234567890.12345678"), .bool(false), .null, .binary(Data([0, 255])),
                                       .map(["a": ddN("1")]), .list(["x", ddN("2")]), .stringSet(["a", "b"]),
                                       .numberSet([DynamoDBNumber("1.0")!]), .binarySet([Data([1])])]
        for value in values {
            let text = DynamoDBItemColumns.cellText(value)
            #expect(DynamoDBItemColumns.value(fromCellText: text, type: value.type) == value, "\(text)")
        }
        #expect(DynamoDBItemColumns.cellText(ddN("123456789012345678901234567890.12345678")) == "123456789012345678901234567890.12345678")
        #expect(DynamoDBItemColumns.cellText(.map(["a": ddN("1"), "b": "x"])) == "{\"a\":1,\"b\":\"x\"}")
    }
}
