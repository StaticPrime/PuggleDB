import Foundation
import Testing
@testable import PuggleDBKit

/// The tips: every rule’s limit on both sides, over an analysis and as the user works, their order, their words, and
/// the tips list kept on this Mac.
@Suite("Redis recommendations", .timeLimit(.minutes(1)))
struct RedisRecommendationTests {
    private typealias T = RedisAnalysisTesting

    private static func node(_ keys: [RedisAnalysisKey] = [], info: String = "", acl: [String]? = nil, setLimit: Int64? = nil, hashLimit: Int64? = nil,
                             sortedSetLimit: Int64? = nil, indexes: Int? = 1, timestamp: String? = nil, index: String? = nil) -> RedisRecommendationEvidence {
        RedisRecommendationEvidence(keys: keys, info: RedisInfo(parsing: info), aclRules: acl, setMaxIntsetEntries: setLimit, hashMaxEntries: hashLimit,
                                    sortedSetMaxEntries: sortedSetLimit, searchIndexCount: indexes, timestampSortedSet: timestamp.map { Data($0.utf8) },
                                    indexSortedSet: index.map { Data($0.utf8) })
    }

    private static func found(_ nodes: [RedisRecommendationEvidence], total: Int64? = nil, cluster: Bool = false,
                              version: RedisVersion = RedisVersion(8, 12, 0)) -> [RedisRecommendation] {
        RedisRecommendations.analysis(nodes, totalKeys: total, isCluster: cluster, serverVersion: version)
    }

    private static func rules(_ nodes: [RedisRecommendationEvidence], total: Int64? = nil, cluster: Bool = false,
                              version: RedisVersion = RedisVersion(8, 12, 0)) -> Set<RedisRecommendationRule> {
        Set(found(nodes, total: total, cluster: cluster, version: version).map(\.rule))
    }

    // MARK: Over an analysis

    @Test("A user who can sign in without a password brings up the password tip; a user who’s off, or has a password, doesn’t")
    func password() {
        #expect(Self.rules([Self.node(acl: RedisToolsFixtures.redis8ACLList.elements!.compactMap(\.string))]) == [.passwordProtection])
        #expect(Self.rules([Self.node(acl: RedisToolsFixtures.redis62ACLListWithUser.elements!.compactMap(\.string))]) == [.passwordProtection])
        #expect(Self.rules([Self.node(acl: ["user default off nopass ~* &* +@all"])]).isEmpty)
        #expect(Self.rules([Self.node(acl: ["user default on #2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b ~* +@all"])]).isEmpty)
        #expect(Self.rules([Self.node(acl: nil)]).isEmpty, "ACL LIST refused, or Redis before 6")
        #expect(Self.rules([Self.node(acl: ["user default on #a ~*"]), Self.node(acl: ["user default on nopass ~*"])]).isEmpty, "the first node only")
    }

    @Test("More than 10 cached scripts on the first node bring up the script tip")
    func scripts() {
        #expect(Self.rules([Self.node(info: "number_of_cached_scripts:10")]).isEmpty)
        let found = Self.found([Self.node(info: "number_of_cached_scripts:11")])
        #expect(found.map(\.rule) == [.luaScriptCache] && found[0].measured == 11)
        #expect(Self.rules([Self.node(), Self.node(info: "number_of_cached_scripts:50")]).isEmpty, "the first node only")
    }

    @Test("Key limits: hashes over 5,000 fields, strings over 100,000 bytes, sets over 1,000 members, lists over 1,000 elements", arguments: [
        (RedisKeyType.hash, Int64(5_000), Int64(5_001), RedisRecommendationRule.bigHashes, true),
        (.string, 100_000, 100_001, .bigStrings, false),
        (.set, 1_000, 1_001, .bigSets, true),
        (.list, 1_000, 1_001, .listCompression, true),
    ])
    func keyLimits(_ type: RedisKeyType, _ at: Int64, _ over: Int64, _ rule: RedisRecommendationRule, _ byLength: Bool) throws {
        func key(_ value: Int64) -> RedisAnalysisKey { T.key("k", type, memory: byLength ? 100 : value, length: byLength ? value : 1) }
        #expect(!Self.rules([Self.node([key(at)])]).contains(rule))
        let tip = try #require(Self.found([Self.node([key(over)])]).first { $0.rule == rule })
        #expect(tip.exampleKey == Data("k".utf8))
        #expect(tip.measured == over)
    }

    @Test("More than 100 connected clients on any node bring up the connections tip")
    func clients() {
        #expect(Self.rules([Self.node(info: "connected_clients:100")]).isEmpty)
        #expect(Self.rules([Self.node(info: "connected_clients:5"), Self.node(info: "connected_clients:101")]) == [.manyConnectedClients])
    }

