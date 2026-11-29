import Foundation

// Connection commands: PING, ECHO, SELECT, HELLO, AUTH, CLIENT …, QUIT, RESET.
extension RedisSampleServer {
    /// The module JSON documents come from, as `MODULE LIST` and `HELLO` report it.
    static let jsonModuleVersion: Int64 = 80200

    /// PING: answers PONG, or echoes the message it's given.
    func ping(_ call: RedisSampleCall) -> RedisValue {
        guard call.count <= 2 else { return RedisSampleError.wrongArity("ping") }
        if call.client.protocolVersion == 2, call.client.subscriptionCount > 0 {
            return .array([.bulk("pong"), .bulk(call.count == 2 ? call[1] : Data())])
        }
        return call.count == 2 ? .bulk(call[1]) : .simple("PONG")
    }

    /// ECHO: sends the message back.
    func echo(_ call: RedisSampleCall) -> RedisValue { .bulk(call[1]) }

    /// SELECT: switches the connection to another logical database.
    func select(_ call: RedisSampleCall) -> RedisValue {
        guard let index = RedisSampleNumbers.integer(call[1]) else { return RedisSampleError.notInteger }
        guard index >= 0, index < Int64(state.databases.count) else { return RedisSampleError.databaseOutOfRange }
        call.client.database = Int(index)
        return .okStatus
    }

    /// SWAPDB: swaps the contents of two databases.
    func swapdb(_ call: RedisSampleCall) -> RedisValue {
        guard let first = RedisSampleNumbers.integer(call[1]), let second = RedisSampleNumbers.integer(call[2]) else {
            return RedisSampleError.reply("ERR invalid first DB index")
        }
        guard first >= 0, first < Int64(state.databases.count), second >= 0, second < Int64(state.databases.count) else {
            return RedisSampleError.databaseOutOfRange
        }
        state.databases.swapAt(Int(first), Int(second))
        return .okStatus
    }

    // MARK: HELLO and AUTH

    /// HELLO: chooses the protocol (RESP2 or RESP3), optionally signs in and names the connection, and describes the server.
    func hello(_ call: RedisSampleCall) -> RedisValue {
        var protocolVersion = call.client.protocolVersion
        var newName: String??
        if call.count >= 2 {
            guard let requested = RedisSampleNumbers.integer(call[1]) else {
                return RedisSampleError.reply("ERR Protocol version is not an integer or out of range")
            }
            var index = 2
            while index < call.count {
                let option = call.upper(index)
                if option == "AUTH", index + 2 < call.count {
                    if let refusal = authenticate(user: call[index + 1], password: call[index + 2]) { return refusal }
                    index += 3
                } else if option == "SETNAME", index + 1 < call.count {
                    guard Self.isValidClientName(call[index + 1]) else {
                        return RedisSampleError.reply("ERR Client names cannot contain spaces, newlines or special characters.")
                    }
                    newName = .some(call[index + 1].isEmpty ? nil : call.text(index + 1))
                    index += 2
                } else {
                    return RedisSampleError.reply("ERR Syntax error in HELLO option '\(call.text(index))'")
                }
            }
            guard requested == 2 || requested == 3 else { return RedisSampleError.reply("NOPROTO unsupported protocol version") }
            protocolVersion = Int(requested)
        }
        if let newName { call.client.name = newName }
        call.client.protocolVersion = protocolVersion
        let builder = RedisSampleReplyBuilder(protocolVersion: protocolVersion)
        return builder.map(named: [
            ("server", .bulk("redis")),
            ("version", .bulk(configuration.version.description)),
            ("proto", .integer(Int64(protocolVersion))),
            ("id", .integer(call.client.id)),
            ("mode", .bulk("standalone")),
            ("role", .bulk("master")),
            ("modules", .array(moduleDescriptions(builder))),
        ])
    }

    /// The loaded modules as `HELLO` and `MODULE LIST` describe them.
    func moduleDescriptions(_ builder: RedisSampleReplyBuilder) -> [RedisValue] {
        [builder.map(named: [
            ("name", .bulk("ReJSON")),
            ("ver", .integer(Self.jsonModuleVersion)),
            ("path", .bulk("/usr/local/lib/redis/modules/rejson.so")),
            ("args", .array([])),
        ])]
    }

