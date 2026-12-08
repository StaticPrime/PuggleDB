import AppKit
import PuggleDBKit

/// The database windows: finding what's open in them, opening them, and sending each new connection to the right one
/// (the rules are `WindowRouting`'s).
extension AppModel {
    // MARK: What's open

    /// The window in front (the key one when PuggleDB is active).
    var frontmostWindow: DatabaseWindowController? { windows.first }

    /// The frontmost window that shows a kind's connections (a SQL Server window for Azure SQL Database).
    func frontmostWindow(of kind: DatabaseKind) -> DatabaseWindowController? {
        windows.first { $0.kind == kind.windowKind }
    }

    /// The MongoDB windows, the one in front first.
    var mongoWindows: [MainWindowController] { windows.compactMap { $0 as? MainWindowController } }

    /// The PostgreSQL windows, the one in front first.
    var postgresWindows: [PostgresWindowController] { windows.compactMap { $0 as? PostgresWindowController } }

    /// The Redis windows, the one in front first.
    var redisWindows: [RedisWindowController] { windows.compactMap { $0 as? RedisWindowController } }

    /// The SQL windows (SQL Server's, and the SQL databases' to come), the one in front first.
    var relationalWindows: [RelationalWindowController] { windows.compactMap { $0 as? RelationalWindowController } }

    /// The SQL Server windows (which Azure SQL Database connections open in too), the one in front first.
    var sqlServerWindows: [SQLServerWindowController] { windows.compactMap { $0 as? SQLServerWindowController } }

    /// The MySQL windows (which MySQL and Amazon Aurora MySQL connections open in), the one in front first.
    var mySQLWindows: [MySQLWindowController] { windows.compactMap { $0 as? MySQLWindowController } }

    /// The SQLite windows, the one in front first.
    var sqliteWindows: [SQLiteWindowController] { windows.compactMap { $0 as? SQLiteWindowController } }

    /// The Amazon Redshift windows, the one in front first.
    var redshiftWindows: [RedshiftWindowController] { windows.compactMap { $0 as? RedshiftWindowController } }

    /// The Amazon DynamoDB windows, the one in front first.
    var dynamoDBWindows: [DynamoDBWindowController] { windows.compactMap { $0 as? DynamoDBWindowController } }

    /// Every MongoDB connection open in a window (connecting, connected or failed), the frontmost window's first.
    var mongoConnections: [OpenConnection] { mongoWindows.flatMap(\.workspace.connections) }

    /// A MongoDB connection, in whichever window has it.
    func openConnection(_ id: ConnectionProfile.ID) -> OpenConnection? {
        mongoWindows.lazy.compactMap { $0.workspace.connection(id) }.first
    }

    /// A PostgreSQL connection, in whichever window has it.
    func openPostgresConnection(_ id: ConnectionProfile.ID) -> PostgresOpenConnection? {
        postgresWindows.lazy.compactMap { $0.workspace.connection(id) }.first
    }

    /// A Redis connection, in whichever window has it.
    func openRedisConnection(_ id: ConnectionProfile.ID) -> RedisOpenConnection? {
        redisWindows.lazy.compactMap { $0.workspace.connection(id) }.first
    }

    /// A SQL connection (SQL Server's, Azure SQL Database's…), in whichever window has it.
    func openRelationalConnection(_ id: ConnectionProfile.ID) -> RelationalOpenConnection? {
        relationalWindows.lazy.compactMap { $0.workspace.connection(id) }.first
    }

    /// An Amazon DynamoDB connection, in whichever window has it.
    func openDynamoDBConnection(_ id: ConnectionProfile.ID) -> DynamoDBOpenConnection? {
        dynamoDBWindows.lazy.compactMap { $0.workspace.connection(id) }.first
    }

    /// The window a connection is open in (connecting, connected or failed), if any.
    func window(showing id: ConnectionProfile.ID) -> DatabaseWindowController? {
        windows.first { $0.hasConnection(id) }
    }

    /// Whether a connection is open in any window: the Connection Manager's "Connected".
    func isConnected(_ id: ConnectionProfile.ID) -> Bool {
        window(showing: id) != nil
    }

    // MARK: Windows coming and going

    /// A window came in front: it's first in `windows`, and its kind is the one PuggleDB opens with next time.
    func windowCameForward(_ window: DatabaseWindowController) {
        moveToFront(window)
        if settings.lastWindowKind != window.kind { settings.lastWindowKind = window.kind }
    }

    /// A window is closing: its connections are disconnected and it's forgotten. Its frame autosave name is let go of,
    /// for the next window of its kind.
    func windowWillClose(_ window: DatabaseWindowController) {
        window.disconnectAll()
        window.window?.setFrameAutosaveName("")
        forget(window)
        // AppKit is still closing it: the controller lives until it has.
        DispatchQueue.main.async { withExtendedLifetime(window) {} }
    }

