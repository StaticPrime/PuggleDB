import Foundation

// MARK: Keys and buckets

/// One key of an analysis’ sample.
public struct RedisAnalysisKey: Hashable, Sendable, Codable, Identifiable {
    /// The key’s name, as bytes.
    public var name: Data
    /// Its type, as `TYPE` names it.
    public var type: RedisKeyType
    /// Bytes of memory it takes (`MEMORY USAGE`); nil when the server couldn’t say.
    public var memory: Int64?
    /// Its length in its type’s terms: a string’s bytes, a hash’s fields, a list’s, set’s or sorted set’s members, a
    /// stream’s entries, a JSON document’s top-level members, a time series’ samples, a vector set’s elements; nil for
    /// types without one.
    public var length: Int64?
    /// Milliseconds before it expires (`PTTL`); -1 when it never does.
    public var ttl: Int64
    /// The memory was estimated from a sample of its elements, because the key was too big to measure exactly without
    /// holding up the server.
    public var memoryIsEstimate: Bool
    /// The node it’s on, in a cluster.
    public var node: String?

    public var id: Data { name }

    public init(name: Data, type: RedisKeyType, memory: Int64? = nil, length: Int64? = nil, ttl: Int64 = -1, memoryIsEstimate: Bool = false,
                node: String? = nil) {
        self.name = name
        self.type = type
        self.memory = memory
        self.length = length
        self.ttl = ttl
        self.memoryIsEstimate = memoryIsEstimate
        self.node = node
    }

    /// The name as a key.
    public var key: RedisKey { RedisKey(name) }
    /// Its time to live, read.
    public var expiry: RedisTTL { RedisTTL(pttlReply: ttl) }
}

/// How soon keys expire, in the buckets the analysis counts memory in. A bucket holds keys whose time to live is
/// below its upper bound and at least the bucket before’s.
public enum RedisAnalysisExpiry: String, Hashable, Sendable, Codable, CaseIterable, Identifiable {
    case underOneHour
    case oneToFourHours
    case fourToTwelveHours
    case twelveToTwentyFourHours
    case oneToSevenDays
    case sevenToThirtyDays
    case overThirtyDays
    /// Keys that never expire.
    case noExpiry

    public var id: String { rawValue }

    /// The bucket’s upper bound in seconds (exclusive); nil for the last expiring bucket and for keys that don’t
    /// expire.
    public var upperBound: Int64? {
        switch self {
        case .underOneHour: 3_600
        case .oneToFourHours: 14_400
        case .fourToTwelveHours: 43_200
        case .twelveToTwentyFourHours: 86_400
        case .oneToSevenDays: 604_800
        case .sevenToThirtyDays: 2_592_000
        case .overThirtyDays, .noExpiry: nil
        }
    }

    /// The bucket’s name, for a chart.
    public var displayName: String {
        switch self {
        case .underOneHour: "Under 1 hour"
        case .oneToFourHours: "1–4 hours"
        case .fourToTwelveHours: "4–12 hours"
        case .twelveToTwentyFourHours: "12–24 hours"
        case .oneToSevenDays: "1–7 days"
        case .sevenToThirtyDays: "7–30 days"
        case .overThirtyDays: "Over 30 days"
        case .noExpiry: "No expiry"
        }
    }

    /// Whether keys in it expire.
    public var isExpiring: Bool { self != .noExpiry }

    /// The bucket for a time to live in milliseconds (`PTTL`’s answer: below 0 for a key that doesn’t expire).
    public static func bucket(milliseconds: Int64) -> RedisAnalysisExpiry {
        guard milliseconds >= 0 else { return .noExpiry }
        for bucket in allCases where bucket.isExpiring {
            if let bound = bucket.upperBound, milliseconds < bound * 1000 { return bucket }
        }
        return .overThirtyDays
    }
}

/// A value from an analysis, scaled up to the whole database when asked.
public struct RedisAnalysisEstimate: Hashable, Sendable {
    /// The value, scaled up when `isExtrapolated`.
    public var value: Double
    /// Whether it was scaled up from the sample, so it’s shown with “~”.
    public var isExtrapolated: Bool

