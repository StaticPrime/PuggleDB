import AppKit
import PuggleDBKit
import SwiftUI

/// The main window's commands for the shell, the aggregation editor, saved queries and the query history. They act
/// on what the connection tree has selected, or the selected tab.
extension MainWindowController {
    var selectedAggregation: AggregationTabModel? { app.workspace.selectedTab?.aggregation }
    var selectedShell: ShellTabModel? { app.workspace.selectedTab?.shell }
    var selectedSQL: SQLTabModel? { app.workspace.selectedTab?.sql }

    /// The collection a new aggregation editor opens on: the tree's selected collection, else the selected tab's.
    private var toolNamespace: CollectionNamespace? {
        app.workspace.treeSelection?.namespace ?? app.workspace.selectedTab?.namespace
    }

    /// The database a new shell opens on: the tree's selection's, else the selected tab's, else the connection's
    /// default database.
    private var toolDatabase: String? {
        let workspace = app.workspace
        if let database = workspace.treeSelection?.database { return database }
        if let tab = workspace.selectedTab { return tab.namespace?.database ?? tab.shell?.database }
        return selectedConnection?.profile.defaultDatabase
    }

    /// Whether a tool command is possible now, or nil for other commands.
    func canPerformToolCommand(_ action: Selector) -> Bool? {
        let tab = app.workspace.selectedTab
        switch action {
        case #selector(openShell(_:)), #selector(openSQL(_:)):
            return selectedConnection?.session != nil
        case #selector(openAggregationEditor(_:)):
            return toolNamespace != nil && selectedConnection?.session != nil
        case #selector(saveQuery(_:)), #selector(showQueryHistory(_:)):
            return tab?.collection != nil || tab?.aggregation != nil || tab?.shell != nil || tab?.sql != nil
        case #selector(runScript(_:)):
            return selectedShell.map { !$0.isRunning } ?? false
        case #selector(openQueryInAggregationEditor(_:)):
            return selectedCollection != nil
        case #selector(showQueryCode(_:)):
            return selectedCollection != nil || selectedAggregation != nil
        default:
            return nil
        }
    }

    // MARK: Opening

    @objc func openShell(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        app.workspace.openShell(in: connection, database: toolDatabase ?? "test")
    }

    /// Opens a SQL tab on the selected database, with a SELECT of the selected collection when there is one.
    @objc func openSQL(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        let script = toolNamespace.map { SQLQuery.selectAll(from: $0.collection) } ?? ""
        let model = app.workspace.openSQL(in: connection, database: toolDatabase ?? "test", script: script)
        if !script.isEmpty { model?.runStatement(selection: NSRange(location: 0, length: 0)) }
    }

    @objc func openAggregationEditor(_ sender: Any?) {
        guard let connection = selectedConnection, let namespace = toolNamespace else { return }
        app.workspace.openAggregation(namespace, in: connection)
    }

    /// Opens the collection tab's find in the aggregation editor, as stages.
    @objc func openQueryInAggregationEditor(_ sender: Any?) {
        guard let model = selectedCollection else { return }
        switch model.query.querySpec() {
        case .success(let spec):
            app.workspace.openAggregation(model.namespace, in: model.connection, query: AggregationQuery(find: spec))
        case .failure:
            alert("The query doesn’t read.", "Fix the mistake in the query bar first.")
        }
    }

    @objc func showQueryCode(_ sender: Any?) {
        if let model = selectedCollection { model.lowerTab = .queryCode }
        if let model = selectedAggregation { model.lowerPane = .queryCode }
    }

    // MARK: Saved queries and history

    @objc func saveQuery(_ sender: Any?) {
        guard let tab = app.workspace.selectedTab else { return }
        switch tab.kind {
        case .collection(let model):
            SaveQuerySheet.show(body: .find(model.query), target: model.target, existing: model.savedQueryID,
                                suggestedName: model.namespace.collection, queries: app.queries, over: window) { id in model.savedQueryID = id }
        case .aggregation(let model):
            SaveQuerySheet.show(body: .aggregation(model.query), target: model.target, existing: model.savedQueryID,
                                suggestedName: "\(model.namespace.collection) aggregation", queries: app.queries, over: window) { id in model.markSaved(as: id) }
        case .shell(let model):
            SaveQuerySheet.show(body: .script(model.script), target: model.target, existing: model.savedQueryID,
                                suggestedName: "\(model.database) script", queries: app.queries, over: window) { id in model.markSaved(as: id) }
        case .sql(let model):
            SaveQuerySheet.show(body: .sql(model.script), target: model.target, existing: model.savedQueryID,
                                suggestedName: model.translation.map { "\($0.collection) SQL" } ?? "SQL query", queries: app.queries, over: window) { id in
                model.markSaved(as: id)
            }
        default:
            break
        }
    }

    @objc func showSavedQueries(_ sender: Any?) {
        QueryManagerWindowController.show(app)
    }

    /// The selected tab's history, in a sheet: click an entry to load it into the tab.
    @objc func showQueryHistory(_ sender: Any?) {
        guard let tab = app.workspace.selectedTab else { return }
        let closer = SheetCloser()
        let kind: QueryBody.Kind
        switch tab.kind {
        case .collection: kind = .find
        case .aggregation: kind = .aggregation
        case .shell: kind = .script
        case .sql: kind = .sql
        default: return
        }
        let list = QueryHistoryList(queries: app.queries, kind: kind, database: tab.namespace?.database, collection: tab.namespace?.collection,
                                    hostWindow: window) { entry in
            switch (tab.kind, entry.body) {
            case (.collection(let model), .find(let query)):
                model.query = query
                model.run()
            case (.aggregation(let model), .aggregation(let query)):
                model.query = query
                model.selectedStageID = query.stages.first?.id
            case (.shell(let model), .script(let script)):
                model.script = script
            case (.sql(let model), .sql(let sql)):
                model.script = sql
            default:
                break
            }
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
        sheet.title = "\(kind.displayName) History"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    // MARK: Running

    @objc func runScript(_ sender: Any?) {
        selectedShell?.runScript()
    }
}
