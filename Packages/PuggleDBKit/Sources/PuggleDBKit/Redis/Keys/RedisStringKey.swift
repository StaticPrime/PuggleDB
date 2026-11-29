import Foundation

/// A string value, or the start of one, and its whole length.
public struct RedisStringValue: Hashable, Sendable {
    /// The bytes read: all of them, or the first `RedisStringKey.previewLength` of a longer value.
    public var bytes: Data
    /// The value’s length in bytes.
    public var length: Int

    public init(bytes: Data, length: Int) {
        self.bytes = bytes
        self.length = length
    }

    /// Whether `bytes` is the whole value.
    public var isComplete: Bool { bytes.count >= length }
}

/// Reads and changes a string key. A big value is previewed by its first 5,000 bytes; all of it can be loaded, or
/// read in chunks straight to a file.
public struct RedisStringKey: Sendable {
    /// Bytes a preview reads.
    public static let previewLength = 5_000
    /// Bytes each `GETRANGE` reads when a value is read in chunks.
    public static let chunkLength = 1 << 20

    /// The string’s name.
    public let key: RedisKey
    let access: RedisKeyAccess

    public init(session: any RedisSession, database: Int, key: RedisKey) {
        self.key = key
        access = RedisKeyAccess(session: session, database: database, key: key, type: .string)
    }

    /// The value’s first `length` bytes (`GETRANGE key 0 4999` unless asked for more) and its whole length (`STRLEN`),
    /// in one pipeline.
    public func preview(length: Int = RedisStringKey.previewLength) async throws -> RedisStringValue {
        let replies = try await access.pipeline([access.command("TYPE"), access.command("GETRANGE", 0, RedisArgument(max(length, 1) - 1)),
                                                 access.command("STRLEN")])
        guard replies.count == 3 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "STRLEN")) }
        try await access.expectType(replies[0])
        let bytes = RedisKeyReplies.bytes(try await access.checked(replies[1]))
        let total = Int(try await access.checked(replies[2]).int ?? 0)
        return RedisStringValue(bytes: bytes, length: total)
    }

    /// The whole value (`GET`), however long; `read(chunk:)` keeps a big one out of memory.
    public func value() async throws -> Data {
        let reply = try await access.send(access.command("GET"))
        guard let bytes = reply.data else { throw RedisKeyError.keyNotFound(key) }
        return bytes
    }

    /// The value’s length in bytes (`STRLEN`).
    public func length() async throws -> Int {
        let replies = try await access.pipeline([access.command("TYPE"), access.command("STRLEN")])
        guard replies.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "STRLEN")) }
        try await access.expectType(replies[0])
        return Int(try await access.checked(replies[1]).int ?? 0)
    }

    /// Reads the value in chunks of `chunkLength` bytes (`GETRANGE`), handing each to `chunk` as it comes, so saving a
    /// big value to a file never holds all of it. Reads as many bytes as the value had when it started (`STRLEN`), or
    /// fewer when it gets shorter meanwhile, and returns how many it read. Cancelling the task stops it between two
    /// chunks.
    @discardableResult
    public func read(chunkLength: Int = RedisStringKey.chunkLength, chunk: @Sendable (Data) async throws -> Void) async throws -> Int {
        let total = try await length()
        let step = max(chunkLength, 1)
        var offset = 0
        while offset < total {
            try Task.checkCancellation()
            let requested = min(step, total - offset)
            let reply = try await access.send(access.command("GETRANGE", RedisArgument(offset), RedisArgument(offset + requested - 1)))
            let bytes = RedisKeyReplies.bytes(reply)
            if bytes.isEmpty { break }
            try await chunk(bytes)
            offset += bytes.count
            if bytes.count < requested { break }
        }
        return offset
    }

    /// Replaces the value, keeping the key’s time to live: `SET … XX KEEPTTL` on Redis 6.0 and later; before that the
    /// time to live is read (`PTTL`) and given back (`PEXPIRE`) in the pipeline that sets the value. `XX` makes it
    /// refuse rather than bring back a key deleted meanwhile, and a key that holds another type now is left alone
    /// (`RedisKeyError.typeChanged`).
    public func set(_ value: Data) async throws {
        try access.requireWritable()
        if access.capabilities.keepTTL {
            try await access.expectType(try await access.send(access.command("TYPE")))
            let reply = try await access.send(access.command("SET", RedisArgument(value), "XX", "KEEPTTL"))
            if reply.isNull { throw RedisKeyError.keyNotFound(key) }
            return
        }
        let before = try await access.pipeline([access.command("TYPE"), access.command("PTTL")])
        guard before.count == 2 else { throw DatabaseError.invalidReply(InvalidReplyError(field: "PTTL")) }
        try await access.expectType(before[0])
        let ttl = try await access.checked(before[1]).int ?? -1
        var commands = [access.command("SET", RedisArgument(value), "XX")]
        if ttl > 0 { commands.append(access.command("PEXPIRE", RedisArgument(ttl))) }
        let replies = try await access.pipeline(commands)
        let reply = try await access.checked(replies.first ?? .null)
        if reply.isNull { throw RedisKeyError.keyNotFound(key) }
    }
}