    /// Opens a new, empty window of a kind (a SQL Server one for Azure SQL Database: `DatabaseKind.windowKind`), in
    /// front. The first window of a kind goes where that kind's window was last (its frame autosave name); another
    /// cascades from the window it came from (`source`, else the frontmost).
    @discardableResult
    func openWindow(_ connectionKind: DatabaseKind, from source: NSWindow? = nil) -> DatabaseWindowController {
        let kind = connectionKind.windowKind
        let isFirstOfKind = !windows.contains { $0.kind == kind }
        let controller = makeWindow(kind)
        if let window = controller.window {
            if isFirstOfKind {
                window.center()
                window.setFrameAutosaveName(DatabaseWindowController.frameAutosaveName(for: kind))
            } else if let from = source ?? frontmostWindow?.window {
                window.setFrame(NSRect(origin: window.frame.origin, size: from.frame.size), display: false)
                window.cascadeTopLeft(from: from.cascadeTopLeft(from: .zero))
            } else {
                window.center()
            }
        }
        moveToFront(controller)
        controller.bringForward()
        return controller
    }

    /// Window ▸ PuggleDB, and the Dock icon: the window in front comes forward, or a window opens (of `kind`, else the
    /// kind used last) when there's none.
    @discardableResult
    func showFrontmostWindow(opening kind: DatabaseKind? = nil) -> DatabaseWindowController {
        if let window = frontmostWindow {
            window.bringForward()
            return window
        }
        return openWindow(kind ?? settings.lastWindowKind)
    }

    /// A new window for a kind of database: SQL Server and Azure SQL Database connections share SQL Server windows, and
    /// Amazon Aurora MySQL and MySQL connections MySQL windows.
    private func makeWindow(_ kind: DatabaseKind) -> DatabaseWindowController {
        switch kind {
        case .mongoDB: MainWindowController(app: self)
        case .postgreSQL: PostgresWindowController(app: self)
        case .redis: RedisWindowController(app: self)
        case .sqlServer, .azureSQL: SQLServerWindowController(app: self)
        case .mySQL, .auroraMySQL, .mariaDB: MySQLWindowController(app: self)
        case .sqlite: SQLiteWindowController(app: self)
        case .snowflake: SnowflakeWindowController(app: self)
        case .redshift: RedshiftWindowController(app: self)
        case .dynamoDB: DynamoDBWindowController(app: self)
        }
    }

    // MARK: Connecting

    /// Opens saved connections, each in the window the rules pick (see `WindowRouting`), and brings that window
    /// forward with the connection selected. `source` is the window they're connected from (the one the Connection
    /// Manager is over); `inNewWindow` is its "Open in a new window". Connections of the source's kind go first, so an
    /// empty window takes them before it would be replaced; the others of a kind of window join the first one's
    /// window (Azure SQL Database's join SQL Server's). The window the last one went to ends up in front, and is
    /// returned.
    @discardableResult
    func connect(_ connections: [SavedConnection], from source: NSWindow?, inNewWindow: Bool) -> DatabaseWindowController? {
        let sourceKind = windows.first { $0.window === source }?.kind
        let ordered = connections.filter { $0.kind.windowKind == sourceKind } + connections.filter { $0.kind.windowKind != sourceKind }
        var placed: [DatabaseKind: DatabaseWindowController] = [:]
        var last: DatabaseWindowController?
        for saved in ordered {
            let window = if let earlier = placed[saved.kind.windowKind] {
                connect(saved, from: earlier.window, inNewWindow: false)
            } else {
                connect(saved, from: source, inNewWindow: inNewWindow)
            }
            placed[saved.kind.windowKind] = window
            last = window
        }
        return last
    }

    /// Opens one saved connection where the rules say (in a window of its window kind), and returns its window.
    @discardableResult
    func connect(_ saved: SavedConnection, from source: NSWindow?, inNewWindow: Bool) -> DatabaseWindowController {
        let sourceIndex = source.flatMap { source in windows.firstIndex { $0.window === source } }
        let route = WindowRouting.route(windows: windows.map { WindowRouting.Window(kind: $0.kind, isEmpty: !$0.hasConnections) },
                                        from: sourceIndex, kind: saved.kind.windowKind, opensInNewWindow: inNewWindow,
                                        openIn: windows.firstIndex { $0.hasConnection(saved.id) })
        let target: DatabaseWindowController
        switch route {
        case .thisWindow:
            target = sourceIndex.map { windows[$0] } ?? openWindow(saved.kind, from: source)
        case .otherWindow(let index):
            target = windows[index]
        case .newWindow:
            target = openWindow(saved.kind, from: source)
        case .replaceThisWindow:
            target = replace(sourceIndex.map { windows[$0] }, with: saved.kind)
        }
        target.open(saved)
        target.bringForward()
        return target
    }

