import Foundation
import Testing
@testable import PuggleDBKit

/// Template parameters for Specify Values, the built-in templates, and snippets with their replacement points.
@Suite("SQL Server templates and snippets", .timeLimit(.minutes(1)))
struct SQLServerTemplateTests {
    // MARK: Parameters

    @Test("Template parameters are found once per name in order, with every place they’re written, and commas allowed in defaults: catches a parameter listed twice")
    func parameters() {
        let text = "CREATE TABLE <schema, sysname, dbo>.[<Table Name, sysname,>] (<cols, , a int, b int>);\nGRANT SELECT ON <schema, sysname, other> TO r; -- <not one>"
        let found = SQLServerTemplates.parameters(in: text)
        #expect(found.map(\.name) == ["schema", "Table Name", "cols"])
        #expect(found.map(\.type) == ["sysname", "sysname", ""] && found.map(\.defaultValue) == ["dbo", "", "a int, b int"])
        #expect(found[0].ranges.count == 2 && (text as NSString).substring(with: found[0].ranges[1]) == "<schema, sysname, other>")
        #expect(SQLServerTemplates.parameters(in: "SELECT 1 WHERE a < b AND c > d").isEmpty)
        #expect(SQLServerTemplates.parameters(in: "<a, b,\nc>").isEmpty)
    }

    @Test("Replacing parameters puts each value in every place its name is written, and the default where none is given: catches a second occurrence left as <…>")
    func replacing() {
        let text = "CREATE TABLE <schema, sysname, dbo>.<table, sysname, t> (id int); SELECT * FROM <schema, sysname, dbo>.<table, sysname, t>"
        #expect(SQLServerTemplates.replacingParameters(in: text, values: ["table": "orders"]) == "CREATE TABLE dbo.orders (id int); SELECT * FROM dbo.orders")
        #expect(SQLServerTemplates.replacingParameters(in: "no parameters", values: ["x": "y"]) == "no parameters")
    }

    // MARK: Built-in templates

    @Test("Every built-in template has parameters, and its defaults make T-SQL that splits into batches and statements cleanly: catches a template that doesn’t run as given")
    func builtInTemplates() throws {
        let templates = SQLServerTemplates.builtIn
        #expect(Set(templates.map(\.id)).count == templates.count && templates.count >= 25)
        for template in templates {
            #expect(!template.parameters.isEmpty, "\(template.id) has no parameters")
            let sql = SQLServerTemplates.replacingParameters(in: template.text, values: [:])
            let keptParameter = !SQLServerTemplates.parameters(in: sql).isEmpty
            #expect(!keptParameter, "\(template.id) kept a parameter")
            let unfinished = TSQLSource(sql).tokens.contains { $0.isUnterminated }
            #expect(!unfinished, "\(template.id) has an unfinished token")
            let batches = try SQLServerScript(sql).batches
            #expect(!batches.isEmpty && batches.allSatisfy { !SyntaxTesting.dialect.statements(in: $0.text).isEmpty })
        }
    }

    @Test("Templates say where they work: catches a backup template offered on Azure SQL Database, or a ledger table on SQL Server 2019")
    func availability() {
        let azure = SQLServerServerInfo(majorVersion: 12, engineEdition: .sqlDatabase)
        let server2019 = SQLServerServerInfo(majorVersion: 15, engineEdition: .enterprise)
        let byID = Dictionary(uniqueKeysWithValues: SQLServerTemplates.builtIn.map { ($0.id, $0) })
        #expect(byID["backup-database"]?.isAvailable(on: azure) == false && byID["backup-database"]?.isAvailable(on: server2019) == true)
        #expect(byID["create-ledger-table"]?.isAvailable(on: server2019) == false && byID["create-ledger-table"]?.isAvailable(on: azure) == true)
        #expect(byID["create-table"]?.isAvailable(on: nil) == true && byID["create-contained-user"]?.isAvailable(on: azure) == true)
    }

    // MARK: Snippets

    @Test("A snippet expands with its replacement points in order, the same number written the same everywhere, and the cursor’s place at the end: catches a linked name typed in one place only")
    func expansion() throws {
        let snippet = try #require(SQLServerSnippets.builtIn.first { $0.id == "cte" })
        let expansion = snippet.expanded()
        let text = expansion.text as NSString
        #expect(expansion.text.hasPrefix("WITH recent AS\n(\n    SELECT *\n    FROM dbo.table_name\n)\nSELECT *\nFROM recent;"))
        #expect(expansion.placeholders.count == 3 && expansion.placeholders[0].map { text.substring(with: $0) } == ["recent", "recent"])
        #expect(text.substring(with: expansion.placeholders[2][0]) == "dbo.table_name")
        #expect(expansion.finalRange == NSRange(location: text.length, length: 0))
    }

    @Test("A snippet keeps the indentation of the line it goes on, and one that surrounds wraps the selection lined up inside it: catches a wrapped block left at the margin")
    func indentationAndSelection() throws {
        let block = try #require(SQLServerSnippets.builtIn.first { $0.id == "begin-end" })
        let wrapped = block.expanded(selection: "SELECT 1;\nSELECT 2;", indentation: "    ")
        #expect(wrapped.text == "BEGIN\n        SELECT 1;\n        SELECT 2;\n    END;")
        let empty = block.expanded()
        #expect(empty.text == "BEGIN\n    SELECT 1;\nEND;" && empty.placeholders.count == 1 && block.surroundsSelection)
        let tryCatch = try #require(SQLServerSnippets.builtIn.first { $0.id == "try-catch" }).expanded()
        #expect(tryCatch.placeholders.count == 2 && (tryCatch.text as NSString).substring(with: tryCatch.placeholders[0][0]) == "THROW;")
    }

    @Test("Every built-in snippet has a unique name and shortcut, and expands to T-SQL that splits cleanly: catches a snippet whose defaults don’t parse")
    func builtInSnippets() {
        let snippets = SQLServerSnippets.builtIn
        #expect(Set(snippets.map(\.id)).count == snippets.count && Set(snippets.map(\.shortcut)).count == snippets.count && snippets.count >= 25)
        for snippet in snippets {
            let expansion = snippet.expanded()
            #expect(!expansion.text.contains("${"), "\(snippet.id) kept a marker")
            let unfinished = TSQLSource(expansion.text).tokens.contains { $0.isUnterminated }
            #expect(!unfinished, "\(snippet.id) has an unfinished token")
            #expect(!SyntaxTesting.dialect.statements(in: expansion.text).isEmpty)
            let text = expansion.text as NSString
            for group in expansion.placeholders {
                let written = Set(group.map { text.substring(with: $0) })
                #expect(written.count == 1, "\(snippet.id) has a linked point written two ways")
            }
        }
    }
}
