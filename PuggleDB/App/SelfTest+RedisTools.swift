#if DEBUG
import AppKit
import PuggleDBKit

/// The self-tests' checks of the server tools (Tools area): the overview, Tips, Database Analysis, the Slow Log, the
/// Profiler, Pub/Sub, Clients, Server Configuration and Cluster Details, the questions before closing while something
/// runs, and the Tools menu. The main self-test runs them against the sample Redis (`checkRedisToolsOnSample`, the pet
/// shop's cache in memory), and the Redis self-test against the real server (`checkRedisTools`, see
/// SelfTest+Redis.swift), with keys of its own in database 2. Check names start with "redis tools: ".
///
/// What changes on the server is put back: the slow log's settings and `maxmemory-samples`. Clearing the slow log
/// can't be undone, so the sample's seeded entries are gone after it.
extension SelfTest {
    /// The Redis self-test's tool checks, against the real server.
    static func checkRedisTools(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        guard let session = connection.session else { return }
        let scratch = connection.isCluster ? 0 : 2
        let prefix = "puggledb:selftest:tools:"
        var commands: [RedisCommand] = []
        for index in 0..<40 { commands.append(RedisCommand("SET", RedisArgument(prefix + "string:\(index)"), RedisArgument("value \(index)"))) }
        for index in 0..<8 { commands.append(RedisCommand("HSET", RedisArgument(prefix + "hash:\(index)"), "name", "Biscuit", "age", "3", "toy", "duck")) }
        commands.append(RedisCommand("RPUSH", RedisArgument(prefix + "list"), "a", "b", "c"))
        commands.append(RedisCommand("SADD", RedisArgument(prefix + "set"), "a", "b"))
        commands.append(RedisCommand("ZADD", RedisArgument(prefix + "zset"), "1", "a", "2", "b"))
        for index in 0..<5 { commands.append(RedisCommand("EXPIRE", RedisArgument(prefix + "string:\(index)"), "3600")) }
        do {
            _ = try await session.pipeline(commands, database: scratch)
        } catch {
            check("redis tools: scratch keys are written", false, OpenConnection.message(error))
            return
        }
        await connection.refreshKeyspace()
        await runToolChecks(app: app, controller: controller, connection: connection, database: scratch)
        if let session = connection.session {
            let keys = (try? await session.send(RedisCommand("KEYS", RedisArgument(prefix + "*")), database: scratch))?.elements?.compactMap(\.data) ?? []
            if !keys.isEmpty { _ = try? await session.send(RedisCommand("DEL", arguments: keys.map { RedisArgument($0) }), database: scratch) }
        }
        await connection.refreshKeyspace()
    }

