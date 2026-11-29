import Foundation

// Key commands: DEL, UNLINK, EXISTS, TYPE, TOUCH, RENAME, RENAMENX, COPY, the EXPIRE and TTL families, PERSIST, SCAN,
// KEYS, DBSIZE, RANDOMKEY, FLUSHDB, FLUSHALL, MEMORY USAGE and OBJECT.
extension RedisSampleServer {
    /// DEL and UNLINK: deletes keys and returns how many existed.
    func del(_ call: RedisSampleCall) -> RedisValue {
        var deleted = 0
        for key in call.arguments.dropFirst() where entry(key, database: call.database, now: call.now) != nil {
            if deleteKey(key, database: call.database) { deleted += 1 }
        }
        return .number(deleted)
    }

    /// EXISTS: counts how many of the given keys exist (a key named twice counts twice).
    func exists(_ call: RedisSampleCall) -> RedisValue {
        var found = 0
        for key in call.arguments.dropFirst() where read(key, call) != nil { found += 1 }
        return .number(found)
    }

    /// TOUCH: updates keys' access times and returns how many exist.
    func touch(_ call: RedisSampleCall) -> RedisValue {
        var found = 0
        for key in call.arguments.dropFirst() where entry(key, database: call.database, now: call.now) != nil {
            state.databases[call.database].touch(key, now: call.now)
            found += 1
        }
        return .number(found)
    }

    /// TYPE: names the type of a key's value, or none.
    func type(_ call: RedisSampleCall) -> RedisValue {
        .simple(entry(call[1], database: call.database, now: call.now)?.value.typeName ?? "none")
    }

    // MARK: Renaming and copying

    /// RENAME: renames a key, replacing any key with the new name.
    func rename(_ call: RedisSampleCall) -> RedisValue {
        renameKey(call, onlyIfNew: false)
    }

    /// RENAMENX: renames a key only when no key has the new name.
    func renamenx(_ call: RedisSampleCall) -> RedisValue {
        renameKey(call, onlyIfNew: true)
    }

    /// Moves a key's value and expiry to a new name.
    private func renameKey(_ call: RedisSampleCall, onlyIfNew: Bool) -> RedisValue {
        let source = call[1]
        let target = call[2]
        guard let found = entry(source, database: call.database, now: call.now) else { return RedisSampleError.noSuchKey }
        if source == target { return onlyIfNew ? .integer(0) : .okStatus }
        if onlyIfNew, entry(target, database: call.database, now: call.now) != nil { return .integer(0) }
        deleteKey(source, database: call.database)
        deleteKey(target, database: call.database)
        store(target, found.value, database: call.database, now: call.now, expiresAt: found.expiresAt)
        return onlyIfNew ? .integer(1) : .okStatus
    }

    /// COPY: copies a key's value to another key, perhaps in another database.
    func copy(_ call: RedisSampleCall) -> RedisValue {
        var targetDatabase = call.database
        var replace = false
        var index = 3
        while index < call.count {
            switch call.upper(index) {
            case "REPLACE":
                replace = true
                index += 1
            case "DB" where index + 1 < call.count:
                guard let database = RedisSampleNumbers.integer(call[index + 1]) else { return RedisSampleError.notInteger }
                guard database >= 0, database < Int64(state.databases.count) else { return RedisSampleError.databaseOutOfRange }
                targetDatabase = Int(database)
                index += 2
            default:
                return RedisSampleError.syntax
            }
        }
        if call[1] == call[2], targetDatabase == call.database {
            return RedisSampleError.reply("ERR source and destination objects are the same")
        }
        guard let found = entry(call[1], database: call.database, now: call.now) else { return .integer(0) }
        if entry(call[2], database: targetDatabase, now: call.now) != nil {
            guard replace else { return .integer(0) }
            deleteKey(call[2], database: targetDatabase)
        }
        store(call[2], found.value.copy(), database: targetDatabase, now: call.now, expiresAt: found.expiresAt)
        return .integer(1)
    }

    // MARK: Expiry