    public init(value: Double, isExtrapolated: Bool) {
        self.value = value
        self.isExtrapolated = isExtrapolated
    }

    /// The value rounded to a whole number.
    public var rounded: Int64 { Int64(value.rounded()) }

    /// "~" for a scaled-up value, else "".
    public var prefix: String { isExtrapolated ? "~" : "" }

    /// The value written by `format`, after “~” when it was scaled up: `estimate.text { $0.formatted() }`.
    public func text(_ format: (Int64) -> String) -> String { prefix + format(rounded) }
}

// MARK: Report

/// What a Database Analysis found: sizes by type, namespace and expiry, the biggest keys, and tips. Values describe
/// the sample; `estimate(_:extrapolated:)` scales them up to the whole database (never the top keys, which are real
/// keys).
public struct RedisAnalysisReport: Hashable, Sendable, Codable, Identifiable {
    /// Keys and memory of one type.
    public struct TypeSummary: Hashable, Sendable, Codable, Identifiable {
        /// The type.
        public var type: RedisKeyType
        /// Keys of the type.
        public var keys: Int
        /// Bytes of memory they take.
        public var memory: Int64

        public var id: String { type.rawValue }

        public init(type: RedisKeyType, keys: Int, memory: Int64) {
            self.type = type
            self.keys = keys
            self.memory = memory
        }
    }

    /// Keys whose names start with the same part, up to the first delimiter (`user:1:cart` is in `user`).
    public struct Namespace: Hashable, Sendable, Codable, Identifiable {
        /// The part before the delimiter, as bytes.
        public var name: Data
        /// Keys in it.
        public var keys: Int
        /// Bytes of memory its keys take.
        public var memory: Int64
        /// Its keys by type, ordered like the list it’s in.
        public var types: [TypeSummary]

        public var id: Data { name }

        public init(name: Data, keys: Int, memory: Int64, types: [TypeSummary]) {
            self.name = name
            self.keys = keys
            self.memory = memory
            self.types = types
        }

        /// The name as text, with bytes that aren’t UTF-8 written `\xHH`.
        public var text: String { RedisKey(name).text }

        /// The pattern that lists its keys in the key browser: the name, the delimiter and `*` (`user:*`).
        public func pattern(delimiter: String) -> Data { name + Data(delimiter.utf8) + Data("*".utf8) }
    }

    /// Keys and memory expiring in one bucket.
    public struct ExpirationGroup: Hashable, Sendable, Codable, Identifiable {
        /// The bucket.
        public var expiry: RedisAnalysisExpiry
        /// Keys expiring in it.
        public var keys: Int
        /// Bytes of memory they take.
        public var memory: Int64

        public var id: RedisAnalysisExpiry { expiry }

        public init(expiry: RedisAnalysisExpiry, keys: Int, memory: Int64) {
            self.expiry = expiry
            self.keys = keys
            self.memory = memory
        }
    }

    /// What the analysis did on one primary.
    public struct NodeSummary: Hashable, Sendable, Codable, Identifiable {
        /// The node’s address.
        public var address: String
        /// Keys on the node (`DBSIZE`); nil when it couldn’t say.
        public var totalKeys: Int64?
        /// Keys sampled on it.
        public var keysSampled: Int
        /// `SCAN` calls made on it.
        public var scanCalls: Int
        /// The scan went through every key on the node.
        public var isComplete: Bool
        /// The search indexes the node had (`FT._LIST`), which the search tips go by; nil when it couldn’t say (no search
        /// module, or not allowed).
        public var searchIndexes: Int?
        /// Why the node couldn’t be analyzed, when it couldn’t.
        public var problem: String?

        public var id: String { address }

        public init(address: String, totalKeys: Int64?, keysSampled: Int, scanCalls: Int, isComplete: Bool, searchIndexes: Int? = nil,
                    problem: String? = nil) {
            self.address = address
            self.totalKeys = totalKeys
            self.keysSampled = keysSampled
            self.scanCalls = scanCalls
            self.isComplete = isComplete
            self.searchIndexes = searchIndexes
            self.problem = problem
        }
    }

