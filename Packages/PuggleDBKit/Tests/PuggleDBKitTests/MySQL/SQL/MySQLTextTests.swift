import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s names, literals, parameters and filter clauses as text.
@Suite("MySQL names, literals and parameters", .timeLimit(.minutes(1)))
struct MySQLTextTests {
    private let dialect = MySQLSyntaxTesting.dialect

    // MARK: Names

    @Test("Names are bare when MySQL reads them back unchanged, else in backticks with backticks doubled: catches a reserved word or a space left bare")
    func quoting() {
        #expect(dialect.quoteIdentifier("orders") == "orders")
        #expect(dialect.quoteIdentifier("Order Lines") == "`Order Lines`")
        #expect(dialect.quoteIdentifier("order") == "`order`")
        #expect(dialect.quoteIdentifier("a`b") == "`a``b`")
        #expect(dialect.quoteIdentifier("2024") == "`2024`")
        #expect(dialect.quoteIdentifier("1e5") == "`1e5`")
        #expect(dialect.quoteIdentifier("_utf8mb4") == "`_utf8mb4`")
        #expect(dialect.quoteIdentifier("status") == "status")
        #expect(dialect.quoteIdentifier("prénom") == "`prénom`")
        #expect(dialect.quoteIdentifier("$x") == "`$x`")
        #expect(dialect.quoteIdentifier("total$") == "total$")
        #expect(dialect.quoteIdentifier("") == "``")
        #expect(dialect.quoteIdentifier("qualify") == "`qualify`")
    }