    /// Nil when the user and password are accepted (the default user needs no password), else the refusal.
    private func authenticate(user: Data, password: Data) -> RedisValue? {
        RedisSampleText.string(user) == "default" ? nil : RedisSampleError.reply("WRONGPASS invalid username-password pair or user is disabled.")
    }

    /// AUTH: signs the connection in as a user.
    func auth(_ call: RedisSampleCall) -> RedisValue {
        if call.count == 2 {
            return RedisSampleError.reply("ERR AUTH <password> called without any password configured for the default user. Are you sure your configuration is correct?")
        }
        guard call.count == 3 else { return RedisSampleError.syntax }
        return authenticate(user: call[1], password: call[2]) ?? .okStatus
    }

    // MARK: QUIT and RESET

    /// QUIT: closes the connection once the reply is sent.
    func quit(_ call: RedisSampleCall) -> RedisValue {
        let id = call.client.id
        state.pendingClose.insert(id)
        return .okStatus
    }

    /// Closes clients that asked to (`QUIT`) once their reply is out.
    func closePendingClients() {
        guard !state.pendingClose.isEmpty else { return }
        let ids = state.pendingClose
        state.pendingClose = []
        for id in ids { removeClient(id, notify: true) }
    }

    /// RESET: returns the connection to its starting state: no transaction, subscriptions, MONITOR, name, or database but 0.
    func reset(_ call: RedisSampleCall) -> RedisValue {
        let client = call.client
        client.transaction = nil
        client.transactionFailed = false
        unwatchAll(client)
        for channel in client.channels { unsubscribeChannel(channel, client: client.id, kind: .channel) }
        for pattern in client.patterns { unsubscribeChannel(pattern, client: client.id, kind: .pattern) }
        for channel in client.shardChannels { unsubscribeChannel(channel, client: client.id, kind: .shard) }
        client.channels = []
        client.patterns = []
        client.shardChannels = []
        if client.isMonitor {
            client.isMonitor = false
            state.monitors.removeAll { $0 == client.id }
        }
        client.database = 0
        client.name = nil
        client.protocolVersion = 2
        return .simple("RESET")
    }

    // MARK: CLIENT

    static func isValidClientName(_ name: Data) -> Bool {
        name.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }

    /// CLIENT SETNAME: names the connection, as CLIENT LIST shows it.
    func clientSetName(_ call: RedisSampleCall) -> RedisValue {
        guard Self.isValidClientName(call[2]) else {
            return RedisSampleError.reply("ERR Client names cannot contain spaces, newlines or special characters.")
        }
        call.client.name = call[2].isEmpty ? nil : call.text(2)
        return .okStatus
    }

    /// CLIENT GETNAME: returns the connection's name.
    func clientGetName(_ call: RedisSampleCall) -> RedisValue {
        call.client.name.map { .bulk($0) } ?? .null
    }

    /// CLIENT ID: returns the connection's ID.
    func clientID(_ call: RedisSampleCall) -> RedisValue { .integer(call.client.id) }

    /// CLIENT INFO: describes this connection, as one line of CLIENT LIST.
    func clientInfo(_ call: RedisSampleCall) -> RedisValue {
        call.reply.verbatim(clientLine(call.client, current: call.client, now: call.now) + "\n")
    }

    /// CLIENT LIST: describes every open connection, one line each.
    func clientList(_ call: RedisSampleCall) -> RedisValue {
        var type: String?
        var ids: Set<Int64>?
        var index = 2
        while index < call.count {
            switch call.upper(index) {
            case "TYPE" where index + 1 < call.count:
                let requested = call.text(index + 1).lowercased()
                guard ["normal", "master", "replica", "slave", "pubsub"].contains(requested) else {
                    return RedisSampleError.reply("ERR Unknown client type '\(call.text(index + 1))'")
                }
                type = requested
                index += 2
            case "ID" where index + 1 < call.count:
                var found: Set<Int64> = []
                index += 1
                while index < call.count {
                    guard let id = RedisSampleNumbers.integer(call[index]), id > 0 else { return RedisSampleError.reply("ERR Invalid client ID") }
                    found.insert(id)
                    index += 1
                }
                ids = found
            default:
                return RedisSampleError.syntax
            }
        }
        let clients = state.clients.values.sorted { $0.id < $1.id }.filter { client in
            if client.isInternal { return false }
            if let ids, !ids.contains(client.id) { return false }
            switch type {
            case "pubsub": return client.subscriptionCount > 0
            case "master", "replica", "slave": return client.isMonitor && type != "master"
            case "normal": return client.subscriptionCount == 0 && !client.isMonitor
            default: return true
            }
        }
        let text = clients.map { clientLine($0, current: call.client, now: call.now) + "\n" }.joined()
        return call.reply.verbatim(text)
    }

