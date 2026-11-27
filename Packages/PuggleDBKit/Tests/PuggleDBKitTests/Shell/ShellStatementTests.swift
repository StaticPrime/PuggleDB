import Foundation
import Testing
@testable import PuggleDBKit

/// How a script splits into statements: what Run Statement at Cursor runs, and the units a run reports.
@Suite("Shell statements")
struct ShellStatementTests {
    private static func texts(_ script: String) -> [String] {
        MongoShell.statements(in: script).map(\.text)
    }

    @Test("Semicolons and line ends split statements; ranges, text and 1-based lines match the script")
    func basics() {
        let script = "var a = 1; a + 1\n\nprint(a)"
        let statements = MongoShell.statements(in: script)
        #expect(statements.map(\.text) == ["var a = 1;", "a + 1", "print(a)"])
        #expect(statements.map(\.line) == [1, 1, 3])
        #expect(statements.map(\.range) == [NSRange(location: 0, length: 10), NSRange(location: 11, length: 5), NSRange(location: 18, length: 8)])
    }

    @Test("A ; inside a string, template, regex or comment never splits: catches find({ note: \"a;b\" }) running as two halves")
    func protectedSemicolons() {
        #expect(Self.texts(#"db.c.find({ note: "a;b" }); x"#) == [#"db.c.find({ note: "a;b" });"#, "x"])
        #expect(Self.texts("print(`a; ${ 1; } b`)") == ["print(`a; ${ 1; } b`)"])
        #expect(Self.texts("db.c.find({ name: /a;b\\/c/i }); y") == ["db.c.find({ name: /a;b\\/c/i });", "y"])
        #expect(Self.texts("x /* a; b */ + 1; y // c; d") == ["x /* a; b */ + 1;", "y"])
        #expect(Self.texts("for (let i = 0; i < 3; i++) { print(i); }") == ["for (let i = 0; i < 3; i++) { print(i); }"])
    }

    @Test("A chain on the following lines stays one statement: catches .sort(…) on its own line running against nothing")
    func chainedLines() {
        let script = """
            db.orders
              .find({ status: "shipped" })
              .sort({ total: -1 })
              .limit(5)
            db.orders.countDocuments()
            """
        #expect(Self.texts(script) == ["db.orders\n  .find({ status: \"shipped\" })\n  .sort({ total: -1 })\n  .limit(5)", "db.orders.countDocuments()"])
    }

    @Test("Open brackets, trailing operators and incomplete statements carry on to the next line")
    func continuations() {
        #expect(Self.texts("db.orders.insertOne({\n  a: 1,\n  b: [\n    2\n  ]\n})\nx") == ["db.orders.insertOne({\n  a: 1,\n  b: [\n    2\n  ]\n})", "x"])
        #expect(Self.texts("var total = 1 +\n  2\nx") == ["var total = 1 +\n  2", "x"])
        #expect(Self.texts("var total = 1\n  + 2\nx") == ["var total = 1\n  + 2", "x"])
        #expect(Self.texts("if (a)\n  print(1)\nelse\n  print(2)\nx") == ["if (a)\n  print(1)\nelse\n  print(2)", "x"])
        #expect(Self.texts("if (a) b(); else c();\nx") == ["if (a) b(); else c();", "x"])
        #expect(Self.texts("try {\n  a()\n}\ncatch (e) {\n}\nfinally {}\nx") == ["try {\n  a()\n}\ncatch (e) {\n}\nfinally {}", "x"])
        #expect(Self.texts("do x(); while (y)\nz") == ["do x(); while (y)", "z"])
        #expect(Self.texts("function f() {\n  return 1\n}\nf()") == ["function f() {\n  return 1\n}", "f()"])
        #expect(Self.texts("var s = `line\n${ 1 +\n 2 }\nend`\nx") == ["var s = `line\n${ 1 +\n 2 }\nend`", "x"])
        #expect(Self.texts("const a = x ?\n  1 :\n  2\nb") == ["const a = x ?\n  1 :\n  2", "b"])
    }

    @Test("Shell commands are statements of their own, a trailing ; included; JavaScript around them splits as usual")
    func commands() {
        let script = "use shop;\nshow collections\ndb.orders.find()\nit\nhelp\nshow dbs // sizes\nexit"
        let statements = MongoShell.statements(in: script)
        #expect(statements.map(\.text) == ["use shop;", "show collections", "db.orders.find()", "it", "help", "show dbs", "exit"])
        #expect(statements.map(\.line) == [1, 2, 3, 4, 5, 6, 7])
        let parts = ShellScript(script).parts
        #expect(parts.map(\.command) == [.use("shop"), .show("collections", argument: nil), nil, .it, .help(nil), .show("dbs", argument: nil), .exit])
        #expect(ShellCommand.parse("show log global") == .show("log", argument: "global"))
        #expect(ShellCommand.parse("use = 5") == nil)
        #expect(ShellCommand.parse("use") == nil)
    }

    @Test("A statement with a syntax error ends at its line, so the statements after it still split")
    func syntaxErrors() {
        #expect(Self.texts("var = 5\nprint(1)\nprint(2)") == ["var = 5", "print(1)", "print(2)"])
        #expect(Self.texts("x = \"never closed\nprint(1)") == ["x = \"never closed", "print(1)"])
        // An unfinished statement at the end takes the rest of the script.
        #expect(Self.texts("print(1)\ndb.orders.find({") == ["print(1)", "db.orders.find({"])
    }

    @Test("Comments between statements belong to none, and blank scripts have no statements")
    func comments() {
        let script = "// first\nx = 1 // note\n/* block\n */\ny"
        let statements = MongoShell.statements(in: script)
        #expect(statements.map(\.text) == ["x = 1", "y"])
        #expect(statements.map(\.line) == [2, 5])
        #expect(MongoShell.statements(in: "").isEmpty)
        #expect(MongoShell.statements(in: "  \n // only a comment\n").isEmpty)
    }

    @Test("Lines end at \\r\\n, \\r and the Unicode separators, as JavaScript counts them")
    func lineEndings() {
        let statements = MongoShell.statements(in: "a\r\nb\rc\u{2028}d")
        #expect(statements.map(\.text) == ["a", "b", "c", "d"])
        #expect(statements.map(\.line) == [1, 2, 3, 4])
    }
}
