#if DEBUG
import AppKit
import PuggleDBKit

extension DebugLaunchOptions {
    /// The Tools area's own launch options, applied after `-DBConnect` has opened a Redis connection and the shared
    /// options (`-DBRedisTab`, `-DBRedisDrawer`, `-DBRedisInspector`) have run:
    /// - `-DBRedisAnalysisRun YES`: a new report in the Database Analysis tab (`-DBRedisTab analysis`), waited for, and
    ///   `-DBRedisAnalysisScroll types|namespaces|topKeys|expiry|freed|tips` scrolls the report to a section;
    /// - `-DBRedisProfilerRun YES`: the Profiler started (with `-DBRedisDrawer profiler`), and a few commands run from a
    ///   connection of the sample shop's so it has lines;
    /// - `-DBRedisPubSubDemo YES`: Pub/Sub subscribed to every channel, with a few messages published;
    /// - `-DBRedisOverviewPopover YES`: the overview's details, open under the toolbar;
    /// - `-DBRedisClusterSample YES`: Cluster Details showing a made-up three-shard cluster (the sample server isn't one);
    /// - `-DBRedisTipsDemo YES`: a few unread tips on the connection's list (with `-DBRedisInspector tips` to see them);
    /// - `-DBRedisSlowLogConfigure YES`: the slow log settings sheet, over the Slow Log tab;
    /// - `-DBRedisConfigEdit <setting>`: the sheet that changes a setting, over the Server Configuration tab;
    /// - `-DBRedisSlowLogUnit us`: slow log durations in microseconds.
    static func applyRedisToolsOptions(in controller: RedisWindowController, connection: RedisOpenConnection, database: Int) async {
        let workspace = controller.workspace
        if defaults.string(forKey: "DBRedisSlowLogUnit")?.lowercased().hasPrefix("u") == true {
            workspace.selectedTab?.slowLog?.unit = .microseconds
        }
        if defaults.bool(forKey: "DBRedisTipsDemo") {
            workspace.inspector.tips.add([
                RedisRecommendation(rule: .bigHashes, exampleKey: Data("cart:1042".utf8), measured: 6_214),
                RedisRecommendation(rule: .searchJSON, exampleKey: Data("pug:profile:biscuit".utf8)),
                RedisRecommendation(rule: .shorterKeyNames, measured: 1_204_311),
            ], to: connection)
        }
        if defaults.bool(forKey: "DBRedisAnalysisRun"), let analysis = workspace.selectedTab?.analysis {
            analysis.run()
            for _ in 0..<200 where analysis.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if let section = defaults.string(forKey: "DBRedisAnalysisScroll") {
                try? await Task.sleep(for: .milliseconds(300))
                analysis.scrollTarget = section
            }
        }
        if defaults.bool(forKey: "DBRedisClusterSample"), let cluster = workspace.selectedTab?.cluster {
            cluster.showSample()
        }
        if defaults.bool(forKey: "DBRedisPubSubDemo"), let pubSub = workspace.selectedTab?.pubSub, let session = connection.session {
            await pubSub.subscribe([Data("*".utf8)], kind: .pattern)
            for _ in 0..<50 where !pubSub.isSubscribed { try? await Task.sleep(for: .milliseconds(40)) }
            let messages = [("orders:new", "{\"order\":1042,\"pug\":\"Biscuit\",\"total\":42.5}"), ("grooming:booked", "Waffles, Saturday 10:00"),
                            ("stock:low", "Squeaky duck: 3 left"), ("orders:new", "{\"order\":1043,\"pug\":\"Noodle\",\"total\":18}")]
            for (channel, message) in messages {
                _ = try? await RedisPubSub.publish(Data(message.utf8), to: Data(channel.utf8), session: session)
            }
            pubSub.publishChannel = "orders:new"
            for _ in 0..<50 where pubSub.messages.count < messages.count { try? await Task.sleep(for: .milliseconds(40)) }
            pubSub.loadOverview()
        }
        if defaults.bool(forKey: "DBRedisProfilerRun"), let session = connection.session {
            workspace.drawer.show(.profiler)
            await workspace.drawer.profiler.start(on: connection, controller: nil)
            if let shop = try? await session.openConnection(database: 0, on: nil, name: "pugshop-web") {
                for command in [RedisCommand("GET", "pug:profile:biscuit"), RedisCommand("HGETALL", "cart:1042"), RedisCommand("INCR", "visits:today"),
                                RedisCommand("ZRANGE", "leaderboard:treats", "0", "4", "WITHSCORES"), RedisCommand("EXPIRE", "session:9f2c", "1800")] {
                    _ = try? await shop.send(command)
                }
                await shop.close()
            }
            for _ in 0..<50 where workspace.drawer.profiler.lines.count < 5 { try? await Task.sleep(for: .milliseconds(40)) }
        }
        if defaults.bool(forKey: "DBRedisSlowLogConfigure"), let slowLog = workspace.selectedTab?.slowLog {
            slowLog.appear()
            for _ in 0..<50 where slowLog.settings.isEmpty { try? await Task.sleep(for: .milliseconds(40)) }
            RedisSlowLogSettingsSheet.show(model: slowLog, over: controller.window)
        }
        if let name = defaults.string(forKey: "DBRedisConfigEdit"), let config = workspace.selectedTab?.serverConfig {
            config.load()
            for _ in 0..<50 where !config.hasLoaded { try? await Task.sleep(for: .milliseconds(40)) }
            if let entry = config.snapshot?.entries.first(where: { $0.name == name }) {
                config.selection = [entry.name]
                RedisServerSettingSheet.show(model: config, entry: entry)
            }
        }
        if defaults.bool(forKey: "DBRedisOverviewPopover") {
            for _ in 0..<100 where workspace.overview.overview == nil { try? await Task.sleep(for: .milliseconds(40)) }
            workspace.overview.refresh()
            try? await Task.sleep(for: .milliseconds(300))
            workspace.overview.showsDetails = true
        }
    }
}
#endif
