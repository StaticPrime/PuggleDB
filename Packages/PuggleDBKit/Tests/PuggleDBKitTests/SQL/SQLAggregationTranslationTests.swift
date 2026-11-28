import Foundation
import Testing
@testable import PuggleDBKit

/// SELECTs that take an aggregation: computed columns, functions, grouping, DISTINCT and sorting by what's computed.
@Suite("SQL translation: aggregations")
struct SQLAggregationTranslationTests {
    @Test("Expressions and aliases are a $project; an unaliased expression is named by its SQL, a dot made _: catches a column named with a dot")
    func columns() throws {
        #expect(try SQLTest.pipeline("SELECT name AS n, total * 2 AS doubled, total * 1.5, UPPER(address.city) FROM orders") == [
            #"{ $project: { _id: 0, n: "$name", doubled: { $multiply: ["$total", 2] }, "total * 1_5": { $multiply: ["$total", 1.5] }, "UPPER(address_city)": { $cond: [{ $gt: ["$address.city", null] }, { $toUpper: "$address.city" }, null] } } }"#,
        ])
        #expect(try SQLTest.pipeline(#"SELECT name AS "Customer Name", _id AS id FROM t"#) == [#"{ $project: { _id: 0, "Customer Name": "$name", id: "$_id" } }"#])
        #expect(try SQLTest.pipeline("SELECT _id, total + 1 FROM t") == [#"{ $project: { _id: 1, "total + 1": { $add: ["$total", 1] } } }"#])
    }

    @Test("Values written out are $literal in $project, where a number or true would include a field, and text starting with $ everywhere")
    func literalColumns() throws {
        #expect(try SQLTest.pipeline("SELECT 1 AS one, true AS yes, NULL AS nothing, 'x' AS text, '$x' AS dollar, CONCAT(name, '$') AS c FROM t") == [
            #"{ $project: { _id: 0, one: { $literal: 1 }, yes: { $literal: true }, nothing: { $literal: null }, text: "x", dollar: { $literal: "$x" }, c: { $concat: ["$name", { $literal: "$" }] } } }"#,
        ])
    }

    @Test("Arithmetic chains into one operator; || and CONCAT are $concat; unary minus multiplies by -1")
    func arithmetic() throws {
        #expect(try SQLTest.pipeline("SELECT a + b + c AS s, a - b - c AS d, a * b * c AS p, a / b AS q, a % b AS r, -a AS n, a || b || 'x' AS t, CONCAT(a, ' ', b) AS u FROM t") == [
            #"{ $project: { _id: 0, s: { $add: ["$a", "$b", "$c"] }, d: { $subtract: [{ $subtract: ["$a", "$b"] }, "$c"] }, p: { $multiply: ["$a", "$b", "$c"] }, q: { $divide: ["$a", "$b"] }, r: { $mod: ["$a", "$b"] }, n: { $multiply: [-1, "$a"] }, t: { $concat: ["$a", "$b", "x"] }, u: { $concat: ["$a", " ", "$b"] } } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT (a + b) * c AS x, a + b * c AS y FROM t") == [
            #"{ $project: { _id: 0, x: { $multiply: [{ $add: ["$a", "$b"] }, "$c"] }, y: { $add: ["$a", { $multiply: ["$b", "$c"] }] } } }"#,
        ])
    }

    @Test("Text functions keep SQL's NULL, where MongoDB's would make it \"\" or fail: catches UPPER(missing) giving an empty string")
    func textFunctions() throws {
        #expect(try SQLTest.pipeline("SELECT UPPER(n) AS u, LOWER(n) AS l, LENGTH(n) AS len, CHAR_LENGTH(n) AS c, TRIM(n) AS t, LTRIM(n) AS lt, RTRIM(n) AS rt FROM t") == [
            #"{ $project: { _id: 0, u: { $cond: [{ $gt: ["$n", null] }, { $toUpper: "$n" }, null] }, l: { $cond: [{ $gt: ["$n", null] }, { $toLower: "$n" }, null] }, len: { $cond: [{ $gt: ["$n", null] }, { $strLenCP: "$n" }, null] }, c: { $cond: [{ $gt: ["$n", null] }, { $strLenCP: "$n" }, null] }, t: { $trim: { input: "$n", chars: " " } }, lt: { $ltrim: { input: "$n", chars: " " } }, rt: { $rtrim: { input: "$n", chars: " " } } } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT UPPER('pug') AS u FROM t") == [#"{ $project: { _id: 0, u: { $toUpper: "pug" } } }"#])
    }

    @Test("SUBSTRING counts from 1, so its start is one less in $substrCP; without a length it takes the rest")
    func substring() throws {
        #expect(try SQLTest.pipeline("SELECT SUBSTRING(n, 2, 3) AS a, SUBSTR(n, 1) AS b, SUBSTRING(n FROM i FOR 2) AS c FROM t") == [
            #"{ $project: { _id: 0, a: { $cond: [{ $gt: ["$n", null] }, { $substrCP: ["$n", 1, 3] }, null] }, b: { $cond: [{ $gt: ["$n", null] }, { $substrCP: ["$n", 0, { $strLenCP: "$n" }] }, null] }, c: { $cond: [{ $gt: ["$n", null] }, { $substrCP: ["$n", { $subtract: ["$i", 1] }, 2] }, null] } } }"#,
        ])
    }

    @Test("Number, missing-value and date functions, and NOW()")
    func otherFunctions() throws {
        #expect(try SQLTest.pipeline("SELECT ABS(x) AS a, ROUND(x) AS r, ROUND(x, 2) AS r2, CEIL(x) AS c, CEILING(x) AS c2, FLOOR(x) AS f FROM t") == [
            #"{ $project: { _id: 0, a: { $abs: "$x" }, r: { $round: ["$x", 0] }, r2: { $round: ["$x", 2] }, c: { $ceil: "$x" }, c2: { $ceil: "$x" }, f: { $floor: "$x" } } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT COALESCE(a, b, 0) AS c, IFNULL(a, 'none') AS i, NULLIF(a, 0) AS n FROM t") == [
            #"{ $project: { _id: 0, c: { $ifNull: ["$a", "$b", 0] }, i: { $ifNull: ["$a", "none"] }, n: { $cond: [{ $eq: ["$a", 0] }, null, "$a"] } } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT YEAR(d) AS y, MONTH(d) AS m, DAY(d) AS dd, HOUR(d) AS h, MINUTE(d) AS mi, SECOND(d) AS s, EXTRACT(YEAR FROM d) AS e, NOW() AS n, CURRENT_TIMESTAMP AS c FROM t") == [
            #"{ $project: { _id: 0, y: { $year: "$d" }, m: { $month: "$d" }, dd: { $dayOfMonth: "$d" }, h: { $hour: "$d" }, mi: { $minute: "$d" }, s: { $second: "$d" }, e: { $year: "$d" }, n: "$$NOW", c: "$$NOW" } }"#,
        ])
    }

    @Test("CASE is $cond for one WHEN and $switch for several, NULL without ELSE; a simple CASE compares its value with each WHEN")
    func caseWhen() throws {
        #expect(try SQLTest.pipeline("SELECT CASE WHEN total > 100 THEN 'big' WHEN total > 50 THEN 'medium' ELSE 'small' END AS size FROM orders") == [
            #"{ $project: { _id: 0, size: { $switch: { branches: [{ case: { $gt: ["$total", 100] }, then: "big" }, { case: { $gt: ["$total", 50] }, then: "medium" }], default: "small" } } } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT CASE WHEN vip THEN 1 END AS v FROM customers") == [
            #"{ $project: { _id: 0, v: { $cond: { if: { $eq: ["$vip", true] }, then: 1, else: null } } } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT CASE status WHEN 'paid' THEN 1 WHEN 'shipped' THEN 2 ELSE 0 END AS s FROM orders") == [
            #"{ $project: { _id: 0, s: { $switch: { branches: [{ case: { $eq: ["$status", "paid"] }, then: 1 }, { case: { $eq: ["$status", "shipped"] }, then: 2 }], default: 0 } } } }"#,
        ])
        // A condition as a value is true or false.
        #expect(try SQLTest.pipeline("SELECT total > 100 AS big, phone IS NULL AS noPhone FROM t") == [
            #"{ $project: { _id: 0, big: { $gt: ["$total", 100] }, noPhone: { $lte: ["$phone", null] } } }"#,
        ])
    }

    @Test("CAST is $convert to MongoDB's type")
    func cast() throws {
        #expect(try SQLTest.pipeline("SELECT CAST(a AS INT) AS i, CAST(a AS INTEGER) AS i2, CAST(a AS BIGINT) AS l, CAST(a AS DOUBLE) AS d, CAST(a AS DOUBLE PRECISION) AS d2, CAST(a AS DECIMAL) AS m, CAST(a AS VARCHAR) AS s, CAST(a AS TEXT) AS t, CAST(a AS DATE) AS dt, CAST(a AS BOOLEAN) AS b, CAST(a AS OBJECTID) AS o FROM t") == [
            #"{ $project: { _id: 0, i: { $convert: { input: "$a", to: "int" } }, i2: { $convert: { input: "$a", to: "int" } }, l: { $convert: { input: "$a", to: "long" } }, d: { $convert: { input: "$a", to: "double" } }, d2: { $convert: { input: "$a", to: "double" } }, m: { $convert: { input: "$a", to: "decimal" } }, s: { $convert: { input: "$a", to: "string" } }, t: { $convert: { input: "$a", to: "string" } }, dt: { $convert: { input: "$a", to: "date" } }, b: { $convert: { input: "$a", to: "bool" } }, o: { $convert: { input: "$a", to: "objectId" } } } }"#,
        ])
    }

    @Test("Fields a path can't say are read with $getField and $arrayElemAt, and named with each dot made _")
    func unusualPaths() throws {
        #expect(try SQLTest.pipeline(#"SELECT items.0.sku, "a.b", "$price" FROM t"#) == [
            #"{ $project: { _id: 0, items_0_sku: { $getField: { field: "sku", input: { $arrayElemAt: ["$items", 0] } } }, a_b: { $getField: "a.b" }, _price: { $getField: { $literal: "$price" } } } }"#,
        ])
    }

    @Test("GROUP BY one key is _id: key, brought back under the column's name; dotted columns keep their shape")
    func groupByOneKey() throws {
        #expect(try SQLTest.pipeline("SELECT address.city, COUNT(*) AS customers FROM customers GROUP BY address.city ORDER BY customers DESC") == [
            #"{ $group: { _id: "$address.city", customers: { $sum: 1 } } }"#,
            "{ $sort: { customers: -1 } }",
            #"{ $project: { _id: 0, "address.city": "$_id", customers: "$customers" } }"#,
        ])
    }

    @Test("GROUP BY several keys makes a document of them, a missing value made null so it groups with nulls: catches two groups shown as one")
    func groupByKeys() throws {
        #expect(try SQLTest.pipeline("SELECT status, channel, COUNT(*), SUM(total) AS revenue, AVG(total) FROM orders GROUP BY status, channel HAVING COUNT(*) > 5 ORDER BY revenue DESC LIMIT 3") == [
            #"{ $group: { _id: { status: { $ifNull: ["$status", null] }, channel: { $ifNull: ["$channel", null] } }, "COUNT(*)": { $sum: 1 }, revenue: { $sum: "$total" }, "AVG(total)": { $avg: "$total" } } }"#,
            #"{ $match: { "COUNT(*)": { $gt: 5 } } }"#,
            "{ $sort: { revenue: -1 } }",
            "{ $limit: 3 }",
            #"{ $project: { _id: 0, status: "$_id.status", channel: "$_id.channel", "COUNT(*)": "$COUNT(*)", revenue: "$revenue", "AVG(total)": "$AVG(total)" } }"#,
        ])
    }

    @Test("Each aggregate: COUNT(x) counts what isn't NULL, COUNT(DISTINCT x) the size of a set without NULL, MIN and MAX as MongoDB's")
    func aggregates() throws {
        #expect(try SQLTest.pipeline("SELECT k, COUNT(coupon) AS c, COUNT(DISTINCT customerId) AS buyers, MIN(total) AS lo, MAX(total) AS hi, SUM(DISTINCT n) AS sd, AVG(DISTINCT n) AS ad FROM orders GROUP BY k") == [
            #"{ $group: { _id: "$k", c: { $sum: { $cond: [{ $gt: ["$coupon", null] }, 1, 0] } }, count_distinct_customerId: { $addToSet: { $cond: [{ $gt: ["$customerId", null] }, "$customerId", "$$REMOVE"] } }, lo: { $min: "$total" }, hi: { $max: "$total" }, sum_distinct_n: { $addToSet: { $cond: [{ $gt: ["$n", null] }, "$n", "$$REMOVE"] } }, avg_distinct_n: { $addToSet: { $cond: [{ $gt: ["$n", null] }, "$n", "$$REMOVE"] } } } }"#,
            #"{ $project: { _id: 0, k: "$_id", c: "$c", buyers: { $size: "$count_distinct_customerId" }, lo: "$lo", hi: "$hi", sd: { $sum: "$sum_distinct_n" }, ad: { $avg: "$avg_distinct_n" } } }"#,
        ])
    }

    @Test("Aggregates without GROUP BY make one row even when nothing matches, through $facet: catches COUNT(*) of nothing giving no row instead of 0")
    func aggregatesWithoutGroupBy() throws {
        #expect(try SQLTest.pipeline("SELECT COUNT(*) FROM orders WHERE status = 'x'") == [
            #"{ $match: { status: "x" } }"#,
            #"{ $facet: { result: [{ $group: { _id: null, "COUNT(*)": { $sum: 1 } } }] } }"#,
            #"{ $replaceWith: { $ifNull: [{ $first: "$result" }, { "COUNT(*)": 0 }] } }"#,
            #"{ $project: { _id: 0, "COUNT(*)": "$COUNT(*)" } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT SUM(total) AS s, AVG(total) AS a, COUNT(DISTINCT c) AS d FROM orders HAVING COUNT(*) > 10") == [
            #"{ $facet: { result: [{ $group: { _id: null, s: { $sum: "$total" }, a: { $avg: "$total" }, count_distinct_c: { $addToSet: { $cond: [{ $gt: ["$c", null] }, "$c", "$$REMOVE"] } }, count: { $sum: 1 } } }] } }"#,
            #"{ $replaceWith: { $ifNull: [{ $first: "$result" }, { s: 0, a: null, count_distinct_c: [], count: 0 }] } }"#,
            "{ $match: { count: { $gt: 10 } } }",
            #"{ $project: { _id: 0, s: "$s", a: "$a", d: { $size: "$count_distinct_c" } } }"#,
        ])
    }

    @Test("Expressions over keys and aggregates are worked out after the group; HAVING may use aggregates that aren't selected")
    func expressionsAfterGrouping() throws {
        #expect(try SQLTest.pipeline("SELECT UPPER(status) AS s, SUM(total) / COUNT(*) AS average FROM orders GROUP BY status HAVING MAX(total) >= 100 AND status <> 'x'") == [
            #"{ $group: { _id: "$status", sum_total: { $sum: "$total" }, count: { $sum: 1 }, max_total: { $max: "$total" } } }"#,
            #"{ $match: { max_total: { $gte: 100 }, _id: { $nin: ["x", null] } } }"#,
            #"{ $project: { _id: 0, s: { $cond: [{ $gt: ["$_id", null] }, { $toUpper: "$_id" }, null] }, average: { $divide: ["$sum_total", "$count"] } } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT status FROM orders GROUP BY status HAVING COUNT(DISTINCT customerId) > 2") == [
            #"{ $group: { _id: "$status", count_distinct_customerId: { $addToSet: { $cond: [{ $gt: ["$customerId", null] }, "$customerId", "$$REMOVE"] } } } }"#,
            #"{ $match: { $expr: { $gt: [{ $size: "$count_distinct_customerId" }, 2] } } }"#,
            #"{ $project: { _id: 0, status: "$_id" } }"#,
        ])
    }

    @Test("GROUP BY and ORDER BY may name a column by its alias or number; HAVING and ORDER BY may use an alias in an expression")
    func aliasesAndNumbers() throws {
        #expect(try SQLTest.pipeline("SELECT status, COUNT(*) AS n FROM orders GROUP BY status HAVING n > 1 ORDER BY n * 2 DESC") == [
            #"{ $group: { _id: "$status", n: { $sum: 1 } } }"#,
            "{ $match: { n: { $gt: 1 } } }",
            #"{ $set: { _sort1: { $multiply: ["$n", 2] } } }"#,
            "{ $sort: { _sort1: -1 } }",
            #"{ $project: { _id: 0, status: "$_id", n: "$n" } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT YEAR(orderedAt) AS y, COUNT(*) AS n FROM orders GROUP BY y ORDER BY 1 DESC") == [
            #"{ $group: { _id: { $year: "$orderedAt" }, n: { $sum: 1 } } }"#,
            "{ $sort: { _id: -1 } }",
            #"{ $project: { _id: 0, y: "$_id", n: "$n" } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT status, COUNT(*) AS n FROM orders GROUP BY 1 ORDER BY n DESC, status") == [
            #"{ $group: { _id: "$status", n: { $sum: 1 } } }"#,
            "{ $sort: { n: -1, _id: 1 } }",
            #"{ $project: { _id: 0, status: "$_id", n: "$n" } }"#,
        ])
    }

    @Test("ORDER BY an aggregate or expression that isn't a field is set before $sort, under its column's name or a hidden one")
    func orderingByComputedValues() throws {
        #expect(try SQLTest.pipeline("SELECT status FROM orders GROUP BY status ORDER BY COUNT(*) DESC") == [
            #"{ $group: { _id: "$status", count: { $sum: 1 } } }"#,
            "{ $sort: { count: -1 } }",
            #"{ $project: { _id: 0, status: "$_id" } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT status, COUNT(DISTINCT customerId) AS n FROM orders GROUP BY status ORDER BY n DESC") == [
            #"{ $group: { _id: "$status", count_distinct_customerId: { $addToSet: { $cond: [{ $gt: ["$customerId", null] }, "$customerId", "$$REMOVE"] } } } }"#,
            #"{ $set: { n: { $size: "$count_distinct_customerId" } } }"#,
            "{ $sort: { n: -1 } }",
            #"{ $project: { _id: 0, status: "$_id", n: "$n" } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT name, total * 2 AS doubled FROM orders ORDER BY doubled DESC LIMIT 5") == [
            #"{ $set: { doubled: { $multiply: ["$total", 2] } } }"#,
            "{ $sort: { doubled: -1 } }",
            "{ $limit: 5 }",
            "{ $project: { _id: 0, name: 1, doubled: 1 } }",
        ])
        #expect(try SQLTest.pipeline("SELECT name FROM customers ORDER BY UPPER(name)") == [
            #"{ $set: { _sort1: { $cond: [{ $gt: ["$name", null] }, { $toUpper: "$name" }, null] } } }"#,
            "{ $sort: { _sort1: 1 } }",
            "{ $project: { _id: 0, name: 1 } }",
        ])
        #expect(try SQLTest.pipeline("SELECT * FROM orders ORDER BY total * 2 DESC LIMIT 1") == [
            #"{ $set: { _sort1: { $multiply: ["$total", 2] } } }"#,
            "{ $sort: { _sort1: -1 } }",
            "{ $limit: 1 }",
            #"{ $unset: "_sort1" }"#,
        ])
        // A column named like a field another column reads is sorted under a hidden name, so it doesn't change what's read.
        #expect(try SQLTest.pipeline("SELECT total AS amount, total * 2 AS total FROM orders ORDER BY 2") == [
            #"{ $set: { _sort1: { $multiply: ["$total", 2] } } }"#,
            "{ $sort: { _sort1: 1 } }",
            #"{ $project: { _id: 0, amount: "$total", total: { $multiply: ["$total", 2] } } }"#,
        ])
    }

    @Test("ORDER BY, OFFSET and LIMIT of plain results come before the projection, so a field needn't be selected to sort by it")
    func orderingBeforeProjection() throws {
        #expect(try SQLTest.pipeline("SELECT name AS n FROM customers ORDER BY createdAt DESC LIMIT 2 OFFSET 4") == [
            "{ $sort: { createdAt: -1 } }",
            "{ $skip: 4 }",
            "{ $limit: 2 }",
            #"{ $project: { _id: 0, n: "$name" } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT name AS n FROM customers ORDER BY n") == [
            "{ $sort: { name: 1 } }",
            #"{ $project: { _id: 0, n: "$name" } }"#,
        ])
    }

    @Test("DISTINCT is a $group on the selected values, sorted and cut there, then each back under its name")
    func distinct() throws {
        #expect(try SQLTest.pipeline("SELECT DISTINCT status FROM orders ORDER BY status") == [
            #"{ $group: { _id: "$status" } }"#,
            "{ $sort: { _id: 1 } }",
            #"{ $project: { _id: 0, status: "$_id" } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT DISTINCT address.city, UPPER(address.country) AS country FROM customers ORDER BY country DESC LIMIT 5") == [
            #"{ $group: { _id: { address_city: { $ifNull: ["$address.city", null] }, country: { $ifNull: [{ $cond: [{ $gt: ["$address.country", null] }, { $toUpper: "$address.country" }, null] }, null] } } } }"#,
            #"{ $sort: { "_id.country": -1 } }"#,
            "{ $limit: 5 }",
            #"{ $project: { _id: 0, "address.city": "$_id.address_city", country: "$_id.country" } }"#,
        ])
        #expect(try SQLTest.pipeline("SELECT DISTINCT * FROM orders") == [#"{ $group: { _id: "$$ROOT" } }"#, #"{ $replaceWith: "$_id" }"#])
        #expect(try SQLTest.pipeline("SELECT DISTINCT COUNT(*) AS n FROM orders GROUP BY status") == [
            #"{ $group: { _id: "$status", n: { $sum: 1 } } }"#,
            #"{ $project: { _id: 0, n: "$n" } }"#,
            #"{ $group: { _id: "$n" } }"#,
            #"{ $project: { _id: 0, n: "$_id" } }"#,
        ])
    }

    @Test("The translation is the same every time: catches names or stages chosen in a varying order")
    func deterministic() throws {
        let sql = "SELECT c.name, COUNT(DISTINCT o.status) AS kinds, SUM(o.total) FROM orders o JOIN customers c ON o.customerId = c._id GROUP BY c.name HAVING MAX(o.total) > 10"
        let first = try SQLQuery.translate(sql)
        for _ in 0..<20 { #expect(try SQLQuery.translate(sql) == first) }
    }

    @Test("Query Code writes a translation out as the shell statement people would type")
    func queryCode() throws {
        let translation = try SQLQuery.translate("SELECT status, COUNT(*) AS n FROM orders WHERE total > 10 GROUP BY status")
        #expect(QueryCode.generate(translation.queryCodeInput(database: "shop"), language: .shell) == """
            use shop
            db.getCollection("orders").aggregate([
              { $match: { total: { $gt: 10 } } },
              { $group: { _id: "$status", n: { $sum: 1 } } },
              { $project: { _id: 0, status: "$_id", n: "$n" } }
            ])

            """)
        let find = try SQLQuery.translate("SELECT name FROM customers WHERE vip ORDER BY name LIMIT 3")
        #expect(QueryCode.generate(find.queryCodeInput(database: "shop"), language: .shell) == """
            use shop
            db.getCollection("customers").find({ vip: true }, { _id: 0, name: 1 }).sort({ name: 1 }).limit(3)

            """)
    }
}