    /// The main self-test's tool checks, against the sample Redis, in a Redis window of their own.
    static func checkRedisToolsOnSample(app: AppModel, from mongoWindow: MainWindowController) async {
        let redis = app.library.connections.filter { $0.kind == .redis }
        guard let saved = redis.first(where: { $0.name == "Pug Cache (Redis)" }) ?? redis.first, let mongoNSWindow = mongoWindow.window,
              let controller = app.connect([saved], from: mongoNSWindow, inNewWindow: false) as? RedisWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("redis tools: the sample Redis connection opens in a Redis window", false)
            return
        }
        let connected = await waitFor(20) { connection.session != nil && connection.keyspace != nil }
        check("redis tools: the sample Redis connection connects", connected, "\(connection.state)")
        guard connected else { return }
        await runToolChecks(app: app, controller: controller, connection: connection, database: 0)
        checkToolsMenu()
        checkClusterSample()
        controller.window?.close()
        mongoWindow.bringForward()
    }

    // MARK: The checks

    private static func runToolChecks(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection, database: Int) async {
        let workspace = controller.workspace
        guard let window = controller.window, connection.session != nil else { return }
        workspace.closeTabs { _ in true }
        workspace.treeSelection = .database(connection.id, database)
        await checkOverview(workspace, connection: connection, database: database)
        await checkTips(controller, connection: connection)
        await checkAnalysis(workspace, connection: connection, database: database)
        await checkSlowLog(controller, connection: connection, database: database)
        await checkProfiler(workspace, connection: connection, database: database)
        await checkPubSub(controller, window: window, connection: connection)
        await checkClients(workspace, connection: connection, database: database)
        await checkServerConfig(workspace, connection: connection)
        check("redis tools: Cluster Details is for cluster connections only",
              connection.isCluster || !controller.canPerform(#selector(RedisWindowController.showClusterDetails(_:))))
        workspace.closeTabs { _ in true }
    }

    private static func checkOverview(_ workspace: RedisWorkspaceModel, connection: RedisOpenConnection, database: Int) async {
        let overview = workspace.overview
        let read = await waitFor(10) { overview.overview != nil && overview.connectionID == connection.id }
        check("redis tools: the overview reads the connection in front", read && overview.overview?.hasMetrics == true, overview.problem ?? "")
        if let reading = overview.overview {
            let metrics = RedisOverviewMetric.metrics(of: reading, keysInDatabase: overview.keysInFrontDatabase, database: database)
            let ids = Set(metrics.map(\.id))
            check("redis tools: the strip shows commands per second, memory, keys, clients and network",
                  ids.isSuperset(of: ["ops", "memory", "keys", "clients", "network"]), ids.sorted().joined(separator: ", "))
        }
        let count = overview.history.count
        overview.startOver()
        let fresh = await waitFor(10) { overview.history.count > count }
        check("redis tools: starting over (as when the window shows again) says Calculating… for CPU",
              fresh && overview.overview?.cpu == .calculating
                  && RedisOverviewMetric.metrics(of: overview.overview ?? RedisOverview(), keysInDatabase: nil, database: nil).first?.text == "Calculating…",
              "\(String(describing: overview.overview?.cpu))")
        let after = overview.history.count
        overview.refresh()
        let next = await waitFor(10) { overview.history.count > after }
        check("redis tools: the next reading works out CPU use", next && overview.overview?.cpu.percentValue != nil, "\(String(describing: overview.overview?.cpu))")
        overview.interval = 2
        check("redis tools: the overview's interval is kept", RedisToolPreferences.overviewInterval == 2)
        overview.interval = 5
    }

    private static func checkTips(_ controller: RedisWindowController, connection: RedisOpenConnection) async {
        let workspace = controller.workspace
        let tips = workspace.inspector.tips
        // The inspector shows as it did last: hiding it marks the list it showed read, a moment later, so that settles
        // before the new tip comes.
        workspace.inspector.isShown = false
        try? await Task.sleep(for: .milliseconds(300))
        tips.noteKey(.keyOpened(key: Data("puggledb:selftest:tools:bighash".utf8), type: .hash, length: 6_000, memory: nil), on: connection)
        let entry = tips.state(of: connection.id).entries.first { $0.recommendation.rule == .bigHashes }
        check("redis tools: a big hash opened in the Browser brings up a tip, unread", entry != nil && entry?.isRead == false && tips.unreadCount >= 1)
        if let item = controller.window?.toolbar?.items.first(where: { $0.itemIdentifier == RedisWindowController.ToolbarItem.tips }) {
            // The toolbar follows the count by itself: nothing here asks it to check its buttons.
            if #available(macOS 26.0, *) {
                let counted = await waitFor(3) { item.badge == .count(tips.unreadCount) }
                check("redis tools: the toolbar's Tips button counts the unread tips, as they come", counted, "\(String(describing: item.badge))")
            } else {
                let marked = await waitFor(3) { item.toolTip?.contains("new") == true }
                check("redis tools: the toolbar's Tips button marks the unread tips, as they come", marked)
            }
        }
        workspace.inspector.show(.tips)
        _ = await waitFor(2) { controller.inspectorItem.isCollapsed == false }
        workspace.inspector.isShown = false
        let read = await waitFor(5) { tips.unreadCount == 0 }
        check("redis tools: closing the Tips pane marks its tips read", read, "\(tips.unreadCount) unread")
        let stored = RedisTipsStore(directory: RedisToolsStorage.tips.directory).load(connection.id)
        check("redis tools: the tips and their state are kept on this Mac",
              stored.entries.contains { $0.recommendation.rule == .bigHashes && $0.isRead })
        tips.setHidden(true, .bigHashes)
        let hidden = RedisTipsStore(directory: RedisToolsStorage.tips.directory).load(connection.id)
        check("redis tools: a hidden tip stays hidden, and off the list", hidden.entries.contains { $0.recommendation.rule == .bigHashes && $0.isHidden }
              && !tips.entries.contains { $0.recommendation.rule == .bigHashes })
        tips.setHidden(false, .bigHashes)
        tips.snooze(.bigHashes, for: 3600)
        tips.noteKey(.keyOpened(key: Data("puggledb:selftest:tools:bighash".utf8), type: .hash, length: 7_000, memory: nil), on: connection)
        check("redis tools: a snoozed tip doesn't come back while snoozed", !tips.state(of: connection.id).entries.contains { $0.recommendation.rule == .bigHashes })
        tips.noteDatabaseSwitch(on: connection, from: 0, to: 1)
        tips.noteCommand([Data("FT.SEARCH".utf8), Data("idx".utf8), Data("*".utf8)], inCLI: true, on: connection)
        let rules = Set(tips.state(of: connection.id).entries.map(\.recommendation.rule))
        check("redis tools: switching databases and a search command in the CLI bring up their tips",
              rules.isSuperset(of: [.logicalDatabases, .workbenchViews]), rules.map(\.rawValue).sorted().joined(separator: ", "))
        tips.markAllRead(of: connection.id)
    }

    private static func checkAnalysis(_ workspace: RedisWorkspaceModel, connection: RedisOpenConnection, database: Int) async {
        let analysis = workspace.openAnalysis(in: connection, database: database)
        analysis.run()
        let done = await waitFor(60) { !analysis.isRunning }
        check("redis tools: Database Analysis runs and opens its report", done && analysis.report != nil && analysis.problem == nil, analysis.problem ?? "")
        guard let report = analysis.report else { return }
        check("redis tools: the report counts the database’s keys by type", report.keysSampled > 0 && !report.types.isEmpty && report.totalKeys != nil,
              "\(report.keysSampled) keys, \(report.types.count) types")
        check("redis tools: the report is kept on this Mac and listed in the picker",
              RedisToolsStorage.analysis.summaries(for: connection.id, database: database).first?.id == report.id && analysis.reports.first?.id == report.id)
        let listed = Set(workspace.inspector.tips.state(of: connection.id).entries.map(\.recommendation.rule))
        check("redis tools: the report’s tips go to the Tips pane",
              report.recommendations.allSatisfy { listed.contains($0.rule) || $0.rule == .bigHashes }, report.recommendations.map(\.rule.rawValue).joined(separator: ", "))
        check("redis tools: the types chart has a slice per type", !RedisAnalysisTypeSlice.slices(of: report).isEmpty)
        if let namespace = report.namespacesByKeys.first {
            analysis.pattern = RedisKey(namespace.pattern(delimiter: report.delimiter)).text
            analysis.run()
            _ = await waitFor(60) { !analysis.isRunning }
            check("redis tools: a report of the keys matching a pattern counts only those, and isn’t scaled up",
                  analysis.report?.isFiltered == true && (analysis.report?.keysSampled ?? 0) == namespace.keys && analysis.report?.canExtrapolate == false,
                  "\(analysis.report?.keysSampled ?? -1) of \(namespace.keys)")
            analysis.pattern = ""
        }
        for _ in 0..<5 {
            analysis.run()
            _ = await waitFor(60) { !analysis.isRunning }
        }
        check("redis tools: the newest 5 reports of a database are kept", analysis.reports.count == RedisAnalysisStore.reportsKept
              && RedisToolsStorage.analysis.summaries(for: connection.id, database: database).count == RedisAnalysisStore.reportsKept, "\(analysis.reports.count)")
        if let oldest = analysis.reports.last {
            analysis.open(oldest.id)
            check("redis tools: an earlier report opens from the picker", analysis.report?.id == oldest.id)
        }
    }

    private static func checkSlowLog(_ controller: RedisWindowController, connection: RedisOpenConnection, database: Int) async {
        let workspace = controller.workspace
        guard let session = connection.session else { return }
        let slowLog = workspace.openSlowLog(in: connection)
        slowLog.appear()
        let loaded = await waitFor(10) { slowLog.hasLoaded && !slowLog.isLoading && slowLog.currentSettings != nil }
        check("redis tools: the Slow Log reads the server’s log and its settings", loaded && slowLog.problem == nil,
              slowLog.problem ?? slowLog.settingsProblem ?? "")
        guard let original = slowLog.currentSettings else { return }
        let applied = try? await slowLog.apply(slowerThan: 0, maxLength: 64)
        check("redis tools: Configure changes what the server logs and how much it keeps",
              applied?.first?.settings?.slowerThan == 0 && applied?.first?.settings?.maxLength == 64, "\(String(describing: applied))")
        _ = try? await session.send(RedisCommand("ECHO", "puggledb-selftest-slow"), database: database)
        slowLog.load()
        let logged = await waitFor(10) {
            slowLog.entries.contains { $0.commandName == "ECHO" && $0.arguments.last == Data("puggledb-selftest-slow".utf8) }
        }
        check("redis tools: a command slower than the threshold shows in the log", logged)
        await slowLog.reset()
        _ = await waitFor(10) { !slowLog.isLoading }
        check("redis tools: Clear empties the server’s slow log", !slowLog.entries.contains { $0.commandName == "ECHO" } && slowLog.problem == nil,
              slowLog.problem ?? "")
        _ = try? await slowLog.apply(slowerThan: original.slowerThan, maxLength: original.maxLength)
        check("redis tools: the slow log’s settings are put back", slowLog.currentSettings?.slowerThan == original.slowerThan)
        let state = RedisSlowLogSettingsState(model: slowLog, closer: SheetCloser())
        state.unit = .milliseconds
        state.threshold = ""
        let emptyRefused = !state.canSave
        state.threshold = "1.5"
        check("redis tools: Configure checks what’s typed: nothing isn’t 10 µs, and 1.5 ms is 1,500 µs",
              emptyRefused && state.thresholdMicroseconds == 1_500 && RedisSlowLogUnit.milliseconds.microsecondsIfValid("-2") == nil)
        workspace.selectedTabID = workspace.tab(of: slowLog)?.id
        if let window = controller.window {
            check("redis tools: the Tools menu’s slow log commands can run with the Slow Log in front",
                  isEnabled(#selector(RedisWindowController.configureSlowLog(_:)), in: window)
                      && isEnabled(#selector(RedisWindowController.toggleSlowLogUnit(_:)), in: window)
                      && !isEnabled(#selector(RedisWindowController.killClient(_:)), in: window))
            _ = (window.firstResponder ?? window).tryToPerform(#selector(RedisWindowController.toggleSlowLogUnit(_:)), with: nil)
            check("redis tools: Show Durations in Microseconds switches the unit, and it’s kept",
                  slowLog.unit == .microseconds && RedisToolPreferences.slowLogUnit == .microseconds)
            _ = (window.firstResponder ?? window).tryToPerform(#selector(RedisWindowController.toggleSlowLogUnit(_:)), with: nil)
        }
        slowLog.disappear()
    }

    private static func checkProfiler(_ workspace: RedisWorkspaceModel, connection: RedisOpenConnection, database: Int) async {
        guard let session = connection.session else { return }
        let profiler = workspace.drawer.profiler
        profiler.hidesOwnConnections = true
        workspace.drawer.show(.profiler)
        await profiler.start(on: connection, controller: nil)
        let running = await waitFor(10) { profiler.isRunning }
        check("redis tools: the Profiler starts", running, profiler.problem ?? "")
        guard running else { return }
        check("redis tools: a running Profiler counts as running for the questions before closing", workspace.runningTools(on: connection).count == 1)
        let client = try? await session.openConnection(database: database, on: nil, name: "selftest-shop")
        // A connection named as the CLI names its own: lowercase, "puggledb-…".
        let cli = try? await session.openConnection(database: database, on: nil, name: "puggledb-cli")
        _ = try? await client?.send(RedisCommand("ECHO", "puggledb-selftest-profiled"))
        _ = try? await session.send(RedisCommand("ECHO", "puggledb-selftest-own"), database: database)
        _ = try? await cli?.send(RedisCommand("ECHO", "puggledb-selftest-cli"))
        let seen = await waitFor(10) { profiler.lines.contains { $0.arguments.last == Data("puggledb-selftest-profiled".utf8) } }
        check("redis tools: the Profiler sees a command another client runs", seen, "\(profiler.lines.count) lines")
        _ = await waitFor(2) { profiler.status.hiddenCount > 0 }
        _ = await waitFor(2) { profiler.status.hiddenCount > 1 }
        check("redis tools: …and leaves out PuggleDB’s own, the CLI’s too",
              !profiler.lines.contains { $0.arguments.last == Data("puggledb-selftest-own".utf8) || $0.arguments.last == Data("puggledb-selftest-cli".utf8) }
                  && profiler.status.hiddenCount > 1, "\(profiler.status.hiddenCount) hidden")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-selftest-profiler-\(UUID().uuidString).log")
        try? profiler.writeLog(to: file)
        let saved = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("redis tools: Save Log writes the commands the Profiler kept", saved.contains("puggledb-selftest-profiled"))
        try? FileManager.default.removeItem(at: file)
        await profiler.pause()
        let paused = await waitFor(5) { profiler.isPaused }
        await profiler.resume()
        let resumed = await waitFor(5) { profiler.isRunning }
        check("redis tools: the Profiler pauses and resumes", paused && resumed, profiler.problem ?? "")
        profiler.stop()
        let stopped = await waitFor(5) { profiler.status.state == .stopped }
        check("redis tools: …and stops", stopped && workspace.runningTools(on: connection).isEmpty)
        await client?.close()
        await cli?.close()
        workspace.drawer.hide(.profiler)
    }

    private static func checkPubSub(_ controller: RedisWindowController, window: NSWindow, connection: RedisOpenConnection) async {
        let workspace = controller.workspace
        let pubSub = workspace.openPubSub(in: connection)
        pubSub.subscribeKind = .channel
        pubSub.subscribeNames = "puggledb:selftest:news"
        await pubSub.subscribe()
        let subscribed = await waitFor(5) { pubSub.isSubscribed }
        check("redis tools: Pub/Sub subscribes to a channel", subscribed && pubSub.status.subscriptions.contains { $0.kind == .channel && $0.text == "puggledb:selftest:news" },
              pubSub.problem ?? "")
        pubSub.publishChannel = "puggledb:selftest:news"
        pubSub.publishMessage = "Biscuit had a bath"
        await pubSub.publish()
        check("redis tools: Publish says how many received the message", pubSub.publishResult == "Received by 1 subscriber.", pubSub.publishResult ?? pubSub.problem ?? "")
        let received = await waitFor(5) { pubSub.messages.contains { $0.payload == Data("Biscuit had a bath".utf8) } }
        check("redis tools: Pub/Sub receives its own message", received && pubSub.status.receivedCount >= 1)
        pubSub.loadOverview()
        let listed = await waitFor(5) { pubSub.overview?.channels.contains { $0.text == "puggledb:selftest:news" && $0.subscribers >= 1 } == true }
        check("redis tools: the channels in use list the channel with its subscriber", listed, pubSub.overviewProblem ?? "")
        pubSub.subscribeKind = .everything
        await pubSub.subscribe()
        let everything = await waitFor(5) { pubSub.status.listensToEverything }
        check("redis tools: Every Channel subscribes to the pattern *", everything)

        // Asking before closing, while subscribed.
        check("redis tools: a subscribed Pub/Sub counts as running for the questions before closing",
              !workspace.runningTools().isEmpty && RedisWorkspaceModel.quittingQuestion(controller.app) != nil)
        RedisWorkspaceModel.asksInAutomatedRuns = true
        defer { RedisWorkspaceModel.asksInAutomatedRuns = false }
        func answerCancel() async -> Bool {
            let asked = await waitFor(3) { window.attachedSheet != nil }
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            _ = await waitFor(3) { window.attachedSheet == nil }
            return asked
        }
        let closes = controller.toolsAllowClose(window)
        let askedClose = await answerCancel()
        check("redis tools: closing the window while subscribed asks first, and Cancel keeps it open", !closes && askedClose && window.isVisible && pubSub.isSubscribed)
        if let tab = workspace.tab(of: pubSub) {
            workspace.closeTab(tab.id)
            let askedTab = await answerCancel()
            check("redis tools: closing the Pub/Sub tab while subscribed asks first", askedTab && workspace.tab(of: pubSub) != nil)
        }
        var disconnected = false
        controller.toolsAllowDisconnecting(connection) { disconnected = true }
        let askedDisconnect = await answerCancel()
        check("redis tools: disconnecting while subscribed asks first", askedDisconnect && !disconnected)
        pubSub.unsubscribeFromAll()
        let ended = await waitFor(5) { !pubSub.isSubscribed }
        check("redis tools: Unsubscribe from All ends the subscriptions, and nothing’s asked any more",
              ended && workspace.runningTools().isEmpty && controller.toolsAllowClose(window))
    }

    private static func checkClients(_ workspace: RedisWorkspaceModel, connection: RedisOpenConnection, database: Int) async {
        guard let session = connection.session else { return }
        let clients = workspace.openClients(in: connection)
        clients.appear()
        let loaded = await waitFor(10) { clients.hasLoaded && !clients.isLoading }
        check("redis tools: Clients lists the connections, PuggleDB’s own marked", loaded && clients.rows.contains(where: \.isOwn), clients.problem ?? "")
        let victim = try? await session.openConnection(database: database, on: nil, name: "selftest-victim")
        clients.load()
        _ = await waitFor(10) { clients.rows.contains { $0.client.name == "selftest-victim" } }
        clients.filter = "selftest-victim"
        check("redis tools: the filter finds a client by its name", clients.shownRows.count == 1)
        clients.filter = ""
        if let row = clients.rows.first(where: { $0.client.name == "selftest-victim" }) {
            await clients.performKill([row])
            let closed = await waitFor(10) { victim?.isClosed == true }
            check("redis tools: Kill Client closes the connection", closed && clients.notice != nil, clients.problem ?? "")
        } else {
            check("redis tools: Kill Client closes the connection", false, "the victim wasn’t listed")
        }
        await victim?.close()
        clients.disappear()
    }

    private static func checkServerConfig(_ workspace: RedisWorkspaceModel, connection: RedisOpenConnection) async {
        guard let session = connection.session else { return }
        let config = workspace.openServerConfig(in: connection)
        config.load()
        let loaded = await waitFor(10) { config.hasLoaded && !config.isLoading }
        check("redis tools: Server Configuration lists the server’s settings", loaded && config.snapshot?["maxmemory-policy"] != nil, config.problem ?? "")
        guard let before = config.snapshot?["maxmemory-samples"] else {
            check("redis tools: a setting changes on the server", false, "maxmemory-samples isn’t listed")
            return
        }
        let changed = (try? await config.set("maxmemory-samples", to: before == "7" ? "6" : "7")) ?? false
        _ = await waitFor(10) { !config.isLoading && config.snapshot?["maxmemory-samples"] != before }
        check("redis tools: a setting changes on the server", changed && config.snapshot?["maxmemory-samples"] == (before == "7" ? "6" : "7"),
              config.problem ?? "")
        _ = try? await config.set("maxmemory-samples", to: before)
        _ = await waitFor(10) { !config.isLoading && config.snapshot?["maxmemory-samples"] == before }
        check("redis tools: …and is put back", config.snapshot?["maxmemory-samples"] == before)
        config.search = "maxmemory"
        check("redis tools: the search keeps the settings that match", !config.entries.isEmpty && config.entries.allSatisfy { $0.name.contains("maxmemory") || $0.value.contains("maxmemory") })
        config.search = ""
        do {
            try await RedisServerConfig.rewrite(session: session)
            check("redis tools: rewriting a server without a configuration file says why it can’t", true)
        } catch {
            check("redis tools: rewriting a server without a configuration file says why it can’t",
                  RedisServerConfigModel.rewriteProblem(error).contains("without a configuration file"), RedisServerConfigModel.rewriteProblem(error))
        }
        check("redis tools: passwords are settings PuggleDB never shows", RedisServerConfigEntry(name: "requirepass", value: "pug").isSensitive)
    }

    // MARK: Without a server

    /// The Tools menu: in a Redis window only.
    private static func checkToolsMenu() {
        guard let main = NSApp.mainMenu, let tools = main.items.first(where: { $0.submenu?.items.contains { $0.action == #selector(RedisWindowController.startProfiler(_:)) } == true }) else {
            check("redis tools: the menu bar has a Tools menu", false)
            return
        }
        MenuBuilder.follow(.redis)
        let shownInRedis = !tools.isHidden && tools.submenu?.items.contains { $0.action == #selector(RedisWindowController.configureSlowLog(_:)) && !$0.isHidden } == true
        MenuBuilder.follow(.mongoDB)
        let hiddenInMongo = tools.isHidden
        MenuBuilder.follow(.postgreSQL)
        let hiddenInPostgres = tools.isHidden
        check("redis tools: the Tools menu shows in Redis windows only", shownInRedis && hiddenInMongo && hiddenInPostgres)
        let updates = main.items.compactMap(\.submenu).flatMap(\.items).first { $0.submenu?.title == "Overview Updates" }
        check("redis tools: View ▸ Overview Updates offers each interval", updates?.submenu?.items.map(\.tag) == RedisRefreshInterval.choices.map { Int($0) })
        MenuBuilder.follow(.mongoDB)
    }

    /// Cluster Details' made-up cluster, as the tab shows it.
    private static func checkClusterSample() {
        let details = RedisClusterModel.sampleDetails()
        check("redis tools: a cluster’s primaries come with their replicas beneath, and how far behind each is",
              details.shards.count == 3 && details.shards.allSatisfy { $0.replicas.count == 1 && $0.replicas[0].replicationLag != nil }
                  && details.info.isOK && details.shards[0].primary.slots == [0...5460],
              "\(details.shards.count) shards")
    }
}
#endif
