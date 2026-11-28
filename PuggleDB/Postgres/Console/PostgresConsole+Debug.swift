#if DEBUG
import AppKit
import PuggleDBKit

/// Launch arguments that set up a console for screenshots, with `-DBWindowKind postgresql -DBConnect 1` (and
/// `-DBLivePostgres YES` for a real server):
///
/// - `-DBConsole 'SQL'`: a console on the connection's database with that script (`\n` for new lines).
/// - `-DBConsoleCursor 40`: the caret there (a UTF-16 offset); `-DBConsoleSelect 10,25` selects a range instead.
/// - `-DBConsoleManual YES`: auto-commit off.
/// - `-DBConsoleRun statement|all`: Run or Run All; `-DBConsoleThenRun statement|all` runs again once that's done
///   (after `-DBConsoleThenCursor`).
/// - `-DBConsoleExplain plain|analyze`: Explain after that.
/// - `-DBConsoleParameters '$1=5;:status=paid'`: answers the parameters sheet (`ask` shows it instead).
/// - `-DBConsolePane output|plan|code|result`: the pane to show at the end; `-DBConsoleJSON YES` shows the plan's JSON.
/// - `-DBConsoleComplete YES`: shows completions at the caret.
/// - `-DBConsoleClose YES`: asks to close the tab (its transaction, if open, asks first); `window` closes the window.
enum PostgresConsoleDebug {
    static var isRequested: Bool { DebugLaunchOptions.rawArgument("DBConsole") != nil }

    static func setUp(_ controller: PostgresWindowController, connectionID: ConnectionProfile.ID) async {
        let defaults = UserDefaults.standard
        let workspace = controller.workspace
        guard let script = DebugLaunchOptions.rawArgument("DBConsole") else { return }
        for _ in 0..<100 where workspace.connection(connectionID)?.session == nil { try? await Task.sleep(for: .milliseconds(40)) }
        guard let connection = workspace.connection(connectionID) else { return }
        let tab = workspace.openConsole(in: connection, database: connection.profile.initialDatabase, script: script.replacingOccurrences(of: "\\n", with: "\n"))
        guard let console = tab.console else { return }
        for _ in 0..<100 where console.connectionState == .connecting { try? await Task.sleep(for: .milliseconds(40)) }
        if let answers = DebugLaunchOptions.rawArgument("DBConsoleParameters"), answers != "ask" {
            var values: [String: String?] = [:]
            for pair in answers.split(separator: ";") {
                let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard let key = parts.first else { continue }
                values[key] = parts.count > 1 ? (parts[1] == "NULL" ? nil : parts[1]) : ""
            }
            console.parameterPrompt = { _, _ in values }
        }
        placeCaret(console, cursor: "DBConsoleCursor", select: "DBConsoleSelect")
        if defaults.bool(forKey: "DBConsoleManual") { console.setAutoCommit(false) }
        await run(console, defaults.string(forKey: "DBConsoleRun"))
        if defaults.string(forKey: "DBConsoleThenRun") != nil {
            placeCaret(console, cursor: "DBConsoleThenCursor", select: "DBConsoleThenSelect")
            await run(console, defaults.string(forKey: "DBConsoleThenRun"))
        }
        if let explain = defaults.string(forKey: "DBConsoleExplain") {
            console.explain(analyze: explain == "analyze")
            await waitWhileBusy(console)
        }
        switch defaults.string(forKey: "DBConsolePane") {
        case "output": console.pane = .output
        case "plan": console.pane = .plan
        case "code": console.pane = .queryCode
        case "result": if let first = console.results.first { console.pane = .result(first.id) }
        default: break
        }
        try? await Task.sleep(for: .milliseconds(200))
        if defaults.bool(forKey: "DBConsoleComplete"), let editor = console.editor {
            editor.window?.makeFirstResponder(editor)
            editor.complete(nil)
        }
        switch defaults.string(forKey: "DBConsoleClose") {
        case "window": controller.window?.performClose(nil)
        case let close? where ["yes", "1", "true"].contains(close.lowercased()): workspace.closeTab(tab.id)
        default: break
        }
        controller.window?.toolbar?.validateVisibleItems()
    }

    private static func placeCaret(_ console: PostgresConsoleModel, cursor: String, select: String) {
        let length = (console.script as NSString).length
        if let range = UserDefaults.standard.string(forKey: select)?.split(separator: ",").compactMap({ Int($0) }), range.count == 2 {
            console.editorSelection = NSRange(location: min(range[0], length), length: max(0, min(range[1], length - min(range[0], length))))
        } else if let offset = Int(UserDefaults.standard.string(forKey: cursor) ?? "") {
            console.editorSelection = NSRange(location: min(offset, length), length: 0)
        } else {
            return
        }
        console.editor?.setSelectedRange(console.editorSelection)
    }

    private static func run(_ console: PostgresConsoleModel, _ how: String?) async {
        switch how {
        case "all": console.runAll()
        case "statement": console.runAtCursor()
        default: return
        }
        await waitWhileBusy(console)
    }

    private static func waitWhileBusy(_ console: PostgresConsoleModel) async {
        try? await Task.sleep(for: .milliseconds(50))
        for _ in 0..<400 where console.isBusy { try? await Task.sleep(for: .milliseconds(25)) }
    }
}
#endif
