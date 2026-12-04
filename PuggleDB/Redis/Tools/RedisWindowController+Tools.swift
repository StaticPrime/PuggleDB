import AppKit
import PuggleDBKit

/// The Redis window's server tools (Tools area): Database Analysis, the Slow Log, Pub/Sub, Cluster Details, Clients and
/// Server Configuration in the Connection menu and the toolbar (Analysis ▾ and Pub/Sub). They open with the
/// workspace's `open…` methods, on the selected connection (`selectedConnection`) and, for Database Analysis, database
/// (`selectedDatabase`). The Profiler is the drawer's panel (`workspace.drawer.profiler`), and the overview and Tips are
/// the toolbar's and the inspector's.
///
/// What each tool does is in the Tools menu too (shown in Redis windows only): New Analysis Report, Configure and Clear
/// Slow Log, Start, Pause and Stop Profiler and Save Profiler Log…, Subscribe and Publish, Kill Client…, Edit Setting…
/// and Rewrite Configuration File…; View ▸ Overview Updates sets how often the overview reads the server. Each acts on
/// the tool's tab in front (the Profiler, wherever it is); Refresh (⌘R) reads the tab in front again.
extension RedisWindowController {
    /// Whether a tool's command can run now; nil for a command that isn't a tool's.
    func canPerformToolsCommand(_ action: Selector) -> Bool? {
        let connection = selectedConnection
        let connected = connection?.session != nil
        let tab = workspace.selectedTab
        let profiler = workspace.drawer.profiler
        switch action {
        case #selector(showDatabaseAnalysis(_:)), #selector(showSlowLog(_:)), #selector(showPubSub(_:)), #selector(showClients(_:)),
             #selector(showServerConfig(_:)):
            return connected
        case #selector(showClusterDetails(_:)):
            return connected && connection?.isCluster == true
        case #selector(runDatabaseAnalysis(_:)):
            if let analysis = tab?.analysis { return analysis.canRun }
            return connected && selectedDatabase != nil
        case #selector(stopDatabaseAnalysis(_:)):
            return tab?.analysis?.isRunning == true
        case #selector(deleteAnalysisReport(_:)):
            return tab?.analysis.map { $0.report != nil && !$0.isRunning } ?? false
        case #selector(configureSlowLog(_:)), #selector(clearSlowLog(_:)):
            return tab?.slowLog?.canChange == true
        case #selector(toggleSlowLogUnit(_:)):
            return tab?.slowLog != nil
        case #selector(toggleToolAutoRefresh(_:)):
            return tab?.slowLog != nil || tab?.clients != nil
        case #selector(startProfiler(_:)):
            return !profiler.isRunning && !profiler.isPaused && !profiler.isStarting && workspace.frontConnection?.session != nil
        case #selector(pauseProfiler(_:)), #selector(stopProfiler(_:)):
            return profiler.isRunning || profiler.isPaused
        case #selector(clearProfiler(_:)):
            return !profiler.lines.isEmpty
        case #selector(saveProfilerLog(_:)):
            return profiler.hasStarted
        case #selector(subscribeToChannels(_:)):
            return tab?.pubSub?.canSubscribe == true
        case #selector(unsubscribeFromAll(_:)):
            return tab?.pubSub?.isSubscribed == true
        case #selector(publishMessage(_:)):
            return tab?.pubSub?.canPublish == true
        case #selector(clearPubSubMessages(_:)):
            return tab?.pubSub.map { !$0.messages.isEmpty } ?? false
        case #selector(killClient(_:)):
            return tab?.clients.map { $0.canKill && !$0.selectedRows.isEmpty } ?? false
        case #selector(editServerSetting(_:)):
            return tab?.serverConfig.map { $0.canChange && $0.selectedEntry != nil } ?? false
        case #selector(rewriteServerConfig(_:)):
            return tab?.serverConfig?.canChange == true
        case #selector(setOverviewInterval(_:)):
            return true
        default:
            return nil
        }
    }

