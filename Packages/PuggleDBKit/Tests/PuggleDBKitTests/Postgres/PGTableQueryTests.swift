import Foundation
import Testing
@testable import PuggleDBKit

/// The SELECTs a table tab sends, and what keeps the filter bar's text from being sent.
@Suite("PostgreSQL table queries")
struct PGTableQueryTests {
    private static let orders = PGRelationRef(database: "shop", schema: "public", name: "orders")
    private static let lines = PGRelationRef(database: "shop", schema: "Sales", name: "Order Lines")

    @Test("A page selects every column, or the ones asked for and the identity columns they leave out")
    func pages() {
        var query = PGTableQuery(relation: Self.orders)
        #expect(query.pageSQL(offset: 0, limit: 50) == "SELECT * FROM public.orders LIMIT 50 OFFSET 0")
        #expect(query.pageSQL(offset: 100, limit: 50, identity: ["id"]) == "SELECT * FROM public.orders LIMIT 50 OFFSET 100")
        query.columns = ["status", #""Total""#]
        #expect(query.pageSQL(offset: 0, limit: 10, identity: ["id", "Total"]) == #"SELECT status, "Total", id FROM public.orders LIMIT 10 OFFSET 0"#)
        query.columns = ["ID", "status"]
        #expect(query.pageSQL(offset: 0, limit: 10, identity: ["id"]) == "SELECT ID, status FROM public.orders LIMIT 10 OFFSET 0")
        query = PGTableQuery(relation: Self.lines, whereClause: " qty > 1 ", orderBy: "qty DESC")
        #expect(query.pageSQL(offset: -5, limit: -1) == #"SELECT * FROM "Sales"."Order Lines" WHERE qty > 1 ORDER BY qty DESC LIMIT 0 OFFSET 0"#)
    }

    @Test("Count and the whole SELECT: the count leaves the order out, the SELECT the paging")
    func countAndSelect() {
        let query = PGTableQuery(relation: Self.orders, whereClause: "status = 'paid'", orderBy: "created_at DESC", columns: ["id", "total"])
        #expect(query.countSQL == "SELECT count(*) FROM public.orders WHERE status = 'paid'")
        #expect(query.selectSQL == "SELECT id, total FROM public.orders WHERE status = 'paid' ORDER BY created_at DESC")
        #expect(PGTableQuery(relation: Self.orders).countSQL == "SELECT count(*) FROM public.orders")
    }

    @Test("The clauses' own keywords typed in the bar are taken off, and a -- comment at the end can't swallow what follows")
    func clauseText() {
        let typed = PGTableQuery(relation: Self.orders, whereClause: "WHERE status = 'paid'", orderBy: "order by id")
        #expect(typed.selectSQL == "SELECT * FROM public.orders WHERE status = 'paid' ORDER BY id")
        let commented = PGTableQuery(relation: Self.orders, whereClause: "status = 'paid' -- only paid", orderBy: "id -- oldest first")
        #expect(commented.pageSQL(offset: 0, limit: 5) == "SELECT * FROM public.orders WHERE status = 'paid' -- only paid\nORDER BY id -- oldest first\n LIMIT 5 OFFSET 0")
        #expect(PGTableQuery(relation: Self.orders, whereClause: "a = 1 -- x").countSQL == "SELECT count(*) FROM public.orders WHERE a = 1 -- x\n")
    }

    @Test("Problems: an unclosed string, quoted name, dollar quote or comment, an unbalanced parenthesis or bracket, a semicolon")
    func problems() {
        func problem(_ text: String) -> (String, NSRange)? {
            PGTableQuery(relation: Self.orders, whereClause: text).problems().whereProblem
        }
        #expect(problem("status = 'paid' AND (total > 5 OR x IS NULL)") == nil)
        #expect(problem("status = 'paid") .map { $0.1 } == NSRange(location: 9, length: 1))
        #expect(problem("status = E'paid").map { $0.1 } == NSRange(location: 9, length: 2))
        #expect(problem(#"status = "paid"#)?.0 == "This quoted name isn't closed: it needs a \" at its end.")
        #expect(problem("x = $q$abc")?.0 == "This dollar-quoted string isn't closed: it needs $q$ at its end.")
        #expect(problem("x = 1 /* note")?.1 == NSRange(location: 6, length: 2))
        #expect(problem("(a = 1 OR b = 2")?.0 == "This parenthesis isn't closed.")
        #expect(problem("a = 1) OR (b = 2")?.1 == NSRange(location: 5, length: 1))
        #expect(problem("a = 1) OR (b = 2")?.0 == "This parenthesis closes nothing.")
        #expect(problem("a[1 = 2")?.0 == "This bracket isn't closed.")
        #expect(problem("a = 1; DROP TABLE orders")?.0 == "A semicolon would end the statement here.")
        #expect(problem("a = 1; DROP TABLE orders")?.1 == NSRange(location: 5, length: 1))
        #expect(problem("a = ';' AND b = 2 -- ;") == nil)
        // The first problem is the one reported.
        #expect(problem("(a = 1; 'x")?.1 == NSRange(location: 0, length: 1))
        let sort = PGTableQuery(relation: Self.orders, orderBy: "lower(name").problems()
        #expect(sort.whereProblem == nil && sort.orderByProblem?.0 == "This parenthesis isn't closed.")
    }
}
