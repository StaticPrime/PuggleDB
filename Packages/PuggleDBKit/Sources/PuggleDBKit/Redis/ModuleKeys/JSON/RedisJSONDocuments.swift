import Foundation

/// Reading and editing JSON keys in one logical database. Paths are written in the server’s syntax (`syntax`), and
/// replies are read whichever protocol and path syntax produced them. Big documents load one level at a time: a
/// container whose `JSON.DEBUG MEMORY` is over 1,024 bytes, or that has over 200 members or items, comes back as its
/// children (type, length, and the value of scalars), and each child container loads when it’s expanded. Numbers keep
/// the exact text the server wrote. A server without JSON throws `RedisJSONDocumentError.unavailable`.
public struct RedisJSONDocuments: Sendable {
    /// Above this many bytes (`JSON.DEBUG MEMORY`) a container loads one level at a time.
    public static let lazyLoadingSize = 1024
    /// Above this many members or items a container loads one level at a time.
    public static let lazyLoadingLength = 200

    /// The session commands go through.
    public let session: any RedisSession
    /// The logical database the keys are in.
    public let database: Int
    /// How paths are written: JSONPath on JSON 2.0 and later, legacy paths before (or when the version isn’t known).
    public let syntax: RedisJSONPathSyntax

    /// Works with JSON keys in `database`, through `session`, writing paths in `syntax` (by default the one the server
    /// reads: `RedisJSONPathSyntax(server:)`).
    public init(session: any RedisSession, database: Int, syntax: RedisJSONPathSyntax? = nil) {
        self.session = session
        self.database = database
        self.syntax = syntax ?? RedisJSONPathSyntax(server: session.server)
    }

    // MARK: Reading

    /// The type of the value at a path (`JSON.TYPE`); nil when the key or the path doesn’t exist.
    public func type(of key: RedisKey, at path: RedisJSONPath = .root) async throws -> RedisJSONDocumentType? {
        Self.type(from: try await send(command("JSON.TYPE", key, path)))
    }

    /// The whole value at a path (`JSON.GET`); nil when the key or the path doesn’t exist.
    public func value(of key: RedisKey, at path: RedisJSONPath = .root) async throws -> RedisJSONDocumentValue? {
        do {
            return try value(from: try await send(command("JSON.GET", key, path)))
        } catch let error as RedisError where syntax == .legacy && error.message.lowercased().contains("does not exist") {
            return nil
        }
    }

    /// The whole document as the server writes it (`JSON.GET key`), for copying or saving to a file; nil when the key
    /// doesn’t exist.
    public func documentText(of key: RedisKey) async throws -> String? {
        let reply = try await send(RedisCommand("JSON.GET", RedisArgument(key.bytes)))
        return reply.data.map { String(decoding: $0, as: UTF8.self) }
    }

    /// How many bytes the value at a path takes (`JSON.DEBUG MEMORY`); nil when the key or path doesn’t exist.
    public func memorySize(of key: RedisKey, at path: RedisJSONPath = .root) async throws -> Int? {
        let reply = try await send(RedisCommand("JSON.DEBUG", "MEMORY", RedisArgument(key.bytes), RedisArgument(path.text(syntax))))
        return Self.length(from: reply)
    }

    /// The length of the value at a path: members of an object (`JSON.OBJLEN`), items of an array (`JSON.ARRLEN`),
    /// characters of a string (`JSON.STRLEN`); nil for other values, and when nothing is there.
    public func length(of key: RedisKey, at path: RedisJSONPath = .root) async throws -> Int? {
        switch try await type(of: key, at: path) {
        case .object: Self.length(from: try await send(command("JSON.OBJLEN", key, path)))
        case .array: Self.length(from: try await send(command("JSON.ARRLEN", key, path)))
        case .string: Self.length(from: try await send(command("JSON.STRLEN", key, path)))
        default: nil
        }
    }

