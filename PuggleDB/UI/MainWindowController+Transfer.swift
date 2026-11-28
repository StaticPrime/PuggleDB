import AppKit
import PuggleDBKit

/// The main window's commands that move documents: Import, Export, and copying, pasting and duplicating collections.
/// They act on what the connection tree has selected, or on the selected tab when the tabs have the keyboard.
extension MainWindowController {
    func canPerformTransferCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(exportDocuments(_:)):
            return exportSource() != nil
        case #selector(importDocuments(_:)):
            return selectedConnection.map { $0.session != nil && !$0.isReadOnly } ?? false
        case #selector(copyCollections(_:)):
            return collectionsToCopy() != nil
        case #selector(pasteCollections(_:)):
            guard CollectionClipboard.read() != nil, let selection = app.workspace.treeSelection,
                  let connection = app.workspace.connection(selection.connectionID) else { return false }
            return connection.session != nil && !connection.isReadOnly
        case #selector(duplicateCollection(_:)):
            guard let selection = app.workspace.treeSelection, let namespace = selection.namespace,
                  let connection = app.workspace.connection(selection.connectionID) else { return false }
            return connection.session != nil && !connection.isReadOnly && !namespace.collection.hasPrefix("system.")
        case #selector(showOperations(_:)):
            return true
        default:
            return nil
        }
    }

    // MARK: Export

    /// What Export works on: the selected tab's results when the tabs have the keyboard (or nothing's selected in the
    /// tree), else the tree's collection or database.
    func exportSource(preferringTab: Bool = false) -> (choices: [ExportSheetState.SourceChoice], name: String, connection: OpenConnection)? {
        let workspace = app.workspace
        if preferringTab || isContentFocused || workspace.treeSelection == nil, let tab = workspace.selectedTab,
           let source = tabExportChoices(tab) {
            return source
        }
        guard let selection = workspace.treeSelection, let connection = workspace.connection(selection.connectionID), connection.session != nil else {
            return workspace.selectedTab.flatMap(tabExportChoices)
        }
        switch selection {
        case .collection(_, let namespace):
            return ([.init(title: "Every document in \(namespace.collection)", source: .collection(namespace))], namespace.collection, connection)
        case .bucket(_, let database, let bucket):
            let files = CollectionNamespace(database: database, collection: bucket + ".files")
            let chunks = CollectionNamespace(database: database, collection: bucket + ".chunks")
            return ([.init(title: "The bucket’s two collections", source: .collections([files, chunks]))], bucket, connection)
        case .database(_, let database):
            guard let node = connection.database(database), let collections = node.collections else { return nil }
            let namespaces = collections.filter { !$0.isSystem }.map { CollectionNamespace(database: database, collection: $0.name) }
            guard !namespaces.isEmpty else { return nil }
            return ([.init(title: "Collections in \(database)", source: .collections(namespaces))], database, connection)
        case .connection:
            return nil
        }
    }

    private func tabExportChoices(_ tab: WorkspaceTab) -> (choices: [ExportSheetState.SourceChoice], name: String, connection: OpenConnection)? {
        switch tab.kind {
        case .collection(let model):
            return (Self.exportChoices(for: model), model.namespace.collection, model.connection)
        case .aggregation(let model):
            guard let pipeline = try? model.query.pipeline(), !model.query.writes else { return nil }
            return ([
                .init(title: "The pipeline’s results", source: .aggregation(model.namespace, pipeline: pipeline, options: model.query.options)),
                .init(title: "Every document in \(model.namespace.collection)", source: .collection(model.namespace)),
            ], model.namespace.collection, model.connection)
        case .shell:
            return nil
        default:
            return nil
        }
    }

    /// A results view's choices: its query's (or aggregation's) results, the documents selected, the whole collection.
    static func exportChoices(for model: CollectionTabModel) -> [ExportSheetState.SourceChoice] {
        var choices: [ExportSheetState.SourceChoice] = []
        switch model.source {
        case .find:
            if let spec = model.spec {
                var count = ""
                if case .known(let total)? = model.count { count = " (\(total.formatted()))" }
                choices.append(.init(title: spec.filter.isEmpty && spec.limit == nil && spec.skip == 0 && spec.projection == nil
                                     ? "Every document\(count)" : "The query’s results\(count)", source: .query(model.namespace, spec)))
            }
        case .aggregation(let pipeline, let options):
            choices.append(.init(title: "The pipeline’s results", source: .aggregation(model.namespace, pipeline: pipeline, options: options)))
        case .documents(let documents):
            choices.append(.init(title: "These \(documents.count.formatted()) documents", source: .documents(documents, name: model.namespace.collection)))
        }
        if !model.selectedDocuments.isEmpty {
            let count = model.selectedDocuments.count
            choices.append(.init(title: "The selected \(count == 1 ? "document" : "\(count.formatted()) documents")",
                                 source: .documents(model.selectedDocuments, name: model.namespace.collection)))
        }
        if model.source.isFind, model.spec.map({ !$0.filter.isEmpty || $0.limit != nil || $0.skip > 0 || $0.projection != nil }) ?? true {
            choices.append(.init(title: "Every document in \(model.namespace.collection)", source: .collection(model.namespace)))
        }
        return choices
    }

    @objc func exportDocuments(_ sender: Any?) {
        guard let source = exportSource() else { return }
        ExportSheet.show(source.choices, name: source.name, connection: source.connection, app: app, over: window)
    }

    /// Export from a tab's own menu: the selected tab's results.
    func exportSelectedTab() {
        guard let source = exportSource(preferringTab: true) else { return }
        ExportSheet.show(source.choices, name: source.name, connection: source.connection, app: app, over: window)
    }

    /// Export from a tab's own button: always the tab's results.
    func exportTab(_ model: CollectionTabModel) {
        ExportSheet.show(Self.exportChoices(for: model), name: model.namespace.collection, connection: model.connection, app: app, over: window)
    }

    // MARK: Import

    @objc func importDocuments(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        let (database, collection) = importTarget()
        ImportSheet.show(connection: connection, database: database, collection: collection, app: app, over: window)
    }

    /// Files dropped on the connection tree: the first opens in the Import sheet, aimed at the row dropped on.
    func importFile(_ url: URL, connection: OpenConnection, database: String?, collection: String?) {
        guard connection.session != nil else { return }
        guard !connection.isReadOnly else {
            alert("“\(connection.name)” is read-only.", "PuggleDB never writes to a read-only connection.")
            return
        }
        ImportSheet.show(connection: connection, database: database, collection: collection, url: url, app: app, over: window)
    }

    private func importTarget() -> (String?, String?) {
        let workspace = app.workspace
        if isContentFocused, let namespace = workspace.selectedTab?.namespace { return (namespace.database, namespace.collection) }
        if let selection = workspace.treeSelection { return (selection.database, selection.namespace?.collection) }
        return (workspace.selectedTab?.namespace?.database, workspace.selectedTab?.namespace?.collection)
    }

    // MARK: Copy and paste

    /// The collections Copy takes from the tree: a collection, a bucket's two, or a database's (without system ones).
    private func collectionsToCopy() -> (connection: OpenConnection, namespaces: [CollectionNamespace], database: String?)? {
        let workspace = app.workspace
        guard let selection = workspace.treeSelection, let connection = workspace.connection(selection.connectionID), connection.session != nil else {
            return nil
        }
        switch selection {
        case .collection(_, let namespace):
            return (connection, [namespace], nil)
        case .bucket(_, let database, let bucket):
            return (connection, [".files", ".chunks"].map { CollectionNamespace(database: database, collection: bucket + $0) }, nil)
        case .database(_, let database):
            guard let collections = connection.database(database)?.collections else { return nil }
            let namespaces = collections.filter { !$0.isSystem }.map { CollectionNamespace(database: database, collection: $0.name) }
            return namespaces.isEmpty ? nil : (connection, namespaces, database)
        case .connection:
            return nil
        }
    }

    @objc func copyCollections(_ sender: Any?) {
        guard let copied = collectionsToCopy() else { return }
        CollectionClipboard(connection: copied.connection, namespaces: copied.namespaces, database: copied.database).write()
    }

    @objc func pasteCollections(_ sender: Any?) {
        guard let clipboard = CollectionClipboard.read(), let selection = app.workspace.treeSelection,
              let connection = app.workspace.connection(selection.connectionID) else { return }
        PasteCollectionsSheet.show(clipboard, into: connection, database: selection.database, app: app, over: window)
    }

    /// Collections dragged onto a database (or a connection) in the tree.
    func paste(_ clipboard: CollectionClipboard, into connection: OpenConnection, database: String?) {
        guard !connection.isReadOnly else {
            alert("“\(connection.name)” is read-only.", "PuggleDB never writes to a read-only connection.")
            return
        }
        PasteCollectionsSheet.show(clipboard, into: connection, database: database, app: app, over: window)
    }

    @objc func duplicateCollection(_ sender: Any?) {
        guard let selection = app.workspace.treeSelection, let namespace = selection.namespace,
              let connection = app.workspace.connection(selection.connectionID) else { return }
        PasteCollectionsSheet.duplicate(namespace, in: connection, app: app, over: window)
    }

    // MARK: Operations

    /// The Operations list: the toolbar button's popover, or a small window when the button isn't in the toolbar.
    @objc func showOperations(_ sender: Any?) {
        if let item = operationsItem, item.view?.window != nil, window?.toolbar?.isVisible == true {
            item.togglePopover()
        } else {
            OperationsWindow.show(app.operations)
        }
    }
}
