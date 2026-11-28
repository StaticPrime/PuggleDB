import Foundation
import Testing
@testable import PuggleDBKit

/// SELECTs a find can run: what each condition becomes in the filter, and the projection, sort, skip and limit.
@Suite("SQL translation: finds")
struct SQLFindTranslationTests {
    @Test("SELECT * is a find with no projection, its results editable; WHERE, ORDER BY, LIMIT and OFFSET are the find's")
    func selectAll() throws {
        let translation = try SQLQuery.translate("SELECT * FROM orders WHERE status = 'shipped' ORDER BY orderedAt DESC, total LIMIT 10 OFFSET 20;")
        #expect(translation.collection == "orders")
        #expect(translation.isEditable)
        #expect(try SQLTest.find("SELECT * FROM orders WHERE status = 'shipped' ORDER BY orderedAt DESC, total LIMIT 10 OFFSET 20") == SQLTest.Find(
            filter: #"{ status: "shipped" }"#, projection: nil, sort: "{ orderedAt: -1, total: 1 }", skip: 20, limit: 10))
        #expect(try SQLTest.find("select * from orders") == SQLTest.Find(filter: "{}"))
        #expect(try SQLTest.find("SELECT * FROM orders LIMIT 5, 10")?.skip == 5)
        #expect(try SQLTest.find("SELECT * FROM orders LIMIT 5, 10")?.limit == 10)
        #expect(try SQLTest.find("SELECT * FROM orders OFFSET 3 ROWS FETCH FIRST 2 ROWS ONLY") == SQLTest.Find(filter: "{}", skip: 3, limit: 2))
    }

    @Test("Columns that are fields project them, without _id unless it's selected; only results with _id can be edited")
    func projection() throws {
        let plain = try SQLQuery.translate("SELECT name, address.city FROM customers")
        #expect(!plain.isEditable)
        #expect(try SQLTest.find("SELECT name, address.city FROM customers")?.projection == #"{ _id: 0, name: 1, "address.city": 1 }"#)
        let withID = try SQLQuery.translate("SELECT _id, name FROM customers")
        #expect(withID.isEditable)
        #expect(try SQLTest.find("SELECT _id, name FROM customers")?.projection == "{ _id: 1, name: 1 }")
        // A field inside one already selected, or selected twice, is one column.
        #expect(try SQLTest.find("SELECT address, address.city, name, name FROM customers")?.projection == "{ _id: 0, address: 1, name: 1 }")
        #expect(try SQLTest.find("SELECT c.name FROM customers c")?.projection == "{ _id: 0, name: 1 }")
        #expect(try SQLTest.find("SELECT customers.name FROM customers")?.projection == "{ _id: 0, name: 1 }")
        #expect(try SQLTest.find(#"SELECT "first name", `notes` FROM customers"#)?.projection == #"{ _id: 0, "first name": 1, notes: 1 }"#)
    }

    @Test("Comparisons with values are query operators; <> and NOT also leave out NULL and missing fields, as SQL does: catches total <> 5 matching documents without a total")
    func comparisons() throws {
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a = 1 AND b <> 'x' AND c != 2 AND d < 3 AND e <= 4 AND f > 5 AND g >= 6") ==
            #"{ a: 1, b: { $nin: ["x", null] }, c: { $nin: [2, null] }, d: { $lt: 3 }, e: { $lte: 4 }, f: { $gt: 5 }, g: { $gte: 6 } }"#)
        // A value on the left reads as the same comparison turned around.
        #expect(try SQLTest.filter("SELECT * FROM t WHERE 5 < total AND 'A' = status") == #"{ total: { $gt: 5 }, status: "A" }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE NOT a = 1") == "{ a: { $nin: [1, null] } }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE NOT a < 1") == "{ a: { $gte: 1 } }")
    }

