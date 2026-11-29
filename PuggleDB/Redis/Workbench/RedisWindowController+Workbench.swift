import AppKit
import PuggleDBKit
import SwiftUI

/// The Redis window's Workbench commands (Workbench area). They're the commands Workbench and Search share, which the
/// window sends here when a Workbench tab is selected (`workspace.selectedTab?.workbench`): Run (⌘↩, Run Selection when
/// text is selected), Run All (⇧⌘↩), Stop (⌘.), Explain (⇧⌘E), Profile (⌥⇧⌘E), Show Query Code, Save Query… (⌘S),
/// Query History… (⌘Y), Raw Output, Group Results and Clear Results; and the Workbench's own: Comment or Uncomment Lines
/// (⌥⌘/, in the command editor a Workbench and Search's query page share), Run on Every Primary, and Clear CLI. New
/// Workbench is the window's own (`newConsole(_:)`).
extension RedisWindowController {
    var selectedWorkbench: RedisWorkbenchModel? { workspace.selectedTab?.workbench }

    /// The command editor in front: the selected Workbench's, or the selected Search tab's while its query page shows
    /// the editor (rather than the index list or the Query Library).
    var frontCommandEditor: RedisCommandTextView? {
        if let workbench = selectedWorkbench { return workbench.editor }
        guard let search = selectedSearch, search.page == .query, search.queryPane == .editor else { return nil }
        return search.query.editor
    }

    /// Whether a Workbench command can run now; nil for a command that isn't the Workbench's. The shared commands are
    /// asked about only while a Workbench tab is selected.
    func canPerformWorkbenchCommand(_ action: Selector) -> Bool? {
        let workbench = selectedWorkbench
        switch action {
        case #selector(runQuery(_:)), #selector(runScript(_:)):
            guard let workbench else { return false }
            return !workbench.isRunning && workbench.connection.session != nil
        case #selector(stopQuery(_:)):
            return workbench?.isRunning ?? false
        case #selector(explainQuery(_:)), #selector(explainAnalyze(_:)):
            guard let workbench else { return false }
            return !workbench.isRunning && workbench.connection.session != nil && workbench.canExplain
        case #selector(showQueryCode(_:)), #selector(saveQuery(_:)), #selector(showQueryHistory(_:)),
             #selector(toggleRawOutput(_:)), #selector(toggleGroupResults(_:)):
            return workbench != nil
        case #selector(toggleQueryBuilder(_:)):
            return workbench != nil && RedisWorkbenchModel.queryBuilderPanel != nil
        case #selector(clearResults(_:)):
            guard let workbench else { return false }
            return !workbench.cards.isEmpty && !workbench.isRunning
        case #selector(toggleComment(_:)):
            return workbench != nil || frontCommandEditor != nil
        case #selector(toggleRunOnEveryPrimary(_:)):
            return workbench?.connection.isCluster ?? false
        case #selector(clearCLI(_:)):
            return workspace.drawer.isShowing(.cli) && workspace.frontConnection.flatMap { workspace.drawer.cli.existingSession(for: $0) } != nil
        default:
            return nil
        }
    }

    /// Sets a Workbench item's title and checkmark, just before it shows: Run Selection when text is selected, Raw
    /// Output, Group Results and Run on Every Primary checked when they're on.
    func updateWorkbenchItem(_ menuItem: NSMenuItem) {
        let workbench = selectedWorkbench
        switch menuItem.action {
        case #selector(runQuery(_:)):
            if let workbench, workbench.editorSelection.length > 0 { menuItem.title = "Run Selection" }
        case #selector(toggleRawOutput(_:)):
            menuItem.state = workbench?.rawOutput == true ? .on : .off
        case #selector(toggleGroupResults(_:)):
            menuItem.state = workbench?.groupResults == true ? .on : .off
        case #selector(toggleRunOnEveryPrimary(_:)):
            menuItem.state = workbench?.runsOnEveryPrimary == true ? .on : .off
        case #selector(toggleQueryBuilder(_:)):
            menuItem.title = workbench?.showsQueryBuilder == true ? "Hide Visual Query Builder" : "Show Visual Query Builder"
        default:
            break
        }
    }

