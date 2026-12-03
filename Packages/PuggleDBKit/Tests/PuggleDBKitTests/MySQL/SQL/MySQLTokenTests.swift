import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s lexer and coloring: every kind of token MySQL has, what `sql_mode` changes, and keywords, names, functions,
/// types, variables and parameters told apart by where they’re written.
@Suite("MySQL tokens and coloring", .timeLimit(.minutes(1)))
struct MySQLTokenTests {
    // MARK: Lexing

    @Test("Names, strings, literals, numbers and variables lex as MySQL writes them: catches `a``b` or 'it\\'s' split in pieces")
    func lexing() {
        let text = "SELECT `a``b`, 'it''s', 'x\\'y', \"dq\", N'n', X'1F', b'101', 0x1F, 0b101, 12.5e-3, .5, 5., 2024_sales, @total, @'my var', "
            + "@@global.max_connections, @@sql_mode, ?, :id, _utf8mb4'abc', $price"
        let tokens = MySQLSyntaxTesting.tokens(text).filter { $0.0 != .punctuation }
        #expect(tokens.map(\.1) == ["SELECT", "`a``b`", "'it''s'", "'x\\'y'", "\"dq\"", "N'n'", "X'1F'", "b'101'", "0x1F", "0b101", "12.5e-3", ".5", "5.",
                                    "2024_sales", "@total", "@'my var'", "@@global.max_connections", "@@sql_mode", "?", ":id", "_utf8mb4", "'abc'", "$price"])
        #expect(tokens.map(\.0) == [.word, .quotedName, .string, .string, .string, .nationalString, .hexLiteral, .bitLiteral, .hexLiteral, .bitLiteral,
                                    .number, .number, .number, .word, .userVariable, .userVariable, .systemVariable, .systemVariable, .placeholder,
                                    .namedParameter, .introducer, .string, .word])
    }

    @Test("Hex and bit literals take a lower-case 0x or 0b only, and digits that run into letters make a name: catches 0X1F read as a number")
    func numbersAndNames() {
        #expect(MySQLSyntaxTesting.tokens("0X1F 0xZZ 1e10 1e 3t").map(\.0) == [.word, .word, .number, .word, .word])
        #expect(MySQLSyntaxTesting.tokens("t.5col").map(\.1) == ["t", ".", "5col"])
        #expect(MySQLSyntaxTesting.tokens("1.e5 -2").map(\.1) == ["1.e5", "-", "2"])
    }

    @Test("Comments: # and -- with a space run to the line’s end, --x is two minuses, /* */ doesn’t nest: catches 5--3 read as a comment")
    func comments() {
        let tokens = MySQLSyntaxTesting.tokens("SELECT 5--3 # hash\n-- dash\n/* a /* b */ 1 */ --")
        #expect(tokens.map(\.1) == ["SELECT", "5", "-", "-", "3", "# hash", "-- dash", "/* a /* b */", "1", "*", "/", "--"])
        #expect(tokens.map(\.0) == [.word, .number, .operator, .operator, .number, .comment, .comment, .comment, .number, .operator, .operator, .comment])
        let open = MySQLSplit("SELECT 'abc").source.tokens.last
        #expect(open?.kind == .string && open?.isUnterminated == true)
        #expect(MySQLSplit("/* open").source.tokens.first?.isUnterminated == true)
        #expect(MySQLSplit("`open").source.tokens.first?.isUnterminated == true)
    }

    @Test("A /*! comment’s text is code between its markers, with its version, and a hint follows only SELECT, INSERT, REPLACE, UPDATE or DELETE: catches a dump’s SET colored as a comment")
    func conditionalCommentsAndHints() {
        let tokens = MySQLSyntaxTesting.tokens("/*!40101 SET NAMES utf8mb4 */; /*!*/ SELECT /*+ BKA(t1) */ a FROM t /*+ not a hint */")
        #expect(tokens.map(\.1) == ["/*!40101", "SET", "NAMES", "utf8mb4", "*/", ";", "/*!", "*/", "SELECT", "/*+", "BKA", "(", "t1", ")", "*/", "a", "FROM", "t",
                                    "/*+ not a hint */"])
        #expect(tokens.map(\.0) == [.conditionalStart, .word, .word, .word, .commentEnd, .punctuation, .conditionalStart, .commentEnd, .word, .hintStart, .word,
                                    .punctuation, .word, .punctuation, .commentEnd, .word, .word, .word, .comment])
        let split = MySQLSplit("SELECT /*+ BKA(t1) */ a")
        #expect(split.source.tokens.filter(\.isInHint).map { split.source.text(of: $0) } == ["BKA", "(", "t1", ")", "*/"])
        #expect(MySQLSyntaxTesting.tokens("/*!100100 SELECT 1 */").first?.1 == "/*!100100")
    }

    @Test("A line comment runs to the line feed, not to a carriage return alone, and -- needs ASCII white space or a control character after it: catches text the server runs, or skips, read the other way")
    func lineCommentsAsTheServerReadsThem() {
        let tokens = MySQLSyntaxTesting.tokens("SELECT 1 -- a\r, 2\n, 3 # b\r\n, 4")
        #expect(tokens.filter { $0.0 == .comment }.map(\.1) == ["-- a\r, 2", "# b"])
        #expect(tokens.filter { $0.0 == .number }.map(\.1) == ["1", "3", "4"])
        #expect(MySQLSyntaxTesting.tokens("5 --\u{A0}x").map(\.0) == [.number, .operator, .operator, .word])
        #expect(MySQLSyntaxTesting.tokens("5 --\u{1}x").map(\.0) == [.number, .comment] && MySQLSyntaxTesting.tokens("5 --").map(\.0) == [.number, .comment])
    }

    @Test("Version comments take five or six digits, start inside another and end both, and a hint directly follows its keyword, without comments inside: catches tokens the server doesn’t have")
    func nestedConditionalCommentsAndHints() {
        #expect(MySQLSyntaxTesting.tokens("/*!100000 x */").map(\.1) == ["/*!100000", "x", "*/"])
        #expect(MySQLSyntaxTesting.tokens("/*!1000001 x */").map(\.1) == ["/*!10000", "01", "x", "*/"])
        #expect(MySQLSyntaxTesting.tokens("/*!500001, x */").map(\.1) == ["/*!50000", "1", ",", "x", "*/"])
        #expect(MySQLSyntaxTesting.tokens("/*!50001 a /*!50002 b */ c").map(\.0) == [.conditionalStart, .word, .conditionalStart, .word, .commentEnd, .word])
        #expect(MySQLSyntaxTesting.tokens("/*!50001 SELECT /*+ BKA(t) */ 1 */ 2").map(\.1) == ["/*!50001", "SELECT", "/*+", "BKA", "(", "t", ")", "*/", "1", "*/", "2"])
        #expect(MySQLSyntaxTesting.tokens("SELECT /* c */ /*+ BKA(t) */ 1").map(\.0) == [.word, .comment, .comment, .number])
        let hint = MySQLSyntaxTesting.tokens("SELECT /*+ # -- /* */ 1")
        #expect(hint.last?.1 == "1" && !hint.contains { $0.0 == .comment })
        #expect(MySQLSyntaxTesting.tokens("SELECT /*+ ' \" `*/ 1").last?.1 == "1")
    }

    @Test("What follows a dot is a name, digits with a dot are a number, and a user variable’s double quotes follow ANSI_QUOTES: catches t.x'1' read as a hex literal")
    func namesAfterDots() {
        #expect(MySQLSyntaxTesting.tokens("t.x'a\\'b' t.5col t.b'1'").map(\.1) == ["t", ".", "x", "'a\\'b'", "t", ".", "5col", "t", ".", "b", "'1'"])
        #expect(MySQLSyntaxTesting.tokens("1.UNION 2.5.x 3.").map(\.1) == ["1.", "UNION", "2.5", ".", "x", "3."])
        let ansi = MySQLSyntaxMode(ansiQuotes: true)
        #expect(MySQLSyntaxTesting.tokens("@\"a\\\" + 1", mode: ansi).map(\.0) == [.userVariable, .operator, .number])
        #expect(MySQLSyntaxTesting.tokens("@\"a\\\" + 1\"").map(\.0) == [.userVariable])
    }

    @Test("NO_BACKSLASH_ESCAPES makes a backslash plain, and ANSI_QUOTES makes double quotes a name: catches a string ended early or a name read as text")
    func sqlModes() {
        #expect(MySQLSyntaxTesting.tokens("'a\\'b'").map(\.0) == [.string])
        let plain = MySQLSyntaxTesting.tokens("'a\\'c'", mode: MySQLSyntaxMode(sqlMode: "STRICT_TRANS_TABLES,NO_BACKSLASH_ESCAPES"))
        #expect(plain.map(\.1) == ["'a\\'", "c", "'"])
        #expect(MySQLSyntaxTesting.tokens("\"Order Lines\"", mode: MySQLSyntaxMode(sqlMode: "ansi_quotes")).first?.0 == .quotedName)
        #expect(MySQLSyntaxTesting.tokens("\"Order Lines\"", mode: MySQLSyntaxMode(sqlMode: "ANSI")).first?.0 == .quotedName)
        #expect(MySQLSyntaxTesting.tokens("\"text\"").first?.0 == .string)
        let source = MySQLSplit("'it''s \\n'").source
        #expect(source.stringValue(source.tokens[0]) == "it's \n")
    }

    @Test("An account’s @ sits between its user and host, while @ after a space starts a variable: catches 'jane'@'%' read as a string and a variable")
    func accounts() {
        #expect(MySQLSyntaxTesting.tokens("'jane'@'%'").map(\.0) == [.string, .punctuation, .string])
        #expect(MySQLSyntaxTesting.tokens("`jane`@`localhost`").map(\.0) == [.quotedName, .punctuation, .quotedName])
        #expect(MySQLSyntaxTesting.tokens("jane@localhost").map(\.0) == [.word, .punctuation, .word])
        #expect(MySQLSyntaxTesting.tokens("SELECT @a, (@b)").map(\.0).filter { $0 == .userVariable }.count == 2)
    }

    @Test("Operators lex whole, longest first, and a colon is a label’s, :=, or a parameter: catches <=> read as <= and >")
    func operators() {
        let tokens = MySQLSyntaxTesting.tokens("a<=>b->>'$.x'->'$.y'<>c!=d<<e>>f&&g||h:=i")
        #expect(tokens.filter { $0.0 == .operator }.map(\.1) == ["<=>", "->>", "->", "<>", "!=", "<<", ">>", "&&", "||", ":="])
        #expect(MySQLSyntaxTesting.tokens("lbl: BEGIN").map(\.0) == [.word, .punctuation, .word])
        #expect(MySQLSyntaxTesting.tokens("lbl:BEGIN").map(\.0) == [.word, .punctuation, .word])
        #expect(MySQLSyntaxTesting.tokens("a = :b").last?.0 == .namedParameter)
    }

    @Test("A custom delimiter is found where it starts, even ending a word, but a word delimiter only between words: catches END$$ read as one name")
    func delimiters() {
        let tokens = MySQLSyntaxTesting.tokens("DELIMITER $$\nSELECT 1$$\nEND$$")
        #expect(tokens.map(\.1) == ["DELIMITER $$", "SELECT", "1", "$$", "END", "$$"])
        #expect(tokens.map(\.0) == [.directive, .word, .number, .delimiter, .word, .delimiter])
        let words = MySQLSyntaxTesting.tokens("DELIMITER GO\nSELECT good FROM t GO")
        #expect(words.filter { $0.0 == .delimiter }.map(\.1) == ["GO"] && words.contains { $0.1 == "good" })
        #expect(MySQLSyntaxTesting.tokens("SELECT 1\\G").map(\.0) == [.word, .number, .directive])
    }

    // MARK: Coloring

    @Test("Keywords that aren’t reserved are names where they’re used as names: catches a column called status colored as a keyword")
    func namesAndKeywords() {
        let sql = "SELECT status, name FROM data WHERE value = 1 ORDER BY date DESC"
        #expect(MySQLSyntaxTesting.color(of: "status", in: sql) == .identifier)
        #expect(MySQLSyntaxTesting.color(of: "name", in: sql) == .identifier)
        #expect(MySQLSyntaxTesting.color(of: "data", in: sql) == .identifier)
        #expect(MySQLSyntaxTesting.color(of: "value", in: sql) == .identifier)
        #expect(MySQLSyntaxTesting.color(of: "date", in: sql) == .identifier)
        #expect(MySQLSyntaxTesting.color(of: "SELECT", in: sql) == .keyword && MySQLSyntaxTesting.color(of: "DESC", in: sql) == .keyword)
        #expect(MySQLSyntaxTesting.color(of: "STATUS", in: "SHOW STATUS") == .keyword)
        #expect(MySQLSyntaxTesting.color(of: "NAMES", in: "SET NAMES utf8mb4") == .keyword)
        #expect(MySQLSyntaxTesting.color(of: "date", in: "SELECT t.date FROM t") == .identifier)
        #expect(MySQLSyntaxTesting.color(of: "order", in: "SELECT `order` FROM t") == nil)
    }

    @Test("Functions before (, types where types go, variables and parameters: catches REPLACE INTO colored as a function or CAST’s type as a name")
    func functionsTypesAndVariables() {
        let sql = "SELECT COUNT(*), IF(a, 1, 2), REPLACE(x, 'a', 'b'), CAST(y AS UNSIGNED), CONVERT(z, CHAR), shop.total(1), @v, @@sql_mode, ?, :id FROM t"
        #expect(MySQLSyntaxTesting.color(of: "COUNT", in: sql) == .function)
        #expect(MySQLSyntaxTesting.color(of: "IF", in: sql) == .function)
        #expect(MySQLSyntaxTesting.color(of: "REPLACE", in: sql) == .function)
        #expect(MySQLSyntaxTesting.color(of: "UNSIGNED", in: sql) == .type)
        #expect(MySQLSyntaxTesting.color(of: "CHAR", in: sql) == .type)
        #expect(MySQLSyntaxTesting.color(of: "total", in: sql) == .function)
        #expect(MySQLSyntaxTesting.color(of: "@v", in: sql) == .variable && MySQLSyntaxTesting.color(of: "@@sql_mode", in: sql) == .variable)
        #expect(MySQLSyntaxTesting.color(of: "?", in: sql) == .parameter && MySQLSyntaxTesting.color(of: ":id", in: sql) == .parameter)
        #expect(MySQLSyntaxTesting.color(of: "REPLACE", in: "REPLACE INTO t VALUES (1)") == .keyword)
        let table = "CREATE TABLE t (id INT UNSIGNED, status VARCHAR(10), date DATE, PRIMARY KEY (id))"
        #expect(MySQLSyntaxTesting.color(of: "INT", in: table) == .type && MySQLSyntaxTesting.color(of: "VARCHAR", in: table) == .type)
        #expect(MySQLSyntaxTesting.color(of: "status", in: table) == .identifier && MySQLSyntaxTesting.color(of: "date", in: table) == .identifier)
        #expect(MySQLSyntaxTesting.color(of: "DATE", in: table) == .type)
        #expect(MySQLSyntaxTesting.color(of: "BIGINT", in: "ALTER TABLE t MODIFY c BIGINT NOT NULL") == .type)
    }

    @Test("A stored program’s parameters and declared variables are variables, and IF that starts a statement is a keyword: catches a parameter colored as a column")
    func storedPrograms() {
        let sql = "CREATE PROCEDURE p(IN total INT, OUT result INT) BEGIN DECLARE n INT DEFAULT 0; IF (total > 0) THEN SET n = total; END IF; SET result = n; END"
        #expect(MySQLSyntaxTesting.color(of: "total", in: sql, occurrence: 2) == .variable)
        #expect(MySQLSyntaxTesting.color(of: "n", in: sql, occurrence: 2) == .variable)
        #expect(MySQLSyntaxTesting.color(of: "result", in: sql, occurrence: 2) == .variable)
        #expect(MySQLSyntaxTesting.color(of: "IF", in: sql) == .keyword)
        #expect(MySQLSyntaxTesting.color(of: "INT", in: sql) == .type)
    }

    @Test("Client commands are directives, delimiters punctuation, and comment markers comments around code: catches DELIMITER colored as a name")
    func scriptLines() {
        let colors = MySQLSyntaxTesting.colors("DELIMITER //\nCREATE PROCEDURE p() SELECT 1//\nDELIMITER ;\n/*!40101 SET NAMES utf8 */;")
        #expect(colors.first?.0 == .directive && colors.first?.1 == "DELIMITER //")
        #expect(colors.contains { $0.0 == .punctuation && $0.1 == "//" })
        #expect(colors.contains { $0.0 == .comment && $0.1 == "/*!40101" } && colors.contains { $0.0 == .keyword && $0.1 == "SET" })
        #expect(colors.contains { $0.0 == .comment && $0.1 == "*/" })
        #expect(MySQLSyntaxTesting.color(of: "BKA", in: "SELECT /*+ BKA(t1) */ 1") == .keyword)
    }

    @Test("Every character is covered once, in order, by a token or white space: catches tokens that overlap or skip text")
    func coverage() {
        let text = "DELIMITER $$\nCREATE TRIGGER t BEFORE INSERT ON x FOR EACH ROW BEGIN SET NEW.a = 'é😀'; END$$\nDELIMITER ;\nSELECT /*!50001 1 */ -- c\n"
        let tokens = MySQLSyntaxTesting.dialect.tokens(in: text)
        var end = 0
        let units = Array(text.utf16)
        for token in tokens {
            #expect(token.range.location >= end)
            #expect(units[end..<token.range.location].allSatisfy { $0 == 0x20 || $0 == 0x0A || $0 == 0x09 })
            end = NSMaxRange(token.range)
        }
        #expect(end <= units.count)
    }
}