    @Test("More than a million keys bring up the key name tip")
    func manyKeys() {
        #expect(Self.rules([Self.node()], total: 1_000_000).isEmpty)
        #expect(Self.rules([Self.node()], total: 1_000_001) == [.shorterKeyNames])
    }

    @Test("Keys in more than one logical database bring up the database tip, outside a cluster and on the first node")
    func logicalDatabases() {
        #expect(Self.rules([Self.node(info: "# Keyspace\r\ndb0:keys=5,expires=0,avg_ttl=0\r\n")]).isEmpty)
        let two = "# Keyspace\r\ndb0:keys=5,expires=0,avg_ttl=0\r\ndb3:keys=1,expires=0,avg_ttl=0\r\n"
        #expect(Self.rules([Self.node(info: two)]) == [.logicalDatabases])
        #expect(Self.rules([Self.node(info: two)], cluster: true).isEmpty)
        #expect(Self.rules([Self.node(), Self.node(info: two)]).isEmpty)
        #expect(Self.rules([Self.node(info: "# Keyspace\r\ndb0:keys=5,expires=0,avg_ttl=0\r\ndb3:keys=0,expires=0,avg_ttl=0\r\n")]).isEmpty)
    }

    @Test("Ten or more strings under 200 bytes bring up the small strings tip, with the first as the example")
    func smallStrings() {
        let nine = (0..<9).map { T.key("s\($0)", .string, memory: 199) }
        #expect(Self.rules([Self.node(nine)]).isEmpty)
        let ten = nine + [T.key("s9", .string, memory: 199)]
        let tip = Self.found([Self.node(ten)]).first
        #expect(tip?.rule == .smallStringsToHashes && tip?.exampleKey == Data("s0".utf8) && tip?.measured == 10)
        #expect(Self.rules([Self.node((0..<10).map { T.key("s\($0)", .string, memory: 200) })]).isEmpty)
    }

    @Test("Collections over the server’s compact-encoding limits bring up the encoding tips, and nothing when the limit can’t be read", arguments: [
        (RedisKeyType.set, RedisRecommendationRule.setIntsetEncoding),
        (.hash, .hashEncoding),
        (.sortedSet, .sortedSetEncoding),
    ])
    func encodings(_ type: RedisKeyType, _ rule: RedisRecommendationRule) throws {
        func node(_ length: Int64, limit: Int64?) -> RedisRecommendationEvidence {
            let keys = [T.key("c", type, length: length)]
            switch type {
            case .set: return Self.node(keys, setLimit: limit)
            case .hash: return Self.node(keys, hashLimit: limit)
            default: return Self.node(keys, sortedSetLimit: limit)
            }
        }
        #expect(!Self.rules([node(128, limit: 128)]).contains(rule))
        let tip = try #require(Self.found([node(129, limit: 128)]).first { $0.rule == rule })
        #expect(tip.limit == 128 && tip.measured == 129 && tip.exampleKey == Data("c".utf8))
        #expect(!Self.rules([node(100_000, limit: nil)]).contains(rule))
    }

    @Test("Sorted sets holding timestamps or naming other keys bring up the time series and search index tips")
    func sortedSets() {
        #expect(Self.rules([Self.node(timestamp: "events")]) == [.timeSeries])
        #expect(Self.rules([Self.node(index: "by-age")]) == [.searchIndexes])
    }

    @Test("Versions before 7.3 bring up the upgrade tip, from the first node’s INFO or else the session’s version")
    func versions() {
        #expect(Self.rules([Self.node(info: "redis_version:7.2.9")]) == [.upgradeRedis])
        #expect(Self.rules([Self.node(info: "redis_version:7.3.0")]).isEmpty)
        #expect(Self.found([Self.node()], version: RedisVersion(6, 2, 24)).first?.version == "6.2.24")
        #expect(Self.rules([Self.node(), Self.node(info: "redis_version:5.0.0")]).isEmpty, "the first node only")
    }

    @Test("Without search indexes, a JSON document brings up the JSON search tip, and more than 50 hashes of more than 2 fields the hash search tip")
    func search() {
        let json = [T.key("doc", .json, length: 3)]
        #expect(Self.rules([Self.node(json, indexes: 0)]) == [.searchJSON])
        #expect(Self.rules([Self.node(json, indexes: nil)]) == [.searchJSON], "FT._LIST failing counts as none")
        #expect(Self.rules([Self.node(json, indexes: 2)]).isEmpty)
        let fifty = (0..<50).map { T.key("h\($0)", .hash, length: 3) }
        #expect(Self.rules([Self.node(fifty, indexes: 0)]).isEmpty)
        #expect(Self.rules([Self.node(fifty + [T.key("h50", .hash, length: 3)], indexes: 0)]) == [.searchHashes])
        #expect(Self.rules([Self.node((0..<60).map { T.key("h\($0)", .hash, length: 2) }, indexes: 0)]).isEmpty)
    }

