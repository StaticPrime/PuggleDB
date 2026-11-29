import Foundation

// MARK: Rules

/// A rule that suggests how to use Redis better: Database Analysis checks some of them over its sample, and the rest
/// come up while the user works (on connecting, opening keys, switching databases, running commands).
public enum RedisRecommendationRule: String, Hashable, Sendable, Codable, CaseIterable {
    /// An enabled user can sign in without a password.
    case passwordProtection
    /// The server caches more than 10 Lua scripts.
    case luaScriptCache
    /// A hash has more than 5,000 fields.
    case bigHashes
    /// A string is over 100,000 bytes.
    case bigStrings
    /// A set has more than 1,000 members.
    case bigSets
    /// More than 100 clients are connected to a node.
    case manyConnectedClients
    /// The database holds more than 1,000,000 keys.
    case shorterKeyNames
    /// Keys live in more than one logical database, or the user switched databases.
    case logicalDatabases
    /// At least 10 strings take under 200 bytes each.
    case smallStringsToHashes
    /// A set has more members than `set-max-intset-entries`.
    case setIntsetEncoding
    /// A hash has more fields than `hash-max-listpack-entries` (`hash-max-ziplist-entries` before Redis 7.0).
    case hashEncoding
    /// A hash has more than 1,000 fields: retired, so it never comes up (`bigHashes` covers big hashes).
    case shortHashFieldNames
    /// A list has more than 1,000 elements.
    case listCompression
    /// A sorted set has more members than `zset-max-listpack-entries` (`zset-max-ziplist-entries` before Redis 7.0).
    case sortedSetEncoding
    /// A sorted set holds timestamps.
    case timeSeries
    /// The server runs a version before 7.3.
    case upgradeRedis
    /// A sorted set’s members name hashes or JSON documents: a hand-built index.
    case searchIndexes
    /// The database has JSON documents and no search indexes.
    case searchJSON
    /// More than 50 hashes have more than 2 fields, and there are no search indexes.
    case searchHashes
    /// A string holds a JSON object or array.
    case jsonStrings
    /// A search or time series command was run in the CLI, where its results show as plain text.
    case workbenchViews

    /// What kind of change a tip asks for.
    public var changes: Set<RedisRecommendationChange> {
        switch self {
        case .passwordProtection, .setIntsetEncoding, .hashEncoding, .listCompression, .sortedSetEncoding: [.configuration]
        case .upgradeRedis: [.upgrade]
        case .workbenchViews: []
        default: [.code]
        }
    }

    /// What a tip is about, for grouping and icons.
    public var category: RedisRecommendationCategory {
        switch self {
        case .passwordProtection: .security
        case .luaScriptCache, .manyConnectedClients, .bigHashes, .bigStrings, .upgradeRedis: .performance
        case .shorterKeyNames, .smallStringsToHashes, .setIntsetEncoding, .hashEncoding, .shortHashFieldNames, .listCompression, .sortedSetEncoding,
             .bigSets: .memory
        case .logicalDatabases, .timeSeries, .searchIndexes, .searchJSON, .searchHashes, .jsonStrings, .workbenchViews: .dataModel
        }
    }

    /// Tips that suggest a data type or search over keys the app reads itself, listed after the two search tips.
    public var suggestsDataTypeOrSearch: Bool {
        switch self {
        case .bigSets, .timeSeries, .searchIndexes, .searchJSON, .searchHashes, .jsonStrings, .workbenchViews: true
        default: false
        }
    }

    /// Retired rules are kept so saved states still read, but never come up.
    public var isRetired: Bool { self == .shortHashFieldNames }

    /// Whether Database Analysis checks it.
    public var isCheckedByAnalysis: Bool {
        switch self {
        case .shortHashFieldNames, .jsonStrings, .workbenchViews: false
        default: true
        }
    }

    /// Whether it comes up while the user works.
    public var isCheckedLive: Bool {
        switch self {
        case .luaScriptCache, .bigHashes, .bigStrings, .bigSets, .manyConnectedClients, .shorterKeyNames, .logicalDatabases, .listCompression,
             .timeSeries, .upgradeRedis, .searchJSON, .jsonStrings, .workbenchViews: true
        default: false
        }
    }

