import AppKit
import PuggleDBKit
import SwiftUI

/// The Redis window's Search commands (Search area): Connection ▸ Search Indexes (⇧⌘F, the toolbar's Search) and New
/// Search Index…, and the commands Workbench and Search share, which the window sends here when a Search tab is
/// selected (`workspace.selectedTab?.search`): Run (⌘↩), Run All (⇧⌘↩), Stop, Explain (⇧⌘E), Profile (⌥⇧⌘E), Show Query
/// Code, Save Query… (⌘S), Query History… (⌘Y), the Visual Query Builder (⌘B), Raw Output and Clear Results. Search
/// tabs open with `workspace.openSearch(in:database:)`, always on database 0, the only one indexes live in.
extension RedisWindowController {
    /// The selected tab's Search, if it's a Search tab.
    var selectedSearch: RedisSearchModel? { workspace.selectedTab?.search }

    /// Whether a Search command can run now; nil for a command that isn't Search's. Asked about the shared commands only
    /// while a Search tab is selected; until it answers, they're disabled.
    func canPerformSearchCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showSearchIndexes(_:)):
            guard let connection = selectedConnection, connection.session != nil else { return false }
            return connection.capabilities.search
        case #selector(newSearchIndex(_:)):
            guard let connection = selectedConnection, connection.session != nil else { return false }
            return connection.capabilities.search && !connection.isReadOnly
        default:
            break
        }
        guard Self.queryCommands.contains(action), let search = selectedSearch else { return nil }
        return search.canPerform(action)
    }

    /// Sets a Search item's title and checkmark, just before it shows (Run Selection, Show or Hide Visual Query Builder,
    /// Raw Output). The title starts as the menu bar's; set the state each time.
    func updateSearchItem(_ menuItem: NSMenuItem) {
        guard let search = selectedSearch else { return }
        switch menuItem.action {
        case #selector(toggleQueryBuilder(_:)):
            menuItem.title = search.showsBuilder ? "Hide Visual Query Builder" : "Show Visual Query Builder"
        case #selector(runQuery(_:)):
            if search.page == .query, search.query.editorSelection.length > 0 { menuItem.title = "Run Selection" }
        case #selector(toggleRawOutput(_:)):
            menuItem.state = search.query.rawOutput ? .on : .off
        default:
            break
        }
    }

    /// Runs one of the shared commands (`RedisWindowController.queryCommands`) on the selected Search tab.
    func performSearchCommand(_ action: Selector, sender: Any?) {
        guard let search = selectedSearch, search.canPerform(action) else { return }
        switch action {
        case #selector(runQuery(_:)): search.query.runSelection()
        case #selector(runScript(_:)): search.query.runAll()
        case #selector(stopQuery(_:)): search.query.stop()
        case #selector(explainQuery(_:)): search.query.explain()
        case #selector(explainAnalyze(_:)): search.query.profile()
        case #selector(toggleQueryBuilder(_:)): search.toggleBuilder()
        case #selector(saveQuery(_:)): saveSearch(of: search)
        case #selector(showQueryHistory(_:)): showSearchHistory(of: search)
        case #selector(showQueryCode(_:)): showSearchQueryCode(of: search)
        case #selector(toggleRawOutput(_:)): search.query.rawOutput.toggle()
        case #selector(clearResults(_:)): search.query.clearResults()
        default: break
        }
    }

    /// Connection ▸ Search Indexes (⇧⌘F): database 0's Search, on the index the explorer has selected if it has one.
    @objc func showSearchIndexes(_ sender: Any?) {
        guard let connection = selectedConnection, connection.session != nil, connection.capabilities.search else { return }
        let search = workspace.openSearch(in: connection, database: RedisIndexes.database)
        if let index = workspace.treeSelection?.indexName, workspace.treeSelection?.connectionID == connection.id {
            search.show(index: index)
        } else {
            search.showIndexList()
        }
    }

    /// Connection ▸ New Search Index…: database 0's Search, with the new index's sheet open on keys.
    @objc func newSearchIndex(_ sender: Any?) {
        guard let connection = selectedConnection, connection.session != nil, connection.capabilities.search else { return }
        let search = workspace.openSearch(in: connection, database: RedisIndexes.database)
        search.showIndexList()
        RedisSearchWizard.show(.fromKeys, for: search, app: app)
    }

    // MARK: Saving and the history

    /// Save Query… (⌘S): the builder's search (with its state, so it reopens in the builder) while the builder is showing,
    /// else the editor's commands, as a saved search on the index.
    func saveSearch(of search: RedisSearchModel) {
        guard let index = search.selectedIndex else { return }
        let saved: RedisSavedSearch
        if search.showsBuilder, !search.builder.builder.isEmpty, let built = try? search.builder.builder.savedSearch() {
            saved = built
        } else {
            saved = RedisSavedSearch(index: index, command: search.query.script.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let existing = search.savedQueryID.flatMap { id in app.queries.library[id] }.flatMap { query -> UUID? in
            if case .redisSearch(let old) = query.body, old.index == index { return query.id }
            return nil
        }
        SaveQuerySheet.show(body: .redisSearch(saved), target: search.target(for: index), existing: existing, suggestedName: "\(index) search",
                            queries: app.queries, over: window) { [weak search] id in
            search?.savedQueryID = id
            if let search, let tab = search.connection.workspace?.tab(of: search) { tab.savedQueryID = id }
        }
    }

    /// Query History… (⌘Y): the searches that ran on the index, in a sheet; click one to put it back.
    func showSearchHistory(of search: RedisSearchModel) {
        let closer = SheetCloser()
        let list = QueryHistoryList(queries: app.queries, kind: .redisSearch, database: String(RedisIndexes.database), collection: search.selectedIndex,
                                    hostWindow: window) { [weak search] entry in
            search?.openHistoryEntry(entry)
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
        })
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "\(QueryBody.Kind.redisSearch.displayName) History"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    /// Show Query Code: the query editor's commands (the selected ones, when there's a selection) as a program, in the
    /// sheet the Workbench uses.
    func showSearchQueryCode(of search: RedisSearchModel) {
        RedisQueryCodeSheet.show(for: search, settings: app.settings, over: window)
    }
}

extension RedisQueryCodeSheet {
    /// Search's commands: those in the query editor (the selected ones, when there's a selection), in database 0, where
    /// indexes live.
    @discardableResult
    static func show(for search: RedisSearchModel, settings: AppSettings, over window: NSWindow?) -> RedisQueryCodeState {
        let query = search.query
        let selected = query.editorSelection.length > 0
        let commands = selected ? query.parsed.commands(in: query.editorSelection) : []
        let script = selected ? RedisScript(RedisWorkbenchModel.source(of: commands, in: query.script)) : query.parsed
        return show(script, scope: selected ? "The selected commands" : "Every command in the editor", connection: search.connection,
                    database: RedisIndexes.database, settings: settings, fileName: "redis-search", over: window)
    }
}
