import Foundation

// JSON commands: JSON.SET, JSON.GET, JSON.MGET, JSON.DEL, JSON.FORGET, JSON.TYPE, JSON.OBJKEYS, JSON.OBJLEN, JSON.ARRLEN,
// JSON.STRLEN, JSON.ARRAPPEND, JSON.NUMINCRBY and JSON.DEBUG MEMORY. A JSONPath (`$…`) answers for every match, wrapped
// in an array; a legacy path (`.a.b`) answers for one value and errors when it's missing, as Redis's JSON module does.
extension RedisSampleServer {
    /// A JSON key's document: nil when the key is missing, a refusal when it holds another type.
    func jsonDocument(_ key: Data, _ call: RedisSampleCall) -> Result<RedisSampleJSONDocument?, RedisSampleRefusal> {
        guard let value = read(key, call) else { return .success(nil) }
        guard case .json(let document) = value else { return .failure(RedisSampleRefusal(RedisSampleError.jsonWrongKeyType)) }
        return .success(document)
    }

    /// Reads a path argument (none means the legacy root), or the module's parse error.
    private func path(_ data: Data?) -> Result<RedisSampleJSONPath, RedisSampleRefusal> {
        guard let data else { return .success(.legacyRoot) }
        switch RedisSampleJSONPath.parse(data) {
        case .success(let path): return .success(path)
        case .failure(let error): return .failure(RedisSampleRefusal(RedisSampleError.reply(error.message)))
        }
    }

    /// Reads a JSON argument, or the module's parse error (with a prefix where Redis adds one).
    private func parseJSON(_ data: Data, prefix: String = "") -> Result<RedisSampleJSONValue, RedisSampleRefusal> {
        do {
            return .success(try RedisSampleJSONParser.parse(data))
        } catch {
            return .failure(RedisSampleRefusal(RedisSampleError.reply(prefix + error.message)))
        }
    }

    private static let pathMissing = RedisSampleError.reply("ERR Path does not exist")

    // MARK: JSON.SET and JSON.GET

    /// JSON.SET: stores a JSON value at a path (the root makes the document), perhaps only when the path exists or doesn't.
    func jsonSet(_ call: RedisSampleCall) -> RedisValue {
        let current: RedisSampleJSONDocument?
        switch jsonDocument(call[1], call) {
        case .success(let document): current = document
        case .failure(let refusal): return refusal.reply
        }
        var nx = false, xx = false
        if call.count > 4 {
            for index in 4..<call.count {
                switch call.upper(index) {
                case "NX" where !xx && !nx: nx = true
                case "XX" where !nx && !xx: xx = true
                default: return RedisSampleError.syntax
                }
            }
        }
        let target: RedisSampleJSONPath
        switch path(call[2]) {
        case .success(let parsed): target = parsed
        case .failure(let refusal): return refusal.reply
        }
        let value: RedisSampleJSONValue
        switch parseJSON(call[3]) {
        case .success(let parsed): value = parsed
        case .failure(let refusal): return refusal.reply
        }
        guard let document = current else {
            guard target.isRoot else { return RedisSampleError.reply("ERR new objects must be created at the root") }
            if xx { return .null }
            store(call[1], .json(RedisSampleJSONDocument(value)), database: call.database, now: call.now)
            return .okStatus
        }
        if target.isRoot {
            if nx { return .null }
            document.root = value
            modified(call[1], database: call.database, now: call.now)
            return .okStatus
        }
        let existing = target.locations(in: document.root)
        if nx, !existing.isEmpty { return .null }
        if xx, existing.isEmpty { return .null }
        let targets: [RedisSampleJSONLocation]
        switch target.setTargets(in: document.root) {
        case .success(let found): targets = target.isLegacy ? Array(found.prefix(1)) : found
        case .failure(let error): return RedisSampleError.reply(error.message)
        }
        guard !targets.isEmpty else { return .null }
        for location in targets {
            document.root.update(at: location[...], creating: true) { $0 = value }
        }
        modified(call[1], database: call.database, now: call.now)
        return .okStatus
    }