    /// How many namespaces and keys the top lists hold.
    public static let topLimit = 15

    public var id: UUID
    /// The connection analyzed.
    public var connectionID: RedisProfile.ID
    /// When the analysis started.
    public var createdAt: Date
    /// How long the analysis took, in seconds.
    public var duration: TimeInterval
    /// The logical database analyzed.
    public var database: Int
    /// The delimiter namespaces were found with.
    public var delimiter: String
    /// The pattern keys were filtered by (`SCAN … MATCH`); nil for every key.
    public var pattern: Data?
    /// The type keys were filtered by (`SCAN … TYPE`); nil for every type.
    public var type: RedisKeyType?
    /// The most keys sampled on each primary.
    public var sampleSize: Int
    /// What the analysis did on each primary.
    public var nodes: [NodeSummary]
    /// Keys in the database (`DBSIZE`, added up over the primaries); nil when a node couldn’t say.
    public var totalKeys: Int64?
    /// Keys in the sample.
    public var keysSampled: Int
    /// Whether the server measured memory (`MEMORY USAGE`, Redis 4.0 and later, and allowed to the user). Without it,
    /// memory figures are 0 and the expiry chart has nothing to show.
    public var memoryMeasured: Bool
    /// Keys whose memory was estimated from a sample of their elements, being too big to measure exactly.
    public var estimatedMemoryKeys: Int
    /// The sample’s memory.
    public var totalMemory: Int64
    /// Keys and memory by type, most keys first.
    public var types: [TypeSummary]
    /// The 15 namespaces that take the most memory.
    public var namespacesByMemory: [Namespace]
    /// The 15 namespaces with the most keys.
    public var namespacesByKeys: [Namespace]
    /// The 15 keys that take the most memory.
    public var topKeysByMemory: [RedisAnalysisKey]
    /// The 15 longest keys.
    public var topKeysByLength: [RedisAnalysisKey]
    /// Keys and memory by expiry, in the buckets’ order, every bucket present.
    public var expiration: [ExpirationGroup]
    /// The tips the analysis brought up, in the order lists show them.
    public var recommendations: [RedisRecommendation]

    public init(id: UUID = UUID(), connectionID: RedisProfile.ID, createdAt: Date = Date(), duration: TimeInterval = 0, database: Int = 0,
                delimiter: String = ":", pattern: Data? = nil, type: RedisKeyType? = nil, sampleSize: Int = RedisAnalysis.defaultSampleSize,
                nodes: [NodeSummary] = [], totalKeys: Int64? = nil, keysSampled: Int = 0, memoryMeasured: Bool = true, estimatedMemoryKeys: Int = 0,
                totalMemory: Int64 = 0, types: [TypeSummary] = [], namespacesByMemory: [Namespace] = [], namespacesByKeys: [Namespace] = [],
                topKeysByMemory: [RedisAnalysisKey] = [], topKeysByLength: [RedisAnalysisKey] = [], expiration: [ExpirationGroup] = [],
                recommendations: [RedisRecommendation] = []) {
        self.id = id
        self.connectionID = connectionID
        self.createdAt = createdAt
        self.duration = duration
        self.database = database
        self.delimiter = delimiter
        self.pattern = pattern
        self.type = type
        self.sampleSize = sampleSize
        self.nodes = nodes
        self.totalKeys = totalKeys
        self.keysSampled = keysSampled
        self.memoryMeasured = memoryMeasured
        self.estimatedMemoryKeys = estimatedMemoryKeys
        self.totalMemory = totalMemory
        self.types = types
        self.namespacesByMemory = namespacesByMemory
        self.namespacesByKeys = namespacesByKeys
        self.topKeysByMemory = topKeysByMemory
        self.topKeysByLength = topKeysByLength
        self.expiration = expiration
        self.recommendations = recommendations
    }

    /// Whether keys were filtered by pattern or type.
    public var isFiltered: Bool { pattern != nil || type != nil }

