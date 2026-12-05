import AppKit
import PuggleDBKit

/// What a tab offers Export Keys… and Copy Keys To…: the keys it shows (its pattern and types) and the keys selected in
/// it. The Browser conforms, in its own files; with a Browser in front, the sheets start from its selection, else from
/// its filter.
protocol RedisTransferKeySource: AnyObject {
    /// The tab's pattern and types, in its database; nil when it filters nothing.
    var transferFilter: RedisTransferFilter? { get }
    /// The keys selected in it, in order; empty when none is.
    var selectedTransferKeys: [RedisKey] { get }
}

/// The Redis window's transfers (Transfer area): File ▸ Import Keys… and Export Keys… (Import…'s and Export…'s places,
/// ⇧⌘I and ⇧⌘X), Upload Commands… and Copy Keys To…. They act on the selected connection and database
/// (`selectedConnection`, `selectedDatabase`) and, with a Browser of that database in front, its selected keys or its
/// filter (`RedisTransferKeySource`). The Browser and the explorer open them with keys or a file of their own:
/// `exportKeys(_:in:database:)`, `copyKeys(_:from:database:)`, `importKeys(from:into:database:)`,
/// `uploadCommands(from:into:database:)`, and for a file dropped on a database in the explorer,
/// `openDroppedFile(_:into:database:)`.
extension RedisWindowController {
    /// Whether a transfer can start now; nil for a command that isn't a transfer.
    func canPerformTransferCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(exportDocuments(_:)), #selector(copyKeysTo(_:)):
            return transferSource != nil
        case #selector(importDocuments(_:)):
            return importTarget != nil
        case #selector(uploadCommands(_:)):
            guard let connection = selectedConnection else { return false }
            return connection.session != nil && !connection.isReadOnly
        default:
            return nil
        }
    }

    /// Sets a transfer's item's title, just before it shows: with keys selected in the Browser in front, Export Keys…
    /// and Copy Keys To… name them.
    func updateTransferItem(_ menuItem: NSMenuItem) {
        guard let keys = transferSource?.keys, !keys.isEmpty else { return }
        let what = keys.count == 1 ? "Selected Key" : "\(keys.count.formatted()) Selected Keys"
        switch menuItem.action {
        case #selector(exportDocuments(_:)): menuItem.title = "Export \(what)…"
        case #selector(copyKeysTo(_:)): menuItem.title = "Copy \(what) To…"
        default: break
        }
    }

    /// What Export Keys… and Copy Keys To… start from: the selected connection (connected) and database, and the
    /// Browser's selection or filter when the tab in front is a Browser of that database.
    var transferSource: (connection: RedisOpenConnection, database: Int, filter: RedisTransferFilter?, keys: [RedisKey])? {
        guard let connection = selectedConnection, connection.session != nil, let database = selectedDatabase else { return nil }
        if let tab = workspace.selectedTab, tab.connection === connection, tab.database == database,
           let source = tab.model as? any RedisTransferKeySource {
            return (connection, database, source.transferFilter, source.selectedTransferKeys)
        }
        return (connection, database, nil, [])
    }

    /// Where Import Keys… writes, to begin with: the selected connection when it's connected and may be written to,
    /// else the window's first that is.
    var importTarget: RedisOpenConnection? {
        if let connection = selectedConnection, connection.session != nil, !connection.isReadOnly { return connection }
        return workspace.connections.first { $0.session != nil && !$0.isReadOnly }
    }

    // MARK: Commands

    /// File ▸ Import Keys… (⇧⌘I): a key file or a file of commands read into the selected database.
    @objc func importDocuments(_ sender: Any?) {
        guard let target = importTarget else { return }
        let database = target === selectedConnection ? selectedDatabase ?? target.profile.database : target.profile.database
        RedisImportKeysSheet.show(connection: target, database: database, connections: workspace.connections, over: window)
    }

    /// File ▸ Export Keys… (⇧⌘X): the selected database's keys, or the Browser's selection or filtered keys; with
    /// several databases selected in the explorer (and the keyboard there), a file for each.
    @objc func exportDocuments(_ sender: Any?) {
        if actsOnSeveralDatabases { return exportSelectedDatabases(sender) }
        guard let source = transferSource else { return }
        RedisExportKeysSheet.show(connection: source.connection, database: source.database, filter: source.filter, keys: source.keys,
                                  connections: workspace.connections, over: window)
    }

    /// File ▸ Upload Commands…: a file of commands run on the selected database.
    @objc func uploadCommands(_ sender: Any?) {
        guard let connection = selectedConnection, connection.session != nil else { return }
        guard !connection.isReadOnly else {
            alert("“\(connection.name)” is read-only.", "PuggleDB never writes to a read-only connection.")
            return
        }
        RedisUploadCommandsSheet.show(connection: connection, database: selectedDatabase ?? connection.profile.database, over: window)
    }

    /// File ▸ Copy Keys To…: keys copied to another database, of this connection or of any Redis connection in the
    /// library; with several databases selected in the explorer (and the keyboard there), each into the database of the
    /// same number.
    @objc func copyKeysTo(_ sender: Any?) {
        if actsOnSeveralDatabases { return copySelectedDatabases(sender) }
        guard let source = transferSource else { return }
        RedisCopyKeysSheet.show(source: source.connection, database: source.database, filter: source.filter, keys: source.keys, over: window)
    }

    // MARK: Opened by other areas

    /// Export Keys… for keys chosen in a Browser (its Export Selected Keys…): the sheet starts with them.
    @discardableResult
    func exportKeys(_ keys: [RedisKey], in connection: RedisOpenConnection, database: Int) -> RedisExportKeysState? {
        RedisExportKeysSheet.show(connection: connection, database: database, keys: keys, connections: workspace.connections, over: window)
    }

    /// Export Keys… for the keys a pattern and types take (a folder of the key tree: `user:*`).
    @discardableResult
    func exportKeys(matching filter: RedisTransferFilter, in connection: RedisOpenConnection) -> RedisExportKeysState? {
        RedisExportKeysSheet.show(connection: connection, database: filter.database, filter: filter, connections: workspace.connections, over: window)
    }

    /// Copy Keys To… for keys chosen in a Browser.
    @discardableResult
    func copyKeys(_ keys: [RedisKey], from connection: RedisOpenConnection, database: Int) -> RedisCopyKeysState? {
        RedisCopyKeysSheet.show(source: connection, database: database, keys: keys, over: window)
    }

    /// Copy Keys To… for the keys a pattern and types take.
    @discardableResult
    func copyKeys(matching filter: RedisTransferFilter, from connection: RedisOpenConnection) -> RedisCopyKeysState? {
        RedisCopyKeysSheet.show(source: connection, database: filter.database, filter: filter, over: window)
    }

    /// Import Keys… with a file dropped on a Browser's key list (a key file or a file of commands), or a key file dropped
    /// on a database in the explorer. A read-only connection says why nothing happens.
    @discardableResult
    func importKeys(from file: URL, into connection: RedisOpenConnection, database: Int) -> RedisImportKeysState? {
        importKeys(from: [file], into: connection, database: database)
    }

    /// Import Keys… with several files at once (dropped on a database in the explorer, or on a Browser's key list).
    @discardableResult
    func importKeys(from files: [URL], into connection: RedisOpenConnection, database: Int) -> RedisImportKeysState? {
        guard !connection.isReadOnly else {
            alert("“\(connection.name)” is read-only.", "PuggleDB never writes to a read-only connection.")
            return nil
        }
        return RedisImportKeysSheet.show(connection: connection, database: database, files: files, connections: workspace.connections, over: window)
    }

    /// Upload Commands… with a file of commands dropped on a database in the explorer.
    @discardableResult
    func uploadCommands(from file: URL, into connection: RedisOpenConnection, database: Int) -> RedisUploadCommandsState? {
        guard !connection.isReadOnly else {
            alert("“\(connection.name)” is read-only.", "PuggleDB never writes to a read-only connection.")
            return nil
        }
        return RedisUploadCommandsSheet.show(connection: connection, database: database, file: file, over: window)
    }

    /// A file dropped on a database in the explorer: a file of commands opens Upload Commands… for that database, and a
    /// key file Import Keys… (so does a file that can't be read, and the sheet says why); each asks as usual before it
    /// writes. The file's first line tells which, read off the main thread. Returns the sheet's state
    /// (`RedisUploadCommandsState` or `RedisImportKeysState`), nil when none opened.
    @discardableResult
    func openDroppedFile(_ file: URL, into connection: RedisOpenConnection, database: Int) async -> AnyObject? {
        let format = try? await offMain { RedisImportFormat.detect(file) }
        if format == .commands { return uploadCommands(from: file, into: connection, database: database) }
        return importKeys(from: file, into: connection, database: database)
    }
}
