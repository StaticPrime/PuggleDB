#if DEBUG
import AppKit
import PuggleDBKit

/// The Console area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): what a console's session
/// reads about itself (its default schema, the options in effect), the batches the console's checks and screenshots run
/// (several result sets, an error on a later line, an error inside a procedure, counts, a cut value, a long result, a
/// failed transaction), and what Execute Procedure's EXEC returns.
nonisolated extension SampleSQLServerData {
    static var console: SampleSQLServerCanned {
        var canned = SampleSQLServerCanned()
        canned.runs = SampleSQLServerConsole.runs
        canned.respond = SampleSQLServerConsole.respond
        return canned
    }
}

/// The batches the sample console answers, by their text.
nonisolated enum SampleSQLServerConsole {
    /// Two result sets from one batch.
    static let twoResultsSQL = "SELECT Name, Price FROM dbo.Products WHERE InStock = 1;\nSELECT COUNT(*) AS Orders FROM dbo.Orders;"
    /// Two results, then an error on the batch's third line.
    static let errorOnLineThreeSQL = "SELECT 1 AS One\nSELECT 2 AS Two\nSELECT * FROM dbo.Nope"
    /// An error raised inside a procedure.
    static let procedureErrorSQL = "EXEC dbo.usp_PlaceOrder @CustomerID = 999, @ProductID = 1"
    /// A count without a result set.
    static let updateSQL = "UPDATE dbo.Products SET Price = 9.99 WHERE ProductID = 2"
    /// An error that dooms the transaction it's in.
    static let doomedSQL = "UPDATE dbo.Orders SET Total = -1 WHERE OrderID = 1"
    /// A row whose note was cut as it was read, and the statement that reads it whole again.
    static let cutValueSQL = "SELECT OrderID, Note FROM dbo.Orders WHERE OrderID = 2"
    static let wholeValueSQL = "SELECT Note FROM dbo.Orders WHERE OrderID = 2"
    /// 120 rows, for the cap on a result's rows.
    static let manyRowsSQL = "SELECT ViewID, Path FROM dbo.PageViews"
    /// What a script with a script variable sends once `$(ProductID)` is 2.
    static let variableSQL = "SELECT Name FROM dbo.Products WHERE ProductID = 2"
    /// A statement with an undeclared parameter.
    static let parameterSQL = "SELECT Name FROM dbo.Customers WHERE CustomerID = @id"
    /// PRINT, for a `GO 3`.
    static let tickSQL = "PRINT 'tick'"

    static var runs: [String: [RelationalEvent]] {
        let text = RelationalColumnType(name: "nvarchar(100)", category: .text)
        let money = RelationalColumnType(name: "money", category: .money)
        let int = RelationalColumnType(name: "int", category: .integer)
        let defaultOptions = 8 + 16 + 32 + 64 + 256 + 1024 + 4096
        return [
            "SELECT SCHEMA_NAME()": SampleSQLServerData.value("dbo", RelationalColumnType(name: "nvarchar(128)", category: .text)),
            SQLServerConsoleOptions.inEffectSQL: SampleSQLServerData.result(
                [RelationalColumn(name: "options", type: int), RelationalColumn(name: "lock_timeout", type: int), RelationalColumn(name: "text_size", type: int),
                 RelationalColumn(name: "transaction_isolation_level", type: RelationalColumnType(name: "smallint", category: .integer)),
                 RelationalColumn(name: "deadlock_priority", type: int)],
                [[String(defaultOptions), "-1", "2147483647", "2", "0"]]),
            "SET PARSEONLY ON": [], "SET PARSEONLY OFF": [], "SET NOEXEC ON": [], "SET NOEXEC OFF": [],
            twoResultsSQL: SampleSQLServerData.result([RelationalColumn(name: "Name", type: text), RelationalColumn(name: "Price", type: money)],
                                                      [["Pug Harness", "24.9900"], ["Squeaky Bone", "8.5000"], ["Treat Jar", "19.9900"], ["Raincoat", "40.0000"]])
                + SampleSQLServerData.result([RelationalColumn(name: "Orders", type: int)], [["5"]]),
            errorOnLineThreeSQL: SampleSQLServerData.result([RelationalColumn(name: "One", type: int)], [["1"]])
                + SampleSQLServerData.result([RelationalColumn(name: "Two", type: int)], [["2"]])
                + [.message(RelationalMessage(severity: .error, code: "208", number: 208, state: 1, level: 16, message: "Invalid object name 'dbo.Nope'.",
                                              line: 3, server: "PUGSHOP-SQL"))],
            procedureErrorSQL: [.message(RelationalMessage(severity: .error, code: "50000", number: 50_000, state: 1, level: 16,
                                                          message: "There’s no customer 999.", line: 4, procedure: "dbo.usp_PlaceOrder", server: "PUGSHOP-SQL")),
                                .returnStatus(-6)],
            updateSQL: [.rowsAffected(1, summary: "(1 row affected)")],
            doomedSQL: [.message(RelationalMessage(severity: .error, code: "547", number: 547, state: 0, level: 16,
                                                  message: "The UPDATE statement conflicted with the CHECK constraint \"CK_Orders_Total\". The conflict occurred in database \"pugshop\", table \"dbo.Orders\", column 'Total'.",
                                                  line: 1, server: "PUGSHOP-SQL")),
                        .transactionStatus(.failed)],
            cutValueSQL: [.columns([RelationalColumn(name: "OrderID", type: int), RelationalColumn(name: "Note", type: RelationalColumnType(name: "nvarchar(max)", category: .text))]),
                          .rows(RelationalRowBatch(rows: [["2", "Leave it wi"]], truncatedCells: [RelationalCellIndex(row: 0, column: 1)])),
                          .resultEnded(rowCount: 1, summary: "(1 row affected)")],
            wholeValueSQL: SampleSQLServerData.value("Leave it with the neighbor.", RelationalColumnType(name: "nvarchar(max)", category: .text)),
            manyRowsSQL: SampleSQLServerData.result([RelationalColumn(name: "ViewID", type: RelationalColumnType(name: "bigint", category: .integer)),
                                                     RelationalColumn(name: "Path", type: RelationalColumnType(name: "nvarchar(400)", category: .text))],
                                                    (1...120).map { [String($0), "/products/\($0 % 5 + 1)"] }),
            variableSQL: SampleSQLServerData.result([RelationalColumn(name: "Name", type: text)], [["Squeaky Bone"]]),
            parameterSQL: SampleSQLServerData.result([RelationalColumn(name: "Name", type: text)], [["Sam Ortiz"]]),
            tickSQL: [.message(RelationalMessage(severity: .info, number: 0, state: 1, level: 0, message: "tick"))],
        ]
    }

    /// Answers what the runs can't: where a cut value's columns come from (by the batch the console asks about), and
    /// the EXEC Execute Procedure writes.
    static let respond: @Sendable (SampleSQLServerRequest) -> [RelationalEvent]? = { request in
        if request.key == SampleSQLServerData.key(SQLServerConsoleOptions.describeFirstResultSQL) {
            guard request.parameters.first?.value.map(SampleSQLServerData.key) == SampleSQLServerData.key(cutValueSQL) else {
                return SampleSQLServerData.result([], [])
            }
            let text = RelationalColumnType(name: "nvarchar(128)", category: .text)
            let columns = ["column_ordinal", "name", "source_database", "source_schema", "source_table", "source_column"]
                .map { RelationalColumn(name: $0, type: text) }
            return SampleSQLServerData.result(columns, [["1", "OrderID", "pugshop", "dbo", "Orders", "OrderID"], ["2", "Note", "pugshop", "dbo", "Orders", "Note"]])
        }
        if request.key.contains("exec @return_value = [dbo].[usp_placeorder]") {
            return [.rowsAffected(1, summary: "(1 row affected)"),
                    .returnStatus(0)] + SampleSQLServerData.result([RelationalColumn(name: "Return Value", type: RelationalColumnType(name: "int", category: .integer))], [["0"]])
        }
        return nil
    }
}

