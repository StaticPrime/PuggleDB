import AppKit
import PuggleDBKit

/// The app's connector for SQLite connections (`AppModel.relationalConnectors[.sqlite]`): the Kit's `SQLiteConnector`,
/// with the sandbox's questions asked as a window's connection opens. PuggleDB may open a file only once the person has
/// picked it, so:
/// - When PuggleDB may not reach the file (a connection made from a pasted path, or a bookmark macOS no longer honors),
///   the person picks it in an open panel that starts where the file was.
/// - When SQLite's files beside the database (its `-journal`, `-wal` and `-shm` files) can't be reached, the person is
///   asked once for the database's folder, with a sentence saying why.
///
/// Either answer is kept in the saved connection as a bookmark, and opening is tried again; each is asked at most once
/// an attempt. A bookmark macOS refreshed as the file opened (the file moved, or the bookmark aged) is saved back. Test
/// Connection asks nothing: the editor offers the same choices itself.
nonisolated struct SQLiteWindowConnector: RelationalConnecting {
    let base: SQLiteConnector

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await base.test(saved, secrets: secrets, progress: progress)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        var saved = saved
        var askedForFile = false
        var askedForFolder = false
        while true {
            do {
                let session = try await base.connect(saved, secrets: secrets)
                if let session = session as? any SQLiteSession {
                    let opened = session.profile
                    await SQLiteAccessPrompt.keep(opened, for: saved.id)
                }
                return session
            } catch let error as SQLiteError {
                try Task.checkCancellation()
                let granted: SQLiteProfile?
                switch error.reason {
                case .fileAccessNeeded where !askedForFile:
                    askedForFile = true
                    granted = await SQLiteAccessPrompt.askForFile(for: saved)
                case .folderAccessNeeded(let folder) where !askedForFolder:
                    askedForFolder = true
                    granted = await SQLiteAccessPrompt.askForFolder(folder, for: saved)
                default:
                    granted = nil
                }
                guard let granted else { throw error }
                saved.settings = .sqlite(granted)
            }
        }
    }
}

/// The sandbox's questions about a SQLite connection's files, asked over the window opening it, and the bookmarks the
/// answers make, kept in the saved connection.
@MainActor
enum SQLiteAccessPrompt {
    /// What the open panel says when PuggleDB needs to be given a database file.
    static func fileMessage(_ name: String) -> String {
        "Choose “\(name)” to open it. macOS lets PuggleDB open a file only once you’ve picked it, and PuggleDB remembers the file after that."
    }

    /// What the open panel says when PuggleDB needs the database's folder.
    static func folderMessage(fileName: String, folderName: String) -> String {
        "SQLite keeps files beside “\(fileName)” while it changes the database: its journal and its write-ahead log. Give PuggleDB the folder "
            + "“\(folderName)” so it can reach them. You’re asked once: PuggleDB remembers the folder for this database."
    }

    /// Asks for a connection's database file in an open panel that starts where it was, over the window opening it; the
    /// connection's settings with the file's bookmark (saved, when the connection is), or nil when the person cancels.
    static func askForFile(for saved: SavedConnection) async -> SQLiteProfile? {
        guard var profile = saved.sqlite else { return nil }
        let name = profile.fileName.isEmpty ? saved.displayName : profile.fileName
        let window = window(opening: saved.id)
        guard let url = await SQLiteFilePanels.chooseFile(message: fileMessage(name), startingAt: profile.fileURL, over: window),
              let bookmark = SQLiteFilePanels.bookmark(of: url) else { return nil }
        profile.fileBookmark = bookmark
        profile.path = url.path
        await keepSettings(profile, for: saved.id)
        return profile
    }

    /// Asks for the folder SQLite's files beside a database are in, saying why, over the window opening it; the
    /// connection's settings with the folder's bookmark (saved, when the connection is), or nil when the person cancels or
    /// chooses a folder the database isn't in.
    static func askForFolder(_ folder: URL, for saved: SavedConnection) async -> SQLiteProfile? {
        guard var profile = saved.sqlite else { return nil }
        let fileName = profile.fileName.isEmpty ? saved.displayName : profile.fileName
        let message = folderMessage(fileName: fileName, folderName: folder.lastPathComponent)
        guard let chosen = await SQLiteFilePanels.chooseFolder(folder, message: message, over: window(opening: saved.id)),
              contains(chosen, folder), let bookmark = SQLiteFilePanels.bookmark(of: chosen) else { return nil }
        profile.folderBookmark = bookmark
        await keepSettings(profile, for: saved.id)
        return profile
    }

    /// Whether a folder chosen is `folder` or holds it, so access to it reaches `folder`'s files.
    static func contains(_ chosen: URL, _ folder: URL) -> Bool {
        let chosenPath = chosen.standardizedFileURL.resolvingSymlinksInPath().path
        let folderPath = folder.standardizedFileURL.resolvingSymlinksInPath().path
        return folderPath == chosenPath || folderPath.hasPrefix(chosenPath == "/" ? "/" : chosenPath + "/")
    }

    /// Saves what opening a file refreshed (its bookmark and path, the folder's bookmark, and the attached files'), when
    /// it differs from what's saved now; the rest of the settings stay as saved now.
    static func keep(_ opened: SQLiteProfile, for id: ConnectionProfile.ID) async {
        guard let app = (NSApp.delegate as? AppDelegate)?.app, var saved = app.library[id], var current = saved.sqlite else { return }
        let before = current
        if let bookmark = opened.fileBookmark { current.fileBookmark = bookmark }
        if !opened.path.isEmpty { current.path = opened.path }
        if let folder = opened.folderBookmark { current.folderBookmark = folder }
        for index in current.attachments.indices {
            guard let attached = opened.attachments.first(where: { $0.schemaName == current.attachments[index].schemaName }) else { continue }
            if let bookmark = attached.fileBookmark { current.attachments[index].fileBookmark = bookmark }
            if !attached.path.isEmpty { current.attachments[index].path = attached.path }
        }
        guard current != before else { return }
        saved.settings = .sqlite(current)
        try? await app.library.save(saved, secrets: nil)
    }

    /// Saves a connection's settings with a bookmark just given, keeping what else is saved now (a bookmark given before
    /// too); nothing for a connection that isn't saved (or no longer is).
    private static func keepSettings(_ profile: SQLiteProfile, for id: ConnectionProfile.ID) async {
        guard let app = (NSApp.delegate as? AppDelegate)?.app, var saved = app.library[id], var current = saved.sqlite else { return }
        if let bookmark = profile.fileBookmark { current.fileBookmark = bookmark }
        if !profile.path.isEmpty { current.path = profile.path }
        if let bookmark = profile.folderBookmark { current.folderBookmark = bookmark }
        saved.settings = .sqlite(current)
        try? await app.library.save(saved, secrets: nil)
    }

    /// The window a connection is opening in, for the panel to show over: the SQLite window that has it connecting, else
    /// the database window in front.
    static func window(opening id: ConnectionProfile.ID) -> NSWindow? {
        guard let app = (NSApp.delegate as? AppDelegate)?.app else { return nil }
        let window = app.sqliteWindows.first { window in
            guard let connection = window.workspace.connection(id) else { return false }
            if case .connecting = connection.state { return true }
            return false
        }
        return (window ?? DatabaseWindowController.frontmost)?.presentingWindow
    }
}
