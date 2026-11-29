import Foundation

// Server commands: INFO, CONFIG GET/SET/RESETSTAT/REWRITE, SLOWLOG GET/LEN/RESET, TIME, LASTSAVE, SAVE, BGSAVE, ROLE,
// MODULE LIST, DEBUG (refused, as servers ship it), ACL WHOAMI/CAT/USERS/LIST, and COMMAND COUNT/INFO/DOCS/LIST/GETKEYS.
extension RedisSampleServer {
    // MARK: INFO

    static let defaultInfoSections = ["server", "clients", "memory", "persistence", "threads", "stats", "replication", "cpu", "modules",
                                      "errorstats", "cluster", "keyspace"]
    static let allInfoSections = ["server", "clients", "memory", "persistence", "threads", "stats", "replication", "cpu", "modules",
                                  "commandstats", "errorstats", "latencystats", "cluster", "keyspace"]

    /// INFO: reports the server's state and statistics, by section.
    func info(_ call: RedisSampleCall) -> RedisValue {
        var wanted: Set<String> = []
        if call.count == 1 {
            wanted = Set(Self.defaultInfoSections)
        } else {
            for index in 1..<call.count {
                switch call.text(index).lowercased() {
                case "default": wanted.formUnion(Self.defaultInfoSections)
                case "all", "everything": wanted.formUnion(Self.allInfoSections)
                case let section: wanted.insert(section)
                }
            }
        }
        let text = Self.allInfoSections.filter { wanted.contains($0) }.map { infoSection($0, now: call.now) }.joined(separator: "\r\n")
        return call.reply.verbatim(text)
    }

    /// The made-up ops per second right now: the sample's traffic, wandering slowly, plus the real commands of the
    /// last second.
    private func operationsPerSecond(now: Int64) -> Int64 {
        let seconds = Double(now) / 1000
        let wave = 1 + 0.15 * sin(seconds / 37) + 0.08 * sin(seconds / 11)
        let real = state.recentCommandTimes.reversed().prefix { now - $0 < 1000 }.count
        return Int64((state.baseline.opsPerSecond * wave).rounded()) + Int64(real)
    }

    /// Seconds since the server started.
    private func uptimeSeconds(now: Int64) -> Int64 { max(0, (now - state.startedAt) / 1000) }

    /// INFO's `used_memory`: the server's own overhead, its clients' buffers and the dataset.
    private func usedMemory() -> Int64 {
        let clients = Int64(state.clients.values.filter { !$0.isInternal }.count) * 1928
        let dataset = Int64(RedisSampleMemory.datasetBytes(state.databases, limits: limits))
        return 946_000 + clients + dataset
    }

    /// One `name:value` line of INFO.
    private func line(_ name: String, _ value: CustomStringConvertible) -> String { "\(name):\(value)" }

    /// A number with a fixed number of decimals.
    private func fixed(_ value: Double, _ places: Int = 2) -> String { String(format: "%.\(places)f", value) }

