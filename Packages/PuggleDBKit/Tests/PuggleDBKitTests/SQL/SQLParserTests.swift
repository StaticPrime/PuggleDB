import Foundation
import Testing
@testable import PuggleDBKit

/// Reading statements into their parts: precedence, each clause, and values as written.
@Suite("SQL parser")
struct SQLParserTests {
    private static func parse(_ sql: String) throws -> SQLSelect {
        try SQLParser.parse(SQLSource(sql))
    }

    /// The WHERE condition written as nested lists, to show how it grouped.
    private static func condition(_ sql: String) throws -> String {
        guard let filter = try parse("SELECT * FROM t WHERE " + sql).filter else { return "" }
        return shape(filter)
    }

    private static func shape(_ expression: SQLExpression) -> String {
        switch expression.kind {
        case .column(let parts): return parts.map { $0.isIndex ? "[\($0.text)]" : $0.text }.joined(separator: ".")
        case .field(let field): return field.dotted
        case .literal(let value): return ShellSyntax.format(value)
        case .document(let document): return ShellSyntax.format(.document(document))
        case .negative(let inner): return "(- \(shape(inner)))"
        case .arithmetic(let operation, let lhs, let rhs): return "(\(operation.rawValue) \(shape(lhs)) \(shape(rhs)))"
        case .concatenation(let lhs, let rhs): return "(|| \(shape(lhs)) \(shape(rhs)))"
        case .comparison(let comparison, let lhs, let rhs): return "(\(comparison.rawValue) \(shape(lhs)) \(shape(rhs)))"
        case .and(let lhs, let rhs): return "(and \(shape(lhs)) \(shape(rhs)))"
        case .or(let lhs, let rhs): return "(or \(shape(lhs)) \(shape(rhs)))"
        case .not(let inner): return "(not \(shape(inner)))"
        case .isNull(let inner, let negated): return "(\(negated ? "is-not-null" : "is-null") \(shape(inner)))"
        case .inList(let value, let list, let negated):
            return "(\(negated ? "not-in" : "in") \(shape(value)) \(list.map(shape).joined(separator: " ")))"
        case .between(let value, let low, let high, let negated):
            return "(\(negated ? "not-between" : "between") \(shape(value)) \(shape(low)) \(shape(high)))"
        case .like(let value, let pattern, let escape, let negated):
            return "(\(negated ? "not-like" : "like") \(shape(value)) \(shape(pattern))\(escape.map { " escape " + shape($0) } ?? ""))"
        case .function(let call):
            let arguments = call.isStar ? "*" : (call.isDistinct ? "distinct " : "") + call.arguments.map(shape).joined(separator: " ")
            return "(\(call.name) \(arguments))"
        case .caseWhen(let caseWhen):
            let branches = caseWhen.branches.map { "(when \(shape($0.condition)) \(shape($0.result)))" }.joined(separator: " ")
            return "(case \(branches)\(caseWhen.otherwise.map { " (else \(shape($0)))" } ?? ""))"
        case .cast(let inner, let type): return "(cast \(shape(inner)) \(type))"
        }
    }

    @Test("AND binds tighter than OR, NOT tighter than AND, comparisons tighter than NOT; parentheses group")
    func logicalPrecedence() throws {
        #expect(try Self.condition("a = 1 OR b = 2 AND NOT c = 3") == "(or (= a 1) (and (= b 2) (not (= c 3))))")
        #expect(try Self.condition("(a = 1 OR b = 2) AND c = 3") == "(and (or (= a 1) (= b 2)) (= c 3))")
        #expect(try Self.condition("NOT NOT a") == "(not (not a))")
        #expect(try Self.condition("a <> 1 AND b != 2") == "(and (<> a 1) (<> b 2))")
    }

    @Test("* / % bind tighter than + - ||, all left to right; unary minus binds tightest and folds into a number")
    func arithmeticPrecedence() throws {
        #expect(try Self.condition("a + b * c - d / e % f > 0") == "(> (- (+ a (* b c)) (% (/ d e) f)) 0)")
        #expect(try Self.condition("a - b - c = 0") == "(= (- (- a b) c) 0)")
        #expect(try Self.condition("a || 'x' || b = c") == #"(= (|| (|| a "x") b) c)"#)
        #expect(try Self.condition("-a * 2 = -3") == "(= (* (- a) 2) -3)")
        #expect(try Self.condition("x = - 2147483648 AND y = +5") == "(and (= x -2147483648) (= y 5))")
    }

