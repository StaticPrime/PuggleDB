import AppKit
import PuggleDBKit

/// The main window's commands for several rows selected in the connection tree (Shift-click, ⌘-click). Export, Copy,
/// Clear and Drop act on every collection, view and GridFS bucket selected, when they're all on one connection (a
/// bucket stands for its two collections); the tree's Refresh acts on every row. The commands for one collection,
/// bucket or database (Rename, Indexes, Statistics, Drop Database…) wait until one row is selected.
extension MainWindowController {
    /// The collections, views and buckets selected when several rows are, and they're all of those, on one connected
    /// connection; nil otherwise.
    var severalCollections: (connection: OpenConnection, rows: [TreeSelection])? {
        let rows = workspace.treeSelections
        guard rows.count > 1, let first = rows.first, let connection = workspace.connection(first.connectionID), connection.session != nil,
              rows.allSatisfy({ $0.connectionID == first.connectionID && $0.isCollectionLevel }) else { return nil }
        return (connection, rows)
    }

    /// The collections rows stand for, each once, in order.
    static func namespaces(of rows: [TreeSelection]) -> [CollectionNamespace] {
        var namespaces: [CollectionNamespace] = []
        for namespace in rows.flatMap(\.collectionNamespaces) where !namespaces.contains(namespace) { namespaces.append(namespace) }
        return namespaces
    }

    /// Commands for one collection, bucket or database: with several rows selected in the tree they wait.
    static let singleRowCommands: Set<Selector> = [
        #selector(openSelectedCollection(_:)), #selector(openAggregationEditor(_:)), #selector(insertDocumentIntoSelectedCollection(_:)),
        #selector(renameCollection(_:)), #selector(duplicateCollection(_:)), #selector(showIndexes(_:)), #selector(addIndexToSelectedCollection(_:)),
        #selector(showValidationRules(_:)), #selector(analyzeSchema(_:)), #selector(compareCollection(_:)),
        #selector(showCollectionStatistics(_:)), #selector(openGridFSBucket(_:)), #selector(uploadFilesToBucket(_:)),
        #selector(dropGridFSBucket(_:)), #selector(dropDatabase(_:)), #selector(pasteCollections(_:)),
    ]

    /// Whether a command can run with several rows selected; nil for one that doesn't care, or when one row or none is.
    func canPerformSeveralRowsCommand(_ action: Selector) -> Bool? {
        guard workspace.treeSelections.count > 1 else { return nil }
        if Self.singleRowCommands.contains(action) { return false }
        switch action {
        case #selector(exportTreeSelection(_:)):
            return severalCollections != nil
        case #selector(clearCollection(_:)):
            guard let (connection, rows) = severalCollections, !connection.isReadOnly else { return false }
            return rows.allSatisfy { row in
                guard let namespace = row.namespace else { return false }
                return collectionInfo(namespace, on: connection)?.kind != .view
            }
        case #selector(dropCollection(_:)):
            return severalCollections.map { !$0.connection.isReadOnly } ?? false
        default:
            return nil
        }
    }

