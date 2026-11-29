import Foundation

/// A saved report, as the report picker lists it.
public struct RedisAnalysisReportSummary: Hashable, Sendable, Identifiable {
    public var id: UUID
    /// The connection analyzed.
    public var connectionID: RedisProfile.ID
    /// When the analysis started.
    public var createdAt: Date
    /// The logical database analyzed.
    public var database: Int
    /// The delimiter namespaces were found with.
    public var delimiter: String
    /// The pattern keys were filtered by, if any.
    public var pattern: Data?
    /// The type keys were filtered by, if any.
    public var type: RedisKeyType?
    /// Keys in the sample.
    public var keysSampled: Int
    /// Keys in the database when it was analyzed.
    public var totalKeys: Int64?

    public init(id: UUID, connectionID: RedisProfile.ID, createdAt: Date, database: Int, delimiter: String, pattern: Data? = nil, type: RedisKeyType? = nil,
                keysSampled: Int = 0, totalKeys: Int64? = nil) {
        self.id = id
        self.connectionID = connectionID
        self.createdAt = createdAt
        self.database = database
        self.delimiter = delimiter
        self.pattern = pattern
        self.type = type
        self.keysSampled = keysSampled
        self.totalKeys = totalKeys
    }

    /// The summary of a report.
    public init(_ report: RedisAnalysisReport) {
        self.init(id: report.id, connectionID: report.connectionID, createdAt: report.createdAt, database: report.database, delimiter: report.delimiter,
                  pattern: report.pattern, type: report.type, keysSampled: report.keysSampled, totalKeys: report.totalKeys)
    }

    /// Whether keys were filtered by pattern or type.
    public var isFiltered: Bool { pattern != nil || type != nil }
}

/// Keeps Database Analysis reports as files: a folder per connection in the directory the app gives (in its own
/// container, as it keeps other data that names keys), a JSON file per report. Only the newest 5 reports of each
/// connection and logical database are kept; saving a sixth removes the oldest. A file that can’t be read (damaged,
/// or written by a newer PuggleDB) is left alone and isn’t listed.
public final class RedisAnalysisStore: Sendable {
    /// Reports kept for each connection and logical database.
    public static let reportsKept = 5
    static let schemaVersion = 1

    /// The folder reports are kept in.
    public let directory: URL

    /// A store keeping reports in `directory`, made when the first is saved.
    public init(directory: URL) {
        self.directory = directory
    }

    /// Saves a report, then removes the oldest of its connection and database beyond the newest 5. Returns the IDs of
    /// the reports removed.
    @discardableResult
    public func save(_ report: RedisAnalysisReport) throws -> [UUID] {
        let folder = self.folder(for: report.connectionID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try Self.encoder().encode(File(schemaVersion: Self.schemaVersion, report: report))
        try data.write(to: file(report.id, connection: report.connectionID), options: .atomic)
        let older = summaries(for: report.connectionID, database: report.database).dropFirst(Self.reportsKept)
        for summary in older { try? delete(summary.id, connection: report.connectionID) }
        return older.map(\.id)
    }

    /// The saved reports of a connection, newest first: of one logical database, or of all when `database` is nil.
    public func summaries(for connection: RedisProfile.ID, database: Int? = nil) -> [RedisAnalysisReportSummary] {
        let folder = self.folder(for: connection)
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        let decoder = Self.decoder()
        return files.filter { $0.pathExtension == "json" }
            .compactMap { url -> RedisAnalysisReportSummary? in
                guard let data = try? Data(contentsOf: url), let file = try? decoder.decode(SummaryFile.self, from: data),
                      file.schemaVersion <= Self.schemaVersion else { return nil }
                return file.report.summary
            }
            .filter { $0.connectionID == connection && (database == nil || $0.database == database) }
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id.uuidString > $1.id.uuidString }
    }

    /// A saved report.
    public func load(_ id: UUID, connection: RedisProfile.ID) throws -> RedisAnalysisReport {
        let url = file(id, connection: connection)
        guard let data = try? Data(contentsOf: url) else { throw RedisAnalysisStoreError.missing }
        guard let version = try? Self.decoder().decode(VersionOnly.self, from: data).schemaVersion, version <= Self.schemaVersion else {
            throw RedisAnalysisStoreError.newerVersion
        }
        do {
            return try Self.decoder().decode(File.self, from: data).report
        } catch {
            throw RedisAnalysisStoreError.unreadable
        }
    }

    /// The saved report a summary lists.
    public func load(_ summary: RedisAnalysisReportSummary) throws -> RedisAnalysisReport {
        try load(summary.id, connection: summary.connectionID)
    }

    /// Removes a saved report; nothing happens when it’s gone already.
    public func delete(_ id: UUID, connection: RedisProfile.ID) throws {
        let url = file(id, connection: connection)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// Removes every report of a connection, as when the connection is deleted.
    public func deleteAll(for connection: RedisProfile.ID) throws {
        let folder = self.folder(for: connection)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: Files

    func folder(for connection: RedisProfile.ID) -> URL {
        directory.appendingPathComponent(connection.rawValue.uuidString, isDirectory: true)
    }

    func file(_ id: UUID, connection: RedisProfile.ID) -> URL {
        folder(for: connection).appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    private struct File: Codable {
        var schemaVersion: Int
        var report: RedisAnalysisReport
    }

    private struct VersionOnly: Decodable {
        var schemaVersion: Int
    }

    /// Reads just what the picker lists from a report’s file.
    private struct SummaryFile: Decodable {
        var schemaVersion: Int
        var report: SummaryFields
    }

    private struct SummaryFields: Decodable {
        var id: UUID
        var connectionID: RedisProfile.ID
        var createdAt: Date
        var database: Int
        var delimiter: String
        var pattern: Data?
        var type: RedisKeyType?
        var keysSampled: Int
        var totalKeys: Int64?

        var summary: RedisAnalysisReportSummary {
            RedisAnalysisReportSummary(id: id, connectionID: connectionID, createdAt: createdAt, database: database, delimiter: delimiter, pattern: pattern,
                                       type: type, keysSampled: keysSampled, totalKeys: totalKeys)
        }
    }

    /// Dates as Foundation writes them by default, to the full precision a `Date` has, so a report reads back equal to
    /// the one saved and reports made moments apart keep their order.
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        JSONDecoder()
    }
}

/// Why a saved report couldn’t be opened.
public enum RedisAnalysisStoreError: Error, Hashable, Sendable, LocalizedError {
    case missing
    case newerVersion
    case unreadable

    public var errorDescription: String? {
        switch self {
        case .missing: "The report isn’t there anymore. Run a new analysis."
        case .newerVersion: "The report was saved by a newer version of PuggleDB, so this version can’t open it."
        case .unreadable: "The report couldn’t be read. Run a new analysis."
        }
    }
}