    /// JSON.GET: returns the JSON at one or more paths, perhaps spread over lines.
    func jsonGet(_ call: RedisSampleCall) -> RedisValue {
        if case .failure(let refusal) = jsonDocument(call[1], call) { return refusal.reply }
        var writer = RedisSampleJSONWriter()
        var paths: [Data] = []
        var index = 2
        while index < call.count {
            let option = call.upper(index)
            if ["INDENT", "NEWLINE", "SPACE"].contains(option), index + 1 < call.count {
                let text = call.text(index + 1)
                switch option {
                case "INDENT": writer.indent = text
                case "NEWLINE": writer.newline = text
                default: writer.space = text
                }
                index += 2
            } else {
                paths.append(call[index])
                index += 1
            }
        }
        var parsed: [RedisSampleJSONPath] = []
        for data in paths {
            switch path(data) {
            case .success(let value): parsed.append(value)
            case .failure(let refusal): return refusal.reply
            }
        }
        if parsed.isEmpty { parsed = [.legacyRoot] }
        switch jsonDocument(call[1], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(nil):
            return .null
        case .success(let document?):
            if parsed.count == 1 {
                let path = parsed[0]
                let matches = path.locations(in: document.root).compactMap { document.root.value(at: $0[...]) }
                if path.isLegacy {
                    guard let first = matches.first else { return Self.pathMissing }
                    return .bulk(writer.data(first))
                }
                return .bulk(writer.data(.array(matches)))
            }
            var object = RedisSampleJSONObject()
            if parsed.allSatisfy(\.isLegacy) {
                for path in parsed {
                    guard let first = path.locations(in: document.root).first.flatMap({ document.root.value(at: $0[...]) }) else { return Self.pathMissing }
                    object[path.text] = first
                }
            } else {
                for path in parsed.reversed() {
                    object[path.text] = .array(path.locations(in: document.root).compactMap { document.root.value(at: $0[...]) })
                }
            }
            return .bulk(writer.data(.object(object)))
        }
    }

    /// JSON.MGET: returns the JSON at a path in several documents.
    func jsonMGet(_ call: RedisSampleCall) -> RedisValue {
        let target: RedisSampleJSONPath
        switch path(call[call.count - 1]) {
        case .success(let parsed): target = parsed
        case .failure(let refusal): return refusal.reply
        }
        return .array(call.arguments.dropFirst().dropLast().map { key in
            guard case .success(let document?) = jsonDocument(key, call) else { return .null }
            let matches = target.locations(in: document.root).compactMap { document.root.value(at: $0[...]) }
            if target.isLegacy { return matches.first.map { .bulk(RedisSampleJSONWriter.compact.data($0)) } ?? .null }
            return .bulk(RedisSampleJSONWriter.compact.data(.array(matches)))
        })
    }

    /// JSON.DEL and JSON.FORGET: deletes the values at a path (the root deletes the key) and returns how many went.
    func jsonDel(_ call: RedisSampleCall) -> RedisValue {
        guard call.count <= 3 else { return RedisSampleError.wrongArity(call.text(0)) }
        if case .failure(let refusal) = jsonDocument(call[1], call) { return refusal.reply }
        let target: RedisSampleJSONPath
        switch path(call.count == 3 ? call[2] : nil) {
        case .success(let parsed): target = parsed
        case .failure(let refusal): return refusal.reply
        }
        switch jsonDocument(call[1], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(nil):
            return .integer(0)
        case .success(let document?):
            if target.isRoot {
                deleteKey(call[1], database: call.database)
                return .integer(1)
            }
            let locations = target.locations(in: document.root).sorted(by: Self.deletionOrder)
            var removed = 0
            for location in locations where document.root.remove(at: location[...]) { removed += 1 }
            if removed > 0 { modified(call[1], database: call.database, now: call.now) }
            return .number(removed)
        }
    }

    /// Parents before their children, and later array positions before earlier ones, so removing one match never
    /// moves another.
    private static func deletionOrder(_ a: RedisSampleJSONLocation, _ b: RedisSampleJSONLocation) -> Bool {
        for (left, right) in zip(a, b) where left != right {
            if case .index(let x) = left, case .index(let y) = right { return x > y }
            return false
        }
        return a.count < b.count
    }

    // MARK: Inspecting

    /// JSON.TYPE: names the type of the values at a path.
    func jsonType(_ call: RedisSampleCall) -> RedisValue {
        if case .failure(let refusal) = jsonDocument(call[1], call) { return refusal.reply }
        let target: RedisSampleJSONPath
        switch path(call.count >= 3 ? call[2] : nil) {
        case .success(let parsed): target = parsed
        case .failure(let refusal): return refusal.reply
        }
        let resp3 = call.reply.isRESP3
        switch jsonDocument(call[1], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(nil):
            return resp3 ? .array([.null]) : .null
        case .success(let document?):
            let types = target.locations(in: document.root).compactMap { document.root.value(at: $0[...])?.typeName }
            if target.isLegacy {
                guard let first = types.first else { return resp3 ? .array([.null]) : .null }
                return resp3 ? .array([.bulk(first)]) : .bulk(first)
            }
            let list = RedisValue.array(types.map { .bulk($0) })
            return resp3 ? .array([list]) : list
        }
    }

