import Foundation
import PuggleDBKit

/// How the key list shows keys: a list with columns, or a tree of folders split on the connection's delimiters.
enum RedisBrowserViewMode: String, Codable, CaseIterable {
    case list, tree
}

/// What the Browser remembers about one connection's logical database between launches: whether it showed a list or
/// a tree, the tree's open folders, the patterns and queries used last, and how often the key list refreshes itself.
struct RedisBrowserPlaceMemory: Codable, Hashable {
    /// The most recent patterns (and queries) kept.
    static let recentLimit = 10

    var viewMode: RedisBrowserViewMode?
    /// The open folders, each as its parts in hex joined by "/" (names needn't be UTF-8).
    var expandedFolders: [String] = []
    var recentPatterns: [String] = []
    var recentQueries: [String] = []
    /// Seconds between the key list's automatic refreshes.
    var refreshInterval: Double?

    /// The open folders as the tree knows them.
    var folders: Set<RedisKeyTree.FolderID> {
        Set(expandedFolders.compactMap { text -> RedisKeyTree.FolderID? in
            let segments = text.split(separator: "/", omittingEmptySubsequences: false).map { RedisTextEscaping.data(fromHex: String($0)) }
            guard !segments.isEmpty, segments.allSatisfy({ $0 != nil }) else { return nil }
            return RedisKeyTree.FolderID(segments: segments.compactMap { $0 })
        })
    }

    mutating func setFolders(_ folders: Set<RedisKeyTree.FolderID>) {
        expandedFolders = folders.map { $0.segments.map { RedisTextEscaping.hex($0) }.joined(separator: "/") }.sorted()
    }

    /// Puts a pattern (or query) first in a recent list, once, keeping the most recent `recentLimit`.
    static func remembering(_ text: String, in list: [String]) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "*" else { return list }
        return Array(([trimmed] + list.filter { $0 != trimmed }).prefix(recentLimit))
    }
}

/// Where the Browser keeps each connection's database's `RedisBrowserPlaceMemory`: in the app's settings, as JSON.
@MainActor
enum RedisBrowserMemory {
    private static var cache: [ObjectIdentifier: [String: RedisBrowserPlaceMemory]] = [:]

    private static func key(_ connection: ConnectionProfile.ID, _ database: Int) -> String {
        "\(connection.rawValue.uuidString)/\(database)"
    }

    private static func all(_ settings: AppSettings) -> [String: RedisBrowserPlaceMemory] {
        if let cached = cache[ObjectIdentifier(settings)] { return cached }
        let decoded = (try? JSONDecoder().decode([String: RedisBrowserPlaceMemory].self, from: settings.redisBrowserMemory)) ?? [:]
        cache[ObjectIdentifier(settings)] = decoded
        return decoded
    }

    /// What's remembered about a connection's database (nothing yet, the first time).
    static func place(_ connection: ConnectionProfile.ID, database: Int, in settings: AppSettings) -> RedisBrowserPlaceMemory {
        all(settings)[key(connection, database)] ?? RedisBrowserPlaceMemory()
    }

    /// Changes what's remembered about a connection's database.
    static func update(_ connection: ConnectionProfile.ID, database: Int, in settings: AppSettings,
                       _ change: (inout RedisBrowserPlaceMemory) -> Void) {
        var places = all(settings)
        var place = places[key(connection, database)] ?? RedisBrowserPlaceMemory()
        let before = place
        change(&place)
        guard place != before else { return }
        places[key(connection, database)] = place
        cache[ObjectIdentifier(settings)] = places
        if let data = try? JSONEncoder().encode(places) { settings.redisBrowserMemory = data }
    }
}
