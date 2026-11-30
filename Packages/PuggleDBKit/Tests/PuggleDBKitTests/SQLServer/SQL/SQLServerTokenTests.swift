import Foundation
import Testing
@testable import PuggleDBKit

/// T-SQL’s lexer and coloring: every kind of token T-SQL has, and keywords, names, functions, types, variables and
/// parameters told apart by where they’re written.
@Suite("SQL Server tokens and coloring", .timeLimit(.minutes(1)))
struct SQLServerTokenTests {
    // MARK: Lexing

    @Test("Names, strings, numbers and variables lex as T-SQL writes them: catches [a]]b] or N'…' split in pieces")
    func lexing() {
        let tokens = SyntaxTesting.tokens("SELECT [a]]b], \"c\"\"d\", N'it''s', 'x', 0x1F, 0x, 12.5e-3, .5, $12.50, @total, @@ROWCOUNT, #t, ##g, $action")
        let kinds = tokens.map(\.0)
        #expect(tokens.map(\.1) == ["SELECT", "[a]]b]", ",", "\"c\"\"d\"", ",", "N'it''s'", ",", "'x'", ",", "0x1F", ",", "0x", ",", "12.5e-3", ",", ".5", ",",
                                    "$12.50", ",", "@total", ",", "@@ROWCOUNT", ",", "#t", ",", "##g", ",", "$action"])
        #expect(kinds.filter { $0 != .punctuation } == [.word, .bracketed, .quoted, .nationalString, .string, .binary, .binary, .number, .number, .number,
                                                       .variable, .globalVariable, .word, .word, .word])
    }

    @Test("Comments nest, quotes in them mean nothing, and unclosed ones run to the end: catches code after /* /* */ colored as code")
    func comments() {
        let tokens = SyntaxTesting.tokens("/* a /* b */ 'c */ SELECT 1 -- tail\nSELECT 'open")
        #expect(tokens.map(\.1) == ["/* a /* b */ 'c */", "SELECT", "1", "-- tail", "SELECT", "'open"])
        #expect(tokens.map(\.0) == [.comment, .word, .number, .comment, .word, .string])
        let open = TSQLSource("SELECT 'abc").tokens.last
        #expect(open?.kind == .string && open?.isUnterminated == true)
        let comment = TSQLSource("/* /* inner */ still a comment").tokens.first
        #expect(comment?.kind == .comment && comment?.isUnterminated == true && comment?.range.length == 30)
    }

    @Test("Operators lex whole, longest first: catches <> read as < and >")
    func operators() {
        let tokens = SyntaxTesting.tokens("a<=b<>c!=d!<e+=f||g||=h::i")
        #expect(tokens.filter { $0.0 == .operator }.map(\.1) == ["<=", "<>", "!=", "!<", "+=", "||", "||=", "::"])
    }

    @Test("Lines for PuggleDB are directives only first on their line in a script, and plain T-SQL in a batch: catches GO colored as a name")
    func directives() {
        let tokens = SyntaxTesting.tokens("SELECT 1\n  GO 2 -- c\n:setvar x \"a -- b\" -- note\n!! ls\nSELECT $(x)")
        #expect(tokens.filter { $0.0 == .directive }.map(\.1) == ["GO 2", ":setvar x \"a -- b\"", "!! ls"])
        #expect(tokens.filter { $0.0 == .comment }.map(\.1) == ["-- c", "-- note"])
        #expect(tokens.contains { $0.0 == .scriptVariable && $0.1 == "$(x)" })
        #expect(!SyntaxTesting.tokens("SELECT 1\nGO", clientCommands: false).contains { $0.0 == .directive })
        let source = TSQLSource(":on error exit")
        #expect(source.tokens.first?.directive == .command(name: "on", arguments: NSRange(location: 4, length: 10)))
    }

    // MARK: Coloring

    @Test("Keywords that aren’t reserved are names where they’re used as names: catches a column called name colored as a keyword")
    func namesAndKeywords() {
        let sql = "SELECT name, status, type FROM data WHERE value = 1 ORDER BY name"
        #expect(SyntaxTesting.color(of: "name", in: sql) == .identifier)
        #expect(SyntaxTesting.color(of: "status", in: sql) == .identifier)
        #expect(SyntaxTesting.color(of: "data", in: sql) == .identifier)
        #expect(SyntaxTesting.color(of: "SELECT", in: sql) == .keyword && SyntaxTesting.color(of: "ORDER", in: sql) == .keyword)
        #expect(SyntaxTesting.color(of: "NOLOCK", in: "SELECT * FROM t WITH (NOLOCK)") == .keyword)
        #expect(SyntaxTesting.color(of: "NOCOUNT", in: "SET NOCOUNT ON") == .keyword)
        #expect(SyntaxTesting.color(of: "RECOMPILE", in: "SELECT 1 OPTION (RECOMPILE)") == .keyword)
        #expect(SyntaxTesting.color(of: "total", in: "SELECT o.total FROM o") == .identifier)
    }

    @Test("Functions, types, variables and parameters get their colors: catches @id colored as a declared variable when it’s a parameter")
    func colors() {
        let sql = "DECLARE @total money = CAST(@price AS decimal(10, 2)); SELECT COUNT(*), dbo.discount(@total), CONVERT(varchar(10), GETDATE(), 120), @@ROWCOUNT"
        #expect(SyntaxTesting.color(of: "@total", in: sql) == .variable)
        #expect(SyntaxTesting.color(of: "@price", in: sql) == .parameter)
        #expect(SyntaxTesting.color(of: "money", in: sql) == .type)
        #expect(SyntaxTesting.color(of: "decimal", in: sql) == .type)
        #expect(SyntaxTesting.color(of: "varchar", in: sql) == .type)
        #expect(SyntaxTesting.color(of: "COUNT", in: sql) == .function)
        #expect(SyntaxTesting.color(of: "discount", in: sql) == .function)
        #expect(SyntaxTesting.color(of: "GETDATE", in: sql) == .function)
        #expect(SyntaxTesting.color(of: "@@ROWCOUNT", in: sql) == .variable)
        let table = "CREATE TABLE dbo.t (id int NOT NULL, [when] datetime2(3), note nvarchar(max)); ALTER TABLE dbo.t ADD flag bit"
        #expect(SyntaxTesting.color(of: "int", in: table) == .type && SyntaxTesting.color(of: "datetime2", in: table) == .type)
        #expect(SyntaxTesting.color(of: "nvarchar", in: table) == .type && SyntaxTesting.color(of: "bit", in: table) == .type)
        #expect(SyntaxTesting.color(of: "date", in: "SELECT date FROM events") == .identifier)
        #expect(SyntaxTesting.color(of: "geography", in: "SELECT geography::Point(1, 2, 4326)") == .type)
    }

    @Test("A procedure’s parameters are declared variables in its body: catches every parameter colored as missing")
    func moduleParameters() {
        let sql = "CREATE PROCEDURE dbo.p @id int, @since date = NULL AS SELECT * FROM t WHERE id = @id AND d > @since AND x = @other"
        #expect(SyntaxTesting.color(of: "@since", in: sql) == .variable)
        #expect(SyntaxTesting.colors(sql).last { $0.1 == "@id" }?.0 == .variable)
        #expect(SyntaxTesting.color(of: "@other", in: sql) == .parameter)
    }

    @Test("Comments, strings, directives and SQLCMD variables keep their colors, and every token is colored once, in order: catches a gap or an overlap in the colors")
    func everyToken() {
        let sql = "-- head\nSELECT N'x', $(col) /* c */ FROM t\nGO\n:setvar a 1\nSELECT 1"
        let tokens = SyntaxTesting.dialect.tokens(in: sql)
        #expect(zip(tokens, tokens.dropFirst()).allSatisfy { NSMaxRange($0.range) <= $1.range.location })
        #expect(SyntaxTesting.color(of: "-- head", in: sql) == .comment && SyntaxTesting.color(of: "N'x'", in: sql) == .string)
        #expect(SyntaxTesting.color(of: "$(col)", in: sql) == .directive && SyntaxTesting.color(of: "GO", in: sql) == .directive)
        #expect(SyntaxTesting.color(of: ":setvar a 1", in: sql) == .directive)
    }
}
