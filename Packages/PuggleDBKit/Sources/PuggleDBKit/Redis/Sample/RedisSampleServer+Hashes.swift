import Foundation

// Hash commands: HSET, HMSET, HSETNX, HGET, HMGET, HDEL, HLEN, HGETALL, HKEYS, HVALS, HEXISTS, HINCRBY, HINCRBYFLOAT,
// HSTRLEN, HRANDFIELD, HSCAN, and field expiry (HEXPIRE, HPEXPIRE, HEXPIREAT, HPEXPIREAT, HTTL, HPTTL, HEXPIRETIME,
// HPEXPIRETIME, HPERSIST).
extension RedisSampleServer {
    /// A hash key's hash: nil when the key is missing, a refusal when it holds another type.
    func hashValue(_ key: Data, _ call: RedisSampleCall) -> Result<RedisSampleHash?, RedisSampleRefusal> {
        guard let value = read(key, call) else { return .success(nil) }
        guard case .hash(let hash) = value else { return .failure(RedisSampleRefusal(RedisSampleError.wrongType)) }
        return .success(hash)
    }

    /// The hash to write to, created when the key is missing.
    private func writableHash(_ key: Data, _ call: RedisSampleCall) -> Result<RedisSampleHash, RedisSampleRefusal> {
        switch hashValue(key, call) {
        case .success(let hash?): return .success(hash)
        case .success(nil):
            let hash = RedisSampleHash()
            store(key, .hash(hash), database: call.database, now: call.now)
            return .success(hash)
        case .failure(let refusal): return .failure(refusal)
        }
    }

    /// Deletes a hash key left without fields.
    private func dropIfEmpty(_ hash: RedisSampleHash, _ key: Data, _ call: RedisSampleCall) {
        if hash.isEmpty { deleteKey(key, database: call.database) }
    }

