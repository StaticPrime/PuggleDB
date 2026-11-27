import Foundation
import Testing
@testable import PuggleDBKit

/// The tokens the shell editor colors scripts by.
@Suite("JavaScript tokenizer")
struct JavaScriptTokenizerTests {
    /// Each token's kind and text.
    private static func tokens(_ text: String) -> [(JavaScriptTokenizer.Kind, String)] {
        let units = Array(text.utf16)
        return JavaScriptTokenizer.tokens(in: text).map { token in
            (token.kind, String(decoding: units[token.range.location..<NSMaxRange(token.range)], as: UTF16.self))
        }
    }

    private static func kinds(_ text: String) -> [JavaScriptTokenizer.Kind] {
        tokens(text).map(\.0)
    }

    private static func texts(_ text: String) -> [String] {
        tokens(text).map(\.1)
    }

    @Test("A query reads as identifiers, punctuation, a query operator, numbers and a string")
    func query() {
        let tokens = Self.tokens(#"db.orders.find({ total: { $gt: 100 }, status: "shipped" })"#)
        #expect(tokens.map(\.1) == ["db", ".", "orders", ".", "find", "(", "{", "total", ":", "{", "$gt", ":", "100", "}", ",", "status", ":",
                                    "\"shipped\"", "}", ")"])
        #expect(tokens.map(\.0) == [.identifier, .punctuation, .identifier, .punctuation, .identifier, .punctuation, .punctuation, .identifier,
                                    .punctuation, .punctuation, .queryOperator, .punctuation, .number, .punctuation, .punctuation, .identifier,
                                    .punctuation, .string, .punctuation, .punctuation])
    }

    @Test("Keywords, constructors and $-strings get their own kinds; a keyword after a dot is a property name")
    func wordKinds() {
        let tokens = Self.tokens(#"var id = new ObjectId(); x.default; return "$price""#)
        #expect(tokens.map(\.0) == [.keyword, .identifier, .operator, .keyword, .constructor, .punctuation, .punctuation, .punctuation,
                                    .identifier, .punctuation, .identifier, .punctuation, .keyword, .queryOperator])
    }

    @Test("A / is a regex where an expression starts and division after a value: catches a regex coloring the rest of the line")
    func regexOrDivision() {
        #expect(Self.tokens("x = /a;b/gi; y = a / b / c").map(\.0) == [.identifier, .operator, .regex, .punctuation, .identifier, .operator,
                                                                    .identifier, .operator, .identifier, .operator, .identifier])
        #expect(Self.texts("find({ name: /^a[/]b/ })")[5] == "/^a[/]b/")
        #expect(Self.kinds("(x) / 2") == [.punctuation, .identifier, .punctuation, .operator, .number])
        #expect(Self.kinds("return /x/") == [.keyword, .regex])
        // No closing slash on the line: a division operator.
        #expect(Self.kinds("a = /b\n") == [.identifier, .operator, .operator, .identifier])
    }

    @Test("Comments run to the end of the line, or to */; an unclosed one runs to the end of the text")
    func comments() {
        #expect(Self.tokens("a // b ; c\nd").map(\.1) == ["a", "// b ; c", "d"])
        #expect(Self.tokens("a /* b\n c */ d").map(\.0) == [.identifier, .comment, .identifier])
        #expect(Self.tokens("a /* never closed").map(\.1) == ["a", "/* never closed"])
    }

    @Test("Strings keep their escapes and stop at the end of an unclosed line: catches \"a\\\"b\" ending early")
    func strings() {
        #expect(Self.texts(#"x = "a\"b"; y = 'c\'d'"#) == ["x", "=", #""a\"b""#, ";", "y", "=", #"'c\'d'"#])
        #expect(Self.texts("x = \"open\ny") == ["x", "=", "\"open", "y"])
    }

    @Test("A template literal's text is template tokens, and what's inside ${ } gets tokens of its own, nested templates too")
    func templates() {
        let tokens = Self.tokens("`a ${ b + `c ${d}` } e`")
        #expect(tokens.map(\.1) == ["`a ${", "b", "+", "`c ${", "d", "}`", "} e`"])
        #expect(tokens.map(\.0) == [.template, .identifier, .operator, .template, .identifier, .template, .template])
        #expect(Self.tokens("`${ { a: 1 }.a }`").map(\.1) == ["`${", "{", "a", ":", "1", "}", ".", "a", "}`"])
    }

    @Test("Numbers in every form JavaScript takes")
    func numbers() {
        #expect(Self.tokens("1 2.5 .5 1e10 1.5E-3 0x1F 0b101 0o17 10n 1_000").allSatisfy { $0.0 == .number })
        #expect(Self.texts("1 2.5 .5 1e10 1.5E-3 0x1F 0b101 0o17 10n 1_000").count == 10)
        #expect(Self.kinds("a.b?.c ...d") == [.identifier, .punctuation, .identifier, .punctuation, .identifier, .punctuation, .identifier])
        #expect(Self.kinds("a >>>= b ?? c") == [.identifier, .operator, .identifier, .operator, .identifier])
    }

    @Test("Shell command lines at the top level are one token each; the same words inside code are JavaScript")
    func shellCommands() {
        let script = "use shop\nshow collections // the list\nit\nhelp\nexit;\nvar x = {\n  use: 1\n}\nfoo(\n  it\n)"
        let tokens = Self.tokens(script)
        let commands = tokens.filter { $0.0 == .shellCommand }.map(\.1)
        #expect(commands == ["use shop", "show collections", "it", "help", "exit"])
        #expect(tokens.contains { $0 == (.comment, "// the list") })
        #expect(!tokens.contains { $0.0 == .shellCommand && $0.1.contains("use:") })
        // After an operator the statement isn't over, so `it` is a variable.
        #expect(Self.kinds("x =\nit") == [.identifier, .operator, .identifier])
        #expect(Self.kinds("use(x)") == [.identifier, .punctuation, .identifier, .punctuation])
    }

    @Test("Ranges are UTF-16 offsets, so they work with NSString and text views: catches emoji shifting every color after them")
    func utf16Ranges() {
        let text = "x = \"😀\"; y"
        let tokens = JavaScriptTokenizer.tokens(in: text)
        #expect(tokens.map(\.range) == [NSRange(location: 0, length: 1), NSRange(location: 2, length: 1), NSRange(location: 4, length: 4),
                                        NSRange(location: 8, length: 1), NSRange(location: 10, length: 1)])
        #expect((text as NSString).substring(with: tokens[2].range) == "\"😀\"")
    }

    @Test("Any text gets tokens without failing, stray characters included")
    func anyText() {
        #expect(JavaScriptTokenizer.tokens(in: "").isEmpty)
        #expect(Self.kinds("# \\ ` ") == [.identifier, .identifier, .template])
        #expect(!JavaScriptTokenizer.tokens(in: String(repeating: "({[", count: 1_000)).isEmpty)
    }
}
