import AppKit
import PuggleDBKit

/// The main window's commands for looking after a deployment: users and roles, validation rules, server status and
/// current operations, and GridFS buckets. They act on what the connection tree has selected, or the selected tab's.
extension MainWindowController {
    func canPerformAdminCommand(_ action: Selector) -> Bool? {
        let connected = target.map { $0.connection.session != nil } ?? false
        let writable = target.map { $0.connection.session != nil && !$0.connection.isReadOnly } ?? false
        switch action {
        case #selector(manageUsers(_:)), #selector(manageRoles(_:)):
            return connected && target?.database != nil
        case #selector(showValidationRules(_:)):
            return connected && target?.namespace != nil
        case #selector(addIndexToSelectedCollection(_:)):
            return writable && target?.namespace != nil
        case #selector(showServerStatus(_:)), #selector(showCurrentOperations(_:)):
            return selectedConnection?.session != nil
        case #selector(addGridFSBucket(_:)):
            return writable && target?.database != nil
        case #selector(openGridFSBucket(_:)):
            return selectedBucket != nil
        case #selector(uploadFilesToBucket(_:)), #selector(dropGridFSBucket(_:)):
            return selectedBucket.map { !$0.connection.isReadOnly } ?? false
        default:
            return nil
        }
    }

    /// The bucket the tree has selected, or the selected GridFS tab's.
    private var selectedBucket: (connection: OpenConnection, database: String, bucket: String)? {
        let workspace = app.workspace
        if let selection = workspace.treeSelection, case .bucket(let id, let database, let bucket) = selection,
           let connection = workspace.connection(id), connection.session != nil {
            return (connection, database, bucket)
        }
        if let model = workspace.selectedTab?.gridFS, model.connection.session != nil {
            return (model.connection, model.bucket.database, model.bucket.name)
        }
        return nil
    }

    // MARK: Users and roles

    @objc func manageUsers(_ sender: Any?) {
        guard let target, let database = target.database else { return }
        app.workspace.openUsers(database, in: target.connection)
    }

    @objc func manageRoles(_ sender: Any?) {
        guard let target, let database = target.database else { return }
        app.workspace.openRoles(database, in: target.connection)
    }

    /// Add Index… from the tree: the Index Manager with its Add Index sheet open.
    @objc func addIndexToSelectedCollection(_ sender: Any?) {
        guard let target, let namespace = target.namespace, !target.connection.isReadOnly else { return }
        app.workspace.openIndexes(namespace, in: target.connection)?.add()
    }

    // MARK: Validation

    @objc func showValidationRules(_ sender: Any?) {
        guard let target, let namespace = target.namespace else { return }
        ValidationRulesSheet.show(namespace, connection: target.connection, app: app, over: window)
    }

    // MARK: Server status

    @objc func showServerStatus(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        app.workspace.openServerStatus(in: connection)
    }

    /// Current Operations, limited to the selected database or collection when there is one.
    @objc func showCurrentOperations(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        let selection = app.workspace.treeSelection
        let namespace = selection?.namespace?.description ?? selection?.database
        app.workspace.openServerStatus(in: connection, pane: .operations, namespace: namespace)
    }

    // MARK: GridFS

    @objc func openGridFSBucket(_ sender: Any?) {
        guard let bucket = selectedBucket else { return }
        app.workspace.openGridFS(bucket.bucket, database: bucket.database, in: bucket.connection)
    }

    @objc func uploadFilesToBucket(_ sender: Any?) {
        guard let bucket = selectedBucket else { return }
        app.workspace.openGridFS(bucket.bucket, database: bucket.database, in: bucket.connection)?.chooseFilesToUpload()
    }

    @objc func addGridFSBucket(_ sender: Any?) {
        guard let target, let database = target.database, let session = target.connection.session else { return }
        let connection = target.connection
        prompt("Add GridFS Bucket", "A bucket stores files in two collections: <name>.files and <name>.chunks, in \(database).",
               fields: [("Bucket name", database == "admin" ? "fs" : "fs")], action: "Add Bucket") { [weak self] values in
            let name = values[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            Task {
                do {
                    _ = try await GridFSBucket.create(named: name, in: database, session: session)
                    await connection.database(database)?.loadCollections()
                    self?.app.workspace.treeSelection = .bucket(connection.id, database, name)
                    self?.app.workspace.openGridFS(name, database: database, in: connection)
                } catch {
                    self?.alert("The bucket couldn’t be added.", OpenConnection.message(error))
                }
            }
        }
    }

    @objc func dropGridFSBucket(_ sender: Any?) {
        guard let bucket = selectedBucket, let session = bucket.connection.session else { return }
        confirmByTyping(title: "Drop the bucket “\(bucket.bucket)”?",
                        message: "Every file in it is deleted, with its two collections. This can’t be undone. Type the bucket’s name to drop it.",
                        name: bucket.bucket, action: "Drop Bucket") { [weak self] in
            Task {
                do {
                    try await GridFSBucket(session: session, database: bucket.database, name: bucket.bucket).drop()
                    self?.app.workspace.closeTabs {
                        $0.gridFS.map { $0.bucket.name == bucket.bucket && $0.bucket.database == bucket.database } == true
                            && $0.connectionID == bucket.connection.id
                    }
                    await bucket.connection.database(bucket.database)?.loadCollections()
                    self?.app.workspace.treeSelection = .database(bucket.connection.id, bucket.database)
                } catch {
                    self?.alert("The bucket couldn’t be dropped.", OpenConnection.message(error))
                }
            }
        }
    }
}
