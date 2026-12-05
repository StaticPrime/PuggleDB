import Foundation
internal import CSQLite

/// Opens SQLite database files with the SQLite built into PuggleDB (`SQLiteLibrary`), and makes new ones: the app's
/// `RelationalConnecting` for SQLite connections.
///
/// - The file is reached through the profile's bookmark, refreshed when stale, and kept in the session's security scope;
///   SQLite's files beside it (`-wal`, `-shm`, `-journal`) through the sandbox's related items, else the profile's
///   folder bookmark. When they can't be reached, opening throws `SQLiteError` with `.folderAccessNeeded`.
/// - The file's first bytes are checked before SQLite opens it: "SQLite format 3" and an empty file (a new database)
///   pass; anything else is refused in a sentence (`.notADatabase`: not a SQLite database, or encrypted).
/// - Every other failure throws `SQLiteError` with a sentence made from SQLite's extended result code.
public struct SQLiteConnector: RelationalConnecting {
    public init() {}

    /// Opens the file with settings that may not be saved yet, reporting each step (`connecting` while the file opens,
    /// `serverVersion` with SQLite's version, `listingDatabases`), and closes it. Throws the failing step's error after
    /// reporting it.
    public func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        let profile = try Self.profile(of: saved)
        let name = profile.fileName.isEmpty ? "the database file" : "“\(profile.fileName)”"
        progress(ConnectionTestStep(kind: .connecting, outcome: .running, detail: "Opening \(name)"))
        let session: SQLiteClientSession
        do throws(SQLiteError) {
            session = try await SQLiteClientSession.open(profile)
        } catch {
            progress(ConnectionTestStep(kind: .connecting, outcome: .failed, detail: error.serverMessage.message))
            throw error
        }
        let opened = "Opened “\(session.fileURL.lastPathComponent)” in \(SQLiteProfile.abbreviatingHome(session.fileURL.deletingLastPathComponent().path))"
        progress(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: opened + (session.isReadOnly ? ", read-only" : "")))
        progress(ConnectionTestStep(kind: .serverVersion, outcome: .succeeded, detail: "SQLite \(SQLiteLibrary.version)"))
        progress(ConnectionTestStep(kind: .listingDatabases, outcome: .running, detail: "Listing the databases"))
        do {
            let databases = try await session.databases().map(\.name)
            progress(ConnectionTestStep(kind: .listingDatabases, outcome: .succeeded, detail: databases.joined(separator: ", ")))
            await session.disconnect()
            return RelationalTestResult(serverDescription: session.serverDescription, databases: databases)
        } catch {
            progress(ConnectionTestStep(kind: .listingDatabases, outcome: .failed, detail: (error as? LocalizedError)?.errorDescription ?? "\(error)"))
            await session.disconnect()
            throw error
        }
    }

    /// A session for a saved SQLite connection (`open(_:)` on its profile). Throws `DatabaseError.configuration` for a
    /// connection of another kind.
    public func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await SQLiteClientSession.open(Self.profile(of: saved))
    }

    /// Opens a profile's database file: read-write, or read-only when the profile says so (or the file can only be read),
    /// with the profile's busy timeout, foreign keys and attachments.
    public func open(_ profile: SQLiteProfile) async throws -> any SQLiteSession {
        try await SQLiteClientSession.open(profile)
    }

    /// A profile for a database file the person picked (in an open panel, from Finder, or dragged onto PuggleDB), while
    /// PuggleDB has access to it: its bookmark and path, after checking its first bytes. Throws `SQLiteError`
    /// (`.notADatabase`, `.fileAccessNeeded`).
    public func profile(forFileAt url: URL, readOnly: Bool = false) throws -> SQLiteProfile {
        let url = url.standardizedFileURL
        _ = try SQLiteFileAccess.readHeader(of: url)
        let bookmark: Data
        do {
            bookmark = try SQLiteFileAccess.bookmark(url)
        } catch {
            throw SQLiteError(.fileAccessNeeded, message: "PuggleDB couldn’t keep its access to “\(url.lastPathComponent)”. Choose the file again.")
        }
        return SQLiteProfile(fileBookmark: bookmark, path: url.path, isReadOnly: readOnly)
    }

    /// Makes a new, empty SQLite database at `url`, where the person chose in a save panel (replacing a file that's
    /// there, as the panel asked), and returns a profile for it with its bookmark.
    public func createDatabase(at url: URL) async throws -> SQLiteProfile {
        let url = url.standardizedFileURL
        let folder = url.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw SQLiteError(.cantOpen, message: "“\(url.lastPathComponent)” is a folder, not a database file.")
        }
        let presenters = SQLiteRelatedItemPresenter.areNeeded ? await SQLiteRelatedItemPresenter.present(relatedItemsOf: url, writing: true) : []
        defer { SQLiteRelatedItemPresenter.dismiss(presenters) }

        // What a replaced database leaves beside it (a journal, a log) would be read into the new one: it all goes.
        for (index, path) in ([url.path] + SQLiteRelatedItemPresenter.suffixes.map { url.path + $0 }).enumerated() where unlink(path) != 0 {
            let number = errno
            guard number != ENOENT else { continue }
            if number == EPERM {
                throw index == 0
                    ? SQLiteError(.fileAccessNeeded, message: "macOS didn’t let PuggleDB replace “\(url.lastPathComponent)”. Choose the place again.")
                    : SQLiteErrors.folderAccessNeeded(folder, fileName: url.lastPathComponent)
            }
            let reason = String(cString: strerror(number)).lowercased()
            throw SQLiteError(.cantOpen, message: "“\((path as NSString).lastPathComponent)” couldn’t be replaced (\(reason)).")
        }

        let handle = SQLiteHandle(file: SQLiteFileFacts(fileName: url.lastPathComponent, folderToAskFor: folder),
                                  busyTimeoutMilliseconds: SQLiteProfile.defaultBusyTimeoutMilliseconds)
        try await handle.open(filename: url.path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, enforcesForeignKeys: true)
        do {
            // Writes the database's header, so the file is one every app knows as a SQLite database.
            _ = try await handle.rows("PRAGMA user_version = 0")
        } catch {
            await handle.close()
            throw error
        }
        await handle.close()
        return try profile(forFileAt: url)
    }

    private static func profile(of saved: SavedConnection) throws -> SQLiteProfile {
        guard case .sqlite(let profile) = saved.settings else {
            throw DatabaseError.configuration(message: "“\(saved.displayName)” isn’t a SQLite connection.")
        }
        return profile
    }
}
