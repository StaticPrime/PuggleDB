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

    @Test("A key column whose name differs only in how an accent is written from a column asked for or sorted by, which PostgreSQL keeps apart, is still read and still breaks ties: catches edits that can't find their rows, and pages that overlap")
    func keyTwins() {
        let key = "caf\u{E9}", twin = "cafe\u{301}"
        func bytes(_ sql: String) -> [UInt8] { Array(sql.utf8) }
        var query = PGTableQuery(relation: Self.orders, orderBy: "\"\(twin)\" DESC")
        query.columns = ["\"\(twin)\""]
        #expect(bytes(query.pageSQL(offset: 0, limit: 10, identity: [key]))
            == bytes("SELECT \"\(twin)\", \"\(key)\" FROM public.orders ORDER BY \"\(twin)\" DESC, \"\(key)\" LIMIT 10 OFFSET 0"))
        query.columns = ["\"\(key)\""]
        #expect(bytes(query.pageSQL(offset: 0, limit: 10, identity: [key])) == bytes("SELECT \"\(key)\" FROM public.orders ORDER BY \"\(twin)\" DESC, \"\(key)\" LIMIT 10 OFFSET 0"))
    }

    @Test("Count and the whole SELECT: the count leaves the order out, the SELECT the paging")
    func countAndSelect() {
        let query = PGTableQuery(relation: Self.orders, whereClause: "status = 'paid'", orderBy: "created_at DESC", columns: ["id", "total"])
        #expect(query.countSQL == "SELECT count(*) FROM public.orders WHERE status = 'paid'")
        #expect(query.selectSQL == "SELECT id, total FROM public.orders WHERE status = 'paid' ORDER BY created_at DESC")
        #expect(PGTableQuery(relation: Self.orders).countSQL == "SELECT count(*) FROM public.orders")
    }

    @Test("A filter of nothing but comments is no filter, so the page, the count and the whole SELECT have no WHERE, and the bar finds nothing wrong with it: catches WHERE with nothing after it")
    func commentOnlyFilter() {
        for whereClause in ["-- status = 'paid'", "/* status = /* nested */ 'paid' */", " -- one\n-- two\n"] {
            let query = PGTableQuery(relation: Self.orders, whereClause: whereClause, orderBy: "total DESC")
            #expect(query.pageSQL(offset: 0, limit: 50) == "SELECT * FROM public.orders ORDER BY total DESC LIMIT 50 OFFSET 0", "\(whereClause)")
            #expect(query.pageSQL(offset: 0, limit: 50, identity: ["id"]) == "SELECT * FROM public.orders ORDER BY total DESC, id LIMIT 50 OFFSET 0", "\(whereClause)")
            #expect(query.countSQL == "SELECT count(*) FROM public.orders", "\(whereClause)")
            #expect(query.selectSQL == "SELECT * FROM public.orders ORDER BY total DESC", "\(whereClause)")
            #expect(query.problems().whereProblem == nil, "\(whereClause)")
        }
        let unsorted = PGTableQuery(relation: Self.orders, whereClause: "-- status = 'paid'")
        #expect(unsorted.pageSQL(offset: 0, limit: 50, identity: ["id"]) == "SELECT * FROM public.orders LIMIT 50 OFFSET 0")
        #expect(unsorted.selectSQL == "SELECT * FROM public.orders")
    }

    @Test("The clauses' own keywords typed in the bar are taken off, and a -- comment at the end can't swallow what follows")
    func clauseText() {
        let typed = PGTableQuery(relation: Self.orders, whereClause: "WHERE status = 'paid'", orderBy: "order by id")
        #expect(typed.selectSQL == "SELECT * FROM public.orders WHERE status = 'paid' ORDER BY id")
        let commented = PGTableQuery(relation: Self.orders, whereClause: "status = 'paid' -- only paid", orderBy: "id -- oldest first")
        #expect(commented.pageSQL(offset: 0, limit: 5) == "SELECT * FROM public.orders WHERE status = 'paid' -- only paid\nORDER BY id -- oldest first\n LIMIT 5 OFFSET 0")
        #expect(PGTableQuery(relation: Self.orders, whereClause: "a = 1 -- x").countSQL == "SELECT count(*) FROM public.orders WHERE a = 1 -- x\n")
    }

    @Test("A sort that isn't unique gets the key columns it doesn't name after it, a bare name read as PostgreSQL folds it, while a page with no sort keeps the server's order: catches pages that repeat or skip rows")
    func tieBreakers() {
        func page(_ orderBy: String, identity: [String] = ["id"]) -> String {
            PGTableQuery(relation: Self.orders, whereClause: "total > 5", orderBy: orderBy).pageSQL(offset: 50, limit: 50, identity: identity)
        }
        #expect(page("status") == "SELECT * FROM public.orders WHERE total > 5 ORDER BY status, id LIMIT 50 OFFSET 50")
        #expect(page("ORDER BY status DESC NULLS FIRST, lower(note)", identity: ["Region", "id"])
            == #"SELECT * FROM public.orders WHERE total > 5 ORDER BY status DESC NULLS FIRST, lower(note), "Region", id LIMIT 50 OFFSET 50"#)
        // A key the sort names already, quoted or bare, isn't added again.
        #expect(page("id DESC") == "SELECT * FROM public.orders WHERE total > 5 ORDER BY id DESC LIMIT 50 OFFSET 50")
        #expect(page("status, ID NULLS FIRST") == "SELECT * FROM public.orders WHERE total > 5 ORDER BY status, ID NULLS FIRST LIMIT 50 OFFSET 50")
        #expect(page(#""id", status"#) == #"SELECT * FROM public.orders WHERE total > 5 ORDER BY "id", status LIMIT 50 OFFSET 50"#)
        #expect(page(#""Region" DESC"#, identity: ["Region", "id"]) == #"SELECT * FROM public.orders WHERE total > 5 ORDER BY "Region" DESC, id LIMIT 50 OFFSET 50"#)
        // A quoted name keeps its case and a bare one folds, so these name other columns than the key; a reserved word
        // is the server's own (the user's name), not a column.
        #expect(page(#""ID""#) == #"SELECT * FROM public.orders WHERE total > 5 ORDER BY "ID", id LIMIT 50 OFFSET 50"#)
        #expect(page("Region", identity: ["Region"]) == #"SELECT * FROM public.orders WHERE total > 5 ORDER BY Region, "Region" LIMIT 50 OFFSET 50"#)
        #expect(page("user", identity: ["user"]) == #"SELECT * FROM public.orders WHERE total > 5 ORDER BY user, "user" LIMIT 50 OFFSET 50"#)
        // No sort, no ORDER BY: the server's order stands.
        #expect(page("") == "SELECT * FROM public.orders WHERE total > 5 LIMIT 50 OFFSET 50")
        #expect(page(" \n ") == "SELECT * FROM public.orders WHERE total > 5 LIMIT 50 OFFSET 50")
        // Only the page: the count, and the whole SELECT that Copy and Open in Console take, keep the sort as written.
        let sorted = PGTableQuery(relation: Self.orders, orderBy: "status")
        #expect(sorted.selectSQL == "SELECT * FROM public.orders ORDER BY status")
        #expect(sorted.countSQL == "SELECT count(*) FROM public.orders")
    }

    @Test("A sort that ends in a -- comment still gets its tie-breakers, on a line of their own: catches the key commented out")
    func sortEndingInComment() {
        let query = PGTableQuery(relation: Self.orders, whereClause: "status = 'paid' -- only paid", orderBy: "total DESC -- biggest first")
        #expect(query.pageSQL(offset: 0, limit: 5, identity: ["id"])
            == "SELECT * FROM public.orders WHERE status = 'paid' -- only paid\nORDER BY total DESC -- biggest first\n, id LIMIT 5 OFFSET 0")
        let named = PGTableQuery(relation: Self.orders, orderBy: "id /* oldest */ -- first")
        #expect(named.pageSQL(offset: 0, limit: 5, identity: ["id"]) == "SELECT * FROM public.orders ORDER BY id /* oldest */ -- first\n LIMIT 5 OFFSET 0")
    }

    @Test("A sort of nothing but comments is no sort, so the page and the whole SELECT have no ORDER BY: catches ORDER BY with nothing after it")
    func commentOnlySort() {
        for orderBy in ["-- later", "/* by /* nested */ status */", " -- one\n-- two\n"] {
            let query = PGTableQuery(relation: Self.orders, whereClause: "total > 5", orderBy: orderBy)
            #expect(query.pageSQL(offset: 0, limit: 50, identity: ["id"]) == "SELECT * FROM public.orders WHERE total > 5 LIMIT 50 OFFSET 0", "\(orderBy)")
            #expect(query.selectSQL == "SELECT * FROM public.orders WHERE total > 5", "\(orderBy)")
        }
        let afterComment = PGTableQuery(relation: Self.orders, whereClause: "total > 5 -- big ones", orderBy: "-- later")
        #expect(afterComment.pageSQL(offset: 0, limit: 50, identity: ["id"]) == "SELECT * FROM public.orders WHERE total > 5 -- big ones\n LIMIT 50 OFFSET 0")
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

    @Test("A tab that can't change rows still breaks a sort's ties by the table's key, without reading the key into its page: catches a read-only tab's pages that repeat or skip rows")
    func tieBreakersWithoutIdentity() {
        var query = PGTableQuery(relation: Self.orders, orderBy: "status")
        #expect(query.pageSQL(offset: 50, limit: 50, identity: [], tieBreakers: ["id"]) == "SELECT * FROM public.orders ORDER BY status, id LIMIT 50 OFFSET 50")
        query.columns = ["status", "note"]
        #expect(query.pageSQL(offset: 50, limit: 50, identity: [], tieBreakers: ["id"]) == "SELECT status, note FROM public.orders ORDER BY status, id LIMIT 50 OFFSET 50")
        // A tab that edits reads the key too; a table with no key, or a page with no sort, has nothing to add.
        #expect(query.pageSQL(offset: 50, limit: 50, identity: ["id"], tieBreakers: ["id"]) == "SELECT status, note, id FROM public.orders ORDER BY status, id LIMIT 50 OFFSET 50")
        #expect(query.pageSQL(offset: 50, limit: 50, identity: [], tieBreakers: []) == "SELECT status, note FROM public.orders ORDER BY status LIMIT 50 OFFSET 50")
        query.orderBy = ""
        #expect(query.pageSQL(offset: 50, limit: 50, identity: [], tieBreakers: ["id"]) == "SELECT status, note FROM public.orders LIMIT 50 OFFSET 50")
    }
}