    @Test("AND keeps one document, merging conditions on one field; OR is $or; precedence and parentheses as in SQL")
    func andOr() throws {
        #expect(try SQLTest.filter("SELECT * FROM t WHERE x > 1 AND x < 10 AND y = 2 AND y > 0") == "{ x: { $gt: 1, $lt: 10 }, y: { $eq: 2, $gt: 0 } }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a = 1 OR b = 2 AND c = 3") == "{ $or: [{ a: 1 }, { b: 2, c: 3 }] }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE (a = 1 OR b = 2) AND c = 3") == "{ $or: [{ a: 1 }, { b: 2 }], c: 3 }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a = 1 OR b = 2 OR c = 3") == "{ $or: [{ a: 1 }, { b: 2 }, { c: 3 }] }")
        // Two conditions one field can't hold at once, or two ORs: each its own document in $and.
        #expect(try SQLTest.filter("SELECT * FROM t WHERE x = 1 AND x = 2") == "{ $and: [{ x: 1 }, { x: 2 }] }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE (a = 1 OR b = 2) AND (c = 3 OR d = 4)") ==
            "{ $and: [{ $or: [{ a: 1 }, { b: 2 }] }, { $or: [{ c: 3 }, { d: 4 }] }] }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE TRUE") == "{}")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE FALSE") == "{ $expr: false }")
    }

    @Test("NOT goes down to the comparisons by SQL's rules: catches NOT (a = 1 AND b > 2) matching a missing a")
    func not() throws {
        #expect(try SQLTest.filter("SELECT * FROM t WHERE NOT (a = 1 AND b > 2)") == "{ $or: [{ a: { $nin: [1, null] } }, { b: { $lte: 2 } }] }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE NOT (a IS NULL OR b LIKE 'x%')") == "{ a: { $ne: null }, b: { $not: /^x/, $ne: null } }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE NOT NOT a = 1") == "{ a: 1 }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE NOT a IN (1, 2)") == "{ a: { $nin: [1, 2, null] } }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE NOT a BETWEEN 1 AND 2") == "{ $or: [{ a: { $lt: 1 } }, { a: { $gt: 2 } }] }")
    }

    @Test("A boolean column alone is = TRUE, and NOT of it = FALSE")
    func booleanColumns() throws {
        #expect(try SQLTest.filter("SELECT * FROM customers WHERE vip") == "{ vip: true }")
        #expect(try SQLTest.filter("SELECT * FROM customers WHERE NOT vip AND preferences.newsletter") == #"{ vip: false, "preferences.newsletter": true }"#)
        #expect(try SQLTest.filter("SELECT * FROM customers WHERE vip = TRUE") == "{ vip: true }")
    }

    @Test("IS NULL matches null and missing fields, IS NOT NULL a field that's there and isn't null")
    func isNull() throws {
        #expect(try SQLTest.filter("SELECT * FROM t WHERE phone IS NULL AND notes IS NOT NULL") == "{ phone: null, notes: { $ne: null } }")
        // A function that's NULL only for a NULL argument tests the argument.
        #expect(try SQLTest.filter("SELECT * FROM t WHERE UPPER(name) IS NULL") == "{ name: null }")
    }

    @Test("IN and NOT IN are $in and $nin, NOT IN leaving out NULL; BETWEEN includes both ends")
    func listsAndRanges() throws {
        #expect(try SQLTest.filter("SELECT * FROM t WHERE status IN ('A', 'B') AND kind NOT IN ('x')") ==
            #"{ status: { $in: ["A", "B"] }, kind: { $nin: ["x", null] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE total BETWEEN 10 AND 20") == "{ total: { $gte: 10, $lte: 20 } }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE total NOT BETWEEN 10 AND 20") == "{ $or: [{ total: { $lt: 10 } }, { total: { $gt: 20 } }] }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE d BETWEEN date('2024-01-01') AND date('2024-12-31 23:59')") ==
            #"{ d: { $gte: ISODate("2024-01-01T00:00:00.000Z"), $lte: ISODate("2024-12-31T23:59:00.000Z") } }"#)
    }

    @Test("LIKE is an anchored, case-sensitive regular expression with its text escaped, or equality without wildcards: catches 'a.b%' matching axb")
    func like() throws {
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a LIKE 'pug%' AND b LIKE '%pug' AND c LIKE '%pug%' AND d LIKE 'p_g' AND e LIKE 'a%b'") ==
            #"{ a: /^pug/, b: /pug\z/, c: /pug/, d: /^p.g\z/s, e: /^a.*b\z/s }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a LIKE 'a.b(c)+%' AND b LIKE '1/2%'") == #"{ a: /^a\.b\(c\)\+/, b: RegExp("^1/2", "") }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a LIKE 'pug' AND b NOT LIKE 'pug'") == #"{ a: "pug", b: { $nin: ["pug", null] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a NOT LIKE '%x'") == #"{ a: { $not: /x\z/, $ne: null } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a LIKE '%'") == "{ a: /^/ }")
    }

    @Test("In LIKE, a backslash (or ESCAPE's character) makes %, _ or itself literal; before anything else it's itself")
    func likeEscapes() throws {
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE a LIKE '50\%' AND b LIKE '50!%%' ESCAPE '!' AND c LIKE 'a\_b%'"#) ==
            #"{ a: "50%", b: /^50%/, c: /^a_b/ }"#)
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE a LIKE 'C:\\temp%' AND b LIKE 'x!!%' ESCAPE '!'"#) == #"{ a: /^C:\\temp/, b: /^x!/ }"#)
    }

    @Test("Values keep their types: Int32 when they fit, then Int64, decimals as Doubles, and constructors and date(…) as written")
    func literals() throws {
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a = 2147483647 OR b = 2147483648 OR c = -2147483648 OR d = 1.5 OR e = 1e3 OR f = .5") ==
            "{ $or: [{ a: 2147483647 }, { b: NumberLong(2147483648) }, { c: -2147483648 }, { d: 1.5 }, { e: 1000.0 }, { f: 0.5 }] }")
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a = -9223372036854775808") == #"{ a: NumberLong("-9223372036854775808") }"#)
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE _id = ObjectId('66f1c0a2e4b0c9a1d2f3e4a5') AND n = NumberLong(5) AND i = NumberInt('7') AND d = NumberDecimal("9.99")"#) ==
            #"{ _id: ObjectId("66f1c0a2e4b0c9a1d2f3e4a5"), n: NumberLong(5), i: 7, d: NumberDecimal("9.99") }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE u = UUID('73ffd264-44b3-4c69-90e8-e7d1dfc035d4') AND ts = Timestamp(1727712000, 1) AND b = BinData(0, 'AQID')") ==
            #"{ u: UUID("73ffd264-44b3-4c69-90e8-e7d1dfc035d4"), ts: Timestamp({ t: 1727712000, i: 1 }), b: BinData(0, "AQID") }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a = ISODate('2024-03-01T12:00:00Z') AND b = date('2024-03-01') AND c = date('2024-03-01 14:05') AND d = DATE '2024-03-01'") ==
            #"{ a: ISODate("2024-03-01T12:00:00.000Z"), b: ISODate("2024-03-01T00:00:00.000Z"), c: ISODate("2024-03-01T14:05:00.000Z"), d: ISODate("2024-03-01T00:00:00.000Z") }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE id = objectid('66f1c0a2e4b0c9a1d2f3e4a5')") == #"{ id: ObjectId("66f1c0a2e4b0c9a1d2f3e4a5") }"#)
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE s = 'it''s' AND t = 'a\nb' AND u = '$x' AND v = TRUE AND w = FALSE"#) ==
            #"{ s: "it's", t: "a\nb", u: "$x", v: true, w: false }"#)
    }

    @Test("A query document is a condition as written, alone or beside others; = with one compares a field with it")
    func documents() throws {
        #expect(try SQLTest.filter(#"SELECT * FROM orders WHERE { status: "A", total: { $gt: 100 } }"#) == #"{ status: "A", total: { $gt: 100 } }"#)
        #expect(try SQLTest.filter(#"SELECT * FROM orders WHERE { status: "A" } AND total > 5"#) == #"{ status: "A", total: { $gt: 5 } }"#)
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE name = { $regex: "^pug", $options: "i" }"#) == #"{ name: { $regex: "^pug", $options: "i" } }"#)
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE name <> { $regex: "^pug" } AND address = { city: "Paris" }"#) ==
            #"{ name: { $not: { $regex: "^pug" } }, address: { city: "Paris" } }"#)
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE NOT { status: "A" }"#) == #"{ $nor: [{ status: "A" }] }"#)
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE { $expr: { $gt: ["$a", "$b"] } } AND c > d"#) ==
            #"{ $expr: { $and: [{ $gt: ["$a", "$b"] }, { $gt: ["$c", "$d"] }, { $gt: ["$d", null] }] } }"#)
    }

    @Test("Fields compared with fields, or expressions, need $expr, guarded so a NULL can't make them true: catches price < cost matching a missing price")
    func expressions() throws {
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a = b") == #"{ $expr: { $and: [{ $eq: ["$a", "$b"] }, { $gt: ["$a", null] }] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a <> b") == #"{ $expr: { $and: [{ $ne: ["$a", "$b"] }, { $gt: ["$a", null] }, { $gt: ["$b", null] }] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a < b") == #"{ $expr: { $and: [{ $lt: ["$a", "$b"] }, { $gt: ["$a", null] }] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE a > b") == #"{ $expr: { $and: [{ $gt: ["$a", "$b"] }, { $gt: ["$b", null] }] } }"#)
        // Against a value written out: greater-than needs no guard, less-than does.
        #expect(try SQLTest.filter("SELECT * FROM t WHERE price * qty > 100") == #"{ $expr: { $gt: [{ $multiply: ["$price", "$qty"] }, 100] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE price * qty <= 100") ==
            #"{ $expr: { $and: [{ $lte: [{ $multiply: ["$price", "$qty"] }, 100] }, { $gt: [{ $multiply: ["$price", "$qty"] }, null] }] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE UPPER(name) <> 'PUG'") ==
            #"{ $expr: { $and: [{ $ne: [{ $cond: [{ $gt: ["$name", null] }, { $toUpper: "$name" }, null] }, "PUG"] }, { $gt: ["$name", null] }] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE status = 'A' AND total > subtotal") ==
            #"{ status: "A", $expr: { $and: [{ $gt: ["$total", "$subtotal"] }, { $gt: ["$subtotal", null] }] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE createdAt < NOW()") == #"{ $expr: { $and: [{ $lt: ["$createdAt", "$$NOW"] }, { $gt: ["$createdAt", null] }] } }"#)
        // x IN (a, 2) is x = a OR x = 2: a NULL x mustn't match a NULL a.
        #expect(try SQLTest.filter("SELECT * FROM t WHERE x IN (a, 2)") == #"{ $expr: { $and: [{ $in: ["$x", ["$a", 2]] }, { $gt: ["$x", null] }] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE x NOT IN (a, 2)") ==
            #"{ $expr: { $and: [{ $not: [{ $in: ["$x", ["$a", 2]] }] }, { $gt: ["$x", null] }, { $gt: ["$a", null] }] } }"#)
        #expect(try SQLTest.filter("SELECT * FROM t WHERE LOWER(name) LIKE '%pug%'") ==
            #"{ $expr: { $regexMatch: { input: { $cond: [{ $gt: ["$name", null] }, { $toLower: "$name" }, null] }, regex: /pug/ } } }"#)
    }

    @Test("A quoted name with a dot is one field, read with $getField; an array position goes in a query's path")
    func quotedAndPositionalNames() throws {
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE "a.b" = 1"#) == #"{ $expr: { $eq: [{ $getField: "a.b" }, 1] } }"#)
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE "address"."city" = 'Paris' AND items.0.sku = 'A'"#) == #"{ "address.city": "Paris", "items.0.sku": "A" }"#)
        #expect(try SQLTest.filter(#"SELECT * FROM t WHERE `$price` > 1"#) == #"{ $expr: { $gt: [{ $getField: { $literal: "$price" } }, 1] } }"#)
    }
}
