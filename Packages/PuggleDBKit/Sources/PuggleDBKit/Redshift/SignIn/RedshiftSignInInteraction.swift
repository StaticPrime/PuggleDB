import Foundation

/// Who is signing in, for what a sign-in shows the person.
public struct RedshiftSignInSubject: Hashable, Sendable {
    public var connectionID: ConnectionProfile.ID
    /// The connection's name, or one made from its host.
    public var connectionName: String
    /// The cluster's or workgroup's endpoint: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com"; empty for a
    /// connection whose endpoint is found through AWS.
    public var host: String
    /// The connection's database user; empty when the identity provider says who signs in.
    public var user: String
    /// The server as the connection list names it (`RedshiftProfile.listedServer`), for what the person reads: the
    /// endpoint, or "examplecluster in us-west-2" for a connection whose endpoint is found through AWS; empty when
    /// nothing names it.
    public var server: String

    /// - Parameters:
    ///   - server: the server as the connection list names it; nil names it by `host`.
    public init(connectionID: ConnectionProfile.ID, connectionName: String, host: String, user: String, server: String? = nil) {
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.host = host
        self.user = user
        self.server = server ?? host
    }
}

/// What a sign-in waits for the person to do.
public enum RedshiftSignInWait: Hashable, Sendable {
    /// The browser was opened at this address to sign in there.
    case browser(URL)
}

/// An IAM role a SAML sign-in may assume, as the identity provider's response offers it: the role and the identity
/// provider IAM knows it by (`arn:aws:iam::123456789012:role/Analyst,arn:aws:iam::123456789012:saml-provider/PuggleIdP`).
public struct RedshiftSAMLRole: Hashable, Sendable, Identifiable {
    /// The role's ARN: "arn:aws:iam::123456789012:role/Analyst".
    public var roleARN: String
    /// The ARN of IAM's SAML identity provider: "arn:aws:iam::123456789012:saml-provider/Company".
    public var principalARN: String

    public init(roleARN: String, principalARN: String) {
        self.roleARN = roleARN
        self.principalARN = principalARN
    }

    public var id: String { roleARN }

    /// The role's name, its path left out: "Analyst".
    public var name: String {
        guard let range = roleARN.range(of: ":role/") else { return roleARN }
        return roleARN[range.upperBound...].split(separator: "/").last.map(String.init) ?? roleARN
    }

    /// The AWS account the role belongs to: "123456789012".
    public var account: String {
        let parts = roleARN.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count > 4 ? String(parts[4]) : ""
    }
}

/// What a sign-in needs from the person, given to the connector by the app: the browser, a choice of IAM role, a token
/// to paste. Every call may come from any task; a sign-in waiting on one is stopped by cancelling its task (the app's
/// Cancel cancels the task it connects in), and then the call ends with `CancellationError`.
public protocol RedshiftSignInInteraction: Sendable {
    /// The sign-in waits for the person (`wait`), or no longer does (nil): the app shows what to do, with a way to
    /// cancel, until it's called again with nil.
    func signInWaiting(_ wait: RedshiftSignInWait?, for subject: RedshiftSignInSubject) async

    /// Opens an address in the person's browser. Throws when it can't be opened.
    func openInBrowser(_ url: URL, for subject: RedshiftSignInSubject) async throws

    /// Asks which IAM role to sign in with, when the identity provider offers several and the connection names none.
    /// Throws `CancellationError` when the person cancels.
    func chooseRole(from roles: [RedshiftSAMLRole], for subject: RedshiftSignInSubject) async throws -> RedshiftSAMLRole

    /// Asks for a token to paste, when the connection has none this run or Redshift refused the one it had (`problem`
    /// says why; nil the first time). Throws `CancellationError` when the person cancels.
    func pastedToken(_ kind: RedshiftPastedTokenKind, for subject: RedshiftSignInSubject, problem: String?) async throws -> String

    /// Keeps a token the identity provider gave (a refresh token) with the connection's secrets in the keychain, or
    /// forgets the kept one (nil) when it no longer works.
    func keep(_ token: String?, as kind: SecretKind, for subject: RedshiftSignInSubject) async
}
