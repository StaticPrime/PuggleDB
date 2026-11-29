import AppKit
import Observation
import PuggleDBKit

/// What every Redis tab's model has, whatever kind of tab it is: the connection it works on, the window for its sheets
/// and alerts, and a way to refresh it and to stop as the tab closes. Each kind of tab's model conforms
/// (`RedisTab.Kind`); one that works in a logical database conforms to `RedisDatabaseTabModel`.
protocol RedisTabModel: AnyObject {
    /// The connection it works on. Its session (`connection.session`) changes when the connection is lost and Retry
    /// connects again, so read it each time rather than keeping it.
    var connection: RedisOpenConnection { get }
    /// The window, for sheets and alerts. Set by the workspace as the tab opens.
    var hostWindow: NSWindow? { get set }
    /// Refresh (⌘R) while the tab is in front: reads what it shows again.
    func refresh()
    /// Stops what the tab is doing as it closes: its polling, its subscriptions, and the connections of its own
    /// (`RedisSession.openConnection`), which it closes.
    func close()
}

/// A tab that works in one logical database: the Browser, a Workbench, Search and Database Analysis.
protocol RedisDatabaseTabModel: RedisTabModel {
    /// The logical database (0 in a cluster).
    var database: Int { get }
    /// Moves the tab to another logical database: the toolbar's database picker and Connection ▸ Switch Database.
    /// The workspace only asks when no tab of the same kind shows that database already (it selects that one instead,
    /// see `RedisWorkspaceModel.switchDatabase(of:to:)`). The tab reads what it shows again, in the new database.
    func switchDatabase(to database: Int)
}

/// One tab in a Redis window. Each kind of tab has its own model (the area that owns it builds it) and its own view
/// (see `RedisWorkspaceView.tabContent`).
@Observable
final class RedisTab: Identifiable, TabStripTab {
    enum Kind {
        /// A logical database's keys, and the selected key's value (Browser area).
        case browser(RedisBrowserModel)
        /// Commands typed and run, with their results (Workbench area).
        case workbench(RedisWorkbenchModel)
        /// A logical database's search indexes, and searches on them (Search area).
        case search(RedisSearchModel)
        /// What a logical database's keys use, with tips (Tools area).
        case analysis(RedisAnalysisModel)
        /// The server's slow commands (Tools area).
        case slowLog(RedisSlowLogModel)
        /// Channels to subscribe and publish to (Tools area).
        case pubSub(RedisPubSubModel)
        /// A cluster's nodes and slots (Tools area).
        case cluster(RedisClusterModel)
        /// The clients connected to the server (Tools area).
        case clients(RedisClientsModel)
        /// The server's configuration (Tools area).
        case serverConfig(RedisServerConfigModel)
    }

    /// The kinds of tab, without their models: for finding a tab of a kind, and for what every tab of a kind shares
    /// (its title and icon).
    enum Category: CaseIterable {
        case browser, workbench, search, analysis, slowLog, pubSub, cluster, clients, serverConfig

        var title: String {
            switch self {
            case .browser: "Browser"
            case .workbench: "Workbench"
            case .search: "Search"
            case .analysis: "Database Analysis"
            case .slowLog: "Slow Log"
            case .pubSub: "Pub/Sub"
            case .cluster: "Cluster Details"
            case .clients: "Clients"
            case .serverConfig: "Server Configuration"
            }
        }

        var symbol: String {
            switch self {
            case .browser: "key.horizontal"
            case .workbench: "chevron.left.forwardslash.chevron.right"
            case .search: "text.magnifyingglass"
            case .analysis: "chart.pie"
            case .slowLog: "tortoise"
            case .pubSub: "dot.radiowaves.left.and.right"
            case .cluster: "circle.hexagongrid"
            case .clients: "person.2"
            case .serverConfig: "slider.horizontal.3"
            }
        }

        /// Whether a tab of this kind works in one logical database (one per database for the Browser, Search and
        /// Database Analysis; any number of Workbenches); the others are about the whole server, one per connection.
        var isPerDatabase: Bool {
            switch self {
            case .browser, .workbench, .search, .analysis: true
            case .slowLog, .pubSub, .cluster, .clients, .serverConfig: false
            }
        }
    }

    let id = UUID()
    let kind: Kind
    let connection: RedisOpenConnection
    /// The saved query it was opened from, if any.
    var savedQueryID: UUID?

    init(kind: Kind, connection: RedisOpenConnection) {
        self.kind = kind
        self.connection = connection
    }

    var category: Category {
        switch kind {
        case .browser: .browser
        case .workbench: .workbench
        case .search: .search
        case .analysis: .analysis
        case .slowLog: .slowLog
        case .pubSub: .pubSub
        case .cluster: .cluster
        case .clients: .clients
        case .serverConfig: .serverConfig
        }
    }

    /// The tab's model, whatever its kind.
    var model: any RedisTabModel {
        switch kind {
        case .browser(let model): model
        case .workbench(let model): model
        case .search(let model): model
        case .analysis(let model): model
        case .slowLog(let model): model
        case .pubSub(let model): model
        case .cluster(let model): model
        case .clients(let model): model
        case .serverConfig(let model): model
        }
    }

    /// The logical database it works in; nil for a tool about the whole server.
    var database: Int? { (model as? any RedisDatabaseTabModel)?.database }

    var browser: RedisBrowserModel? {
        if case .browser(let model) = kind { model } else { nil }
    }

    var workbench: RedisWorkbenchModel? {
        if case .workbench(let model) = kind { model } else { nil }
    }

    var search: RedisSearchModel? {
        if case .search(let model) = kind { model } else { nil }
    }

    /// "Browser", "Workbench", "Slow Log"…
    var title: String { category.title }

    /// What it's in: "db0 · Pug Cache", or the connection alone for a tool about the whole server.
    var subtitle: String {
        database.map { "db\($0) · \(connection.name)" } ?? connection.name
    }

    /// Where it is, for the window's subtitle: "db0 · Browser", "Slow Log".
    var location: String {
        database.map { "db\($0) · \(title)" } ?? title
    }

    var symbol: String { category.symbol }

    /// Stops what the tab is doing, as it closes.
    func close() {
        model.close()
    }
}