    /// EXPIRE, PEXPIRE, EXPIREAT and PEXPIREAT: makes a key expire after a number of seconds.
    func expire(_ call: RedisSampleCall) -> RedisValue {
        let name = call.text(0).lowercased()
        guard let amount = RedisSampleNumbers.integer(call[2]) else { return RedisSampleError.notInteger }
        var nx = false, xx = false, gt = false, lt = false
        for index in 3..<call.count {
            switch call.upper(index) {
            case "NX": nx = true
            case "XX": xx = true
            case "GT": gt = true
            case "LT": lt = true
            default: return RedisSampleError.reply("ERR Unsupported option \(call.text(index))")
            }
        }
        if nx, xx || gt || lt { return RedisSampleError.reply("ERR NX and XX, GT or LT options at the same time are not compatible") }
        if gt, lt { return RedisSampleError.reply("ERR GT and LT options at the same time are not compatible") }
        let inSeconds = name == "expire" || name == "expireat"
        let relative = name == "expire" || name == "pexpire"
        var when = amount
        if inSeconds {
            guard amount <= Int64.max / 1000, amount >= Int64.min / 1000 else { return RedisSampleError.invalidExpire(name) }
            when = amount * 1000
        }
        if relative {
            let (sum, overflow) = when.addingReportingOverflow(call.now)
            guard !overflow else { return RedisSampleError.invalidExpire(name) }
            when = sum
        }
        guard let found = entry(call[1], database: call.database, now: call.now) else { return .integer(0) }
        let current = found.expiresAt
        if nx, current != nil { return .integer(0) }
        if xx, current == nil { return .integer(0) }
        if gt, current.map({ when <= $0 }) ?? true { return .integer(0) }
        if lt, let current, when >= current { return .integer(0) }
        if when <= call.now {
            deleteKey(call[1], database: call.database)
            state.expiredKeys += 1
            return .integer(1)
        }
        state.databases[call.database].setExpiry(call[1], when)
        modified(call[1], database: call.database, now: call.now)
        return .integer(1)
    }

    /// PERSIST: removes a key's expiry, so it lives until deleted.
    func persist(_ call: RedisSampleCall) -> RedisValue {
        guard let found = entry(call[1], database: call.database, now: call.now), found.expiresAt != nil else { return .integer(0) }
        state.databases[call.database].setExpiry(call[1], nil)
        modified(call[1], database: call.database, now: call.now)
        return .integer(1)
    }

    /// TTL and PTTL: returns the seconds a key has left, -1 when it doesn't expire and -2 when it doesn't exist.
    func ttl(_ call: RedisSampleCall) -> RedisValue {
        let inMilliseconds = call.name == "PTTL"
        guard let found = entry(call[1], database: call.database, now: call.now) else { return .integer(Int64(-2)) }
        guard let expiresAt = found.expiresAt else { return .integer(Int64(-1)) }
        let remaining = max(0, expiresAt - call.now)
        return .integer(inMilliseconds ? remaining : (remaining + 500) / 1000)
    }

    /// EXPIRETIME and PEXPIRETIME: returns the Unix time in seconds when a key expires.
    func expireTime(_ call: RedisSampleCall) -> RedisValue {
        guard let found = entry(call[1], database: call.database, now: call.now) else { return .integer(Int64(-2)) }
        guard let expiresAt = found.expiresAt else { return .integer(Int64(-1)) }
        return .integer(call.name == "PEXPIRETIME" ? expiresAt : (expiresAt + 500) / 1000)
    }

    // MARK: Listing keys

    /// SCAN: walks the keys a page at a time, from a cursor, perhaps only those matching a pattern or of one type.
    func scan(_ call: RedisSampleCall) -> RedisValue {
        guard let cursor = RedisSampleNumbers.unsigned(call[1]) else { return RedisSampleError.invalidCursor }
        var pattern: Data?
        var count = 10
        var type: String?
        var index = 2
        while index < call.count {
            guard index + 1 < call.count else { return RedisSampleError.syntax }
            switch call.upper(index) {
            case "MATCH": pattern = call[index + 1]
            case "COUNT":
                guard let parsed = RedisSampleNumbers.integer(call[index + 1]) else { return RedisSampleError.notInteger }
                guard parsed >= 1 else { return RedisSampleError.syntax }
                count = Int(min(parsed, Int64(Int32.max)))
            case "TYPE": type = call.text(index + 1).lowercased()
            default: return RedisSampleError.syntax
            }
            index += 2
        }
        var visited: [Data] = []
        let next = state.databases[call.database].order.scan(from: cursor, count: count) { visited.append($0) }
        var keys: [Data] = []
        for key in visited {
            guard let found = entry(key, database: call.database, now: call.now) else { continue }
            if let pattern, !RedisSampleText.matches(pattern, key) { continue }
            if let type, found.value.typeName.lowercased() != type { continue }
            keys.append(key)
        }
        return .array([.bulk(Data(String(next).utf8)), .array(keys.map { .bulk($0) })])
    }

    /// KEYS: returns every key matching a pattern, all at once.
    func keys(_ call: RedisSampleCall) -> RedisValue {
        let pattern = call[1]
        var result: [Data] = []
        var expired: [Data] = []
        state.databases[call.database].order.forEach { key in
            guard RedisSampleText.matches(pattern, key) else { return }
            if let expiresAt = state.databases[call.database][key]?.expiresAt, expiresAt <= call.now {
                expired.append(key)
            } else {
                result.append(key)
            }
        }
        for key in expired { _ = entry(key, database: call.database, now: call.now) }
        return .array(result.map { .bulk($0) })
    }

    /// DBSIZE: returns how many keys the database holds.
    func dbsize(_ call: RedisSampleCall) -> RedisValue {
        .number(state.databases[call.database].count)
    }

