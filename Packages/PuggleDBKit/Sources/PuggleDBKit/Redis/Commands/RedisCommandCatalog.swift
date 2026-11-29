import CryptoKit
import Foundation

// MARK: Command catalog

/// Every command a server has, with its documentation: what the Command Helper lists and searches, what completions
/// and argument hints walk, and what tells the Workbench which commands are containers or about the whole server.
///
/// It comes from the server itself: `COMMAND` for every command’s traits, and `COMMAND DOCS` (Redis 7.0 and later)
/// for summaries, versions, groups, complexity, history, deprecation and argument trees, module commands included
/// on Redis 8. For older servers PuggleDB adds its own grammar for common commands. Nothing is fetched from anywhere
/// else, and commands the server doesn’t have never appear.
public struct RedisCommandCatalog: Hashable, Sendable {
    /// The server version it was read from.
    public var serverVersion: RedisVersion
    /// The modules the server had loaded.
    public var modules: [RedisModule]
    /// Every command and subcommand, by full name, sorted.
    public private(set) var commands: [RedisCommandDoc]
    private var index: [String: Int]

    public init(serverVersion: RedisVersion, modules: [RedisModule] = [], commands: [RedisCommandDoc]) {
        self.serverVersion = serverVersion
        self.modules = modules
        self.commands = commands.sorted { $0.name < $1.name }
        index = Dictionary(self.commands.enumerated().map { ($0.element.name, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }

    /// The catalog for a server, read from its replies to `COMMAND` and `COMMAND DOCS` (either may be missing, when
    /// the server refused it or is too old). Servers before Redis 7.0 get PuggleDB’s own grammar for common commands.
    public init(commandInfo: RedisValue?, commandDocs: RedisValue?, serverVersion: RedisVersion, modules: [RedisModule] = []) {
        var docs = RedisCommandCatalogReader.commands(info: commandInfo, docs: commandDocs)
        if commandDocs == nil {
            RedisCommandCatalogGrammar.fill(&docs, onlyKnown: commandInfo != nil)
        }
        self.init(serverVersion: serverVersion, modules: modules, commands: Array(docs.values))
    }

    // MARK: Looking up

    /// A command’s documentation by full name, in any case: `set`, `CLIENT LIST`, `client|list`.
    public func doc(named name: String) -> RedisCommandDoc? {
        index[Self.normalizedName(name)].map { commands[$0] }
    }

    /// The documentation for a command as typed: its subcommand’s for a container command (`CLIENT LIST`), else
    /// its own.
    public func doc(for command: RedisCommand) -> RedisCommandDoc? {
        guard let top = doc(named: command.name) else { return nil }
        if !top.subcommands.isEmpty, command.arguments.count > 1,
           let sub = doc(named: top.name + " " + String(decoding: command.arguments[1], as: UTF8.self)) {
            return sub
        }
        return top
    }

    /// The commands that aren’t subcommands, sorted by name.
    public var topLevelCommands: [RedisCommandDoc] { commands.filter { $0.container == nil } }

    /// The groups the catalog’s commands fall into: Redis’s own groups first, then the modules’.
    public var groups: [RedisCommandGroup] {
        Array(Set(commands.filter { !$0.isInternal }.map(\.group))).sorted()
    }

    /// Whether the server has a command (by full name, in any case).
    public func contains(_ name: String) -> Bool { index[Self.normalizedName(name)] != nil }

    /// “client|list” or “client  list” as “CLIENT LIST”.
    static func normalizedName(_ name: String) -> String {
        name.replacingOccurrences(of: "|", with: " ").split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ").uppercased()
    }

    // MARK: Searching

    /// The commands whose name or summary holds the text, best matches first: the exact name, then names whose last
    /// part is the text (`JSON.GET` and `CLIENT GET…` for “get”), names or last parts that start with it, names that
    /// hold it, summaries that hold it, and last those that hold all its words. A group limits
    /// the search; empty text lists the group (or everything). Internal commands are left out unless asked for.
    public func search(_ text: String, in group: RedisCommandGroup? = nil, includingInternal: Bool = false) -> [RedisCommandDoc] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = commands.filter { (includingInternal || !$0.isInternal) && (group == nil || $0.group == group) }
        guard !query.isEmpty else { return candidates }
        let name = Self.normalizedName(query)
        let words = query.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        var scored: [(Int, RedisCommandDoc)] = []
        for doc in candidates {
            let summary = doc.summary.lowercased()
            // The part after a module’s prefix or a container’s name: “GET” in JSON.GET, “LIST” in CLIENT LIST.
            let part = doc.name.split(whereSeparator: { $0 == "." || $0 == " " }).last.map(String.init) ?? doc.name
            let score: Int
            if doc.name == name {
                score = 0
            } else if part == name {
                score = 1
            } else if doc.name.hasPrefix(name) || part.hasPrefix(name) {
                score = 2
            } else if doc.name.contains(name) {
                score = 3
            } else if summary.contains(query.lowercased()) {
                score = 4
            } else if !words.isEmpty, words.allSatisfy({ doc.name.lowercased().contains($0) || summary.contains($0) }) {
                score = 5
            } else {
                continue
            }
            scored.append((score, doc))
        }
        return scored.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1.name < $1.1.name }.map(\.1)
    }

    // MARK: Loading

    /// Reads the catalog from a connected server, or takes it from `cache` when one was read from a server of the
    /// same version with the same modules. In a cluster any primary answers.
    public static func load(from session: any RedisSession, cache: RedisCommandCatalogCache? = .shared) async throws -> RedisCommandCatalog {
        try await load(using: session.runner(database: 0), server: session.server, cache: cache)
    }

    /// Reads the catalog through a runner (`COMMAND`, then `COMMAND DOCS` on Redis 7.0 and later), or from the cache.
    /// A refused `COMMAND DOCS` leaves PuggleDB’s own grammar in its place; if the server refuses both, the catalog is
    /// PuggleDB’s grammar alone. Connection failures are thrown.
    public static func load(using runner: any RedisCommandRunner, server: RedisServerInfo,
                            cache: RedisCommandCatalogCache? = .shared) async throws -> RedisCommandCatalog {
        let key = RedisCommandCatalogCache.key(for: server)
        if let cached = cache?.catalog(for: key) { return cached }
        var info: RedisValue?
        do {
            info = try await runner.send(RedisCommand("COMMAND"))
        } catch is RedisError {
            info = nil
        }
        var docs: RedisValue?
        if server.capabilities.commandDocs || server.version >= RedisVersion(7) {
            do {
                docs = try await runner.send(RedisCommand("COMMAND", "DOCS"))
            } catch is RedisError {
                docs = nil
            }
        }
        let catalog = RedisCommandCatalog(commandInfo: info, commandDocs: docs, serverVersion: server.version, modules: server.modules)
        cache?.store(catalog, for: key)
        return catalog
    }
}

// MARK: Reading replies

/// Reads `COMMAND` and `COMMAND DOCS` replies, in either protocol, into documentation by full name.
enum RedisCommandCatalogReader {
    static func commands(info: RedisValue?, docs: RedisValue?) -> [String: RedisCommandDoc] {
        var result: [String: RedisCommandDoc] = [:]
        for entry in info?.elements ?? [] {
            readInfo(entry, container: nil, into: &result)
        }
        for pair in docs?.pairs ?? [] {
            guard let name = pair.key.string else { continue }
            readDocs(pair.value, name: RedisCommandCatalog.normalizedName(name), container: nil, into: &result)
        }
        // Commands without documentation get a group from their ACL categories or name.
        let ungrouped = result.values.filter { $0.group == .other }
        for doc in ungrouped {
            let containerGroup = doc.container.flatMap { result[$0]?.group }.flatMap { $0 == .other ? nil : $0 }
            result[doc.name]?.group = RedisCommandGroup.module(doc.module, command: doc.name)
                ?? RedisCommandGroup.fromACLCategories(doc.aclCategories)
                ?? containerGroup
                ?? .other
        }
        return result
    }