    /// One client's line as `CLIENT LIST` writes it.
    func clientLine(_ client: RedisSampleClient, current: RedisSampleClient, now: Int64) -> String {
        let isCurrent = client.id == current.id
        var flags = ""
        if client.isMonitor { flags += "O" }
        if client.subscriptionCount > 0 { flags += "P" }
        if client.transaction != nil { flags += "x" }
        if client.watchedKeyChanged { flags += "d" }
        if flags.isEmpty { flags = "N" }
        let age = max(0, (now - client.createdAt) / 1000)
        let idle = isCurrent ? 0 : max(0, (now - client.lastInteraction) / 1000)
        let queryBuffer = isCurrent ? 26 : 0
        let fields: [(String, String)] = [
            ("id", "\(client.id)"),
            ("addr", client.address),
            ("laddr", "\(configuration.host):\(configuration.port)"),
            ("fd", "\(8 + client.id % 1000)"),
            ("name", client.name ?? ""),
            ("age", "\(age)"),
            ("idle", "\(idle)"),
            ("flags", flags),
            ("db", "\(client.database)"),
            ("sub", "\(client.channels.count)"),
            ("psub", "\(client.patterns.count)"),
            ("ssub", "\(client.shardChannels.count)"),
            ("multi", "\(client.transaction.map { $0.count } ?? -1)"),
            ("watch", "\(client.watched.count)"),
            ("qbuf", "\(queryBuffer)"),
            ("qbuf-free", isCurrent ? "20448" : "0"),
            ("argv-mem", isCurrent ? "10" : "0"),
            ("multi-mem", "0"),
            ("rbs", isCurrent ? "1024" : "1024"),
            ("rbp", isCurrent ? "0" : "0"),
            ("obl", "0"),
            ("oll", "0"),
            ("omem", "0"),
            ("tot-mem", isCurrent ? "22426" : "\(1928 + (client.subscriptionCount > 0 ? 512 : 0))"),
            ("events", "r"),
            ("cmd", client.lastCommand),
            ("user", "default"),
            ("redir", "-1"),
            ("resp", "\(client.protocolVersion)"),
            ("lib-name", client.libraryName),
            ("lib-ver", client.libraryVersion),
            ("io-thread", "0"),
            ("tot-net-in", "\(client.totalNetInput)"),
            ("tot-net-out", "\(client.totalNetOutput)"),
            ("tot-cmds", "\(client.totalCommands)"),
        ]
        return fields.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
    }

    /// CLIENT KILL: closes connections by address, ID, user, type or age.
    func clientKill(_ call: RedisSampleCall) -> RedisValue {
        if call.count == 3 {
            let address = call.text(2)
            guard let target = state.clients.values.first(where: { $0.address == address && !$0.isInternal }) else {
                return RedisSampleError.reply("ERR No such client")
            }
            killClient(target.id, by: call.client.id)
            return .okStatus
        }
        var id: Int64?
        var address: String?
        var localAddress: String?
        var user: String?
        var type: String?
        var skipMe = true
        var maximumAge: Int64?
        var index = 2
        while index < call.count {
            guard index + 1 < call.count else { return RedisSampleError.syntax }
            let value = call.text(index + 1)
            switch call.upper(index) {
            case "ID":
                guard let parsed = RedisSampleNumbers.integer(call[index + 1]), parsed > 0 else {
                    return RedisSampleError.reply("ERR client-id should be greater than 0")
                }
                id = parsed
            case "ADDR": address = value
            case "LADDR": localAddress = value
            case "USER": user = value
            case "TYPE":
                guard ["normal", "master", "replica", "slave", "pubsub"].contains(value.lowercased()) else {
                    return RedisSampleError.reply("ERR Unknown client type '\(value)'")
                }
                type = value.lowercased()
            case "SKIPME":
                switch value.lowercased() {
                case "yes": skipMe = true
                case "no": skipMe = false
                default: return RedisSampleError.syntax
                }
            case "MAXAGE":
                guard let parsed = RedisSampleNumbers.integer(call[index + 1]) else { return RedisSampleError.notInteger }
                maximumAge = parsed
            default:
                return RedisSampleError.syntax
            }
            index += 2
        }
        let targets = state.clients.values.filter { client in
            if client.isInternal { return false }
            if skipMe, client.id == call.client.id { return false }
            if let id, client.id != id { return false }
            if let address, client.address != address { return false }
            if let localAddress, localAddress != "\(configuration.host):\(configuration.port)" { return false }
            if let user, user != "default" { return false }
            if let maximumAge, (call.now - client.createdAt) / 1000 < maximumAge { return false }
            switch type {
            case "pubsub": if client.subscriptionCount == 0 { return false }
            case "normal": if client.subscriptionCount > 0 || client.isMonitor { return false }
            case "master": return false
            case "replica", "slave": if !client.isMonitor { return false }
            default: break
            }
            return true
        }
        for target in targets { killClient(target.id, by: call.client.id) }
        return .number(targets.count)
    }

