import AppKit
import PuggleDBKit

/// The panels PUT's and GET's files come through. PuggleDB is sandboxed, and it reads only files the person chooses
/// and writes only into a folder they choose, never at a path a statement or a server names. Upload Files… and
/// Download… ask before they start; a console's PUT or GET asks as it runs (`SnowflakeFilePanelAccess`), the panel
/// opening where the statement's path points and saying what the statement asked for.
@MainActor
enum SnowflakeFilePanels {
    /// What a panel asks for: the self-test's answers go by it.
    enum Request: Equatable {
        /// Files and folders to upload into a stage's folder (as the browser names it: "@~/in/").
        case upload(into: String)
        /// The folder to download into, for what's downloaded ("3 files from @RAW/2024/").
        case downloadFolder(for: String)
        /// A console's PUT: the local path it names ("/Users/me/data/*.csv").
        case statementFiles(path: String)
        /// A console's GET: the local folder it names.
        case statementFolder(path: String)
    }

    #if DEBUG
    /// A self-test's answers in the place of the panels, which can't be automated: what the person would choose, or
    /// nil for Cancel.
    static var testAnswer: ((Request) -> [URL]?)?
    #endif

    /// Files to upload into `folder` (folders too, whose files go along); nil for Cancel.
    static func chooseUploads(into folder: SnowflakeStageLocation, over window: NSWindow?) async -> [URL]? {
        #if DEBUG
        if let testAnswer { return testAnswer(.upload(into: folder.displayName)) }
        #endif
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.message = "Choose the files to upload to \(folder.displayName). A folder’s files go too, in a folder of its name."
        panel.prompt = "Choose"
        return await run(panel, over: window)
    }

    /// The folder `what` is downloaded into ("3 files from @RAW/2024/"); nil for Cancel.
    static func chooseDownloadFolder(for what: String, over window: NSWindow?) async -> URL? {
        #if DEBUG
        if let testAnswer { return testAnswer(.downloadFolder(for: what))?.first }
        #endif
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = "Choose the folder to download \(what) into. Files there with the same names are replaced."
        panel.prompt = "Download"
        return await run(panel, over: window)?.first
    }

    /// The files a console's PUT uploads: chosen in a panel that opens where its path points (a file selected when it
    /// names one), saying what the statement asked for; nil for Cancel.
    static func chooseStatementFiles(_ path: String, for context: SnowflakeSignInContext) async -> [URL]? {
        #if DEBUG
        if let testAnswer { return testAnswer(.statementFiles(path: path)) }
        #endif
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "A PUT on “\(context.connectionName)” asks for \(path.isEmpty ? "files" : path). Choose the files to upload: PuggleDB "
            + "reads only files you choose."
        panel.prompt = "Upload"
        panel.directoryURL = startingPlace(path)
        return await run(panel, over: SnowflakeSignInPrompter.window(for: context.connectionID))
    }

    /// The folder a console's GET downloads into: chosen in a panel that opens at the folder its path names; nil for
    /// Cancel.
    static func chooseStatementFolder(_ path: String, for context: SnowflakeSignInContext) async -> URL? {
        #if DEBUG
        if let testAnswer { return testAnswer(.statementFolder(path: path))?.first }
        #endif
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = "A GET on “\(context.connectionName)” downloads into \(path.isEmpty ? "a folder" : path). Choose the folder to save the files "
            + "in (files there with the same names are replaced): PuggleDB writes only into a folder you choose."
        panel.prompt = "Download"
        panel.directoryURL = startingPlace(path.hasSuffix("/") || path.isEmpty ? path : path + "/")
        return await run(panel, over: SnowflakeSignInPrompter.window(for: context.connectionID))?.first
    }

    /// Where a panel opens for a statement's local path: the file it names (the panel shows its folder with it
    /// selected), or the folder of a folder or a pattern (`/data/*.csv`); nil for a path that isn't absolute.
    static func startingPlace(_ path: String) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        if path.hasSuffix("/") { return URL(fileURLWithPath: path, isDirectory: true) }
        let url = URL(fileURLWithPath: path)
        return url.lastPathComponent.contains(where: { "*?[".contains($0) }) ? url.deletingLastPathComponent() : url
    }

    /// Runs a panel as a sheet over `window` when it can take one, else on its own; the URLs chosen, or nil for Cancel.
    private static func run(_ panel: NSOpenPanel, over window: NSWindow?) async -> [URL]? {
        let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
            if let window, window.isVisible, window.attachedSheet == nil {
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            } else {
                panel.begin { continuation.resume(returning: $0) }
            }
        }
        return response == .OK ? panel.urls : nil
    }
}

/// How a console's PUT and GET ask the person for files (`SnowflakeConnector(files:)`): with the panels, over the window
/// that holds the connection. Cancelling a panel cancels the statement.
nonisolated struct SnowflakeFilePanelAccess: SnowflakeFileAccess {
    func filesToUpload(_ path: String, for context: SnowflakeSignInContext) async throws -> [URL] {
        guard let files = await SnowflakeFilePanels.chooseStatementFiles(path, for: context), !files.isEmpty else { throw CancellationError() }
        return files
    }

    func folderToDownload(_ path: String, for context: SnowflakeSignInContext) async throws -> URL {
        guard let folder = await SnowflakeFilePanels.chooseStatementFolder(path, for: context) else { throw CancellationError() }
        return folder
    }
}
