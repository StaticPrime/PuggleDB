import Foundation

/// Who is signing in, for what a sign-in shows the person.
public struct SnowflakeSignInContext: Hashable, Sendable {
    public var connectionID: SnowflakeProfile.ID
    /// The connection's name, or one made from its account.
    public var connectionName: String
    /// The account identifier: "myorg-myaccount".
    public var account: String
    public var user: String

    public init(connectionID: SnowflakeProfile.ID, connectionName: String, account: String, user: String) {
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.account = account
        self.user = user
    }
}

/// What a sign-in waits for the person to do.
public enum SnowflakeSignInWait: Hashable, Sendable {
    /// A push was sent: the person approves the sign-in on their phone.
    case push
    /// The browser was opened at this address to sign in there (single sign-on, OAuth).
    case browser(URL)
}

/// What a sign-in needs from the person, given to `SnowflakeConnector` by the app: a passcode, a push to approve, the
/// browser. Every call may come from any task; a sign-in waiting on one is stopped by cancelling its task (the app's
/// Cancel cancels the task it connects in), and then the call ends with `CancellationError`.
public protocol SnowflakeSignInInteraction: Sendable {
    /// Asks the person for the passcode from their authenticator app. `problem` says why it's asked again ("The passcode
    /// was wrong."); nil the first time. Throws `CancellationError` when the person cancels.
    func passcode(for context: SnowflakeSignInContext, problem: String?) async throws -> String

    /// The sign-in waits for the person (`wait`), or no longer does (nil): the app shows what to do, with a way to
    /// cancel, until it's called again with nil.
    func signInWaiting(_ wait: SnowflakeSignInWait?, for context: SnowflakeSignInContext) async

    /// Opens an address in the person's browser, for single sign-on or OAuth. Throws when it can't be opened.
    func openInBrowser(_ url: URL, for context: SnowflakeSignInContext) async throws

    /// Keeps a token the server gave (an MFA token, an ID token, an OAuth refresh token) with the connection's secrets in
    /// the keychain, or forgets the kept one (nil) when the server no longer takes it.
    func keep(_ token: String?, as kind: SecretKind, for context: SnowflakeSignInContext) async
}
