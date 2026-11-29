import Foundation

// Sorted set commands: ZADD, ZREM, ZCARD, ZSCORE, ZMSCORE, ZINCRBY, ZRANK, ZREVRANK, ZCOUNT, ZLEXCOUNT, ZRANGE (by rank,
// BYSCORE, BYLEX, REV, LIMIT), ZREVRANGE, ZRANGEBYSCORE, ZREVRANGEBYSCORE, ZRANGEBYLEX, ZREVRANGEBYLEX, ZSCAN, ZPOPMIN,
// ZPOPMAX, ZRANDMEMBER.
extension RedisSampleServer {
    /// A sorted set key's set: nil when missing, a refusal when the key holds another type.
    func sortedSetValue(_ key: Data, _ call: RedisSampleCall) -> Result<RedisSampleSortedSet?, RedisSampleRefusal> {
        guard let value = read(key, call) else { return .success(nil) }
        guard case .sortedSet(let sortedSet) = value else { return .failure(RedisSampleRefusal(RedisSampleError.wrongType)) }
        return .success(sortedSet)
    }

    /// Deletes a sorted set key left empty, as Redis does.
    private func dropIfEmpty(_ sortedSet: RedisSampleSortedSet, _ key: Data, _ call: RedisSampleCall) {
        if sortedSet.isEmpty { deleteKey(key, database: call.database) }
    }

    /// A score as ZADD reads it: no NaN.
    static func score(_ data: Data) -> Double? {
        RedisSampleNumbers.double(data)
    }

