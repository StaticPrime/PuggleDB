import Foundation

/// The files in the AWS folder (`~/.aws`) that named AWS profiles are read from: the shared config and credentials
/// files, and the IAM Identity Center sign-ins kept in `sso/cache`. The app gives them from the folder the person
/// allowed PuggleDB to read; the Kit never opens that folder by path. Errors thrown reach the person as they are, so
/// they're sentences.
public protocol RedshiftAWSProfileFiles: Sendable {
    /// The shared config file (`config`), or nil when there's none.
    func configFile() async throws -> Data?

    /// The shared credentials file (`credentials`), or nil when there's none.
    func credentialsFile() async throws -> Data?

    /// An IAM Identity Center sign-in kept in `sso/cache`, by its file's name ("<40 hex digits>.json"), or nil when
    /// there's none.
    func ssoCacheFile(named name: String) async throws -> Data?
}

/// The AWS folder at a URL the app hands over, such as the one its bookmark of the folder resolves to: `config`,
/// `credentials` and `sso/cache/<name>` are read in it, within the folder's security scope when `isSecurityScoped`.
public struct RedshiftAWSProfileFolder: RedshiftAWSProfileFiles, Hashable {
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
