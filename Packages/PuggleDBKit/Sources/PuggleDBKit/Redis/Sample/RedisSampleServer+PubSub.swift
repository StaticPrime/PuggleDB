import Foundation

// Transactions (MULTI, EXEC, DISCARD, WATCH, UNWATCH), Pub/Sub between the server's own clients (SUBSCRIBE, PSUBSCRIBE,
// SSUBSCRIBE, their UNSUBSCRIBEs, PUBLISH, SPUBLISH, PUBSUB CHANNELS/NUMSUB/NUMPAT/SHARDCHANNELS/SHARDNUMSUB) and
// MONITOR.
extension RedisSampleServer {
    // MARK: Transactions

    /// MULTI: starts a transaction: the commands after it queue until EXEC.
    func multi(_ call: RedisSampleCall) -> RedisValue {
        guard call.client.transaction == nil else { return RedisSampleError.reply("ERR MULTI calls can not be nested") }
        call.client.transaction = []
        call.client.transactionFailed = false
        return .okStatus
    }

    /// EXEC: runs the queued commands together, unless a watched key changed.
    func exec(_ call: RedisSampleCall) -> RedisValue {
        let client = call.client
        guard let queued = client.transaction else { return RedisSampleError.reply("ERR EXEC without MULTI") }
        client.transaction = nil
        defer {
            client.transactionFailed = false
            unwatchAll(client)
        }
        if client.transactionFailed { return RedisSampleError.reply("EXECABORT Transaction discarded because of previous errors.") }
        if client.watchedKeyChanged { return .null }
        var replies: [RedisValue] = []
        for arguments in queued {
            let name = RedisSampleText.string(arguments[0]).lowercased()
            guard let spec = RedisSampleCommandTable.commands[name], case .success(let resolved) = spec.resolve(arguments) else {
                replies.append(RedisSampleError.unknownCommand(arguments))
                continue
            }
            client.lastCommand = resolved.name
            replies.append(contentsOf: execute(resolved, arguments, client: client, now: call.now).prefix(1))
        }
        client.lastCommand = "exec"
        return .array(replies)
    }

    /// DISCARD: drops the queued commands and ends the transaction.
    func discard(_ call: RedisSampleCall) -> RedisValue {
        guard call.client.transaction != nil else { return RedisSampleError.reply("ERR DISCARD without MULTI") }
        call.client.transaction = nil
        call.client.transactionFailed = false
        unwatchAll(call.client)
        return .okStatus
    }

    /// WATCH: makes the next EXEC fail when any of the keys changes first.
    func watch(_ call: RedisSampleCall) -> RedisValue {
        guard call.client.transaction == nil else { return RedisSampleError.reply("ERR WATCH inside MULTI is not allowed") }
        for key in call.arguments.dropFirst() where !call.client.watched.contains(where: { $0.0 == call.database && $0.1 == key }) {
            call.client.watched.append((call.database, key))
            state.watchedKeys[call.database, default: [:]][key, default: []].insert(call.client.id)
        }
        return .okStatus
    }

    /// UNWATCH: forgets the watched keys.
    func unwatch(_ call: RedisSampleCall) -> RedisValue {
        unwatchAll(call.client)
        return .okStatus
    }

    // MARK: Subscriptions

    enum SubscriptionKind {
        case channel, pattern, shard

        var subscribeWord: String {
            switch self {
            case .channel: "subscribe"
            case .pattern: "psubscribe"
            case .shard: "ssubscribe"
            }
        }
    }

    /// The subscribers of each channel, pattern or shard channel.
    private func subscribers(_ kind: SubscriptionKind) -> [Data: [Int64]] {
        switch kind {
        case .channel: state.channels
        case .pattern: state.patterns
        case .shard: state.shardChannels
        }
    }

    /// Sets a channel's, pattern's or shard channel's subscribers (nil when none are left).
    private func setSubscribers(_ kind: SubscriptionKind, _ name: Data, _ ids: [Int64]?) {
        switch kind {
        case .channel: state.channels[name] = ids
        case .pattern: state.patterns[name] = ids
        case .shard: state.shardChannels[name] = ids
        }
    }