    /// ZADD: adds members with scores to a sorted set, or changes their scores, with conditions; returns how many were added (or changed, with CH).
    func zadd(_ call: RedisSampleCall) -> RedisValue {
        var nx = false, xx = false, gt = false, lt = false, ch = false, incr = false
        var index = 2
        flags: while index < call.count {
            switch call.upper(index) {
            case "NX": nx = true
            case "XX": xx = true
            case "GT": gt = true
            case "LT": lt = true
            case "CH": ch = true
            case "INCR": incr = true
            default: break flags
            }
            index += 1
        }
        let pairs = call.count - index
        guard pairs > 0, pairs % 2 == 0 else { return RedisSampleError.syntax }
        if nx, xx { return RedisSampleError.reply("ERR XX and NX options at the same time are not compatible") }
        if (gt && nx) || (lt && nx) || (gt && lt) { return RedisSampleError.reply("ERR GT, LT, and/or NX options at the same time are not compatible") }
        if incr, pairs > 2 { return RedisSampleError.reply("ERR INCR option supports a single increment-element pair") }
        var entries: [(Double, Data)] = []
        for position in stride(from: index, to: call.count, by: 2) {
            guard let score = Self.score(call[position]) else { return RedisSampleError.notFloat }
            entries.append((score, call[position + 1]))
        }
        switch sortedSetValue(call[1], call) {
        case .success(let existing):
            if existing == nil, xx { return incr ? .null : .integer(0) }
            let sortedSet: RedisSampleSortedSet
            if let existing {
                sortedSet = existing
            } else {
                sortedSet = RedisSampleSortedSet()
                store(call[1], .sortedSet(sortedSet), database: call.database, now: call.now)
            }
            var added = 0
            var changed = 0
            var incremented: Double?
            for (score, member) in entries {
                if let current = sortedSet.score(member) {
                    if nx { continue }
                    var newScore = score
                    if incr {
                        newScore = current + score
                        guard !newScore.isNaN else {
                            dropIfEmpty(sortedSet, call[1], call)
                            return RedisSampleError.reply("ERR resulting score is not a number (NaN)")
                        }
                    }
                    if (gt && newScore <= current) || (lt && newScore >= current) { continue }
                    incremented = newScore
                    if newScore != current {
                        sortedSet.set(member, newScore, limits: limits)
                        changed += 1
                    }
                } else {
                    if xx { continue }
                    sortedSet.set(member, score, limits: limits)
                    incremented = score
                    added += 1
                }
            }
            dropIfEmpty(sortedSet, call[1], call)
            if added + changed > 0 { modified(call[1], database: call.database, now: call.now) }
            if incr { return incremented.map { call.reply.double($0) } ?? .null }
            return .number(ch ? added + changed : added)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// ZINCRBY: adds an amount to a member's score, adding the member when needed.
    func zincrby(_ call: RedisSampleCall) -> RedisValue {
        guard let increment = Self.score(call[2]) else { return RedisSampleError.notFloat }
        switch sortedSetValue(call[1], call) {
        case .success(let existing):
            let sortedSet: RedisSampleSortedSet
            if let existing {
                sortedSet = existing
            } else {
                sortedSet = RedisSampleSortedSet()
                store(call[1], .sortedSet(sortedSet), database: call.database, now: call.now)
            }
            let score = (sortedSet.score(call[3]) ?? 0) + increment
            guard !score.isNaN else {
                dropIfEmpty(sortedSet, call[1], call)
                return RedisSampleError.reply("ERR resulting score is not a number (NaN)")
            }
            sortedSet.set(call[3], score, limits: limits)
            modified(call[1], database: call.database, now: call.now)
            return call.reply.double(score)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// ZREM: removes members from a sorted set.
    func zrem(_ call: RedisSampleCall) -> RedisValue {
        switch sortedSetValue(call[1], call) {
        case .success(let sortedSet):
            guard let sortedSet else { return .integer(0) }
            var removed = 0
            for member in call.arguments.dropFirst(2) where sortedSet.remove(member) { removed += 1 }
            if removed > 0 { modified(call[1], database: call.database, now: call.now) }
            dropIfEmpty(sortedSet, call[1], call)
            return .number(removed)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// ZCARD: returns how many members a sorted set has.
    func zcard(_ call: RedisSampleCall) -> RedisValue {
        switch sortedSetValue(call[1], call) {
        case .success(let sortedSet): return .number(sortedSet?.count ?? 0)
        case .failure(let refusal): return refusal.reply
        }
    }

    /// ZSCORE: returns a member's score.
    func zscore(_ call: RedisSampleCall) -> RedisValue {
        switch sortedSetValue(call[1], call) {
        case .success(let sortedSet): return sortedSet?.score(call[2]).map { call.reply.double($0) } ?? .null
        case .failure(let refusal): return refusal.reply
        }
    }

    /// ZMSCORE: returns several members' scores.
    func zmscore(_ call: RedisSampleCall) -> RedisValue {
        switch sortedSetValue(call[1], call) {
        case .success(let sortedSet): return .array(call.arguments.dropFirst(2).map { sortedSet?.score($0).map { call.reply.double($0) } ?? .null })
        case .failure(let refusal): return refusal.reply
        }
    }

    /// ZRANK and ZREVRANK: returns a member's position counting from the lowest score, perhaps with its score.
    func zrank(_ call: RedisSampleCall) -> RedisValue {
        var withScore = false
        if call.count == 4 {
            guard call.upper(3) == "WITHSCORE" else { return RedisSampleError.syntax }
            withScore = true
        } else if call.count > 4 {
            return RedisSampleError.syntax
        }
        switch sortedSetValue(call[1], call) {
        case .success(let sortedSet):
            guard let sortedSet, let rank = sortedSet.rank(call[2]), let score = sortedSet.score(call[2]) else { return .null }
            let position = call.name == "ZREVRANK" ? sortedSet.count - 1 - rank : rank
            return withScore ? .array([.number(position), call.reply.double(score)]) : .number(position)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    // MARK: Ranges

    /// A score bound: "(1.5" is exclusive, "-inf" and "+inf" the ends.
    struct ScoreBound {
        var value: Double
        var exclusive: Bool
    }

    /// Reads a score bound, nil when it isn't one.
    static func scoreBound(_ data: Data) -> ScoreBound? {
        if data.first == 0x28 {
            guard let value = RedisSampleNumbers.double(data.dropFirst()) else { return nil }
            return ScoreBound(value: value, exclusive: true)
        }
        guard let value = RedisSampleNumbers.double(data) else { return nil }
        return ScoreBound(value: value, exclusive: false)
    }

    /// A lexicographic bound: "[a" inclusive, "(a" exclusive, "-" and "+" the ends.
    enum LexBound {
        case minimum
        case maximum
        case value(Data, exclusive: Bool)
    }

    /// Reads a lexicographic bound, nil when it isn't one.
    static func lexBound(_ data: Data) -> LexBound? {
        guard let first = data.first else { return nil }
        switch first {
        case 0x2D where data.count == 1: return .minimum
        case 0x2B where data.count == 1: return .maximum
        case 0x5B: return .value(Data(data.dropFirst()), exclusive: false)
        case 0x28: return .value(Data(data.dropFirst()), exclusive: true)
        default: return nil
        }
    }

    /// Whether a member is at or above (past, when exclusive) a minimum.
    private static func lexAbove(_ member: Data, _ bound: LexBound) -> Bool {
        switch bound {
        case .minimum: true
        case .maximum: false
        case .value(let value, let exclusive): exclusive ? value.lexicographicallyPrecedes(member) : !member.lexicographicallyPrecedes(value)
        }
    }

    /// Whether a member is at or below (before, when exclusive) a maximum.
    private static func lexBelow(_ member: Data, _ bound: LexBound) -> Bool {
        switch bound {
        case .minimum: false
        case .maximum: true
        case .value(let value, let exclusive): exclusive ? member.lexicographicallyPrecedes(value) : !value.lexicographicallyPrecedes(member)
        }
    }

    /// The members whose scores lie between two bounds, lowest first.
    private func entries(_ sortedSet: RedisSampleSortedSet, scoreFrom minimum: ScoreBound, to maximum: ScoreBound) -> ArraySlice<RedisSampleSortedSet.Entry> {
        let low = sortedSet.firstIndex(scoreAbove: minimum.value, inclusive: !minimum.exclusive)
        let high = sortedSet.endIndex(scoreBelow: maximum.value, inclusive: !maximum.exclusive)
        guard low < high else { return [] }
        return sortedSet.entries[low..<high]
    }

    /// One ZRANGE request, however it was written (ZRANGE, ZREVRANGE, ZRANGEBYSCORE…).
    private struct RangeRequest {
        enum Kind { case rank, score, lex }
        var kind = Kind.rank
        var reverse = false
        var withScores = false
        var limit: (offset: Int64, count: Int64)?
        var start: Data
        var stop: Data
    }

    /// ZRANGE, ZREVRANGE, ZRANGEBYSCORE, ZREVRANGEBYSCORE, ZRANGEBYLEX and ZREVRANGEBYLEX: returns members by position, by score or by name, in either order, perhaps a page of them, perhaps with scores.
    func zrange(_ call: RedisSampleCall) -> RedisValue {
        var request = RangeRequest(start: call[2], stop: call[3])
        var index = 4
        switch call.name {
        case "ZREVRANGE": request.reverse = true
        case "ZRANGEBYSCORE": request.kind = .score
        case "ZREVRANGEBYSCORE":
            request.kind = .score
            request.reverse = true
        case "ZRANGEBYLEX": request.kind = .lex
        case "ZREVRANGEBYLEX":
            request.kind = .lex
            request.reverse = true
        default: break
        }
        let isZRange = call.name == "ZRANGE"
        var byScore = false, byLex = false
        while index < call.count {
            let option = call.upper(index)
            if option == "WITHSCORES", call.name != "ZRANGEBYLEX", call.name != "ZREVRANGEBYLEX" {
                request.withScores = true
            } else if option == "LIMIT", call.name != "ZREVRANGE", index + 2 < call.count {
                guard let offset = RedisSampleNumbers.integer(call[index + 1]), let count = RedisSampleNumbers.integer(call[index + 2]) else {
                    return RedisSampleError.notInteger
                }
                request.limit = (offset, count)
                index += 2
            } else if isZRange, option == "REV" {
                request.reverse = true
            } else if isZRange, option == "BYSCORE", !byLex {
                byScore = true
                request.kind = .score
            } else if isZRange, option == "BYLEX", !byScore {
                byLex = true
                request.kind = .lex
            } else {
                return RedisSampleError.syntax
            }
            index += 1
        }
        if isZRange {
            if request.limit != nil, request.kind == .rank {
                return RedisSampleError.reply("ERR syntax error, LIMIT is only supported in combination with either BYSCORE or BYLEX")
            }
            if request.withScores, request.kind == .lex {
                return RedisSampleError.reply("ERR syntax error, WITHSCORES not supported in combination with BYLEX")
            }
        }
        // Reverse forms take the upper bound first.
        if request.reverse, request.kind != .rank, call.name == "ZRANGE" || call.name.hasPrefix("ZREVRANGEBY") {
            swap(&request.start, &request.stop)
        }
        var selected: [RedisSampleSortedSet.Entry]
        switch sortedSetValue(call[1], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(let found):
            switch request.kind {
            case .rank:
                guard let start = RedisSampleNumbers.integer(request.start), let stop = RedisSampleNumbers.integer(request.stop) else {
                    return RedisSampleError.notInteger
                }
                guard let sortedSet = found, let range = Self.listRange(start, stop, length: sortedSet.count) else { return .array([]) }
                if request.reverse {
                    let count = sortedSet.count
                    selected = range.map { sortedSet.entries[count - 1 - $0] }
                } else {
                    selected = Array(sortedSet.entries[range])
                }
            case .score:
                guard let minimum = Self.scoreBound(request.start), let maximum = Self.scoreBound(request.stop) else {
                    return RedisSampleError.reply("ERR min or max is not a float")
                }
                guard let sortedSet = found else { return .array([]) }
                selected = Array(entries(sortedSet, scoreFrom: minimum, to: maximum))
                if request.reverse { selected.reverse() }
            case .lex:
                guard let minimum = Self.lexBound(request.start), let maximum = Self.lexBound(request.stop) else {
                    return RedisSampleError.reply("ERR min or max not valid string range item")
                }
                guard let sortedSet = found else { return .array([]) }
                selected = Self.lexRange(sortedSet.entries, minimum, maximum, reverse: request.reverse)
            }
        }
        if let limit = request.limit {
            guard limit.offset >= 0, limit.offset < Int64(selected.count) else { return .array([]) }
            selected = Array(selected.dropFirst(Int(limit.offset)))
            if limit.count >= 0 { selected = Array(selected.prefix(Int(min(limit.count, Int64(Int32.max))))) }
        }
        if request.withScores { return call.reply.withScores(selected.map { ($0.member, $0.score) }) }
        return .array(selected.map { .bulk($0.member) })
    }

    /// ZCOUNT: counts the members with scores in a range.
    func zcount(_ call: RedisSampleCall) -> RedisValue {
        guard let minimum = Self.scoreBound(call[2]), let maximum = Self.scoreBound(call[3]) else {
            return RedisSampleError.reply("ERR min or max is not a float")
        }
        switch sortedSetValue(call[1], call) {
        case .success(let sortedSet):
            guard let sortedSet else { return .integer(0) }
            return .number(entries(sortedSet, scoreFrom: minimum, to: maximum).count)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// A lexicographic range as Redis walks one: in score order, from the first member at or above the minimum (or,
    /// reversed, the last at or below the maximum) for as long as members stay within the range. With every score
    /// equal that's the members between the bounds; with mixed scores it's what Redis returns too.
    static func lexRange(_ entries: [RedisSampleSortedSet.Entry], _ minimum: LexBound, _ maximum: LexBound, reverse: Bool) -> [RedisSampleSortedSet.Entry] {
        guard let first = entries.first, let last = entries.last, isValidLexRange(minimum, maximum),
              lexAbove(last.member, minimum), lexBelow(first.member, maximum) else { return [] }
        var result: [RedisSampleSortedSet.Entry] = []
        if reverse {
            guard let start = entries.lastIndex(where: { lexBelow($0.member, maximum) }), lexAbove(entries[start].member, minimum) else { return [] }
            var index = start
            while index >= 0, lexAbove(entries[index].member, minimum) {
                result.append(entries[index])
                index -= 1
            }
        } else {
            guard let start = entries.firstIndex(where: { lexAbove($0.member, minimum) }), lexBelow(entries[start].member, maximum) else { return [] }
            var index = start
            while index < entries.count, lexBelow(entries[index].member, maximum) {
                result.append(entries[index])
                index += 1
            }
        }
        return result
    }

    /// Whether a lexicographic range can hold anything: its minimum isn't above its maximum.
    private static func isValidLexRange(_ minimum: LexBound, _ maximum: LexBound) -> Bool {
        switch (minimum, maximum) {
        case (.maximum, _), (_, .minimum): return false
        case (.value(let low, let lowExclusive), .value(let high, let highExclusive)):
            if high.lexicographicallyPrecedes(low) { return false }
            return low != high || (!lowExclusive && !highExclusive)
        default: return true
        }
    }

    /// ZLEXCOUNT: counts the members between two names, when all have the same score.
    func zlexcount(_ call: RedisSampleCall) -> RedisValue {
        guard let minimum = Self.lexBound(call[2]), let maximum = Self.lexBound(call[3]) else {
            return RedisSampleError.reply("ERR min or max not valid string range item")
        }
        switch sortedSetValue(call[1], call) {
        case .success(let sortedSet):
            return .number(Self.lexRange(sortedSet?.entries ?? [], minimum, maximum, reverse: false).count)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// ZSCAN: walks a sorted set's members and scores a page at a time.
    func zscan(_ call: RedisSampleCall) -> RedisValue {
        let options: ScanOptions
        switch scanOptions(call) {
        case .success(let parsed): options = parsed
        case .failure(let refusal): return refusal.reply
        }
        switch sortedSetValue(call[1], call) {
        case .success(let sortedSet):
            guard let sortedSet else { return .array([.bulk("0"), .array([])]) }
            let page = sortedSet.scan(cursor: options.cursor, count: options.count)
            var items: [RedisValue] = []
            for entry in page.entries where options.pattern.map({ RedisSampleText.matches($0, entry.member) }) ?? true {
                items.append(.bulk(entry.member))
                items.append(.bulk(RedisSampleNumbers.data(entry.score)))
            }
            return .array([.bulk(Data(String(page.next).utf8)), .array(items)])
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// ZPOPMIN and ZPOPMAX: removes and returns the members with the lowest scores.
    func zpop(_ call: RedisSampleCall) -> RedisValue {
        var count: Int64?
        if call.count == 3 {
            guard let parsed = RedisSampleNumbers.integer(call[2]), parsed >= 0 else { return RedisSampleError.notPositive }
            count = parsed
        } else if call.count > 3 {
            return RedisSampleError.syntax
        }
        switch sortedSetValue(call[1], call) {
        case .success(let sortedSet):
            guard let sortedSet else { return .array([]) }
            var popped: [(Data, Double)] = []
            for _ in 0..<Int(min(count ?? 1, Int64(sortedSet.count))) {
                guard let entry = call.name == "ZPOPMIN" ? sortedSet.entries.first : sortedSet.entries.last else { break }
                sortedSet.remove(entry.member)
                popped.append((entry.member, entry.score))
            }
            if !popped.isEmpty { modified(call[1], database: call.database, now: call.now) }
            dropIfEmpty(sortedSet, call[1], call)
            if count == nil, call.reply.isRESP3, let first = popped.first {
                return .array([.bulk(first.0), call.reply.double(first.1)])
            }
            return call.reply.withScores(popped)
        case .failure(let refusal):
            return refusal.reply
        }
    }

    /// ZRANDMEMBER: returns random members of a sorted set, perhaps with scores.
    func zrandmember(_ call: RedisSampleCall) -> RedisValue {
        var count: Int64?
        var withScores = false
        if call.count >= 3 {
            guard let parsed = RedisSampleNumbers.integer(call[2]) else { return RedisSampleError.notInteger }
            count = parsed
            if call.count == 4 {
                guard call.upper(3) == "WITHSCORES" else { return RedisSampleError.syntax }
                withScores = true
            } else if call.count > 4 {
                return RedisSampleError.syntax
            }
        }
        switch sortedSetValue(call[1], call) {
        case .success(let sortedSet):
            let entries = sortedSet?.entries ?? []
            guard let count else {
                return entries.isEmpty ? .null : .bulk(entries[state.random.integer(in: 0...(entries.count - 1))].member)
            }
            guard !entries.isEmpty, count != 0 else { return .array([]) }
            var chosen: [RedisSampleSortedSet.Entry] = []
            if count < 0 {
                for _ in 0..<Int(min(-count, 1_000_000)) { chosen.append(entries[state.random.integer(in: 0...(entries.count - 1))]) }
            } else if count >= Int64(entries.count) {
                chosen = entries
            } else {
                var pool = entries
                for _ in 0..<Int(count) { chosen.append(pool.remove(at: state.random.integer(in: 0...(pool.count - 1)))) }
            }
            if withScores { return call.reply.withScores(chosen.map { ($0.member, $0.score) }) }
            return .array(chosen.map { .bulk($0.member) })
        case .failure(let refusal):
            return refusal.reply
        }
    }
}
