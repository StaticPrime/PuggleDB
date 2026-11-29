import Foundation

// MARK: Replies

/// Reading the replies of stream and module commands, which come in RESP2 and RESP3 shapes and, for module commands,
/// in shapes that changed from one module version to the next.
enum RedisModuleKeyReply {
    /// A whole number that fits in 64 unsigned bits: an integer reply that isn’t negative, or a string or big number of
    /// digits (RESP2 sends numbers above `Int64.max` as bulk strings, RESP3 as big numbers).
    static func uint64(_ value: RedisValue?) -> UInt64? {
        guard let value else { return nil }
        switch value {
        case .integer(let number): return number >= 0 ? UInt64(number) : nil
        case .bigNumber(let digits): return UInt64(digits)
        case .simple, .bulk, .verbatim: return value.string.flatMap { UInt64($0.trimmingCharacters(in: .whitespaces)) }
        case .double(let number): return number >= 0 && number.rounded() == number && number < 1.8e19 ? UInt64(number) : nil
        default: return nil
        }
    }

    /// A whole number that fits in an `Int`.
    static func int(_ value: RedisValue?) -> Int? {
        value?.int.flatMap { Int(exactly: $0) }
    }

    /// The value, or `DatabaseError.invalidReply` naming what the reply lacked.
    static func required<T>(_ value: T?, _ field: String) throws -> T {
        guard let value else { throw DatabaseError.invalidReply(InvalidReplyError(field: field)) }
        return value
    }

    /// The error a reply that isn’t the shape a command answers with throws.
    static func invalid(_ field: String) -> DatabaseError {
        DatabaseError.invalidReply(InvalidReplyError(field: field))
    }

    /// A number’s text as the server wrote it: a string reply’s own text (RESP2 sends doubles as strings, so nothing is
    /// lost), or a double written the shortest way that reads back exactly.
    static func numberText(_ value: RedisValue) -> String? {
        switch value {
        case .double(let number): RedisArgument.text(number)
        case .integer, .bigNumber, .simple, .bulk, .verbatim: value.string
        default: nil
        }
    }

    /// The value inside one-element arrays, however deeply they nest: JSONPath replies wrap one match in an array, and
    /// RESP3 wraps some of them again.
    static func innermost(_ value: RedisValue) -> RedisValue {
        var current = value
        while let elements = current.elements, elements.count == 1 { current = elements[0] }
        return current
    }

    /// Whether an error is the server not knowing a command: a module it hasn’t loaded, or a command newer than it.
    static func isUnknownCommand(_ error: any Error) -> Bool {
        guard let error = error as? RedisError else { return false }
        return error.message.lowercased().contains("unknown command")
    }
}

// MARK: Writes shared by every kind of key

/// What making a key and editing one have in common for every type here: refusing a name that’s taken, setting the
/// time to live, and finding out whether removing elements removed the key.
enum RedisModuleKeyWrites {
    /// The largest time to live Redis takes, in seconds (2,147,483,647).
    static let maximumTTL = 2_147_483_647

    /// Whether a key exists.
    static func exists(_ key: RedisKey, session: any RedisSession, database: Int) async throws -> Bool {
        let reply = try await session.send(RedisCommand("EXISTS", RedisArgument(key.bytes)), database: database)
        return (reply.int ?? 0) > 0
    }

    /// `EXPIRE key seconds`, for a key just made.
    static func expire(_ key: RedisKey, seconds: Int) -> RedisCommand {
        RedisCommand("EXPIRE", RedisArgument(key.bytes), RedisArgument(seconds))
    }

    /// Why a time to live can’t be used: it must be at least one second and at most 2,147,483,647 (Redis would delete
    /// a key given 0 or less at once).
    static func ttlProblem(_ seconds: Int?) -> String? {
        guard let seconds else { return nil }
        if seconds < 1 { return "A time to live must be at least 1 second." }
        if seconds > maximumTTL { return "A time to live can be at most 2,147,483,647 seconds." }
        return nil
    }

    /// Sets a new key’s time to live, returning the error instead of throwing it, since the key was made either way.
    static func applyTTL(_ seconds: Int?, to key: RedisKey, session: any RedisSession, database: Int) async -> RedisError? {
        guard let seconds else { return nil }
        do {
            let reply = try await session.send(expire(key, seconds: seconds), database: database)
            if reply.int == 0 {
                return RedisError(message: "ERR The key was gone before its time to live could be set.")
            }
            return nil
        } catch let error as RedisError {
            return error
        } catch {
            return RedisError(message: "ERR " + error.localizedDescription)
        }
    }

    /// Runs commands that remove elements, then `EXISTS`, in one round trip: the commands’ replies, and whether the key
    /// is gone (Redis deletes a vector set, an array or a JSON document whose last element goes). An error reply from
    /// any of the commands is thrown.
    static func removing(_ commands: [RedisCommand], key: RedisKey, session: any RedisSession,
                         database: Int) async throws -> (replies: [RedisValue], keyDeleted: Bool) {
        let replies = try await session.pipeline(commands + [RedisCommand("EXISTS", RedisArgument(key.bytes))], database: database)
        guard replies.count == commands.count + 1 else { throw RedisModuleKeyReply.invalid("replies") }
        for reply in replies { if let error = reply.error { throw error } }
        return (Array(replies.dropLast()), replies.last?.int == 0)
    }
}
