import Foundation

/// A key's name, as bytes: key names needn't be UTF-8, and are always sent back exactly as they came.
public struct RedisKey: Hashable, Sendable, Comparable, CustomStringConvertible {
    public var bytes: Data

    public init(_ bytes: Data) { self.bytes = bytes }
    public init(_ name: String) { bytes = Data(name.utf8) }

    /// The name as text, with bytes that aren't UTF-8 written `\xHH` (and a backslash as `\\`), so every key has a
    /// distinct, readable name.
    public var text: String {
        if let text = String(data: bytes, encoding: .utf8), !text.contains("\\") { return text }
        var result = ""
        var index = bytes.startIndex
        while index < bytes.endIndex {
            // Copies the longest run that is valid UTF-8, escaping the bytes in between.
            var end = index
            var run = ""
            while end < bytes.endIndex {
                let length = Self.utf8Length(bytes[end])
                guard length > 0, end + length <= bytes.endIndex,
                      let scalar = String(data: bytes[end..<(end + length)], encoding: .utf8) else { break }
                run += scalar
                end += length
            }
            result += run.replacingOccurrences(of: "\\", with: "\\\\")
            if end < bytes.endIndex {
                result += String(format: "\\x%02x", bytes[end])
                index = end + 1
            } else {
                index = end
            }
        }
        return result
    }

    /// Every byte in hex, lowercase ("75736572").
    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }

    /// The name as a format asks for it.
    public func display(_ format: RedisKeyNameFormat) -> String {
        format == .hex ? hex : text
    }

    public var description: String { text }

    /// Byte order, as Redis sorts.
    public static func < (lhs: RedisKey, rhs: RedisKey) -> Bool {
        lhs.bytes.lexicographicallyPrecedes(rhs.bytes)
    }

    private static func utf8Length(_ first: UInt8) -> Int {
        switch first {
        case 0x00...0x7F: 1
        case 0xC2...0xDF: 2
        case 0xE0...0xEF: 3
        case 0xF0...0xF4: 4
        default: 0
        }
    }
}

/// A key's type, as `TYPE` names it: Redis's own types, and the types modules add (`ReJSON-RL`, `TSDB-TYPE`…).
public struct RedisKeyType: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public static let string = RedisKeyType(rawValue: "string")
    public static let hash = RedisKeyType(rawValue: "hash")
    public static let list = RedisKeyType(rawValue: "list")
    public static let set = RedisKeyType(rawValue: "set")
    public static let sortedSet = RedisKeyType(rawValue: "zset")
    public static let stream = RedisKeyType(rawValue: "stream")
    public static let json = RedisKeyType(rawValue: "ReJSON-RL")
    public static let timeSeries = RedisKeyType(rawValue: "TSDB-TYPE")
    public static let bloomFilter = RedisKeyType(rawValue: "MBbloom--")
    public static let cuckooFilter = RedisKeyType(rawValue: "MBbloomCF")
    public static let countMinSketch = RedisKeyType(rawValue: "CMSk-TYPE")
    public static let topK = RedisKeyType(rawValue: "TopK-TYPE")
    public static let tDigest = RedisKeyType(rawValue: "TDIS-TYPE")
    public static let vectorSet = RedisKeyType(rawValue: "vectorset")
    public static let graph = RedisKeyType(rawValue: "graphdata")
    /// `TYPE`'s answer for a key that doesn't exist.
    public static let none = RedisKeyType(rawValue: "none")

    /// The types the key list's type filter offers, in its order.
    public static let filterable: [RedisKeyType] = [.hash, .list, .set, .sortedSet, .string, .json, .stream, .timeSeries, .vectorSet,
                                                     .bloomFilter, .cuckooFilter, .countMinSketch, .topK, .tDigest, .graph]

    /// The name people know it by: "Hash", "Sorted Set", "JSON", "Time Series"…; a type PuggleDB doesn't know shows as
    /// `TYPE` wrote it.
    public var displayName: String {
        switch self {
        case .string: "String"
        case .hash: "Hash"
        case .list: "List"
        case .set: "Set"
        case .sortedSet: "Sorted Set"
        case .stream: "Stream"
        case .json: "JSON"
        case .timeSeries: "Time Series"
        case .bloomFilter: "Bloom Filter"
        case .cuckooFilter: "Cuckoo Filter"
        case .countMinSketch: "Count-Min Sketch"
        case .topK: "Top-K"
        case .tDigest: "T-Digest"
        case .vectorSet: "Vector Set"
        case .graph: "Graph"
        case .none: "Missing"
        default: rawValue
        }
    }

    /// Whether it's one of Redis's own types rather than a module's.
    public var isBuiltIn: Bool {
        [.string, .hash, .list, .set, .sortedSet, .stream, .vectorSet].contains(self)
    }

    public var description: String { rawValue }
}

/// A key's time to live.
public enum RedisTTL: Hashable, Sendable {
    /// The key never expires (`TTL` answered -1).
    case persistent
    /// The key expires after this many seconds (or milliseconds, read with `PTTL`, rounded up to whole seconds
    /// here only when shown).
    case expires(milliseconds: Int64)
    /// The key doesn't exist (`TTL` answered -2), for instance because it expired.
    case missing

    /// Reads `TTL`'s answer, in seconds.
    public init(ttlReply seconds: Int64) {
        switch seconds {
        case -1: self = .persistent
        case ..<0: self = .missing
        default: self = .expires(milliseconds: seconds * 1000)
        }
    }

    /// Reads `PTTL`'s answer, in milliseconds.
    public init(pttlReply milliseconds: Int64) {
        switch milliseconds {
        case -1: self = .persistent
        case ..<0: self = .missing
        default: self = .expires(milliseconds: milliseconds)
        }
    }

    /// Whole seconds left, rounded up; nil when the key doesn't expire or doesn't exist.
    public var seconds: Int64? {
        if case .expires(let milliseconds) = self { (milliseconds + 999) / 1000 } else { nil }
    }
}
