import Foundation
import Testing
@testable import PuggleDBKit

/// Completions in the SQL editor: what's offered where, and the range it replaces.
@Suite("SQL completions")
struct SQLCompletionTests {
    private static let collections = ["customers", "orders", "my-orders", "fs.files"]

    /// Completions with the cursor at `|` in `text`.
    private static func complete(_ text: String) -> ShellCompletions {
        let cursor = (text as NSString).range(of: "|").location
        let script = text.replacingOccurrences(of: "|", with: "")
        return SQLQuery.completions(in: script, cursor: cursor == NSNotFound ? script.utf16.count : cursor, collections: collections) { collection in
            switch collection {
            case "orders": ["_id", "status", "total", "customerId", "items.sku", "shipping address"]
            case "customers": ["_id", "name", "address.city", "address.zip", "vip"]
            default: []
            }
        }
    }

    private static func texts(_ text: String) -> [String] {
        complete(text).items.map(\.text)
    }

    @Test("At the start, SELECT; after FROM, JOIN or a comma in FROM, the collections, quoted when they need it")
    func collectionsAfterFrom() {
        #expect(Self.texts("|") == ["SELECT"])
        #expect(Self.texts("sel|") == ["select"])
        let from = Self.complete("SELECT * FROM |")
        #expect(from.range == NSRange(location: 14, length: 0))
        #expect(from.items == [
            ShellCompletion(text: "customers", kind: .collection), ShellCompletion(text: "orders", kind: .collection),
            ShellCompletion(text: "`my-orders`", kind: .collection), ShellCompletion(text: "`fs.files`", kind: .collection),
        ])
        let partial = Self.complete("SELECT * FROM or|")
        #expect(partial.range == NSRange(location: 14, length: 2))
        #expect(partial.items.map(\.text) == ["orders"])
        #expect(Self.texts("SELECT * FROM orders o JOIN cu|") == ["customers"])
        #expect(Self.texts("SELECT * FROM orders o, cu|") == ["customers"])
        #expect(Self.texts("SELECT * FROM orders o LEFT JOIN |").count == 4)
    }

    @Test("After a collection, the clauses that can follow it, ON first after a joined one")
    func afterCollections() {
        #expect(Self.texts("SELECT * FROM orders |") == ["AS", "WHERE", "JOIN", "LEFT JOIN", "INNER JOIN", "CROSS JOIN", "GROUP BY", "ORDER BY", "LIMIT"])
        #expect(Self.texts("SELECT * FROM orders o JOIN customers c |").first == "ON")
        #expect(!Self.texts("SELECT * FROM orders o CROSS JOIN customers c |").contains("ON"))
        #expect(Self.texts("SELECT * FROM orders o WH|") == ["WHERE"])
        #expect(Self.texts("select * from orders o le|") == ["left join"])
    }

    @Test("The fields of the statement's collection after SELECT, WHERE, GROUP BY and ORDER BY, even when FROM comes later; functions after them")
    func fields() {
        let select = Self.complete("SELECT na| FROM customers")
        #expect(select.range == NSRange(location: 7, length: 2))
        #expect(select.items == [ShellCompletion(text: "name", kind: .field)])
        #expect(Array(Self.texts("SELECT * FROM orders WHERE |").prefix(6)) == ["_id", "status", "total", "customerId", "items.sku", "`shipping address`"])
        #expect(Self.texts("SELECT * FROM orders WHERE st|") == ["status"])
        #expect(Self.texts("SELECT * FROM orders GROUP BY cu|") == ["customerId"])
        #expect(Self.texts("SELECT * FROM orders ORDER BY to|") == ["total"])
        #expect(Self.complete("SELECT up| FROM orders").items == [ShellCompletion(text: "upper", kind: .method, detail: "UPPER(text)")])
        #expect(Self.complete("SELECT SUBS| FROM orders").items.map(\.detail) == ["SUBSTRING(text, start, length)", "SUBSTR(text, start, length)"])
        #expect(Self.texts("SELECT * FROM orders WHERE _id = Obj|") == ["ObjectId"])
        #expect(Self.texts("SELECT |").first == "DISTINCT")
    }

    @Test("With an alias or a join, fields are offered after their collection's alias; after a dot, that collection's own")
    func aliases() {
        let joined = Self.texts("SELECT * FROM orders o JOIN customers c ON |")
        #expect(Array(joined.prefix(11)) == ["o._id", "o.status", "o.total", "o.customerId", "o.items.sku", "o.`shipping address`",
                                             "c._id", "c.name", "c.address.city", "c.address.zip", "c.vip"])
        let member = Self.complete("SELECT * FROM orders o JOIN customers c ON o.|")
        #expect(member.range == NSRange(location: 45, length: 0))
        #expect(member.items.map(\.text) == ["_id", "status", "total", "customerId", "items.sku", "`shipping address`"])
        #expect(Self.texts("SELECT c.na| FROM customers c") == ["name"])
        #expect(Self.texts("SELECT * FROM customers WHERE address.|") == ["city", "zip"])
        #expect(Self.texts("SELECT c.address.c| FROM customers c") == ["city"])
        #expect(Self.texts("SELECT customers.v| FROM customers") == ["vip"])
    }

    @Test("After a value, the keywords that can follow it; after IS, NULL; in CAST, the types; in CASE, its words")
    func keywordsAfterValues() {
        #expect(Self.texts("SELECT * FROM orders WHERE status |") == ["AND", "OR", "IS", "IN", "NOT", "LIKE", "BETWEEN", "GROUP BY", "ORDER BY", "LIMIT"])
        #expect(Self.texts("SELECT * FROM orders WHERE status IS |") == ["NULL", "NOT NULL"])
        #expect(Self.texts("SELECT * FROM orders ORDER BY total |") == ["ASC", "DESC", "LIMIT", "OFFSET"])
        #expect(Self.texts("SELECT * FROM orders GROUP |") == ["BY"])
        #expect(Self.texts("SELECT * FROM orders LIMIT 10 |") == ["OFFSET"])
        #expect(Self.texts("SELECT name | FROM customers") == ["FROM", "AS"])
        #expect(Self.texts("SELECT CAST(total AS |") == ["INT", "BIGINT", "DOUBLE", "DECIMAL", "VARCHAR", "TEXT", "DATE", "TIMESTAMP", "BOOLEAN", "OBJECTID"])
        #expect(Self.texts("SELECT CASE WHEN total > 1 T|") == ["THEN"])
        #expect(Self.texts("SELECT * FROM orders o JOIN customers c ON o.customerId = c._id |").prefix(3) == ["AND", "OR", "JOIN"])
    }

    @Test("Inside a string, a number, a comment or a document, nothing; in a quoted name, names without quotes of their own")
    func insideTokens() {
        #expect(Self.texts("SELECT * FROM orders WHERE status = 'pa|").isEmpty)
        #expect(Self.texts("SELECT * FROM orders WHERE total > 5 -- no|").isEmpty)
        #expect(Self.texts("SELECT * FROM orders /* sel| */").isEmpty)
        #expect(Self.texts("SELECT * FROM orders WHERE { sta|").isEmpty)
        #expect(Self.texts("SELECT * FROM orders WHERE total > 10|").isEmpty)
        #expect(Self.texts("SELECT * FROM orders WHERE _id = ObjectId('|").isEmpty)
        let quoted = Self.complete(#"SELECT * FROM orders WHERE "sta|"#)
        #expect(quoted.range == NSRange(location: 28, length: 3))
        #expect(quoted.items.map(\.text) == ["status"])
        #expect(Self.texts("SELECT * FROM `my-|") == ["my-orders"])
    }

    @Test("Completions look only at the statement the cursor is in")
    func statements() {
        #expect(Self.texts("SELECT * FROM customers; SELECT na| FROM orders").isEmpty)
        #expect(Self.texts("SELECT * FROM customers; SELECT st| FROM orders") == ["status"])
        #expect(Self.texts("SELECT * FROM orders;\n|") == ["SELECT"])
        #expect(Self.texts("SELECT 1 FROM t; sel|") == ["select"])
    }

    @Test("selectAll writes SELECT * FROM a collection, its name in backticks when it isn't a plain name")
    func selectAll() throws {
        #expect(SQLQuery.selectAll(from: "orders") == "SELECT * FROM orders")
        #expect(SQLQuery.selectAll(from: "my-orders") == "SELECT * FROM `my-orders`")
        #expect(SQLQuery.selectAll(from: "fs.files") == "SELECT * FROM `fs.files`")
        #expect(SQLQuery.selectAll(from: "order") == "SELECT * FROM `order`")
        #expect(SQLQuery.selectAll(from: "a`b") == "SELECT * FROM `a``b`")
        #expect(SQLQuery.selectAll(from: "prénom") == "SELECT * FROM `prénom`")
        #expect(SQLQuery.selectAll(from: "2024") == "SELECT * FROM `2024`")
        // Each reads back as the collection it names.
        for name in ["orders", "my-orders", "fs.files", "order", "a`b", "prénom", "2024", "with space"] {
            #expect(try SQLQuery.translate(SQLQuery.selectAll(from: name)).collection == name)
        }
    }
}