    /// The tip’s title.
    public var title: String {
        switch self {
        case .passwordProtection: "Require a password to sign in"
        case .luaScriptCache: "Reuse Lua scripts instead of building new ones"
        case .bigHashes: "Split very large hashes"
        case .bigStrings: "Avoid very large strings"
        case .bigSets: "Count or test big sets approximately"
        case .manyConnectedClients: "Share connections between requests"
        case .shorterKeyNames: "Use shorter key names"
        case .logicalDatabases: "Keep to one logical database"
        case .smallStringsToHashes: "Group small strings into hashes"
        case .setIntsetEncoding: "Let sets of integers stay compact"
        case .hashEncoding: "Let hashes stay compact for longer"
        case .shortHashFieldNames: "Use shorter hash field names"
        case .listCompression: "Compress the middle of long lists"
        case .sortedSetEncoding: "Let sorted sets stay compact for longer"
        case .timeSeries: "Store timestamped values as a time series"
        case .upgradeRedis: "Upgrade to a current version of Redis"
        case .searchIndexes: "Replace hand-built indexes with a search index"
        case .searchJSON: "Index your JSON documents"
        case .searchHashes: "Index your hashes"
        case .jsonStrings: "Store JSON as a JSON document"
        case .workbenchViews: "Run search and time series commands in the Workbench"
        }
    }
}

/// What kind of change a tip asks for.
public enum RedisRecommendationChange: String, Hashable, Sendable, Codable, CaseIterable {
    /// A change to the app that uses Redis.
    case code
    /// A change to the server’s settings.
    case configuration
    /// A newer version of Redis.
    case upgrade

    /// The kind of change, for a badge.
    public var displayName: String {
        switch self {
        case .code: "Code changes"
        case .configuration: "Configuration changes"
        case .upgrade: "Upgrade"
        }
    }
}

/// What a tip is about.
public enum RedisRecommendationCategory: String, Hashable, Sendable, Codable, CaseIterable {
    case security
    case performance
    case memory
    case dataModel

    /// The category’s name.
    public var displayName: String {
        switch self {
        case .security: "Security"
        case .performance: "Performance"
        case .memory: "Memory"
        case .dataModel: "Data model"
        }
    }
}

/// The limits the rules check against.
public enum RedisRecommendationThresholds {
    /// More cached Lua scripts than this.
    public static let cachedScripts: Int64 = 10
    /// More hash fields than this.
    public static let bigHashFields: Int64 = 5_000
    /// Strings under this many bytes are small…
    public static let smallStringBytes: Int64 = 200
    /// …and this many of them make the tip.
    public static let smallStrings = 10
    /// More keys than this.
    public static let totalKeys: Int64 = 1_000_000
    /// The retired field-name rule’s hash length.
    public static let hashFieldNames: Int64 = 1_000
    /// More list elements than this.
    public static let longList: Int64 = 1_000
    /// More set members than this.
    public static let bigSet: Int64 = 1_000
    /// More connected clients than this.
    public static let connectedClients: Int64 = 100
    /// Strings over this many bytes.
    public static let bigStringBytes: Int64 = 100_000
    /// Sorted sets checked for hand-built indexes.
    public static let indexSortedSets = 100
    /// Versions before this one.
    public static let version = RedisVersion(7, 3)
    /// More hashes than this…
    public static let searchHashes = 50
    /// …with more fields than this.
    public static let searchHashFields: Int64 = 2
    /// Sorted sets checked for timestamps.
    public static let timeSeriesSortedSets = 100
    /// Strings longer than this aren’t checked for JSON.
    static let jsonCheckBytes = 10_000_000
}

// MARK: Recommendation

/// A tip, with what brought it up: an example key, a number found, the limit it passed.
public struct RedisRecommendation: Hashable, Sendable, Codable, Identifiable {
    /// The rule that brought the tip up.
    public var rule: RedisRecommendationRule
    /// A key that shows the tip applies, as bytes; nil for tips about the server.
    public var exampleKey: Data?
    /// The number found: cached scripts, connected clients, keys, logical databases with keys, a key’s length or size.
    public var measured: Int64?
    /// The limit passed, when it’s the server’s setting (`set-max-intset-entries` and the like).
    public var limit: Int64?
    /// The server’s version, for the upgrade tip.
    public var version: String?