    /// Opens the value at a path: the whole of it when it’s a scalar, when `loadWhole` asks, or when it’s a container
    /// of at most `wholeUpToBytes` bytes and `wholeUpToLength` members or items; otherwise its first level. Its type,
    /// size and length come in one round trip; the value in one more (a level in two more). A server that refuses
    /// `JSON.DEBUG MEMORY` (an ACL, or the command renamed away) is judged by length alone.
    public func content(of key: RedisKey, at path: RedisJSONPath = .root, loadWhole: Bool = false, wholeUpToBytes: Int = RedisJSONDocuments.lazyLoadingSize,
                        wholeUpToLength: Int = RedisJSONDocuments.lazyLoadingLength) async throws -> RedisJSONDocumentContent {
        let replies = try await session.pipeline([
            command("JSON.TYPE", key, path),
            RedisCommand("JSON.DEBUG", "MEMORY", RedisArgument(key.bytes), RedisArgument(path.text(syntax))),
            command("JSON.OBJLEN", key, path),
            command("JSON.ARRLEN", key, path),
        ], database: database)
        guard replies.count == 4 else { throw RedisModuleKeyReply.invalid("replies") }
        if let error = replies[0].error { throw RedisModuleKeyReply.isUnknownCommand(error) ? RedisJSONDocumentError.unavailable : error }
        guard let type = Self.type(from: replies[0]) else { throw RedisJSONDocumentError.notFound(path) }
        if type.isContainer, !loadWhole {
            let size = replies[1].error == nil ? Self.length(from: replies[1]) : nil
            let length = Self.length(from: type == .object ? replies[2] : replies[3])
            if (size ?? 0) > wholeUpToBytes || (length ?? 0) > wholeUpToLength {
                return .level(try await level(of: key, at: path, type: type, childCount: length))
            }
        }
        guard let value = try await value(of: key, at: path) else { throw RedisJSONDocumentError.notFound(path) }
        return .whole(value)
    }

    /// One level of the container at a path: its members or items (all of them, or those in `range`), each with its
    /// type, its length and, for a scalar, its value. Three round trips: the container, its children’s types, then
    /// their lengths and values.
    public func level(of key: RedisKey, at path: RedisJSONPath = .root, range: Range<Int>? = nil) async throws -> RedisJSONDocumentLevel {
        let replies = try await pipeline([command("JSON.TYPE", key, path)])
        if let error = replies[0].error { throw error }
        guard let type = Self.type(from: replies[0]) else { throw RedisJSONDocumentError.notFound(path) }
        guard type.isContainer else { throw RedisJSONDocumentError.wrongType(path, expected: .object) }
        return try await level(of: key, at: path, type: type, childCount: nil, range: range)
    }

    private func level(of key: RedisKey, at path: RedisJSONPath, type: RedisJSONDocumentType, childCount: Int?,
                       range: Range<Int>? = nil) async throws -> RedisJSONDocumentLevel {
        var paths: [RedisJSONPath]
        if type == .object {
            let names = try Self.memberNames(from: try await send(command("JSON.OBJKEYS", key, path)), syntax: syntax)
            paths = names.map { path.appending(member: $0) }
        } else {
            var count = childCount
            if count == nil { count = Self.length(from: try await send(command("JSON.ARRLEN", key, path))) }
            paths = (0..<max(0, count ?? 0)).map { path.appending(index: $0) }
        }
        let total = paths.count
        if let range { paths = Array(paths[max(0, min(range.lowerBound, total))..<max(0, min(range.upperBound, total))]) }
        guard !paths.isEmpty else { return RedisJSONDocumentLevel(path: path, type: type, childCount: total, children: []) }

        let types = try await pipeline(paths.map { command("JSON.TYPE", key, $0) }).map(Self.type(from:))
        var commands: [RedisCommand] = []
        var plan: [(lengthAt: Int?, valueAt: Int?)] = []
        for (childPath, childType) in zip(paths, types) {
            var step: (lengthAt: Int?, valueAt: Int?) = (nil, nil)
            switch childType {
            case .object?: step.lengthAt = commands.count; commands.append(command("JSON.OBJLEN", key, childPath))
            case .array?: step.lengthAt = commands.count; commands.append(command("JSON.ARRLEN", key, childPath))
            case .string?:
                step.lengthAt = commands.count; commands.append(command("JSON.STRLEN", key, childPath))
                step.valueAt = commands.count; commands.append(command("JSON.GET", key, childPath))
            case .some: step.valueAt = commands.count; commands.append(command("JSON.GET", key, childPath))
            case nil: break
            }
            plan.append(step)
        }
        let answers = commands.isEmpty ? [] : try await pipeline(commands)
        var children: [RedisJSONDocumentChild] = []
        for (offset, childPath) in paths.enumerated() {
            // A child changed elsewhere between the round trips is left out rather than shown wrongly.
            guard let childType = types[offset] else { continue }
            let step = plan[offset]
            let length = step.lengthAt.flatMap { Self.length(from: answers[$0]) }
            var value: RedisJSONDocumentValue?
            if let at = step.valueAt, answers[at].error == nil { value = try self.value(from: answers[at]) }
            children.append(RedisJSONDocumentChild(path: childPath, type: childType, length: length, value: value))
        }
        return RedisJSONDocumentLevel(path: path, type: type, childCount: total, children: children)
    }

    // MARK: Editing

