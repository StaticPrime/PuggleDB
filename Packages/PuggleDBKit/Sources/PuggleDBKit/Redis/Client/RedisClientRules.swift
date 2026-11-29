import Foundation

/// The three kinds of subscription a connection can hold.
enum RedisClientSubscriptionFamily: Hashable, Sendable {
    /// `SUBSCRIBE` and `UNSUBSCRIBE`.
    case channels
    /// `PSUBSCRIBE` and `PUNSUBSCRIBE`.
    case patterns
    /// `SSUBSCRIBE` and `SUNSUBSCRIBE` (sharded Pub/Sub, Redis 7 and later).
    case shardChannels
}

/// A server's confirmation of one channel or pattern subscribed to or left: `subscribe ch 1`, `punsubscribe p 0`…
struct RedisClientSubscriptionConfirmation: Hashable, Sendable {
    /// Which kind of subscription it confirms.
    var family: RedisClientSubscriptionFamily
    /// Subscribed to (true) or left (false).
    var isSubscribe: Bool
    /// How many subscriptions of that side (channels and patterns together, or shard channels) the connection has now.
    var count: Int?
}

/// What connections do with particular commands, before and after sending them.
enum RedisClientRules {
    /// A command sent with `sendWithoutReply`, whose replies arrive in `messages()`.
    enum WithoutReply: Hashable, Sendable {
        /// A subscription command, whose confirmations arrive one per channel or pattern.
        case subscription(RedisClientSubscriptionFamily, isSubscribe: Bool)
        /// `MONITOR`: `+OK`, then a line for each command the server runs.
        case monitor
    }

    /// How `command` is sent without a reply, or nil when it has a reply of its own.
    static func withoutReply(_ command: RedisCommand) -> WithoutReply? {
        switch command.name {
        case "SUBSCRIBE": .subscription(.channels, isSubscribe: true)
        case "UNSUBSCRIBE": .subscription(.channels, isSubscribe: false)
        case "PSUBSCRIBE": .subscription(.patterns, isSubscribe: true)
        case "PUNSUBSCRIBE": .subscription(.patterns, isSubscribe: false)
        case "SSUBSCRIBE": .subscription(.shardChannels, isSubscribe: true)
        case "SUNSUBSCRIBE": .subscription(.shardChannels, isSubscribe: false)
        case "MONITOR": .monitor
        default: nil
        }
    }

    /// The confirmation a reply or push is, when it's one: an array whose first element names the kind.
    static func confirmation(_ elements: [RedisValue]) -> RedisClientSubscriptionConfirmation? {
        guard let kind = elements.first?.data.map({ String(decoding: $0, as: UTF8.self).lowercased() }) else { return nil }
        let count = elements.count > 2 ? elements[2].int.map { Int($0) } : nil
        switch kind {
        case "subscribe": return RedisClientSubscriptionConfirmation(family: .channels, isSubscribe: true, count: count)
        case "unsubscribe": return RedisClientSubscriptionConfirmation(family: .channels, isSubscribe: false, count: count)
        case "psubscribe": return RedisClientSubscriptionConfirmation(family: .patterns, isSubscribe: true, count: count)
        case "punsubscribe": return RedisClientSubscriptionConfirmation(family: .patterns, isSubscribe: false, count: count)
        case "ssubscribe": return RedisClientSubscriptionConfirmation(family: .shardChannels, isSubscribe: true, count: count)
        case "sunsubscribe": return RedisClientSubscriptionConfirmation(family: .shardChannels, isSubscribe: false, count: count)
        default: return nil
        }
    }

    /// Whether an array is a published message: `message`, `pmessage` or `smessage`.
    static func isPublishedMessage(_ elements: [RedisValue]) -> Bool {
        guard let kind = elements.first?.data.map({ String(decoding: $0, as: UTF8.self).lowercased() }) else { return false }
        return kind == "message" || kind == "pmessage" || kind == "smessage"
    }

    /// Why a connection won't send these commands as ordinary ones, or nil: commands whose replies don't come back as
    /// one reply each, which would put every later reply out of step.
    static func refusal(forReplying commands: [RedisCommand]) -> DatabaseError? {
        for command in commands {
            let name = command.name
            if command.arguments.isEmpty || name.isEmpty {
                return .invalidWrite(message: "A command needs at least its name.")
            }
            if withoutReply(command) != nil {
                return .invalidWrite(message: name == "MONITOR"
                    ? "MONITOR streams every command the server runs instead of answering once, so it can’t run as an ordinary command. It needs a connection that listens for messages."
                    : "\(name)’s replies arrive as messages instead of one answer, so it can’t run as an ordinary command. It needs a connection that listens for messages.")
            }
            switch name {
            case "SYNC", "PSYNC":
                return .invalidWrite(message: "\(name) starts a replication stream, which PuggleDB doesn’t read.")
            case "SCRIPT" where subcommand(command) == "DEBUG" && argument(command, 2)?.uppercased() != "NO":
                return .invalidWrite(message: "SCRIPT DEBUG starts the Lua debugger, which PuggleDB doesn’t support.")
            case "CLIENT" where subcommand(command) == "REPLY" && argument(command, 2)?.uppercased() != "ON":
                return .invalidWrite(message: "CLIENT REPLY OFF and SKIP stop the server’s replies, which PuggleDB needs to tell commands apart.")
            default:
                continue
            }
        }
        return nil
    }

