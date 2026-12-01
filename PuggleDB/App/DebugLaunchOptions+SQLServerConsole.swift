#if DEBUG
import AppKit
import PuggleDBKit

/// The Console area's launch options for SQL Server windows: `-DBSQLServerConsole…` options that set up a console for a
/// screenshot. They run after `-DBConnect` has connected the window's first sample connection (`connectSampleSQLServer`),
/// with the database `-DBSQLServerDatabase` names (else the connection's own):
///
/// - `-DBSQLServerConsole 'SQL'`: a console with that script (`\n` for new lines); `sample` for a script that shows
///   most of what a console does (several result sets, an error, PRINT, a count, `GO 2`);
/// - `-DBSQLServerConsoleCursor 40` puts the caret there (a UTF-16 offset); `-DBSQLServerConsoleSelect 10,25` selects;
/// - `-DBSQLServerConsoleLayout text`: Results as Text; `-DBSQLServerConsoleManual YES`: auto-commit off;
///   `-DBSQLServerConsoleCap 50`: a result keeps 50 rows before asking; `-DBSQLServerConsoleParameters '@id=2;@x=NULL'`
///   answers the parameters sheet;
/// - `-DBSQLServerConsoleRun statement|batch|all|check`: runs (`-DBSQLServerConsoleStatistics YES` turns on Client
///   Statistics first and runs twice);
/// - `-DBSQLServerConsoleExplain estimated|actual`: the plan of the statement at the caret;
/// - `-DBSQLServerConsolePane messages|result|result2|text|plan|statistics|code`: the pane in front at the end;
/// - `-DBSQLServerConsoleSheet options|values|snippet|template|procedure|variables`: opens that sheet;
/// - `-DBSQLServerConsoleComplete YES`: completions at the caret; `-DBSQLServerConsoleHideResults YES` hides the panes.
extension DebugLaunchOptions {
    static func applySQLServerConsoleOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        guard var script = rawArgument("DBSQLServerConsole") else { return }
        if script == "sample" { script = sampleConsoleScript } else { script = script.replacingOccurrences(of: "\\n", with: "\n") }
        let workspace = controller.workspace
        let console = workspace.openConsole(in: connection, database: database, script: script)
        for _ in 0..<100 where console.connectionState != .ready { try? await Task.sleep(for: .milliseconds(40)) }
        if defaults.string(forKey: "DBSQLServerConsoleLayout") == "text" { console.setLayout(.text) }
        if defaults.bool(forKey: "DBSQLServerConsoleManual") { console.setAutoCommit(false) }
        if let cap = Int(defaults.string(forKey: "DBSQLServerConsoleCap") ?? "") { console.rowCapOverride = cap }
        if let answers = rawArgument("DBSQLServerConsoleParameters") {
            var values: [String: String?] = [:]
            for pair in answers.split(separator: ";") {
                let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard let key = parts.first else { continue }
                values[key] = parts.count > 1 ? (parts[1] == "NULL" ? nil : parts[1]) : ""
            }
            console.parameterPrompt = { _, _ in values }
        }
        try? await Task.sleep(for: .milliseconds(120))
        placeConsoleCaret(console)
        if defaults.bool(forKey: "DBSQLServerConsoleStatistics") {
            console.toggleClientStatistics()
            await runConsole(console, defaults.string(forKey: "DBSQLServerConsoleRun"))
        }
        await runConsole(console, defaults.string(forKey: "DBSQLServerConsoleRun"))
        if let explain = defaults.string(forKey: "DBSQLServerConsoleExplain") {
            console.explain(analyze: explain == "actual")
            await waitWhileBusy(console)
        }
        switch defaults.string(forKey: "DBSQLServerConsolePane") {
        case "messages": console.pane = .messages
        case "result": if let first = console.results.first { console.pane = .result(first.id) }
        case "result2": if console.results.count > 1 { console.pane = .result(console.results[1].id) }
        case "text": console.setLayout(.text)
        case "plan": console.pane = .plan
        case "statistics": console.pane = .statistics
        case "code": console.pane = .queryCode
        default: break
        }
        if defaults.bool(forKey: "DBSQLServerConsoleHideResults") { console.showsResults = false }
        try? await Task.sleep(for: .milliseconds(150))
        if defaults.bool(forKey: "DBSQLServerConsoleComplete"), let editor = console.editor {
            editor.window?.makeFirstResponder(editor)
            editor.complete(nil)
        }
        switch defaults.string(forKey: "DBSQLServerConsoleSheet") {
        case "options": console.showSessionOptions()
        case "values": console.specifyTemplateValues()
        case "snippet": console.chooseSnippet()
        case "template": controller.newConsoleFromTemplate(nil)
        case "variables": console.runAll()
        case "procedure":
            if let routine = SampleSQLServerData.merged.routines.first(where: { $0.kind == .procedure }) {
                workspace.treeSelection = .node(connection.id, RelationalExplorerNode(id: "db:\(routine.database)/routine:\(routine.schema).\(routine.name)",
                                                                                      kind: "procedure", title: "\(routine.schema).\(routine.name)",
                                                                                      symbol: "gearshape", database: routine.database, target: .routine(routine)))
                controller.executeProcedure(nil)
            }
        default:
            break
        }
    }

    /// A script that shows most of what a console does.
    static let sampleConsoleScript = """
        \(SampleSQLServerConsole.twoResultsSQL)
        GO
        \(SampleSQLServerConsole.updateSQL)
        GO
        \(SampleSQLServerConsole.errorOnLineThreeSQL)
        GO
        \(SampleSQLServerConsole.tickSQL)
        GO 2
        """

    private static func placeConsoleCaret(_ console: RelationalConsoleModel) {
        let length = (console.script as NSString).length
        if let range = defaults.string(forKey: "DBSQLServerConsoleSelect")?.split(separator: ",").compactMap({ Int($0) }), range.count == 2 {
            let start = min(range[0], length)
            console.editorSelection = NSRange(location: start, length: max(0, min(range[1], length - start)))
        } else if let offset = Int(defaults.string(forKey: "DBSQLServerConsoleCursor") ?? "") {
            console.editorSelection = NSRange(location: min(offset, length), length: 0)
        } else {
            return
        }
        console.editor?.setSelectedRange(console.editorSelection)
    }

    private static func runConsole(_ console: RelationalConsoleModel, _ how: String?) async {
        switch how {
        case "statement": console.runAtCursor()
        case "batch": console.runBatchAtCursor()
        case "all": console.runAll()
        case "check": console.checkSyntax()
        default: return
        }
        await waitWhileBusy(console)
    }

    private static func waitWhileBusy(_ console: RelationalConsoleModel) async {
        try? await Task.sleep(for: .milliseconds(60))
        for _ in 0..<200 where console.isBusy && console.fetchPause == nil { try? await Task.sleep(for: .milliseconds(25)) }
    }
}
#endif