    /// One `COMMAND` entry: name, arity, flags, first key, last key, step, and from Redis 6 and 7 the ACL categories,
    /// tips, key specifications and subcommands.
    static func readInfo(_ entry: RedisValue, container: String?, into result: inout [String: RedisCommandDoc]) {
        guard let fields = entry.elements, fields.count >= 6, let rawName = fields[0].string else { return }
        let name = RedisCommandCatalog.normalizedName(rawName)
        var doc = result[name] ?? RedisCommandDoc(name: name, container: container)
        doc.container = container
        doc.arity = fields[1].int.map(Int.init)
        doc.flags = strings(fields[2])
        doc.firstKey = fields[3].int.map(Int.init) ?? 0
        doc.lastKey = fields[4].int.map(Int.init) ?? 0
        doc.keyStep = fields[5].int.map(Int.init) ?? 0
        if fields.count > 6 { doc.aclCategories = strings(fields[6]).map { $0.hasPrefix("@") ? String($0.dropFirst()) : $0 } }
        if fields.count > 7 { doc.tips = strings(fields[7]) }
        if fields.count > 8 { doc.keySpecs = (fields[8].elements ?? []).compactMap(keySpec) }
        if fields.count > 9 {
            for sub in fields[9].elements ?? [] {
                readInfo(sub, container: name, into: &result)
                if let subName = sub.elements?.first?.string {
                    let full = RedisCommandCatalog.normalizedName(subName)
                    if !doc.subcommands.contains(full) { doc.subcommands.append(full) }
                }
            }
        }
        result[name] = doc
    }

