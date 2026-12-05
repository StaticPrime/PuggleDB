import AppKit
import PuggleDBKit

/// Opening SQLite database files from outside a window: from Finder (Open With, or files dragged onto PuggleDB's Dock
/// icon), File ▸ Open… and File ▸ New SQLite Database…. Each file opens in a SQLite window through a saved connection:
/// the one already saved for that file (with its bookmark renewed from the file just given), else a new one named after
/// the file. PuggleDB is never the default app for these files: Info.plist declares it an alternate handler.
@MainActor
enum SQLiteFileOpening {
    /// A file PuggleDB was given, kept for the copy PuggleDB restarts into should it finish updating first: its path, and a
    /// bookmark made while this copy could reach it.
    struct GivenFile: Codable, Hashable {
        var path: String
        var bookmark: Data?

        init(path: String, bookmark: Data?) {
            self.path = path
            self.bookmark = bookmark
        }

        /// A file just given, while PuggleDB may reach it.
        init(_ url: URL) {
            self.init(path: url.path, bookmark: SQLiteFilePanels.bookmark(of: url))
        }

        /// Where the file is now: where its bookmark finds it, else its path.
        var url: URL {
            var stale = false
            if let bookmark, let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil,
                                                bookmarkDataIsStale: &stale) {
                return url
            }
            return URL(fileURLWithPath: path)
        }
    }

    /// Opens files PuggleDB was given, each in a SQLite window; a file that can't be opened says why in an alert. Returns
    /// the saved connections opened.
    @discardableResult
    static func open(_ files: [GivenFile], in app: AppModel) async -> [SavedConnection] {
        var opened: [SavedConnection] = []
        for file in files {
            let url = file.url
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let saved = try await savedConnection(opening: url, in: app.library)
                opened.append(saved)
            } catch {
                tell("“\(url.lastPathComponent)” couldn’t be opened", OpenConnection.message(error))
            }
        }
        if !opened.isEmpty { app.connect(opened, from: app.frontmostWindow?.window, inNewWindow: false) }
        return opened
    }

    /// The saved connection that opens a file PuggleDB may reach now: the one already saved for it, with the file's new
    /// bookmark, else a new one named after the file; saved. Throws when the file isn't a SQLite database (or is
    /// encrypted), or the connection can't be saved.
    static func savedConnection(opening url: URL, readOnly: Bool = false, in library: LibraryModel) async throws -> SavedConnection {
        let fresh = try SQLiteConnector().profile(forFileAt: url, readOnly: readOnly)
        var saved: SavedConnection
        if var existing = savedConnection(for: url, in: library.library), var profile = existing.sqlite {
            profile.fileBookmark = fresh.fileBookmark
            profile.path = fresh.path
            existing.settings = .sqlite(profile)
            saved = existing
        } else {
            var profile = fresh
            profile.name = library.library.unusedName(profile.suggestedName)
            saved = SavedConnection(sqlite: profile)
        }
        try await library.save(saved, secrets: nil)
        saved = library[saved.id] ?? saved
        return saved
    }

    /// The saved SQLite connection whose database is the file at `url`: by its path, else by where its bookmark finds
    /// the file now (it moved since). Nil when none is.
    static func savedConnection(for url: URL, in library: ConnectionLibrary) -> SavedConnection? {
        let wanted = canonicalPath(url)
        let candidates = library.connections.filter { $0.kind == .sqlite }
        if let match = candidates.first(where: { $0.sqlite.map { !$0.path.isEmpty && canonicalPath(URL(fileURLWithPath: $0.path)) == wanted } ?? false }) {
            return match
        }
        return candidates.first { saved in
            guard let bookmark = saved.sqlite?.fileBookmark else { return false }
            var stale = false
            guard let found = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil,
                                       bookmarkDataIsStale: &stale) else { return false }
            return canonicalPath(found) == wanted
        }
    }

    /// A file's path with symbolic links and `..` resolved, for telling whether two paths are one file.
    static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    // MARK: The File menu

    /// File ▸ Open…: database files chosen in an open panel, each opened in a SQLite window.
    static func chooseAndOpen(in app: AppModel) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = true
        panel.message = "Choose SQLite database files to open."
        panel.prompt = "Open"
        #if DEBUG
        if let answer = SQLiteFilePanels.testAnswer {
            if let url = answer(.file(startingAt: nil)) { Task { await open([GivenFile(url)], in: app) } }
            return
        }
        #endif
        panel.begin { response in
            guard response == .OK else { return }
            let files = panel.urls.map(GivenFile.init)
            Task { await open(files, in: app) }
        }
    }

    /// File ▸ New SQLite Database…: a new, empty database where the person chooses in a save panel, saved as a connection
    /// named after its file and opened in a SQLite window.
    static func createAndOpen(in app: AppModel) {
        Task {
            guard let url = await SQLiteFilePanels.chooseNewDatabase(over: nil) else { return }
            _ = await create(at: url, in: app)
        }
    }

    /// Makes a new, empty database at `url` (a save panel's choice, which may replace a file there: the sandbox lets
    /// PuggleDB write that file and no other), saves its connection and opens it in a SQLite window; nil, after saying why
    /// in an alert, when it can't be made.
    @discardableResult
    static func create(at url: URL, in app: AppModel) async -> SavedConnection? {
        do {
            var profile = try await SQLiteConnector().createDatabase(at: url)
            profile.name = app.library.library.unusedName(profile.suggestedName)
            let saved = SavedConnection(sqlite: profile)
            try await app.library.save(saved, secrets: nil)
            app.connect([saved], from: app.frontmostWindow?.window, inNewWindow: false)
            return saved
        } catch {
            tell("The new database couldn’t be made", OpenConnection.message(error))
            return nil
        }
    }

    /// An alert, over the window in front.
    private static func tell(_ message: String, _ information: String) {
        #if DEBUG
        if DebugLaunchOptions.isAutomated {
            print("SQLITE ALERT \(message): \(information)")
            return
        }
        #endif
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = information
        if let window = DatabaseWindowController.frontmost?.presentingWindow {
            alert.beginSheetModal(for: window) { _ in }
        } else {
            alert.runModal()
        }
    }
}
