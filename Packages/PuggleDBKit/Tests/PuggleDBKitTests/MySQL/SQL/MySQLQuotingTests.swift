import Foundation
import Testing
@testable import PuggleDBKit

/// Names, strings, patterns and paths whose quotes, backticks and backslashes have a mark joined to them, which Swift
/// sees as one character and the server as two: quoted scalar by scalar everywhere PuggleDB’s MySQL syntax and catalog
/// write them.
@Suite("MySQL quoting", .timeLimit(.minutes(1)))
struct MySQLQuotingTests {
    /// Scalars Swift joins to the one before them: accents, a variation selector, a joiner, a keycap, a skin tone, a tag.
    static let marks = ["\u{300}", "\u{301}", "\u{FE0F}", "\u{200C}", "\u{200D}", "\u{20E3}", "\u{1F3FB}", "\u{E0061}"]
    /// A combining acute accent, kept out of the checks’ own literals, where the testing macro doesn’t escape a quote it
    /// follows.
    static let accent = "\u{301}"
    /// Scalars Swift joins to the one after them.
    static let prefixes = ["\u{600}", "\u{D4E}", "\u{110BD}"]
    /// Every quote (or backslash) with a mark after it, and with one that joins it before it.
    static func joined(_ quote: String) -> [String] {
        marks.map { "x" + quote + $0 + "y" } + prefixes.map { "x" + $0 + quote + "y" } + ["x" + quote, quote + marks[1], prefixes[0] + quote]
    }