    /// One INFO section's text, its lines ending in CRLF; empty for a section the server doesn't have.
    func infoSection(_ name: String, now: Int64) -> String {
        let uptime = uptimeSeconds(now: now)
        let ops = operationsPerSecond(now: now)
        var lines: [String]
        switch name {
        case "server":
            lines = ["# Server",
                     line("redis_version", configuration.version.description),
                     line("redis_git_sha1", "00000000"),
                     line("redis_git_dirty", 0),
                     line("redis_build_id", String(state.runID.prefix(16))),
                     line("redis_mode", "standalone"),
                     line("os", "Linux 6.8.0-puggle x86_64"),
                     line("arch_bits", 64),
                     line("monotonic_clock", "POSIX clock_gettime"),
                     line("multiplexing_api", "epoll"),
                     line("atomicvar_api", "c11-builtin"),
                     line("gcc_version", "12.2.0"),
                     line("process_id", 1),
                     line("process_supervised", "no"),
                     line("run_id", state.runID),
                     line("tcp_port", configuration.port),
                     line("server_time_usec", now * 1000),
                     line("uptime_in_seconds", uptime),
                     line("uptime_in_days", uptime / 86400),
                     line("hz", state.settings.integer("hz") ?? 10),
                     line("configured_hz", state.settings.integer("hz") ?? 10),
                     line("lru_clock", (now / 1000) % (1 << 24)),
                     line("executable", "/data/redis-server"),
                     line("config_file", ""),
                     line("io_threads_active", 0),
                     line("listener0", "name=tcp,bind=*,bind=-::*,port=\(configuration.port)")]
        case "clients":
            let real = state.clients.values.filter { !$0.isInternal }
            lines = ["# Clients",
                     line("connected_clients", real.count),
                     line("cluster_connections", 0),
                     line("maxclients", state.settings.integer("maxclients") ?? 10000),
                     line("client_recent_max_input_buffer", 20480),
                     line("client_recent_max_output_buffer", 0),
                     line("blocked_clients", 0),
                     line("tracking_clients", 0),
                     line("pubsub_clients", real.filter { $0.subscriptionCount > 0 }.count),
                     line("watching_clients", real.filter { !$0.watched.isEmpty }.count),
                     line("clients_in_timeout_table", 0),
                     line("total_watched_keys", state.watchedKeys.values.reduce(0) { $0 + $1.count }),
                     line("total_blocking_keys", 0),
                     line("total_blocking_keys_on_nokey", 0)]
        case "memory":
            let used = usedMemory()
            state.memoryPeak = max(state.memoryPeak, used)
            let peak = state.memoryPeak
            let rss = (used * 8 / 5 + 4095) / 4096 * 4096
            let overhead = Int64(946_000 + state.clients.count * 1928)
            let maximum = state.settings.integer("maxmemory") ?? 0
            lines = ["# Memory",
                     line("used_memory", used),
                     line("used_memory_human", RedisSampleNumbers.human(used)),
                     line("used_memory_rss", rss),
                     line("used_memory_rss_human", RedisSampleNumbers.human(rss)),
                     line("used_memory_peak", peak),
                     line("used_memory_peak_human", RedisSampleNumbers.human(peak)),
                     line("used_memory_peak_perc", fixed(Double(used) * 100 / Double(max(peak, 1))) + "%"),
                     line("used_memory_overhead", overhead),
                     line("used_memory_startup", 946_000),
                     line("used_memory_dataset", max(0, used - overhead)),
                     line("used_memory_dataset_perc", fixed(Double(max(0, used - overhead)) * 100 / Double(max(used - 946_000, 1))) + "%"),
                     line("allocator_allocated", used + 1_024),
                     line("allocator_active", used * 21 / 20),
                     line("allocator_resident", used * 23 / 20),
                     line("total_system_memory", 17_179_869_184 as Int64),
                     line("total_system_memory_human", "16.00G"),
                     line("used_memory_lua", 31744),
                     line("used_memory_vm_eval", 31744),
                     line("used_memory_lua_human", "31.00K"),
                     line("used_memory_scripts_eval", 0),
                     line("number_of_cached_scripts", 0),
                     line("number_of_functions", 0),
                     line("number_of_libraries", 0),
                     line("used_memory_vm_functions", 32768),
                     line("used_memory_vm_total", 64512),
                     line("used_memory_vm_total_human", "63.00K"),
                     line("used_memory_functions", 184),
                     line("used_memory_scripts", 184),
                     line("used_memory_scripts_human", "184B"),
                     line("maxmemory", maximum),
                     line("maxmemory_human", RedisSampleNumbers.human(maximum)),
                     line("maxmemory_policy", state.settings.values["maxmemory-policy"] ?? "noeviction"),
                     line("allocator_frag_ratio", "1.05"),
                     line("allocator_frag_bytes", used / 20),
                     line("allocator_rss_ratio", "1.10"),
                     line("allocator_rss_bytes", used / 10),
                     line("rss_overhead_ratio", fixed(Double(rss) / Double(max(used * 23 / 20, 1)))),
                     line("rss_overhead_bytes", max(0, rss - used * 23 / 20)),
                     line("mem_fragmentation_ratio", fixed(Double(rss) / Double(max(used, 1)))),
                     line("mem_fragmentation_bytes", rss - used),
                     line("mem_not_counted_for_evict", 0),
                     line("mem_replication_backlog", 0),
                     line("mem_total_replication_buffers", 0),
                     line("mem_clients_slaves", 0),
                     line("mem_clients_normal", state.clients.count * 1928),
                     line("mem_cluster_links", 0),
                     line("mem_aof_buffer", 0),
                     line("mem_allocator", "jemalloc-5.3.0"),
                     line("mem_overhead_db_hashtable_rehashing", 0),
                     line("active_defrag_running", 0),
                     line("lazyfree_pending_objects", 0),
                     line("lazyfreed_objects", 0)]
        case "persistence":
            let saves = state.baseline.rdbChangesSinceLastSave == 0 && state.dirty == 0 ? 1 : uptime / 3600 + 1
            lines = ["# Persistence",
                     line("loading", 0),
                     line("async_loading", 0),
                     line("current_cow_peak", 0),
                     line("current_cow_size", 0),
                     line("current_cow_size_age", 0),
                     line("current_fork_perc", "0.00"),
                     line("current_save_keys_processed", 0),
                     line("current_save_keys_total", 0),
                     line("rdb_changes_since_last_save", state.dirty + state.baseline.rdbChangesSinceLastSave),
                     line("rdb_bgsave_in_progress", 0),
                     line("rdb_last_save_time", state.lastSave / 1000),
                     line("rdb_last_bgsave_status", "ok"),
                     line("rdb_last_bgsave_time_sec", 0),
                     line("rdb_current_bgsave_time_sec", -1),
                     line("rdb_saves", saves),
                     line("rdb_last_cow_size", 425_984),
                     line("rdb_last_load_keys_expired", 0),
                     line("rdb_last_load_keys_loaded", state.databases.reduce(0) { $0 + $1.count }),
                     line("aof_enabled", state.settings.values["appendonly"] == "yes" ? 1 : 0),
                     line("aof_rewrite_in_progress", 0),
                     line("aof_rewrite_scheduled", 0),
                     line("aof_last_rewrite_time_sec", -1),
                     line("aof_current_rewrite_time_sec", -1),
                     line("aof_last_bgrewrite_status", "ok"),
                     line("aof_rewrites", 0),
                     line("aof_rewrites_consecutive_failures", 0),
                     line("aof_last_write_status", "ok"),
                     line("aof_last_cow_size", 0),
                     line("module_fork_in_progress", 0),
                     line("module_fork_last_cow_size", 0)]
        case "threads":
            let commands = state.baseline.commandsProcessed + state.totalCommandsProcessed
            lines = ["# Threads", line("io_thread_0", "clients=\(state.clients.count),reads=\(commands + 12),writes=\(commands + 9)")]
        case "stats":
            let commands = state.baseline.commandsProcessed + state.totalCommandsProcessed + Int64(Double(uptime) * state.baseline.opsPerSecond)
            let input = state.baseline.networkInputBytes + state.clients.values.reduce(0) { $0 + $1.totalNetInput } + Int64(Double(uptime) * state.baseline.opsPerSecond * 42)
            let output = state.baseline.networkOutputBytes + state.clients.values.reduce(0) { $0 + $1.totalNetOutput } + Int64(Double(uptime) * state.baseline.opsPerSecond * 180)
            lines = ["# Stats",
                     line("total_connections_received", state.baseline.connectionsReceived + state.totalConnectionsReceived),
                     line("total_commands_processed", commands),
                     line("instantaneous_ops_per_sec", ops),
                     line("total_net_input_bytes", input),
                     line("total_net_output_bytes", output),
                     line("total_net_repl_input_bytes", 0),
                     line("total_net_repl_output_bytes", 0),
                     line("instantaneous_input_kbps", fixed(Double(ops) * 42 / 1024)),
                     line("instantaneous_output_kbps", fixed(Double(ops) * 180 / 1024)),
                     line("instantaneous_input_repl_kbps", "0.00"),
                     line("instantaneous_output_repl_kbps", "0.00"),
                     line("rejected_connections", 0),
                     line("sync_full", 0),
                     line("sync_partial_ok", 0),
                     line("sync_partial_err", 0),
                     line("expired_subkeys", state.expiredSubkeys),
                     line("expired_keys", state.baseline.expiredKeys + state.expiredKeys),
                     line("expired_stale_perc", "0.00"),
                     line("expired_time_cap_reached_count", 0),
                     line("expire_cycle_cpu_milliseconds", uptime / 40),
                     line("evicted_keys", 0),
                     line("evicted_clients", 0),
                     line("evicted_scripts", 0),
                     line("total_eviction_exceeded_time", 0),
                     line("current_eviction_exceeded_time", 0),
                     line("keyspace_hits", state.baseline.keyspaceHits + state.keyspaceHits + Int64(Double(uptime) * state.baseline.opsPerSecond * 0.6)),
                     line("keyspace_misses", state.baseline.keyspaceMisses + state.keyspaceMisses + Int64(Double(uptime) * state.baseline.opsPerSecond * 0.05)),
                     line("pubsub_channels", state.channels.count),
                     line("pubsub_patterns", state.patterns.count),
                     line("pubsubshard_channels", state.shardChannels.count),
                     line("latest_fork_usec", 412),
                     line("total_forks", uptime / 3600 + 1),
                     line("migrate_cached_sockets", 0),
                     line("slave_expires_tracked_keys", 0),
                     line("active_defrag_hits", 0),
                     line("active_defrag_misses", 0),
                     line("active_defrag_key_hits", 0),
                     line("active_defrag_key_misses", 0),
                     line("total_active_defrag_time", 0),
                     line("current_active_defrag_time", 0),
                     line("tracking_total_keys", 0),
                     line("tracking_total_items", 0),
                     line("tracking_total_prefixes", 0),
                     line("unexpected_error_replies", 0),
                     line("total_error_replies", state.totalErrorReplies),
                     line("dump_payload_sanitizations", 0),
                     line("total_reads_processed", commands + 12),
                     line("total_writes_processed", commands + 9),
                     line("io_threaded_reads_processed", 0),
                     line("io_threaded_writes_processed", 0),
                     line("client_query_buffer_limit_disconnections", 0),
                     line("client_output_buffer_limit_disconnections", 0),
                     line("reply_buffer_shrinks", commands / 50),
                     line("reply_buffer_expands", commands / 400),
                     line("eventloop_cycles", uptime * 10 + commands),
                     line("eventloop_duration_sum", uptime * 520 + state.commandMicroseconds),
                     line("eventloop_duration_cmd_sum", state.commandMicroseconds + commands * 2),
                     line("instantaneous_eventloop_cycles_per_sec", 10 + ops),
                     line("instantaneous_eventloop_duration_usec", 30 + ops / 2),
                     line("acl_access_denied_auth", 0),
                     line("acl_access_denied_cmd", 0),
                     line("acl_access_denied_key", 0),
                     line("acl_access_denied_channel", 0)]
        case "replication":
            lines = ["# Replication",
                     line("role", "master"),
                     line("connected_slaves", 0),
                     line("master_failover_state", "no-failover"),
                     line("master_replid", state.replicationID),
                     line("master_replid2", String(repeating: "0", count: 40)),
                     line("master_repl_offset", 0),
                     line("second_repl_offset", -1),
                     line("repl_backlog_active", 0),
                     line("repl_backlog_size", state.settings.integer("repl-backlog-size") ?? 1_048_576),
                     line("repl_backlog_first_byte_offset", 0),
                     line("repl_backlog_histlen", 0)]
        case "cpu":
            let busy = Double(state.commandMicroseconds) / 1_000_000
            let load = 1 + state.baseline.opsPerSecond / 100
            let system = state.baseline.cpuSystem + Double(uptime) * 0.0011 * load + busy * 0.35
            let user = state.baseline.cpuUser + Double(uptime) * 0.0024 * load + busy * 0.65
            lines = ["# CPU",
                     line("used_cpu_sys", fixed(system, 6)),
                     line("used_cpu_user", fixed(user, 6)),
                     line("used_cpu_sys_children", fixed(state.baseline.cpuSystem / 40, 6)),
                     line("used_cpu_user_children", fixed(state.baseline.cpuUser / 60, 6)),
                     line("used_cpu_sys_main_thread", fixed(system * 0.98, 6)),
                     line("used_cpu_user_main_thread", fixed(user * 0.99, 6))]
        case "modules":
            lines = ["# Modules", "module:name=ReJSON,ver=\(Self.jsonModuleVersion),api=1,filters=0,usedby=[],using=[],options=[handle-io-errors]"]
        case "commandstats":
            lines = ["# Commandstats"] + state.commandStats.keys.sorted().compactMap { command in
                guard let stats = state.commandStats[command] else { return nil }
                let perCall = Double(stats.microseconds) / Double(max(stats.calls, 1))
                return "cmdstat_\(command):calls=\(stats.calls),usec=\(stats.microseconds),usec_per_call=\(fixed(perCall)),rejected_calls=0,failed_calls=\(stats.failedCalls)"
            }
        case "errorstats":
            lines = ["# Errorstats"] + state.errorStats.keys.sorted().map { "errorstat_\($0):count=\(state.errorStats[$0] ?? 0)" }
        case "latencystats":
            lines = ["# Latencystats"] + state.commandStats.keys.sorted().compactMap { command in
                guard let stats = state.commandStats[command] else { return nil }
                let perCall = Double(stats.microseconds) / Double(max(stats.calls, 1))
                return "latency_percentiles_usec_\(command):p50=\(fixed(perCall, 3)),p99=\(fixed(perCall * 3, 3)),p99.9=\(fixed(perCall * 9, 3))"
            }
        case "cluster":
            lines = ["# Cluster", line("cluster_enabled", 0)]
        case "keyspace":
            lines = ["# Keyspace"]
            for (index, database) in state.databases.enumerated() where !database.isEmpty {
                let ttls = database.volatileKeys.compactMap { database[$0]?.expiresAt }.map { max(0, $0 - now) }
                let average = ttls.isEmpty ? 0 : ttls.reduce(0, +) / Int64(ttls.count)
                let subexpiry = database.entries.values.filter { entry in
                    if case .hash(let hash) = entry.value { return hash.hasExpiringFields }
                    return false
                }.count
                lines.append("db\(index):keys=\(database.count),expires=\(ttls.count),avg_ttl=\(average),subexpiry=\(subexpiry)")
            }
        default:
            return ""
        }
        return lines.map { $0 + "\r\n" }.joined()
    }