    /// Types ordered by memory, most first.
    public var typesByMemory: [TypeSummary] {
        types.sorted { $0.memory != $1.memory ? $0.memory > $1.memory : $0.keys > $1.keys }
    }

    /// The share of the database’s keys sampled (0…1): 1 for an empty database; nil when the key count is unknown.
    public var coverage: Double? {
        guard let totalKeys else { return nil }
        guard totalKeys > 0 else { return 1 }
        return min(Double(keysSampled) / Double(totalKeys), 1)
    }

    /// What scales the sample up to the whole database: its key count over the keys sampled. Nil when that can’t be
    /// done: nothing was sampled, the key count is unknown, or keys were filtered (a filtered sample says nothing about
    /// the keys left out).
    public var extrapolationFactor: Double? {
        guard !isFiltered, let totalKeys, keysSampled > 0 else { return nil }
        return Double(totalKeys) / Double(keysSampled)
    }

    /// Whether scaling up would change anything: the sample isn’t the whole database.
    public var canExtrapolate: Bool {
        guard let factor = extrapolationFactor else { return false }
        return abs(factor - 1) > 1e-9
    }

    /// A count or size from the sample, scaled up to the whole database when `extrapolated` and that’s possible.
    /// Each section of the report has its own switch; the top keys are never scaled.
    public func estimate(_ value: Int64, extrapolated: Bool) -> RedisAnalysisEstimate {
        guard extrapolated, canExtrapolate, let factor = extrapolationFactor else { return RedisAnalysisEstimate(value: Double(value), isExtrapolated: false) }
        return RedisAnalysisEstimate(value: Double(value) * factor, isExtrapolated: true)
    }

    /// A count from the sample, scaled up as the `Int64` form does.
    public func estimate(_ value: Int, extrapolated: Bool) -> RedisAnalysisEstimate {
        estimate(Int64(value), extrapolated: extrapolated)
    }

    /// The memory expiring within buckets, for the “memory freed over time” chart: the expiring buckets, and with
    /// `includingNoExpiry`, keys that never expire last.
    public func expiringMemory(includingNoExpiry: Bool = false) -> [ExpirationGroup] {
        expiration.filter { includingNoExpiry || $0.expiry.isExpiring }
    }

    // MARK: Building

    /// Whether one type goes before another: more memory (or keys) first, then more of the other, then by name.
    static func comesFirst(_ lhs: TypeSummary, _ rhs: TypeSummary, byMemory: Bool) -> Bool {
        let left: (Int64, Int64) = byMemory ? (lhs.memory, Int64(lhs.keys)) : (Int64(lhs.keys), lhs.memory)
        let right: (Int64, Int64) = byMemory ? (rhs.memory, Int64(rhs.keys)) : (Int64(rhs.keys), rhs.memory)
        if left != right { return left > right }
        return lhs.type.rawValue < rhs.type.rawValue
    }

    /// Whether one namespace goes before another: more memory (or keys) first, then more of the other, then by name.
    static func comesFirst(_ lhs: Namespace, _ rhs: Namespace, byMemory: Bool) -> Bool {
        let left: (Int64, Int64) = byMemory ? (lhs.memory, Int64(lhs.keys)) : (Int64(lhs.keys), lhs.memory)
        let right: (Int64, Int64) = byMemory ? (rhs.memory, Int64(rhs.keys)) : (Int64(rhs.keys), rhs.memory)
        if left != right { return left > right }
        return lhs.name.lexicographicallyPrecedes(rhs.name)
    }