    /// Removes a client from a channel's, pattern's or shard channel's subscribers.
    func unsubscribeChannel(_ name: Data, client: Int64, kind: SubscriptionKind) {
        var ids = subscribers(kind)[name] ?? []
        ids.removeAll { $0 == client }
        setSubscribers(kind, name, ids.isEmpty ? nil : ids)
    }

    /// A subscription message: an array in RESP2, a push in RESP3.
    private func message(_ values: [RedisValue], for client: RedisSampleClient) -> RedisValue {
        client.protocolVersion == 3 ? .push(values) : .array(values)
    }

    /// Subscribes the client, confirming each channel or pattern.
    private func subscribe(_ call: RedisSampleCall, kind: SubscriptionKind) -> RedisValue {
        let client = call.client
        var replies: [RedisValue] = []
        for name in call.arguments.dropFirst() {
            var list: [Data]
            switch kind {
            case .channel: list = client.channels
            case .pattern: list = client.patterns
            case .shard: list = client.shardChannels
            }
            if !list.contains(name) {
                list.append(name)
                var ids = subscribers(kind)[name] ?? []
                ids.append(client.id)
                setSubscribers(kind, name, ids)
            }
            switch kind {
            case .channel: client.channels = list
            case .pattern: client.patterns = list
            case .shard: client.shardChannels = list
            }
            let count = kind == .shard ? client.shardChannels.count : client.channels.count + client.patterns.count
            replies.append(message([.bulk(kind.subscribeWord), .bulk(name), .number(count)], for: client))
        }
        return .array(replies)
    }

    /// Unsubscribes the client from some or all channels or patterns, confirming each (or once when there were none).
    private func unsubscribe(_ call: RedisSampleCall, kind: SubscriptionKind) -> RedisValue {
        let client = call.client
        let word: String
        switch kind {
        case .channel: word = "unsubscribe"
        case .pattern: word = "punsubscribe"
        case .shard: word = "sunsubscribe"
        }
        var names = Array(call.arguments.dropFirst())
        let current: [Data]
        switch kind {
        case .channel: current = client.channels
        case .pattern: current = client.patterns
        case .shard: current = client.shardChannels
        }
        if names.isEmpty { names = current }
        var replies: [RedisValue] = []
        for name in names {
            switch kind {
            case .channel: client.channels.removeAll { $0 == name }
            case .pattern: client.patterns.removeAll { $0 == name }
            case .shard: client.shardChannels.removeAll { $0 == name }
            }
            unsubscribeChannel(name, client: client.id, kind: kind)
            let count = kind == .shard ? client.shardChannels.count : client.channels.count + client.patterns.count
            replies.append(message([.bulk(word), .bulk(name), .number(count)], for: client))
        }
        if replies.isEmpty {
            let count = kind == .shard ? client.shardChannels.count : client.channels.count + client.patterns.count
            replies.append(message([.bulk(word), .null, .number(count)], for: client))
        }
        return .array(replies)
    }

    /// SUBSCRIBE: listens for messages published to channels.
    func subscribeChannels(_ call: RedisSampleCall) -> RedisValue { subscribe(call, kind: .channel) }
    /// PSUBSCRIBE: listens for messages published to channels matching patterns.
    func subscribePatterns(_ call: RedisSampleCall) -> RedisValue { subscribe(call, kind: .pattern) }
    /// SSUBSCRIBE: listens for messages published to shard channels.
    func subscribeShardChannels(_ call: RedisSampleCall) -> RedisValue { subscribe(call, kind: .shard) }
    /// UNSUBSCRIBE: stops listening to channels, or to all of them.
    func unsubscribeChannels(_ call: RedisSampleCall) -> RedisValue { unsubscribe(call, kind: .channel) }
    /// PUNSUBSCRIBE: stops listening to patterns, or to all of them.
    func unsubscribePatterns(_ call: RedisSampleCall) -> RedisValue { unsubscribe(call, kind: .pattern) }
    /// SUNSUBSCRIBE: stops listening to shard channels, or to all of them.
    func unsubscribeShardChannels(_ call: RedisSampleCall) -> RedisValue { unsubscribe(call, kind: .shard) }

