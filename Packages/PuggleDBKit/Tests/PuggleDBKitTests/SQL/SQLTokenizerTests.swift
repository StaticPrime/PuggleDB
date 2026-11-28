import Foundation
import Testing
@testable import PuggleDBKit

/// The tokens the SQL editor colors statements by.
@Suite("SQL tokenizer")
struct SQLTokenizerTests {
    /// Each token's kind and text.
    private static func tokens(_ text: String) -> [(SQLTokenizer.Kind, String)] {
        let units = Array(text.utf16)
        return SQLTokenizer.tokens(in: text).map { token in
            (token.kind, String(decoding: units[token.range.location..<NSMaxRange(token.range)], as: UTF16.self))
        }
    }

    private static func kinds(_ text: String) -> [SQLTokenizer.Kind] {
        tokens(text).map(\.0)
    }

    private static func texts(_ text: String) -> [String] {
        tokens(text).map(\.1)
    }

    @Test("A statement reads as keywords, identifiers, functions, operators, numbers, strings and punctuation")
    func statement() {
        let tokens = Self.tokens("SELECT name, COUNT(*) FROM orders WHERE total >= 10.5 AND status <> 'cancelled';")
        #expect(tokens.map(\.1) == ["SELECT", "name", ",", "COUNT", "(", "*", ")", "FROM", "orders", "WHERE", "total", ">=", "10.5", "AND",
                                    "status", "<>", "'cancelled'", ";"])
        #expect(tokens.map(\.0) == [.keyword, .identifier, .punctuation, .function, .punctuation, .operator, .punctuation, .keyword,
                                    .identifier, .keyword, .identifier, .operator, .number, .keyword, .identifier, .operator, .string,
                                    .punctuation])
    }

    @Test("Keywords read in any case; a function's name is a function only before its parenthesis, and any word after a dot is a field: catches name.first colored as a keyword")
    func wordKinds() {
        #expect(Self.kinds("select Distinct year(d), year FROM t") == [.keyword, .keyword, .function, .punctuation, .identifier,
                                                                         .punctuation, .punctuation, .identifier, .keyword, .identifier])
        #expect(Self.kinds("SELECT name.first, c.order FROM customers c") == [.keyword, .identifier, .punctuation, .identifier,
                                                                              .punctuation, .identifier, .punctuation, .identifier,
                                                                              .keyword, .identifier, .identifier])
        #expect(Self.kinds("SELECT CURRENT_TIMESTAMP, NOW() FROM t") == [.keyword, .function, .punctuation, .function, .punctuation,
                                                                         .punctuation, .keyword, .identifier])
        #expect(Self.kinds("CAST(x AS DOUBLE PRECISION)") == [.function, .punctuation, .identifier, .keyword, .keyword, .keyword, .punctuation])
        #expect(Self.kinds("SELECT text FROM t FETCH FIRST 3 ROWS ONLY") == [.keyword, .identifier, .keyword, .identifier, .keyword,
                                                                              .keyword, .number, .keyword, .keyword])
    }

    @Test("Names quote in backticks, double quotes and brackets, the closing mark doubled inside")
    func quotedNames() {
        let tokens = Self.tokens(#"SELECT `my-field`, "first name", [a]]b], "say ""hi""" FROM t"#)
        #expect(tokens.filter { $0.0 == .quotedIdentifier }.map(\.1) == ["`my-field`", #""first name""#, "[a]]b]", #""say ""hi""""#])
    }

    @Test("Strings keep '' and backslash escapes inside them; an unclosed one runs to the end: catches 'it''s' ending early")
    func strings() {
        #expect(Self.texts(#"SELECT 'it''s', 'a\'b' FROM t"#) == ["SELECT", "'it''s'", ",", #"'a\'b'"#, "FROM", "t"])
        #expect(Self.tokens(#"SELECT 'it''s', 'a\'b' FROM t"#).filter { $0.0 == .string }.map(\.1) == ["'it''s'", #"'a\'b'"#])
        #expect(Self.tokens("SELECT 'two\nlines' FROM t").map(\.0) == [.keyword, .string, .keyword, .identifier])
        #expect(Self.tokens("WHERE a = 'never closed FROM t").map(\.1) == ["WHERE", "a", "=", "'never closed FROM t"])
    }

    @Test("Comments run to the end of the line, or to */; an unclosed one runs to the end of the text")
    func comments() {
        #expect(Self.tokens("SELECT a -- the rest ; of the line\nFROM t").map(\.1) == ["SELECT", "a", "-- the rest ; of the line", "FROM", "t"])
        #expect(Self.kinds("SELECT /* a\n b */ a FROM t") == [.keyword, .comment, .identifier, .keyword, .identifier])
        #expect(Self.tokens("SELECT a /* never closed").map(\.1) == ["SELECT", "a", "/* never closed"])
        #expect(Self.kinds("SELECT a - -1") == [.keyword, .identifier, .operator, .operator, .number])
    }

    @Test("A constructor's parentheses hold shell syntax, where double quotes make a string: catches ObjectId(\"…\") colored as a name")
    func constructors() {
        let tokens = Self.tokens(#"WHERE _id = ObjectId("66f1c0a2e4b0c9a1d2f3e4a5") AND n = NumberLong(5) AND u = uuid('x')"#)
        #expect(tokens.map(\.0) == [.keyword, .identifier, .operator, .constructor, .punctuation, .string, .punctuation, .keyword,
                                    .identifier, .operator, .constructor, .punctuation, .number, .punctuation, .keyword, .identifier,
                                    .operator, .constructor, .punctuation, .string, .punctuation])
        // Without its parentheses, a constructor's name is a name.
        #expect(Self.kinds("SELECT uuid FROM t") == [.keyword, .identifier, .keyword, .identifier])
        #expect(Self.kinds(#"SELECT "uuid" FROM t"#) == [.keyword, .quotedIdentifier, .keyword, .identifier])
    }

    @Test("A query document in braces is one json token, braces in its strings and regular expressions included")
    func documents() {
        let tokens = Self.tokens(#"WHERE { name: /a}b/, note: "}", n: { $gt: 1 } } AND x = 1"#)
        #expect(tokens.map(\.1) == [#"WHERE"#, #"{ name: /a}b/, note: "}", n: { $gt: 1 } }"#, "AND", "x", "=", "1"])
        #expect(tokens[1].0 == .json)
        #expect(Self.tokens("WHERE { a: 1").map(\.0) == [.keyword, .json])
    }

    @Test("Ranges count UTF-16 units, so an emoji doesn't shift the tokens after it: catches ranges counted in characters")
    func emoji() {
        let text = "SELECT '🐶🐾' AS pug, name FROM t"
        let tokens = SQLTokenizer.tokens(in: text)
        let nsText = text as NSString
        #expect(tokens.map { nsText.substring(with: $0.range) } == ["SELECT", "'🐶🐾'", "AS", "pug", ",", "name", "FROM", "t"])
        #expect(tokens[1].range == NSRange(location: 7, length: 6))
        #expect(Self.tokens("SELECT 🐶 FROM t").map(\.0) == [.keyword, .identifier, .keyword, .identifier])
    }

    @Test("Any text gets tokens without failing, stray characters as punctuation")
    func anyText() {
        #expect(Self.kinds("@ ? # ::") == [.punctuation, .punctuation, .punctuation, .punctuation, .punctuation])
        #expect(Self.kinds("((( ]] }") == [.punctuation, .punctuation, .punctuation, .punctuation, .punctuation, .punctuation])
        #expect(SQLTokenizer.tokens(in: "").isEmpty)
        #expect(Self.kinds("`unclosed\nSELECT") == [.quotedIdentifier, .keyword])
        for text in ["SELECT 'a", "/*", "{ '", "ObjectId(\"", "[", "\"", "x.", "1e", ".5.5", "a.0.b"] {
            let tokens = SQLTokenizer.tokens(in: text)
            #expect(tokens.allSatisfy { $0.range.location >= 0 && NSMaxRange($0.range) <= text.utf16.count })
        }
    }

    @Test("Numbers: integers, decimals and exponents, and an array position in a path is a number of its own")
    func numbers() {
        #expect(Self.texts("SELECT 1, 1.5, .5, 2e10, 3E-2 FROM t").filter { $0 != "," } == ["SELECT", "1", "1.5", ".5", "2e10", "3E-2", "FROM", "t"])
        #expect(Self.tokens("SELECT items.0.sku FROM t").map(\.1) == ["SELECT", "items", ".", "0", ".", "sku", "FROM", "t"])
        #expect(Self.kinds("SELECT items.0.sku FROM t") == [.keyword, .identifier, .punctuation, .number, .punctuation, .identifier,
                                                              .keyword, .identifier])
    }
}
