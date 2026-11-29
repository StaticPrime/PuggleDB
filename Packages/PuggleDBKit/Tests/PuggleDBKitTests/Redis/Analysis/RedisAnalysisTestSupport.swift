import Foundation
@testable import PuggleDBKit

// Shared by the Database Analysis and tips suites.

/// A key the fake keyspace holds.
struct RedisAnalysisFakeKey: Sendable {
    var name: Data
    var type: RedisKeyType
    var length: Int64 = 1
    var memory: Int64 = 64
    /// `PTTL`’s answer.
    var ttl: Int64 = -1
    /// A sorted set’s first member and score, for ZSCAN and ZRANGE.
    var firstMember: Data?
    var firstScore: String?
    /// A JSON document’s root type.
    var jsonRoot = "object"

    init(_ name: String, _ type: RedisKeyType, length: Int64 = 1, memory: Int64 = 64, ttl: Int64 = -1, firstMember: String? = nil, firstScore: String? = nil,
         jsonRoot: String = "object") {
        self.name = Data(name.utf8)
        self.type = type
        self.length = length
        self.memory = memory
        self.ttl = ttl
        self.firstMember = firstMember.map { Data($0.utf8) }
        self.firstScore = firstScore
        self.jsonRoot = jsonRoot
    }
}

/// Answers the commands an analysis sends, as a server holding `keys` (per node in a cluster) would: SCAN pages
/// through them in order, COUNT keys at a time (MATCH and TYPE filter each page, as Redis does), and each key answers
/// TYPE, PTTL, its length command and MEMORY USAGE. Anything in `overrides` (by command line) answers first.
struct RedisAnalysisFakeKeyspace: Sendable {
    var keys: [String: [RedisAnalysisFakeKey]] {
        didSet { index = Self.index(keys) }
    }
    /// Every key by name, whichever node it’s on.
    private var index: [Data: RedisAnalysisFakeKey]
    var overrides: [String: RedisValue] = [:]
    var info: RedisValue = .bulk("# Server\r\nredis_version:8.12.0\r\n# Clients\r\nconnected_clients:1\r\n# Memory\r\nnumber_of_cached_scripts:0\r\n# Keyspace\r\n")
    var aclList: RedisValue = .strings("user default on #abc ~* &* +@all")
    var searchIndexes: RedisValue = .array([.bulk("idx")])
    var settings: [String: String] = ["set-max-intset-entries": "512", "hash-max-listpack-entries": "128", "zset-max-listpack-entries": "128",
                                      "hash-max-ziplist-entries": "128", "zset-max-ziplist-entries": "128"]

    /// Keys of a standalone server.
    init(_ keys: [RedisAnalysisFakeKey]) {
        self.keys = ["": keys]
        index = Self.index(self.keys)
    }

    /// Keys per node.
    init(byNode keys: [RedisNode: [RedisAnalysisFakeKey]]) {
        self.keys = Dictionary(uniqueKeysWithValues: keys.map { ($0.key.address, $0.value) })
        index = Self.index(self.keys)
    }