    /// Writes a value at a path (`JSON.SET`), making or replacing it, or only when `condition` allows. False when
    /// nothing was written: the condition didn’t hold, or (with JSONPath) the path’s parent doesn’t exist. A member is
    /// added to an object at `path.appending(member: name)`.
    @discardableResult
    public func set(_ value: RedisJSONDocumentValue, at path: RedisJSONPath = .root, in key: RedisKey,
                    condition: RedisJSONDocumentCondition = .always) async throws -> Bool {
        var arguments: [RedisArgument] = [RedisArgument(key.bytes), RedisArgument(path.text(syntax)), RedisArgument(value.text)]
        switch condition {
        case .always: break
        case .ifMissing: arguments.append("NX")
        case .ifExisting: arguments.append("XX")
        }
        return !(try await send(RedisCommand("JSON.SET", arguments: arguments))).isNull
    }

    /// Writes JSON text at a path, after checking it’s JSON (`RedisJSONDocumentError.invalidJSON` says where it isn’t).
    @discardableResult
    public func set(json text: String, at path: RedisJSONPath = .root, in key: RedisKey,
                    condition: RedisJSONDocumentCondition = .always) async throws -> Bool {
        try await set(try RedisJSONDocumentValue(parsing: text), at: path, in: key, condition: condition)
    }

    /// Deletes the value at a path (`JSON.DEL`), then checks whether the key still exists, in one round trip. Deleting
    /// at the root deletes the key.
    @discardableResult
    public func delete(at path: RedisJSONPath, in key: RedisKey) async throws -> RedisJSONDocumentRemoval {
        do {
            let result = try await RedisModuleKeyWrites.removing([command("JSON.DEL", key, path)], key: key, session: session, database: database)
            return RedisJSONDocumentRemoval(removed: RedisModuleKeyReply.int(result.replies[0]) ?? 0, keyDeleted: result.keyDeleted)
        } catch where RedisModuleKeyReply.isUnknownCommand(error) {
            throw RedisJSONDocumentError.unavailable
        }
    }

    /// Adds values to the end of the array at a path (`JSON.ARRAPPEND`) and returns its new length.
    @discardableResult
    public func append(_ values: [RedisJSONDocumentValue], toArrayAt path: RedisJSONPath, in key: RedisKey) async throws -> Int {
        guard !values.isEmpty else { return try await length(of: key, at: path) ?? 0 }
        let reply = try await send(RedisCommand("JSON.ARRAPPEND", arguments: [RedisArgument(key.bytes), RedisArgument(path.text(syntax))] + values.map { RedisArgument($0.text) }))
        guard let length = Self.length(from: reply) else { throw RedisJSONDocumentError.wrongType(path, expected: .array) }
        return length
    }

    /// Inserts values into the array at a path before `index` (`JSON.ARRINSERT`; a negative index counts from the end)
    /// and returns its new length.
    @discardableResult
    public func insert(_ values: [RedisJSONDocumentValue], intoArrayAt path: RedisJSONPath, before index: Int, in key: RedisKey) async throws -> Int {
        guard !values.isEmpty else { return try await length(of: key, at: path) ?? 0 }
        let arguments = [RedisArgument(key.bytes), RedisArgument(path.text(syntax)), RedisArgument(index)] + values.map { RedisArgument($0.text) }
        guard let length = Self.length(from: try await send(RedisCommand("JSON.ARRINSERT", arguments: arguments))) else {
            throw RedisJSONDocumentError.wrongType(path, expected: .array)
        }
        return length
    }

    /// Adds to the number at a path (`JSON.NUMINCRBY`) and returns the new number. `amount` is a JSON number’s text.
    @discardableResult
    public func incrementNumber(at path: RedisJSONPath, in key: RedisKey, by amount: String) async throws -> RedisJSONDocumentValue {
        guard case .number(let text)? = try? RedisJSONDocumentValue(parsing: amount.trimmingCharacters(in: .whitespaces)) else {
            throw RedisJSONDocumentError.invalidNumber(amount)
        }
        let reply = try await send(RedisCommand("JSON.NUMINCRBY", RedisArgument(key.bytes), RedisArgument(path.text(syntax)), RedisArgument(text)))
        if let data = reply.data {
            let value = try value(from: .bulk(data))
            guard let value, value.type == .integer || value.type == .number else { throw RedisJSONDocumentError.wrongType(path, expected: .number) }
            return value
        }
        let inner = RedisModuleKeyReply.innermost(reply)
        guard !inner.isNull, inner.elements == nil, let number = RedisModuleKeyReply.numberText(inner) else {
            throw RedisJSONDocumentError.wrongType(path, expected: .number)
        }
        return .number(number)
    }

