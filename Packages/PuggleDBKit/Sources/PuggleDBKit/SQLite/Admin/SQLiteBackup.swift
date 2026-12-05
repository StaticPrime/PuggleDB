import Foundation

/// Copies of a SQLite database into another file: with SQLite's online backup API, page by page while the database
/// stays in use, or with VACUUM INTO, a compacted copy without free pages.
///
/// The copy is written in a temporary place of PuggleDB's own (where SQLite may make the files it keeps beside one), then
/// moved to the destination, replacing a file there, so the destination is only ever a whole copy. A write-ahead log or
/// journal an older database left beside the destination is removed first: SQLite would read it into the copy.
public enum SQLiteBackup {
    /// How a copy is made.
    public enum Method: String, Hashable, Sendable, Codable, CaseIterable, Identifiable {
        /// SQLite's online backup API: every page as it is, while other connections go on using the database; it starts
        /// again if another app writes to the database meanwhile. Reports its progress.
        case backup
        /// VACUUM INTO: a compacted copy without free pages, its tables' pages put together; may take longer.
        case vacuumInto

        public var id: Self { self }

        public var displayName: String {
            switch self {
            case .backup: "Backup"
            case .vacuumInto: "VACUUM INTO"
            }
        }
    }

    /// The files SQLite keeps beside a database.
    static let siblingSuffixes = ["-wal", "-shm", "-journal"]

    /// Copies a database of the session (`main`, `temp` or an attached one) into a file at `destination`, replacing a
    /// file there, and returns the copy's size in bytes. `progress` gets the share done, from 0 to 1, as the backup API
    /// goes (VACUUM INTO says nothing until it's done). Throws a sentence for a destination that's the database itself,
    /// `CancellationError` when its task is cancelled, and what SQLite or the file system said.
    @discardableResult
    public static func copy(_ schema: String = "main", to destination: URL, method: Method = .backup, session: any SQLiteSession,
                            progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Int64 {
        let destination = destination.standardizedFileURL
        try await refuseOwnFile(destination, schema: schema, session: session)
        let folder = try temporaryFolder(near: destination)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent(destination.lastPathComponent.isEmpty ? "copy.sqlite" : destination.lastPathComponent)
        try await session.withConnection(to: schema) { connection in
            switch method {
            case .backup:
                guard let connection = connection as? any SQLiteConnection else { throw SQLiteSettingError("A backup needs a SQLite connection.") }
                try await connection.backup(schema, toPath: copy.path) { copied, total in
                    progress(total > 0 ? min(Double(copied) / Double(total), 1) : 1)
                }
            case .vacuumInto:
                _ = try await connection.execute("VACUUM " + SQLiteNames.alwaysQuoted(schema) + " INTO ?1", parameters: [RelationalParameter(value: copy.path)])
            }
        }
        try Task.checkCancellation()
        try place(copy, at: destination)
        progress(1)
        return SQLiteProperties.fileSize(destination.path) ?? 0
    }

    /// Refuses a destination that's a database's own file, or a file SQLite keeps beside it: the same file by any path
    /// (a link, or another letter case), or a name beside it in the same folder.
    static func refuseOwnFile(_ destination: URL, schema: String, session: any SQLiteSession) async throws {
        let files = try await session.query("SELECT file FROM pragma_database_list", in: schema).rows.compactMap { $0.first ?? nil }.filter { !$0.isEmpty }
        let destinationFile = fileIdentity(destination.path)
        let destinationFolder = fileIdentity(destination.deletingLastPathComponent().path)
        let name = destination.lastPathComponent.lowercased()
        for file in files + [session.fileURL.path] {
            let own = URL(fileURLWithPath: file)
            let isOwnFile = destinationFile != nil && destinationFile == fileIdentity(own.path)
            let isBeside = destinationFolder != nil && destinationFolder == fileIdentity(own.deletingLastPathComponent().path)
                && ([""] + siblingSuffixes).contains { name == own.lastPathComponent.lowercased() + $0 }
            if isOwnFile || isBeside {
                throw SQLiteSettingError("A copy can’t replace the database it copies, or the files SQLite keeps beside it. Choose another file.")
            }
        }
    }

    /// A file's device and inode numbers, the same by every path that leads to it; nil when it isn't there.
    static func fileIdentity(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return "\(info.st_dev):\(info.st_ino)"
    }

    /// A new folder of PuggleDB's own for a copy on its way to `destination`: on the destination's volume when macOS
    /// gives one, so moving the copy in place doesn't copy it again.
    static func temporaryFolder(near destination: URL) throws -> URL {
        let base = (try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true))
            ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("PuggleDB SQLite copy " + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Moves a finished copy to its destination, replacing a file there, after removing what SQLite kept beside an older
    /// database of that name.
    static func place(_ copy: URL, at destination: URL) throws {
        let manager = FileManager.default
        for suffix in siblingSuffixes {
            let sibling = destination.path + suffix
            guard manager.fileExists(atPath: sibling) else { continue }
            do {
                try manager.removeItem(atPath: sibling)
            } catch {
                throw SQLiteSettingError("“\(destination.lastPathComponent + suffix)” beside the destination would be read into the copy, and PuggleDB "
                    + "couldn’t remove it. Remove it, or choose another place.")
            }
        }
        if manager.fileExists(atPath: destination.path) {
            do {
                _ = try manager.replaceItemAt(destination, withItemAt: copy)
                return
            } catch {
                // Replacing in place needs the folder; with the file alone it goes, then the copy takes its place.
                try manager.removeItem(at: destination)
            }
        }
        do {
            try manager.moveItem(at: copy, to: destination)
        } catch {
            try manager.copyItem(at: copy, to: destination)
        }
    }
}