    /// Runs a measurement over a path's matches: an array of answers (nil for values of the wrong kind) for a
    /// JSONPath, or one answer or an error for a legacy path.
    private func jsonMeasure(_ call: RedisSampleCall, missingKeyLegacy: RedisValue, missingKeyPath: RedisValue,
                             wrongKindLegacy: RedisValue, measure: (RedisSampleJSONValue) -> RedisValue?) -> RedisValue {
        if case .failure(let refusal) = jsonDocument(call[1], call) { return refusal.reply }
        let target: RedisSampleJSONPath
        switch path(call.count >= 3 ? call[2] : nil) {
        case .success(let parsed): target = parsed
        case .failure(let refusal): return refusal.reply
        }
        switch jsonDocument(call[1], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(nil):
            return target.isLegacy ? missingKeyLegacy : missingKeyPath
        case .success(let document?):
            let values = target.locations(in: document.root).compactMap { document.root.value(at: $0[...]) }
            if target.isLegacy {
                guard let first = values.first, let answer = measure(first) else { return wrongKindLegacy }
                return answer
            }
            return .array(values.map { measure($0) ?? .null })
        }
    }

    /// JSON.OBJKEYS: returns the member names of the objects at a path.
    func jsonObjectKeys(_ call: RedisSampleCall) -> RedisValue {
        jsonMeasure(call, missingKeyLegacy: .null,
                    missingKeyPath: RedisSampleError.reply("ERR could not perform this operation on a key that doesn't exist"),
                    wrongKindLegacy: RedisSampleError.reply("ERR Path does not exist or not an object")) { value in
            guard case .object(let object) = value else { return nil }
            return .array(object.keys.map { .bulk($0) })
        }
    }

    /// JSON.OBJLEN: returns how many members the objects at a path have.
    func jsonObjectLength(_ call: RedisSampleCall) -> RedisValue {
        jsonMeasure(call, missingKeyLegacy: .null, missingKeyPath: RedisSampleError.reply("ERR Path does not exist or not an object"),
                    wrongKindLegacy: RedisSampleError.reply("WRONGTYPE wrong type of path value - expected object")) { value in
            guard case .object(let object) = value else { return nil }
            return .number(object.count)
        }
    }

    /// JSON.ARRLEN: returns the lengths of the arrays at a path.
    func jsonArrayLength(_ call: RedisSampleCall) -> RedisValue {
        jsonMeasure(call, missingKeyLegacy: .null, missingKeyPath: .null,
                    wrongKindLegacy: RedisSampleError.reply("ERR Path does not exist or not an array")) { value in
            guard case .array(let elements) = value else { return nil }
            return .number(elements.count)
        }
    }

    /// JSON.STRLEN: returns the lengths of the strings at a path.
    func jsonStringLength(_ call: RedisSampleCall) -> RedisValue {
        jsonMeasure(call, missingKeyLegacy: .null, missingKeyPath: .null,
                    wrongKindLegacy: RedisSampleError.reply("WRONGTYPE wrong type of path value - expected string")) { value in
            guard case .string(let text) = value else { return nil }
            return .number(text.utf8.count)
        }
    }

    /// JSON.DEBUG MEMORY: how many bytes the values at a path take.
    func jsonDebugMemory(_ call: RedisSampleCall) -> RedisValue {
        if case .failure(let refusal) = jsonDocument(call[2], call) { return refusal.reply }
        let target: RedisSampleJSONPath
        switch path(call.count >= 4 ? call[3] : nil) {
        case .success(let parsed): target = parsed
        case .failure(let refusal): return refusal.reply
        }
        switch jsonDocument(call[2], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(nil):
            return target.isLegacy ? .integer(0) : .array([])
        case .success(let document?):
            let values = target.locations(in: document.root).compactMap { document.root.value(at: $0[...]) }
            if target.isLegacy {
                guard let first = values.first else { return Self.pathMissing }
                return .number(first.debugMemory)
            }
            return .array(values.map { .number($0.debugMemory) })
        }
    }

    /// JSON.DEBUG HELP: lists the subcommands.
    func jsonDebugHelp(_ call: RedisSampleCall) -> RedisValue {
        .array([
            .bulk("MEMORY <key> [path] - tells how many bytes the values at a path take"),
            .bulk("HELP - lists these subcommands"),
        ])
    }