    /// Runs one of the shared commands (`RedisWindowController.queryCommands`) on the selected Workbench.
    func performWorkbenchCommand(_ action: Selector, sender: Any?) {
        guard let workbench = selectedWorkbench else { return }
        switch action {
        case #selector(runQuery(_:)): workbench.run(all: false)
        case #selector(runScript(_:)): workbench.run(all: true)
        case #selector(stopQuery(_:)): workbench.stop()
        case #selector(explainQuery(_:)): workbench.explain(profile: false)
        case #selector(explainAnalyze(_:)): workbench.explain(profile: true)
        case #selector(showQueryCode(_:)): RedisQueryCodeSheet.show(for: workbench, settings: app.settings, over: window)
        case #selector(saveQuery(_:)): saveWorkbenchQuery(workbench)
        case #selector(showQueryHistory(_:)): showWorkbenchHistory(workbench)
        case #selector(toggleQueryBuilder(_:)):
            guard RedisWorkbenchModel.queryBuilderPanel != nil else { return }
            workbench.showsQueryBuilder.toggle()
        case #selector(toggleRawOutput(_:)): workbench.rawOutput.toggle()
        case #selector(toggleGroupResults(_:)): workbench.groupResults.toggle()
        case #selector(clearResults(_:)): workbench.clearResults()
        default: break
        }
    }

    // MARK: The Workbench's own commands

    /// Query ▸ Comment or Uncomment Lines (⌥⌘/): `//` before the lines the selection touches in the command editor in
    /// front (a Workbench's, or Search's query editor), or taken off.
    @objc func toggleComment(_ sender: Any?) {
        frontCommandEditor?.toggleComment()
    }

    /// Query ▸ Run on Every Primary: in a cluster, commands about the whole server run on every primary.
    @objc func toggleRunOnEveryPrimary(_ sender: Any?) {
        selectedWorkbench?.runsOnEveryPrimary.toggle()
    }

    /// View ▸ Clear CLI (⌘K in the CLI): the CLI's output for the connection in front empties.
    @objc func clearCLI(_ sender: Any?) {
        guard let connection = workspace.frontConnection else { return }
        workspace.drawer.cli.existingSession(for: connection)?.clear()
    }

    // MARK: Saved queries and history