    /// Delivers a message to every subscriber of the channel (and of matching patterns) and returns how many got it.
    @discardableResult
    func publish(channel: Data, message payload: Data, sharded: Bool = false) -> Int {
        var receivers = 0
        if sharded {
            for id in state.shardChannels[channel] ?? [] {
                guard let client = state.clients[id] else { continue }
                client.messages?(message([.bulk("smessage"), .bulk(channel), .bulk(payload)], for: client))
                receivers += 1
            }
            return receivers
        }
        for id in state.channels[channel] ?? [] {
            guard let client = state.clients[id] else { continue }
            client.messages?(message([.bulk("message"), .bulk(channel), .bulk(payload)], for: client))
            receivers += 1
        }
        for (pattern, ids) in state.patterns.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) })
        where RedisSampleText.matches(pattern, channel) {
            for id in ids {
                guard let client = state.clients[id] else { continue }
                client.messages?(message([.bulk("pmessage"), .bulk(pattern), .bulk(channel), .bulk(payload)], for: client))
                receivers += 1
            }
        }
        return receivers
    }

    /// PUBLISH and SPUBLISH: sends a message to a channel's subscribers and returns how many got it.
    func publishCommand(_ call: RedisSampleCall) -> RedisValue {
        .number(publish(channel: call[1], message: call[2], sharded: call.name == "SPUBLISH"))
    }

    /// PUBSUB CHANNELS and PUBSUB SHARDCHANNELS: lists the channels with subscribers.
    func pubsubChannels(_ call: RedisSampleCall) -> RedisValue {
        let sharded = call.upper(1) == "SHARDCHANNELS"
        let names = (sharded ? state.shardChannels : state.channels).keys.sorted { $0.lexicographicallyPrecedes($1) }
        let pattern = call.count > 2 ? call[2] : nil
        return .array(names.filter { name in pattern.map { RedisSampleText.matches($0, name) } ?? true }.map { .bulk($0) })
    }

    /// PUBSUB NUMSUB and PUBSUB SHARDNUMSUB: returns how many clients subscribe to each channel.
    func pubsubCount(_ call: RedisSampleCall) -> RedisValue {
        let sharded = call.upper(1) == "SHARDNUMSUB"
        var values: [RedisValue] = []
        for name in call.arguments.dropFirst(2) {
            values.append(.bulk(name))
            values.append(.number((sharded ? state.shardChannels : state.channels)[name]?.count ?? 0))
        }
        return .array(values)
    }

    /// PUBSUB NUMPAT: returns how many patterns have subscribers.
    func pubsubPatternCount(_ call: RedisSampleCall) -> RedisValue { .number(state.patterns.count) }

    /// PUBSUB HELP: lists PUBSUB's subcommands.
    func pubsubHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("PUBSUB", [
            ("CHANNELS [<pattern>]", "Show the channels with subscribers, perhaps those matching a pattern."),
            ("NUMPAT", "Tell how many patterns have subscribers."),
            ("NUMSUB [<channel> ...]", "Tell how many clients subscribe to each channel."),
            ("SHARDCHANNELS [<pattern>]", "Show the shard channels with subscribers."),
            ("SHARDNUMSUB [<shardchannel> ...]", "Tell how many clients subscribe to each shard channel."),
        ])
    }

    // MARK: MONITOR

    /// MONITOR: streams every command the server runs to this connection.
    func monitor(_ call: RedisSampleCall) -> RedisValue {
        guard call.client.transaction == nil else { return RedisSampleError.reply("ERR MONITOR isn't allowed inside MULTI") }
        guard !call.client.isMonitor else { return .okStatus }
        call.client.isMonitor = true
        state.monitors.append(call.client.id)
        return .okStatus
    }
}