    static func keySpec(_ value: RedisValue) -> RedisCommandDoc.KeySpec? {
        guard value.pairs != nil else { return nil }
        let begin: RedisCommandDoc.KeySpec.BeginSearch
        let beginSearch = value.field("begin_search")
        let beginSpec = beginSearch?.field("spec")
        switch beginSearch?.field("type")?.string {
        case "index": begin = .index(Int(beginSpec?.field("index")?.int ?? 0))
        case "keyword":
            begin = .keyword(beginSpec?.field("keyword")?.string ?? "", startFrom: Int(beginSpec?.field("startfrom")?.int ?? 1))
        default: begin = .unknown
        }
        let find: RedisCommandDoc.KeySpec.FindKeys
        let findKeys = value.field("find_keys")
        let findSpec = findKeys?.field("spec")
        switch findKeys?.field("type")?.string {
        case "range":
            find = .range(lastKey: Int(findSpec?.field("lastkey")?.int ?? 0), step: Int(findSpec?.field("keystep")?.int ?? 1),
                          limit: Int(findSpec?.field("limit")?.int ?? 0))
        case "keynum":
            find = .keyCount(index: Int(findSpec?.field("keynumidx")?.int ?? 0), firstKey: Int(findSpec?.field("firstkey")?.int ?? 1),
                             step: Int(findSpec?.field("keystep")?.int ?? 1))
        default: find = .unknown
        }
        return RedisCommandDoc.KeySpec(flags: value.field("flags").map(strings) ?? [], notes: value.field("notes")?.string, beginSearch: begin, findKeys: find)
    }

    /// One `COMMAND DOCS` entry and its subcommands.
    static func readDocs(_ value: RedisValue, name: String, container: String?, into result: inout [String: RedisCommandDoc]) {
        var doc = result[name] ?? RedisCommandDoc(name: name, container: container)
        if doc.container == nil { doc.container = container }
        doc.source = .server
        doc.summary = value.field("summary")?.string ?? ""
        doc.since = value.field("since")?.string
        doc.complexity = value.field("complexity")?.string
        doc.module = value.field("module")?.string
        doc.docFlags = value.field("doc_flags").map(strings) ?? []
        doc.deprecatedSince = value.field("deprecated_since")?.string
        doc.replacedBy = value.field("replaced_by")?.string
        doc.history = (value.field("history")?.elements ?? []).compactMap { entry in
            guard let parts = entry.elements, parts.count >= 2, let version = parts[0].string else { return nil }
            return RedisCommandDoc.Change(version: version, text: parts[1].string ?? "")
        }
        let groupName = value.field("group")?.string ?? ""
        if groupName == "module" || doc.module != nil {
            doc.group = RedisCommandGroup.module(doc.module, command: name) ?? .builtIn(groupName)
        } else if !groupName.isEmpty {
            doc.group = .builtIn(groupName)
        }
        doc.arguments = (value.field("arguments")?.elements ?? []).compactMap(argument)
        if let subcommands = value.field("subcommands")?.pairs {
            for pair in subcommands {
                guard let subName = pair.key.string else { continue }
                let full = RedisCommandCatalog.normalizedName(subName)
                readDocs(pair.value, name: full, container: name, into: &result)
                if !doc.subcommands.contains(full) { doc.subcommands.append(full) }
            }
        }
        result[name] = doc
    }

