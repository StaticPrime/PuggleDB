import Foundation

// MARK: Live events

/// Something the user did, or saw, that can bring up a tip.
public enum RedisRecommendationEvent: Hashable, Sendable {
    /// The connection opened: each node’s INFO (every node of a cluster) and the server’s version.
    case connected(infos: [RedisInfo], version: RedisVersion)
    /// A key opened in the key browser, with its length (fields, elements, members) and, when it was measured, its
    /// memory.
    case keyOpened(key: Data, type: RedisKeyType, length: Int64?, memory: Int64?)
    /// A sorted set’s members loaded in the key browser, with their scores.
    case sortedSetLoaded(key: Data, members: [Data], scores: [Double])
    /// A string’s value loaded in the key browser.
    case stringLoaded(key: Data, value: Data)
    /// A page of the key list loaded: the database’s key count (in a cluster, every primary’s added up), the first
    /// JSON key on the page, and how many search indexes the server has (nil when it couldn’t say).
    case keyListLoaded(totalKeys: Int64?, jsonKey: Data?, searchIndexCount: Int?)
    /// The user switched logical databases.
    case databaseSwitched(from: Int, to: Int)
    /// A command was run, in the CLI or elsewhere.
    case commandRun(arguments: [Data], inCLI: Bool)
}

/// Checking the tips: over a Database Analysis’ sample, and as the user works.
public enum RedisRecommendations {
    /// The commands whose results show better in the Workbench than in the CLI.
    public static let workbenchCommands: Set<String> = ["FT.INFO", "FT.SEARCH", "FT.AGGREGATE", "FT.PROFILE", "FT.EXPLAIN", "TS.RANGE", "TS.MRANGE"]

    /// The tips an event brings up. Nothing is sent to the server.
    public static func live(_ event: RedisRecommendationEvent) -> [RedisRecommendation] {
        let limits = RedisRecommendationThresholds.self
        switch event {
        case .connected(let infos, let version):
            var tips: [RedisRecommendation] = []
            if let scripts = infos.compactMap({ $0.int("number_of_cached_scripts") }).max(), scripts > limits.cachedScripts {
                tips.append(RedisRecommendation(rule: .luaScriptCache, measured: scripts))
            }
            if let clients = infos.compactMap({ $0.int("connected_clients") }).max(), clients > limits.connectedClients {
                tips.append(RedisRecommendation(rule: .manyConnectedClients, measured: clients))
            }
            if version < limits.version {
                tips.append(RedisRecommendation(rule: .upgradeRedis, version: version.description))
            }
            return tips
        case .keyOpened(let key, let type, let length, let memory):
            switch type {
            case .hash where (length ?? 0) > limits.bigHashFields: return [RedisRecommendation(rule: .bigHashes, exampleKey: key, measured: length)]
            case .string where (memory ?? 0) > limits.bigStringBytes: return [RedisRecommendation(rule: .bigStrings, exampleKey: key, measured: memory)]
            case .set where (length ?? 0) > limits.bigSet: return [RedisRecommendation(rule: .bigSets, exampleKey: key, measured: length)]
            case .list where (length ?? 0) > limits.longList: return [RedisRecommendation(rule: .listCompression, exampleKey: key, measured: length)]
            default: return []
            }
        case .sortedSetLoaded(let key, let members, let scores):
            let found = members.contains { looksLikeTimestamp(String(decoding: $0, as: UTF8.self)) } || scores.contains { looksLikeTimestamp(RedisArgument.text($0)) }
            return found ? [RedisRecommendation(rule: .timeSeries, exampleKey: key)] : []
        case .stringLoaded(let key, let value):
            return holdsJSONObjectOrArray(value) ? [RedisRecommendation(rule: .jsonStrings, exampleKey: key)] : []
        case .keyListLoaded(let totalKeys, let jsonKey, let indexes):
            var tips: [RedisRecommendation] = []
            if let totalKeys, totalKeys > limits.totalKeys { tips.append(RedisRecommendation(rule: .shorterKeyNames, measured: totalKeys)) }
            if let jsonKey, (indexes ?? 0) == 0 { tips.append(RedisRecommendation(rule: .searchJSON, exampleKey: jsonKey)) }
            return tips
        case .databaseSwitched(let from, let to):
            return from != to ? [RedisRecommendation(rule: .logicalDatabases)] : []
        case .commandRun(let arguments, let inCLI):
            guard inCLI, let first = arguments.first else { return [] }
            return workbenchCommands.contains(String(decoding: first, as: UTF8.self).uppercased()) ? [RedisRecommendation(rule: .workbenchViews)] : []
        }
    }