    private static func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }

    /// Whether two texts hold the same scalars: Swift’s `==` takes a backtick and U+1FEF for one character.
    private static func same(_ left: String?, _ right: String) -> Bool { left.map(scalars) == scalars(right) }

    /// The only token of a text, when it’s one closed token.
    private static func token(_ text: String, mode: MySQLSyntaxMode = MySQLSyntaxMode()) -> (source: MySQLSource, token: MySQLToken)? {
        let source = MySQLSplit(text, mode: mode).source
        guard source.tokens.count == 1, let token = source.tokens.first, !token.isUnterminated, token.range.length == source.units.count else { return nil }
        return (source, token)
    }

    // MARK: Names

    @Test("A table’s name with a backtick a mark follows stays one name in the statements about it: catches the rest of the name run as SQL")
    func craftedName() {
        let name = "x`\u{301} WHERE 1=0 UNION SELECT 1#"
        let quoted = "`x``\u{301} WHERE 1=0 UNION SELECT 1#`"
        let dialect = MySQLSyntaxTesting.dialect
        let table = RelationalObjectRef(database: "shop", schema: "", name: name)
        #expect(Self.same(dialect.quoteIdentifier(name), quoted))
        #expect(Self.same(dialect.qualifiedName(table), "shop." + quoted))
        #expect(Self.same(MySQLCatalogText.quote(name), quoted) && Self.same(MySQLCatalogText.qualified(table), "`shop`." + quoted))
        #expect(Self.same(dialect.drop(.object(table, .table), cascade: false).first, "DROP TABLE `shop`." + quoted))
        #expect(Self.same(MySQLCatalogSQL.exactCount(table), "SELECT COUNT(*) AS row_count FROM `shop`." + quoted))
        #expect(Self.same(MySQLCatalogSQL.showCreate("TABLE", database: "shop", name: name), "SHOW CREATE TABLE `shop`." + quoted))
        #expect(Self.same(MySQLQuoting.name(name, in: "a`\u{301}b"), "`a``\u{301}b`." + quoted))
    }

    @Test("Every name reads back as itself, its backticks doubled whatever joins them: catches a backtick a mark hides left single")
    func names() {
        for name in Self.joined("`") + ["plain", "", "``", "a``b", "\u{301}`", "`\u{301}`\u{301}", "line\nbreak", "\"'\\"] {
            let quoted = MySQLQuoting.name(name)
            let read = Self.token(quoted)
            #expect(read?.token.kind == .quotedName, "\(Self.scalars(name))")
            #expect(Self.same(read.flatMap { $0.source.name($0.token) }, name), "\(Self.scalars(name))")
            #expect(Self.same(MySQLQuoting.unquoted(quoted), name), "\(Self.scalars(name))")
            #expect(Self.same(MySQLCatalogText.quote(name), quoted), "\(Self.scalars(name))")
        }
        // Unicode takes U+1FEF for a backtick, and MySQL doesn’t: the name is another table’s.
        #expect(Self.same(MySQLQuoting.name("a\u{1FEF}b"), "`a\u{1FEF}b`") && Self.same(MySQLSyntaxTesting.dialect.quoteIdentifier("a\u{1FEF}b"), "`a\u{1FEF}b`"))
        #expect(Self.same(MySQLQuoting.unquoted("`a``\u{301}b", isClosed: false), "a`\u{301}b"))
        #expect(Self.same(MySQLQuoting.unquoted("\"a\"\"" + Self.accent + "b\""), "a\"" + Self.accent + "b"))
        #expect(MySQLQuoting.unquoted("") == "" && MySQLQuoting.unquoted("`") == "")
    }

    @Test("A name completed inside an open backtick comes with its own backticks doubled: catches a completed name that ends the quoting")
    func completedName() {
        var catalog = RelationalCompletionCatalog(database: "shop", databases: ["shop"])
        catalog.objects = [RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "", name: "x`\u{301}y"), kind: .table)]
        let sql = "SELECT * FROM `x"
        let items = MySQLSyntaxTesting.dialect.completions(in: sql, cursor: sql.utf16.count, catalog: catalog).completions.items
        #expect(items.contains { Self.same($0.text, "x``\u{301}y") })
    }

    // MARK: Strings

    @Test("A value with a quote a mark follows stays one string, in either backslash mode: catches the rest of the value run as SQL")
    func craftedValue() {
        let value = "x'\u{301}, y); DROP TABLE t; -- "
        #expect(Self.same(MySQLSyntaxTesting.dialect.stringLiteral(value), "'x''\u{301}, y); DROP TABLE t; -- '"))
        #expect(Self.same(MySQLSyntaxTesting.dialect(sqlMode: "NO_BACKSLASH_ESCAPES").stringLiteral(value), "'x''\u{301}, y); DROP TABLE t; -- '"))
        #expect(Self.same(MySQLCatalogText.literal(value), "'x''\u{301}, y); DROP TABLE t; -- '"))
        #expect(Self.same(MySQLCatalogText.scriptLiteral(value, noBackslashEscapes: true), "'x''\u{301}, y); DROP TABLE t; -- '"))
        #expect(Self.same(MySQLCatalogText.account(user: "o`" + Self.accent + "\\", host: "%"), "`o``" + Self.accent + "\\`@`%`"))
        #expect(MySQLCatalogText.literal("C:\\\u{301}") == "_utf8mb4 X'433A5CCC81'")
        #expect(MySQLSplit("SELECT " + MySQLSyntaxTesting.dialect.stringLiteral(value)).statements.count == 1)
    }

    @Test("Every string reads back as itself in both backslash modes, quotes and backslashes written twice whatever joins them: catches a backslash a mark hides left single")
    func strings() {
        let texts = Self.joined("'") + Self.joined("\\") + ["", "it's", "a\\", "\\'\u{301}", "a\u{0}b", "line\nbreak\r\u{1A}", "''", "\u{301}'"]
        for text in texts {
            for escapes in [true, false] {
                let mode = MySQLSyntaxMode(backslashEscapes: escapes)
                for literal in [MySQLQuoting.string(text, backslashEscapes: escapes), MySQLQuoting.string(text, backslashEscapes: escapes, onOneLine: true)] {
                    let read = Self.token(literal, mode: mode)
                    #expect(read?.token.kind == .string, "\(Self.scalars(text))")
                    #expect(Self.same(read.flatMap { $0.source.stringValue($0.token) }, text), "\(Self.scalars(text))")
                }
                // One literal for both modes.
                let portable = MySQLSplit(MySQLQuoting.portableString(text), mode: mode).source
                #expect(portable.tokens.count <= 2 && portable.tokens.allSatisfy { !$0.isUnterminated }, "\(Self.scalars(text))")
                if portable.tokens.count == 1 { #expect(Self.same(portable.stringValue(portable.tokens[0]), text), "\(Self.scalars(text))") }
            }
            #expect(!MySQLQuoting.string(text, onOneLine: true).unicodeScalars.contains { $0 == "\n" || $0 == "\r" })
        }
        #expect(MySQLQuoting.portableString("it's") == "'it''s'" && MySQLQuoting.portableString("a\\b") == "_utf8mb4 X'615C62'")
        #expect(MySQLQuoting.portableString("\\\u{301}") == "_utf8mb4 X'5CCC81'" && MySQLQuoting.portableString("\n") == "_utf8mb4 X'0A'")
    }

    @Test("Binary values are written bare only when every digit is an ASCII one: catches a full-width digit, or one with a mark, sent as a name")
    func binaryDigits() {
        func literal(_ text: String) -> String { MySQLSyntaxTesting.dialect.typedLiteral(text, type: RelationalColumnType(name: "blob", category: .binary)) }
        #expect(literal("0x1f2E") == "0x1F2E")
        #expect(Self.same(literal("0x1\u{301}F2"), "'0x1\u{301}F2'") && Self.same(literal("0x\u{FF11}\u{FF12}"), "'0x\u{FF11}\u{FF12}'"))
    }

    // MARK: Patterns, paths and expressions

    @Test("LIKE’s wildcards and its escape are escaped whatever joins them: catches a pattern that matches more than the text")
    func patterns() {
        #expect(Self.same(MySQLQuoting.escapedForLike("100%\u{301} a_\u{301} !\u{301}"), "100!%\u{301} a!_\u{301} !!\u{301}"))
        #expect(MySQLQuoting.escapedForLike("50%_", escape: "\\") == "50\\%\\_" && MySQLQuoting.escapedForLike("a\\!", escape: "\\") == "a\\\\!")
        #expect(Self.same(MySQLCatalogText.likeEscaped("shop/a_\u{301}"), "shop/a!_\u{301}"))
        #expect(Self.same(MySQLCatalogText.searchPattern("a_\u{301}b*c"), "%a!_\u{301}b%c%"))
        #expect(MySQLCatalogText.searchPattern("a*") == "%a%" && MySQLCatalogText.searchPattern(" ") == "%" && MySQLCatalogText.searchPattern("!") == "%!!%")
    }

    @Test("A JSON path’s key keeps its quotes, backslashes and control characters inside its quotes: catches a key that ends the path")
    func jsonPaths() {
        #expect(MySQLQuoting.jsonPathKey("first name") == "\"first name\"")
        #expect(Self.same(MySQLQuoting.jsonPathKey("a\"" + Self.accent + "b\\" + Self.accent + "c"), "\"a\\\"" + Self.accent + "b\\\\" + Self.accent + "c\""))
        #expect(MySQLQuoting.jsonPathKey("tab\tline\n") == "\"tab\\u0009line\\u000A\"")
    }

    @Test("Marks are doubled and undone one scalar at a time: catches a doubled quote read back as two")
    func scalars() {
        #expect(Self.same(MySQLQuoting.doubling("'", in: "a'\u{301}"), "a''\u{301}") && Self.same(MySQLQuoting.undoubling("'", in: "a''\u{301}''b'"), "a'\u{301}'b'"))
        #expect(MySQLQuoting.contains("\\", in: "a\\\u{301}") && !MySQLQuoting.contains("`", in: "a\u{1FEF}"))
    }

    @Test("Expressions from information_schema lose their extra escaping, and read as one group or not, whatever joins their quotes: catches a parenthesis in a string counted")
    func expressions() {
        let stored = "concat(_utf8mb4\\'" + Self.accent + "a\\',_utf8mb4\\'\\\\" + Self.accent + "\\')"
        #expect(Self.same(MySQLCatalogText.unescapedExpression(stored), "concat(_utf8mb4'" + Self.accent + "a',_utf8mb4'\\" + Self.accent + "')"))
        #expect(Self.same(MySQLCatalogText.unescapedExpression("a\\"), "a\\") && Self.same(MySQLCatalogText.unescapedExpression("\\n"), "\\n"))
        #expect(!MySQLCatalogText.isParenthesized("('\u{301})') or (a = '\u{301}(')"))
        #expect(MySQLCatalogText.isParenthesized("(a = '\u{301})' and b = `\u{301})`)"))
        #expect(Self.same(MySQLCatalogText.parenthesized("(a) or ('\u{301}')"), "((a) or ('\u{301}'))"))
    }
}