    /// Closes a client as `CLIENT KILL` does: at once, or after this reply when it's the caller.
    private func killClient(_ id: Int64, by caller: Int64) {
        if id == caller {
            state.pendingClose.insert(id)
        } else {
            removeClient(id, notify: true)
        }
    }

    /// CLIENT SETINFO: records the client library's name or version for CLIENT LIST.
    func clientSetInfo(_ call: RedisSampleCall) -> RedisValue {
        let value = call[3]
        guard value.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
            return RedisSampleError.reply("ERR \(call.upper(2)) cannot contain spaces, newlines or special characters.")
        }
        switch call.upper(2) {
        case "LIB-NAME": call.client.libraryName = call.text(3)
        case "LIB-VER": call.client.libraryVersion = call.text(3)
        default: return RedisSampleError.reply("ERR Unrecognized option '\(call.text(2))'")
        }
        return .okStatus
    }

    /// CLIENT NO-EVICT and CLIENT NO-TOUCH: keeps the connection safe from client eviction, or not.
    func clientOnOff(_ call: RedisSampleCall) -> RedisValue {
        switch call.upper(2) {
        case "ON", "OFF": return .okStatus
        default: return RedisSampleError.syntax
        }
    }

    /// CLIENT GETREDIR: returns the connection tracking notifications are redirected to, or -1.
    func clientGetRedirect(_ call: RedisSampleCall) -> RedisValue { .integer(Int64(-1)) }

    /// CLIENT UNBLOCK: wakes a connection blocked by a blocking command.
    func clientUnblock(_ call: RedisSampleCall) -> RedisValue {
        guard RedisSampleNumbers.integer(call[2]) != nil else { return RedisSampleError.notInteger }
        return .integer(Int64(0))
    }

    /// CLIENT HELP: lists CLIENT's subcommands.
    func clientHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("CLIENT", [
            ("GETNAME", "Return the name of the current connection."),
            ("ID", "Return the ID of the current connection."),
            ("INFO", "Return information about the current client connection."),
            ("KILL <ip:port>", "Kill connection made from <ip:port>."),
            ("KILL <option> <value> [<option> <value> [...]]", "Kill connections. Options are ID, ADDR, LADDR, USER, TYPE, SKIPME and MAXAGE."),
            ("LIST [TYPE (NORMAL|MASTER|REPLICA|PUBSUB)] [ID <id> [...]]", "Return information about client connections."),
            ("SETINFO <option> <value>", "Set client meta attr. Options are LIB-NAME and LIB-VER."),
            ("SETNAME <name>", "Assign the name <name> to the current connection."),
            ("NO-EVICT (ON|OFF)", "Protect the current client connection from eviction."),
            ("NO-TOUCH (ON|OFF)", "Leave the keys this connection reads without updating their access time."),
        ])
    }

    /// A HELP reply: a header line, then each subcommand and an indented description, as status lines.
    static func help(_ command: String, _ entries: [(String, String)]) -> RedisValue {
        var lines = ["\(command) <subcommand> [<arg> [value] [opt] ...]. Subcommands are:"]
        for (usage, description) in entries {
            lines.append(usage)
            lines.append("    " + description)
        }
        lines.append("HELP")
        lines.append("    Print this help.")
        return .array(lines.map { .simple($0) })
    }
}