    /// Reads every node’s INFO and checks the tips that come up on connecting: cached scripts, connected clients and
    /// the version. Nodes that refuse INFO are left out; nothing comes up when none answers.
    public static func checkConnection(session: any RedisSession) async -> [RedisRecommendation] {
        let nodes = await RedisMonitorSupport.everyNode(of: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node in
            RedisInfo(parsing: RedisMonitorSupport.text(try await session.send(RedisCommand("INFO"), database: database, on: node)) ?? "")
        }
        let infos = outcomes.compactMap { try? $0.result.get() }
        let version = infos.first?["redis_version"].flatMap { RedisVersion($0) } ?? session.server.version
        return live(.connected(infos: infos, version: version))
    }

    /// Checks a page of the key list: with more than a million keys, and with a JSON key, whether the server has search
    /// indexes (`FT._LIST`, asked only then).
    public static func checkKeyList(totalKeys: Int64?, keys: [RedisKey], types: [RedisKeyType], database: Int,
                                    session: any RedisSession) async -> [RedisRecommendation] {
        let json = zip(keys, types).first { $0.1 == .json }?.0
        var indexes: Int?
        if json != nil {
            let target = await RedisMonitorSupport.database(database, for: session)
            indexes = (try? await session.send(RedisCommand("FT._LIST"), database: target))?.elements?.count
        }
        return live(.keyListLoaded(totalKeys: totalKeys, jsonKey: json?.bytes, searchIndexCount: indexes))
    }

    // MARK: Over an analysis

