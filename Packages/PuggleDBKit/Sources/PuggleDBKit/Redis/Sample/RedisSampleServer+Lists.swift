import Foundation

// List commands: LPUSH, RPUSH, LPUSHX, RPUSHX, LPOP, RPOP, BLPOP, BRPOP, LRANGE, LLEN, LINDEX, LSET, LREM, LINSERT, LPOS,
// LTRIM, LMOVE, RPOPLPUSH.
extension RedisSampleServer {
    /// A list key's list: nil when missing, a refusal when the key holds another type.
    func listValue(_ key: Data, _ call: RedisSampleCall) -> Result<RedisSampleList?, RedisSampleRefusal> {
        guard let value = read(key, call) else { return .success(nil) }
        guard case .list(let list) = value else { return .failure(RedisSampleRefusal(RedisSampleError.wrongType)) }
        return .success(list)
    }

    /// Deletes a list key left empty, as Redis does.
    private func dropIfEmpty(_ list: RedisSampleList, _ key: Data, _ call: RedisSampleCall) {
        if list.isEmpty { deleteKey(key, database: call.database) }
    }

    /// LPUSH, RPUSH, LPUSHX and RPUSHX: adds elements to the head of a list, creating it when needed.
    func push(_ call: RedisSampleCall) -> RedisValue {
        let toFront = call.name.hasPrefix("L")
        let onlyExisting = call.name.hasSuffix("X")
        switch listValue(call[1], call) {
        case .success(let existing):
            let values = Array(call.arguments.dropFirst(2))
            guard let list = existing else {
                if onlyExisting { return .integer(0) }
                let created = RedisSampleList()
                if toFront { created.pushFront(values) } else { created.pushBack(values) }
                store(call[1], .list(created), database: call.database, now: call.now)
                return .number(created.count)
            }
            if toFront { list.pushFront(values) } else { list.pushBack(values) }
            modified(call[1], database: call.database, now: call.now)
            return .number(list.count)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// LPOP and RPOP: removes and returns elements from the head of a list.
    func pop(_ call: RedisSampleCall) -> RedisValue {
        var count: Int?
        if call.count == 3 {
            guard let parsed = RedisSampleNumbers.integer(call[2]), parsed >= 0 else { return RedisSampleError.notPositive }
            count = Int(min(parsed, Int64(Int32.max)))
        } else if call.count > 3 {
            return RedisSampleError.wrongArity(call.text(0))
        }
        switch listValue(call[1], call) {
        case .success(let list):
            guard let list else { return .null }
            let taken = call.name == "LPOP" ? list.popFront(count ?? 1) : list.popBack(count ?? 1)
            if !taken.isEmpty { modified(call[1], database: call.database, now: call.now) }
            dropIfEmpty(list, call[1], call)
            guard count != nil else { return taken.first.map { .bulk($0) } ?? .null }
            return .array(taken.map { .bulk($0) })
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// BLPOP and BRPOP, answered at once: the first non-empty list's element, or nil.
    func blockingPop(_ call: RedisSampleCall) -> RedisValue {
        guard let timeout = RedisSampleNumbers.double(call[call.count - 1]) else {
            return RedisSampleError.reply("ERR timeout is not a float or out of range")
        }
        guard timeout >= 0 else { return RedisSampleError.reply("ERR timeout is negative") }
        for key in call.arguments.dropFirst().dropLast() {
            switch listValue(key, call) {
            case .success(let list?):
                let taken = call.name == "BLPOP" ? list.popFront(1) : list.popBack(1)
                modified(key, database: call.database, now: call.now)
                dropIfEmpty(list, key, call)
                if let element = taken.first { return .array([.bulk(key), .bulk(element)]) }
            case .success(nil):
                continue
            case .failure(let refusal):
                return refusal.reply
            }
        }
        return .null
    }

    /// LRANGE: returns the elements between two positions (negative positions count from the tail).
    func lrange(_ call: RedisSampleCall) -> RedisValue {
        guard let start = RedisSampleNumbers.integer(call[2]), let stop = RedisSampleNumbers.integer(call[3]) else { return RedisSampleError.notInteger }
        switch listValue(call[1], call) {
        case .success(let list):
            guard let list, let range = Self.listRange(start, stop, length: list.count) else { return .array([]) }
            return .array(list.items[range].map { .bulk($0) })
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// LRANGE's and LTRIM's clamping of a start and stop index; nil when the range is empty.
    static func listRange(_ start: Int64, _ stop: Int64, length: Int) -> ClosedRange<Int>? {
        let length = Int64(length)
        var low = start < 0 ? length + start : start
        var high = stop < 0 ? length + stop : stop
        if low < 0 { low = 0 }
        guard low <= high, low < length else { return nil }
        if high >= length { high = length - 1 }
        return Int(low)...Int(high)
    }

    /// LLEN: returns a list's length.
    func llen(_ call: RedisSampleCall) -> RedisValue {
        switch listValue(call[1], call) {
        case .success(let list): return .number(list?.count ?? 0)
        case .failure(let refusal): return refusal.reply
        }
    }

    /// LINDEX: returns the element at a position.
    func lindex(_ call: RedisSampleCall) -> RedisValue {
        guard let index = RedisSampleNumbers.integer(call[2]) else { return RedisSampleError.notInteger }
        switch listValue(call[1], call) {
        case .success(let list):
            guard let list else { return .null }
            let resolved = index < 0 ? Int64(list.count) + index : index
            guard resolved >= 0, resolved < Int64(list.count) else { return .null }
            return .bulk(list.items[Int(resolved)])
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// LSET: replaces the element at a position.
    func lset(_ call: RedisSampleCall) -> RedisValue {
        guard let index = RedisSampleNumbers.integer(call[2]) else { return RedisSampleError.notInteger }
        switch listValue(call[1], call) {
        case .success(let list):
            guard let list else { return RedisSampleError.noSuchKey }
            let resolved = index < 0 ? Int64(list.count) + index : index
            guard resolved >= 0, resolved < Int64(list.count) else { return RedisSampleError.indexOutOfRange }
            list.set(Int(resolved), call[3])
            modified(call[1], database: call.database, now: call.now)
            return .okStatus
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// LREM: removes occurrences of an element: from the head when count is positive, the tail when negative, all when 0.
    func lrem(_ call: RedisSampleCall) -> RedisValue {
        guard let count = RedisSampleNumbers.integer(call[2]) else { return RedisSampleError.notInteger }
        switch listValue(call[1], call) {
        case .success(let list):
            guard let list else { return .integer(0) }
            var offsets: [Int] = []
            let limit = count == 0 ? Int.max : Int(min(abs(count), Int64(Int.max)))
            let indices: [Int] = count < 0 ? Array(list.items.indices.reversed()) : Array(list.items.indices)
            for index in indices where list.items[index] == call[3] {
                offsets.append(index)
                if offsets.count >= limit { break }
            }
            list.remove(at: offsets)
            if !offsets.isEmpty { modified(call[1], database: call.database, now: call.now) }
            dropIfEmpty(list, call[1], call)
            return .number(offsets.count)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// LINSERT: inserts an element before or after the first occurrence of another.
    func linsert(_ call: RedisSampleCall) -> RedisValue {
        let position = call.upper(2)
        guard position == "BEFORE" || position == "AFTER" else { return RedisSampleError.syntax }
        switch listValue(call[1], call) {
        case .success(let list):
            guard let list else { return .integer(0) }
            guard let pivot = list.items.firstIndex(of: call[3]) else { return .integer(Int64(-1)) }
            list.insert(call[4], at: position == "BEFORE" ? pivot : pivot + 1)
            modified(call[1], database: call.database, now: call.now)
            return .number(list.count)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// LPOS: returns the positions of an element in a list.
    func lpos(_ call: RedisSampleCall) -> RedisValue {
        var rank: Int64 = 1
        var count: Int64?
        var maximumLength: Int64 = 0
        var index = 3
        while index < call.count {
            guard index + 1 < call.count else { return RedisSampleError.syntax }
            guard let value = RedisSampleNumbers.integer(call[index + 1]) else { return RedisSampleError.notInteger }
            switch call.upper(index) {
            case "RANK":
                guard value != 0 else {
                    return RedisSampleError.reply("ERR RANK can't be zero: use 1 to start from the first match, 2 from the second ... or use negative to start from the end of the list")
                }
                guard value != Int64.min else { return RedisSampleError.reply("ERR value is out of range") }
                rank = value
            case "COUNT":
                guard value >= 0 else { return RedisSampleError.reply("ERR COUNT can't be negative") }
                count = value
            case "MAXLEN":
                guard value >= 0 else { return RedisSampleError.reply("ERR MAXLEN can't be negative") }
                maximumLength = value
            default:
                return RedisSampleError.syntax
            }
            index += 2
        }
        switch listValue(call[1], call) {
        case .success(let list):
            guard let list else { return count == nil ? .null : .array([]) }
            let indices: [Int] = rank < 0 ? Array(list.items.indices.reversed()) : Array(list.items.indices)
            var skip = abs(rank) - 1
            var found: [Int] = []
            let wanted = count.map { $0 == 0 ? Int.max : Int($0) } ?? 1
            for (checked, position) in indices.enumerated() {
                if maximumLength > 0, Int64(checked) >= maximumLength { break }
                guard list.items[position] == call[2] else { continue }
                if skip > 0 {
                    skip -= 1
                    continue
                }
                found.append(position)
                if found.count >= wanted { break }
            }
            if count == nil { return found.first.map { .number($0) } ?? .null }
            return .array(found.map { .number($0) })
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// LTRIM: keeps only the elements between two positions.
    func ltrim(_ call: RedisSampleCall) -> RedisValue {
        guard let start = RedisSampleNumbers.integer(call[2]), let stop = RedisSampleNumbers.integer(call[3]) else { return RedisSampleError.notInteger }
        switch listValue(call[1], call) {
        case .success(let list):
            guard let list else { return .okStatus }
            if let range = Self.listRange(start, stop, length: list.count) {
                list.remove(at: Array(list.items.indices.filter { !range.contains($0) }))
            } else {
                list.remove(at: Array(list.items.indices))
            }
            modified(call[1], database: call.database, now: call.now)
            dropIfEmpty(list, call[1], call)
            return .okStatus
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// LMOVE and RPOPLPUSH: moves an element from one end of a list to an end of another.
    func lmove(_ call: RedisSampleCall) -> RedisValue {
        let from: String
        let to: String
        if call.name == "RPOPLPUSH" {
            from = "RIGHT"
            to = "LEFT"
        } else {
            from = call.upper(3)
            to = call.upper(4)
            guard ["LEFT", "RIGHT"].contains(from), ["LEFT", "RIGHT"].contains(to) else { return RedisSampleError.syntax }
        }
        switch (listValue(call[1], call), listValue(call[2], call)) {
        case (.failure(let refusal), _), (_, .failure(let refusal)):
            return refusal.reply
        case (.success(let source), .success(let destination)):
            guard let source, let element = (from == "LEFT" ? source.popFront(1) : source.popBack(1)).first else { return .null }
            let target: RedisSampleList
            if call[1] == call[2] {
                target = source
            } else if let destination {
                target = destination
            } else {
                target = RedisSampleList()
                store(call[2], .list(target), database: call.database, now: call.now)
            }
            if to == "LEFT" { target.pushFront([element]) } else { target.pushBack([element]) }
            modified(call[1], database: call.database, now: call.now)
            modified(call[2], database: call.database, now: call.now)
            dropIfEmpty(source, call[1], call)
            return .bulk(element)
        }
    }
}

// Set commands: SADD, SREM, SMEMBERS, SCARD, SISMEMBER, SMISMEMBER, SSCAN, SRANDMEMBER, SPOP, SMOVE, SINTER, SUNION,
// SDIFF.
extension RedisSampleServer {
    /// A set key's set: nil when missing, a refusal when the key holds another type.
    func setValue(_ key: Data, _ call: RedisSampleCall) -> Result<RedisSampleSet?, RedisSampleRefusal> {
        guard let value = read(key, call) else { return .success(nil) }
        guard case .set(let set) = value else { return .failure(RedisSampleRefusal(RedisSampleError.wrongType)) }
        return .success(set)
    }

    /// Deletes a set key left empty, as Redis does.
    private func dropIfEmpty(_ set: RedisSampleSet, _ key: Data, _ call: RedisSampleCall) {
        if set.isEmpty { deleteKey(key, database: call.database) }
    }

    /// SADD: adds members to a set, creating it when needed, and returns how many are new.
    func sadd(_ call: RedisSampleCall) -> RedisValue {
        switch setValue(call[1], call) {
        case .success(let existing):
            let set: RedisSampleSet
            if let existing {
                set = existing
            } else {
                set = RedisSampleSet()
                store(call[1], .set(set), database: call.database, now: call.now)
            }
            var added = 0
            for member in call.arguments.dropFirst(2) where set.add(member, limits: limits) { added += 1 }
            modified(call[1], database: call.database, now: call.now)
            return .number(added)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// SREM: removes members from a set.
    func srem(_ call: RedisSampleCall) -> RedisValue {
        switch setValue(call[1], call) {
        case .success(let set):
            guard let set else { return .integer(0) }
            var removed = 0
            for member in call.arguments.dropFirst(2) where set.remove(member) { removed += 1 }
            if removed > 0 { modified(call[1], database: call.database, now: call.now) }
            dropIfEmpty(set, call[1], call)
            return .number(removed)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// SMEMBERS: returns every member of a set.
    func smembers(_ call: RedisSampleCall) -> RedisValue {
        switch setValue(call[1], call) {
        case .success(let set): return call.reply.set(set?.orderedMembers ?? [])
        case .failure(let refusal): return refusal.reply
        }
    }

    /// SCARD: returns how many members a set has.
    func scard(_ call: RedisSampleCall) -> RedisValue {
        switch setValue(call[1], call) {
        case .success(let set): return .number(set?.count ?? 0)
        case .failure(let refusal): return refusal.reply
        }
    }

    /// SISMEMBER: tells whether a value is in a set.
    func sismember(_ call: RedisSampleCall) -> RedisValue {
        switch setValue(call[1], call) {
        case .success(let set): return .flag(set?.contains(call[2]) ?? false)
        case .failure(let refusal): return refusal.reply
        }
    }

    /// SMISMEMBER: tells, for each value, whether it's in a set.
    func smismember(_ call: RedisSampleCall) -> RedisValue {
        switch setValue(call[1], call) {
        case .success(let set): return .array(call.arguments.dropFirst(2).map { .flag(set?.contains($0) ?? false) })
        case .failure(let refusal): return refusal.reply
        }
    }

    /// SSCAN: walks a set's members a page at a time.
    func sscan(_ call: RedisSampleCall) -> RedisValue {
        let options: ScanOptions
        switch scanOptions(call) {
        case .success(let parsed): options = parsed
        case .failure(let refusal): return refusal.reply
        }
        switch setValue(call[1], call) {
        case .success(let set):
            guard let set else { return .array([.bulk("0"), .array([])]) }
            let page = set.scan(cursor: options.cursor, count: options.count)
            let members = page.members.filter { member in options.pattern.map { RedisSampleText.matches($0, member) } ?? true }
            return .array([.bulk(Data(String(page.next).utf8)), .array(members.map { .bulk($0) })])
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// SRANDMEMBER: returns random members of a set.
    func srandmember(_ call: RedisSampleCall) -> RedisValue {
        var count: Int64?
        if call.count == 3 {
            guard let parsed = RedisSampleNumbers.integer(call[2]) else { return RedisSampleError.notInteger }
            count = parsed
        } else if call.count > 3 {
            return RedisSampleError.syntax
        }
        switch setValue(call[1], call) {
        case .success(let set):
            let members = set?.orderedMembers ?? []
            guard let count else {
                return members.isEmpty ? .null : .bulk(members[state.random.integer(in: 0...(members.count - 1))])
            }
            guard !members.isEmpty, count != 0 else { return .array([]) }
            if count < 0 {
                return .array((0..<Int(min(-count, 1_000_000))).map { _ in .bulk(members[state.random.integer(in: 0...(members.count - 1))]) })
            }
            if count >= Int64(members.count) { return .array(members.map { .bulk($0) }) }
            var pool = members
            var chosen: [Data] = []
            for _ in 0..<Int(count) { chosen.append(pool.remove(at: state.random.integer(in: 0...(pool.count - 1)))) }
            return .array(chosen.map { .bulk($0) })
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// SPOP: removes and returns random members of a set.
    func spop(_ call: RedisSampleCall) -> RedisValue {
        var count: Int64?
        if call.count == 3 {
            guard let parsed = RedisSampleNumbers.integer(call[2]), parsed >= 0 else { return RedisSampleError.notPositive }
            count = parsed
        } else if call.count > 3 {
            return RedisSampleError.syntax
        }
        switch setValue(call[1], call) {
        case .success(let set):
            guard let set else { return count == nil ? .null : call.reply.set([]) }
            var popped: [Data] = []
            for _ in 0..<Int(min(count ?? 1, Int64(set.count))) {
                let members = set.orderedMembers
                let member = members[state.random.integer(in: 0...(members.count - 1))]
                set.remove(member)
                popped.append(member)
            }
            if !popped.isEmpty { modified(call[1], database: call.database, now: call.now) }
            dropIfEmpty(set, call[1], call)
            if count == nil { return popped.first.map { .bulk($0) } ?? .null }
            return call.reply.set(popped)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// SMOVE: moves a member from one set to another.
    func smove(_ call: RedisSampleCall) -> RedisValue {
        switch (setValue(call[1], call), setValue(call[2], call)) {
        case (.failure(let refusal), _), (_, .failure(let refusal)):
            return refusal.reply
        case (.success(let source), .success(let destination)):
            guard let source, source.contains(call[3]) else { return .integer(0) }
            if call[1] == call[2] { return .integer(1) }
            source.remove(call[3])
            let target: RedisSampleSet
            if let destination {
                target = destination
            } else {
                target = RedisSampleSet()
                store(call[2], .set(target), database: call.database, now: call.now)
            }
            target.add(call[3], limits: limits)
            modified(call[1], database: call.database, now: call.now)
            modified(call[2], database: call.database, now: call.now)
            dropIfEmpty(source, call[1], call)
            return .integer(1)
        }
    }

    /// SINTER, SUNION and SDIFF: returns the members every given set has.
    func setAlgebra(_ call: RedisSampleCall) -> RedisValue {
        var sets: [RedisSampleSet?] = []
        for key in call.arguments.dropFirst() {
            switch setValue(key, call) {
            case .success(let set): sets.append(set)
            case .failure(let refusal): return refusal.reply
            }
        }
        var result: [Data]
        switch call.name {
        case "SINTER":
            guard let first = sets.first ?? nil, !sets.contains(where: { $0 == nil }) else { return call.reply.set([]) }
            result = first.orderedMembers.filter { member in sets.dropFirst().allSatisfy { $0?.contains(member) ?? false } }
        case "SUNION":
            var seen: Set<Data> = []
            result = []
            for set in sets.compactMap({ $0 }) {
                for member in set.orderedMembers where seen.insert(member).inserted { result.append(member) }
            }
        default:
            guard let first = sets.first ?? nil else { return call.reply.set([]) }
            result = first.orderedMembers.filter { member in !sets.dropFirst().contains { $0?.contains(member) ?? false } }
        }
        return call.reply.set(result)
    }
}
