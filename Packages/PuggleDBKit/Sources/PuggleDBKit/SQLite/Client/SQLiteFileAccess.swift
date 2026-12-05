import Foundation

/// PuggleDB's way to a SQLite database file in its sandbox, kept for as long as a session has the file open: the file's
/// bookmark resolved (and made again when stale), its security scope (and its folder's, when the profile has a folder
/// bookmark), and, in the sandbox, a related-item presenter for each file SQLite keeps beside it (`-journal`, `-wal`,
/// `-shm`), which is how the sandbox lets SQLite make them without the folder (`keep(_:)`).
///
/// Reaching the file checks its first bytes, before SQLite opens it: "SQLite format 3" and an empty file (a new
/// database) pass; anything else is refused in one sentence.
///
/// `@unchecked Sendable`: what changes after it's made (the scopes and presenters it gives up) is behind its lock.
final class SQLiteFileAccess: @unchecked Sendable {
    /// The database file, where its bookmark found it.
    let url: URL
    /// The file's bookmark made again, when the saved one was stale; nil when it's the same.
    let renewedFileBookmark: Data?
    /// The folder's bookmark made again, when the saved one was stale; nil when it's the same.
    let renewedFolderBookmark: Data?
    /// PuggleDB has the file's folder (the profile's folder bookmark), so SQLite may make any file beside it.
    let hasFolder: Bool
    /// The file is empty: a new database, which SQLite writes its header to with the first change.
    let isEmpty: Bool
    /// The header says the database keeps its changes in a write-ahead log (`-wal` and `-shm` beside it).
    let isWAL: Bool

    private let lock = NSLock()
    private var scoped: [URL]
    private var presenters: [SQLiteRelatedItemPresenter]

    private init(url: URL, renewedFileBookmark: Data?, renewedFolderBookmark: Data?, hasFolder: Bool, isEmpty: Bool, isWAL: Bool,
                 scoped: [URL]) {
        self.url = url
        self.renewedFileBookmark = renewedFileBookmark
        self.renewedFolderBookmark = renewedFolderBookmark
        self.hasFolder = hasFolder
        self.isEmpty = isEmpty
        self.isWAL = isWAL
        self.scoped = scoped
        presenters = []
    }

    deinit { end() }

    /// The file's name, for sentences: "shop.sqlite".
    var fileName: String { url.lastPathComponent }

    /// The folder to ask for when SQLite can't make its files beside the database: nil when PuggleDB has it already.
    var folderToAskFor: URL? { hasFolder ? nil : url.deletingLastPathComponent() }

    /// Keeps presenters registered for the file's related items until the access ends.
    func keep(_ presenters: [SQLiteRelatedItemPresenter]) {
        lock.withLock { self.presenters += presenters }
    }

    /// Gives up the access: the scopes it started and the presenters it registered. Safe to call more than once.
    func end() {
        let (scoped, presenters) = lock.withLock {
            defer {
                self.scoped = []
                self.presenters = []
            }
            return (self.scoped, self.presenters)
        }
        for presenter in presenters { NSFileCoordinator.removeFilePresenter(presenter) }
        for url in scoped.reversed() { url.stopAccessingSecurityScopedResource() }
    }

    // MARK: Reaching a file