    // MARK: Changing

    /// JSON.ARRAPPEND: adds values to the end of the arrays at a path.
    func jsonArrayAppend(_ call: RedisSampleCall) -> RedisValue {
        if case .failure(let refusal) = jsonDocument(call[1], call) { return refusal.reply }
        let target: RedisSampleJSONPath
        switch path(call[2]) {
        case .success(let parsed): target = parsed
        case .failure(let refusal): return refusal.reply
        }
        var values: [RedisSampleJSONValue] = []
        for argument in call.arguments.dropFirst(3) {
            switch parseJSON(argument) {
            case .success(let value): values.append(value)
            case .failure(let refusal): return refusal.reply
            }
        }
        switch jsonDocument(call[1], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(nil):
            return RedisSampleError.reply("ERR could not perform this operation on a key that doesn't exist")
        case .success(let document?):
            let locations = target.locations(in: document.root)
            var results: [RedisValue] = []
            var changed = false
            for location in (target.isLegacy ? Array(locations.prefix(1)) : locations) {
                var length: Int?
                document.root.update(at: location[...]) { value in
                    guard case .array(var elements) = value else { return }
                    value = .null
                    elements.append(contentsOf: values)
                    length = elements.count
                    value = .array(elements)
                }
                if length != nil { changed = true }
                results.append(length.map { .number($0) } ?? .null)
            }
            if changed { modified(call[1], database: call.database, now: call.now) }
            if target.isLegacy {
                guard case .integer(let length)? = results.first else { return RedisSampleError.reply("ERR Path does not exist or not an array") }
                return .integer(length)
            }
            return .array(results)
        }
    }

    /// JSON.NUMINCRBY: adds a number to the numbers at a path.
    func jsonNumberIncrement(_ call: RedisSampleCall) -> RedisValue {
        if case .failure(let refusal) = jsonDocument(call[1], call) { return refusal.reply }
        let target: RedisSampleJSONPath
        switch path(call[2]) {
        case .success(let parsed): target = parsed
        case .failure(let refusal): return refusal.reply
        }
        let increment: RedisSampleJSONValue
        switch parseJSON(call[3], prefix: "ERR ") {
        case .success(let value):
            guard value.isNumber else { return RedisSampleError.reply("ERR expected value at line 1 column 1") }
            increment = value
        case .failure(let refusal):
            return refusal.reply
        }
        switch jsonDocument(call[1], call) {
        case .failure(let refusal):
            return refusal.reply
        case .success(nil):
            return RedisSampleError.reply("ERR could not perform this operation on a key that doesn't exist")
        case .success(let document?):
            let locations = target.locations(in: document.root)
            var results: [RedisSampleJSONValue] = []
            var overflow = false
            for location in (target.isLegacy ? Array(locations.prefix(1)) : locations) {
                guard let current = document.root.value(at: location[...]), current.isNumber else {
                    results.append(.null)
                    continue
                }
                guard let sum = Self.add(current, increment) else {
                    overflow = true
                    break
                }
                document.root.update(at: location[...]) { $0 = sum }
                results.append(sum)
            }
            if overflow { return RedisSampleError.reply("ERR numeric overflow") }
            if results.contains(where: { $0 != .null }) { modified(call[1], database: call.database, now: call.now) }
            if call.reply.isRESP3 {
                return .array(results.map { value in
                    switch value {
                    case .integer(let number): .integer(number)
                    case .unsigned(let number): .bigNumber(String(number))
                    case .float(let number): .double(number)
                    default: .null
                    }
                })
            }
            if target.isLegacy {
                guard let first = results.first, first != .null else {
                    return RedisSampleError.reply("ERR Path does not exist or does not contains a number")
                }
                return .bulk(RedisSampleJSONWriter.compact.data(first))
            }
            return .bulk(RedisSampleJSONWriter.compact.data(.array(results)))
        }
    }

    /// Adds JSON numbers: integers stay integers (nil when the sum overflows), anything with a float is a float.
    private static func add(_ a: RedisSampleJSONValue, _ b: RedisSampleJSONValue) -> RedisSampleJSONValue? {
        if case .integer(let x) = a, case .integer(let y) = b {
            let (sum, overflow) = x.addingReportingOverflow(y)
            return overflow ? nil : .integer(sum)
        }
        guard let x = a.doubleValue, let y = b.doubleValue else { return nil }
        let sum = x + y
        return sum.isFinite ? .float(sum) : nil
    }
}
