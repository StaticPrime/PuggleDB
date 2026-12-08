#if DEBUG
import AppKit
import PuggleDBKit

/// Query Code's offline checks in a DynamoDB window on the made-up account: a console's statement at the cursor with the
/// values last given for its parameters, the language kept in Settings, no secret in any program, and a table tab's
/// Query or Scan in a sheet.
extension SelfTest {
    /// Run by `checkDynamoDBConsole` (the "console" area), on its console. Check names start "dynamodb code".
    static func checkDynamoDBCode(_ controller: DynamoDBWindowController, console: DynamoDBConsoleModel, open: DynamoDBOpenConnection) async {
        let app = controller.workspace.app!
        let settings = app.settings.dynamoDB
        let language = settings.queryCodeLanguage
        let consistent = settings.readsConsistently
        defer {
            settings.queryCodeLanguage = language
            settings.readsConsistently = consistent
        }

        console.script = "SELECT * FROM \"orders\" WHERE customerId = ? AND orderDate >= ?;\nSELECT * FROM \"customers\""
        console.editorSelection = NSRange(location: 0, length: 0)
        console.parameterValues = ["?1": "'c-100'"]
        settings.readsConsistently = true
        let request = console.queryCodeRequest
        check("dynamodb code: Query Code writes the statement at the cursor, with the values last given for its parameters and NULL for one without",
              request == .partiQL(script: "SELECT * FROM \"orders\" WHERE customerId = ? AND orderDate >= ?", parameters: [.string("c-100"), nil],
                                  consistentRead: true), "\(String(describing: request))")
        console.editorSelection = NSRange(location: (console.script as NSString).range(of: "customers").location, length: 0)
        if case .partiQL(let script, _, let consistentRead) = console.queryCodeRequest {
            check("dynamodb code: …and follows the cursor to the next statement", script == "SELECT * FROM \"customers\"" && consistentRead, script)
        } else {
            check("dynamodb code: …and follows the cursor to the next statement", false, "\(String(describing: console.queryCodeRequest))")
        }
        console.editorSelection = NSRange(location: 0, length: (console.script as NSString).length)
        let both = console.queryCodeRequest.map { DynamoDBQueryCode.generate($0, profile: open.profile, language: .python) } ?? ""
        check("dynamodb code: a selection of two statements writes the first, and says so", both.contains("holds 2 statements") && !both.contains("customers"),
              both)
        console.script = "SELECT * FROM \"orders\".\"status-index\" WHERE status = 'SHIPPED'"
        console.editorSelection = NSRange(location: 0, length: 0)
        if case .partiQL(_, _, let consistentRead) = console.queryCodeRequest {
            check("dynamodb code: a global index's SELECT isn't read consistently, as Run wouldn't", !consistentRead)
        }
        console.script = "  -- nothing here\n"
        check("dynamodb code: with no statement there's nothing to write", console.queryCodeRequest == nil)

        // Show Query Code, and the language kept.
        console.script = "SELECT * FROM \"orders\" WHERE customerId = 'c-100'"
        console.editorSelection = NSRange(location: 0, length: 0)
        controller.workspace.selectedTabID = controller.workspace.tab(of: console)?.id
        controller.showQueryCode(nil)
        check("dynamodb code: Show Query Code opens the console's Query Code pane", console.pane == .queryCode, "\(console.pane)")
        settings.queryCodeLanguage = "go"
        check("dynamodb code: the language chosen is kept in Settings for next time", DynamoDBQueryCodePane.language(in: app.settings) == .go)
        settings.queryCodeLanguage = "cobol"
        check("dynamodb code: a language PuggleDB doesn't write starts from the first", DynamoDBQueryCodePane.language(in: app.settings) == .python)

        // Every language, without a secret.
        let profile = open.profile
        var leaks: [String] = []
        var unfinished: [String] = []
        for language in DynamoDBQueryCode.Language.allCases {
            guard let request = console.queryCodeRequest else { break }
            let code = DynamoDBQueryCode.generate(request, profile: profile, language: language)
            if code.contains(SampleDynamoDB.secretAccessKey) { leaks.append(language.displayName) }
            if !code.hasSuffix("\n") || !code.contains("c-100") || !code.contains(SampleDynamoDB.region) { unfinished.append(language.displayName) }
        }
        check("dynamodb code: every language writes the statement for the connection's region, and none holds the secret access key",
              leaks.isEmpty && unfinished.isEmpty, "leaks: \(leaks), unfinished: \(unfinished)")
        let python = console.queryCodeRequest.map { DynamoDBQueryCode.generate($0, profile: profile, language: .python) } ?? ""
        check("dynamodb code: the access key's ID is named, its secret left to AWS_SECRET_ACCESS_KEY",
              python.contains(SampleDynamoDB.accessKeyID) && python.contains("AWS_SECRET_ACCESS_KEY"), python)

        // A table tab's request, in a sheet.
        let saved = DynamoDBSavedRequest(tableName: "orders", indexName: "status-index", operation: .query, keyConditionExpression: "#s = :s",
                                         names: ["#s": "status"], values: "{\":s\": {\"S\": \"SHIPPED\"}}")
        DynamoDBQueryCodeSheet.show(saved, connection: open, settings: app.settings, over: controller.window)
        _ = await waitFor(3) { DynamoDBQueryCodeSheet.shown?.sheetParent === controller.window }
        let sheet = DynamoDBQueryCodeSheet.shown.flatMap { $0.sheetParent === controller.window ? $0 : nil }
        check("dynamodb code: a table tab's Query shows as code in a sheet over its window", sheet != nil && sheet?.title == "Query Code")
        if let sheet { controller.window?.endSheet(sheet) }
        let query = DynamoDBQueryCode.generate(.request(saved), profile: profile, language: .javascript)
        check("dynamodb code: …written as a Query of the index with its names and values, reading on with the last key",
              query.contains("new QueryCommand({") && query.contains("ExclusiveStartKey: next,") && query.contains("IndexName: \"status-index\"")
                  && query.contains("\":s\": { S: \"SHIPPED\" }") && query.contains("\"#s\": \"status\""), query)
    }
}
#endif