    /// Save Query… (⌘S): the editor's commands, with the connection and database (as "3") they run in.
    func saveWorkbenchQuery(_ workbench: RedisWorkbenchModel) {
        guard !workbench.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            tell("There’s nothing to save", "Type the commands to keep in the editor first.", over: window)
            return
        }
        SaveQuerySheet.show(body: .redis(workbench.script), target: workbench.target, existing: workbench.savedQueryID,
                            suggestedName: "db\(workbench.database) commands", queries: app.queries, over: window) { [weak self, weak workbench] id in
            guard let workbench else { return }
            workbench.savedQueryID = id
            self?.workspace.tab(of: workbench)?.savedQueryID = id
        }
    }

    /// Query History… (⌘Y): the Redis commands that ran on this database (or everywhere), in a sheet; click one to put
    /// it in the editor.
    func showWorkbenchHistory(_ workbench: RedisWorkbenchModel) {
        let closer = SheetCloser()
        let list = QueryHistoryList(queries: app.queries, kind: .redis, database: String(workbench.database), collection: nil, hostWindow: window) {
            [weak workbench] entry in
            if case .redis(let commands) = entry.body { workbench?.replaceScript(with: commands) }
            closer.close()
        }
        let host = NSHostingController(rootView: VStack(spacing: 0) {
            list
            Divider()
            HStack {
                Spacer()
                Button("Done") { closer.close() }.keyboardShortcut(.cancelAction)
            }
            .padding(10)
        }
        .frame(width: 520, height: 420))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "\(QueryBody.Kind.redis.displayName) History"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

// MARK: Query Code

/// Query ▸ Show Query Code: the commands in a Workbench's editor or in Search's query editor (the selected ones, when
/// there's a selection) as a program in one of eight languages, connecting with the connection's settings (the password
/// read from `REDIS_PASSWORD`, never written in; behind Sentinel, to the primary), with Copy and Save…. The language
/// chosen is remembered. Search's sheet is opened by `show(for:settings:over:)` in its own area.
enum RedisQueryCodeSheet {
    /// A Workbench's commands, in its database.
    @discardableResult
    static func show(for workbench: RedisWorkbenchModel, settings: AppSettings, over window: NSWindow?) -> RedisQueryCodeState {
        let selected = workbench.editorSelection.length > 0
        let script = RedisScript(selected ? workbench.source(of: workbench.commandsToRun) : workbench.script)
        return show(script, scope: selected ? "The selected commands" : "Every command in the editor", connection: workbench.connection,
                    database: workbench.database, settings: settings, over: window)
    }

    /// Commands as a program that connects as `connection` does, in `database`; `fileName` is Save…'s suggestion,
    /// without its extension.
    @discardableResult
    static func show(_ script: RedisScript, scope: String, connection: RedisOpenConnection, database: Int, settings: AppSettings,
                     fileName: String = "redis-commands", over window: NSWindow?) -> RedisQueryCodeState {
        let state = RedisQueryCodeState(script: script, profile: connection.profile, database: database, settings: settings, scope: scope,
                                        fileName: fileName)
        if let session = connection.session, connection.profile.deployment == .sentinel {
            Task {
                if case .sentinel(_, let primary, _, _) = await session.topology { state.node = primary }
            }
        }
        let closer = SheetCloser()
        let host = NSHostingController(rootView: RedisQueryCodeView(state: state) { closer.close() })
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Query Code"
        sheet.styleMask = [.titled, .closable, .resizable]
        closer.window = sheet
        state.window = sheet
        shownState = state
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        return state
    }

    /// The sheet on screen, for the self-test.
    private(set) static weak var shownState: RedisQueryCodeState?
}

/// The Query Code sheet's state: the commands, where they connect, and the language.
@Observable
final class RedisQueryCodeState {
    let script: RedisScript
    let profile: RedisProfile
    let database: Int
    let settings: AppSettings
    /// What the code holds, in words.
    let scope: String
    /// The name Save… suggests, without its extension.
    let fileName: String
    /// The server to connect to: the primary, behind Sentinel.
    var node: RedisNode?
    @ObservationIgnored weak var window: NSWindow?

    init(script: RedisScript, profile: RedisProfile, database: Int, settings: AppSettings, scope: String, fileName: String = "redis-commands") {
        self.script = script
        self.profile = profile
        self.database = database
        self.settings = settings
        self.scope = scope
        self.fileName = fileName
    }

    var language: RedisQueryCode.Language {
        get { settings.redisQueryCodeLanguage }
        set { settings.redisQueryCodeLanguage = newValue }
    }

    var code: String {
        RedisQueryCode.generate(script, profile: profile, database: database, node: node, language: language)
    }

    func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
    }

    /// Save…: the program in a file of the language's kind.
    func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName + "." + language.fileExtension
        panel.canCreateDirectories = true
        let code = code
        let write: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try code.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                tell("The code couldn’t be saved", error.localizedDescription, over: self?.window)
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: write) } else { write(panel.runModal()) }
    }
}

private struct RedisQueryCodeView: View {
    @Bindable var state: RedisQueryCodeState
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Language", selection: $state.language) {
                    ForEach(RedisQueryCode.Language.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("The language to write the commands in")
                Text(state.scope)
                    .font(.db(11.5))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(Theme.bar)
            Divider()
            if state.script.commands.isEmpty {
                EmptyStateView(symbol: "chevron.left.forwardslash.chevron.right", title: "No Commands",
                               message: "Query Code writes out the editor’s commands, or the selected ones. Type or select some first.")
            } else {
                PostgresCodeText(text: state.code)
            }
            Divider()
            HStack {
                Text("The program reads the password from the \(RedisQueryCode.passwordVariable) environment variable.")
                    .font(.db(11))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                Button("Copy") { state.copy() }.disabled(state.script.commands.isEmpty)
                Button("Save…") { state.save() }.disabled(state.script.commands.isEmpty)
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
            .padding(10)
        }
        .frame(minWidth: 640, minHeight: 440)
    }
}