    /// Reaches a database file: by its bookmark, else its folder's bookmark and its name, else its path (which works
    /// outside a sandbox, and inside one only for a file PuggleDB was given since it started). Blocks while a bookmark
    /// resolves: call it off Swift's shared threads.
    static func reach(fileBookmark: Data?, path: String, folderBookmark: Data?) throws(SQLiteError) -> SQLiteFileAccess {
        var scoped: [URL] = []
        var succeeded = false
        defer {
            if !succeeded { for url in scoped.reversed() { url.stopAccessingSecurityScopedResource() } }
        }
        let expanded = (path as NSString).expandingTildeInPath
        let name = path.isEmpty ? "" : URL(fileURLWithPath: expanded).lastPathComponent

        // The folder first: it reaches the file when the file's own bookmark doesn't.
        var folder: URL?
        var renewedFolder: Data?
        if let folderBookmark, let resolved = resolve(folderBookmark) {
            let (found, isStale) = resolved
            if found.startAccessingSecurityScopedResource() { scoped.append(found) }
            folder = found
            if isStale { renewedFolder = try? bookmark(found) }
        }

        var url: URL
        var renewedFile: Data?
        if let fileBookmark, let resolved = resolve(fileBookmark) {
            let (found, isStale) = resolved
            if found.startAccessingSecurityScopedResource() { scoped.append(found) }
            url = found
            if isStale { renewedFile = try? bookmark(found) }
        } else if let folder, !name.isEmpty, FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
            url = folder.appendingPathComponent(name)
            renewedFile = try? bookmark(url)
        } else if !expanded.isEmpty, fileBookmark == nil {
            url = URL(fileURLWithPath: expanded)
        } else if let fileBookmark {
            throw unreachable(fileBookmark, name: name)
        } else {
            throw SQLiteError(.fileAccessNeeded, message: "Choose the database file to give PuggleDB access to it.")
        }
        url = url.standardizedFileURL

        if url.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) {
            throw SQLiteError(.fileMissing, message: "“\(url.lastPathComponent)” is in the Trash. Put it back to open it.")
        }
        let header = try readHeader(of: url)
        let hasFolder = folder.map { $0.standardizedFileURL.path == url.deletingLastPathComponent().path } ?? false

        succeeded = true
        return SQLiteFileAccess(url: url, renewedFileBookmark: renewedFile, renewedFolderBookmark: renewedFolder, hasFolder: hasFolder,
                                isEmpty: header.isEmpty, isWAL: header.isWAL, scoped: scoped)
    }

    /// What a database file's first bytes say: empty (a new database), or SQLite's with its journal mode. Throws when
    /// it can't be read, or isn't a SQLite database.
    static func readHeader(of url: URL) throws(SQLiteError) -> (isEmpty: Bool, isWAL: Bool) {
        let name = url.lastPathComponent
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw SQLiteError(.cantOpen, message: "“\(name)” is a folder, not a database file.")
        }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw openFailure(errno, url: url) }
        defer { close(descriptor) }
        var bytes = [UInt8](repeating: 0, count: 100)
        let count = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, 100) }
        guard count >= 0 else { throw openFailure(errno, url: url) }
        if count == 0 { return (true, false) }
        guard count >= 16, bytes.prefix(16).elementsEqual(Array("SQLite format 3\0".utf8)) else {
            throw SQLiteError(.notADatabase, message: SQLiteErrors.notADatabase(name))
        }
        // Bytes 18 and 19, the versions that write and read it: 2 for a write-ahead log.
        return (false, count >= 20 && (bytes[18] == 2 || bytes[19] == 2))
    }

    /// Why the file couldn't be opened, from the system's error number.
    static func openFailure(_ number: Int32, url: URL) -> SQLiteError {
        let name = url.lastPathComponent
        switch number {
        case EPERM:
            return SQLiteError(.fileAccessNeeded, message: "macOS didn’t let PuggleDB open “\(name)”. Choose the file again to give PuggleDB access to it.")
        case ENOENT, ENOTDIR:
            return SQLiteError(.fileMissing, message: "“\(name)” can’t be found. It may have been moved, renamed or deleted.")
        case EACCES:
            return SQLiteError(.cantOpen, message: "You don’t have permission to read “\(name)”.")
        default:
            let reason = String(cString: strerror(number)).lowercased()
            return SQLiteError(.cantOpen, message: "“\(name)” couldn’t be opened (\(reason)).")
        }
    }

    // MARK: Bookmarks

    /// A security-scoped bookmark when one can be made (which a later launch in the sandbox needs), else a plain one, as
    /// outside a sandbox where making one may fail.
    static func bookmark(_ url: URL) throws -> Data {
        do {
            return try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }

    /// What a bookmark finds, and whether it's stale; nil when it finds nothing. A volume is never mounted, and nothing is
    /// asked to find it.
    private static func resolve(_ bookmark: Data) -> (URL, Bool)? {
        let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        var isStale = false
        if let url = try? URL(resolvingBookmarkData: bookmark, options: options.union(.withSecurityScope), relativeTo: nil, bookmarkDataIsStale: &isStale) {
            return (url, isStale)
        }
        if let url = try? URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale) {
            return (url, isStale)
        }
        return nil
    }

    /// Why a bookmark found nothing: its disk isn't connected, or the file is gone.
    private static func unreachable(_ bookmark: Data, name: String) -> SQLiteError {
        let values = URL.resourceValues(forKeys: [.volumeURLKey, .volumeNameKey], fromBookmarkData: bookmark)
        let file = name.isEmpty ? "The database file" : "“\(name)”"
        if let volume = values?.volume, volume.path != "/", !FileManager.default.fileExists(atPath: volume.path) {
            let disk = values?.volumeName ?? volume.lastPathComponent
            return SQLiteError(.fileMissing, message: "\(file) is on “\(disk)”, which isn’t connected. Connect it, or choose the file again.")
        }
        return SQLiteError(.fileMissing, message: "\(file) can’t be found. It may have been moved or deleted: choose it again.")
    }
}