    // MARK: CONFIG

    /// CONFIG GET: returns the parameters matching glob patterns, with their values.
    func configGet(_ call: RedisSampleCall) -> RedisValue {
        let pairs = state.settings.matching(Array(call.arguments.dropFirst(2)))
        return call.reply.map(pairs.map { (RedisValue.bulk($0.0), RedisValue.bulk($0.1)) })
    }

    /// CONFIG SET: changes parameters; all change together or none do.
    func configSet(_ call: RedisSampleCall) -> RedisValue {
        guard call.count % 2 == 0 else { return RedisSampleError.wrongArity("config|set") }
        let pairs = stride(from: 2, to: call.count, by: 2).map { (call[$0], call[$0 + 1]) }
        if let error = state.settings.set(pairs) { return RedisSampleError.reply(error) }
        if let limit = state.settings.integer("slowlog-max-len"), state.slowlog.count > Int(limit) {
            state.slowlog.removeLast(state.slowlog.count - Int(limit))
        }
        return .okStatus
    }

    /// CONFIG RESETSTAT: resets the statistics INFO reports.
    func configResetStatistics(_ call: RedisSampleCall) -> RedisValue {
        state.totalCommandsProcessed = 0
        state.commandMicroseconds = 0
        state.commandStats = [:]
        state.errorStats = [:]
        state.totalErrorReplies = 0
        state.keyspaceHits = 0
        state.keyspaceMisses = 0
        state.expiredKeys = 0
        state.expiredSubkeys = 0
        state.totalConnectionsReceived = 0
        state.baseline.commandsProcessed = 0
        state.baseline.connectionsReceived = 0
        state.baseline.keyspaceHits = 0
        state.baseline.keyspaceMisses = 0
        state.baseline.expiredKeys = 0
        state.memoryPeak = 0
        return .okStatus
    }

