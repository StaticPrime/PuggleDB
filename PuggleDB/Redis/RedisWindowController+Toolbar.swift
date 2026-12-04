import AppKit
import PuggleDBKit
import SwiftUI

/// The Redis window's toolbar: Connect and the sidebar button over the sidebar; then Disconnect, the database picker,
/// Browser, Workbench, Search and the Analysis menu; the overview of the connection in front and Pub/Sub on the right;
/// and over the inspector, Tips and Operations. It can be customized, like the other windows' toolbars. Each button is
/// a menu command's, so it's enabled when the command is (`validateToolbarItem`). When the window runs short of room,
/// Disconnect goes to the » menu first and Analysis and the overview last.
extension RedisWindowController {
    enum ToolbarItem {
        static let connect = NSToolbarItem.Identifier("Connect")
        static let disconnect = NSToolbarItem.Identifier("Disconnect")
        static let database = NSToolbarItem.Identifier("Database")
        static let browser = NSToolbarItem.Identifier("Browser")
        static let workbench = NSToolbarItem.Identifier("Workbench")
        static let search = NSToolbarItem.Identifier("Search")
        static let analysis = NSToolbarItem.Identifier("Analysis")
        static let overview = NSToolbarItem.Identifier("Overview")
        static let pubSub = NSToolbarItem.Identifier("PubSub")
        static let tips = NSToolbarItem.Identifier("Tips")
        static let operations = NSToolbarItem.Identifier("Operations")
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ToolbarItem.connect, .toggleSidebar, .sidebarTrackingSeparator, ToolbarItem.disconnect, ToolbarItem.database, ToolbarItem.browser,
         ToolbarItem.workbench, ToolbarItem.search, ToolbarItem.analysis, .flexibleSpace, ToolbarItem.overview, ToolbarItem.pubSub,
         .inspectorTrackingSeparator, ToolbarItem.tips, ToolbarItem.operations]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space, .flexibleSpace]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case ToolbarItem.connect:
            toolbarButton(identifier, "Connect", "powerplug", "Connection Manager (⌘N)", #selector(showConnectionManager(_:)))
        case ToolbarItem.disconnect:
            toolbarButton(identifier, "Disconnect", "eject", "Disconnect the Selected Connection (⌃⌥D)", #selector(disconnectSelected(_:)),
                          priority: .low)
        case ToolbarItem.database:
            databaseToolbarItem(identifier)
        case ToolbarItem.browser:
            toolbarButton(identifier, "Browser", RedisTab.Category.browser.symbol, "Open the Browser on the Selected Database (⌥⌘B)",
                          #selector(openBrowser(_:)))
        case ToolbarItem.workbench:
            toolbarButton(identifier, "Workbench", RedisTab.Category.workbench.symbol, "New Workbench on the Selected Database (⌥⌘N)",
                          #selector(newConsole(_:)))
        case ToolbarItem.search:
            toolbarButton(identifier, "Search", RedisTab.Category.search.symbol, "Search Indexes (⇧⌘F)", #selector(showSearchIndexes(_:)))
        case ToolbarItem.analysis:
            analysisToolbarItem(identifier)
        case ToolbarItem.overview:
            overviewToolbarItem(identifier)
        case ToolbarItem.pubSub:
            toolbarButton(identifier, "Pub/Sub", RedisTab.Category.pubSub.symbol, "Subscribe to Channels and Publish to Them",
                          #selector(showPubSub(_:)))
        case ToolbarItem.tips:
            toolbarButton(identifier, "Tips", "lightbulb", "Show or Hide Tips (⌥⌘0)", #selector(toggleTips(_:)))
        case ToolbarItem.operations:
            makeOperationsItem(identifier, willBeInserted: flag)
        default:
            nil
        }
    }

    private func toolbarButton(_ identifier: NSToolbarItem.Identifier, _ label: String, _ symbol: String, _ tooltip: String,
                               _ action: Selector, priority: NSToolbarItem.VisibilityPriority = .standard) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.paletteLabel = label
        item.toolTip = tooltip
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        item.isBordered = true
        item.visibilityPriority = priority
        return item
    }

    /// The database picker: the logical database in front, the others to switch to, and the Read-Only lock.
    private func databaseToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "Database"
        item.paletteLabel = "Database"
        item.toolTip = "The Logical Database in Front, and the Others to Switch To"
        item.view = NSHostingView(rootView: RedisDatabaseToolbarView(workspace: workspace) { [weak self] database in
            self?.chooseDatabase(database)
        })
        return item
    }

    /// The tools Analysis ▾ lists, in its order.
    static let analysisTools: [(title: String, symbol: String, action: Selector)] = [
        ("Database Analysis", RedisTab.Category.analysis.symbol, #selector(showDatabaseAnalysis(_:))),
        ("Slow Log", RedisTab.Category.slowLog.symbol, #selector(showSlowLog(_:))),
        ("Cluster Details", RedisTab.Category.cluster.symbol, #selector(showClusterDetails(_:))),
        ("Clients", RedisTab.Category.clients.symbol, #selector(showClients(_:))),
        ("Server Configuration", RedisTab.Category.serverConfig.symbol, #selector(showServerConfig(_:))),
    ]

    /// Analysis ▾: the tools about a database's keys and the server, in a menu. It's enabled when one of them can open.
    private func analysisToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = RedisMenuToolbarItem(itemIdentifier: identifier)
        item.isEnabledNow = { [weak self] in
            guard let self else { return false }
            return Self.analysisTools.contains { self.canPerform($0.action) }
        }
        item.label = "Analysis"
        item.paletteLabel = "Analysis"
        item.toolTip = "Database Analysis, the Slow Log, Cluster Details, Clients and the Server’s Configuration"
        item.image = NSImage(systemSymbolName: "chart.bar.xaxis", accessibilityDescription: "Analysis")
        item.showsIndicator = true
        // The server's tools (clients, the slow log, its configuration): a main tool, like a SQL window's Status.
        item.visibilityPriority = .high
        let menu = NSMenu(title: "Analysis")
        menu.delegate = RedisToolsMenuDelegate.shared
        for (title, symbol, action) in Self.analysisTools {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
            menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menu.addItem(menuItem)
        }
        item.menu = menu
        return item
    }

    /// The overview of the connection in front (the Tools area's `RedisOverviewStrip`).
    private func overviewToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "Overview"
        item.paletteLabel = "Overview"
        item.toolTip = "The Connection in Front at a Glance"
        item.view = NSHostingView(rootView: RedisOverviewStrip(workspace: workspace))
        // The strip is two short rows of numbers, so it keeps its place beside the buttons (it's what the window is
        // for at a glance) rather than being the first to go to the toolbar's » menu.
        item.visibilityPriority = .high
        return item
    }
}

/// A toolbar button with a menu that's enabled while `isEnabledNow` says so (the toolbar checks it as it checks its
/// buttons).
final class RedisMenuToolbarItem: NSMenuToolbarItem {
    var isEnabledNow: (() -> Bool)?

    override func validate() {
        isEnabled = isEnabledNow?() ?? true
    }
}

/// The toolbar's database picker: the logical database in front (the selected tab's, else the explorer's) with how
/// many keys it holds, and every other database to switch to; then a lock when the connection is read-only. (A
/// production connection says so in its tabs' headers, once.)
struct RedisDatabaseToolbarView: View {
    let workspace: RedisWorkspaceModel
    let choose: (Int) -> Void

    var body: some View {
        let connection = workspace.frontConnection
        HStack(spacing: 6) {
            if let connection, connection.session != nil {
                let current = workspace.frontDatabase ?? connection.profile.database
                Picker("Database", selection: Binding(get: { current }, set: { choose($0) })) {
                    ForEach(RedisWindowController.databaseChoices(for: connection, including: current), id: \.self) { database in
                        Text(RedisWindowController.databaseTitle(database, in: connection)).tag(database)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(connection.databaseCount < 2)
                .help(connection.databaseCount < 2 ? "A cluster has only database 0." : "Switch the tab in front to another logical database")
            } else {
                Picker("Database", selection: .constant(0)) {
                    Text(connection == nil ? "No Database" : "Not Connected").tag(0)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(true)
            }
            if connection?.isReadOnly == true {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .help("A read-only connection: PuggleDB changes nothing on it.")
                    .accessibilityLabel("Read-only connection")
            }
        }
        .padding(.horizontal, 2)
    }
}
