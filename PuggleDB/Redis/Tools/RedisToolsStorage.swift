import Foundation
import PuggleDBKit

/// Where the Redis tools keep what they save on this Mac, in PuggleDB's own folder (Application Support/PuggleDB/Redis,
/// inside the app's container): Database Analysis reports, a folder per connection, and each connection's tips with
/// which were read, hidden or snoozed. Both name keys, so neither ever leaves this Mac. Sample runs (the self-test,
/// screenshots) keep theirs in a folder of their own that's thrown away.
enum RedisToolsStorage {
    /// The folder: Application Support/PuggleDB/Redis.
    static let folder: URL = {
        #if DEBUG
        if DebugLaunchOptions.usesSampleData { return DebugLaunchOptions.sampleStorage.appendingPathComponent("Redis", isDirectory: true) }
        #endif
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("PuggleDB", isDirectory: true).appendingPathComponent("Redis", isDirectory: true)
    }()

    /// Database Analysis reports: the newest 5 of each connection and logical database.
    static let analysis = RedisAnalysisStore(directory: folder.appendingPathComponent("Analysis", isDirectory: true))

    /// Each connection's tips.
    static let tips = RedisTipsStore(directory: folder.appendingPathComponent("Tips", isDirectory: true))

    /// Forgets what the tools kept about a connection: call it when the connection is deleted.
    static func deleteData(of connection: ConnectionProfile.ID) {
        try? analysis.deleteAll(for: connection)
        tips.delete(connection)
    }
}

/// Keeps each connection's tips list (`RedisRecommendationState`) in a file of its own, named by the connection's ID.
/// A file that can't be read is left alone, and the list starts empty.
nonisolated final class RedisTipsStore: Sendable {
    /// The folder the lists are kept in, made when the first is saved.
    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// A connection's tips list; empty when it has none yet.
    func load(_ connection: ConnectionProfile.ID) -> RedisRecommendationState {
        guard let data = try? Data(contentsOf: file(connection)),
              let state = try? JSONDecoder().decode(RedisRecommendationState.self, from: data) else { return RedisRecommendationState() }
        return state
    }

    /// Saves a connection's tips list.
    func save(_ state: RedisRecommendationState, for connection: ConnectionProfile.ID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(state).write(to: file(connection), options: .atomic)
    }

    /// Removes a connection's tips list.
    func delete(_ connection: ConnectionProfile.ID) {
        try? FileManager.default.removeItem(at: file(connection))
    }

    func file(_ connection: ConnectionProfile.ID) -> URL {
        directory.appendingPathComponent(connection.rawValue.uuidString).appendingPathExtension("json")
    }
}

/// The tools' own preferences, kept in PuggleDB's defaults (sample runs keep theirs apart, starting fresh each time).
enum RedisToolPreferences {
    static var defaults: UserDefaults {
        #if DEBUG
        if DebugLaunchOptions.usesSampleData { return DebugLaunchOptions.sampleDefaults }
        #endif
        return .standard
    }

    /// How often the overview reads the server in front, in seconds: 5 unless changed.
    static var overviewInterval: TimeInterval {
        get {
            let saved = defaults.double(forKey: "RedisOverviewInterval")
            return RedisRefreshInterval.choices.contains(saved) ? saved : RedisOverviewSampler.defaultRefreshInterval
        }
        set { defaults.set(newValue, forKey: "RedisOverviewInterval") }
    }

    /// The unit slow log durations are shown and typed in: milliseconds unless changed.
    static var slowLogUnit: RedisSlowLogUnit {
        get { defaults.string(forKey: "RedisSlowLogUnit").flatMap(RedisSlowLogUnit.init(rawValue:)) ?? .defaultUnit }
        set { defaults.set(newValue.rawValue, forKey: "RedisSlowLogUnit") }
    }

    /// Whether the Profiler leaves out PuggleDB's own commands: yes unless changed.
    static var profilerHidesOwnConnections: Bool {
        get { defaults.object(forKey: "RedisProfilerHidesOwn") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "RedisProfilerHidesOwn") }
    }
}
