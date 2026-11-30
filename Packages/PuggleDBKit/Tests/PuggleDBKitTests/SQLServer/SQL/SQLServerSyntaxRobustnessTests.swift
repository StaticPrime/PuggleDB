import Foundation
import Testing
@testable import PuggleDBKit

/// The syntax layer on text as it’s being typed: every prefix of real scripts, and scripts with characters dropped or
/// doubled, through every entry point the editor calls on each keystroke.
@Suite("SQL Server syntax on unfinished text", .timeLimit(.minutes(1)))
struct SQLServerSyntaxRobustnessTests {
    /// Scripts with a bit of everything.
    static let corpus: [String] = [
        "SELECT o.id, [Order Lines].total FROM dbo.orders AS o JOIN [Order Lines] ON o.id = [Order Lines].id WHERE o.total > @min -- note\nGO 2",
        "IF EXISTS (SELECT 1 FROM t) BEGIN TRY UPDATE t SET a = N'it''s' END TRY BEGIN CATCH THROW; END CATCH ELSE PRINT 'x'",
        "CREATE PROCEDURE dbo.p @id int = 1 AS BEGIN /* nested /* comment */ */ SELECT CASE WHEN @id > 0 THEN 1 ELSE 0 END END",
        ":setvar db shop\nUSE $(db);\nWITH c (a) AS (SELECT 1) MERGE INTO t USING c ON t.a = c.a WHEN MATCHED THEN DELETE;\n:r x.sql",
        "DECLARE @t TABLE (id int); INSERT @t EXEC sp_who; SELECT DATEADD(day, -1, SYSDATETIME()), 0x1F, $1.50, \"q\" FROM @t",
    ]

    /// Every prefix of the corpus, and copies with a character dropped or doubled at many places.
    static var variants: [String] {
        var result: [String] = []
        for script in corpus {
            let units = Array(script.utf16)
            for end in stride(from: 0, through: units.count, by: 3) { result.append(String(decoding: units[0..<end], as: UTF16.self)) }
            for index in stride(from: 0, to: units.count, by: 7) {
                var dropped = units
                dropped.remove(at: index)
                result.append(String(decoding: dropped, as: UTF16.self))
                var doubled = units
                doubled.insert(units[index], at: index)
                result.append(String(decoding: doubled, as: UTF16.self))
            }
        }
        return result
    }

    @Test("Every entry point takes any text without failing, and formatting never changes more than layout: catches a crash on a half-typed script")
    func anyText() {
        let dialect = SyntaxTesting.dialect
        let catalog = SQLServerCompletionTests.catalog
        for text in Self.variants {
            let length = (text as NSString).length
            _ = dialect.tokens(in: text)
            let statements = dialect.statements(in: text)
            #expect(statements.allSatisfy { NSMaxRange($0.range) <= length })
            _ = try? dialect.batches(in: text)
            _ = SQLServerStatementSafety.check(script: text)
            _ = SQLServerStatementSafety.check(batch: text)
            _ = dialect.parameterNames(in: text)
            _ = dialect.prepare(text, values: ["@min": "1"])
            _ = dialect.clauseProblem(in: text)
            _ = SQLServerTemplates.parameters(in: text)
            let formatted = dialect.format(text)
            #expect(formatted == text || dialect.statements(in: formatted).count == statements.count)
            for cursor in Set([0, length / 3, length / 2, length]) {
                _ = dialect.statement(at: cursor, in: text)
                _ = dialect.batch(at: cursor, in: text)
                _ = dialect.completions(in: text, cursor: cursor, catalog: catalog)
                _ = dialect.signatureHelp(in: text, cursor: cursor, catalog: catalog)
            }
        }
    }
}
