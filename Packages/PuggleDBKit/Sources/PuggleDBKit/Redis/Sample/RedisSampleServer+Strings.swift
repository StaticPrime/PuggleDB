import Foundation

// String commands: GET, SET (with its options), SETNX, SETEX, PSETEX, GETSET, GETDEL, GETEX, GETRANGE, SETRANGE, STRLEN,
// APPEND, INCR, INCRBY, INCRBYFLOAT, DECR, DECRBY, MGET, MSET, MSETNX.
extension RedisSampleServer {
    /// The most bytes a string may hold (`proto-max-bulk-len`).
    static let maximumStringLength = 512 * 1024 * 1024

    /// A string key's bytes: nil when it's missing, an error reply when it holds another type.
    func stringValue(_ key: Data, _ call: RedisSampleCall) -> Result<Data?, RedisSampleRefusal> {
        guard let value = read(key, call) else { return .success(nil) }
        guard case .string(let string) = value else { return .failure(RedisSampleRefusal(RedisSampleError.wrongType)) }
        return .success(string.bytes)
    }

    /// GET: returns a string key's value, or nil when there's no such key.
    func get(_ call: RedisSampleCall) -> RedisValue {
        switch stringValue(call[1], call) {
        case .success(let bytes): return bytes.map { .bulk($0) } ?? .null
        case .failure(let refusal): return refusal.reply
        }
    }

    // MARK: SET and its options

    /// When a key should expire, from EX/PX/EXAT/PXAT: nil when not given, or the refusal.
    private enum ExpiryOption {
        case none
        case at(Int64)
        case keep
        case persist
    }

    /// When an EX, PX, EXAT or PXAT option says a key expires, or the refusal Redis gives.
    private func expiry(_ option: String, _ value: Data, command: String, now: Int64) -> Result<ExpiryOption, RedisSampleRefusal> {
        guard let amount = RedisSampleNumbers.integer(value) else { return .failure(RedisSampleRefusal(RedisSampleError.notInteger)) }
        guard amount > 0 else { return .failure(RedisSampleRefusal(RedisSampleError.invalidExpire(command))) }
        switch option {
        case "EX", "EXAT":
            guard amount <= Int64.max / 1000 else { return .failure(RedisSampleRefusal(RedisSampleError.invalidExpire(command))) }
            let milliseconds = amount * 1000
            if option == "EXAT" { return .success(.at(milliseconds)) }
            let (sum, overflow) = milliseconds.addingReportingOverflow(now)
            return overflow ? .failure(RedisSampleRefusal(RedisSampleError.invalidExpire(command))) : .success(.at(sum))
        case "PX":
            let (sum, overflow) = amount.addingReportingOverflow(now)
            return overflow ? .failure(RedisSampleRefusal(RedisSampleError.invalidExpire(command))) : .success(.at(sum))
        default:
            return .success(.at(amount))
        }
    }

    /// SET: stores a string under a key, whatever was there, optionally only when it exists or doesn't, with an expiry, returning the old value.
    func set(_ call: RedisSampleCall) -> RedisValue {
        var nx = false, xx = false, returnOld = false
        var expiryOption: ExpiryOption = .none
        var expirySeen = false
        var index = 3
        while index < call.count {
            let option = call.upper(index)
            switch option {
            case "NX" where !xx: nx = true
            case "XX" where !nx: xx = true
            case "GET": returnOld = true
            case "KEEPTTL" where !expirySeen:
                expirySeen = true
                expiryOption = .keep
            case "EX", "PX", "EXAT", "PXAT":
                guard !expirySeen, index + 1 < call.count else { return RedisSampleError.syntax }
                expirySeen = true
                switch expiry(option, call[index + 1], command: "set", now: call.now) {
                case .success(let parsed): expiryOption = parsed
                case .failure(let refusal): return refusal.reply
                }
                index += 1
            default:
                return RedisSampleError.syntax
            }
            index += 1
        }
        let key = call[1]
        var old: Data?
        if let existing = entry(key, database: call.database, now: call.now) {
            if case .string(let string) = existing.value {
                old = string.bytes
            } else if returnOld {
                return RedisSampleError.wrongType
            }
            if nx { return returnOld ? (old.map { .bulk($0) } ?? .null) : .null }
        } else if xx {
            return .null
        }
        if returnOld { state.keyspaceHits += old == nil ? 0 : 1 }
        switch expiryOption {
        case .none, .persist:
            store(key, .string(RedisSampleString(call[2])), database: call.database, now: call.now)
        case .keep:
            store(key, .string(RedisSampleString(call[2])), database: call.database, now: call.now, keepingTTL: true)
        case .at(let when):
            store(key, .string(RedisSampleString(call[2])), database: call.database, now: call.now, expiresAt: when)
            if when <= call.now {
                deleteKey(key, database: call.database)
                state.expiredKeys += 1
            }
        }
        if returnOld { return old.map { .bulk($0) } ?? .null }
        return .okStatus
    }

