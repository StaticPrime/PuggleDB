import Foundation

/// Bookmarks of the files and folders tasks use: made when a task is saved, resolved each time it runs.
///
/// A bookmark is security-scoped when it can be (which the app's sandbox needs for a later launch to reach the item),
/// and plain otherwise, as outside a sandbox where making one may fail. A file that isn't there yet is kept by its
/// folder and its name, since only something that exists can be bookmarked.
enum TaskBookmarks {
    /// The bookmark for a location, and the file's name when it's kept by its folder.
    static func keep(_ url: URL, isFolder: Bool, bookmarksFolder: Bool) throws -> (bookmark: Data, fileName: String?) {
        let name = url.lastPathComponent
        switch kind(of: url) {
        case .folder?:
            guard isFolder else { throw TransferError("“\(name)” is a folder, not a file.") }
            return (try bookmark(url), nil)
        case .file?:
            guard !isFolder else { throw TransferError("“\(name)” is a file, not a folder.") }
            if !bookmarksFolder { return (try bookmark(url), nil) }
        case nil:
            guard !isFolder else { throw TransferError("The folder “\(name)” can’t be found.") }
        }
        let folder = url.deletingLastPathComponent()
        guard kind(of: folder) == .folder else { throw TransferError("The folder “\(folder.lastPathComponent)” can’t be found.") }
        return (try bookmark(folder), name)
    }

    /// The bookmarked item, wherever it is now. Throws a readable error when the bookmark finds nothing: the item is
    /// gone, or on a disk that isn't connected. A volume is never mounted and nothing is asked to find it.
    static func resolve(_ location: TaskLocation) throws -> URL {
        let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        var isStale = false
        if let scoped = try? URL(resolvingBookmarkData: location.bookmark, options: options.union(.withSecurityScope), relativeTo: nil, bookmarkDataIsStale: &isStale) {
            return scoped
        }
        if let plain = try? URL(resolvingBookmarkData: location.bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale) {
            return plain
        }
        throw unreachable(location)
    }

    /// Throws the readable error when what a bookmark found isn't there after all, or is in the Trash.
    static func checkReachable(_ url: URL, for location: TaskLocation) throws {
        guard kind(of: url) != nil, !isInTrash(url) else { throw unreachable(location) }
    }

    private enum Kind {
        case file, folder
    }

    private static func kind(of url: URL) -> Kind? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue ? .folder : .file
    }

    private static func bookmark(_ url: URL) throws -> Data {
        do {
            return try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }

    /// A deleted item a bookmark still finds, because it's waiting in the Trash.
    private static func isInTrash(_ url: URL) -> Bool {
        url.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// Why a location can't be reached: its disk isn't connected, or the item is gone.
    private static func unreachable(_ location: TaskLocation) -> TransferError {
        let last = URL(fileURLWithPath: location.path)
        // A file kept by its folder is lost with its folder.
        let item = location.fileName == nil ? last : last.deletingLastPathComponent()
        let kind = location.isFolder || location.fileName != nil ? "folder" : "file"
        let values = URL.resourceValues(forKeys: [.volumeURLKey, .volumeNameKey], fromBookmarkData: location.bookmark)
        if let volume = values?.volume, volume.path != "/", !FileManager.default.fileExists(atPath: volume.path) {
            let disk = values?.volumeName ?? volume.lastPathComponent
            return TransferError("The \(kind) “\(item.lastPathComponent)” is on “\(disk)”, which isn’t connected. Connect it, or choose the \(kind) again in the task.")
        }
        return TransferError("The \(kind) “\(item.lastPathComponent)” can’t be found. Choose it again in the task.")
    }
}