    /// CONFIG REWRITE: writes the running configuration to the configuration file.
    func configRewrite(_ call: RedisSampleCall) -> RedisValue {
        RedisSampleError.reply("ERR The server is running without a config file")
    }

    /// CONFIG HELP: lists CONFIG's subcommands.
    func configHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("CONFIG", [
            ("GET <pattern>", "Show the parameters whose names match a glob pattern, with their values."),
            ("SET <directive> <value>", "Change a parameter; several pairs change together or not at all."),
            ("RESETSTAT", "Reset the statistics INFO reports."),
            ("REWRITE", "Write the current parameters to the configuration file."),
        ])
    }

    // MARK: SLOWLOG

    /// SLOWLOG GET: returns the newest slow log entries.
    func slowlogGet(_ call: RedisSampleCall) -> RedisValue {
        var count = 10
        if call.count == 3 {
            guard let parsed = RedisSampleNumbers.integer(call[2]), parsed >= -1 else {
                return RedisSampleError.reply("ERR count should be greater than or equal to -1")
            }
            count = parsed == -1 ? Int.max : Int(min(parsed, Int64(Int32.max)))
        } else if call.count > 3 {
            return RedisSampleError.wrongArity("slowlog|get")
        }
        return .array(state.slowlog.prefix(count).map { entry in
            .array([.integer(entry.id), .integer(entry.time), .integer(entry.microseconds), .array(entry.arguments.map { .bulk($0) }),
                    .bulk(entry.address), .bulk(entry.clientName)])
        })
    }

    /// SLOWLOG LEN: returns how many entries the slow log holds.
    func slowlogLength(_ call: RedisSampleCall) -> RedisValue { .number(state.slowlog.count) }

    /// SLOWLOG RESET: empties the slow log.
    func slowlogReset(_ call: RedisSampleCall) -> RedisValue {
        state.slowlog = []
        return .okStatus
    }

    /// SLOWLOG HELP: lists SLOWLOG's subcommands.
    func slowlogHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("SLOWLOG", [
            ("GET [<count>]", "Show the newest <count> entries (10 by default, -1 for all)."),
            ("LEN", "Tell how many entries the slow log holds."),
            ("RESET", "Empty the slow log."),
        ])
    }

    // MARK: Time and persistence

    /// TIME: returns the server's time as seconds and microseconds.
    func time(_ call: RedisSampleCall) -> RedisValue {
        let micros = call.now % 1000 * 1000 + Int64(state.monitorSequence % 1000)
        return .array([.bulk(Data(String(call.now / 1000).utf8)), .bulk(Data(String(micros).utf8))])
    }

    /// LASTSAVE: returns the Unix time of the last successful save.
    func lastsave(_ call: RedisSampleCall) -> RedisValue { .integer(state.lastSave / 1000) }

    /// SAVE and BGSAVE: saves the dataset to disk, waiting until it's done.
    func save(_ call: RedisSampleCall) -> RedisValue {
        state.lastSave = call.now
        state.dirty = 0
        state.baseline.rdbChangesSinceLastSave = 0
        return call.name == "SAVE" ? .okStatus : .simple("Background saving started")
    }

    /// ROLE: tells whether the server is a primary or a replica, and its replication state.
    func role(_ call: RedisSampleCall) -> RedisValue {
        .array([.bulk("master"), .integer(Int64(0)), .array([])])
    }

    /// MODULE LIST: lists the loaded modules.
    func moduleList(_ call: RedisSampleCall) -> RedisValue { .array(moduleDescriptions(call.reply)) }

    /// MODULE HELP: lists MODULE's subcommands.
    func moduleHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("MODULE", [("LIST", "Show the loaded modules: their names, versions and paths.")])
    }

    /// DEBUG: commands for debugging the server (refused unless the server allows them).
    func debug(_ call: RedisSampleCall) -> RedisValue {
        RedisSampleError.reply("ERR DEBUG command not allowed. If the enable-debug-command option is set to \"local\", you can run it from a local connection, otherwise you need to set this option in the configuration file, and then restart the server.")
    }

    // MARK: ACL

    /// ACL WHOAMI: returns the user this connection signed in as.
    func aclWhoAmI(_ call: RedisSampleCall) -> RedisValue { .bulk("default") }

    /// ACL USERS: lists the user names.
    func aclUsers(_ call: RedisSampleCall) -> RedisValue { .array([.bulk("default")]) }

    /// ACL LIST: lists the users with their rules.
    func aclList(_ call: RedisSampleCall) -> RedisValue {
        .array([.bulk("user default on nopass sanitize-payload ~* &* +@all")])
    }

    static let aclCategories = ["keyspace", "read", "write", "set", "sortedset", "list", "hash", "string", "bitmap", "hyperloglog", "geo",
                                "stream", "pubsub", "admin", "fast", "slow", "blocking", "dangerous", "connection", "transaction",
                                "scripting", "json"]

    /// ACL CAT: lists the command categories, or the commands in one.
    func aclCategory(_ call: RedisSampleCall) -> RedisValue {
        guard call.count == 3 else { return .array(Self.aclCategories.map { .bulk($0) }) }
        let category = call.text(2).lowercased()
        guard Self.aclCategories.contains(category) else { return RedisSampleError.reply("ERR Unknown category '\(call.text(2))'") }
        var names: [String] = []
        for spec in RedisSampleCommandTable.commands.values.sorted(by: { $0.name < $1.name }) {
            if spec.subcommands.isEmpty {
                if spec.categories.contains("@" + category) { names.append(spec.name) }
            } else {
                for subcommand in spec.subcommands.values.sorted(by: { $0.name < $1.name }) where subcommand.categories.contains("@" + category) {
                    names.append(subcommand.name)
                }
            }
        }
        return .array(names.map { .bulk($0) })
    }

    /// ACL HELP: lists ACL's subcommands.
    func aclHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("ACL", [
            ("CAT [<category>]", "Show the command categories, or the commands in one."),
            ("LIST", "Show the users and their rules."),
            ("USERS", "Show the user names."),
            ("WHOAMI", "Show the user this connection signed in as."),
        ])
    }

    // MARK: COMMAND

    /// COMMAND COUNT: returns how many commands the server has.
    func commandCount(_ call: RedisSampleCall) -> RedisValue { .number(RedisSampleCommandTable.commands.count) }

    /// `COMMAND INFO`'s description of one command.
    func commandInfo(_ spec: RedisSampleCommandSpec, _ builder: RedisSampleReplyBuilder) -> RedisValue {
        let flags = spec.flags.filter { !["skip_slowlog", "skip_monitor"].contains($0) }.map { RedisValue.simple($0) }
        let categories = spec.categories.map { RedisValue.simple($0) }
        var keySpecs: [RedisValue] = []
        if spec.firstKey > 0 {
            let access = spec.isWrite ? ["RW", "update"] : ["RO", "access"]
            keySpecs.append(builder.map(named: [
                ("flags", builder.isRESP3 ? .set(access.map { .simple($0) }) : .array(access.map { .simple($0) })),
                ("begin_search", builder.map(named: [("type", .bulk("index")), ("spec", builder.map(named: [("index", .number(spec.firstKey))]))])),
                ("find_keys", builder.map(named: [("type", .bulk("range")), ("spec", builder.map(named: [
                    ("lastkey", .number(spec.lastKey < 0 ? spec.lastKey : spec.lastKey - spec.firstKey)),
                    ("keystep", .number(spec.keyStep)),
                    ("limit", .integer(0)),
                ]))])),
            ]))
        }
        let subcommands = spec.subcommands.values.sorted { $0.name < $1.name }.map { commandInfo($0, builder) }
        return .array([
            .bulk(spec.name),
            .number(spec.arity),
            builder.isRESP3 ? .set(flags) : .array(flags),
            .number(spec.firstKey),
            .number(spec.lastKey),
            .number(spec.keyStep),
            builder.isRESP3 ? .set(categories) : .array(categories),
            .array([]),
            .array(keySpecs),
            .array(subcommands),
        ])
    }

    /// COMMAND without a subcommand: every command's description.
    func command(_ call: RedisSampleCall) -> RedisValue {
        .array(RedisSampleCommandTable.commands.values.sorted { $0.name < $1.name }.map { commandInfo($0, call.reply) })
    }

    /// COMMAND INFO: describes commands: arity, flags, key positions and categories.
    func commandInfoCommand(_ call: RedisSampleCall) -> RedisValue {
        guard call.count > 2 else { return command(call) }
        return .array(call.arguments.dropFirst(2).map { name in
            let lowered = RedisSampleText.string(name).lowercased()
            if let spec = RedisSampleCommandTable.commands[lowered] { return commandInfo(spec, call.reply) }
            let parts = lowered.split(separator: "|").map(String.init)
            if parts.count == 2, let subcommand = RedisSampleCommandTable.commands[parts[0]]?.subcommands[lowered] {
                return commandInfo(subcommand, call.reply)
            }
            return .null
        })
    }

    /// One argument as `COMMAND DOCS` describes it.
    private func docArgument(_ argument: RedisSampleDocArgument, _ builder: RedisSampleReplyBuilder) -> RedisValue {
        var fields: [(String, RedisValue)] = [("name", .bulk(argument.name)), ("type", .bulk(argument.type))]
        if argument.type != "oneof", argument.type != "block" { fields.append(("display_text", .bulk(argument.name))) }
        if let index = argument.keySpecIndex { fields.append(("key_spec_index", .number(index))) }
        if let token = argument.token { fields.append(("token", .bulk(token))) }
        var flags: [RedisValue] = []
        if argument.isOptional { flags.append(.simple("optional")) }
        if argument.isMultiple { flags.append(.simple("multiple")) }
        if !flags.isEmpty { fields.append(("flags", builder.isRESP3 ? .set(flags) : .array(flags))) }
        if !argument.arguments.isEmpty { fields.append(("arguments", .array(argument.arguments.map { docArgument($0, builder) }))) }
        return builder.map(named: fields)
    }

    /// `COMMAND DOCS`'s description of one command, in PuggleSoft's words.
    func commandDocs(_ spec: RedisSampleCommandSpec, _ builder: RedisSampleReplyBuilder) -> RedisValue {
        var fields: [(String, RedisValue)] = [
            ("summary", .bulk(spec.summary)),
            ("since", .bulk(spec.since)),
            ("group", .bulk(spec.group)),
            ("complexity", .bulk(spec.complexity)),
        ]
        if let module = spec.module { fields.append(("module", .bulk(module))) }
        let arguments = RedisSampleDocsSyntax.arguments(spec.syntax)
        if !arguments.isEmpty { fields.append(("arguments", .array(arguments.map { docArgument($0, builder) }))) }
        if !spec.subcommands.isEmpty {
            let subcommands = spec.subcommands.values.sorted { $0.name < $1.name }
            fields.append(("subcommands", builder.map(subcommands.map { (RedisValue.bulk($0.name), commandDocs($0, builder)) })))
        }
        return builder.map(named: fields)
    }

    /// COMMAND DOCS: returns commands' documentation: summaries, versions and arguments.
    func commandDocsCommand(_ call: RedisSampleCall) -> RedisValue {
        let specs: [RedisSampleCommandSpec]
        if call.count > 2 {
            specs = call.arguments.dropFirst(2).compactMap { name in
                let lowered = RedisSampleText.string(name).lowercased()
                if let spec = RedisSampleCommandTable.commands[lowered] { return spec }
                let parts = lowered.split(separator: "|").map(String.init)
                return parts.count == 2 ? RedisSampleCommandTable.commands[parts[0]]?.subcommands[lowered] : nil
            }
        } else {
            specs = RedisSampleCommandTable.commands.values.sorted { $0.name < $1.name }
        }
        return call.reply.map(specs.map { (RedisValue.bulk($0.name), commandDocs($0, call.reply)) })
    }

    /// COMMAND LIST: lists command names, perhaps filtered by module, category or pattern.
    func commandList(_ call: RedisSampleCall) -> RedisValue {
        var names = RedisSampleCommandTable.commands.keys.sorted()
        if call.count > 2 {
            guard call.count == 5, call.upper(2) == "FILTERBY" else { return RedisSampleError.syntax }
            let value = call.text(4)
            switch call.upper(3) {
            case "MODULE":
                names = names.filter { RedisSampleCommandTable.commands[$0]?.module?.lowercased() == value.lowercased() }
            case "ACLCAT":
                names = names.filter { RedisSampleCommandTable.commands[$0]?.categories.contains("@" + value.lowercased()) ?? false }
            case "PATTERN":
                names = names.filter { RedisSampleText.matches(value, $0, ignoringCase: true) }
            default:
                return RedisSampleError.syntax
            }
        }
        return .array(names.map { .bulk($0) })
    }

    /// COMMAND GETKEYS: returns which arguments of a command line are keys.
    func commandGetKeys(_ call: RedisSampleCall) -> RedisValue {
        let arguments = Array(call.arguments.dropFirst(2))
        guard let first = arguments.first, let spec = RedisSampleCommandTable.commands[RedisSampleText.string(first).lowercased()] else {
            return RedisSampleError.reply("ERR Invalid command specified")
        }
        guard case .success(let resolved) = spec.resolve(arguments) else {
            return RedisSampleError.reply("ERR Invalid number of arguments specified for command")
        }
        guard resolved.firstKey > 0 else { return RedisSampleError.reply("ERR The command has no key arguments") }
        let last = resolved.lastKey < 0 ? arguments.count + resolved.lastKey : resolved.lastKey
        var keys: [RedisValue] = []
        var index = resolved.firstKey
        while index <= last, index < arguments.count {
            keys.append(.bulk(arguments[index]))
            index += max(1, resolved.keyStep)
        }
        return .array(keys)
    }

    /// COMMAND HELP: lists COMMAND's subcommands.
    func commandHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("COMMAND", [
            ("(no subcommand)", "Describe every command."),
            ("COUNT", "Tell how many commands the server has."),
            ("DOCS [<command-name> ...]", "Show the documentation of commands, or of all of them."),
            ("GETKEYS <full-command>", "Show which arguments of a command line are keys."),
            ("INFO [<command-name> ...]", "Describe commands: arity, flags, key positions and categories."),
            ("LIST [FILTERBY (MODULE <module-name>|ACLCAT <category>|PATTERN <pattern>)]", "List command names, perhaps filtered."),
        ])
    }
}
