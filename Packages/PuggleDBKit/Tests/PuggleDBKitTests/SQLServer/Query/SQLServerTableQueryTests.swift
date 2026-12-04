import Foundation
import Testing
@testable import PuggleDBKit

/// The T-SQL a table tab sends: pages with OFFSET … FETCH, counts and whole SELECTs.
@Suite("SQL Server table queries", .timeLimit(.minutes(1)))
struct SQLServerTableQueryTests {
    private let dialect = SQLServerDialect(server: nil)
    private let orders = SQLServerQueryTables.orders

    @Test("A page without a sort is ordered by its identity, else by (SELECT NULL), since OFFSET needs an ORDER BY: catches a page SQL Server refuses")
    func pageOrder() {
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders), offset: 0, limit: 100, identity: [])
            == "SELECT * FROM [dbo].[Orders] ORDER BY (SELECT NULL) OFFSET 0 ROWS FETCH NEXT 100 ROWS ONLY")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders), offset: 200, limit: 100, identity: ["id", "line"])
            == "SELECT * FROM [dbo].[Orders] ORDER BY [id], [line] OFFSET 200 ROWS FETCH NEXT 100 ROWS ONLY")
    }

    @Test("A sort that isn’t unique gets the identity columns it doesn’t name after it: catches pages that overlap")
    func tieBreakers() {
        let query = RelationalTableQuery(object: orders, whereClause: "status = 1", orderBy: "total DESC")
        #expect(dialect.pageSQL(query, offset: 0, limit: 50, identity: ["id"])
            == "SELECT * FROM [dbo].[Orders] WHERE status = 1 ORDER BY total DESC, [id] OFFSET 0 ROWS FETCH NEXT 50 ROWS ONLY")
        let sorted = RelationalTableQuery(object: orders, orderBy: "[id] DESC")
        #expect(dialect.pageSQL(sorted, offset: 0, limit: 50, identity: ["id"])
            == "SELECT * FROM [dbo].[Orders] ORDER BY [id] DESC OFFSET 0 ROWS FETCH NEXT 50 ROWS ONLY")
    }

    @Test("Typed keywords are taken off, and a clause ending in a -- comment ends its line: catches a comment that swallows the OFFSET")
    func clauseText() {
        let query = RelationalTableQuery(object: orders, whereClause: " WHERE status = 1 -- shipped ", orderBy: "ORDER BY name -- by name")
        #expect(dialect.pageSQL(query, offset: 0, limit: 10, identity: [])
            == "SELECT * FROM [dbo].[Orders] WHERE status = 1 -- shipped\nORDER BY name -- by name\nOFFSET 0 ROWS FETCH NEXT 10 ROWS ONLY")
        #expect(dialect.pageSQL(query, offset: 0, limit: 10, identity: ["id"])
            == "SELECT * FROM [dbo].[Orders] WHERE status = 1 -- shipped\nORDER BY name -- by name\n, [id] OFFSET 0 ROWS FETCH NEXT 10 ROWS ONLY")
        #expect(dialect.countSQL(query) == "SELECT COUNT_BIG(*) AS [count] FROM [dbo].[Orders] WHERE status = 1 -- shipped\n")
        #expect(dialect.selectSQL(query) == "SELECT * FROM [dbo].[Orders] WHERE status = 1 -- shipped\nORDER BY name -- by name\n")
    }

    @Test("A filter of nothing but comments is no filter, so the page, the count and the whole SELECT have no WHERE, and the bar finds nothing wrong with it: catches WHERE with nothing after it")
    func commentOnlyFilter() {
        for whereClause in ["-- status = 1", "/* status = /* nested */ 1 */", "--" + SQLServerJoinedMarks.accent + "x", " -- one\n-- two\n"] {
            let query = RelationalTableQuery(object: orders, whereClause: whereClause, orderBy: "total DESC")
            #expect(dialect.pageSQL(query, offset: 0, limit: 50, identity: ["id"]) == "SELECT * FROM [dbo].[Orders] ORDER BY total DESC, [id] OFFSET 0 ROWS FETCH NEXT 50 ROWS ONLY", "\(whereClause)")
            #expect(dialect.countSQL(query) == "SELECT COUNT_BIG(*) AS [count] FROM [dbo].[Orders]", "\(whereClause)")
            #expect(dialect.selectSQL(query) == "SELECT * FROM [dbo].[Orders] ORDER BY total DESC", "\(whereClause)")
            #expect(dialect.clauseProblem(in: whereClause) == nil, "\(whereClause)")
        }
        let unsorted = RelationalTableQuery(object: orders, whereClause: "-- status = 1")
        #expect(dialect.pageSQL(unsorted, offset: 0, limit: 50, identity: [])
            == "SELECT * FROM [dbo].[Orders] ORDER BY (SELECT NULL) OFFSET 0 ROWS FETCH NEXT 50 ROWS ONLY")
        #expect(dialect.selectSQL(unsorted) == "SELECT * FROM [dbo].[Orders]")
    }

    @Test("Chosen columns get the identity columns they leave out, and a page asks for at least one row: catches edits that can’t find their rows")
    func columnsAndLimits() {
        let query = RelationalTableQuery(object: orders, columns: ["name", "[total]", "[id]"])
        #expect(dialect.pageSQL(query, offset: -5, limit: 0, identity: ["id", "line"])
            == "SELECT name, [total], [id], [line] FROM [dbo].[Orders] ORDER BY [id], [line] OFFSET 0 ROWS FETCH NEXT 1 ROWS ONLY")
        #expect(dialect.selectSQL(query) == "SELECT name, [total], [id] FROM [dbo].[Orders]")
    }

    @Test("A key column whose name differs only in how an accent is written from a column shown or sorted by, which a binary collation keeps apart, is still read and still breaks ties: catches edits that can’t find their rows, and pages that overlap")
    func keyTwins() {
        let key = "Caf\u{E9}", twin = "Cafe\u{301}"
        func bytes(_ sql: String) -> [UInt8] { Array(sql.utf8) }
        let shown = RelationalTableQuery(object: orders, columns: ["[\(twin)]"])
        #expect(bytes(dialect.pageSQL(shown, offset: 0, limit: 10, identity: [key]))
            == bytes("SELECT [\(twin)], [\(key)] FROM [dbo].[Orders] ORDER BY [\(key)] OFFSET 0 ROWS FETCH NEXT 10 ROWS ONLY"))
        let sorted = RelationalTableQuery(object: orders, orderBy: "[\(twin)] DESC")
        #expect(bytes(dialect.pageSQL(sorted, offset: 0, limit: 10, identity: [key]))
            == bytes("SELECT * FROM [dbo].[Orders] ORDER BY [\(twin)] DESC, [\(key)] OFFSET 0 ROWS FETCH NEXT 10 ROWS ONLY"))
        let itself = RelationalTableQuery(object: orders, orderBy: "[\(key)] DESC", columns: ["[\(key)]"])
        #expect(bytes(dialect.pageSQL(itself, offset: 0, limit: 10, identity: [key]))
            == bytes("SELECT [\(key)] FROM [dbo].[Orders] ORDER BY [\(key)] DESC OFFSET 0 ROWS FETCH NEXT 10 ROWS ONLY"))
    }

    @Test("Names with brackets are doubled inside their brackets, and an object without a schema stands alone: catches SQL that breaks on ]")
    func names() {
        let odd = RelationalObjectRef(database: "shop", schema: "sales]x", name: "Order Lines")
        #expect(dialect.countSQL(RelationalTableQuery(object: odd)) == "SELECT COUNT_BIG(*) AS [count] FROM [sales]]x].[Order Lines]")
        #expect(dialect.selectSQL(RelationalTableQuery(object: RelationalObjectRef(database: "shop", schema: "", name: "t"))) == "SELECT * FROM [t]")
    }

    @Test("A clause ending in a -- comment ends its line even when the comment’s first character joins the dashes: catches a comment that swallows the OFFSET")
    func joinedComments() {
        for comment in ["--" + SQLServerJoinedMarks.accent + "x", "--" + SQLServerJoinedMarks.accent, "-- x" + SQLServerJoinedMarks.sign] {
            let query = RelationalTableQuery(object: orders, whereClause: "status = 1 " + comment, orderBy: "name " + comment)
            let page = dialect.pageSQL(query, offset: 0, limit: 10, identity: [])
            #expect(page.unicodeScalars.filter { $0 == "\n" }.count == 2, "\(page)")
            #expect(dialect.countSQL(query).unicodeScalars.last == "\n" && dialect.selectSQL(query).unicodeScalars.last == "\n")
        }
    }

    @Test("A sort of nothing but comments is no sort, so the page is ordered as an unsorted one is: catches ORDER BY with nothing after it")
    func commentOnlySort() {
        for orderBy in ["-- later", "/* by /* nested */ total */", "--" + SQLServerJoinedMarks.accent + "x"] {
            let query = RelationalTableQuery(object: orders, orderBy: orderBy)
            #expect(dialect.pageSQL(query, offset: 0, limit: 50, identity: ["id"]) == "SELECT * FROM [dbo].[Orders] ORDER BY [id] OFFSET 0 ROWS FETCH NEXT 50 ROWS ONLY", "\(orderBy)")
            #expect(dialect.pageSQL(query, offset: 0, limit: 50, identity: []) == "SELECT * FROM [dbo].[Orders] ORDER BY (SELECT NULL) OFFSET 0 ROWS FETCH NEXT 50 ROWS ONLY", "\(orderBy)")
            #expect(dialect.selectSQL(query) == "SELECT * FROM [dbo].[Orders]", "\(orderBy)")
        }
    }

    @Test("A missing index’s script keeps the table’s and database’s names inside its comment: catches a name that ends the comment and runs its rest as SQL")
    func missingIndexComment() {
        for name in ["x*/ DROP TABLE t --", "x*/" + SQLServerJoinedMarks.accent, "x" + SQLServerJoinedMarks.sign + "*/ DROP TABLE t --", "x/* y", "x*" + SQLServerJoinedMarks.accent + "/"] {
            for index in [RelationalMissingIndex(impact: 5, database: name, schema: "dbo", table: "t", createStatement: "CREATE INDEX i ON t (a);"),
                          RelationalMissingIndex(impact: 5, database: "shop", schema: "dbo", table: name, createStatement: "CREATE INDEX i ON t (a);")] {
                let script = SQLServerShowplan.missingIndexScript(index)
                let source = TSQLSource(script)
                #expect(source.tokens.first?.kind == .comment && source.tokens.first?.isUnterminated == false, "\(script)")
                #expect(source.tokens.dropFirst().first.map(source.text(of:)) == "CREATE", "\(script)")
            }
        }
        let plain = SQLServerShowplan.missingIndexScript(RelationalMissingIndex(impact: 5, database: "shop", schema: "dbo", table: "Orders", createStatement: "CREATE INDEX i ON t (a);"))
        #expect(plain.hasPrefix("/*\nA missing index on dbo.Orders in shop, which the plan expects to cut the statement’s cost by 5%.\n"))
    }
}
