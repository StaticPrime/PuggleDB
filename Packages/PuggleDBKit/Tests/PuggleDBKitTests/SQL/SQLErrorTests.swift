import Foundation
import Testing
@testable import PuggleDBKit

/// What can't be read or isn't supported: each error's sentence, and the text its range marks (empty where something
/// is missing).
@Suite("SQL errors")
struct SQLErrorTests {
    struct Case: CustomTestStringConvertible, Sendable {
        var sql: String
        var message: String
        /// The text the error's range covers.
        var marked: String

        init(_ sql: String, _ message: String, marks marked: String) {
            self.sql = sql
            self.message = message
            self.marked = marked
        }

        var testDescription: String { sql }
    }

    static let statementCases: [Case] = [
        Case("", "Write a SELECT statement, like SELECT * FROM orders.", marks: ""),
        Case("  -- just a comment", "Write a SELECT statement, like SELECT * FROM orders.", marks: ""),
        Case("UPDATE orders SET status = 'x'", "UPDATE isn't supported: SQL here only reads. Edit the results in the table instead.", marks: "UPDATE"),
        Case("insert into t values (1)", "INSERT isn't supported: SQL here only reads. Edit the results in the table instead.", marks: "insert"),
        Case("DELETE FROM orders", "DELETE isn't supported: SQL here only reads. Edit the results in the table instead.", marks: "DELETE"),
        Case("WITH x AS (SELECT 1) SELECT * FROM x", "WITH isn't supported: write the query as one SELECT.", marks: "WITH"),
        Case("DROP TABLE orders", "Only SELECT statements can run here.", marks: "DROP"),
        Case("orders.find()", "Expected SELECT at the start of the statement.", marks: "orders"),
        Case("(SELECT * FROM t)", "Take away the parentheses around the statement: write SELECT … on its own.", marks: "("),
        Case("SELECT * FROM a; SELECT * FROM b", "Run one statement at a time: this text holds more than one.", marks: "SELECT"),
        Case("SELECT * FROM a UNION SELECT * FROM b", "UNION isn't supported: run each SELECT on its own.", marks: "UNION"),
        Case("SELECT * FROM a ORDER BY x WHERE y = 1", "WHERE can't come here: a statement's clauses go in the order SELECT, FROM, JOIN, WHERE, GROUP BY, HAVING, ORDER BY, LIMIT.", marks: "WHERE"),
        Case("SELECT * FROM a o x", "Expected the end of the statement, not x.", marks: "x"),
        Case("SELECT TOP 10 * FROM t", "TOP isn't supported: put LIMIT at the end of the statement, like LIMIT 10.", marks: "TOP"),
    ]