    @Test("BETWEEN's AND belongs to it; IN takes a list; LIKE takes ESCAPE; IS [NOT] NULL; NOT before IN, BETWEEN and LIKE")
    func predicates() throws {
        #expect(try Self.condition("a BETWEEN 1 AND 2 AND b = 3") == "(and (between a 1 2) (= b 3))")
        #expect(try Self.condition("a NOT BETWEEN x + 1 AND y") == "(not-between a (+ x 1) y)")
        #expect(try Self.condition("a IN (1, 'b', c) OR a NOT IN (2)") == #"(or (in a 1 "b" c) (not-in a 2))"#)
        #expect(try Self.condition("a LIKE 'x%' ESCAPE '!' AND b NOT LIKE '_'") == #"(and (like a "x%" escape "!") (not-like b "_"))"#)
        #expect(try Self.condition("a IS NULL OR b IS NOT NULL") == "(or (is-null a) (is-not-null b))")
    }

    @Test("Columns: dotted paths, quoted parts, array positions after a dot, and keywords as names after a dot")
    func columns() throws {
        #expect(try Self.condition(#"address.city = 1 AND "a.b" = 2 AND `x`.y = 3 AND items.0.sku = 4 AND name.first = 5 AND t.order = 6"#)
            == "(and (and (and (and (and (= address.city 1) (= a.b 2)) (= x.y 3)) (= items.[0].sku 4)) (= name.first 5)) (= t.order 6))")
    }

    @Test("Function calls in any case, COUNT(*) and DISTINCT, and the special forms CAST, EXTRACT, SUBSTRING … FROM … FOR, CASE")
    func functions() throws {
        #expect(try Self.condition("upper(name) = Lower(x) AND count(*) > count(DISTINCT y)") ==
            "(and (= (UPPER name) (LOWER x)) (> (COUNT *) (COUNT distinct y)))")
        #expect(try Self.condition("CAST(a AS INTEGER) = CAST(b AS character varying)") == "(= (cast a int) (cast b string))")
        #expect(try Self.condition("EXTRACT(month FROM d) = 3 AND SUBSTRING(n FROM 2 FOR 3) = 'x'") == #"(and (= (MONTH d) 3) (= (SUBSTRING n 2 3) "x"))"#)
        #expect(try Self.condition("CASE WHEN a > 1 THEN 'x' ELSE 'y' END = 'x'") == #"(= (case (when (> a 1) "x") (else "y")) "x")"#)
        #expect(try Self.condition("CASE a WHEN 1 THEN 'x' WHEN 2 THEN 'y' END = 'x'") == #"(= (case (when (= a 1) "x") (when (= a 2) "y")) "x")"#)
        #expect(try Self.condition("CURRENT_TIMESTAMP > d") == "(> (NOW ) d)")
    }

    @Test("Values: numbers by size, text with its escapes, booleans and NULL, dates, constructors and documents")
    func values() throws {
        #expect(try Self.condition("a = 1 AND b = 3000000000 AND c = 1.0 AND d = 2e-3") == "(and (and (and (= a 1) (= b NumberLong(3000000000))) (= c 1.0)) (= d 0.002))")
        #expect(try Self.condition(#"a = 'it''s' AND b = 'tab\tquote\'' AND c = 'keep\%\_\x'"#) == #"(and (and (= a "it's") (= b "tab\tquote'")) (= c "keep\\%\\_\\x"))"#)
        #expect(try Self.condition("a = TRUE AND b = false AND c IS NULL") == "(and (and (= a true) (= b false)) (is-null c))")
        #expect(try Self.condition("d = DATE '2024-03-01' AND e = TIMESTAMP '2024-03-01 14:05:30'") ==
            #"(and (= d ISODate("2024-03-01T00:00:00.000Z")) (= e ISODate("2024-03-01T14:05:30.000Z")))"#)
        #expect(try Self.condition(#"t = Timestamp({ t: 1, i: 2 }) AND h = HexData(0, "0102")"#) == #"(and (= t Timestamp({ t: 1, i: 2 })) (= h BinData(0, "AQI=")))"#)
        #expect(try Self.condition("{ a: { $in: [1, 2] } } AND b = { $exists: true }") == "(and { a: { $in: [1, 2] } } (= b { $exists: true }))")
    }

    @Test("The select list: *, c.*, columns with and without AS, quoted aliases")
    func selectList() throws {
        let select = try Self.parse(#"SELECT DISTINCT *, c.*, "fs.files".*, a, b AS x, c y, d AS "Long Name", e `z` FROM t"#)
        #expect(select.isDistinct)
        let items = select.items.map { item -> String in
            switch item.kind {
            case .all: "*"
            case .allOf(let qualifier): qualifier.text + ".*"
            case .expression(let expression, let alias): Self.shape(expression) + (alias.map { " as " + $0.text } ?? "")
            }
        }
        #expect(items == ["*", "c.*", "fs.files.*", "a", "b as x", "c as y", "d as Long Name", "e as z"])
    }

    @Test("FROM with dotted and quoted names and aliases, each kind of join, and the clauses in order")
    func clauses() throws {
        let select = try Self.parse("""
            SELECT a FROM fs.files AS f JOIN b ON f.x = b.x LEFT OUTER JOIN `my-c` c ON c.y = b.y CROSS JOIN d, e AS g
            WHERE a > 1 GROUP BY a, b HAVING COUNT(*) > 1 ORDER BY a DESC, b ASC, c LIMIT 10 OFFSET 5;
            """)
        #expect(select.from.name.text == "fs.files")
        #expect(select.from.alias?.text == "f")
        #expect(select.joins.map(\.kind) == [.inner, .left, .cross, .comma])
        #expect(select.joins.map(\.table.name.text) == ["b", "my-c", "d", "e"])
        #expect(select.joins.map { $0.table.alias?.text } == [nil, "c", nil, "g"])
        #expect(select.joins.map { $0.condition != nil } == [true, true, false, false])
        #expect(select.groupBy.count == 2)
        #expect(select.having != nil)
        #expect(select.orderBy.map(\.isDescending) == [true, false, false])
        #expect(select.limit?.value == 10)
        #expect(select.offset?.value == 5)
    }

    @Test("LIMIT and OFFSET in either order, LIMIT m, n, and OFFSET … FETCH FIRST")
    func limits() throws {
        let forms: [(String, Int?, Int?)] = [
            ("LIMIT 10", 10, nil), ("LIMIT 10 OFFSET 5", 10, 5), ("OFFSET 5 LIMIT 10", 10, 5), ("LIMIT 5, 10", 10, 5),
            ("OFFSET 5 ROWS", nil, 5), ("OFFSET 5 ROWS FETCH NEXT 3 ROWS ONLY", 3, 5), ("FETCH FIRST ROW ONLY", 1, nil),
        ]
        for (clause, limit, offset) in forms {
            let select = try Self.parse("SELECT * FROM t " + clause)
            #expect(select.limit?.value == limit, "\(clause)")
            #expect(select.offset?.value == offset, "\(clause)")
        }
    }

    @Test("Each expression keeps its range in the statement, for errors and for naming a column by its SQL")
    func ranges() throws {
        let sql = "SELECT  UPPER( name )  AS u FROM t"
        let select = try Self.parse(sql)
        guard case .expression(let expression, _) = select.items[0].kind else {
            Issue.record("Expected an expression")
            return
        }
        #expect((sql as NSString).substring(with: expression.range) == "UPPER( name )")
        #expect((sql as NSString).substring(with: select.items[0].range) == "UPPER( name )  AS u")
        #expect(SQLSource(sql).normalizedText(of: expression.range) == "UPPER( name )")
        #expect(SQLSource("SELECT a +\n  /* note */ b FROM t").normalizedText(of: NSRange(location: 7, length: 18)) == "a + b")
    }

    @Test("Any text translates or fails with an SQLError, never crashing, and gives tokens, statements and completions: catches a parser that indexes past its tokens")
    func robustness() {
        let fragments = ["SELECT", "*", "FROM", "t", "o", "WHERE", "a", "=", "<>", "(", ")", ",", ".", ";", "'x", "'y'", "\"q", "`b`", "[c",
                         "{", "}", "{ a: 1 }", "1", "-", "2.5", "e5", "AND", "OR", "NOT", "IN", "BETWEEN", "LIKE", "IS", "NULL", "CASE", "WHEN",
                         "THEN", "END", "CAST", "AS", "INT", "JOIN", "LEFT", "ON", "GROUP", "BY", "HAVING", "ORDER", "LIMIT", "OFFSET",
                         "COUNT", "DISTINCT", "SUM", "UPPER", "ObjectId", "('", "date", "--", "/*", "*/", "🐶", "é", "\n", "||", "%", "items.0"]
        var random = SampleRandom(seed: 0x5051_4C21)
        for _ in 0..<3_000 {
            let count = random.integer(in: 1...14)
            let text = (0..<count).map { _ in random.pick(fragments) }.joined(separator: random.chance(0.8) ? " " : "")
            do {
                _ = try SQLQuery.translate(text)
            } catch {
                #expect(!error.message.isEmpty)
                #expect(error.range.location >= 0 && NSMaxRange(error.range) <= text.utf16.count, "\(text)")
            }
            let length = text.utf16.count
            #expect(SQLTokenizer.tokens(in: text).allSatisfy { NSMaxRange($0.range) <= length })
            #expect(SQLQuery.statements(in: text).allSatisfy { NSMaxRange($0.range) <= length })
            let completions = SQLQuery.completions(in: text, cursor: random.integer(in: 0...length), collections: ["t"]) { _ in ["a", "b.c"] }
            #expect(NSMaxRange(completions.range) <= length)
        }
    }
}