    @Test("A tip found on one node isn’t looked for on the next, so its example is the first node’s: catches duplicate tips from a cluster")
    func onceAcrossNodes() {
        let found = Self.found([Self.node([T.key("a", .hash, length: 6_000)]), Self.node([T.key("b", .hash, length: 9_000)])])
        #expect(found.map(\.rule) == [.bigHashes])
        #expect(found.first?.exampleKey == Data("a".utf8))
    }

    @Test("Tips come in order: the JSON search tip, the search index tip, the other data type and search tips, then the rest, each group by title")
    func order() {
        let found = Self.found([Self.node([T.key("doc", .json), T.key("s", .set, length: 2_000), T.key("h", .hash, length: 9_000)],
                                          info: "redis_version:7.0.0", indexes: 0, timestamp: "events", index: "idx")])
        #expect(found.map(\.rule) == [.searchJSON, .searchIndexes, .bigSets, .timeSeries, .bigHashes, .upgradeRedis])
    }

    // MARK: Live

    @Test("On connecting: cached scripts on any node, clients on the busiest node, and the version", arguments: [
        ("number_of_cached_scripts:10\r\nconnected_clients:100\r\n", RedisVersion(7, 3, 0), [RedisRecommendationRule]()),
        ("number_of_cached_scripts:11\r\nconnected_clients:101\r\n", RedisVersion(7, 2, 9), [.luaScriptCache, .manyConnectedClients, .upgradeRedis]),
    ])
    func connected(_ info: String, _ version: RedisVersion, _ rules: [RedisRecommendationRule]) {
        let infos = [RedisInfo(parsing: "connected_clients:1\r\n"), RedisInfo(parsing: info)]
        #expect(RedisRecommendations.live(.connected(infos: infos, version: version)).map(\.rule) == rules)
    }

    @Test("Opening a key brings up the tip for its type past the limit", arguments: [
        (RedisKeyType.hash, Int64(5_000), nil as Int64?, false), (.hash, 5_001, nil, true), (.string, 1, 100_000, false), (.string, 1, 100_001, true),
        (.string, 1, nil, false), (.set, 1_000, nil, false), (.set, 1_001, nil, true), (.list, 1_000, nil, false), (.list, 1_001, nil, true),
        (.sortedSet, 1_000_000, nil, false),
    ])
    func keyOpened(_ type: RedisKeyType, _ length: Int64, _ memory: Int64?, _ fires: Bool) {
        let tips = RedisRecommendations.live(.keyOpened(key: Data("k".utf8), type: type, length: length, memory: memory))
        #expect(tips.isEmpty != fires)
        #expect(tips.allSatisfy { $0.exampleKey == Data("k".utf8) })
    }

    @Test("Loaded values bring up the time series and JSON tips; the key list the key name and JSON search tips; switching databases and CLI search commands theirs")
    func liveEvents() {
        let key = Data("k".utf8)
        #expect(RedisRecommendations.live(.sortedSetLoaded(key: key, members: [Data("1700000000".utf8)], scores: [1])).map(\.rule) == [.timeSeries])
        #expect(RedisRecommendations.live(.sortedSetLoaded(key: key, members: [Data("ann".utf8)], scores: [1_700_000_000_000])).map(\.rule) == [.timeSeries])
        #expect(RedisRecommendations.live(.sortedSetLoaded(key: key, members: [Data("ann".utf8)], scores: [3])).isEmpty)
        for value in [#"{"a": 1}"#, " [1, 2]"] {
            #expect(RedisRecommendations.live(.stringLoaded(key: key, value: Data(value.utf8))).map(\.rule) == [.jsonStrings])
        }
        for value in [#""text""#, "42", "{a", ""] {
            #expect(RedisRecommendations.live(.stringLoaded(key: key, value: Data(value.utf8))).isEmpty)
        }
        #expect(RedisRecommendations.live(.keyListLoaded(totalKeys: 1_000_000, jsonKey: nil, searchIndexCount: nil)).isEmpty)
        #expect(RedisRecommendations.live(.keyListLoaded(totalKeys: 1_000_001, jsonKey: key, searchIndexCount: nil)).map(\.rule) == [.shorterKeyNames, .searchJSON])
        #expect(RedisRecommendations.live(.keyListLoaded(totalKeys: 3, jsonKey: key, searchIndexCount: 2)).isEmpty)
        #expect(RedisRecommendations.live(.databaseSwitched(from: 0, to: 1)).map(\.rule) == [.logicalDatabases])
        #expect(RedisRecommendations.live(.databaseSwitched(from: 2, to: 2)).isEmpty)
        #expect(RedisRecommendations.live(.commandRun(arguments: [Data("ft.search".utf8), Data("idx".utf8)], inCLI: true)).map(\.rule) == [.workbenchViews])
        #expect(RedisRecommendations.live(.commandRun(arguments: [Data("FT.SEARCH".utf8)], inCLI: false)).isEmpty)
        #expect(RedisRecommendations.live(.commandRun(arguments: [Data("GET".utf8)], inCLI: true)).isEmpty)
    }

