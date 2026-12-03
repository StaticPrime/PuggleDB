import AppKit
import PuggleDBKit
import SwiftUI

/// What a MySQL window adds to the shared SQL toolbar: after Disconnect, the database picker (Connection ▸ Use Database
/// ▸ in the menu bar), Run (⌘↩) and Explain (⇧⌘E); on the right, the Aurora badge, which says whether the connection in
/// front reached the cluster's writer or a reader, and “Waking Up” while a paused serverless instance wakes. Each button
/// is a menu command's, so it's enabled when the command is.
extension MySQLWindowController {
    enum MySQLToolbarItem {
        static let database = NSToolbarItem.Identifier("MySQLDatabase")
        static let run = NSToolbarItem.Identifier("Run")
        static let explain = NSToolbarItem.Identifier("Explain")
        static let aurora = NSToolbarItem.Identifier("AuroraStatus")
    }

    /// One of the window's own toolbar items; nil for an identifier that isn't one, and for the Aurora badge in the
    /// customization palette (`willBeInserted` false) of a window with no Aurora connection.
    func makeMySQLToolbarItem(_ identifier: NSToolbarItem.Identifier, willBeInserted: Bool) -> NSToolbarItem? {
        switch identifier {
        case MySQLToolbarItem.database:
            databaseToolbarItem(identifier)
        case MySQLToolbarItem.run:
            toolbarButton(identifier, "Run", "play.fill", "Run the Selection, or the Statement at the Cursor (⌘↩)", #selector(runQuery(_:)))
        case MySQLToolbarItem.explain:
            toolbarButton(identifier, "Explain", "point.3.connected.trianglepath.dotted", "Explain the Selection, or the Statement at the Cursor (⇧⌘E)",
                          #selector(explainQuery(_:)))
        case MySQLToolbarItem.aurora:
            willBeInserted || showsAuroraCommands ? auroraToolbarItem(identifier) : nil
        default:
            nil
        }
    }

    /// The database picker: the database in front, and the connection's others to use instead.
    private func databaseToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "Database"
        item.paletteLabel = "Database"
        item.toolTip = "The Database in Front, and the Others to Use"
        item.view = NSHostingView(rootView: MySQLDatabaseToolbarView(workspace: workspace) { [weak self] database in
            self?.chooseDatabase(database)
        })
        return item
    }

    /// The Aurora badge, for the connection in front.
    private func auroraToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        // The badge says what it is; under it, a label would stay when there's no badge to show.
        item.label = ""
        item.paletteLabel = "Aurora Status"
        item.toolTip = "The Aurora Instance the Connection in Front Reached"
        item.view = NSHostingView(rootView: MySQLAuroraBadge(workspace: workspace, mySQL: mySQL) { [weak self] in
            guard let self, canPerform(#selector(showAuroraCluster(_:))) else { return }
            showAuroraCluster(nil)
        })
        item.visibilityPriority = .high
        followAuroraBadge(item)
        return item
    }

    /// Whether the Aurora badge has something to say about the connection in front: it's waking up, or it's connected to
    /// Aurora and the instance it reached is known.
    var showsAuroraBadge: Bool {
        guard let connection = workspace.frontConnection else { return false }
        return mySQL.isWakingUp(connection) || (connection.isAurora && connection.session != nil && mySQL.auroraInstance(of: connection) != nil)
    }

    /// The badge's toolbar item is hidden while it has nothing to say (macOS 15 and later can hide a toolbar item), so it
    /// takes no room.
    private func followAuroraBadge(_ item: NSToolbarItem) {
        guard #available(macOS 15.0, *) else { return }
        withObservationTracking {
            item.isHidden = !showsAuroraBadge
        } onChange: { [weak self, weak item] in
            DispatchQueue.main.async {
                guard let self, let item else { return }
                self.followAuroraBadge(item)
            }
        }
    }

    // MARK: Use Database

    /// Whether one of the window's own toolbar and menu commands can run now; nil for a command that isn't one.
    func canPerformMySQLToolbarCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(useDatabase(_:)): canChooseDatabase
        default: nil
        }
    }

    /// Whether the database in front can be changed: the connection in front is connected and has databases, and the
    /// selected tab (if it works in a database) can move to another, as a console can.
    var canChooseDatabase: Bool {
        guard let connection = workspace.frontConnection, connection.session != nil, !(connection.databases ?? []).isEmpty else { return false }
        if let model = workspace.selectedTab?.model as? any RelationalDatabaseTabModel { return model.switchesDatabases }
        return true
    }

    /// Connection ▸ Use Database ▸ (the database is the item's `representedObject`).
    @objc func useDatabase(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, item.submenu == nil, let name = item.representedObject as? String else { return }
        chooseDatabase(name)
    }

    /// The toolbar's database picker and Connection ▸ Use Database ▸: the selected tab moves to the database (a
    /// console runs `USE`); with no tab working in a database selected, the database is selected in the explorer, so
    /// New Console and the other commands act on it.
    func chooseDatabase(_ name: String) {
        guard canChooseDatabase, let connection = workspace.frontConnection else { return }
        if let tab = workspace.selectedTab, tab.database != nil {
            workspace.switchDatabase(of: tab, to: name)
            return
        }
        workspace.treeSelection = .node(connection.id, databaseNode(named: name, in: connection))
    }

    /// The explorer's node for a database: the one it has read, else one like it (the window's commands act on its
    /// database either way).
    func databaseNode(named name: String, in connection: RelationalOpenConnection) -> RelationalExplorerNode {
        let read = (connection.explorerRoots ?? []) + connection.explorerChildren.values.joined()
        return read.first { $0.kind == RelationalExplorerKinds.database && $0.database == name }
            ?? RelationalExplorerNode(id: "db:" + name, kind: RelationalExplorerKinds.database, title: name, symbol: "cylinder", isExpandable: true,
                                      database: name)
    }

    /// The databases the picker and the menu offer, the user's first and then the system's, with the one in front
    /// included even when the list doesn't have it.
    static func databaseChoices(for connection: RelationalOpenConnection, including current: String?) -> (user: [String], system: [String]) {
        let databases = connection.databases ?? []
        var user = databases.filter { !$0.isSystem }.map(\.name)
        let system = connection.saved.relationalSettings.hidesSystemObjects ? [] : databases.filter(\.isSystem).map(\.name)
        if let current, !current.isEmpty, !user.contains(current), !system.contains(current) { user.insert(current, at: 0) }
        return (user, system)
    }
}