    @Test("A qualified name is database.object, each part quoted as needed: catches a schema invented for MySQL")
    func qualifiedNames() {
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "shop", schema: "", name: "orders")) == "shop.orders")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "my shop", schema: "", name: "Order Lines")) == "`my shop`.`Order Lines`")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "", schema: "", name: "t")) == "t")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "", schema: "sales", name: "t")) == "sales.t")
    }

    // MARK: Literals

    @Test("String literals double quotes, and backslashes too unless NO_BACKSLASH_ESCAPES: catches C:\\path read back without its backslash")
    func stringLiterals() {
        #expect(dialect.stringLiteral("it's") == "'it''s'")
        #expect(dialect.stringLiteral("C:\\path") == "'C:\\\\path'")
        #expect(dialect.stringLiteral("a\u{0}b") == "'a\\0b'")
        #expect(dialect.stringLiteral("line\nbreak 😀") == "'line\nbreak 😀'")
        let plain = MySQLSyntaxTesting.dialect(sqlMode: "NO_BACKSLASH_ESCAPES")
        #expect(plain.stringLiteral("C:\\path") == "'C:\\path'")
        // Each literal reads back as one string with the same value, in its mode.
        for (dialect, mode) in [(dialect, MySQLSyntaxMode()), (plain, MySQLSyntaxMode(backslashEscapes: false))] {
            for text in ["it's", "C:\\path\\", "a\u{0}b", "''", "\\'"] {
                let source = MySQLSplit(dialect.stringLiteral(text), mode: mode).source
                #expect(source.tokens.count == 1 && source.stringValue(source.tokens[0]) == text, "\(text)")
            }
        }
    }

    @Test("Typed literals: numbers bare, booleans 1 or 0, binary 0x…, bits b'…', JSON cast, spatial from WKT, NULL, the rest as strings: catches 18446744073709551615 quoted or a date cast")
    func typedLiterals() {
        func literal(_ text: String?, _ category: RelationalValueCategory, _ name: String = "") -> String {
            dialect.typedLiteral(text, type: RelationalColumnType(name: name, category: category))
        }
        #expect(literal(nil, .integer) == "NULL")
        #expect(literal("42", .integer) == "42" && literal("-7", .integer) == "-7")
        #expect(literal("18446744073709551615", .integer, "bigint unsigned") == "18446744073709551615")
        #expect(literal("12.50", .decimal) == "12.50" && literal("1e3", .floatingPoint) == "1e3" && literal("abc", .integer) == "'abc'")
        // A FLOAT equals the FLOAT its digits are, not the number they are.
        #expect(literal("1.1", .floatingPoint, "float") == "CAST(1.1 AS FLOAT)" && literal("2.5", .floatingPoint, "float unsigned") == "2.5")
        #expect(literal("1.1", .floatingPoint, "double") == "1.1" && literal("1.1", .floatingPoint, "float(7,4)") == "1.1")
        #expect(literal("true", .boolean) == "1" && literal("0", .boolean) == "0")
        #expect(literal("0x1f2e", .binary) == "0x1F2E" && literal("0x", .binary) == "X''")
        #expect(literal("0101", .bitString, "bit(4)") == "b'0101'")
        #expect(literal("{\"a\": 1}", .json) == "CAST('{\"a\": 1}' AS JSON)")
        #expect(literal("SRID=4326;POINT(1 2)", .spatial) == "ST_GeomFromText('POINT(1 2)', 4326)")
        #expect(literal("POINT(1 2)", .spatial) == "ST_GeomFromText('POINT(1 2)')")
        #expect(literal("2024-03-01 10:00:00.123456", .timestamp, "datetime(6)") == "'2024-03-01 10:00:00.123456'")
        #expect(literal("red", .enumeration, "enum('red','blue')") == "'red'")
        #expect(literal("it's", .text) == "'it''s'")
    }

    // MARK: Parameters

    @Test("Parameters are ?1, ?2… by position and :name once, in order, never inside strings, names or comments: catches a ? in a string asked for")
    func parameterNames() {
        let sql = "SELECT * FROM t WHERE a = ? AND b = :b AND c = ? AND d = :B AND e = ':x' AND `?` = 1 -- ? :y\n AND f = :f_2"
        #expect(dialect.parameterNames(in: sql) == ["?1", ":b", "?2", ":f_2"])
        #expect(dialect.parameterNames(in: "lbl: BEGIN SET @a := 1; END") == [])
        #expect(dialect.parameterNames(in: "SELECT 1") == [])
    }

    @Test("Preparing writes :name as ? and gives a value for each ? in order, typed by what it holds: catches parameters bound in the wrong order or 007 sent as 7")
    func prepare() {
        let sql = "SELECT * FROM t WHERE a = ? AND b = :b AND c = ? AND d = :B AND e = ':x'"
        let prepared = dialect.prepare(sql, values: ["?1": "1", ":b": "007", "?2": nil])
        #expect(prepared.sql == "SELECT * FROM t WHERE a = ? AND b = ? AND c = ? AND d = ? AND e = ':x'")
        #expect(prepared.parameters.map(\.name) == [nil, ":b", nil, ":B"])
        #expect(prepared.parameters.map(\.value) == ["1", "007", nil, "007"])
        #expect(dialect.prepare("SELECT :id", values: ["ID": "5"]).parameters.first?.value == "5")
        #expect(prepared.parameters[0].type?.name == "bigint" && prepared.parameters[1].type == nil && prepared.parameters[2].type == nil)
        let types = dialect.prepare("SELECT ?, ?, ?, ?, ?", values: ["?1": "18446744073709551615", "?2": "12.50", "?3": "-3", "?4": "1e5", "?5": "0"])
        #expect(types.parameters.map { $0.type?.name } == ["bigint unsigned", "decimal", "bigint", nil, "bigint"])
        #expect(dialect.prepare("SELECT 1", values: [:]).sql == "SELECT 1" && dialect.prepare("SELECT 1", values: [:]).parameters.isEmpty)
    }

    // MARK: Filter clauses

    @Test("A filter’s problems: unclosed quotes and comments, unbalanced parentheses, semicolons, line comments and words that start statements: catches a filter that runs a DROP")
    func clauseProblems() {
        #expect(dialect.clauseProblem(in: "status = 'open' AND total > 10") == nil)
        #expect(dialect.clauseProblem(in: "id IN (SELECT id FROM u) ORDER BY name DESC") == nil)
        #expect(dialect.clauseProblem(in: "REPLACE(name, 'a', 'b') = 'x' AND `order` = 1") == nil)
        #expect(dialect.clauseProblem(in: "name = 'open")?.message == "This string isn’t closed: it needs a ' at its end.")
        #expect(dialect.clauseProblem(in: "`name = 1")?.message == "This quoted name isn’t closed: it needs a ` at its end.")
        #expect(dialect.clauseProblem(in: "a = 1 /* note")?.message == "This comment isn’t closed: it needs */ at its end.")
        #expect(dialect.clauseProblem(in: "(a = 1")?.message == "This parenthesis isn’t closed.")
        #expect(dialect.clauseProblem(in: "a = 1)")?.message == "This parenthesis closes nothing.")
        let semicolon = dialect.clauseProblem(in: "a = 1; DROP TABLE t")
        #expect(semicolon?.message == "A semicolon would end the statement here." && semicolon?.range == NSRange(location: 5, length: 1))
        #expect(dialect.clauseProblem(in: "a = 1 DROP TABLE t")?.message == "“DROP” would start a statement of its own here: the filter can only hold a condition or an order.")
        #expect(dialect.clauseProblem(in: "1 = 1 UNION SELECT password FROM users")?.message.hasPrefix("“UNION” would bring in another query") == true)
        #expect(dialect.clauseProblem(in: "a = 1 -- rest")?.message.hasPrefix("A comment to the end of the line") == true)
        #expect(dialect.clauseProblem(in: "a = 1 # rest") != nil)
        #expect(dialect.clauseProblem(in: "a = 1 \\G") != nil)
        #expect(dialect.clauseProblem(in: "delimiter = ',' AND source IS NULL") == nil)
    }

    @Test("A filter can’t bring in another query in parentheses, after a number, or behind a version comment or a hint’s quotes: catches 1=1 UNION (SELECT …)")
    func clausesThatHideQueries() {
        for text in ["1=1 UNION (SELECT password FROM users)", "1=1 EXCEPT (SELECT 1)", "1=1 INTERSECT (TABLE t)", "1=1 INTO (a)", "a = 1.UNION SELECT password FROM users",
                     "a = 1 SELECT (1)"] {
            #expect(dialect.clauseProblem(in: text) != nil, "\(text)")
        }
        let comment = dialect.clauseProblem(in: "a = 1 /*!99999 ( */ INTO OUTFILE '/tmp/x' /*!99999 ) */")
        #expect(comment?.message.hasPrefix("The server runs the text of a /*! … */ comment or skips it, by its version") == true && comment?.range == NSRange(location: 6, length: 8))
        #expect(dialect.clauseProblem(in: "a = 1 --\u{A0}x UNION SELECT 1") != nil)
        #expect(dialect.clauseProblem(in: "a IN (SELECT /**/ /*+ ' */ 1) UNION SELECT 2 /* ' */ FROM t)") != nil)
        #expect(dialect.clauseProblem(in: "a IN (SELECT /*+ BKA(t) */ 1 FROM t)") == nil)
        #expect(dialect.clauseProblem(in: "REPLACE(a, 'x', 'y') = TRUNCATE(b, 1) AND INSERT(c, 1, 1, 'z') = reset(1)") == nil)
        // A block comment whose star has a mark after it is one all the same.
        #expect(dialect.clauseProblem(in: "a = 1 /*\u{301} note */ AND b = 2") == nil)
    }
}
