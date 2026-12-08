import AppKit
import PuggleDBKit

/// PuggleDB's access to the AWS folder (`~/.aws`), where AWS profiles are kept: the `config` and `credentials` files, and
/// IAM Identity Center's sign-in cache. The sandbox lets PuggleDB read the folder only once the person chooses it in an
/// open panel (Allow Access to the AWS Folder… on a Redshift connection's AWS tab). The choice is kept as an app-scope
/// security-scoped bookmark in PuggleDB's defaults, for every connection and every run after. A bookmark macOS calls stale
/// is made again while the folder can still be reached; one that no longer finds it asks for access again.
///
/// It's the AWS folder's files the Kit reads named AWS profiles from (`RedshiftAWSProfileFiles`): each read resolves the
/// bookmark, so access given while PuggleDB runs counts at once, and reading without access says what to do.
nonisolated final class RedshiftConnectionAWSFolder: RedshiftAWSProfileFiles, @unchecked Sendable {
    /// Whether PuggleDB may read the folder.
    enum Access: Equatable {
        /// PuggleDB was never given the folder.
        case notGiven
        /// PuggleDB may read the folder, which is here.
        case given(URL)
        /// The access given no longer works: the folder was removed, or made again.
        case lost
    }

    /// The access kept in PuggleDB's own defaults; in sample runs (the self-test's among them), in the sample data's, which
    /// start empty, so that a run never reads or renews the person's own.
    @MainActor static let shared: RedshiftConnectionAWSFolder = {
        #if DEBUG
        if DebugLaunchOptions.usesSampleData { return RedshiftConnectionAWSFolder(defaults: DebugLaunchOptions.sampleDefaults) }
        #endif
        return RedshiftConnectionAWSFolder(defaults: .standard)
    }()

    private static let bookmarkKey = "RedshiftAWSFolderBookmark"
    // Unchecked: `defaults` is the only state, and UserDefaults may be used from any thread.
    private let defaults: UserDefaults

    /// Access kept in `defaults`: PuggleDB's own, the sample data's, or a check's own that nothing else reads.
    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Whether PuggleDB may read the folder now, and where it is.
    var access: Access {
        guard let bookmark = defaults.data(forKey: Self.bookmarkKey) else { return .notGiven }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return .lost }
        guard stale else { return .given(url) }
        // The bookmark still found the folder: it's made again while PuggleDB may reach it.
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let renewed = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) else { return .lost }
        defaults.set(renewed, forKey: Self.bookmarkKey)
        return .given(url)
    }

    /// Keeps access to a folder the person chose, while PuggleDB may reach it. Throws a sentence when it holds neither an
    /// AWS `config` nor a `credentials` file, or macOS keeps no access to it.
    func give(_ folder: URL) throws {
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        let name = folder.lastPathComponent
        guard ["config", "credentials"].contains(where: { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }) else {
            throw RedshiftConnectionAWSFolderProblem(sentence: "“\(name)” holds no AWS config or credentials file. Choose the .aws folder in your home folder.")
        }
        guard let bookmark = try? folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            throw RedshiftConnectionAWSFolderProblem(sentence: "macOS didn’t let PuggleDB keep its access to “\(name)”. Choose the folder again.")
        }
        defaults.set(bookmark, forKey: Self.bookmarkKey)
    }

    /// Forgets the access given.
    func forget() {
        defaults.removeObject(forKey: Self.bookmarkKey)
    }

    // MARK: The files

    func configFile() throws -> Data? { try files().configFile() }

    func credentialsFile() throws -> Data? { try files().credentialsFile() }

    func ssoCacheFile(named name: String) throws -> Data? { try files().ssoCacheFile(named: name) }

    func loginCacheFile(named name: String) throws -> Data? { try files().loginCacheFile(named: name) }

    /// The folder's files, read within the bookmark's security scope. Throws a sentence saying what to do when PuggleDB
    /// may not read the folder.
    func files() throws -> RedshiftAWSProfileFolder {
        switch access {
        case .given(let folder):
            return RedshiftAWSProfileFolder(url: folder, isSecurityScoped: true)
        case .notGiven:
            throw DatabaseError.configuration(message: "To use an AWS profile, allow PuggleDB to read the AWS folder: choose Allow Access to the "
                + "AWS Folder… in the connection’s AWS settings.")
        case .lost:
            throw DatabaseError.configuration(message: "PuggleDB’s access to the AWS folder no longer works. To use an AWS profile, choose Allow "
                + "Access to the AWS Folder… again in the connection’s AWS settings.")
        }
    }

    /// The person's home folder, as the account database has it: in the sandbox `NSHomeDirectory()` is the container.
    static let homeFolder: URL = {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }()

    /// `~/.aws` in the person's home folder: where the open panel starts.
    static var homeAWSFolder: URL { homeFolder.appendingPathComponent(".aws", isDirectory: true) }

    /// A folder's path with the home folder written as "~": "~/.aws".
    static func shortPath(_ url: URL) -> String {
        let home = homeFolder.path, path = url.path
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    #if DEBUG
    /// The folder the self-test chooses in the place of the open panel, which can't be automated; nil for Cancel.
    @MainActor static var testAnswer: (() -> URL?)?
    #endif

    /// Allow Access to the AWS Folder…: an open panel at `~/.aws` (hidden folders shown), and access kept to the folder
    /// chosen. Returns why what was chosen can't be used, or nil when access was given or the panel cancelled.
    @MainActor
    func ask() -> String? {
        let chosen: URL?
        #if DEBUG
        if let answer = Self.testAnswer {
            chosen = answer()
        } else {
            chosen = Self.runPanel()
        }
        #else
        chosen = Self.runPanel()
        #endif
        guard let chosen else { return nil }
        do {
            try give(chosen)
            return nil
        } catch {
            return (error as? RedshiftConnectionAWSFolderProblem)?.sentence ?? OpenConnection.message(error)
        }
    }

    @MainActor
    private static func runPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.message = "Choose the AWS folder, .aws in your home folder, so PuggleDB can read your AWS profiles."
        panel.prompt = "Allow Access"
        let start = homeAWSFolder
        panel.directoryURL = FileManager.default.fileExists(atPath: start.path) ? start : homeFolder
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// Why a folder chosen as the AWS folder can't be used, in a sentence.
nonisolated struct RedshiftConnectionAWSFolderProblem: Error {
    let sentence: String
}