/// Presents one of the files SQLite keeps beside a database as related to it, so the sandbox lets PuggleDB make, write
/// and delete it (the app declares the names as related item types).
final class SQLiteRelatedItemPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    /// SQLite's files beside a database: its rollback journal, write-ahead log and the log's shared index.
    static let suffixes = ["-journal", "-wal", "-shm"]

    let primaryPresentedItemURL: URL?
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    init(primary: URL, suffix: String) {
        primaryPresentedItemURL = primary
        presentedItemURL = URL(fileURLWithPath: primary.path + suffix)
    }

    /// Whether PuggleDB runs in the sandbox, where SQLite's files beside a database need presenters; outside it, any file
    /// PuggleDB may read it may make beside it.
    static let areNeeded = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    /// Registers a presenter for each of SQLite's files beside `url`, then asks for a coordinated access to each through
    /// it, which is when the sandbox lets PuggleDB at them. Waits at most `limit` for that: past it, SQLite tries
    /// anyway, and a refusal then asks for the folder. Never blocks a thread while it waits.
    static func present(relatedItemsOf url: URL, writing: Bool, limit: Duration = .seconds(2)) async -> [SQLiteRelatedItemPresenter] {
        let presenters = suffixes.map { SQLiteRelatedItemPresenter(primary: url, suffix: $0) }
        for presenter in presenters { NSFileCoordinator.addFilePresenter(presenter) }
        await withTaskGroup(of: Void.self) { group in
            for presenter in presenters {
                group.addTask { await presenter.waitForAccess(writing: writing, limit: limit) }
            }
        }
        return presenters
    }

    /// Takes presenters away.
    static func dismiss(_ presenters: [SQLiteRelatedItemPresenter]) {
        for presenter in presenters { NSFileCoordinator.removeFilePresenter(presenter) }
    }

    /// A coordinated access to the file through the presenter, which does nothing, or `limit`, whichever comes first.
    private func waitForAccess(writing: Bool, limit: Duration) async {
        guard let url = presentedItemURL else { return }
        let once = SQLiteResumeOnce()
        await withCheckedContinuation { continuation in
            once.hold(continuation)
            let intent = writing ? NSFileAccessIntent.writingIntent(with: url) : NSFileAccessIntent.readingIntent(with: url, options: .withoutChanges)
            NSFileCoordinator(filePresenter: self).coordinate(with: [intent], queue: presentedItemOperationQueue) { _ in once.resume() }
            Task {
                try? await Task.sleep(for: limit)
                once.resume()
            }
        }
    }
}

/// A continuation resumed by whichever of two things happens first.
final class SQLiteResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    func hold(_ continuation: CheckedContinuation<Void, Never>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume() {
        let continuation = lock.withLock {
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume()
    }
}
