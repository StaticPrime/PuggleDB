#if DEBUG
import AppKit
import PuggleDBKit

/// `-DBConnect` in a Redis window (`-DBWindowKind redis`): the sample Redis connections (1-based, or `all`), connected
/// to the sample Redis (`usesSampleRedis`), or with `-DBLiveRedis YES` to a real server at 127.0.0.1:`-DBRedisPort`
/// (56379 unless given). `-DBRedisEnvironment production|development` and `-DBRedisReadOnly YES` change their settings
/// first. Then, for screenshots, on the first one:
/// - `-DBRedisDatabase n`: the logical database (else the connection's own), selected in the explorer;
/// - `-DBRedisTab browser|workbench|search|analysis|slowlog|pubsub|cluster|clients|config` (or `all`, one of each): that
///   tab, open on it (whether or not the connection connected);
/// - `-DBRedisDrawer cli|helper|profiler`: those drawer panels (several, separated by commas);
/// - `-DBRedisInspector tips|tutorials`: the inspector, on that pane.
extension DebugLaunchOptions {
    static func connectSampleRedis(_ connect: String, in controller: RedisWindowController, app: AppModel) {
        Task { @MainActor in
            let samples = app.library.connections.filter { $0.kind == .redis }
            var targets = connect == "all" ? samples : Int(connect).flatMap { samples.indices.contains($0 - 1) ? [samples[$0 - 1]] : nil } ?? []
            let environment = defaults.string(forKey: "DBRedisEnvironment").flatMap { RedisEnvironment(rawValue: $0.lowercased()) }
            if environment != nil || defaults.bool(forKey: "DBRedisReadOnly") {
                for index in targets.indices {
                    if let environment { targets[index].redis?.environment = environment }
                    if defaults.bool(forKey: "DBRedisReadOnly") { targets[index].redis?.isReadOnly = true }
                    try? await app.library.save(targets[index], secrets: ConnectionSecrets())
                }
            }
            guard let first = targets.first else { return }
            let workspace = controller.workspace
            for saved in targets { workspace.connect(saved) }
            guard let open = workspace.connection(first.id) else { return }
            // The connection connects (and reads its keyspace), or fails: the sample placeholder fails straight away.
            for _ in 0..<150 {
                if case .connecting = open.state {} else if open.session == nil || open.keyspace != nil || open.keyspaceError != nil { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            let database = defaults.string(forKey: "DBRedisDatabase").flatMap { Int($0) } ?? open.profile.database
            if open.session != nil {
                controller.explorer.reveal(.database(open.id, database))
                workspace.treeSelection = .database(open.id, database)
            }
            if let tab = defaults.string(forKey: "DBRedisTab") {
                openRedisTab(tab, in: workspace, connection: open, database: database)
            }
            for name in (defaults.string(forKey: "DBRedisDrawer") ?? "").split(separator: ",") {
                switch name.trimmingCharacters(in: .whitespaces).lowercased() {
                case "cli": workspace.drawer.show(.cli)
                case "helper", "commandhelper": workspace.drawer.show(.commandHelper)
                case "profiler": workspace.drawer.show(.profiler)
                default: break
                }
            }
            switch defaults.string(forKey: "DBRedisInspector")?.lowercased() {
            case "tips": workspace.inspector.show(.tips)
            case "tutorials": workspace.inspector.show(.tutorials)
            default: break
            }
            // Each area's own launch options, in its own file (DebugLaunchOptions+Redis<Area>.swift).
            await applyRedisBrowserOptions(in: controller, connection: open, database: database)
            await applyRedisWorkbenchOptions(in: controller, connection: open, database: database)
            await applyRedisSearchOptions(in: controller, connection: open, database: database)
            await applyRedisToolsOptions(in: controller, connection: open, database: database)
            await applyRedisTransferOptions(in: controller, connection: open, database: database)
            await applyRedisConnectOptions(in: controller, connection: open, database: database)
            await applyRedisModuleTypesOptions(in: controller, connection: open, database: database)
            // Nothing happens in an automated run to make the toolbar check its buttons again.
            controller.window?.toolbar?.validateVisibleItems()
        }
    }

    /// `-DBRedisTab`: a tab of a kind, open on a connection (and logical database).
    private static func openRedisTab(_ name: String, in workspace: RedisWorkspaceModel, connection: RedisOpenConnection, database: Int) {
        switch name.lowercased() {
        case "browser": workspace.openBrowser(in: connection, database: database)
        case "workbench": workspace.openWorkbench(in: connection, database: database)
        case "search": workspace.openSearch(in: connection, database: database)
        case "analysis": workspace.openAnalysis(in: connection, database: database)
        case "slowlog", "slow-log": workspace.openSlowLog(in: connection)
        case "pubsub", "pub-sub": workspace.openPubSub(in: connection)
        case "cluster": workspace.openCluster(in: connection)
        case "clients": workspace.openClients(in: connection)
        case "config", "serverconfig": workspace.openServerConfig(in: connection)
        case "all":
            for kind in ["browser", "workbench", "search", "analysis", "slowlog", "pubsub", "cluster", "clients", "config"] {
                openRedisTab(kind, in: workspace, connection: connection, database: database)
            }
            workspace.selectedTabID = workspace.tabs.first?.id
        default:
            break
        }
    }
}
#endif