/// The toolbar's database picker: the database in front (the selected tab's, else the explorer's, else the connection's
/// own), and the connection's other databases to use instead; then a Production capsule and a lock when they apply.
struct MySQLDatabaseToolbarView: View {
    let workspace: RelationalWorkspaceModel
    let choose: (String) -> Void

    var body: some View {
        let connection = workspace.frontConnection
        HStack(spacing: 6) {
            if let connection, connection.session != nil, connection.databases != nil {
                let current = workspace.frontDatabase ?? ""
                let choices = MySQLWindowController.databaseChoices(for: connection, including: current)
                let canChange = (workspace.selectedTab?.model as? any RelationalDatabaseTabModel)?.switchesDatabases ?? true
                Picker("Database", selection: Binding(get: { current }, set: { choose($0) })) {
                    if current.isEmpty { Text("No Database").tag("") }
                    ForEach(choices.user, id: \.self) { name in Text(name).tag(name) }
                    if !choices.system.isEmpty {
                        Divider()
                        ForEach(choices.system, id: \.self) { name in Text(name).tag(name) }
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(!canChange || choices.user.count + choices.system.count == 0)
                .help(canChange ? "Use another database: the console in front runs USE, or the explorer selects it"
                      : "The tab in front shows this database’s table: open a console to use another database")
                .accessibilityLabel("Database")
            } else {
                Picker("Database", selection: .constant("")) {
                    Text(connection == nil ? "No Database" : (connection?.session == nil ? "Not Connected" : "Listing Databases…")).tag("")
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(true)
                .accessibilityLabel("Database")
            }
            if connection?.isProduction == true {
                Text("Production")
                    .font(.db(10.5, .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Theme.connectionColor(.red) ?? Theme.danger))
                    .help("A production connection: PuggleDB asks before every change, and bulk changes are confirmed by typing the connection’s name.")
                    .accessibilityLabel("Production connection")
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

/// The toolbar's Aurora badge, for the connection in front when its server is Amazon Aurora: Writer or Reader (which
/// the instance it reached is, its name in the help tag), or Waking Up while a paused serverless instance wakes for it.
/// Clicking it opens the cluster view. Nothing shows for a plain MySQL server, or before Aurora answers.
struct MySQLAuroraBadge: View {
    let workspace: RelationalWorkspaceModel
    let mySQL: MySQLWorkspaceModel
    let open: () -> Void

    /// Whether the badge draws a capsule of its own: before macOS 26, whose toolbar puts each item in one.
    static var drawsCapsule: Bool {
        if #available(macOS 26.0, *) { false } else { true }
    }

    var body: some View {
        // The toolbar measures the item's view even while the item is hidden, and logs a warning about a view of no size,
        // which a badge with nothing to say would be: a clear point keeps its size.
        ZStack {
            Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
            content
        }
    }

    @ViewBuilder private var content: some View {
        if let connection = workspace.frontConnection {
            if mySQL.isWakingUp(connection) {
                badge(text: "Waking Up", symbol: nil, color: Theme.warning, filled: false,
                      help: mySQL.wakingSentence(of: connection) ?? "Waking the database up…",
                      label: "Aurora is waking the database up")
            } else if connection.isAurora, connection.session != nil, let instance = mySQL.auroraInstance(of: connection) {
                let role = instance.isWriter ? "Writer" : "Reader"
                badge(text: role, symbol: instance.isWriter ? "pencil.circle.fill" : "book.circle.fill",
                      color: instance.isWriter ? Theme.accent : Theme.textSecondary, filled: instance.isWriter,
                      help: "Connected to \(instance.serverID), the cluster’s \(role.lowercased()) (Aurora MySQL \(instance.auroraVersion)). Click to see the cluster.",
                      label: "Aurora \(role.lowercased()), \(instance.serverID)")
            }
        }
    }

    private func badge(text: String, symbol: String?, color: Color, filled: Bool, help: String, label: String) -> some View {
        Button(action: open) {
            HStack(spacing: 4) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                } else {
                    ProgressView().controlSize(.mini)
                }
                Text(text).font(.db(11.5, .semibold))
            }
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Self.drawsCapsule ? Capsule().fill(color.opacity(filled ? 0.16 : 0.1)) : nil)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(help)
        .accessibilityLabel(label)
    }
}

/// Connection ▸ Use Database ▸ (a MySQL window's): its submenu lists the databases of the connection in front as it
/// opens. Its own action only makes it a MySQL window's item.
final class MySQLDatabaseMenu: NSObject, NSMenuDelegate {
    static let shared = MySQLDatabaseMenu()

    /// The submenu, for MenuBuilder.
    static func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "Use Database")
        menu.delegate = shared
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let controller = NSApp.mainWindow?.windowController as? MySQLWindowController
            ?? (NSApp.delegate as? AppDelegate)?.app?.mySQLWindows.first
        guard let workspace = controller?.workspace, let connection = workspace.frontConnection, connection.session != nil else {
            menu.addItem(NSMenuItem(title: "Not Connected", action: nil, keyEquivalent: ""))
            return
        }
        let current = workspace.frontDatabase
        let choices = MySQLWindowController.databaseChoices(for: connection, including: current)
        for (index, names) in [choices.user, choices.system].enumerated() where !names.isEmpty {
            if index > 0, !menu.items.isEmpty { menu.addItem(.separator()) }
            for name in names {
                let item = NSMenuItem(title: name, action: #selector(MySQLWindowController.useDatabase(_:)), keyEquivalent: "")
                item.representedObject = name
                item.state = name == current ? .on : .off
                menu.addItem(item)
            }
        }
        if menu.items.isEmpty { menu.addItem(NSMenuItem(title: "No Databases", action: nil, keyEquivalent: "")) }
    }
}