    /// Makes a JSON key holding `value` (`JSON.SET key $ value NX`, `.` on JSON 1), refusing a name that’s taken
    /// (`EXISTS` first, and `NX` against a key made in between), then sets the time to live (`EXPIRE`). A failed `EXPIRE`
    /// is reported in the result, since the key was made either way.
    public func create(_ key: RedisKey, value: RedisJSONDocumentValue, ttl: Int? = nil) async throws -> RedisJSONDocumentCreation {
        if let problem = RedisModuleKeyWrites.ttlProblem(ttl) { throw RedisJSONDocumentError.invalidTTL(problem) }
        if try await RedisModuleKeyWrites.exists(key, session: session, database: database) { throw RedisJSONDocumentError.keyExists(key) }
        guard try await set(value, at: .root, in: key, condition: .ifMissing) else { throw RedisJSONDocumentError.keyExists(key) }
        return RedisJSONDocumentCreation(expiryError: await RedisModuleKeyWrites.applyTTL(ttl, to: key, session: session, database: database))
    }

    /// Makes a JSON key from JSON text, after checking it’s JSON.
    public func create(_ key: RedisKey, json text: String, ttl: Int? = nil) async throws -> RedisJSONDocumentCreation {
        try await create(key, value: try RedisJSONDocumentValue(parsing: text), ttl: ttl)
    }

    // MARK: Replies

    /// A `JSON.TYPE` reply: a type name, in as many arrays as the protocol and path syntax wrap it in; nil for null or
    /// an empty array (nothing there).
    static func type(from reply: RedisValue) -> RedisJSONDocumentType? {
        RedisModuleKeyReply.innermost(reply).string.flatMap(RedisJSONDocumentType.init(rawValue:))
    }

    /// A length reply (`JSON.OBJLEN`, `JSON.ARRLEN`, `JSON.STRLEN`, `JSON.DEBUG MEMORY`, `JSON.ARRAPPEND`…): a number,
    /// perhaps in an array; nil for null (nothing there, or a value of another type) and errors.
    static func length(from reply: RedisValue) -> Int? {
        let inner = RedisModuleKeyReply.innermost(reply)
        guard inner.elements == nil else { return nil }
        return RedisModuleKeyReply.int(inner)
    }

    /// A `JSON.OBJKEYS` reply: the names, in an array of one array with JSONPath, or bare with a legacy path.
    static func memberNames(from reply: RedisValue, syntax: RedisJSONPathSyntax) throws -> [String] {
        var list = reply
        if syntax == .jsonPath {
            guard let matches = reply.elements else { return [] }
            guard let first = matches.first else { return [] }
            list = first
        }
        if list.isNull { return [] }
        guard let names = list.elements else { throw RedisModuleKeyReply.invalid("member names") }
        return try names.map { name in String(decoding: try RedisModuleKeyReply.required(name.data, "member name"), as: UTF8.self) }
    }

    /// A `JSON.GET` reply at one path: with JSONPath, an array of the matches, of which the first is the value; with a
    /// legacy path, the value. Nil when nothing is there.
    func value(from reply: RedisValue) throws -> RedisJSONDocumentValue? {
        guard let data = reply.data else { return nil }
        let parsed: RedisJSONDocumentValue
        do {
            parsed = try RedisJSONDocumentValue(parsing: data)
        } catch {
            throw RedisModuleKeyReply.invalid("JSON value")
        }
        guard syntax == .jsonPath else { return parsed }
        guard case .array(let matches) = parsed else { throw RedisModuleKeyReply.invalid("JSONPath matches") }
        return matches.first
    }

    // MARK: Sending

    private func command(_ name: String, _ key: RedisKey, _ path: RedisJSONPath) -> RedisCommand {
        RedisCommand(name, RedisArgument(key.bytes), RedisArgument(path.text(syntax)))
    }

    /// Sends a command, turning “unknown command” into `RedisJSONDocumentError.unavailable`.
    private func send(_ command: RedisCommand) async throws -> RedisValue {
        do {
            return try await session.send(command, database: database)
        } catch where RedisModuleKeyReply.isUnknownCommand(error) {
            throw RedisJSONDocumentError.unavailable
        }
    }

    /// Sends commands in one round trip, turning “unknown command” in any reply into
    /// `RedisJSONDocumentError.unavailable`; other error replies come back as values.
    private func pipeline(_ commands: [RedisCommand]) async throws -> [RedisValue] {
        let replies = try await session.pipeline(commands, database: database)
        guard replies.count == commands.count else { throw RedisModuleKeyReply.invalid("replies") }
        if replies.contains(where: { $0.error.map(RedisModuleKeyReply.isUnknownCommand) ?? false }) { throw RedisJSONDocumentError.unavailable }
        return replies
    }
}
