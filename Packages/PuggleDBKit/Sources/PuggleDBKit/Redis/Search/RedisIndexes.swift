import Foundation

// MARK: Lists of indexes

/// An index whose `FT.INFO` failed while listing, with why.
public struct RedisIndexListFailure: Hashable, Sendable, Identifiable {
    /// The index’s name.
    public var name: String
    /// Why its `FT.INFO` failed.
    public var error: RedisSearchError

    public var id: String { name }

    public init(name: String, error: RedisSearchError) {
        self.name = name
        self.error = error
    }
}

/// Every index with its `FT.INFO`, and the ones whose `FT.INFO` failed (listed, not dropped silently).
public struct RedisIndexList: Hashable, Sendable {
    /// The indexes whose `FT.INFO` was read, in name order.
    public var indexes: [RedisIndexInfo]
    /// The indexes whose `FT.INFO` failed.
    public var failures: [RedisIndexListFailure]

    public init(indexes: [RedisIndexInfo] = [], failures: [RedisIndexListFailure] = []) {
        self.indexes = indexes
        self.failures = failures
    }
}

/// What “View index” and “Make searchable” need for a key: the indexes that read it, and, when none does, a prefix and
/// name for a new one.
public struct RedisIndexCoverage: Hashable, Sendable {
    /// The indexes that read the key (its type is theirs and one of their prefixes starts its name).
    public var indexes: [RedisIndexInfo]
    /// The key’s type as an index would read it; nil for types indexes can’t read (only hashes and JSON can be
    /// searched).
    public var keyType: RedisIndexKeyType?
    /// The prefix a new index would use: the key’s name up to and including its last `:` (empty without one).
    public var suggestedPrefix: String
    /// A name for a new index that no index has yet (`idx:dog`).
    public var suggestedName: String

    public init(indexes: [RedisIndexInfo], keyType: RedisIndexKeyType?, suggestedPrefix: String, suggestedName: String) {
        self.indexes = indexes
        self.keyType = keyType
        self.suggestedPrefix = suggestedPrefix
        self.suggestedName = suggestedName
    }

    /// Whether “Make searchable” applies: no index reads the key, and it’s a hash or JSON document.
    public var canMakeSearchable: Bool { indexes.isEmpty && keyType != nil }
}

/// What creating (or changing) an index did: in a cluster without a search coordinator, the command had to be sent
/// to the other primaries too.
public struct RedisIndexChange: Hashable, Sendable {
    /// The index that was made or changed.
    public var index: String
    /// The primaries that needed the command sent to them as well; empty when the server spread it itself.
    public var alsoSentTo: [RedisNode]

    public init(index: String, alsoSentTo: [RedisNode] = []) {
        self.index = index
        self.alsoSentTo = alsoSentTo
    }
}

// MARK: Indexes

/// Search indexes: listing them (on every primary in a cluster), reading their `FT.INFO`, finding the ones that read a
/// key, and creating, changing and dropping them. Indexes live in database 0 only (the server refuses to make one
/// anywhere else), so these always run there. Server errors come back as `RedisSearchError`, with advice.
public enum RedisIndexes {
    /// The only logical database search indexes can read.
    public static let database = 0

    /// Whether the server has search (`FT.*`).
    public static func isAvailable(on server: RedisServerInfo) -> Bool {
        server.capabilities.search
    }

    /// Whether search can be used in a logical database: only database 0.
    public static func supports(database: Int) -> Bool {
        database == Self.database
    }