    /// RANDOMKEY: returns a key chosen at random.
    func randomkey(_ call: RedisSampleCall) -> RedisValue {
        for _ in 0..<100 {
            let count = state.databases[call.database].count
            guard count > 0 else { return .null }
            let offset = state.random.integer(in: 0...(count - 1))
            guard let key = state.databases[call.database].order.name(atOffset: offset) else { return .null }
            if entry(key, database: call.database, now: call.now) != nil { return .bulk(key) }
        }
        return .null
    }

    /// FLUSHDB: deletes every key in the database.
    func flushdb(_ call: RedisSampleCall) -> RedisValue {
        if call.count == 2, !["ASYNC", "SYNC"].contains(call.upper(1)) { return RedisSampleError.syntax }
        if call.count > 2 { return RedisSampleError.syntax }
        flush(database: call.database)
        return .okStatus
    }

    /// FLUSHALL: deletes every key in every database.
    func flushall(_ call: RedisSampleCall) -> RedisValue {
        if call.count == 2, !["ASYNC", "SYNC"].contains(call.upper(1)) { return RedisSampleError.syntax }
        if call.count > 2 { return RedisSampleError.syntax }
        for database in state.databases.indices { flush(database: database) }
        if !(state.settings.values["save"] ?? "").isEmpty {
            state.lastSave = call.now
            state.dirty = 0
            state.baseline.rdbChangesSinceLastSave = 0
        }
        return .okStatus
    }

    /// Deletes a database's keys, failing transactions that watch them.
    private func flush(database: Int) {
        guard !state.databases[database].isEmpty else { return }
        if let watched = state.watchedKeys[database] {
            for key in watched.keys where state.databases[database][key] != nil { touchWatchedKey(key, database: database) }
        }
        state.dirty += Int64(state.databases[database].count)
        state.databases[database].removeAll()
    }

    // MARK: MEMORY and OBJECT

    /// MEMORY USAGE: estimates how many bytes a key and its value take.
    func memoryUsage(_ call: RedisSampleCall) -> RedisValue {
        var index = 3
        while index < call.count {
            guard call.upper(index) == "SAMPLES", index + 1 < call.count else { return RedisSampleError.syntax }
            guard RedisSampleNumbers.integer(call[index + 1]) != nil else { return RedisSampleError.notInteger }
            index += 2
        }
        guard let found = entry(call[2], database: call.database, now: call.now) else { return .null }
        return .integer(Int64(RedisSampleMemory.usage(key: call[2], entry: found, limits: limits)))
    }

    /// MEMORY HELP: lists MEMORY's subcommands.
    func memoryHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("MEMORY", [
            ("USAGE <key> [SAMPLES <count>]", "Tell how many bytes <key> and its value take."),
        ])
    }

    /// OBJECT ENCODING: names how a key's value is stored (listpack, hashtable, embstr…).
    func objectEncoding(_ call: RedisSampleCall) -> RedisValue {
        guard let found = entry(call[2], database: call.database, now: call.now) else { return .null }
        return .bulk(RedisSampleMemory.encoding(of: found.value, key: call[2], limits: limits))
    }

    private var usesLFU: Bool { (state.settings.values["maxmemory-policy"] ?? "").contains("lfu") }

    /// OBJECT FREQ: returns how often a key is used, under an LFU eviction policy.
    func objectFrequency(_ call: RedisSampleCall) -> RedisValue {
        guard let found = entry(call[2], database: call.database, now: call.now) else { return .null }
        guard usesLFU else {
            return RedisSampleError.reply("ERR An LFU maxmemory policy is not selected, access frequency not tracked. Please note that when switching between policies at runtime LRU and LFU data will take some time to adjust.")
        }
        return .integer(Int64(found.frequency))
    }

    /// OBJECT IDLETIME: returns the seconds since a key was last used.
    func objectIdleTime(_ call: RedisSampleCall) -> RedisValue {
        guard let found = entry(call[2], database: call.database, now: call.now) else { return .null }
        guard !usesLFU else {
            return RedisSampleError.reply("ERR An LFU maxmemory policy is selected, idle time not tracked. Please note that when switching between policies at runtime LRU and LFU data will take some time to adjust.")
        }
        return .integer(max(0, (call.now - found.lastAccess) / 1000))
    }

    /// OBJECT REFCOUNT: returns how many references a key's value has.
    func objectRefcount(_ call: RedisSampleCall) -> RedisValue {
        entry(call[2], database: call.database, now: call.now) == nil ? .null : .integer(Int64(1))
    }

    /// OBJECT HELP: lists OBJECT's subcommands.
    func objectHelp(_ call: RedisSampleCall) -> RedisValue {
        Self.help("OBJECT", [
            ("ENCODING <key>", "Tell how the value under <key> is stored."),
            ("FREQ <key>", "Tell how often <key> is read, on a logarithmic scale (needs an LFU eviction policy)."),
            ("IDLETIME <key>", "Tell how many seconds have passed since <key> was last read or written."),
            ("REFCOUNT <key>", "Tell how many references point at the value under <key>."),
        ])
    }
}