    private static func index(_ keys: [String: [RedisAnalysisFakeKey]]) -> [Data: RedisAnalysisFakeKey] {
        Dictionary(keys.values.flatMap { $0 }.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func keys(on node: RedisNode?) -> [RedisAnalysisFakeKey] {
        if keys.count == 1, let only = keys[""] { return only }
        return node.flatMap { keys[$0.address] } ?? keys.values.flatMap { $0 }
    }

    private func key(_ name: Data, on node: RedisNode?) -> RedisAnalysisFakeKey? {
        index[name]
    }

    func respond(_ command: RedisCommand, node: RedisNode?) -> RedisValue {
        if let answer = overrides[command.description] { return answer }
        let words = command.arguments.map { String(decoding: $0, as: UTF8.self) }
        let name = command.arguments.count > 1 ? command.arguments[1] : Data()
        switch command.name {
        case "DBSIZE": return .integer(Int64(keys(on: node).count))
        case "INFO": return info
        case "ACL": return aclList
        case "FT._LIST": return searchIndexes
        case "CONFIG": return settings[words[2]].map { .strings(words[2], $0) } ?? .array([])
        case "SCAN": return scan(words, node: node)
        case "TYPE": return .simple(key(name, on: node)?.type.rawValue ?? "none")
        case "PTTL": return .integer(key(name, on: node)?.ttl ?? -2)
        case "STRLEN", "HLEN", "LLEN", "SCARD", "ZCARD", "XLEN", "VCARD", "JSON.OBJLEN", "JSON.ARRLEN", "JSON.STRLEN":
            return key(name, on: node).map { .integer($0.length) } ?? .integer(0)
        case "JSON.TYPE": return key(name, on: node).map { .bulk($0.jsonRoot) } ?? .null
        case "TS.INFO": return .array([.bulk("totalSamples"), .integer(key(name, on: node)?.length ?? 0), .bulk("memoryUsage"), .integer(100)])
        case "MEMORY": return key(command.arguments[2], on: node).map { .integer($0.memory) } ?? .null
        case "ZSCAN":
            guard let key = key(name, on: node), let member = key.firstMember else { return .array([.bulk("0"), .array([])]) }
            return .array([.bulk("0"), .array([.bulk(member), .bulk(key.firstScore ?? "1")])])
        case "ZRANGE":
            guard let member = key(name, on: node)?.firstMember else { return .array([]) }
            return .array([.bulk(member)])
        default: return .error(RedisError(message: "ERR not scripted: \(command.description)"))
        }
    }

    /// `SCAN cursor MATCH pattern COUNT n [TYPE t]`, the cursor being an index into the keys.
    private func scan(_ words: [String], node: RedisNode?) -> RedisValue {
        let all = keys(on: node)
        let cursor = Int(words[1]) ?? 0
        var count = 10
        var pattern = "*"
        var type: String?
        var index = 2
        while index + 1 < words.count {
            switch words[index].uppercased() {
            case "COUNT": count = Int(words[index + 1]) ?? 10
            case "MATCH": pattern = words[index + 1]
            case "TYPE": type = words[index + 1]
            default: break
            }
            index += 2
        }
        let end = min(cursor + count, all.count)
        let page = all[min(cursor, all.count)..<end].filter { key in
            Self.matches(String(decoding: key.name, as: UTF8.self), pattern) && (type == nil || key.type.rawValue == type)
        }
        return .array([.bulk(end >= all.count ? "0" : String(end)), .array(page.map { .bulk($0.name) })])
    }

    /// Glob matching with `*` and `?`.
    static func matches(_ text: String, _ pattern: String) -> Bool {
        let text = Array(text)
        let pattern = Array(pattern)
        func match(_ t: Int, _ p: Int) -> Bool {
            if p == pattern.count { return t == text.count }
            if pattern[p] == "*" { return (t...text.count).contains { match($0, p + 1) } }
            guard t < text.count, pattern[p] == "?" || pattern[p] == text[t] else { return false }
            return match(t + 1, p + 1)
        }
        return match(0, 0)
    }

    /// A session that answers as this keyspace.
    func session(server: RedisServerInfo = .scripted(version: RedisVersion(8, 12, 0)), nodes: [RedisNode] = [RedisNode(host: "127.0.0.1", port: 6379)],
                 profile: RedisProfile = RedisProfile()) -> ScriptedRedisSession {
        let keyspace = self
        return ScriptedRedisSession(profile: profile, server: server, nodes: nodes) { command, _, node in keyspace.respond(command, node: node) }
    }
}

enum RedisAnalysisTesting {
    static let connection = RedisProfile.ID(UUID(uuidString: "6F2B8C0E-2C4B-4D84-9E57-3A2B1C0D9E8F")!)

    /// Keys named `prefix0`, `prefix1`… of one type.
    static func keys(_ count: Int, prefix: String, type: RedisKeyType = .string, length: Int64 = 1, memory: Int64 = 64, ttl: Int64 = -1) -> [RedisAnalysisFakeKey] {
        (0..<count).map { RedisAnalysisFakeKey("\(prefix)\($0)", type, length: length, memory: memory, ttl: ttl) }
    }

    /// A sample key for building reports by hand.
    static func key(_ name: String, _ type: RedisKeyType = .string, memory: Int64? = 100, length: Int64? = 1, ttl: Int64 = -1) -> RedisAnalysisKey {
        RedisAnalysisKey(name: Data(name.utf8), type: type, memory: memory, length: length, ttl: ttl)
    }

    /// A node’s part of an analysis, for building reports by hand.
    static func node(_ keys: [RedisAnalysisKey], total: Int64?, address: String = "127.0.0.1", complete: Bool = false) -> RedisAnalysisNodeResult {
        RedisAnalysisNodeResult(node: RedisNode(host: address, port: 6379), totalKeys: total, keys: keys, scanCalls: 1, isComplete: complete, memoryMeasured: true)
    }

    /// A report built from nodes’ samples.
    static func report(_ nodes: [RedisAnalysisNodeResult], options: RedisAnalysisOptions = RedisAnalysisOptions(), createdAt: Date = Date()) -> RedisAnalysisReport {
        RedisAnalysisReport.build(connectionID: connection, createdAt: createdAt, duration: 1, options: options, nodes: nodes, recommendations: [])
    }

    /// A temporary folder, removed by the caller.
    static func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-analysis-\(UUID().uuidString)", isDirectory: true)
    }
}
