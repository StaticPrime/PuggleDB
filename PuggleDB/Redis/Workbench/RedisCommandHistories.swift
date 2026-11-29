import Foundation
import PuggleDBKit

/// Where the Workbench's past runs and the CLI's typed lines are kept, one store each for every Redis window: in
/// PuggleDB's folder in Application Support, or, for automated runs (the self-tests and screenshots), in a temporary
/// folder of their own, emptied as they start, so they never read or change the real ones.
nonisolated enum RedisCommandHistories {
    /// The folder both stores keep their files in.
    static let folder: URL = {
        #if DEBUG
        // An automated run, as `DebugLaunchOptions.isAutomated` decides it.
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "DBSelfTest") || defaults.bool(forKey: "DBSelfTestPostgres") || defaults.bool(forKey: "DBSelfTestRedis")
            || defaults.string(forKey: "DBSnapshot") != nil {
            let temporary = FileManager.default.temporaryDirectory
                .appendingPathComponent("PuggleDB Redis History \(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            try? FileManager.default.removeItem(at: temporary)
            return temporary
        }
        #endif
        return LibraryFileStore<QueryLibrary>.defaultFileURL(named: "Redis History")
    }()

    /// The Workbench's runs: the newest 30 for each connection.
    static let workbench = RedisWorkbenchHistory(directory: folder.appendingPathComponent("Workbench", isDirectory: true))

    /// The lines typed in the CLI: the newest 500 for each connection.
    static let cli = RedisCLIHistory(directory: folder.appendingPathComponent("CLI", isDirectory: true))

    /// Forgets everything kept for a connection that was deleted: its Workbench runs and its CLI lines.
    static func deleteHistory(of id: ConnectionProfile.ID) {
        try? workbench.deleteHistory(of: id)
        cli.deleteHistory(of: id)
    }
}