    /// The tips a Database Analysis brings up, node by node in order: a tip found on one node isn’t looked for on the
    /// rest, and the password, script cache, logical database and version tips are checked on the first node only.
    static func analysis(_ nodes: [RedisRecommendationEvidence], totalKeys: Int64?, isCluster: Bool,
                         serverVersion: RedisVersion) -> [RedisRecommendation] {
        let limits = RedisRecommendationThresholds.self
        var found: [RedisRecommendation] = []
        var seen: Set<RedisRecommendationRule> = []
        func add(_ recommendation: RedisRecommendation) {
            if seen.insert(recommendation.rule).inserted { found.append(recommendation) }
        }
        func first(_ keys: [RedisAnalysisKey], _ type: RedisKeyType, _ test: (RedisAnalysisKey) -> Bool) -> RedisAnalysisKey? {
            keys.first { $0.type == type && test($0) }
        }
        for (index, node) in nodes.enumerated() {
            let keys = node.keys
            if index == 0 {
                if let rules = node.aclRules, rules.contains(where: allowsSignInWithoutPassword) { add(RedisRecommendation(rule: .passwordProtection)) }
                if let scripts = node.info?.int("number_of_cached_scripts"), scripts > limits.cachedScripts {
                    add(RedisRecommendation(rule: .luaScriptCache, measured: scripts))
                }
                if !isCluster, let keyspace = node.info?.keyspace {
                    let used = keyspace.filter { $0.keys > 0 }.count
                    if used > 1 { add(RedisRecommendation(rule: .logicalDatabases, measured: Int64(used))) }
                }
                let version = node.info?["redis_version"].flatMap { RedisVersion($0) } ?? serverVersion
                if version < limits.version { add(RedisRecommendation(rule: .upgradeRedis, version: version.description)) }
                if let totalKeys, totalKeys > limits.totalKeys { add(RedisRecommendation(rule: .shorterKeyNames, measured: totalKeys)) }
            }
            if let key = first(keys, .hash, { ($0.length ?? 0) > limits.bigHashFields }) {
                add(RedisRecommendation(rule: .bigHashes, exampleKey: key.name, measured: key.length))
            }
            if let key = first(keys, .string, { ($0.memory ?? 0) > limits.bigStringBytes }) {
                add(RedisRecommendation(rule: .bigStrings, exampleKey: key.name, measured: key.memory))
            }
            if let key = first(keys, .set, { ($0.length ?? 0) > limits.bigSet }) {
                add(RedisRecommendation(rule: .bigSets, exampleKey: key.name, measured: key.length))
            }
            if let clients = node.info?.int("connected_clients"), clients > limits.connectedClients {
                add(RedisRecommendation(rule: .manyConnectedClients, measured: clients))
            }
            let small = keys.filter { $0.type == .string && $0.memory.map { $0 < limits.smallStringBytes } == true }
            if small.count >= limits.smallStrings {
                add(RedisRecommendation(rule: .smallStringsToHashes, exampleKey: small[0].name, measured: Int64(small.count)))
            }
            if let setting = node.setMaxIntsetEntries, let key = first(keys, .set, { ($0.length ?? 0) > setting }) {
                add(RedisRecommendation(rule: .setIntsetEncoding, exampleKey: key.name, measured: key.length, limit: setting))
            }
            if let setting = node.hashMaxEntries, let key = first(keys, .hash, { ($0.length ?? 0) > setting }) {
                add(RedisRecommendation(rule: .hashEncoding, exampleKey: key.name, measured: key.length, limit: setting))
            }
            if let key = first(keys, .list, { ($0.length ?? 0) > limits.longList }) {
                add(RedisRecommendation(rule: .listCompression, exampleKey: key.name, measured: key.length))
            }
            if let setting = node.sortedSetMaxEntries, let key = first(keys, .sortedSet, { ($0.length ?? 0) > setting }) {
                add(RedisRecommendation(rule: .sortedSetEncoding, exampleKey: key.name, measured: key.length, limit: setting))
            }
            if let key = node.timestampSortedSet { add(RedisRecommendation(rule: .timeSeries, exampleKey: key)) }
            if let key = node.indexSortedSet { add(RedisRecommendation(rule: .searchIndexes, exampleKey: key)) }
            if (node.searchIndexCount ?? 0) == 0 {
                if let key = keys.first(where: { $0.type == .json }) { add(RedisRecommendation(rule: .searchJSON, exampleKey: key.name)) }
                let records = keys.filter { $0.type == .hash && ($0.length ?? 0) > limits.searchHashFields }.count
                if records > limits.searchHashes { add(RedisRecommendation(rule: .searchHashes, measured: Int64(records))) }
            }
        }
        return RedisRecommendation.sorted(found)
    }

    /// Whether an `ACL LIST` line is an enabled user who needs no password: `user default on nopass …`. A user that’s
    /// off can’t sign in at all, so it doesn’t count.
    static func allowsSignInWithoutPassword(_ rule: String) -> Bool {
        let words = rule.split(separator: " ").map(String.init)
        guard words.count >= 3, words[0] == "user", words[2] == "on" else { return false }
        return words.dropFirst(3).contains("nopass")
    }

    // MARK: Telling values apart

    /// Whether text looks like a timestamp: a whole number of exactly 10, 13, 16 or 19 digits (seconds, milliseconds,
    /// microseconds or nanoseconds since 1970), perhaps followed by one separator and more digits ("1700000000.25",
    /// "1700000000000-0"); or text that isn’t a number and reads as a date in a common format ("2026-11-28",
    /// "2026-11-28T09:30:00Z", "Sat, 28 Nov 2026 09:30:00 GMT", "Nov 28, 2026").
    public static func looksLikeTimestamp(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        let isDigit = { (byte: UInt8) in byte >= 0x30 && byte <= 0x39 }
        let leading = bytes.prefix(while: isDigit).count
        if [10, 13, 16, 19].contains(leading) {
            if leading == bytes.count { return true }
            let rest = bytes[(leading + 1)...]
            if !rest.isEmpty, rest.allSatisfy(isDigit) { return true }
        }
        guard Double(text.trimmingCharacters(in: .whitespaces)) == nil else { return false }
        return looksLikeDate(bytes)
    }