    /// Why the session's shared connections won't run these commands, or nil: commands that change the connection
    /// itself (its database, user, protocol), and transactions or watches left open, would carry over to whoever uses
    /// the connection next. They run on a connection of their own (`openConnection`).
    static func refusal(forPooled commands: [RedisCommand]) -> DatabaseError? {
        var inTransaction = false
        var watching = false
        for command in commands {
            let name = command.name
            switch name {
            case "SELECT":
                return .invalidWrite(message: "SELECT changes the connection’s database, so it needs a connection of its own. Choose the database the command runs in instead.")
            case "HELLO", "AUTH", "RESET", "QUIT":
                return .invalidWrite(message: "\(name) changes or ends the connection itself, so it needs a connection of its own.")
            case "MULTI":
                inTransaction = true
            case "EXEC", "DISCARD":
                inTransaction = false
                watching = false
            case "WATCH":
                watching = true
            case "UNWATCH":
                watching = false
            default:
                continue
            }
        }
        if inTransaction {
            return .invalidWrite(message: "A transaction (MULTI) has to end with EXEC or DISCARD in the same pipeline, or run on a connection of its own, one command at a time.")
        }
        if watching {
            return .invalidWrite(message: "WATCH has to be followed by its transaction (MULTI … EXEC) in the same pipeline, or run on a connection of its own.")
        }
        return nil
    }

    /// The command's second word in capitals ("SET" in `CONFIG SET`), when it has one.
    static func subcommand(_ command: RedisCommand) -> String? {
        argument(command, 1)?.uppercased()
    }

    /// An argument as text (the name is 0).
    static func argument(_ command: RedisCommand, _ index: Int) -> String? {
        command.arguments.indices.contains(index) ? String(decoding: command.arguments[index], as: UTF8.self) : nil
    }
}

/// How long commands may wait on the server before replying: blocking commands wait for data (or a replica) up to a
/// time they name, so their reply can't be expected within the ordinary command timeout.
enum RedisClientBlocking {
    /// The seconds a command may block on the server: nil when it doesn't block, `.infinity` when it waits as long as
    /// it takes (a timeout of 0).
    ///
    /// - `BLPOP`, `BRPOP`, `BZPOPMIN`, `BZPOPMAX`, `BRPOPLPUSH` and `BLMOVE` name seconds last; `BLMPOP` and `BZMPOP`
    ///   first.
    /// - `XREAD` and `XREADGROUP` with `BLOCK` name milliseconds.
    /// - `WAIT` and `WAITAOF` name milliseconds last.
    /// - `DEBUG SLEEP` holds the whole server for the seconds it names.
    static func seconds(_ command: RedisCommand) -> Double? {
        let arguments = command.arguments
        func number(_ index: Int) -> Double? {
            guard arguments.indices.contains(index) else { return nil }
            return Double(String(decoding: arguments[index], as: UTF8.self).trimmingCharacters(in: .whitespaces))
        }
        func waits(_ seconds: Double?) -> Double? {
            guard let seconds else { return nil }
            return seconds <= 0 ? .infinity : seconds
        }
        switch command.name {
        case "BLPOP", "BRPOP", "BZPOPMIN", "BZPOPMAX", "BRPOPLPUSH", "BLMOVE":
            return waits(number(arguments.count - 1))
        case "BLMPOP", "BZMPOP":
            return waits(number(1))
        case "XREAD", "XREADGROUP":
            let start = command.name == "XREADGROUP" ? 4 : 1
            var index = start
            while index < arguments.count {
                let word = String(decoding: arguments[index], as: UTF8.self).uppercased()
                if word == "STREAMS" { return nil }
                if word == "BLOCK" { return waits(number(index + 1).map { $0 / 1_000 }) }
                index += 1
            }
            return nil
        case "WAIT":
            return waits(number(2).map { $0 / 1_000 })
        case "WAITAOF":
            return waits(number(3).map { $0 / 1_000 })
        case "DEBUG":
            guard RedisClientRules.subcommand(command) == "SLEEP", let seconds = number(2) else { return nil }
            return max(seconds, 0)
        default:
            return nil
        }
    }

    /// How long to wait for the replies to `commands`: the command timeout (nil: as long as it takes), plus the time
    /// each blocking command may wait on the server. A command that may block forever waits as long as it takes.
    static func limit(for commands: [RedisCommand], base: Duration?) -> Duration? {
        guard var total = base else { return nil }
        for command in commands {
            guard let seconds = seconds(command) else { continue }
            guard seconds.isFinite else { return nil }
            total += .milliseconds(Int64((seconds * 1_000).rounded(.up)))
        }
        return total
    }
}