    /// Every index’s name, from `FT._LIST` on each primary (an index made without a search coordinator may exist on
    /// some shards only), without repeats, sorted as people read names.
    public static func names(session: any RedisSession) async throws -> [String] {
        var names: [String] = []
        var seen: Set<Data> = []
        for node in await session.primaries {
            let reply: RedisValue
            do {
                reply = try await session.send(RedisCommand("FT._LIST"), database: database, on: node)
            } catch {
                throw RedisSearchError.wrapping(error, command: RedisCommand("FT._LIST"))
            }
            for element in reply.elements ?? [] {
                guard let bytes = element.data, seen.insert(bytes).inserted else { continue }
                names.append(String(decoding: bytes, as: UTF8.self))
            }
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// One index’s `FT.INFO`.
    public static func info(_ index: String, session: any RedisSession) async throws -> RedisIndexInfo {
        let command = RedisCommand("FT.INFO", RedisArgument(index))
        do {
            return try RedisIndexInfo(reply: try await session.send(command, database: database))
        } catch {
            throw RedisSearchError.wrapping(error, command: command)
        }
    }

    /// Every index with its `FT.INFO` (asked for in one pipeline); the ones whose `FT.INFO` failed are listed in
    /// `failures` rather than left out.
    public static func list(session: any RedisSession) async throws -> RedisIndexList {
        let names = try await names(session: session)
        guard !names.isEmpty else { return RedisIndexList() }
        let commands = names.map { RedisCommand("FT.INFO", RedisArgument($0)) }
        let replies = try await session.pipeline(commands, database: database)
        var list = RedisIndexList()
        for (index, name) in names.enumerated() {
            let reply = index < replies.count ? replies[index] : .error(RedisError(message: "ERR no reply"))
            if let error = reply.error {
                list.failures.append(RedisIndexListFailure(name: name, error: RedisSearchError(error, command: commands[index])))
                continue
            }
            do {
                list.indexes.append(try RedisIndexInfo(reply: reply))
            } catch {
                list.failures.append(RedisIndexListFailure(name: name, error: RedisSearchError(RedisError(message: "ERR \(error.localizedDescription)"))))
            }
        }
        return list
    }

    /// The most results a search may return at once (`search-max-search-results` on Redis 8, else `FT.CONFIG GET
    /// MAXSEARCHRESULTS`), read anew on each call; nil when there’s no limit or the server won’t say.
    public static func maxSearchResults(session: any RedisSession) async throws -> Int? {
        if session.server.version >= RedisVersion(8),
           let reply = try? await session.send(RedisCommand("CONFIG", "GET", "search-max-search-results"), database: database),
           let value = configValue(reply) {
            return value
        }
        guard let reply = try? await session.send(RedisCommand("FT.CONFIG", "GET", "MAXSEARCHRESULTS"), database: database) else { return nil }
        return configValue(reply)
    }

    /// Reads a single setting’s value from `CONFIG GET` (`[name, value]` or a map) or `FT.CONFIG GET` (`[[name,
    /// value]]` or a map); nil for -1 (no limit) and anything that isn’t a number.
    static func configValue(_ reply: RedisValue) -> Int? {
        var value: RedisValue?
        if case .map(let pairs) = reply {
            value = pairs.first?.value
        } else if let elements = reply.elements {
            if let inner = elements.first?.elements, inner.count >= 2 {
                value = inner[1]
            } else if elements.count >= 2 {
                value = elements[1]
            }
        }
        guard let number = value.flatMap(RedisSearchReplyReading.integer), number >= 0 else { return nil }
        return Int(number)
    }

    // MARK: Keys and indexes

    /// The indexes among `infos` that read a key of this type.
    public static func indexes(covering key: RedisKey, type: RedisKeyType, in infos: [RedisIndexInfo]) -> [RedisIndexInfo] {
        infos.filter { $0.covers(key, type: type) }
    }

    /// What “View index” and “Make searchable” need for a key: its `TYPE`, then the indexes that read it. Outside
    /// database 0 no index reads anything, and nothing can be made searchable.
    public static func coverage(for key: RedisKey, database keyDatabase: Int, session: any RedisSession) async throws -> RedisIndexCoverage {
        let prefix = suggestedPrefix(for: key)
        guard supports(database: keyDatabase) else {
            return RedisIndexCoverage(indexes: [], keyType: nil, suggestedPrefix: prefix, suggestedName: suggestedName(forPrefix: prefix, keyType: .hash))
        }
        let typeReply = try await session.send(RedisCommand("TYPE", RedisArgument(key.bytes)), database: database)
        let type = RedisKeyType(rawValue: typeReply.string ?? "none")
        let keyType = RedisIndexKeyType(keyType: type)
        let list = try await list(session: session)
        let existing = Set(list.indexes.map(\.name) + list.failures.map(\.name))
        let name = uniqueName(suggestedName(forPrefix: prefix, keyType: keyType ?? .hash), avoiding: existing)
        return RedisIndexCoverage(indexes: indexes(covering: key, type: type, in: list.indexes), keyType: keyType, suggestedPrefix: prefix,
                                  suggestedName: name)
    }

    /// The prefix a new index for this key would read: its name up to and including the last `:` (`dog:12` → `dog:`),
    /// or empty when it has none.
    public static func suggestedPrefix(for key: RedisKey) -> String {
        guard let colon = key.bytes.lastIndex(of: 0x3A) else { return "" }
        return String(decoding: key.bytes[...colon], as: UTF8.self)
    }

    /// A name for a new index reading this prefix: `idx:` and the prefix without its last colon (`dog:` → `idx:dog`),
    /// or `idx:hashes` or `idx:documents` for an index of every key of its type.
    public static func suggestedName(forPrefix prefix: String, keyType: RedisIndexKeyType) -> String {
        var stem = prefix
        while stem.hasSuffix(":") { stem.removeLast() }
        if stem.isEmpty { return keyType == .json ? "idx:documents" : "idx:hashes" }
        return "idx:" + stem
    }

    /// `name`, or `name_2`, `name_3`… — the first that isn’t in `existing`.
    public static func uniqueName(_ name: String, avoiding existing: Set<String>) -> String {
        guard existing.contains(name) else { return name }
        var number = 2
        while existing.contains("\(name)_\(number)") { number += 1 }
        return "\(name)_\(number)"
    }

    // MARK: Making and changing indexes

    /// Creates an index with `FT.CREATE`, and checks the server said OK. In a cluster, it then makes sure every primary
    /// has the index (`FT._LIST` on each) and sends `FT.CREATE` to any that doesn’t: clusters with a search
    /// coordinator (Redis 8, and managed services) spread it themselves; others don’t.
    @discardableResult
    public static func create(_ definition: RedisIndexDefinition, session: any RedisSession) async throws -> RedisIndexChange {
        try await sendExpectingOK(definition.command, session: session)
        return try await spreadToEveryPrimary(definition, session: session)
    }

    /// In a cluster, sends `FT.CREATE` to each primary whose `FT._LIST` lacks the index (one without a search
    /// coordinator doesn’t spread it itself); outside a cluster, does nothing.
    static func spreadToEveryPrimary(_ definition: RedisIndexDefinition, session: any RedisSession) async throws -> RedisIndexChange {
        let command = definition.command
        var change = RedisIndexChange(index: definition.name)
        guard await session.topology.isCluster else { return change }
        for node in await session.primaries {
            let list = try await session.send(RedisCommand("FT._LIST"), database: database, on: node)
            guard !(list.elements ?? []).contains(where: { $0.data == Data(definition.name.utf8) }) else { continue }
            do {
                _ = try await session.send(command, database: database, on: node)
                change.alsoSentTo.append(node)
            } catch let error as RedisError where RedisSearchError(error).kind == .indexExists {
                continue
            } catch {
                throw RedisSearchError.wrapping(error, command: command)
            }
        }
        return change
    }

    /// Adds fields to an index with `FT.ALTER … SCHEMA ADD` (fields can be added, never changed or removed). In a
    /// cluster, any primary whose index lacks the new fields gets the command too.
    @discardableResult
    public static func addFields(_ fields: [RedisIndexField], to index: String, skipInitialScan: Bool = false,
                                 session: any RedisSession) async throws -> RedisIndexChange {
        let command = RedisIndexDefinition.alterCommand(index: index, adding: fields, skipInitialScan: skipInitialScan)
        try await sendExpectingOK(command, session: session)
        var change = RedisIndexChange(index: index)
        guard await session.topology.isCluster else { return change }
        let names = Set(fields.map(\.name))
        for node in await session.primaries {
            let reply = try await session.send(RedisCommand("FT.INFO", RedisArgument(index)), database: database, on: node)
            let info = try RedisIndexInfo(reply: reply)
            guard !names.isSubset(of: Set(info.fields.map(\.name))) else { continue }
            _ = try await session.send(command, database: database, on: node)
            change.alsoSentTo.append(node)
        }
        return change
    }

    /// Drops an index with `FT.DROPINDEX`, deleting its documents too when asked (`DD`). In a cluster, any primary that
    /// still has the index afterwards gets the command too.
    @discardableResult
    public static func drop(_ index: String, deletingDocuments: Bool, session: any RedisSession) async throws -> RedisIndexChange {
        let command = RedisIndexDefinition.dropCommand(index: index, deletingDocuments: deletingDocuments)
        try await sendExpectingOK(command, session: session)
        var change = RedisIndexChange(index: index)
        guard await session.topology.isCluster else { return change }
        for node in await session.primaries {
            let list = try await session.send(RedisCommand("FT._LIST"), database: database, on: node)
            guard (list.elements ?? []).contains(where: { $0.data == Data(index.utf8) }) else { continue }
            do {
                _ = try await session.send(command, database: database, on: node)
                change.alsoSentTo.append(node)
            } catch let error as RedisError where RedisSearchError(error).kind == .unknownIndex {
                continue
            } catch {
                throw RedisSearchError.wrapping(error, command: command)
            }
        }
        return change
    }

    /// A TAG field’s distinct values (`FT.TAGVALS`), sorted byte for byte. They’re lowercased unless the field is
    /// CASESENSITIVE.
    public static func tagValues(index: String, field: String, session: any RedisSession) async throws -> [Data] {
        let command = RedisCommand("FT.TAGVALS", RedisArgument(index), RedisArgument(field))
        do {
            let reply = try await session.send(command, database: database)
            return (reply.elements ?? []).compactMap(\.data).sorted { $0.lexicographicallyPrecedes($1) }
        } catch {
            throw RedisSearchError.wrapping(error, command: command)
        }
    }

    /// Gives an index another name to search it by (`FT.ALIASADD`).
    public static func addAlias(_ alias: String, to index: String, session: any RedisSession) async throws {
        try await sendExpectingOK(RedisCommand("FT.ALIASADD", RedisArgument(alias), RedisArgument(index)), session: session)
    }

    /// Points an alias at another index (`FT.ALIASUPDATE`), adding it when it doesn’t exist.
    public static func updateAlias(_ alias: String, to index: String, session: any RedisSession) async throws {
        try await sendExpectingOK(RedisCommand("FT.ALIASUPDATE", RedisArgument(alias), RedisArgument(index)), session: session)
    }

    /// Removes an alias (`FT.ALIASDEL`); the index stays.
    public static func deleteAlias(_ alias: String, session: any RedisSession) async throws {
        try await sendExpectingOK(RedisCommand("FT.ALIASDEL", RedisArgument(alias)), session: session)
    }

    /// Sends a command that answers OK, in database 0, throwing the server’s error with advice, or an error when the
    /// reply isn’t OK.
    static func sendExpectingOK(_ command: RedisCommand, session: any RedisSession) async throws {
        let reply: RedisValue
        do {
            reply = try await session.send(command, database: database)
        } catch {
            throw RedisSearchError.wrapping(error, command: command)
        }
        guard reply.string?.uppercased() == "OK" else {
            throw RedisSearchError(RedisError(message: "ERR \(command.name) answered \(RedisSearchReplyReading.display(reply)) instead of OK."), command: command)
        }
    }
}
