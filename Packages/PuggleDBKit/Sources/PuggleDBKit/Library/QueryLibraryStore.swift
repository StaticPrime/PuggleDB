import Foundation

/// Reads and writes a library file as JSON in Application Support/PuggleDB (in the app's container): the saved
/// queries (`Queries.json`) or the query history (`History.json`).
///
/// As with saved connections, writes are atomic and keep the previous file as a backup, and a file written by a newer
/// version of PuggleDB, or one that can't be read, is moved aside rather than overwritten, with the problem reported.
public final class LibraryFileStore<Contents: Codable & Sendable>: Sendable {
    public static var currentSchemaVersion: Int { 1 }

    public struct LoadResult: Sendable {
        public var contents: Contents?
        /// Set when the file couldn't be read and was moved aside: what went wrong, and where the file is now.
        public var problem: String?
    }

    public let fileURL: URL
    /// "saved queries", "query history": for the problem's sentence.
    private let description: String

    public init(fileURL: URL, description: String) {
        self.fileURL = fileURL
        self.description = description
    }

    /// Application Support/PuggleDB/`name`.
    public static func defaultFileURL(named name: String) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("PuggleDB", isDirectory: true).appendingPathComponent(name)
    }

    /// The file's contents, nil when there's no file yet (or it was moved aside).
    public func load() -> LoadResult {
        guard let data = try? Data(contentsOf: fileURL) else { return LoadResult(contents: nil) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let version = try decoder.decode(VersionOnly.self, from: data).schemaVersion
            guard version <= Self.currentSchemaVersion else {
                return LoadResult(contents: nil, problem: moveAside("Your \(description) were saved by a newer version of PuggleDB."))
            }
            return LoadResult(contents: try decoder.decode(File.self, from: data).contents)
        } catch {
            return LoadResult(contents: nil, problem: moveAside("Your \(description) couldn’t be read."))
        }
    }

    public func save(_ contents: Contents) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(File(schemaVersion: Self.currentSchemaVersion, contents: contents))
        let manager = FileManager.default
        try manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: fileURL.path) {
            let backup = fileURL.deletingPathExtension().appendingPathExtension("backup.json")
            try? manager.removeItem(at: backup)
            try? manager.copyItem(at: fileURL, to: backup)
        }
        try data.write(to: fileURL, options: .atomic)
    }

    private func moveAside(_ reason: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let base = fileURL.deletingPathExtension().lastPathComponent
        let aside = fileURL.deletingLastPathComponent().appendingPathComponent("\(base).unreadable-\(formatter.string(from: Date())).json")
        do {
            try FileManager.default.moveItem(at: fileURL, to: aside)
            return "\(reason) The file was kept as “\(aside.lastPathComponent)” in PuggleDB’s folder, and PuggleDB starts without them."
        } catch {
            return "\(reason) PuggleDB starts without them and won’t change the file."
        }
    }

    private struct VersionOnly: Decodable {
        var schemaVersion: Int
    }

    private struct File: Codable {
        var schemaVersion: Int
        var contents: Contents
    }
}

extension LibraryFileStore where Contents == QueryLibrary {
    /// The saved queries' file: Application Support/PuggleDB/Queries.json.
    public static func savedQueries(at url: URL = defaultFileURL(named: "Queries.json")) -> LibraryFileStore<QueryLibrary> {
        LibraryFileStore(fileURL: url, description: "saved queries")
    }
}

extension LibraryFileStore where Contents == QueryHistory {
    /// The query history's file: Application Support/PuggleDB/History.json.
    public static func history(at url: URL = defaultFileURL(named: "History.json")) -> LibraryFileStore<QueryHistory> {
        LibraryFileStore(fileURL: url, description: "query history")
    }
}