    /// SETNX: stores a string only when the key doesn't exist.
    func setnx(_ call: RedisSampleCall) -> RedisValue {
        if entry(call[1], database: call.database, now: call.now) != nil { return .integer(0) }
        store(call[1], .string(RedisSampleString(call[2])), database: call.database, now: call.now)
        return .integer(1)
    }

    /// SETEX and PSETEX: stores a string that expires after a number of seconds.
    func setex(_ call: RedisSampleCall) -> RedisValue {
        let command = call.text(0).lowercased()
        switch expiry(command == "setex" ? "EX" : "PX", call[2], command: command, now: call.now) {
        case .success(.at(let when)):
            store(call[1], .string(RedisSampleString(call[3])), database: call.database, now: call.now, expiresAt: when)
            return .okStatus
        case .success:
            return RedisSampleError.syntax
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// GETSET: stores a string and returns the value it replaced.
    func getset(_ call: RedisSampleCall) -> RedisValue {
        switch stringValue(call[1], call) {
        case .success(let old):
            store(call[1], .string(RedisSampleString(call[2])), database: call.database, now: call.now)
            return old.map { .bulk($0) } ?? .null
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// GETDEL: returns a string key's value and deletes the key.
    func getdel(_ call: RedisSampleCall) -> RedisValue {
        switch stringValue(call[1], call) {
        case .success(let value):
            guard let value else { return .null }
            deleteKey(call[1], database: call.database)
            return .bulk(value)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// GETEX: returns a string key's value and sets or removes its expiry.
    func getex(_ call: RedisSampleCall) -> RedisValue {
        var option: ExpiryOption = .none
        var index = 2
        while index < call.count {
            let name = call.upper(index)
            switch name {
            case "PERSIST":
                guard case .none = option else { return RedisSampleError.syntax }
                option = .persist
            case "EX", "PX", "EXAT", "PXAT":
                guard case .none = option, index + 1 < call.count else { return RedisSampleError.syntax }
                switch expiry(name, call[index + 1], command: "getex", now: call.now) {
                case .success(let parsed): option = parsed
                case .failure(let refusal): return refusal.reply
                }
                index += 1
            default:
                return RedisSampleError.syntax
            }
            index += 1
        }
        switch stringValue(call[1], call) {
        case .success(let value):
            guard let value else { return .null }
            switch option {
            case .persist:
                state.databases[call.database].setExpiry(call[1], nil)
            case .at(let when):
                if when <= call.now {
                    deleteKey(call[1], database: call.database)
                } else {
                    state.databases[call.database].setExpiry(call[1], when)
                }
            case .none, .keep:
                break
            }
            return .bulk(value)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    // MARK: Ranges

    /// Redis's clamping of a start and end index into a sequence of `length` items; nil when the range is empty.
    static func clampRange(_ start: Int64, _ end: Int64, length: Int) -> ClosedRange<Int>? {
        let length = Int64(length)
        if start < 0, end < 0, start > end { return nil }
        var low = start < 0 ? length + start : start
        var high = end < 0 ? length + end : end
        if low < 0 { low = 0 }
        if high < 0 { high = 0 }
        if high >= length { high = length - 1 }
        guard low <= high, length > 0 else { return nil }
        return Int(low)...Int(high)
    }

    /// GETRANGE: returns part of a string, from one byte offset to another (negative offsets count from the end).
    func getrange(_ call: RedisSampleCall) -> RedisValue {
        guard let start = RedisSampleNumbers.integer(call[2]), let end = RedisSampleNumbers.integer(call[3]) else {
            return RedisSampleError.notInteger
        }
        switch stringValue(call[1], call) {
        case .success(let value):
            guard let value, let range = Self.clampRange(start, end, length: value.count) else { return .bulk(Data()) }
            let base = value.startIndex
            return .bulk(Data(value[(base + range.lowerBound)...(base + range.upperBound)]))
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// SETRANGE: overwrites part of a string from an offset, padding with zero bytes when it's past the end.
    func setrange(_ call: RedisSampleCall) -> RedisValue {
        guard let offset = RedisSampleNumbers.integer(call[2]) else { return RedisSampleError.notInteger }
        guard offset >= 0 else { return RedisSampleError.reply("ERR offset is out of range") }
        let insert = call[3]
        switch stringValue(call[1], call) {
        case .success(let existing):
            guard offset + Int64(insert.count) <= Int64(Self.maximumStringLength) else {
                return RedisSampleError.reply("ERR string exceeds maximum allowed size (proto-max-bulk-len)")
            }
            guard var value = existing else {
                guard !insert.isEmpty else { return .integer(0) }
                var created = Data(count: Int(offset))
                created.append(insert)
                store(call[1], .string(RedisSampleString(created, isRaw: true)), database: call.database, now: call.now)
                return .number(created.count)
            }
            guard !insert.isEmpty else { return .number(value.count) }
            value = Data(value)
            let end = Int(offset) + insert.count
            if value.count < end { value.append(Data(count: end - value.count)) }
            value.replaceSubrange(Int(offset)..<end, with: insert)
            state.databases[call.database].replaceValue(call[1], .string(RedisSampleString(value, isRaw: true)), now: call.now)
            modified(call[1], database: call.database, now: call.now)
            return .number(value.count)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// STRLEN: returns a string's length in bytes.
    func strlen(_ call: RedisSampleCall) -> RedisValue {
        switch stringValue(call[1], call) {
        case .success(let value): return .number(value?.count ?? 0)
        case .failure(let refusal): return refusal.reply
        }
    }

    /// APPEND: adds bytes to the end of a string, creating it when needed, and returns the new length.
    func append(_ call: RedisSampleCall) -> RedisValue {
        switch stringValue(call[1], call) {
        case .success(let existing):
            guard var value = existing else {
                store(call[1], .string(RedisSampleString(call[2])), database: call.database, now: call.now)
                return .number(call[2].count)
            }
            guard value.count + call[2].count <= Self.maximumStringLength else {
                return RedisSampleError.reply("ERR string exceeds maximum allowed size (proto-max-bulk-len)")
            }
            value.append(call[2])
            state.databases[call.database].replaceValue(call[1], .string(RedisSampleString(value, isRaw: true)), now: call.now)
            modified(call[1], database: call.database, now: call.now)
            return .number(value.count)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    // MARK: Counters

    /// INCR, DECR, INCRBY and DECRBY: adds one to the integer in a string.
    func incr(_ call: RedisSampleCall) -> RedisValue {
        let increment: Int64
        switch call.name {
        case "INCR": increment = 1
        case "DECR": increment = -1
        default:
            guard let amount = RedisSampleNumbers.integer(call[2]) else { return RedisSampleError.notInteger }
            if call.name == "DECRBY" {
                guard amount != Int64.min else { return RedisSampleError.reply("ERR decrement would overflow") }
                increment = -amount
            } else {
                increment = amount
            }
        }
        switch stringValue(call[1], call) {
        case .success(let existing):
            var current: Int64 = 0
            if let existing {
                guard let parsed = RedisSampleNumbers.integer(existing) else { return RedisSampleError.notInteger }
                current = parsed
            }
            let (result, overflow) = current.addingReportingOverflow(increment)
            guard !overflow else { return RedisSampleError.overflow }
            store(call[1], .string(RedisSampleString(RedisSampleNumbers.data(result))), database: call.database, now: call.now, keepingTTL: true)
            return .integer(result)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// INCRBYFLOAT: adds a decimal amount to the number in a string.
    func incrbyfloat(_ call: RedisSampleCall) -> RedisValue {
        guard let increment = RedisSampleNumbers.longDouble(call[2]) else { return RedisSampleError.notFloat }
        switch stringValue(call[1], call) {
        case .success(let existing):
            var current = RedisSampleLongDouble.decimal(0)
            if let existing {
                guard let parsed = RedisSampleNumbers.longDouble(existing) else { return RedisSampleError.notFloat }
                current = parsed
            }
            guard let result = current + increment else { return RedisSampleError.reply("ERR increment would produce NaN or Infinity") }
            let text = Data(result.text.utf8)
            store(call[1], .string(RedisSampleString(text, isFormattedNumber: true)), database: call.database, now: call.now, keepingTTL: true)
            return .bulk(text)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    // MARK: Several keys

    /// MGET: returns the values of several string keys, nil for those missing.
    func mget(_ call: RedisSampleCall) -> RedisValue {
        .array(call.arguments.dropFirst().map { key in
            if case .string(let string)? = read(key, call) { return .bulk(string.bytes) }
            return .null
        })
    }

    /// MSET and MSETNX: stores several strings at once.
    func mset(_ call: RedisSampleCall) -> RedisValue {
        guard call.count % 2 == 1 else { return RedisSampleError.wrongArity(call.text(0)) }
        if call.name == "MSETNX" {
            for index in stride(from: 1, to: call.count, by: 2) where entry(call[index], database: call.database, now: call.now) != nil {
                return .integer(0)
            }
        }
        for index in stride(from: 1, to: call.count, by: 2) {
            store(call[index], .string(RedisSampleString(call[index + 1])), database: call.database, now: call.now)
        }
        return call.name == "MSETNX" ? .integer(1) : .okStatus
    }
}

/// A refusal a helper hands back to a command: its error reply.
struct RedisSampleRefusal: Error {
    let reply: RedisValue

    /// A refusal with this error reply.
    init(_ reply: RedisValue) {
        self.reply = reply
    }
}