    /// Dates in the shapes data most often holds them.
    static func looksLikeDate(_ bytes: [UInt8]) -> Bool {
        guard (8...64).contains(bytes.count) else { return false }
        let text = String(decoding: bytes, as: UTF8.self)
        func number(_ range: Range<Int>) -> Int? {
            guard range.upperBound <= bytes.count, bytes[range].allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            return Int(String(decoding: bytes[range], as: UTF8.self))
        }
        // 2026-11-28, 2026/11/28, optionally followed by a time: 2026-11-28T09:30, 2026-11-28 09:30:00.123Z
        if bytes.count >= 10, number(0..<4) != nil, bytes[4] == bytes[7], bytes[4] == 0x2D || bytes[4] == 0x2F,
           let month = number(5..<7), let day = number(8..<10), (1...12).contains(month), (1...31).contains(day) {
            if bytes.count == 10 { return true }
            if bytes[10] == 0x54 || bytes[10] == 0x20, bytes.count >= 16, let hour = number(11..<13), bytes[13] == 0x3A, let minute = number(14..<16),
               hour < 24, minute < 60 {
                return true
            }
            return false
        }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        let words = text.lowercased().split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
        // Sat, 28 Nov 2026 09:30:00 GMT
        if words.count >= 4, words[0].count == 3, let day = Int(words[1]), (1...31).contains(day), months.contains(String(words[2].prefix(3))),
           words[3].count == 4, Int(words[3]) != nil {
            return true
        }
        // Nov 28, 2026 and November 28, 2026
        if words.count >= 3, months.contains(String(words[0].prefix(3))), words[0].count >= 3, let day = Int(words[1]), (1...31).contains(day),
           words[2].count == 4, Int(words[2]) != nil {
            return true
        }
        return false
    }

    /// Whether a value is a JSON object or array (not a lone string or number).
    static func holdsJSONObjectOrArray(_ value: Data) -> Bool {
        guard value.count >= 2, value.count <= RedisRecommendationThresholds.jsonCheckBytes,
              let first = value.first(where: { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }), first == 0x7B || first == 0x5B else { return false }
        return (try? JSONSerialization.jsonObject(with: value)) != nil
    }
}

/// What the analysis found on one node, for the tips.
struct RedisRecommendationEvidence: Sendable {
    var keys: [RedisAnalysisKey] = []
    var info: RedisInfo?
    /// `ACL LIST`’s lines (the first node only; nil when refused or before Redis 6).
    var aclRules: [String]?
    var setMaxIntsetEntries: Int64?
    var hashMaxEntries: Int64?
    var sortedSetMaxEntries: Int64?
    /// Search indexes (`FT._LIST`); nil when it failed.
    var searchIndexCount: Int?
    /// The first sorted set whose first member or score looks like a timestamp.
    var timestampSortedSet: Data?
    /// The first sorted set whose first member names a hash or a JSON document.
    var indexSortedSet: Data?
}

// MARK: State

/// The tips list of one connection, kept on this Mac: each tip appears once (a tip that comes up again while it’s
/// listed isn’t added twice), newest first, unread until the list is read. Hiding keeps a tip off the list for good
/// (it’s never added again, unless shown again); snoozing takes it off until a date, after which it can come back the
/// next time it applies. Nothing about it is ever sent anywhere.
public struct RedisRecommendationState: Hashable, Sendable, Codable {
    /// A tip on the list.
    public struct Entry: Hashable, Sendable, Codable, Identifiable {
        /// The tip.
        public var recommendation: RedisRecommendation
        /// When it was added to the list.
        public var addedAt: Date
        /// Whether the list has been read since.
        public var isRead: Bool
        /// Whether the user hid it.
        public var isHidden: Bool