    /// Sets a tool's item's title and checkmark, just before it shows. The title starts as the menu bar's.
    func updateToolsItem(_ menuItem: NSMenuItem) {
        let tab = workspace.selectedTab
        switch menuItem.action {
        case #selector(toggleSlowLogUnit(_:)):
            menuItem.state = tab?.slowLog?.unit == .microseconds ? .on : .off
        case #selector(toggleToolAutoRefresh(_:)):
            menuItem.state = (tab?.slowLog?.autoRefresh ?? tab?.clients?.autoRefresh ?? false) ? .on : .off
        case #selector(pauseProfiler(_:)):
            menuItem.title = workspace.drawer.profiler.isPaused ? "Resume Profiler" : "Pause Profiler"
        case #selector(setOverviewInterval(_:)) where menuItem.submenu == nil:
            menuItem.state = TimeInterval(menuItem.tag) == workspace.overview.interval ? .on : .off
        default:
            break
        }
    }

    /// The toolbar's Tips button carries the number of unread tips of the connection in front (a dot before macOS 26).
    func updateTipsToolbarItem(_ item: NSToolbarItem) {
        let unread = workspace.inspector.tips.unreadCount
        let shown = workspace.inspector.isShowing(.tips)
        if #available(macOS 26.0, *) {
            item.badge = unread > 0 ? .count(unread) : nil
            item.image = NSImage(systemSymbolName: shown ? "lightbulb.fill" : "lightbulb", accessibilityDescription: "Tips")
        } else {
            item.image = Self.tipsImage(filled: shown, marked: unread > 0)
        }
        item.toolTip = unread > 0 ? "Show or Hide Tips (⌥⌘0): \(unread) new" : "Show or Hide Tips (⌥⌘0)"
    }

    /// Badges the toolbar's Tips button now, wherever it is: the toolbar checks only the buttons it shows, and the count
    /// should be right the moment the button shows again (from the » menu, or when the window comes forward).
    func updateTipsBadge() {
        guard let item = window?.toolbar?.items.first(where: { $0.itemIdentifier == ToolbarItem.tips }) else { return }
        updateTipsToolbarItem(item)
    }

    /// The light bulb, with an accent dot at its corner when there are new tips.
    private static func tipsImage(filled: Bool, marked: Bool) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: filled ? "lightbulb.fill" : "lightbulb", accessibilityDescription: marked ? "Tips, new ones" : "Tips")
        else { return nil }
        guard marked else { return symbol }
        let size = NSSize(width: max(symbol.size.width, 16) + 4, height: max(symbol.size.height, 16))
        let image = NSImage(size: size, flipped: false) { rect in
            symbol.draw(in: NSRect(x: 0, y: (rect.height - symbol.size.height) / 2, width: symbol.size.width, height: symbol.size.height))
            Theme.accentNS.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.width - 7, y: rect.height - 7, width: 7, height: 7)).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Tips, new ones"
        return image
    }

    // MARK: Asking before closing

    /// Before the window closes: true to go on closing, false when a running Pub/Sub subscription or Profiler was asked
    /// about (the window closes itself with `performClose` once that's answered).
    func toolsAllowClose(_ sender: NSWindow) -> Bool {
        let running = workspace.runningTools()
        guard let first = running.first else { return true }
        #if DEBUG
        if DebugLaunchOptions.isAutomated && !RedisWorkspaceModel.asksInAutomatedRuns {
            workspace.stopRunningTools()
            return true
        }
        #endif
        let alert = NSAlert()
        alert.messageText = running.count == 1 ? "Close the window while \(first)?" : "Close the window while \(running.count) server tools are running?"
        alert.informativeText = "Closing it ends the subscriptions and stops the Profiler. What they’ve shown is lost, unless you save the Profiler’s log first."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: sender) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.workspace.stopRunningTools()
            sender.performClose(nil)
        }
        return false
    }

    /// Before a connection disconnects (Connection ▸ Disconnect): `disconnect` goes ahead once a Pub/Sub subscription or
    /// the Profiler running on it has been asked about.
    func toolsAllowDisconnecting(_ connection: RedisOpenConnection, then disconnect: @escaping () -> Void) {
        let running = workspace.runningTools(on: connection)
        guard let first = running.first, let window = presentingWindow else { return disconnect() }
        #if DEBUG
        if DebugLaunchOptions.isAutomated && !RedisWorkspaceModel.asksInAutomatedRuns { return disconnect() }
        #endif
        let alert = NSAlert()
        alert.messageText = running.count == 1 ? "Disconnect while \(first)?" : "Disconnect “\(connection.name)” while its server tools are running?"
        alert.informativeText = "Disconnecting ends the subscriptions and stops the Profiler. What they’ve shown is lost, unless you save the Profiler’s log first."
        alert.addButton(withTitle: "Disconnect")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { disconnect() }
        }
    }

    // MARK: Opening the tools

    /// The selected connection, when it's connected.
    private var connectedSelection: RedisOpenConnection? {
        guard let connection = selectedConnection, connection.session != nil else { return nil }
        return connection
    }

    /// Connection ▸ Database Analysis: the selected database's.
    @objc func showDatabaseAnalysis(_ sender: Any?) {
        guard let connection = connectedSelection, let database = selectedDatabase else { return }
        workspace.openAnalysis(in: connection, database: database)
    }

    /// Connection ▸ Slow Log.
    @objc func showSlowLog(_ sender: Any?) {
        guard let connection = connectedSelection else { return }
        workspace.openSlowLog(in: connection)
    }

    /// Connection ▸ Pub/Sub.
    @objc func showPubSub(_ sender: Any?) {
        guard let connection = connectedSelection else { return }
        workspace.openPubSub(in: connection)
    }

    /// Connection ▸ Cluster Details: a cluster connection's only.
    @objc func showClusterDetails(_ sender: Any?) {
        guard let connection = connectedSelection, connection.isCluster else { return }
        workspace.openCluster(in: connection)
    }

    /// Connection ▸ Clients.
    @objc func showClients(_ sender: Any?) {
        guard let connection = connectedSelection else { return }
        workspace.openClients(in: connection)
    }

    /// Connection ▸ Server Configuration.
    @objc func showServerConfig(_ sender: Any?) {
        guard let connection = connectedSelection else { return }
        workspace.openServerConfig(in: connection)
    }

    // MARK: Database Analysis

    /// Tools ▸ New Analysis Report: a new report in the Database Analysis in front, or the selected database's.
    @objc func runDatabaseAnalysis(_ sender: Any?) {
        if let analysis = workspace.selectedTab?.analysis {
            analysis.run()
            return
        }
        guard let connection = connectedSelection, let database = selectedDatabase else { return }
        workspace.openAnalysis(in: connection, database: database).run()
    }

    /// Tools ▸ Stop Analysis.
    @objc func stopDatabaseAnalysis(_ sender: Any?) {
        workspace.selectedTab?.analysis?.cancel()
    }

    /// Tools ▸ Delete Analysis Report…: the report shown, once asked.
    @objc func deleteAnalysisReport(_ sender: Any?) {
        workspace.selectedTab?.analysis?.deleteReport()
    }

    // MARK: Slow Log

    /// Tools ▸ Configure Slow Log….
    @objc func configureSlowLog(_ sender: Any?) {
        guard let slowLog = workspace.selectedTab?.slowLog else { return }
        RedisSlowLogSettingsSheet.show(model: slowLog, over: window)
    }

    /// Tools ▸ Clear Slow Log…, once asked.
    @objc func clearSlowLog(_ sender: Any?) {
        workspace.selectedTab?.slowLog?.clear()
    }

    /// Tools ▸ Show Durations in Microseconds (else milliseconds).
    @objc func toggleSlowLogUnit(_ sender: Any?) {
        guard let slowLog = workspace.selectedTab?.slowLog else { return }
        slowLog.unit = slowLog.unit == .microseconds ? .milliseconds : .microseconds
    }

    /// Tools ▸ Refresh Automatically: the Slow Log's or the client list's auto-refresh.
    @objc func toggleToolAutoRefresh(_ sender: Any?) {
        if let slowLog = workspace.selectedTab?.slowLog { slowLog.autoRefresh.toggle() }
        if let clients = workspace.selectedTab?.clients { clients.autoRefresh.toggle() }
    }

    // MARK: Profiler

    /// Tools ▸ Start Profiler: on the connection in front, in the drawer.
    @objc func startProfiler(_ sender: Any?) {
        guard let connection = workspace.frontConnection, connection.session != nil else { return }
        workspace.drawer.show(.profiler)
        let profiler = workspace.drawer.profiler
        Task { await profiler.start(on: connection, controller: self) }
    }

    /// Tools ▸ Pause Profiler, or Resume Profiler when it's paused.
    @objc func pauseProfiler(_ sender: Any?) {
        let profiler = workspace.drawer.profiler
        if profiler.isPaused {
            Task { await profiler.resume() }
        } else {
            Task { await profiler.pause() }
        }
    }

    /// Tools ▸ Stop Profiler.
    @objc func stopProfiler(_ sender: Any?) {
        workspace.drawer.profiler.stop()
    }

    /// Tools ▸ Clear Profiler: empties its list.
    @objc func clearProfiler(_ sender: Any?) {
        workspace.drawer.profiler.clear()
    }

    /// Tools ▸ Save Profiler Log….
    @objc func saveProfilerLog(_ sender: Any?) {
        workspace.drawer.profiler.saveLog(over: window)
    }

    // MARK: Pub/Sub

    /// Tools ▸ Subscribe: to what the Pub/Sub form says.
    @objc func subscribeToChannels(_ sender: Any?) {
        guard let pubSub = workspace.selectedTab?.pubSub else { return }
        Task { await pubSub.subscribe() }
    }

    /// Tools ▸ Unsubscribe from All.
    @objc func unsubscribeFromAll(_ sender: Any?) {
        workspace.selectedTab?.pubSub?.unsubscribeFromAll()
    }

    /// Tools ▸ Publish: the Pub/Sub form's message.
    @objc func publishMessage(_ sender: Any?) {
        guard let pubSub = workspace.selectedTab?.pubSub else { return }
        Task { await pubSub.publish() }
    }

    /// Tools ▸ Clear Messages.
    @objc func clearPubSubMessages(_ sender: Any?) {
        workspace.selectedTab?.pubSub?.clearMessages()
    }

    // MARK: Clients and settings

    /// Tools ▸ Kill Client…: the selected clients, once asked.
    @objc func killClient(_ sender: Any?) {
        workspace.selectedTab?.clients?.killSelected()
    }

    /// Tools ▸ Edit Setting…: the selected setting.
    @objc func editServerSetting(_ sender: Any?) {
        guard let config = workspace.selectedTab?.serverConfig, let entry = config.selectedEntry else { return }
        RedisServerSettingSheet.show(model: config, entry: entry)
    }

    /// Tools ▸ Rewrite Configuration File…, once asked.
    @objc func rewriteServerConfig(_ sender: Any?) {
        workspace.selectedTab?.serverConfig?.rewrite()
    }

    // MARK: The overview

    /// View ▸ Overview Updates ▸ Every 5 Seconds (the item's tag is the seconds).
    @objc func setOverviewInterval(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, item.tag > 0 else { return }
        workspace.overview.interval = TimeInterval(item.tag)
    }
}

/// Keeps the toolbar's Analysis ▾ menu to what the connection in front has: Cluster Details only for a cluster.
final class RedisToolsMenuDelegate: NSObject, NSMenuDelegate {
    static let shared = RedisToolsMenuDelegate()

    func menuNeedsUpdate(_ menu: NSMenu) {
        let controller = NSApp.mainWindow?.windowController as? RedisWindowController
        let isCluster = controller?.selectedConnection?.isCluster == true
        for item in menu.items where item.action == #selector(RedisWindowController.showClusterDetails(_:)) {
            item.isHidden = !isCluster
        }
    }
}
