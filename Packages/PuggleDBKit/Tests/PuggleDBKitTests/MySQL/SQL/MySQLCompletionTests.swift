import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL completions: tables, columns by table or alias, databases, the database a USE chose, procedures, variables,
/// types, keywords and statements, names in backticks where they need them, and the columns still to read.
@Suite("MySQL completions", .timeLimit(.minutes(1)))
struct MySQLCompletionTests {
    /// A catalog with two databases: shop (orders, customers, a view) and archive (old_orders), columns for orders and
    /// customers, a procedure and a function.
    static let catalog: RelationalCompletionCatalog = {
        func ref(_ database: String, _ name: String) -> RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: name) }
        func column(_ name: String, _ type: String, _ position: Int) -> RelationalColumnInfo {
            RelationalColumnInfo(name: name, position: position, type: RelationalColumnType(name: type))
        }
        return RelationalCompletionCatalog(
            database: "shop", databases: ["shop", "archive", "my shop"],
            objects: [RelationalObject(ref: ref("shop", "orders"), kind: .table), RelationalObject(ref: ref("shop", "customers"), kind: .table),
                      RelationalObject(ref: ref("shop", "Order Lines"), kind: .table), RelationalObject(ref: ref("shop", "recent"), kind: .view),
                      RelationalObject(ref: ref("archive", "old_orders"), kind: .table)],
            columns: [ref("shop", "orders"): [column("id", "int", 1), column("customer_id", "int", 2), column("total", "decimal(10,2)", 3),
                                              column("order", "int", 4)],
                      ref("shop", "customers"): [column("id", "int", 1), column("name", "varchar(100)", 2)]],
            routines: [RelationalRoutine(database: "shop", schema: "", name: "refresh_totals", kind: .procedure, arguments: "IN since DATE"),
                       RelationalRoutine(database: "shop", schema: "", name: "tax", kind: .function, arguments: "amount DECIMAL", result: "decimal")])
    }()

    /// The completions’ texts at the `|` in `text`.
    private func texts(_ text: String, aurora: Bool = false) -> [String] {
        completions(text, aurora: aurora).completions.items.map(\.text)
    }

    private func completions(_ text: String, aurora: Bool = false) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        let cursor = MySQLSyntaxTesting.offset(of: "|", in: text)
        let script = text.replacingOccurrences(of: "|", with: "")
        let dialect = aurora ? MySQLDialect(server: MySQLServerInfo(versionString: "8.0.42", flavor: .auroraMySQL(auroraVersion: "3.10.2"))) : MySQLSyntaxTesting.dialect
        return dialect.completions(in: script, cursor: cursor, catalog: Self.catalog)
    }

    @Test("After FROM and JOIN: the database’s tables and views bare, others after their database, databases, names in backticks when they need them: catches Order Lines offered bare")
    func tables() {
        let items = texts("SELECT * FROM |")
        #expect(items.contains("orders") && items.contains("recent") && items.contains("`Order Lines`"))
        #expect(items.contains("archive.old_orders") && items.contains("archive") && items.contains("`my shop`"))
        #expect(texts("SELECT * FROM orders o JOIN cu|") == ["customers"])
        #expect(texts("SELECT * FROM orders, |").contains("customers"))
        #expect(texts("UPDATE |").contains("orders") && texts("INSERT INTO |").contains("orders") && texts("DESCRIBE |").contains("orders"))
        #expect(texts("SELECT * FROM `Ord|") == ["Order Lines", "orders"])
        #expect(!texts("CREATE TABLE |").contains("orders"))
    }

    @Test("A USE before the cursor chooses the database bare names belong to: catches tables of the editor’s database offered after USE archive")
    func useContext() {
        let items = texts("USE archive;\nSELECT * FROM |")
        #expect(items.contains("old_orders") && items.contains("shop.orders") && !items.contains("orders"))
        #expect(texts("USE |").contains("archive"))
    }

    @Test("After a dot: an alias’s or a table’s columns, or a database’s objects; columns not read yet are asked for: catches o. offering nothing")
    func members() {
        #expect(texts("SELECT o.| FROM orders o") == ["id", "customer_id", "total", "`order`"])
        #expect(texts("SELECT orders.cu| FROM orders") == ["customer_id"])
        #expect(texts("SELECT * FROM archive.|") == ["old_orders"])
        #expect(texts("SELECT shop.|").contains("refresh_totals") && texts("SELECT shop.|").contains("orders"))
        let missing = completions("SELECT a.| FROM archive.old_orders a")
        #expect(missing.completions.items.isEmpty && missing.missingColumns == [RelationalObjectRef(database: "archive", schema: "", name: "old_orders")])
        #expect(texts("SELECT * FROM orders o WHERE o.`ord|") == ["order"])
    }

    @Test("Elsewhere: the statement’s columns (after their alias when two share a name), functions and keywords: catches id offered twice or bare when it’s ambiguous")
    func expressions() {
        let items = texts("SELECT | FROM orders o JOIN customers c ON c.id = o.customer_id")
        #expect(items.contains("o.id") && items.contains("c.id") && !items.contains("id"))
        #expect(items.contains("total") && items.contains("name") && items.contains("COUNT") && items.contains("FROM"))
        #expect(texts("SELECT * FROM orders WHERE tot|") == ["total"])
        #expect(texts("SELECT * FROM orders WHERE t|").contains("tax"))
        #expect(texts("SELECT * FROM orders WHERE total > 1 GR|").contains("GROUP BY"))
        #expect(texts("select * from orders where total > 1 gr|").contains("group by"))
        let ordered = texts("SELECT total AS amount, count(*) n FROM orders ORDER BY |")
        #expect(ordered.contains("amount") && ordered.contains("n"))
    }

    @Test("Common table expressions and derived tables offer their own columns: catches a CTE’s alias offering nothing")
    func derivedTables() {
        #expect(texts("WITH big (oid, amount) AS (SELECT id, total FROM orders) SELECT b.| FROM big b") == ["oid", "amount"])
        #expect(texts("SELECT d.| FROM (SELECT id, total AS amount FROM orders) AS d") == ["id", "amount"])
        #expect(texts("WITH big AS (SELECT id FROM orders) SELECT * FROM |").contains("big"))
    }

    @Test("Statements at a statement’s start, object kinds after CREATE, ALTER and DROP, what SHOW shows, procedures after CALL, types where types go: catches keywords offered where a type goes")
    func contexts() {
        #expect(texts("|").contains("SELECT") && texts("SELECT 1;\nup|") == ["update"])
        #expect(texts("DELIMITER //\nSELECT 1// up|") == ["update"])
        #expect(texts("CREATE |").contains("PROCEDURE") && texts("DROP |").contains("TABLE") && texts("ALTER |").contains("EVENT"))
        #expect(texts("SHOW |").contains("ENGINE INNODB STATUS") && texts("SHOW CREATE TABLE |").contains("orders"))
        #expect(texts("CALL |") == ["refresh_totals"])
        #expect(texts("SELECT CAST(total AS |) FROM orders").contains("SIGNED"))
        #expect(texts("CREATE TABLE t (id |").contains("BIGINT"))
        #expect(texts("CREATE PROCEDURE p() BEGIN DECLARE n |").contains("INT"))
        #expect(texts("INSERT INTO orders (id, |") == ["id", "customer_id", "total", "`order`"])
    }

    @Test("Variables: @ offers the script’s user variables, @@ system variables with their scopes (Aurora’s own only on Aurora), and a stored program its own: catches @@aurora_version offered on MySQL")
    func variables() {
        #expect(texts("SET @total = 1; SELECT @t|") == ["@total"])
        #expect(texts("SELECT @@autoc|") == ["@@autocommit"])
        #expect(texts("SELECT @@|").contains("@@global.") && texts("SELECT @@|").contains("@@sql_mode"))
        #expect(texts("SELECT @@session.time|") == ["@@session.time_zone"])
        #expect(texts("SELECT @@aurora|").isEmpty && texts("SELECT @@aurora|", aurora: true) == ["@@aurora_version", "@@aurora_server_id"])
        #expect(texts("CREATE PROCEDURE p(IN since DATE) BEGIN DECLARE total INT; SELECT si|").contains("since"))
    }

    @Test("System variables are described for any server, and only Aurora’s own name Aurora: catches @@innodb_read_only called an Aurora reader in every MySQL console")
    func systemVariableDetails() {
        let items = completions("SELECT @@innodb_read|").completions.items
        #expect(items.map(\.text) == ["@@innodb_read_only"] && items.first?.detail == "InnoDB takes no writes")
        #expect(completions("SELECT @@innodb_read|", aurora: true).completions.items.first?.detail == "InnoDB takes no writes")
        let named = MySQLVocabulary.systemVariables.filter { $0.detail.localizedCaseInsensitiveContains("aurora") }.map(\.name)
        #expect(named.isEmpty, "\(named)")
    }

    @Test("Nothing is offered inside a comment, a string or a number, or after a DELIMITER line’s delimiter: catches completions popping up in a string")
    func nowhere() {
        #expect(texts("SELECT 'or|'").isEmpty)
        #expect(texts("SELECT 1 -- or|").isEmpty)
        #expect(texts("SELECT 12|").isEmpty)
        #expect(texts("SELECT /* or| */ 1").isEmpty)
        #expect(texts("DELIMITER /|").isEmpty)
    }

    @Test("The range to replace is the partial word, inside the backticks for a quoted one: catches the opening backtick replaced away")
    func ranges() {
        let plain = completions("SELECT * FROM ord|")
        #expect(plain.completions.range == NSRange(location: 14, length: 3))
        let quoted = completions("SELECT * FROM `Ord|")
        #expect(quoted.completions.range == NSRange(location: 15, length: 3))
        #expect(completions("SELECT * FROM |").completions.range == NSRange(location: 14, length: 0))
    }

    @Test("Of two tables whose names differ only in how an accent is written, each is offered, and the one named as written gives its columns: catches the second dropped as a repeat of the first, or the other table’s columns offered after an alias")
    func equivalentNames() {
        let (composed, decomposed) = ("caf\u{E9}", "cafe\u{301}")
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "shop", schema: "", name: name) }
        var columns: [RelationalObjectRef: [RelationalColumnInfo]] = [:]
        columns[ref(composed)] = [RelationalColumnInfo(name: "a", position: 1, type: RelationalColumnType(name: "int"))]
        columns[ref(decomposed)] = [RelationalColumnInfo(name: "b", position: 1, type: RelationalColumnType(name: "int"))]
        let catalog = RelationalCompletionCatalog(database: "shop", databases: ["shop"], objects: [composed, decomposed].map { RelationalObject(ref: ref($0), kind: .table) },
                                                  columns: columns)
        func texts(_ text: String) -> [String] {
            let cursor = MySQLSyntaxTesting.offset(of: "|", in: text)
            return MySQLSyntaxTesting.dialect.completions(in: text.replacingOccurrences(of: "|", with: ""), cursor: cursor, catalog: catalog).completions.items.map(\.text)
        }
        let said = [composed, decomposed].map { [texts("SELECT c.| FROM `\($0)` c"), texts("SELECT * FROM shop.`\($0)` c WHERE c.|")] }
        #expect(said[0].allSatisfy { $0 == ["a"] } && said[1].allSatisfy { $0 == ["b"] }, "\(said)")
        let offered = [texts("SELECT * FROM |"), texts("SELECT * FROM shop.|")]
        #expect(offered.allSatisfy { items in [composed, decomposed].allSatisfy { name in items.filter { ScalarName.same($0, "`" + name + "`") }.count == 1 } },
                "\(offered)")
    }
}