    static let selectListCases: [Case] = [
        Case("SELECT name", "Expected FROM after the select list.", marks: ""),
        Case("SELECT name orders", "Expected FROM after the select list.", marks: ""),
        Case("SELECT name, FROM t", "Expected a column or value after the comma, not FROM.", marks: "FROM"),
        Case("SELECT FROM orders", "Expected a column or value after SELECT, not FROM.", marks: "FROM"),
        Case("SELECT name 'n' FROM t", #"Write a column's name as a name, like AS total or AS "total", not as text in single quotes."#, marks: "'n'"),
        Case("SELECT name AS full FROM t", "FULL is a keyword: to use it as a name, quote it, like `full`.", marks: "full"),
        Case(#"SELECT name AS "a.b" FROM t"#, #"A column's name can't be empty, hold a dot or start with $: rename "a.b"."#, marks: #""a.b""#),
        Case("SELECT name AS FROM t", "FROM is a keyword: to use it as a name, quote it, like `FROM`.", marks: "FROM"),
        Case("SELECT name AS x, email AS x FROM t", "Two columns are named x: give one of them another name with AS.", marks: "email AS x"),
        Case("SELECT UPPER(a) AS address, address.city FROM t", "address.city is inside the column address: select only one of them.", marks: "address.city"),
    ]

    static let fromCases: [Case] = [
        Case("SELECT * FROM", "Expected a collection's name after FROM.", marks: ""),
        Case("SELECT * FROM WHERE x = 1", "Expected a collection's name after FROM, not WHERE.", marks: "WHERE"),
        Case("SELECT * FROM order", "ORDER is a keyword: to use it as a name, quote it, like `order`.", marks: "order"),
        Case("SELECT * FROM (SELECT * FROM t)", "Subqueries aren't supported: FROM takes a collection's name.", marks: "SELECT"),
        Case("SELECT * FROM a RIGHT JOIN b ON a.x = b.y", "RIGHT JOIN isn't supported: swap the collections and use LEFT JOIN.", marks: "RIGHT"),
        Case("SELECT * FROM a FULL OUTER JOIN b ON a.x = b.y", "FULL JOIN isn't supported: swap the collections and use LEFT JOIN, which keeps every row of the collection before it.", marks: "FULL"),
        Case("SELECT * FROM a NATURAL JOIN b", "NATURAL JOIN isn't supported: write JOIN … ON with the columns that match.", marks: "NATURAL"),
        Case("SELECT * FROM a JOIN b USING (x)", "USING isn't supported: write ON a.x = b.x.", marks: "USING"),
        Case("SELECT * FROM a JOIN b WHERE a.x = 1", "Expected ON after the joined collection, like JOIN customers c ON o.customerId = c._id, not WHERE.", marks: "WHERE"),
        Case("SELECT * FROM a LEFT b", "Expected JOIN after LEFT, not b.", marks: "b"),
        Case("SELECT * FROM a CROSS JOIN b ON a.x = b.y", "CROSS JOIN doesn't take ON: write JOIN … ON instead.", marks: "ON"),
        Case("SELECT * FROM a, b ON a.x = b.y", "A collection after a comma doesn't take ON: write JOIN … ON instead, or put the condition in WHERE.", marks: "ON"),
        Case("SELECT * FROM orders JOIN orders ON orders.a = orders.b", "orders appears twice: give each an alias, like orders AS a JOIN orders AS b.", marks: "orders"),
        Case("SELECT * FROM a x JOIN b x ON x.a = x.b", "x names two collections here: give each its own alias.", marks: "x"),
        Case("SELECT * FROM a JOIN fs.files ON a.f = fs.files._id", "Give fs.files an alias, like JOIN `fs.files` AS x: joined documents go in a field named after it.", marks: "fs.files"),
    ]

    static let columnCases: [Case] = [
        Case("SELECT o.total FROM orders ord JOIN customers c ON ord.customerId = c._id", "o.total: there's no collection called o in this statement.", marks: "o.total"),
        Case("SELECT name FROM orders o JOIN customers c ON o.customerId = c._id", "name: say which collection it's from, like o.name or c.name.", marks: "name"),
        Case("SELECT z.* FROM orders o JOIN customers c ON o.customerId = c._id", "z.*: there's no collection called z in this statement.", marks: "z"),
        Case("SELECT * FROM a JOIN b ON a.x = c.y JOIN c ON c.y = b.y", "c.y: c is joined after this ON, which can only use the collections before it and the one it joins.", marks: "c.y"),
        Case("SELECT * FROM t WHERE c.* = 1", "c.* can only be in the select list.", marks: "*"),
        Case("SELECT * FROM t WHERE x = *", "* stands for every column only in the select list, and in COUNT(*).", marks: "*"),
    ]

    static let conditionCases: [Case] = [
        Case("SELECT * FROM t WHERE", "Expected a column or value after WHERE.", marks: ""),
        Case("SELECT * FROM t WHERE x = NULL", "Comparing with NULL is never true: write x IS NULL.", marks: "x = NULL"),
        Case("SELECT * FROM t WHERE NULL <> x", "Comparing with NULL is never true: write x IS NOT NULL.", marks: "NULL <> x"),
        Case("SELECT * FROM t WHERE x > NULL", "Comparing with NULL is never true: use IS NULL or IS NOT NULL.", marks: "x > NULL"),
        Case("SELECT * FROM t WHERE x IN (1, NULL)", "NULL in a list never matches: use IS NULL for missing values.", marks: "NULL"),
        Case("SELECT * FROM t WHERE a < b < c", "Comparisons can't be chained: write a < b AND b < c.", marks: "<"),
        Case("SELECT * FROM t WHERE a == 1", "Use = to compare, not ==.", marks: "=="),
        Case("SELECT * FROM t WHERE a IS TRUE", "IS TRUE isn't supported: write = TRUE instead.", marks: "TRUE"),
        Case("SELECT * FROM t WHERE a IS 5", "Expected NULL or NOT NULL after IS, not 5.", marks: "5"),
        Case("SELECT * FROM t WHERE a IS DISTINCT FROM b", "IS DISTINCT FROM isn't supported: compare with = or <>, and IS NULL.", marks: "DISTINCT"),
        Case("SELECT * FROM t WHERE a NOT = 1", "Expected IN, BETWEEN or LIKE after NOT here; to negate a condition, put NOT before it.", marks: "NOT"),
        Case("SELECT * FROM t WHERE a ILIKE 'x'", "ILIKE isn't supported: use LIKE, or compare with a query document, like name = { $regex: '^pug', $options: 'i' }.", marks: "ILIKE"),
        Case("SELECT * FROM t WHERE a IN 5", "Expected ( after IN, like IN ('A', 'B'), not 5.", marks: "5"),
        Case("SELECT * FROM t WHERE a IN ()", "IN needs at least one value, like IN ('A', 'B').", marks: ")"),
        Case("SELECT * FROM t WHERE a IN (SELECT b FROM u)", "Subqueries aren't supported: IN takes a list of values, like IN ('A', 'B').", marks: "SELECT"),
        Case("SELECT * FROM t WHERE a = ANY (SELECT b FROM u)", "Subqueries aren't supported, so neither is ANY.", marks: "ANY"),
        Case("SELECT * FROM t WHERE EXISTS (SELECT b FROM u)", "Subqueries aren't supported, so neither is EXISTS.", marks: "EXISTS"),
        Case("SELECT * FROM t WHERE a = (SELECT b FROM u)", "Subqueries aren't supported.", marks: "SELECT"),
        Case("SELECT * FROM t WHERE a BETWEEN 1 OR 2", "Expected AND in BETWEEN, like BETWEEN 1 AND 10, not OR.", marks: "OR"),
        Case("SELECT * FROM t WHERE a LIKE b", "LIKE needs its pattern written as text, like name LIKE 'pug%'.", marks: "b"),
        Case("SELECT * FROM t WHERE a LIKE 'x' ESCAPE '!!'", "ESCAPE needs one character, like ESCAPE '!'.", marks: "'!!'"),
        Case("SELECT * FROM t WHERE 5", "Expected a condition, like status = 'A', not 5.", marks: "5"),
        Case("SELECT * FROM t WHERE UPPER(a) = { $regex: 'x' }", "A query document can only be compared with a column, like name = { $regex: '^pug' }.", marks: "UPPER(a) = { $regex: 'x' }"),
        Case("SELECT * FROM t WHERE a < { $regex: 'x' }", "Compare with a query document using = or <>, like name = { $regex: '^pug' }.", marks: "a < { $regex: 'x' }"),
        Case("SELECT * FROM t WHERE { a: 1 } = a", "Put the query document after the column: name = { $regex: '^pug' }.", marks: "{ a: 1 }"),
        Case("SELECT { a: 1 } AS d FROM t", "A query document can only be a condition on its own or compared with a column, in WHERE, ON or HAVING.", marks: "{ a: 1 }"),
        Case("SELECT * FROM t WHERE x = 1 AND", "Expected a column or value after AND.", marks: ""),
        Case("SELECT * FROM t WHERE (a = 1", "Expected ) to close the ( on line 1, column 23.", marks: ""),
        Case("SELECT * FROM t WHERE (a = 1 b", "Expected ) to close the ( on line 1, column 23, not b.", marks: "b"),
    ]

    static let valueCases: [Case] = [
        Case("SELECT * FROM t WHERE a = 'open", "This text is missing its closing quote.", marks: "'open"),
        Case(#"SELECT "open FROM t"#, #"This name is missing its closing "."#, marks: #""open FROM t"#),
        Case("SELECT * FROM t WHERE { a: 1", "This document is missing its closing }.", marks: "{"),
        Case("SELECT * FROM t WHERE { a: shipped }", #"String values need quotes, like "shipped"."#, marks: "s"),
        Case("SELECT * FROM t WHERE _id = ObjectId('123')", #"ObjectId needs 24 hex digits, like ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")."#, marks: "ObjectId('123')"),
        Case("SELECT * FROM t WHERE _id = ObjectId('123'", "ObjectId( is missing its closing ).", marks: "ObjectId"),
        Case("SELECT * FROM t WHERE n = 99999999999999999999", "99999999999999999999 is too large for a whole number: write NumberDecimal('99999999999999999999') for an exact value, or 99999999999999999999.0 for a Double.", marks: "99999999999999999999"),
        Case("SELECT * FROM t WHERE n = 1e999", "1e999 is too large for a number.", marks: "1e999"),
        Case("SELECT * FROM t WHERE d = date('2024-13-01')", "'2024-13-01' isn't a date: write it like '2024-03-01', '2024-03-01 14:05' or '2024-03-01T14:05:00Z'.", marks: "'2024-13-01'"),
        Case("SELECT * FROM t WHERE d = date(x)", "date(…) needs a date written as text, like date('2024-03-01') or date('2024-03-01 14:05').", marks: "date(x"),
        Case("SELECT * FROM t LIMIT 0", "LIMIT 0 would give no rows: use a number above 0.", marks: "0"),
        Case("SELECT * FROM t LIMIT -1", "Expected a whole number of rows after LIMIT, like LIMIT 10, not -.", marks: "-"),
        Case("SELECT * FROM t LIMIT 1.5", "LIMIT needs a whole number of rows, like LIMIT 10.", marks: "1.5"),
        Case("SELECT * FROM t LIMIT 1 LIMIT 2", "LIMIT appears twice.", marks: "LIMIT"),
        Case("SELECT * FROM t OFFSET 1 OFFSET 2", "OFFSET appears twice.", marks: "OFFSET"),
        Case("SELECT * FROM t LIMIT 5 FETCH FIRST 2 ROWS ONLY", "FETCH can't go with LIMIT: use one of them.", marks: "FETCH"),
        Case("SELECT * FROM t ORDER BY a NULLS FIRST", "NULLS FIRST and NULLS LAST aren't supported: MongoDB sorts missing and null values first going up, and last going down.", marks: "NULLS"),
    ]

    static let functionCases: [Case] = [
        Case("SELECT FOO(name) FROM t", "Unknown function FOO.", marks: "FOO"),
        Case("SELECT UPPER(a, b) FROM t", "Wrong number of values for UPPER: write UPPER(text).", marks: "UPPER(a, b)"),
        Case("SELECT COUNT() FROM t", "Wrong number of values for COUNT: write COUNT(*), COUNT(value) or COUNT(DISTINCT value).", marks: "COUNT()"),
        Case("SELECT ROW_NUMBER() OVER (ORDER BY a) FROM t", "Unknown function ROW_NUMBER.", marks: "ROW_NUMBER"),
        Case("SELECT SUM(a) OVER (PARTITION BY b) FROM t", "Window functions and OVER aren't supported.", marks: "OVER"),
        Case("SELECT UPPER(DISTINCT a) FROM t", "DISTINCT only goes in COUNT, SUM, AVG, MIN and MAX.", marks: "DISTINCT"),
        Case("SELECT COUNT(DISTINCT *) FROM t", "COUNT(DISTINCT *) isn't supported: count the distinct values of a column.", marks: "DISTINCT"),
        Case("SELECT CAST(a AS BLOB) FROM t", "CAST can't convert to BLOB: use INT, BIGINT, DOUBLE, DECIMAL, VARCHAR, TEXT, DATE, TIMESTAMP, BOOLEAN or OBJECTID.", marks: "BLOB"),
        Case("SELECT CAST(a AS VARCHAR(10)) FROM t", "VARCHAR(…) isn't supported: CAST(value AS VARCHAR) converts without a length or precision.", marks: "("),
        Case("SELECT CAST(a AS DECIMAL(10, 2)) FROM t", "DECIMAL(…) isn't supported: CAST(value AS DECIMAL) converts without a length or precision; ROUND(value, places) rounds.", marks: "("),
        Case("SELECT CAST(a) FROM t", "Expected AS and a type in CAST, like CAST(price AS INT), not ).", marks: ")"),
        Case("SELECT EXTRACT(WEEK FROM d) FROM t", "Expected YEAR, MONTH, DAY, HOUR, MINUTE or SECOND in EXTRACT, like EXTRACT(YEAR FROM orderedAt), not WEEK.", marks: "WEEK"),
        Case("SELECT CASE END FROM t", "Expected WHEN after CASE, like CASE WHEN total > 100 THEN 'big' END, not END.", marks: "END"),
        Case("SELECT CASE WHEN a THEN 1 FROM t", "Expected END to close CASE, not FROM.", marks: "FROM"),
        Case("SELECT CASE WHEN a 1 END FROM t", "Expected THEN after the WHEN condition, not 1.", marks: "1"),
        Case("SELECT SUBSTRING(a, 0, 2) FROM t", "SUBSTRING counts from 1: the first character is at 1.", marks: "0"),
        Case("SELECT SUBSTRING(a, 1, -2) FROM t", "SUBSTRING's length can't be negative.", marks: "-2"),
        Case("SELECT ROUND(a, 1.5) FROM t", "ROUND's places must be a whole number, like ROUND(price, 2).", marks: "1.5"),
    ]

    static let groupingCases: [Case] = [
        Case("SELECT * FROM t WHERE COUNT(*) > 1", "COUNT can't be in WHERE: conditions on aggregates go in HAVING.", marks: "COUNT(*)"),
        Case("SELECT a FROM t GROUP BY COUNT(*)", "COUNT can't be in GROUP BY.", marks: "COUNT(*)"),
        Case("SELECT a, COUNT(*) FROM t GROUP BY 2", "COUNT can't be in GROUP BY.", marks: "COUNT(*)"),
        Case("SELECT * FROM a JOIN b ON MAX(a.x) = b.y", "MAX can't be in ON.", marks: "MAX(a.x)"),
        Case("SELECT SUM(COUNT(*)) FROM t", "SUM can't hold another aggregate.", marks: "COUNT(*)"),
        Case("SELECT name, COUNT(*) FROM customers", "GROUP BY needs every selected column to be grouped or aggregated: name isn't.", marks: "name"),
        Case("SELECT status, total FROM orders GROUP BY status", "GROUP BY needs every selected column to be grouped or aggregated: total isn't.", marks: "total"),
        Case("SELECT status FROM orders GROUP BY status HAVING total > 1", "HAVING can only use grouped columns and aggregates: total isn't grouped.", marks: "total"),
        Case("SELECT status FROM orders GROUP BY status ORDER BY total", "ORDER BY can only use grouped columns and aggregates here: total isn't grouped.", marks: "total"),
        Case("SELECT * FROM orders GROUP BY status", "* can't go with GROUP BY or aggregates: list the grouped columns and aggregates instead.", marks: "*"),
        Case("SELECT DISTINCT status FROM orders ORDER BY total", "With DISTINCT, ORDER BY can only use selected columns: total isn't selected.", marks: "total"),
        Case("SELECT a, b FROM t ORDER BY 3", "ORDER BY 3 is past the select list's 2 columns.", marks: "3"),
        Case("SELECT a FROM t ORDER BY 1.5", "ORDER BY 1.5 doesn't name a column: use a column, or its number in the select list like ORDER BY 1.", marks: "1.5"),
        Case("SELECT *, a FROM t ORDER BY 1", "ORDER BY 1 names a *: name a column instead.", marks: "1"),
    ]

    @Test("Statements that aren't one SELECT", arguments: statementCases)
    func statements(_ testCase: Case) { check(testCase) }

    @Test("The select list", arguments: selectListCases)
    func selectList(_ testCase: Case) { check(testCase) }

    @Test("FROM and JOIN", arguments: fromCases)
    func from(_ testCase: Case) { check(testCase) }

    @Test("Columns and collections", arguments: columnCases)
    func columns(_ testCase: Case) { check(testCase) }

    @Test("Conditions", arguments: conditionCases)
    func conditions(_ testCase: Case) { check(testCase) }

    @Test("Values, LIMIT and OFFSET", arguments: valueCases)
    func values(_ testCase: Case) { check(testCase) }

    @Test("Functions", arguments: functionCases)
    func functions(_ testCase: Case) { check(testCase) }

    @Test("Grouping, DISTINCT and ORDER BY", arguments: groupingCases)
    func grouping(_ testCase: Case) { check(testCase) }

    private func check(_ testCase: Case, sourceLocation: SourceLocation = #_sourceLocation) {
        let error = SQLTest.error(testCase.sql)
        #expect(error?.message == testCase.message, sourceLocation: sourceLocation)
        #expect(SQLTest.marked(error, in: testCase.sql) == testCase.marked, sourceLocation: sourceLocation)
    }

    @Test("An error says its line and column, counted in characters, and its description says them too: catches a column counted in UTF-16 after an emoji")
    func lineAndColumn() {
        let sql = "SELECT '🐶', name\nFROM customers\nWHERE  x = NULL"
        let error = SQLTest.error(sql)
        #expect(error?.line == 3)
        #expect(error?.column == 8)
        #expect(error?.errorDescription == "Line 3, column 8: Comparing with NULL is never true: write x IS NULL.")
        let onFirstLine = SQLTest.error("SELECT '🐶🐾' AS p, FOO(x) FROM t")
        #expect(onFirstLine?.column == 19)
        #expect(SQLTest.marked(onFirstLine, in: "SELECT '🐶🐾' AS p, FOO(x) FROM t") == "FOO")
        // Something missing at the end is an empty range there.
        let missing = SQLTest.error("SELECT name\r\n")
        #expect(missing?.range == NSRange(location: 11, length: 0))
        #expect(missing?.line == 1)
        #expect(missing?.column == 12)
    }
}