    public var id: RedisRecommendationRule { rule }

    public init(rule: RedisRecommendationRule, exampleKey: Data? = nil, measured: Int64? = nil, limit: Int64? = nil, version: String? = nil) {
        self.rule = rule
        self.exampleKey = exampleKey
        self.measured = measured
        self.limit = limit
        self.version = version
    }

    /// The tip’s title.
    public var title: String { rule.title }
    /// What kind of change it asks for.
    public var changes: Set<RedisRecommendationChange> { rule.changes }
    /// What it’s about.
    public var category: RedisRecommendationCategory { rule.category }

    /// The example key as text, with bytes that aren’t UTF-8 written `\xHH`.
    public var exampleKeyText: String? { exampleKey.map { RedisKey($0).text } }

    /// What the tip means and what to do, in a few plain sentences.
    public var explanation: String {
        let key = exampleKeyText.map { "“\($0)”" }
        func number(_ value: Int64) -> String { value.formatted(.number.grouping(.automatic)) }
        switch rule {
        case .passwordProtection:
            return "A user on this server can sign in without a password, so anyone who can reach the server can read and change its data. "
                + "Give every enabled user a password, turn off users nobody needs, and use ACL rules so each user can run only what it needs."
        case .luaScriptCache:
            let count = measured.map { "The server has \(number($0)) cached Lua scripts. " } ?? "The server has many cached Lua scripts. "
            return count + "Each different script sent with EVAL stays in memory until the cache is flushed, so scripts built on the fly, with values "
                + "written into their text, keep adding up. Write each script once, pass the values as arguments, and run it with EVALSHA; "
                + "SCRIPT FLUSH empties a cache that has grown. Pass the keys a script uses in KEYS rather than working them out inside it, so it "
                + "also works in a cluster."
        case .bigHashes:
            return "Some hashes have more than 5,000 fields\(key.map { ", such as \($0)" } ?? ""). Reading a big hash whole takes a long time, deleting "
                + "or copying it holds up the server, and in a cluster it all sits on one node. Spread the fields over several smaller hashes, for "
                + "example by a bucket number worked out from each field’s ID, and keep field names short."
        case .bigStrings:
            return "Some strings are over 100 KB\(key.map { ", such as \($0)" } ?? ""). Every read or write of a large value sends all of it over the "
                + "network and can keep other clients waiting. Store large values in parts, or in a type that can be read and changed a piece at a "
                + "time, such as a hash or a JSON document."
        case .bigSets:
            return "Some sets have more than 1,000 members\(key.map { ", such as \($0)" } ?? ""). If a set only answers “is this in it?” or “how many "
                + "are there?”, and an approximate answer will do, a Bloom filter or a HyperLogLog gives it in a small, fixed amount of memory."
        case .manyConnectedClients:
            let count = measured.map { "\(number($0)) clients are connected. " } ?? "More than 100 clients are connected. "
            return count + "Each connection costs the server memory and work, and opening a new one for each request adds a round trip every time. "
                + "Use a connection pool, or a client library that shares a few connections between many requests."
        case .shorterKeyNames:
            let count = measured.map { "This database holds \(number($0)) keys. " } ?? "This database holds more than a million keys. "
            return count + "With that many, the key names alone take up a real share of memory. Shorter names, with abbreviated prefixes and compact "
                + "IDs, save memory on every key."
        case .logicalDatabases:
            let count = measured.map { "Keys are spread over \($0) logical databases. " } ?? ""
            return count + "Logical databases share the server’s memory, CPU and settings, a cluster has only database 0, and many tools and client "
                + "libraries expect database 0. Keep data apart with key prefixes, or give it a server of its own."
        case .smallStringsToHashes:
            return "Many keys hold small strings, under 200 bytes\(key.map { ", such as \($0)" } ?? ""). Every key has overhead of its own, often more "
                + "than a small value. Keeping related small values as the fields of one hash, which the server stores compactly while it’s small, "
                + "can save a lot of memory."
        case .setIntsetEncoding:
            let setting = limit.map { " (now \(number($0)))" } ?? ""
            return "Some sets have more members than set-max-intset-entries\(setting)\(key.map { ", such as \($0)" } ?? ""). Sets of integers are "
                + "stored in a compact form up to that size. If your large sets hold integers, raising the setting keeps them compact, trading a "
                + "little CPU for memory."
        case .hashEncoding:
            let setting = limit.map { " (now \(number($0)))" } ?? ""
            return "Some hashes have more fields than hash-max-listpack-entries\(setting)\(key.map { ", such as \($0)" } ?? ""), so they’re stored as "
                + "hash tables, which take more memory. If your hashes are often a little over the limit, raising it (hash-max-ziplist-entries "
                + "before Redis 7.0), and hash-max-listpack-value for longer values, keeps them compact, trading a little CPU for memory."
        case .shortHashFieldNames:
            return "Some hashes have more than 1,000 fields. Every field name is stored in full in every hash, so long names add up; shorter ones "
                + "save memory."
        case .listCompression:
            return "Some lists have more than 1,000 elements\(key.map { ", such as \($0)" } ?? ""). If your app mostly works at the ends of its "
                + "lists, setting list-compress-depth compresses the middle of every list and saves memory, at a little CPU cost when the middle "
                + "is read."
        case .sortedSetEncoding:
            let setting = limit.map { " (now \(number($0)))" } ?? ""
            return "Some sorted sets have more members than zset-max-listpack-entries\(setting)\(key.map { ", such as \($0)" } ?? ""), so they’re "
                + "stored as skip lists, which take more memory. If your sorted sets are often a little over the limit, raising it "
                + "(zset-max-ziplist-entries before Redis 7.0) keeps them compact, trading a little CPU for memory."
        case .timeSeries:
            return "\(key ?? "A sorted set") looks like it holds timestamps. Time series keys (the TS.* commands) are made for timestamped values: "
                + "they store them compactly, drop old ones after a retention period, and add up, average or downsample them over any range of time."
        case .upgradeRedis:
            let running = version.map { "This server runs Redis \($0). " } ?? "This server runs an older version of Redis. "
            return running + "Newer versions are faster, use less memory, add data types and commands, and fix security problems. Plan a move to a "
                + "current release."
        case .searchIndexes:
            return "\(key ?? "A sorted set") is a sorted set whose members name other keys, which looks like an index kept up by hand. A search "
                + "index (FT.CREATE) keeps itself up to date as the hashes or JSON documents change, and answers queries on several fields at once."
        case .searchJSON:
            return "This database has JSON documents\(key.map { ", such as \($0)" } ?? ""), and no search indexes. A search index on them "
                + "(FT.CREATE … ON JSON) finds documents by any field, sorts and adds them up, without reading every document."
        case .searchHashes:
            return "More than 50 hashes here have several fields each, and there are no search indexes. If they hold records, a search index "
                + "(FT.CREATE … ON HASH) finds them by their fields’ values, so your app no longer has to keep lookup keys up to date itself."
        case .jsonStrings:
            return "\(key ?? "A string") holds a JSON object or array as text. Kept as a JSON document instead, single fields can be read and changed "
                + "without rewriting the whole value, and the document can be indexed for search."
        case .workbenchViews:
            return "Search and time series commands like this one show their results as tables and charts when you run them in the Workbench, "
                + "rather than as plain text."
        }
    }

    /// Tips in the order lists show them: the JSON search tip first, the search index tip second, then the other
    /// tips that suggest a data type or search, then the rest, each group in title order.
    public static func sorted(_ recommendations: [RedisRecommendation]) -> [RedisRecommendation] {
        recommendations.sorted { lhs, rhs in
            let left = rank(lhs.rule)
            let right = rank(rhs.rule)
            if left != right { return left < right }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    static func rank(_ rule: RedisRecommendationRule) -> Int {
        switch rule {
        case .searchJSON: 0
        case .searchIndexes: 1
        default: rule.suggestsDataTypeOrSearch ? 2 : 3
        }
    }
}
