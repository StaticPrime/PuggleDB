import Foundation

/// What the deployment's identity provider needs for a person to sign in, as the server gives it for MONGODB-OIDC.
public struct OIDCProviderInfo: Hashable, Sendable {
    /// The identity provider's issuer URL.
    public var issuer: URL
    /// The client ID the deployment registered with the provider.
    public var clientID: String?
    /// The scopes to ask for besides `openid`.
    public var scopes: [String]

    public init(issuer: URL, clientID: String?, scopes: [String]) {
        self.issuer = issuer
        self.clientID = clientID
        self.scopes = scopes
    }
}

/// Signs a person in with an identity provider for MONGODB-OIDC. The client runs the sign-in itself (discovery, an
/// authorization code with PKCE, a redirect to a local address); this is how it reaches the person.
public protocol OIDCSignIn: Sendable {
    /// Shows the person `url` (the provider's sign-in page), in their browser.
    func open(_ url: URL) async
    /// Whether the person agrees to sign in with `provider` for `connectionName` (the first time it's asked for).
    func confirm(_ provider: OIDCProviderInfo, connectionName: String) async -> Bool
}
