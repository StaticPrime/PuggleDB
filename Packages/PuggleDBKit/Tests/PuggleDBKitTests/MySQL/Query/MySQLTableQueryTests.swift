import Foundation
import Testing
@testable import PuggleDBKit

/// A table tab’s MySQL: pages ordered so they never overlap, counts, whole selects, and the clause text typed in the
/// filter bar.
@Suite("MySQL table queries", .timeLimit(.minutes(1)))
struct MySQLTableQueryTests {
    private let dialect = MySQLDialect(server: MySQLQueryServers.mysql80)
    private let orders = MySQLQueryTables.orders

    @Test("A page is ordered by the sort, then the identity columns it doesn’t name, with LIMIT before OFFSET: catches pages that overlap when the sort isn’t unique")
    func pageOrder() {
        let query = RelationalTableQuery(object: orders, whereClause: "total > 5", orderBy: "total DESC")
        #expect(dialect.pageSQL(query, offset: 40, limit: 20, identity: ["id"])
            == "SELECT * FROM `shop`.`orders` WHERE total > 5 ORDER BY total DESC, id LIMIT 20 OFFSET 40")
        let sortedByKey = RelationalTableQuery(object: orders, orderBy: "ID desc")
        #expect(dialect.pageSQL(sortedByKey, offset: 0, limit: 10, identity: ["id"]) == "SELECT * FROM `shop`.`orders` ORDER BY ID desc LIMIT 10 OFFSET 0")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders), offset: 10, limit: 10, identity: ["order", "line"])
            == "SELECT * FROM `shop`.`orders` ORDER BY `order`, line LIMIT 10 OFFSET 10")
    }

    @Test("A table without a key and no sort has no ORDER BY at all: catches ORDER BY with nothing after it")
    func pageWithoutOrder() {
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders), offset: 0, limit: 50, identity: []) == "SELECT * FROM `shop`.`orders` LIMIT 50 OFFSET 0")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders), offset: -5, limit: 0, identity: []) == "SELECT * FROM `shop`.`orders` LIMIT 1 OFFSET 0")
    }

    @Test("Chosen columns get the identity columns they leave out, matched without regard to case: catches edits that can’t find their row")
    func selectedColumns() {
        let query = RelationalTableQuery(object: orders, columns: ["name", "`Total`"])
        #expect(dialect.pageSQL(query, offset: 0, limit: 5, identity: ["id", "total"]) == "SELECT name, `Total`, id FROM `shop`.`orders` ORDER BY id, total LIMIT 5 OFFSET 0")
        #expect(dialect.selectSQL(query) == "SELECT name, `Total` FROM `shop`.`orders`")
    }

    @Test("Keywords typed with a clause are taken off, and a clause ending in a # or -- comment ends its line: catches WHERE WHERE and a comment that swallows LIMIT")
    func clauseText() {
        let query = RelationalTableQuery(object: orders, whereClause: "WHERE id <= 3 -- the first three", orderBy: "order by id DESC # newest")
        #expect(dialect.pageSQL(query, offset: 0, limit: 10, identity: ["id"])
            == "SELECT * FROM `shop`.`orders` WHERE id <= 3 -- the first three\nORDER BY id DESC # newest\nLIMIT 10 OFFSET 0")
        #expect(dialect.countSQL(query) == "SELECT COUNT(*) AS `count` FROM `shop`.`orders` WHERE id <= 3 -- the first three\n")
        #expect(dialect.selectSQL(query) == "SELECT * FROM `shop`.`orders` WHERE id <= 3 -- the first three\nORDER BY id DESC # newest\n")
        let blockComment = RelationalTableQuery(object: orders, whereClause: "id = 1 /* one */")
        #expect(dialect.countSQL(blockComment) == "SELECT COUNT(*) AS `count` FROM `shop`.`orders` WHERE id = 1 /* one */")
    }

    @Test("A sort that ends in a comment still gets its tie-breakers on a line of their own: catches the identity column commented out")
    func sortEndingInComment() {
        let query = RelationalTableQuery(object: orders, orderBy: "total -- biggest")
        #expect(dialect.pageSQL(query, offset: 0, limit: 10, identity: ["id"]) == "SELECT * FROM `shop`.`orders` ORDER BY total -- biggest\n, id LIMIT 10 OFFSET 0")
    }

    @Test("Names of databases and tables go in backticks with backticks doubled: catches a table named after a reserved word or with a backtick")
    func objectNames() {
        let odd = RelationalObjectRef(database: "my db", schema: "", name: "order`s")
        #expect(dialect.countSQL(RelationalTableQuery(object: odd)) == "SELECT COUNT(*) AS `count` FROM `my db`.`order``s`")
        let bare = RelationalObjectRef(database: "", schema: "", name: "t")
        #expect(dialect.selectSQL(RelationalTableQuery(object: bare)) == "SELECT * FROM `t`")
    }

    @Test("The transaction verbs are MySQL’s: catches BEGIN TRANSACTION sent to MySQL")
    func transactionVerbs() {
        #expect(dialect.transactionVerbs == ("START TRANSACTION", "COMMIT", "ROLLBACK"))
    }

    @Test("Multi-row INSERTs use literals that read the same in every sql_mode, at most the rows asked for each: catches a backslash read as an escape")
    func insertStatements() {
        let columns = [RelationalColumn(name: "id", type: MySQLQueryTypes.int), RelationalColumn(name: "name", type: MySQLQueryTypes.varchar),
                       RelationalColumn(name: "data", type: MySQLQueryTypes.varbinary), RelationalColumn(name: "flags", type: MySQLQueryTypes.bit),
                       RelationalColumn(name: "active", type: MySQLQueryTypes.tinyint1), RelationalColumn(name: "place", type: MySQLQueryTypes.point)]
        let rows: [RelationalRow] = [["1", "it's", "0x0a0b", "00000101", "true", "SRID=4326;POINT(1 2)"], ["2", "C:\\temp", "\\x0c", nil, "f", "POINT(3 4)"],
                                     ["3", "x", "0x", "1", "0", nil]]
        let statements = dialect.insertStatements(into: orders, columns: columns, rows: rows, rowsPerStatement: 2)
        #expect(statements.count == 2)
        #expect(statements[0] == """
            INSERT INTO `shop`.`orders` (`id`, `name`, `data`, `flags`, `active`, `place`) VALUES
                (1, 'it''s', 0x0A0B, b'00000101', 1, ST_GeomFromText('POINT(1 2)', 4326)),
                (2, _utf8mb4 X'433A5C74656D70', 0x0C, NULL, 0, ST_GeomFromText('POINT(3 4)', 0));
            """)
        #expect(statements[1].hasSuffix("(3, 'x', X'', b'1', 0, NULL);"))
        #expect(dialect.insertStatements(into: orders, columns: [], rows: [[]], rowsPerStatement: 10) == ["INSERT INTO `shop`.`orders` () VALUES ();"])
        #expect(dialect.insertStatements(into: orders, columns: columns, rows: [], rowsPerStatement: 10).isEmpty)
    }
}