        public var id: RedisRecommendationRule { recommendation.rule }

        public init(recommendation: RedisRecommendation, addedAt: Date, isRead: Bool = false, isHidden: Bool = false) {
            self.recommendation = recommendation
            self.addedAt = addedAt
            self.isRead = isRead
            self.isHidden = isHidden
        }
    }

    /// A tip taken off the list until a date.
    public struct Snooze: Hashable, Sendable, Codable {
        /// The tip’s rule.
        public var rule: RedisRecommendationRule
        /// When it may come back.
        public var until: Date

        public init(rule: RedisRecommendationRule, until: Date) {
            self.rule = rule
            self.until = until
        }
    }

    /// The tips listed, newest first, hidden ones included.
    public private(set) var entries: [Entry]
    /// Tips taken off the list until a date.
    public private(set) var snoozes: [Snooze]

    public init(entries: [Entry] = [], snoozes: [Snooze] = []) {
        self.entries = entries
        self.snoozes = snoozes
    }

    /// Unread tips that aren’t hidden: the number on the tips button.
    public var unreadCount: Int { entries.filter { !$0.isRead && !$0.isHidden }.count }

    /// Whether any tip is hidden (so “Show Hidden” is worth offering).
    public var hasHiddenEntries: Bool { entries.contains { $0.isHidden } }

    /// The tips to list: without hidden ones unless asked.
    public func visibleEntries(showingHidden: Bool = false) -> [Entry] {
        entries.filter { showingHidden || !$0.isHidden }
    }

    /// Adds the tips not on the list yet, unread and at the top, in the order lists show them; a tip snoozed until after
    /// `date` waits. Returns the tips added.
    @discardableResult
    public mutating func add(_ recommendations: [RedisRecommendation], at date: Date = Date()) -> [RedisRecommendation] {
        snoozes.removeAll { $0.until <= date }
        var added: [RedisRecommendation] = []
        for recommendation in RedisRecommendation.sorted(recommendations) where !recommendation.rule.isRetired {
            guard !entries.contains(where: { $0.recommendation.rule == recommendation.rule }),
                  !snoozes.contains(where: { $0.rule == recommendation.rule }),
                  !added.contains(where: { $0.rule == recommendation.rule }) else { continue }
            added.append(recommendation)
        }
        entries.insert(contentsOf: added.map { Entry(recommendation: $0, addedAt: date) }, at: 0)
        return added
    }

    /// Marks every tip read, as when the list closes.
    public mutating func markAllRead() {
        for index in entries.indices { entries[index].isRead = true }
    }

    /// Marks one tip read.
    public mutating func markRead(_ rule: RedisRecommendationRule) {
        if let index = entries.firstIndex(where: { $0.recommendation.rule == rule }) { entries[index].isRead = true }
    }

    /// Hides a tip, or shows it again.
    public mutating func setHidden(_ hidden: Bool, for rule: RedisRecommendationRule) {
        if let index = entries.firstIndex(where: { $0.recommendation.rule == rule }) { entries[index].isHidden = hidden }
    }

    /// Takes a tip off the list until `date`; after that it comes back the next time it applies (pass now to let it
    /// come back at once).
    public mutating func snooze(_ rule: RedisRecommendationRule, until date: Date) {
        entries.removeAll { $0.recommendation.rule == rule }
        snoozes.removeAll { $0.rule == rule }
        snoozes.append(Snooze(rule: rule, until: date))
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey { case entries, snoozes }

    /// Tips of rules this version doesn’t know (from a newer PuggleDB) are left out rather than losing the list.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entries = (try container.decodeIfPresent([Lenient<Entry>].self, forKey: .entries) ?? []).compactMap(\.value)
        snoozes = (try container.decodeIfPresent([Lenient<Snooze>].self, forKey: .snoozes) ?? []).compactMap(\.value)
    }

    private struct Lenient<Value: Decodable>: Decodable {
        var value: Value?

        init(from decoder: any Decoder) throws {
            value = try? Value(from: decoder)
        }
    }
}