    @Test("The connection check reads every node’s INFO, so cached scripts on a cluster node count: catches the script tip never shown for clusters")
    func connectionCheck() async {
        let session = RedisToolsTesting.clusterSession { command, _, node in
            guard command.name == "INFO", let node else { return RedisToolsTesting.unscripted(command) }
            let info = RedisToolsTesting.clusterInfo[node.address]!
            return node == RedisToolsTesting.replica5 ? RedisToolsTesting.info(info, changing: ["number_of_cached_scripts": "12"]) : info
        }
        #expect(await RedisRecommendations.checkConnection(session: session).map(\.rule) == [.luaScriptCache])
        let quiet = RedisToolsTesting.standalone { _, _, _ in RedisToolsFixtures.redis8Info }
        #expect(await RedisRecommendations.checkConnection(session: quiet).isEmpty)
    }

    @Test("The key list check asks for search indexes only when the page has a JSON document")
    func keyListCheck() async {
        let session = RedisToolsTesting.standalone { _, _, _ in RedisToolsFixtures.redis8SearchIndexList }
        let tips = await RedisRecommendations.checkKeyList(totalKeys: 10, keys: [RedisKey("a"), RedisKey("doc")], types: [.string, .json], database: 0,
                                                           session: session)
        #expect(tips.map(\.rule) == [.searchJSON])
        #expect(tips.first?.exampleKey == Data("doc".utf8))
        #expect(session.sentLines == ["FT._LIST"])
        let plain = RedisToolsTesting.standalone { _, _, _ in .array([]) }
        #expect(await RedisRecommendations.checkKeyList(totalKeys: 10, keys: [RedisKey("a")], types: [.string], database: 0, session: plain).isEmpty)
        #expect(plain.sent.isEmpty)
    }

    @Test("Timestamps are 10, 13, 16 or 19 digits, perhaps with a separator and more digits, or text that reads as a date", arguments: [
        ("1700000000", true), ("1700000000000", true), ("1700000000000000", true), ("1700000000000000000", true), ("17000000000", false),
        ("170000000", false), ("1700000000.25", true), ("1700000000000-0", true), ("1700000000.", false), ("1700000000.x", false),
        ("2026-11-28", true), ("2026/11/28", true), ("2026-11-28T09:30:00Z", true), ("2026-11-28 09:30:00.123", true), ("2026-13-01", false),
        ("2026-11-28T25:00", false), ("Sat, 28 Nov 2026 09:30:00 GMT", true), ("Nov 28, 2026", true), ("November 28, 2026", true), ("hello", false),
        ("12345", false), ("-1700000000", false), ("", false), ("user:1700000000", false),
    ])
    func timestamps(_ text: String, _ looksLike: Bool) {
        #expect(RedisRecommendations.looksLikeTimestamp(text) == looksLike)
    }

    // MARK: Words