    /// A new window of `kind` in the place of an empty window of another kind, which closes.
    private func replace(_ old: DatabaseWindowController?, with kind: DatabaseKind) -> DatabaseWindowController {
        guard let old, let oldWindow = old.window else { return openWindow(kind) }
        let frame = oldWindow.frame
        let replacement = openWindow(kind, from: oldWindow)
        replacement.window?.setFrame(frame, display: true)
        forget(old)
        // Its sheet (the Connection Manager) has just ended: it closes once that's done, its controller kept until then
        // so its closing lets go of its frame autosave name.
        DispatchQueue.main.async { old.close() }
        return replacement
    }

    /// Before connections are deleted: each window that has one of them open asks what its Disconnect asks, one after
    /// another, coming forward when it asks; `go` runs once everything's answered, and not when a question is cancelled.
    func askBeforeDisconnecting(_ ids: [ConnectionProfile.ID], then go: @escaping () -> Void) {
        let asking = ids.flatMap { id in windows.filter { $0.hasConnection(id) }.map { (window: $0, id: id) } }
        func ask(_ index: Int) {
            guard index < asking.count else { return go() }
            var answered = false
            asking[index].window.askBeforeDisconnecting(asking[index].id) {
                answered = true
                ask(index + 1)
            }
            if !answered { asking[index].window.bringForward() }
        }
        ask(0)
    }

    /// Disconnects a connection from whichever window has it (it's being deleted).
    func disconnect(_ id: ConnectionProfile.ID) {
        for window in mongoWindows where window.workspace.connection(id) != nil { window.workspace.disconnect(id) }
        for window in postgresWindows where window.workspace.connection(id) != nil { window.workspace.disconnect(id) }
        for window in redisWindows where window.workspace.connection(id) != nil { window.workspace.disconnect(id) }
        for window in relationalWindows where window.workspace.connection(id) != nil { window.workspace.disconnect(id) }
        for window in dynamoDBWindows where window.workspace.connection(id) != nil { window.workspace.disconnect(id) }
    }

    // MARK: Saved queries

    /// Opens a saved query in the window it belongs in: the one its connection is open in, else where connecting to
    /// it puts it (from the frontmost window); without a connection of its own, the frontmost window of its kind, on
    /// that window's selected tab or connection. Returns what went wrong, if anything.
    func load(_ query: SavedQuery) -> String? {
        let kind = query.body.databaseKind
        if let target = query.target {
            guard let id = target.connectionID, let saved = library[id] else {
                return "Its connection, “\(target.connectionName)”, isn’t in the Connection Manager any more."
            }
            guard saved.kind.windowKind == kind.windowKind else {
                return "Its connection, “\(saved.displayName)”, is a \(saved.kind.displayName) connection: the query is for \(kind.displayName)."
            }
            return load(query, in: connect([saved], from: frontmostWindow?.window, inNewWindow: false))
        }
        guard let window = frontmostWindow(of: kind) else {
            switch kind {
            case .postgreSQL: return "Connect to a PostgreSQL server first: the query has no connection of its own."
            case .redis: return "Connect to a Redis server first: the query has no connection of its own."
            case .sqlServer, .azureSQL: return "Connect to a SQL Server first: the query has no connection of its own."
            case .mySQL, .auroraMySQL, .mariaDB: return "Connect to a MySQL server first: the query has no connection of its own."
            case .sqlite: return "Open a SQLite database first: the query has no connection of its own."
            case .snowflake: return "Connect to a Snowflake account first: the query has no connection of its own."
            case .redshift: return "Connect to an Amazon Redshift cluster or workgroup first: the query has no connection of its own."
            case .dynamoDB: return "Connect to Amazon DynamoDB first: the query has no connection of its own."
            default: return "Open a collection first: the query has no target of its own."
            }
        }
        window.bringForward()
        return load(query, in: window)
    }

    private func load(_ query: SavedQuery, in window: DatabaseWindowController?) -> String? {
        switch window {
        case let window as MainWindowController: window.workspace.load(query)
        case let window as PostgresWindowController: window.workspace.load(query)
        case let window as RedisWindowController: window.workspace.load(query)
        case let window as RelationalWindowController: window.workspace.load(query)
        case let window as DynamoDBWindowController: window.workspace.load(query)
        default: "The query couldn’t be opened."
        }
    }
}

extension QueryBody {
    /// The kind of database the query runs on.
    var databaseKind: DatabaseKind {
        switch self {
        case .find, .aggregation, .script, .sql: .mongoDB
        case .postgreSQL: .postgreSQL
        case .redis, .redisSearch: .redis
        case .sqlServer: .sqlServer
        // MySQL's queries run on MySQL and Amazon Aurora MySQL connections: both open in MySQL windows.
        case .mySQL: .mySQL
        case .sqlite: .sqlite
        case .snowflake: .snowflake
        case .redshift: .redshift
        case .dynamoDBPartiQL, .dynamoDBRequest: .dynamoDB
        }
    }
}
