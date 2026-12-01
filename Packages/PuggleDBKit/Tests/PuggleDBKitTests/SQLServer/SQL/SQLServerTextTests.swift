import Foundation
import Testing
@testable import PuggleDBKit

/// T-SQL’s names, literals and parameters as text, and the filter bar’s checks.
@Suite("SQL Server names, literals and parameters", .timeLimit(.minutes(1)))
struct SQLServerTextTests {
    private let dialect = SyntaxTesting.dialect

    @Test("Names are bracketed only when they must be, a ] doubled: catches [order] written bare, or every name in brackets")
    func quoting() {
        #expect(dialect.quoteIdentifier("orders") == "orders" && dialect.quoteIdentifier("#recent") == "#recent" && dialect.quoteIdentifier("prénom") == "prénom")
        #expect(dialect.quoteIdentifier("Order Lines") == "[Order Lines]" && dialect.quoteIdentifier("order") == "[order]")
        #expect(dialect.quoteIdentifier("2024") == "[2024]" && dialect.quoteIdentifier("a]b") == "[a]]b]" && dialect.quoteIdentifier("@x") == "[@x]")
        #expect(dialect.quoteIdentifier("") == "[]" && dialect.quoteIdentifier("a.b") == "[a.b]" && dialect.quoteIdentifier("name") == "name")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "shop", schema: "Sales Data", name: "Order Lines")) == "[Sales Data].[Order Lines]")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "shop", schema: "", name: "t")) == "t")
        #expect(TSQLText.qualifiedName(RelationalObjectRef(database: "shop", schema: "dbo", name: "t"), includingDatabase: true) == "shop.dbo.t")
    }

    @Test("String literals are Unicode and always safe, NUL and a backslash before a line break joined on: catches a value cut at a backslash line continuation")
    func stringLiterals() {
        #expect(dialect.stringLiteral("it's") == "N'it''s'" && dialect.stringLiteral("") == "N''")
        #expect(dialect.stringLiteral("a\u{0}b") == "N'a' + NCHAR(0) + N'b'")
        #expect(dialect.stringLiteral("C:\\dir\\\nnext") == "N'C:\\dir\\' + NCHAR(10) + N'next'")
        #expect(dialect.stringLiteral("a\\\r\n") == "N'a\\' + NCHAR(13) + N'\n'")
        #expect(dialect.stringLiteral("tab\there\nline") == "N'tab\there\nline'")
    }

    @Test("Characters beyond the Basic Multilingual Plane stay whole in a literal, quotes still doubled: catches an emoji written as two replacement characters")
    func emojiLiterals() {
        #expect(dialect.stringLiteral("😀 é") == "N'😀 é'")
        #expect(dialect.stringLiteral("𝄞's\\\n") == "N'𝄞''s\\' + NCHAR(10)")
        #expect(!dialect.stringLiteral("👩‍💻").contains("\u{FFFD}"))
    }