    @Test("Every tip has a title and an explanation in PuggleDB’s words, with no links elsewhere, naming the example key and numbers it carries")
    func words() {
        for rule in RedisRecommendationRule.allCases {
            let tip = RedisRecommendation(rule: rule, exampleKey: Data("cart:42".utf8), measured: 12_345, limit: 512, version: "6.2.24")
            #expect(!tip.title.isEmpty && tip.explanation.count > 80)
            for link in ["http", "www.", "tutorial"] {
                #expect(!tip.explanation.contains(link) && !tip.title.contains(link), "\(rule) points somewhere else: \(link)")
            }
        }
        #expect(RedisRecommendation(rule: .bigHashes, exampleKey: Data("cart:42".utf8)).explanation.contains("“cart:42”"))
        #expect(RedisRecommendation(rule: .upgradeRedis, version: "6.2.24").explanation.contains("Redis 6.2.24"))
        #expect(RedisRecommendation(rule: .logicalDatabases).explanation.hasPrefix("Logical databases"), "the live tip has no count")
        #expect(RedisRecommendationRule.passwordProtection.changes == [.configuration] && RedisRecommendationRule.passwordProtection.category == .security)
        #expect(RedisRecommendationRule.upgradeRedis.changes == [.upgrade])
        #expect(RedisRecommendationRule.allCases.count == 21)
        #expect(RedisRecommendationRule.allCases.filter(\.isRetired) == [.shortHashFieldNames])
        #expect(!RedisRecommendationRule.jsonStrings.isCheckedByAnalysis && RedisRecommendationRule.jsonStrings.isCheckedLive)
    }

    // MARK: The tips list

    @Test("Tips are added once each, newest first and unread, and reading the list marks them read")
    func stateAdding() {
        var state = RedisRecommendationState()
        let first = state.add([RedisRecommendation(rule: .bigHashes, exampleKey: Data("a".utf8))], at: Date(timeIntervalSince1970: 1))
        #expect(first.map(\.rule) == [.bigHashes])
        #expect(state.add([RedisRecommendation(rule: .bigHashes, exampleKey: Data("b".utf8))], at: Date(timeIntervalSince1970: 2)).isEmpty)
        state.add([RedisRecommendation(rule: .upgradeRedis), RedisRecommendation(rule: .searchJSON), RedisRecommendation(rule: .shortHashFieldNames)],
                  at: Date(timeIntervalSince1970: 3))
        #expect(state.entries.map(\.id) == [.searchJSON, .upgradeRedis, .bigHashes], "the newest at the top, in the lists’ order; retired tips never")
        #expect(state.entries.last?.recommendation.exampleKey == Data("a".utf8))
        #expect(state.unreadCount == 3)
        state.markRead(.upgradeRedis)
        #expect(state.unreadCount == 2)
        state.markAllRead()
        #expect(state.unreadCount == 0)
    }

    @Test("Hidden tips stay off the list and never come back unless shown again; snoozed tips come back after their date")
    func stateHidingAndSnoozing() {
        var state = RedisRecommendationState()
        state.add([RedisRecommendation(rule: .bigSets), RedisRecommendation(rule: .bigStrings)])
        state.setHidden(true, for: .bigSets)
        #expect(state.visibleEntries().map(\.id) == [.bigStrings])
        #expect(state.visibleEntries(showingHidden: true).count == 2)
        #expect(state.hasHiddenEntries)
        #expect(state.unreadCount == 1, "hidden tips don’t count")
        #expect(state.add([RedisRecommendation(rule: .bigSets)]).isEmpty)
        state.setHidden(false, for: .bigSets)
        #expect(state.visibleEntries().count == 2)

        let now = Date(timeIntervalSince1970: 1_000)
        state.snooze(.bigStrings, until: now.addingTimeInterval(60))
        #expect(!state.entries.contains { $0.id == .bigStrings })
        #expect(state.add([RedisRecommendation(rule: .bigStrings)], at: now.addingTimeInterval(30)).isEmpty)
        #expect(state.add([RedisRecommendation(rule: .bigStrings)], at: now.addingTimeInterval(61)).map(\.rule) == [.bigStrings])
        #expect(state.snoozes.isEmpty)
    }

    @Test("The list saves and reads back, and tips of rules this version doesn’t know are left out rather than losing the list")
    func stateCoding() throws {
        var state = RedisRecommendationState()
        state.add([RedisRecommendation(rule: .bigHashes, exampleKey: Data([0x00, 0xFF]), measured: 6_000)], at: Date(timeIntervalSince1970: 5))
        state.snooze(.upgradeRedis, until: Date(timeIntervalSince1970: 50))
        let data = try JSONEncoder().encode(state)
        #expect(try JSONDecoder().decode(RedisRecommendationState.self, from: data) == state)

        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var entries = try #require(object["entries"] as? [[String: Any]])
        var future = entries[0]
        var recommendation = try #require(future["recommendation"] as? [String: Any])
        recommendation["rule"] = "aRuleFromTheFuture"
        future["recommendation"] = recommendation
        entries.append(future)
        object["entries"] = entries
        let mixed = try JSONDecoder().decode(RedisRecommendationState.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(mixed.entries.map(\.id) == [.bigHashes])
        #expect(try JSONDecoder().decode(RedisRecommendationState.self, from: Data("{}".utf8)).entries.isEmpty)
    }
}