    /// The menu bar's titles for several collections selected: "Drop 3 Collections…". The title goes back to the menu
    /// bar's own with one selected. Items the menu bar didn't build (the tree's menus) keep theirs.
    func updateSeveralRowsTitle(_ menuItem: NSMenuItem) {
        guard let followed = MenuBuilder.followedTitle(of: menuItem) else { return }
        let actions: [Selector: String] = [
            #selector(exportDocuments(_:)): "Export %@…", #selector(copyCollections(_:)): "Copy %@",
            #selector(clearCollection(_:)): "Clear %@…", #selector(dropCollection(_:)): "Drop %@…",
        ]
        guard let action = menuItem.action, let format = actions[action] else { return }
        if let (_, rows) = severalCollections, action != #selector(exportDocuments(_:)) || !isContentFocused {
            menuItem.title = String(format: format, Self.severalName(rows))
        } else if menuItem.title != followed {
            menuItem.title = followed
        }
    }

    /// "3 Collections", "2 Buckets", "4 Items" for collections and buckets together.
    static func severalName(_ rows: [TreeSelection]) -> String {
        let buckets = rows.filter { if case .bucket = $0 { true } else { false } }.count
        if buckets == 0 { return "\(rows.count) Collections" }
        return buckets == rows.count ? "\(rows.count) Buckets" : "\(rows.count) Items"
    }

    /// A collection as the tree listed it, for whether it's a view.
    func collectionInfo(_ namespace: CollectionNamespace, on connection: OpenConnection) -> CollectionInfo? {
        connection.database(namespace.database)?.collections?.first { ScalarName.same($0.name, namespace.collection) }
    }

    /// The rows' names in a sentence: "orders, customers and the bucket fs", with their databases' names when they're
    /// in more than one.
    static func describe(_ rows: [TreeSelection]) -> String {
        let databases = Set(rows.compactMap(\.database).map(ScalarName.init))
        return SeveralRows.list(rows.compactMap { row in
            switch row {
            case .collection(_, let namespace): databases.count > 1 ? namespace.description : namespace.collection
            case .bucket(_, let database, let bucket): "the bucket " + (databases.count > 1 ? database + "." + bucket : bucket)
            case .connection, .database: nil
            }
        })
    }

    /// "in shop", or "in 2 databases".
    static func place(_ rows: [TreeSelection]) -> String {
        let databases = Set(rows.compactMap(\.database).map(ScalarName.init))
        return databases.count == 1 ? "in \(databases.first?.text ?? "")" : "in \(databases.count) databases"
    }

    // MARK: Export

    /// Export… from the tree's menu for several rows: their collections, whatever has the keyboard.
    @objc func exportTreeSelection(_ sender: Any?) {
        guard let source = severalExportSource() else { return }
        ExportSheet.show(source.choices, name: source.name, connection: source.connection, app: app, over: window)
    }

    /// What Export works on with several collections selected: every collection of them, named for their database (or
    /// their connection, when they're in several).
    func severalExportSource() -> (choices: [ExportSheetState.SourceChoice], name: String, connection: OpenConnection)? {
        guard let (connection, rows) = severalCollections else { return nil }
        let namespaces = Self.namespaces(of: rows)
        let databases = Set(namespaces.map { ScalarName($0.database) })
        let name = databases.count == 1 ? namespaces[0].database : connection.name
        return ([.init(title: "The \(namespaces.count.formatted()) collections selected", source: .collections(namespaces))], name, connection)
    }

    // MARK: Clear and drop

    /// Clear Collection… with several collections selected: every document in each is deleted, after asking once.
    func clearSeveral(_ rows: [TreeSelection], on connection: OpenConnection) {
        guard let session = connection.session else { return }
        let namespaces = Self.namespaces(of: rows)
        Task {
            guard await ask("Delete every document in \(namespaces.count) collections?",
                            "\(Self.describe(rows)) \(Self.place(rows)) are emptied; the collections and their indexes stay. This can’t be undone.",
                            action: "Clear \(namespaces.count) Collections", destructive: true, over: presentingWindow) else { return }
            var deleted = 0
            var failures: [String] = []
            for namespace in namespaces {
                do {
                    deleted += try await session.delete([DeleteStatement(filter: [:], limit: .all)], in: namespace, options: WriteOptions()).deleted
                } catch {
                    failures.append("\(namespace.description): \(OpenConnection.message(error))")
                }
            }
            workspace.tabs.compactMap(\.collection).filter { $0.connection.id == connection.id && namespaces.contains($0.namespace) }.forEach { $0.refresh() }
            let documents = "\(deleted.formatted()) \(deleted == 1 ? "document was" : "documents were") deleted"
            if failures.isEmpty {
                alert("\(documents) from \(namespaces.count) collections.", nil, style: .informational)
            } else {
                let report = SeveralRows.failures(failures, done: namespaces.count - failures.count, of: namespaces.count, "cleared")
                alert(report.title, "\(documents). These couldn’t be cleared:\n" + report.message)
            }
        }
    }

    /// Drop Collection… with several collections, views and buckets selected: each is dropped, after asking once. Their
    /// tabs close, and their databases list their collections again.
    func dropSeveral(_ rows: [TreeSelection], on connection: OpenConnection) {
        guard let session = connection.session else { return }
        let what = Self.severalName(rows).lowercased()
        Task {
            guard await ask("Drop \(what)?",
                            "\(Self.describe(rows)) \(Self.place(rows)) are deleted, with their documents and indexes. This can’t be undone.",
                            action: "Drop \(Self.severalName(rows))", destructive: true, over: presentingWindow) else { return }
            var failures: [String] = []
            for row in rows {
                do {
                    switch row {
                    case .collection(_, let namespace):
                        try await session.dropCollection(namespace)
                        workspace.closeTabs { $0.connectionID == connection.id && $0.namespace == namespace }
                    case .bucket(_, let database, let bucket):
                        try await GridFSBucket(session: session, database: database, name: bucket).drop()
                        workspace.closeTabs {
                            $0.connectionID == connection.id && $0.gridFS.map { $0.bucket.name == bucket && $0.bucket.database == database } == true
                        }
                    case .connection, .database:
                        break
                    }
                } catch {
                    failures.append("\(Self.describe([row])): \(OpenConnection.message(error))")
                }
            }
            var databases: [String] = []
            for database in rows.compactMap(\.database) where !databases.contains(database) { databases.append(database) }
            for database in databases { await connection.database(database)?.loadCollections() }
            if let database = workspace.treeSelection?.database ?? databases.first { workspace.treeSelection = .database(connection.id, database) }
            if !failures.isEmpty {
                let report = SeveralRows.failures(failures, done: rows.count - failures.count, of: rows.count, "dropped")
                alert(report.title, report.message)
            }
        }
    }
}