    /// Puts the nodes’ samples together.
    static func build(connectionID: RedisProfile.ID, createdAt: Date, duration: TimeInterval, options: RedisAnalysisOptions,
                      nodes: [RedisAnalysisNodeResult], recommendations: [RedisRecommendation]) -> RedisAnalysisReport {
        let keys = nodes.flatMap(\.keys)
        let delimiter = Data(options.delimiter.utf8)

        var byType: [RedisKeyType: (keys: Int, memory: Int64)] = [:]
        var byNamespace: [Data: (keys: Int, memory: Int64, types: [RedisKeyType: (keys: Int, memory: Int64)])] = [:]
        var byExpiry: [RedisAnalysisExpiry: (keys: Int, memory: Int64)] = [:]
        for key in keys {
            let memory = key.memory ?? 0
            byType[key.type, default: (0, 0)].keys += 1
            byType[key.type, default: (0, 0)].memory += memory
            if !delimiter.isEmpty, let range = key.name.range(of: delimiter) {
                let name = Data(key.name[key.name.startIndex..<range.lowerBound])
                var entry = byNamespace[name] ?? (0, 0, [:])
                entry.keys += 1
                entry.memory += memory
                entry.types[key.type, default: (0, 0)].keys += 1
                entry.types[key.type, default: (0, 0)].memory += memory
                byNamespace[name] = entry
            }
            let bucket = RedisAnalysisExpiry.bucket(milliseconds: key.ttl)
            byExpiry[bucket, default: (0, 0)].keys += 1
            byExpiry[bucket, default: (0, 0)].memory += memory
        }

        let types = byType.map { TypeSummary(type: $0.key, keys: $0.value.keys, memory: $0.value.memory) }
            .sorted { comesFirst($0, $1, byMemory: false) }
        func namespaces(byMemory: Bool) -> [Namespace] {
            let all = byNamespace.map { name, entry -> Namespace in
                let parts = entry.types.map { TypeSummary(type: $0.key, keys: $0.value.keys, memory: $0.value.memory) }
                return Namespace(name: name, keys: entry.keys, memory: entry.memory, types: parts.sorted { comesFirst($0, $1, byMemory: byMemory) })
            }
            return Array(all.sorted { comesFirst($0, $1, byMemory: byMemory) }.prefix(topLimit))
        }
        func top(_ value: (RedisAnalysisKey) -> Int64?) -> [RedisAnalysisKey] {
            keys.filter { value($0) != nil }
                .sorted { lhs, rhs in
                    let left = value(lhs) ?? 0
                    let right = value(rhs) ?? 0
                    return left != right ? left > right : lhs.name.lexicographicallyPrecedes(rhs.name)
                }
                .prefix(topLimit)
                .map { $0 }
        }
        let totals = nodes.map(\.totalKeys)
        return RedisAnalysisReport(
            connectionID: connectionID, createdAt: createdAt, duration: duration, database: options.database, delimiter: options.delimiter,
            pattern: options.pattern, type: options.type, sampleSize: options.sampleSize,
            nodes: nodes.map { NodeSummary(address: $0.node.address, totalKeys: $0.totalKeys, keysSampled: $0.keys.count, scanCalls: $0.scanCalls,
                                           isComplete: $0.isComplete, searchIndexes: $0.evidence.searchIndexCount, problem: $0.problem) },
            totalKeys: totals.contains { $0 == nil } || totals.isEmpty ? nil : totals.compactMap { $0 }.reduce(0, +),
            keysSampled: keys.count,
            memoryMeasured: nodes.contains { $0.memoryMeasured },
            estimatedMemoryKeys: keys.filter(\.memoryIsEstimate).count,
            totalMemory: keys.reduce(0) { $0 + ($1.memory ?? 0) },
            types: types,
            namespacesByMemory: namespaces(byMemory: true),
            namespacesByKeys: namespaces(byMemory: false),
            topKeysByMemory: top(\.memory),
            topKeysByLength: top(\.length),
            expiration: RedisAnalysisExpiry.allCases.map { ExpirationGroup(expiry: $0, keys: byExpiry[$0]?.keys ?? 0, memory: byExpiry[$0]?.memory ?? 0) },
            recommendations: recommendations
        )
    }
}

/// One primary’s part of an analysis.
struct RedisAnalysisNodeResult: Sendable {
    var node: RedisNode
    var totalKeys: Int64?
    var keys: [RedisAnalysisKey] = []
    var scanCalls = 0
    var isComplete = false
    /// Whether any `MEMORY USAGE` was answered.
    var memoryMeasured = false
    var problem: String?
    var evidence = RedisRecommendationEvidence()
}
