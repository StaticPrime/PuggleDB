import Foundation

/// The files in the AWS folder (`~/.aws`) that named AWS profiles are read from: the shared config and credentials
/// files, the IAM Identity Center sign-ins kept in `sso/cache`, and the console sign-ins kept in `login/cache`. The app
/// gives them from the folder the person allowed PuggleDB to read; the Kit never opens that folder by path. Errors
/// thrown reach the person as they are, so they're sentences.
public protocol AWSProfileFiles: Sendable {
    /// The shared config file (`config`), or nil when there's none.
    func configFile() async throws -> Data?

    /// The shared credentials file (`credentials`), or nil when there's none.
    func credentialsFile() async throws -> Data?

    /// An IAM Identity Center sign-in kept in `sso/cache`, by its file's name ("<40 hex digits>.json"), or nil when
    /// there's none.
    func ssoCacheFile(named name: String) async throws -> Data?

    /// A console sign-in kept in `login/cache` (a `login_session` profile's keys), by its file's name ("<64 hex
    /// digits>.json"), or nil when there's none.
    func loginCacheFile(named name: String) async throws -> Data?

    /// The web identity token file a profile names (`web_identity_token_file`), by the path it gives ("~/" for the
    /// home folder), or nil when there's none. Throws a sentence when it can't be read.
    func webIdentityTokenFile(atPath path: String) async throws -> Data?

    /// Runs `body`, which runs a profile's program (`credential_process`), while the program may read the folder, with
    /// the environment it needs to find the same files AWS's tools would: `HOME` and the files' paths.
    func runningProgram<T: Sendable>(_ body: @Sendable ([String: String]) async throws -> T) async throws -> T
}

extension AWSProfileFiles {
    /// No console sign-ins, for files that don't keep them.
    public func loginCacheFile(named name: String) async throws -> Data? { nil }

    /// No web identity token files, for files that don't give them: a sentence saying so.
    public func webIdentityTokenFile(atPath path: String) async throws -> Data? {
        throw DatabaseError.configuration(message: "PuggleDB can’t read the web identity token file “\(path)”.")
    }

    /// The program with the app's own environment, for files that aren't a folder on disk.
    public func runningProgram<T: Sendable>(_ body: @Sendable ([String: String]) async throws -> T) async throws -> T {
        try await body([:])
    }
}

/// The AWS folder at a URL the app hands over, such as the one its bookmark of the folder resolves to: `config`,
/// `credentials` and `sso/cache/<name>` are read in it, within the folder's security scope when `isSecurityScoped`.
public struct AWSProfileFolder: AWSProfileFiles, Hashable {
    /// The folder: the person's `~/.aws`, or wherever they keep its files.
    public var url: URL
    /// Whether `url` came from a security-scoped bookmark, so each read starts and stops access to it.
    public var isSecurityScoped: Bool

    public init(url: URL, isSecurityScoped: Bool = false) {
        self.url = url
        self.isSecurityScoped = isSecurityScoped
    }

    public func configFile() throws -> Data? {
        try read(["config"], named: "the “config” file in the AWS folder")
    }

    public func credentialsFile() throws -> Data? {
        try read(["credentials"], named: "the “credentials” file in the AWS folder")
    }

    public func ssoCacheFile(named name: String) throws -> Data? {
        // Only a plain file name, so nothing outside the folder's sso/cache is ever read.
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { return nil }
        return try read(["sso", "cache", name], named: "IAM Identity Center’s sign-in in the AWS folder (sso/cache)")
    }

    public func loginCacheFile(named name: String) throws -> Data? {
        // Only a plain file name, so nothing outside the folder's login/cache is ever read.
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { return nil }
        return try read(["login", "cache", name], named: "the console sign-in in the AWS folder (login/cache)")
    }

    /// The web identity token file at `path`: in the folder (and its security scope) when the path is inside it,
    /// else wherever it is, which the macOS app sandbox lets PuggleDB read only when the person allowed it. "~/" is
    /// the person's home folder.
    public func webIdentityTokenFile(atPath path: String) throws -> Data? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = trimmed == "~" || trimmed.hasPrefix("~/") ? Self.homeFolder + trimmed.dropFirst() : trimmed
        let file = URL(fileURLWithPath: expanded).standardizedFileURL
        let folder = url.standardizedFileURL.path
        let inFolder = file.path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
        let scoped = inFolder && isSecurityScoped && url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            return try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            throw DatabaseError.configuration(message: inFolder
                ? "PuggleDB isn’t allowed to read the web identity token file “\(trimmed)”. Allow access to the AWS folder again in the connection’s "
                    + "AWS settings."
                : "The macOS app sandbox doesn’t let PuggleDB read the web identity token file “\(trimmed)”: PuggleDB may read only the AWS folder you "
                    + "allowed. Keep the token file in the AWS folder, and name it there in the profile.")
        } catch {
            throw DatabaseError.configuration(message: "PuggleDB couldn’t read the web identity token file “\(trimmed)”: \(error.localizedDescription)")
        }
    }

    /// The person's home folder, not the app's container: where "~/" in the AWS folder's files points.
    /// While the program runs, the folder's access stays started, so the program, which runs in PuggleDB's app sandbox,
    /// may read it as PuggleDB may. It gets the person's home folder as `HOME` (an app sandbox's own is its container,
    /// where AWS's tools would find no `.aws`), and the folder's `config` and `credentials` as `AWS_CONFIG_FILE` and
    /// `AWS_SHARED_CREDENTIALS_FILE`, so AWS's command line, run for a profile's keys, reads the profiles PuggleDB read.
    public func runningProgram<T: Sendable>(_ body: @Sendable ([String: String]) async throws -> T) async throws -> T {
        let scoped = isSecurityScoped && url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try await body(["HOME": Self.homeFolder, "AWS_CONFIG_FILE": url.appending(path: "config", directoryHint: .notDirectory).path,
                               "AWS_SHARED_CREDENTIALS_FILE": url.appending(path: "credentials", directoryHint: .notDirectory).path])
    }

    static var homeFolder: String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir { return String(cString: directory) }
        return NSHomeDirectory()
    }

    /// The file at `components` under the folder; nil when it isn't there. Throws a sentence naming `what` when it's
    /// there but can't be read.
    private func read(_ components: [String], named what: String) throws -> Data? {
        let scoped = isSecurityScoped && url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = components.reduce(url) { $0.appending(path: $1, directoryHint: .notDirectory) }
        do {
            return try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            throw DatabaseError.configuration(message: "PuggleDB isn’t allowed to read \(what). Allow access to the AWS folder again in the "
                + "connection’s AWS settings.")
        } catch {
            throw DatabaseError.configuration(message: "PuggleDB couldn’t read \(what): \(error.localizedDescription)")
        }
    }
}
