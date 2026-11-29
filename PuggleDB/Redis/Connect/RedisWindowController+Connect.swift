import AppKit
import PuggleDBKit

/// The Redis window's commands about saved Redis connections (Connect area): File ▸ Import Redis Connections… and
/// Export Redis Connections…. The connection editor is the Connection Manager's (PuggleDB/Connections/), which has the
/// same two commands.
extension RedisWindowController {
    /// Whether a connection command can run now; nil for a command that isn't one.
    func canPerformConnectCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(importRedisConnections(_:)):
            return true
        case #selector(exportRedisConnections(_:)):
            return app.library.connections.contains { $0.kind == .redis }
        default:
            return nil
        }
    }

    /// Sets a connection command's item's title, just before it shows. The title starts as the menu bar's.
    func updateConnectItem(_ menuItem: NSMenuItem) {}

    /// File ▸ Import Redis Connections…: a file of Redis connections (PuggleDB's own export, or one other Redis apps write),
    /// read without connecting and saved with their secrets in the keychain, then a sheet saying how each one came
    /// through, with a way to the Connection Manager.
    @objc func importRedisConnections(_ sender: Any?) {
        var imported: [ConnectionProfile.ID] = []
        RedisConnectionTransfer.chooseAndImport(app: app, over: window, showConnections: { [weak self] in
            self?.showConnectionManager(nil)
            ConnectionManager.shownState?.selection = Set(imported)
        }, finished: { report in
            imported = report.savedIDs
        })
    }

    /// File ▸ Export Redis Connections…: the saved Redis connections to choose from (the explorer's selected one
    /// checked, else all of them), then the file, without passwords unless asked for.
    @objc func exportRedisConnections(_ sender: Any?) {
        RedisConnectionExportSheet.show(app: app, preselecting: selectedConnection.map { [$0.id] } ?? [], over: window)
    }
}