/// The sample's dialect has SQL Server's console, its procedures' parameters read from its canned routines.
nonisolated extension SampleSQLServerDialect: RelationalConsoleSupport {
    func readScript(_ script: String, range: NSRange?, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript {
        try base.readScript(script, range: range, options: options)
    }
    func readBatch(at location: Int, in script: String, options: RelationalConsoleScriptOptions) throws -> RelationalConsoleScript? {
        try base.readBatch(at: location, in: script, options: options)
    }
    var scriptCommandsName: String? { base.scriptCommandsName }
    func batchesAroundRun(options: [RelationalSessionOption], checkingSyntax: Bool) -> (before: [String], after: [String]) {
        base.batchesAroundRun(options: options, checkingSyntax: checkingSyntax)
    }
    func mustRunOutsideTransaction(_ batch: String) -> Bool { base.mustRunOutsideTransaction(batch) }
    var serverReportsTransactionStatus: Bool { base.serverReportsTransactionStatus }
    func readOnlyRefusal(forBatch batch: String) -> (message: String, range: NSRange)? { base.readOnlyRefusal(forBatch: batch) }
    func describe(_ message: RelationalMessage, place: RelationalConsoleMessagePlace) -> (header: String?, text: String)? {
        base.describe(message, place: place)
    }
    func processID(of connection: any RelationalConnection) -> Int? { base.processID(of: connection) }
    func useDatabaseStatement(_ database: String, server: (any RelationalSession)?) -> String? { base.useDatabaseStatement(database, server: server) }
    func defaultSchemas(on connection: any RelationalConnection) async -> [String] { await base.defaultSchemas(on: connection) }
    func clientCounters(of connection: any RelationalConnection) async -> RelationalClientCounters? { await base.clientCounters(of: connection) }
    func columnOrigins(ofFirstResultOf batch: String, on connection: any RelationalConnection) async -> [RelationalColumnOrigin?]? {
        await base.columnOrigins(ofFirstResultOf: batch, on: connection)
    }
    @MainActor func connectionFailure(_ error: any Error) -> String { base.connectionFailure(error) }
    @MainActor func consolePreferences(in settings: AppSettings) -> RelationalConsolePreferences { base.consolePreferences(in: settings) }
    @MainActor func keepQueryCodeLanguage(_ language: String, in settings: AppSettings) { base.keepQueryCodeLanguage(language, in: settings) }
    func applySessionOptions(_ options: [RelationalSessionOption], on connection: any RelationalConnection) async throws {
        try await base.applySessionOptions(options, on: connection)
    }
    func sessionOptionsInEffect(on connection: any RelationalConnection) async throws -> [String: RelationalSessionOption.Value] {
        try await base.sessionOptionsInEffect(on: connection)
    }
    @MainActor func editSessionOptions(_ options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value],
                                       over window: NSWindow?) async -> [RelationalSessionOption]? {
        await base.editSessionOptions(options, inEffect: inEffect, over: window)
    }
    func signatureHelp(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> RelationalSignatureHelp? {
        base.signatureHelp(in: text, cursor: cursor, catalog: catalog)
    }
    func templateParameters(in text: String) -> [RelationalTemplateParameter] { base.templateParameters(in: text) }
    func fillingTemplate(_ text: String, values: [String: String]) -> String { base.fillingTemplate(text, values: values) }
    func templates(for session: (any RelationalSession)?) -> [RelationalConsoleTemplate] { base.templates(for: session) }
    var snippets: [RelationalConsoleSnippet] { base.snippets }
    func expand(_ snippet: RelationalConsoleSnippet, selection: String, indentation: String) -> RelationalSnippetExpansion {
        base.expand(snippet, selection: selection, indentation: indentation)
    }

    /// The canned routine's parameters, from its arguments as the catalog writes them (`@Quantity int = 1`).
    func procedureParameters(of routine: RelationalRoutine, session: any RelationalSession) async throws -> [RelationalProcedureParameter] {
        routine.arguments.split(separator: ",").map { part in
            let text = part.trimmingCharacters(in: .whitespaces)
            let pieces = text.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            let declaration = pieces[0].split(separator: " ", maxSplits: 1).map(String.init)
            let type = declaration.count > 1 ? declaration[1].replacingOccurrences(of: " OUTPUT", with: "") : "sql_variant"
            return RelationalProcedureParameter(name: declaration[0], typeName: type, isOutput: text.uppercased().contains(" OUTPUT"),
                                                hasDefault: pieces.count > 1, defaultValue: pieces.count > 1 ? pieces[1] : nil,
                                                acceptsEmptyValue: SQLServerConsoleScripts.acceptsEmptyValue(type))
        }
    }

    func executeScript(for routine: RelationalRoutine, parameters: [RelationalProcedureParameter], arguments: [String: RelationalProcedureArgument]) -> String {
        base.executeScript(for: routine, parameters: parameters, arguments: arguments)
    }
    func queryBody(_ text: String) -> QueryBody { base.queryBody(text) }
    var queryBodyKind: QueryBody.Kind { base.queryBodyKind }
    func scriptText(of body: QueryBody) -> String? { base.scriptText(of: body) }
    var queryCodeLanguages: [RelationalCodeLanguage] { base.queryCodeLanguages }
    func queryCode(sql: String, parameters: [RelationalParameter], connection: SavedConnection, database: String, language: String) -> String? {
        base.queryCode(sql: sql, parameters: parameters, connection: connection, database: database, language: language)
    }
}
#endif
