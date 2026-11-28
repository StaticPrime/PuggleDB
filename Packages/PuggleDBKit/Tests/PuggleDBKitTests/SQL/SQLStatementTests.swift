import Foundation
import Testing
@testable import PuggleDBKit

/// Splitting a SQL script into statements, for running the one at the cursor.
@Suite("SQL statements")
struct SQLStatementTests {
    private static func texts(_ script: String) -> [String] {
        SQLQuery.statements(in: script).map(\.text)
    }

    @Test("A script splits at semicolons, each statement keeping its own; the last needs none")
    func semicolons() {
        #expect(Self.texts("SELECT * FROM a; SELECT * FROM b;\nSELECT * FROM c") == ["SELECT * FROM a;", "SELECT * FROM b;", "SELECT * FROM c"])
    }

    @Test("Semicolons in strings, comments, quoted names and documents don't split a statement: catches a statement cut at ';' in text")
    func semicolonsInside() {
        let script = """
            SELECT 'a;b', "c;d", `e;f`, [g;h] FROM t -- one; two
            WHERE x = { note: "y;z" } /* ; */;
            SELECT 2 FROM t
            """
        let statements = Self.texts(script)
        #expect(statements.count == 2)
        #expect(statements[0].hasPrefix("SELECT 'a;b'"))
        #expect(statements[0].hasSuffix("/* ; */;"))
        #expect(statements[1] == "SELECT 2 FROM t")
    }

    @Test("Each statement has its UTF-16 range and the line it starts on; comments and blank lines before it belong to none")
    func rangesAndLines() {
        let script = "-- totals\n\nSELECT 1 FROM a;\r\n  /* next */ SELECT '🐶' FROM b;"
        let statements = SQLQuery.statements(in: script)
        #expect(statements.count == 2)
        #expect(statements[0].line == 3)
        #expect(statements[0].range == (script as NSString).range(of: "SELECT 1 FROM a;"))
        #expect(statements[1].line == 4)
        #expect(statements[1].range == (script as NSString).range(of: "SELECT '🐶' FROM b;"))
        #expect(statements[1].text == "SELECT '🐶' FROM b;")
    }

    @Test("Empty statements, blank scripts and scripts of comments have no statements")
    func empty() {
        #expect(SQLQuery.statements(in: "").isEmpty)
        #expect(SQLQuery.statements(in: "  \n -- nothing\n /* at all */ ").isEmpty)
        #expect(Self.texts(";; SELECT 1 FROM t;;") == ["SELECT 1 FROM t;"])
    }

    @Test("Each statement of a script translates on its own, and an error's range is in its statement's text")
    func translatingStatements() throws {
        let script = "SELECT * FROM a;\nSELECT x FROM b WHERE y = NULL;"
        let statements = SQLQuery.statements(in: script)
        #expect(throws: Never.self) { try SQLQuery.translate(statements[0].text) }
        let error = SQLTest.error(statements[1].text)
        #expect(error?.line == 1)
        #expect(SQLTest.marked(error, in: statements[1].text) == "y = NULL")
        #expect(statements[1].line == 2)
    }
}