    static func argument(_ value: RedisValue) -> RedisCommandArgument? {
        guard value.pairs != nil, let name = value.field("name")?.string else { return nil }
        let typeName = value.field("type")?.string ?? "string"
        let kind = RedisCommandArgument.Kind(rawValue: typeName) ?? .other
        let flags = value.field("flags").map(strings) ?? []
        return RedisCommandArgument(
            name: name, kind: kind, typeName: typeName, token: value.field("token")?.string, displayText: value.field("display_text")?.string,
            isOptional: flags.contains("optional"), isMultiple: flags.contains("multiple"), repeatsToken: flags.contains("multiple_token"),
            since: value.field("since")?.string, deprecatedSince: value.field("deprecated_since")?.string, summary: value.field("summary")?.string,
            keySpecIndex: value.field("key_spec_index")?.int.map(Int.init),
            arguments: (value.field("arguments")?.elements ?? []).compactMap(argument))
    }

    /// An array or set of strings (flags arrive as status replies in RESP2 and sets in RESP3).
    static func strings(_ value: RedisValue) -> [String] {
        (value.elements ?? []).compactMap(\.string)
    }
}

// MARK: Caching

/// Catalogs already read, by server version and module list, so connecting again (or opening another window) doesn’t
/// read `COMMAND DOCS` again. Kept in memory, and in a folder when one is given.
public final class RedisCommandCatalogCache: Sendable {
    /// The cache the app shares, in memory only.
    public static let shared = RedisCommandCatalogCache()

    private let directory: URL?
    private let memory = LockedValue<[String: RedisCommandCatalog]>([:])

    /// A cache in memory, and, when `directory` is given, in JSON files there (one per server version and module list).
    public init(directory: URL? = nil) {
        self.directory = directory
    }

    /// The key for a server: its name, version and modules (with their versions).
    public static func key(for server: RedisServerInfo) -> String {
        let modules = server.modules.map { $0.name.lowercased() + "@" + ($0.version?.description ?? "") }.sorted().joined(separator: ",")
        return server.serverName + " " + server.version.description + " " + modules
    }

    public func catalog(for key: String) -> RedisCommandCatalog? {
        if let catalog = memory.value[key] { return catalog }
        guard let url = fileURL(for: key), let data = try? Data(contentsOf: url),
              let archive = try? JSONDecoder().decode(RedisCommandCatalogArchive.self, from: data), archive.key == key else { return nil }
        let catalog = archive.catalog
        memory.withLock { $0[key] = catalog }
        return catalog
    }

    public func store(_ catalog: RedisCommandCatalog, for key: String) {
        memory.withLock { $0[key] = catalog }
        guard let directory, let url = fileURL(for: key) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(RedisCommandCatalogArchive(key: key, catalog: catalog)) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Forgets every catalog, in memory and on disk.
    public func removeAll() {
        memory.set([:])
        guard let directory, let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.lastPathComponent.hasPrefix("commands-") && file.pathExtension == "json" {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func fileURL(for key: String) -> URL? {
        guard let directory else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("commands-" + digest.prefix(32) + ".json")
    }
}

/// A catalog as JSON, with the key it was stored under.
struct RedisCommandCatalogArchive: Codable {
    var key: String
    var version: String
    var modules: [Module]
    var commands: [RedisCommandDoc]

    struct Module: Codable {
        var name: String
        var version: String?
    }

    init(key: String, catalog: RedisCommandCatalog) {
        self.key = key
        version = catalog.serverVersion.description
        modules = catalog.modules.map { Module(name: $0.name, version: $0.version?.description) }
        commands = catalog.commands
    }

    var catalog: RedisCommandCatalog {
        RedisCommandCatalog(serverVersion: RedisVersion(version) ?? RedisVersion(0),
                            modules: modules.map { RedisModule(name: $0.name, version: $0.version.flatMap(RedisVersion.init)) },
                            commands: commands)
    }
}