    /// HSET and HMSET: sets fields of a hash, creating it when needed, and returns how many fields are new.
    func hset(_ call: RedisSampleCall) -> RedisValue {
        guard call.count % 2 == 0 else { return RedisSampleError.wrongArity(call.text(0)) }
        switch writableHash(call[1], call) {
        case .success(let hash):
            var added = 0
            for index in stride(from: 2, to: call.count, by: 2) where hash.set(call[index], call[index + 1], limits: limits) { added += 1 }
            modified(call[1], database: call.database, now: call.now)
            return call.name == "HMSET" ? .okStatus : .number(added)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// HSETNX: sets a hash field only when it doesn't exist.
    func hsetnx(_ call: RedisSampleCall) -> RedisValue {
        switch hashValue(call[1], call) {
        case .success(let hash):
            if hash?[call[2]] != nil { return .integer(0) }
            guard case .success(let target) = writableHash(call[1], call) else { return RedisSampleError.wrongType }
            target.set(call[2], call[3], limits: limits)
            modified(call[1], database: call.database, now: call.now)
            return .integer(1)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// HGET: returns a hash field's value.
    func hget(_ call: RedisSampleCall) -> RedisValue {
        switch hashValue(call[1], call) {
        case .success(let hash): return hash?[call[2]].map { .bulk($0.value) } ?? .null
        case .failure(let refusal): return refusal.reply
        }
    }

    /// HMGET: returns the values of several hash fields.
    func hmget(_ call: RedisSampleCall) -> RedisValue {
        switch hashValue(call[1], call) {
        case .success(let hash): return .array(call.arguments.dropFirst(2).map { field in hash?[field].map { .bulk($0.value) } ?? .null })
        case .failure(let refusal): return refusal.reply
        }
    }

    /// HDEL: removes fields from a hash (the hash goes when its last field does).
    func hdel(_ call: RedisSampleCall) -> RedisValue {
        switch hashValue(call[1], call) {
        case .success(let hash):
            guard let hash else { return .integer(0) }
            var removed = 0
            for field in call.arguments.dropFirst(2) where hash.remove(field) { removed += 1 }
            if removed > 0 { modified(call[1], database: call.database, now: call.now) }
            dropIfEmpty(hash, call[1], call)
            return .number(removed)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// HLEN: returns how many fields a hash has.
    func hlen(_ call: RedisSampleCall) -> RedisValue {
        switch hashValue(call[1], call) {
        case .success(let hash): return .number(hash?.count ?? 0)
        case .failure(let refusal): return refusal.reply
        }
    }

    /// HGETALL: returns every field of a hash with its value.
    func hgetall(_ call: RedisSampleCall) -> RedisValue {
        switch hashValue(call[1], call) {
        case .success(let hash):
            guard let hash else { return call.reply.map([] as [(RedisValue, RedisValue)]) }
            return call.reply.map(hash.orderedFields.compactMap { field in hash[field].map { (RedisValue.bulk(field), RedisValue.bulk($0.value)) } })
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// HKEYS: returns a hash's field names.
    func hkeys(_ call: RedisSampleCall) -> RedisValue {
        switch hashValue(call[1], call) {
        case .success(let hash): return .array((hash?.orderedFields ?? []).map { .bulk($0) })
        case .failure(let refusal): return refusal.reply
        }
    }

    /// HVALS: returns a hash's values.
    func hvals(_ call: RedisSampleCall) -> RedisValue {
        switch hashValue(call[1], call) {
        case .success(let hash): return .array((hash?.orderedFields ?? []).compactMap { field in hash?[field].map { .bulk($0.value) } })
        case .failure(let refusal): return refusal.reply
        }
    }

    /// HEXISTS: tells whether a hash has a field.
    func hexists(_ call: RedisSampleCall) -> RedisValue {
        switch hashValue(call[1], call) {
        case .success(let hash): return .flag(hash?[call[2]] != nil)
        case .failure(let refusal): return refusal.reply
        }
    }

    /// HSTRLEN: returns the length of a hash field's value.
    func hstrlen(_ call: RedisSampleCall) -> RedisValue {
        switch hashValue(call[1], call) {
        case .success(let hash): return .number(hash?[call[2]]?.value.count ?? 0)
        case .failure(let refusal): return refusal.reply
        }
    }

    /// HINCRBY: adds an amount to the integer in a hash field.
    func hincrby(_ call: RedisSampleCall) -> RedisValue {
        guard let increment = RedisSampleNumbers.integer(call[3]) else { return RedisSampleError.notInteger }
        switch writableHash(call[1], call) {
        case .success(let hash):
            var current: Int64 = 0
            if let existing = hash[call[2]] {
                guard let parsed = RedisSampleNumbers.integer(existing.value) else {
                    dropIfEmpty(hash, call[1], call)
                    return RedisSampleError.reply("ERR hash value is not an integer")
                }
                current = parsed
            }
            let (result, overflow) = current.addingReportingOverflow(increment)
            guard !overflow else {
                dropIfEmpty(hash, call[1], call)
                return RedisSampleError.overflow
            }
            hash.update(call[2], RedisSampleNumbers.data(result), limits: limits)
            modified(call[1], database: call.database, now: call.now)
            return .integer(result)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// HINCRBYFLOAT: adds a decimal amount to the number in a hash field.
    func hincrbyfloat(_ call: RedisSampleCall) -> RedisValue {
        guard let increment = RedisSampleNumbers.longDouble(call[3]) else { return RedisSampleError.notFloat }
        switch writableHash(call[1], call) {
        case .success(let hash):
            var current = RedisSampleLongDouble.decimal(0)
            if let existing = hash[call[2]] {
                guard let parsed = RedisSampleNumbers.longDouble(existing.value) else {
                    dropIfEmpty(hash, call[1], call)
                    return RedisSampleError.reply("ERR hash value is not a float")
                }
                current = parsed
            }
            guard let result = current + increment else {
                dropIfEmpty(hash, call[1], call)
                return RedisSampleError.reply("ERR increment would produce NaN or Infinity")
            }
            let text = Data(result.text.utf8)
            hash.update(call[2], text, limits: limits)
            modified(call[1], database: call.database, now: call.now)
            return .bulk(text)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// HRANDFIELD: returns random fields of a hash, perhaps with their values.
    func hrandfield(_ call: RedisSampleCall) -> RedisValue {
        var count: Int64?
        var withValues = false
        if call.count >= 3 {
            guard let parsed = RedisSampleNumbers.integer(call[2]) else { return RedisSampleError.notInteger }
            guard parsed > Int64.min / 2, parsed < Int64.max / 2 else { return RedisSampleError.reply("ERR value is out of range") }
            count = parsed
            if call.count == 4 {
                guard call.upper(3) == "WITHVALUES" else { return RedisSampleError.syntax }
                withValues = true
            } else if call.count > 4 {
                return RedisSampleError.syntax
            }
        }
        switch hashValue(call[1], call) {
        case .success(let hash):
            let fields = hash?.orderedFields ?? []
            guard let count else {
                guard !fields.isEmpty else { return .null }
                return .bulk(fields[state.random.integer(in: 0...(fields.count - 1))])
            }
            guard let hash, !fields.isEmpty, count != 0 else { return .array([]) }
            var chosen: [Data] = []
            if count < 0 {
                for _ in 0..<Int(min(-count, 1_000_000)) { chosen.append(fields[state.random.integer(in: 0...(fields.count - 1))]) }
            } else if count >= Int64(fields.count) {
                chosen = fields
            } else {
                var pool = fields
                for _ in 0..<Int(count) { chosen.append(pool.remove(at: state.random.integer(in: 0...(pool.count - 1)))) }
            }
            if withValues { return call.reply.pairs(chosen.map { ($0, hash[$0]?.value ?? Data()) }) }
            return .array(chosen.map { .bulk($0) })
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// The options of HSCAN, SSCAN and ZSCAN: MATCH, COUNT and (HSCAN only) NOVALUES.
    struct ScanOptions {
        var cursor: UInt64
        var pattern: Data?
        var count = 10
        var noValues = false
    }

    /// Reads HSCAN's, SSCAN's or ZSCAN's cursor and options.
    func scanOptions(_ call: RedisSampleCall, allowingNoValues: Bool = false) -> Result<ScanOptions, RedisSampleRefusal> {
        guard let cursor = RedisSampleNumbers.unsigned(call[2]) else { return .failure(RedisSampleRefusal(RedisSampleError.invalidCursor)) }
        var options = ScanOptions(cursor: cursor)
        var index = 3
        while index < call.count {
            let option = call.upper(index)
            if option == "NOVALUES", allowingNoValues {
                options.noValues = true
                index += 1
                continue
            }
            guard index + 1 < call.count else { return .failure(RedisSampleRefusal(RedisSampleError.syntax)) }
            switch option {
            case "MATCH": options.pattern = call[index + 1]
            case "COUNT":
                guard let parsed = RedisSampleNumbers.integer(call[index + 1]) else { return .failure(RedisSampleRefusal(RedisSampleError.notInteger)) }
                guard parsed >= 1 else { return .failure(RedisSampleRefusal(RedisSampleError.syntax)) }
                options.count = Int(min(parsed, Int64(Int32.max)))
            default:
                return .failure(RedisSampleRefusal(RedisSampleError.syntax))
            }
            index += 2
        }
        return .success(options)
    }

    /// HSCAN: walks a hash's fields a page at a time.
    func hscan(_ call: RedisSampleCall) -> RedisValue {
        let options: ScanOptions
        switch scanOptions(call, allowingNoValues: true) {
        case .success(let parsed): options = parsed
        case .failure(let refusal): return refusal.reply
        }
        switch hashValue(call[1], call) {
        case .success(let hash):
            guard let hash else { return .array([.bulk("0"), .array([])]) }
            let page = hash.scan(cursor: options.cursor, count: options.count)
            var items: [RedisValue] = []
            for field in page.fields {
                if let pattern = options.pattern, !RedisSampleText.matches(pattern, field) { continue }
                guard let value = hash[field] else { continue }
                items.append(.bulk(field))
                if !options.noValues { items.append(.bulk(value.value)) }
            }
            return .array([.bulk(Data(String(page.next).utf8)), .array(items)])
        case .failure(let refusal):
            return refusal.reply
        }
    }

    // MARK: Field expiry

    /// HEXPIRE, HPEXPIRE, HEXPIREAT and HPEXPIREAT: makes hash fields expire after a number of seconds.
    func hexpire(_ call: RedisSampleCall) -> RedisValue {
        let name = call.text(0).lowercased()
        guard let amount = RedisSampleNumbers.integer(call[2]) else { return RedisSampleError.notInteger }
        guard amount >= 0 else { return RedisSampleError.reply("ERR invalid expire time, must be >= 0") }
        let inSeconds = name == "hexpire" || name == "hexpireat"
        let relative = name == "hexpire" || name == "hpexpire"
        var when = amount
        if inSeconds {
            guard amount <= Int64.max / 1000 else { return RedisSampleError.invalidExpire(name) }
            when = amount * 1000
        }
        if relative {
            let (sum, overflow) = when.addingReportingOverflow(call.now)
            guard !overflow else { return RedisSampleError.invalidExpire(name) }
            when = sum
        }
        guard when < (1 << 48) else { return RedisSampleError.invalidExpire(name) }
        var condition: String?
        var index = 3
        while index < call.count, call.upper(index) != "FIELDS" {
            let option = call.upper(index)
            guard ["NX", "XX", "GT", "LT"].contains(option) else { return RedisSampleError.reply("ERR unknown argument: \(call.text(index))") }
            guard condition == nil else { return RedisSampleError.reply("ERR Multiple condition flags specified") }
            condition = option
            index += 1
        }
        guard index < call.count else { return RedisSampleError.wrongArity(name) }
        guard index + 1 < call.count, let declared = RedisSampleNumbers.integer(call[index + 1]), declared > 0 else {
            return RedisSampleError.reply("ERR Parameter `numFields` should be greater than 0")
        }
        let fields = Array(call.arguments.dropFirst(index + 2))
        if fields.count < declared { return RedisSampleError.reply("ERR wrong number of arguments") }
        if fields.count > declared { return RedisSampleError.reply("ERR unknown argument: \(RedisSampleText.string(fields[Int(declared)]))") }
        switch hashValue(call[1], call) {
        case .success(let hash):
            guard let hash else { return .array(fields.map { _ in .integer(Int64(-2)) }) }
            var results: [RedisValue] = []
            var changed = false
            for field in fields {
                guard let existing = hash[field] else {
                    results.append(.integer(Int64(-2)))
                    continue
                }
                let current = existing.expiresAt
                let allowed: Bool
                switch condition {
                case "NX": allowed = current == nil
                case "XX": allowed = current != nil
                case "GT": allowed = current.map { when > $0 } ?? false
                case "LT": allowed = current.map { when < $0 } ?? true
                default: allowed = true
                }
                guard allowed else {
                    results.append(.integer(Int64(0)))
                    continue
                }
                changed = true
                if when <= call.now {
                    hash.remove(field)
                    results.append(.integer(Int64(2)))
                } else {
                    hash.setExpiry(field, when)
                    results.append(.integer(Int64(1)))
                }
            }
            if changed { modified(call[1], database: call.database, now: call.now) }
            dropIfEmpty(hash, call[1], call)
            return .array(results)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// The FIELDS part of HTTL, HPTTL, HEXPIRETIME, HPEXPIRETIME and HPERSIST.
    private func fieldList(_ call: RedisSampleCall) -> Result<[Data], RedisSampleRefusal> {
        guard call.upper(2) == "FIELDS" else {
            return .failure(RedisSampleRefusal(RedisSampleError.reply("ERR Mandatory argument FIELDS is missing or not at the right position")))
        }
        guard let declared = RedisSampleNumbers.integer(call[3]), declared > 0 else {
            return .failure(RedisSampleRefusal(RedisSampleError.reply("ERR Number of fields must be a positive integer")))
        }
        let fields = Array(call.arguments.dropFirst(4))
        guard fields.count == declared else {
            return .failure(RedisSampleRefusal(RedisSampleError.reply("ERR The `numfields` parameter must match the number of arguments")))
        }
        return .success(fields)
    }

    /// HTTL, HPTTL, HEXPIRETIME and HPEXPIRETIME: returns the seconds hash fields have left.
    func httl(_ call: RedisSampleCall) -> RedisValue {
        let fields: [Data]
        switch fieldList(call) {
        case .success(let parsed): fields = parsed
        case .failure(let refusal): return refusal.reply
        }
        let name = call.name
        switch hashValue(call[1], call) {
        case .success(let hash):
            return .array(fields.map { field in
                guard let existing = hash?[field] else { return .integer(Int64(-2)) }
                guard let expiresAt = existing.expiresAt else { return .integer(Int64(-1)) }
                switch name {
                case "HTTL": return .integer((max(0, expiresAt - call.now) + 500) / 1000)
                case "HPTTL": return .integer(max(0, expiresAt - call.now))
                case "HEXPIRETIME": return .integer((expiresAt + 500) / 1000)
                default: return .integer(expiresAt)
                }
            })
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// HPERSIST: removes hash fields' expiries.
    func hpersist(_ call: RedisSampleCall) -> RedisValue {
        let fields: [Data]
        switch fieldList(call) {
        case .success(let parsed): fields = parsed
        case .failure(let refusal): return refusal.reply
        }
        switch hashValue(call[1], call) {
        case .success(let hash):
            var changed = false
            let results: [RedisValue] = fields.map { field in
                guard let existing = hash?[field] else { return .integer(Int64(-2)) }
                guard existing.expiresAt != nil else { return .integer(Int64(-1)) }
                hash?.setExpiry(field, nil)
                changed = true
                return .integer(Int64(1))
            }
            if changed { modified(call[1], database: call.database, now: call.now) }
            return .array(results)
        case .failure(let refusal):
            return refusal.reply
        }
    }
}
