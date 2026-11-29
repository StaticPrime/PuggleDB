import Foundation

/// Why reading or changing a key didn’t work, when it’s about the key rather than the connection: it’s gone, it holds
/// another type now, a name is taken. Errors from the server that aren’t about the key (an ACL refusal, `NOPERM`) come
/// as `RedisError` with the server’s text, and a read-only connection’s refusal as `DatabaseError.readOnly`.
public enum RedisKeyError: Error, Hashable, Sendable, LocalizedError {
    /// The key isn’t there any more: it expired, or something deleted or renamed it.
    case keyNotFound(RedisKey)
    /// The key holds another type of value than the one being read or changed (`WRONGTYPE`); `actual` is what it
    /// holds now, when that could be found out.
    case typeChanged(RedisKey, expected: RedisKeyType, actual: RedisKeyType?)
    /// A key with this name exists already, so it can’t be created, or renamed or copied to.
    case nameInUse(RedisKey)
    /// In a cluster, a rename needs both names in one hash slot, and these aren’t.
    case differentSlots(RedisKey, RedisKey)
    /// The server is older than something needs: “Removing several elements at once” needs 6.2.
    case needsVersion(feature: String, version: RedisVersion)
    /// Something given can’t be sent: an empty list of members, a time to live out of range, a score that isn’t a
    /// number. The message says what and why.
    case invalidInput(String)
    /// The list has no element at this index any more.
    case indexOutOfRange(RedisKey, index: Int)
    /// The hash has no such field any more.
    case fieldNotFound(RedisKey, field: Data)
    /// The sorted set has no such member any more.
    case memberNotFound(RedisKey, member: Data)

    /// The error as a sentence, with advice where there is some.
    public var errorDescription: String? {
        switch self {
        case .keyNotFound(let key):
            "The key “\(Self.shown(key))” no longer exists. It may have expired, or been deleted or renamed. Refresh the key list to see what’s there now."
        case .typeChanged(let key, let expected, let actual):
            if let actual, actual != RedisKeyType.none {
                "The key “\(Self.shown(key))” holds a \(actual.displayName) now, not a \(expected.displayName). Something changed it since it was opened; open it again to see what it holds."
            } else {
                "The key “\(Self.shown(key))” no longer holds a \(expected.displayName). Something changed it since it was opened; refresh the key list to see what’s there now."
            }
        case .nameInUse(let key):
            "A key named “\(Self.shown(key))” already exists. Choose another name."
        case .differentSlots(let key, let other):
            "In a cluster, a key can only be renamed to a name in the same hash slot, and “\(Self.shown(key))” is in slot \(RedisSlots.slot(for: key.bytes)) while “\(Self.shown(other))” is in slot \(RedisSlots.slot(for: other.bytes)). Names that share the part in braces share a slot, like {user:1}:profile and {user:1}:settings."
        case .needsVersion(let feature, let version):
            "\(feature) needs Redis \(version.major).\(version.minor) or later."
        case .invalidInput(let message):
            message
        case .indexOutOfRange(let key, let index):
            "The list “\(Self.shown(key))” has no element at index \(index) any more. Refresh it to see its elements now."
        case .fieldNotFound(let key, let field):
            "The hash “\(Self.shown(key))” has no field “\(Self.shown(RedisKey(field)))” any more. Refresh it to see its fields now."
        case .memberNotFound(let key, let member):
            "The sorted set “\(Self.shown(key))” has no member “\(Self.shown(RedisKey(member)))” any more. Refresh it to see its members now."
        }
    }

    /// A name as messages show it: its text, with the middle of a very long one left out.
    static func shown(_ key: RedisKey) -> String {
        let text = key.text
        guard text.count > 80 else { return text }
        return String(text.prefix(50)) + "…" + String(text.suffix(25))
    }
}
