import AppKit
import PuggleDBKit
import UniformTypeIdentifiers

/// The open and save panels SQLite's files come in through. PuggleDB is sandboxed: it may open a file only when the
/// person picks it (or opens it from Finder), so a panel is how a database file, a new database's place, the folder for
/// SQLite's files beside a database, and a file to attach are chosen. A typed or pasted path names a file, but gives no
/// access to it.
@MainActor
enum SQLiteFilePanels {
    /// A SQLite database file, as PuggleDB's Info.plist imports the type: the `sqlite`, `sqlite3`, `db`, `db3`, `s3db`
    /// and `sl3` extensions.
    static let databaseType = UTType(importedAs: "org.sqlite.sqlite3", conformingTo: .database)

    /// What a panel asks for: the self-test's answers go by it.
    enum Request: Equatable {
        /// An existing database file, the panel starting at a file or folder when one is known.
        case file(startingAt: URL?)
        /// Where to make a new database.
        case newDatabase
        /// A database's folder, for SQLite's files beside it.
        case folder(URL)
    }

    #if DEBUG
    /// A self-test's answers in the place of the panels, which can't be automated: what the person would pick, or nil
    /// for Cancel.
    static var testAnswer: ((Request) -> URL?)?
    #endif

    /// An existing database file, chosen in an open panel that starts at `start`: in its folder with the file selected
    /// when it's there, else in the folder (a pasted path's). Any file can be chosen, whatever its name: opening it checks
    /// that it's a SQLite database. Nil for Cancel.
    static func chooseFile(message: String, prompt: String = "Open", startingAt start: URL? = nil, over window: NSWindow? = nil) async -> URL? {
        #if DEBUG
        if let testAnswer { return testAnswer(.file(startingAt: start)) }
        #endif
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        panel.message = message
        panel.prompt = prompt
        if let start { panel.directoryURL = startingPlace(start) }
        return await run(panel, over: window)
    }

    /// Where a new database goes, chosen in a save panel ("Untitled.sqlite" in the folder it shows); nil for Cancel. The
    /// panel gives a name typed without an extension `.sqlite`.
    static func chooseNewDatabase(over window: NSWindow? = nil) async -> URL? {
        #if DEBUG
        if let testAnswer { return testAnswer(.newDatabase) }
        #endif
        let panel = NSSavePanel()
        panel.title = "New SQLite Database"
        panel.message = "Choose where to make the new, empty SQLite database."
        panel.prompt = "Create"
        panel.nameFieldStringValue = "Untitled.sqlite"
        panel.allowedContentTypes = [databaseType]
        panel.allowsOtherFileTypes = true
        panel.canCreateDirectories = true
        return await run(panel, over: window)
    }

    /// The folder a database is in, chosen in an open panel that starts there, saying why it's asked for; nil for Cancel.
    static func chooseFolder(_ folder: URL, message: String, over window: NSWindow? = nil) async -> URL? {
        #if DEBUG
        if let testAnswer { return testAnswer(.folder(folder)) }
        #endif
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.message = message
        panel.prompt = "Give Access"
        panel.directoryURL = folder
        return await run(panel, over: window)
    }

    /// Where an open panel starts for a file: the file itself when it's there (the panel opens its folder with it
    /// selected), else the nearest folder that is.
    static func startingPlace(_ url: URL) -> URL {
        var place = url.standardizedFileURL
        while place.path != "/", !FileManager.default.fileExists(atPath: place.path) {
            place = place.deletingLastPathComponent()
        }
        return place
    }

    /// Runs a panel as a sheet over `window` when it can take one, else on its own; the URL chosen, or nil for Cancel.
    private static func run(_ panel: NSSavePanel, over window: NSWindow?) async -> URL? {
        let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
            if let window, window.isVisible, window.attachedSheet == nil {
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            } else {
                panel.begin { continuation.resume(returning: $0) }
            }
        }
        return response == .OK ? panel.url : nil
    }

    /// An app-scope security-scoped bookmark of a file or folder PuggleDB may reach now (one just chosen); nil when macOS
    /// won't make one.
    nonisolated static func bookmark(of url: URL) -> Data? {
        try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }
}