    @Test("Typed literals keep numbers bare, cast the rest, and write datetime so no date format misreads it: catches 2024-03-01 read as January 3")
    func typedLiterals() {
        func type(_ name: String, _ category: RelationalValueCategory) -> RelationalColumnType { RelationalColumnType(name: name, category: category) }
        #expect(dialect.typedLiteral(nil, type: type("int", .integer)) == "NULL")
        #expect(dialect.typedLiteral("42", type: type("int", .integer)) == "42" && dialect.typedLiteral("4x", type: type("int", .integer)) == "CAST(N'4x' AS int)")
        #expect(dialect.typedLiteral("-12.50", type: type("decimal(10,2)", .decimal)) == "-12.50")
        #expect(dialect.typedLiteral("1.5E+10", type: type("float", .floatingPoint)) == "1.5E+10")
        #expect(dialect.typedLiteral("true", type: type("bit", .boolean)) == "1" && dialect.typedLiteral("0", type: type("bit", .boolean)) == "0")
        #expect(dialect.typedLiteral("0x1f2e", type: type("varbinary(8)", .binary)) == "0x1F2E")
        #expect(dialect.typedLiteral("abc", type: type("varchar(10)", .text)) == "'abc'" && dialect.typedLiteral("é", type: type("varchar(10)", .text)) == "N'é'")
        #expect(dialect.typedLiteral("it's", type: type("nvarchar(10)", .text)) == "N'it''s'")
        #expect(dialect.typedLiteral("2024-03-01 10:00:00.123", type: type("datetime", .timestamp)) == "CONVERT(datetime, N'2024-03-01T10:00:00.123', 126)")
        #expect(dialect.typedLiteral("2024-03-01", type: type("smalldatetime", .timestamp)) == "CAST(N'20240301' AS smalldatetime)")
        #expect(dialect.typedLiteral("2024-03-01 10:00:00.1234567", type: type("datetime2(7)", .timestamp)) == "CAST(N'2024-03-01 10:00:00.1234567' AS datetime2(7))")
        #expect(dialect.typedLiteral("6F9619FF-8B86-D011-B42D-00C04FC964FF", type: type("uniqueidentifier", .uuid))
                == "CAST(N'6F9619FF-8B86-D011-B42D-00C04FC964FF' AS uniqueidentifier)")
        #expect(dialect.typedLiteral("SRID=4326;POINT (1 2)", type: type("geography", .spatial)) == "geography::STGeomFromText(N'POINT (1 2)', 4326)")
        #expect(dialect.typedLiteral("x", type: type("", .other)) == "N'x'")
    }

    @Test("Parameters are the @names used without being declared, in order, without @@globals or an EXEC’s parameter names: catches a DECLAREd variable asked for")
    func parameterNames() {
        #expect(dialect.parameterNames(in: "SELECT * FROM t WHERE id = @id AND name = @Name AND id > @id") == ["@id", "@Name"])
        #expect(dialect.parameterNames(in: "DECLARE @n int = @start; SELECT @n, @@ROWCOUNT, @end") == ["@start", "@end"])
        #expect(dialect.parameterNames(in: "EXEC sp_help @objname = @table; EXEC @rc = dbo.p") == ["@table", "@rc"])
        #expect(dialect.parameterNames(in: "DECLARE @x int\nGO\nSELECT @x") == ["@x"])
        #expect(dialect.parameterNames(in: "CREATE PROCEDURE p @a int AS SELECT @a, @b") == ["@b"])
        #expect(dialect.parameterNames(in: "SELECT '@notone' -- @nor this") == [])
    }

    @Test("Prepared parameters keep the SQL, take values by name in any case and with or without @, and get types that convert well: catches an id sent as text")
    func prepare() {
        let prepared = dialect.prepare("SELECT * FROM t WHERE id = @id AND total > @Total AND name = @name AND big = @big AND x = @missing",
                                       values: ["ID": "5", "@total": "12.50", "name": "Pug", "big": "9000000000"])
        #expect(prepared.sql.hasPrefix("SELECT * FROM t WHERE id = @id"))
        #expect(prepared.parameters.map(\.name) == ["@id", "@Total", "@name", "@big", "@missing"])
        #expect(prepared.parameters.map(\.value) == ["5", "12.50", "Pug", "9000000000", nil])
        #expect(prepared.parameters.map { $0.type?.name } == ["int", "decimal(38,2)", "nvarchar(max)", "bigint", nil])
        #expect(prepared.parameters[0].type?.category == .integer && prepared.parameters[2].type?.category == .text)
    }

    @Test("The filter bar’s text is refused for unclosed quotes and parentheses, a semicolon, or a statement of its own, at the first problem: catches a second statement slipped into a filter")
    func clauseProblems() {
        #expect(dialect.clauseProblem(in: "status = 'open' AND total > 10") == nil)
        #expect(dialect.clauseProblem(in: "id IN (SELECT id FROM u) OR EXISTS (SELECT 1)") == nil)
        #expect(dialect.clauseProblem(in: "name = 'pug")?.message.contains("string isn’t closed") == true)
        #expect(dialect.clauseProblem(in: "[name = 1")?.message.contains("brackets") == true)
        #expect(dialect.clauseProblem(in: "(a = 1")?.message == "This parenthesis isn’t closed.")
        #expect(dialect.clauseProblem(in: "a = 1)")?.range == NSRange(location: 5, length: 1))
        #expect(dialect.clauseProblem(in: "a = 1; DROP TABLE t")?.message.contains("semicolon") == true)
        let second = dialect.clauseProblem(in: "a = 1 DELETE FROM t")
        #expect(second?.message.contains("“DELETE” would start a statement") == true && second?.range == NSRange(location: 6, length: 6))
        #expect(dialect.clauseProblem(in: "total DESC, name") == nil && dialect.clauseProblem(in: "/* open") != nil)
    }
}
