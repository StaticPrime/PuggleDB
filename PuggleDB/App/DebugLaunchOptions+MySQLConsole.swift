#if DEBUG
import AppKit
import PuggleDBKit

/// The Console area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1 -DBMySQLTab console`), for
/// screenshots of a console's screens:
/// - `-DBMySQLConsoleScript text`: the console's script (else the sample SELECT);
/// - `-DBMySQLConsoleCaret YES`: the caret at the script's end, with Parameter Info for the call it's in;
/// - `-DBMySQLConsoleRun YES`: runs it (Run All);
/// - `-DBMySQLConsoleExplain estimated|actual`: shows its plan in the console;
/// - `-DBMySQLConsoleQueryCode YES`: shows Query Code;
/// - `-DBMySQLConsoleSessionSettings YES`: opens the Session Settings sheet.
extension DebugLaunchOptions {
    /// Sets up what the Console area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLConsoleOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {
        guard let console = controller.workspace.selectedTab?.console ?? controller.workspace.tabs.compactMap(\.console).first else { return }
        if let script = defaults.string(forKey: "DBMySQLConsoleScript") { console.script = script.replacingOccurrences(of: "\\n", with: "\n") }
        if defaults.bool(forKey: "DBMySQLConsoleCaret") {
            for _ in 0..<100 where console.editor?.string != console.script || console.isLoadingCompletions {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let end = NSRange(location: (console.script as NSString).length, length: 0)
            console.editor?.setSelectedRange(end)
            console.editorSelection = end
            console.scheduleSignatureHelp()
        }
        guard defaults.bool(forKey: "DBMySQLConsoleRun") || defaults.string(forKey: "DBMySQLConsoleExplain") != nil
            || defaults.bool(forKey: "DBMySQLConsoleQueryCode") || defaults.bool(forKey: "DBMySQLConsoleSessionSettings") else { return }
        for _ in 0..<200 where console.connectionState != .ready {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if defaults.bool(forKey: "DBMySQLConsoleRun") {
            console.runAll()
            for _ in 0..<200 where console.isBusy || console.activity == nil && console.messages.isEmpty {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        if let explain = defaults.string(forKey: "DBMySQLConsoleExplain") {
            console.explain(analyze: explain == "actual")
        }
        if defaults.bool(forKey: "DBMySQLConsoleQueryCode") { console.pane = .queryCode }
        if defaults.bool(forKey: "DBMySQLConsoleSessionSettings") { console.showSessionOptions() }
    }
}
#endif
