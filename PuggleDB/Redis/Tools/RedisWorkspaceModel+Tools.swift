import AppKit
import PuggleDBKit

/// A tab that shows the keys it's asked to: the Browser. Database Analysis opens its top keys and namespaces there, and
/// Search's Browse Keys and the tutorials' links their keys (`RedisWorkspaceModel.revealKey(_:in:database:)` and
/// `showKeys(matching:type:in:database:)`).
protocol RedisKeyRevealing: AnyObject {
    /// Lists a key and selects it, showing its value.
    func reveal(key: Data)
    /// Lists the keys matching a pattern, of one type when given.
    func showKeys(matching pattern: Data, type: RedisKeyType?)
}

/// What the server tools add to a window's workspace (Tools area): opening keys in the Browser for them, and asking
/// before closing a tab, the window or PuggleDB while a Pub/Sub subscription or the Profiler is running.
extension RedisWorkspaceModel {
    // MARK: Opening keys in the Browser

    /// Opens a logical database's Browser (or brings it forward) on a key.
    func revealKey(_ key: Data, in connection: RedisOpenConnection, database: Int) {
        let browser = openBrowser(in: connection, database: database)
        (browser as AnyObject as? RedisKeyRevealing)?.reveal(key: key)
    }

    /// Opens a logical database's Browser (or brings it forward) listing the keys that match a pattern, of one type when
    /// given: the pattern and type replace its filter, and its keys are read again.
    func showKeys(matching pattern: Data, type: RedisKeyType?, in connection: RedisOpenConnection, database: Int) {
        let browser = openBrowser(in: connection, database: database)
        (browser as AnyObject as? RedisKeyRevealing)?.showKeys(matching: pattern, type: type)
    }

    // MARK: Running tools

    /// What's running that closing would stop, on one connection or all of them: a sentence part each ("Pub/Sub is
    /// subscribed on “Pug Cache”", "the Profiler is running on “Pug Cache”").
    func runningTools(on connection: RedisOpenConnection? = nil) -> [String] {
        var running: [String] = []
        for tab in tabs where connection == nil || tab.connection === connection {
            if let pubSub = tab.pubSub, pubSub.isSubscribed { running.append("Pub/Sub is subscribed on “\(tab.connection.name)”") }
        }
        let profiler = drawer.profiler
        if profiler.isRunning, let profiled = profiler.connection, connection == nil || profiled === connection {
            running.append("the Profiler is running on “\(profiled.name)”")
        }
        return running
    }

    /// Before a tab closes (its close button, ⌘W, Close Other Tabs): a Pub/Sub tab with subscriptions asks first;
    /// `close` runs once the answer is to close. Other tabs close at once.
    func toolsAllowClosingTab(_ tab: RedisTab, then close: @escaping () -> Void) {
        guard let pubSub = tab.pubSub, pubSub.isSubscribed, let window = hostWindow else { return close() }
        #if DEBUG
        if DebugLaunchOptions.isAutomated && !Self.asksInAutomatedRuns { return close() }
        #endif
        let alert = NSAlert()
        alert.messageText = "Close Pub/Sub while it’s subscribed?"
        alert.informativeText = "Closing the tab ends its subscriptions to “\(tab.connection.name)”, and the messages it received are lost."
        alert.addButton(withTitle: "Close Tab")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { close() }
        }
    }

    #if DEBUG
    /// Whether automated runs ask as people's do: the self-test turns it on to see the questions come up.
    static var asksInAutomatedRuns = false
    #endif

    /// The question before quitting, when a Pub/Sub subscription or the Profiler is running in any Redis window.
    static func quittingQuestion(_ app: AppModel) -> (title: String, message: String)? {
        let running = app.redisWindows.flatMap { $0.workspace.runningTools() }
        guard let first = running.first else { return nil }
        let title = running.count == 1 ? "Quit while \(first)?" : "Quit while \(running.count) server tools are running?"
        return (title, "Quitting ends the subscriptions and stops the Profiler. What they’ve shown is lost, unless you save the Profiler’s log first.")
    }

    /// Asks before PuggleDB quits while a Pub/Sub subscription or the Profiler is running in any Redis window: they stop
    /// as it quits. `.terminateNow` when nothing is running or the answer was to quit.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply {
        guard let question = quittingQuestion(app) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.message
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    /// Ends every Pub/Sub subscription and stops the Profiler, on one connection or all of them.
    func stopRunningTools(on connection: RedisOpenConnection? = nil) {
        for tab in tabs where connection == nil || tab.connection === connection {
            tab.pubSub?.unsubscribeFromAll()
        }
        if let profiled = drawer.profiler.connection, connection == nil || profiled === connection {
            drawer.profiler.stop()
        }
    }
}

/// The server tools' tabs' models.
extension RedisTab {
    var analysis: RedisAnalysisModel? {
        if case .analysis(let model) = kind { model } else { nil }
    }

    var slowLog: RedisSlowLogModel? {
        if case .slowLog(let model) = kind { model } else { nil }
    }

    var pubSub: RedisPubSubModel? {
        if case .pubSub(let model) = kind { model } else { nil }
    }

    var cluster: RedisClusterModel? {
        if case .cluster(let model) = kind { model } else { nil }
    }

    var clients: RedisClientsModel? {
        if case .clients(let model) = kind { model } else { nil }
    }

    var serverConfig: RedisServerConfigModel? {
        if case .serverConfig(let model) = kind { model } else { nil }
    }
}
