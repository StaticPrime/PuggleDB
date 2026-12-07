import Foundation

// MARK: Credentials

/// A database user name and password to sign in with: the user's own, one kept in AWS Secrets Manager, or temporary
/// ones from IAM. Printing it shows `****` in place of the password.
public struct RedshiftPasswordCredential: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The database user: "alice", or IAM's "IAM:alice" and "IAMR:analyst".
    public var user: String
    public var password: String
    /// When temporary credentials stop working; nil for a password that doesn't expire.
    public var expiration: Date?

    public init(user: String, password: String, expiration: Date? = nil) {
        self.user = user
        self.password = password
        self.expiration = expiration
    }

    public var description: String {
        "RedshiftPasswordCredential(user: \(user), password: \(ConnectionString.redactionMark), expiration: \(expiration.map(String.init(describing:)) ?? "none"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

/// An identity provider's token for Redshift's native identity provider integration or IAM Identity Center, with what
/// the sign-in tells Redshift about it. The startup message then carries no user name: Redshift reads the user from
/// the token. Printing it shows `****` in place of the token.
public struct RedshiftIdentityProviderToken: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The token itself: an access token or JWT.
    public var token: String
    /// What kind of identity provider issued it, as Redshift names it (`idp_type`: "AzureAD", "Okta", "AwsIdc").
    public var identityProviderType: String
    /// What kind of token it is (`token_type`: "ACCESS_TOKEN", "EXT_JWT"); empty to leave it out.
    public var tokenType: String
    /// The identity provider's name in Redshift, as `CREATE IDENTITY PROVIDER` gave it (`provider_name`); empty to leave
    /// it out.
    public var providerName: String
    /// The IAM Identity Center namespace (`identity_namespace`); empty to leave it out.
    public var identityNamespace: String
    /// The name IAM Identity Center shows for the client (`idc_client_display_name`); empty to leave it out.
    public var clientDisplayName: String
    /// When the token stops working; nil when it doesn't say.
    public var expiration: Date?

    public init(token: String, identityProviderType: String, tokenType: String = "", providerName: String = "", identityNamespace: String = "",
                clientDisplayName: String = "", expiration: Date? = nil) {
        self.token = token
        self.identityProviderType = identityProviderType
        self.tokenType = tokenType
        self.providerName = providerName
        self.identityNamespace = identityNamespace
        self.clientDisplayName = clientDisplayName
        self.expiration = expiration
    }

    /// The startup message's parameters that say what the token is, in the order they're sent, without the empty ones.
    public var startupParameters: [(name: String, value: String)] {
        [("idp_type", identityProviderType), ("token_type", tokenType), ("provider_name", providerName), ("identity_namespace", identityNamespace),
         ("idc_client_display_name", clientDisplayName)].filter { !$0.1.isEmpty }
    }

    public var description: String {
        "RedshiftIdentityProviderToken(token: \(ConnectionString.redactionMark), identityProviderType: \(identityProviderType), "
            + "tokenType: \(tokenType), providerName: \(providerName))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

/// What the client signs in to Redshift with: a user name and password (MD5, the SHA-256 digest exchange, SCRAM or the
/// password itself, as the server asks), or an identity provider's token (Redshift's identity-provider token request).
/// The client sends a token only over TLS (`RedshiftTLSPlan.signInNeedsTLS`), whatever the SSL mode. A password goes
/// as the SSL mode says, so with disable, allow or prefer it may go without TLS; the connection editor asks for TLS
/// for IAM's temporary passwords and single sign-on, except to a host on this Mac.
public enum RedshiftCredential: Hashable, Sendable {
    case password(RedshiftPasswordCredential)
    case identityProviderToken(RedshiftIdentityProviderToken)

    /// When it stops working; nil when it doesn't.
    public var expiration: Date? {
        switch self {
        case .password(let credential): credential.expiration
        case .identityProviderToken(let token): token.expiration
        }
    }
}

// MARK: Providers

/// Hands the client the credential each connection signs in with. The client asks once for every connection it opens
/// (a session's first, each pooled one, each console's, each reconnect), so a provider keeps what it got (temporary
/// credentials, a token) until it's about to expire, and asks AWS, the browser or the person again only then.
///
/// Each sign-in method makes its own: `RedshiftAuthentication.credentialProvider(in:)` picks it, and the settings of the
/// methods the AWS and sign-in areas own make theirs with `credentialProvider(in:)`.
public protocol RedshiftCredentialProvider: Sendable {
    /// The credential for one connection to `database`. Throws, with a sentence saying why, when there's none to give
    /// (a missing password, a sign-in the person cancelled with `CancellationError`, an AWS error).
    func credential(for database: String) async throws -> RedshiftCredential

    /// Redshift refused the credential last given: one kept is forgotten, so the next `credential(for:)` gets a new one.
    func credentialRefused() async

    /// Where the cluster or workgroup takes connections, as AWS gives it with AWS credentials the sign-in got itself
    /// (single sign-on through IAM gets an IAM role's), for a connection that names no host and has no AWS settings to
    /// look it up with. Asked once, after the first `credential(for:)`. Nil when the sign-in has no AWS credentials of
    /// its own, as most don't; throws AWS's refusal with a sentence, as `RedshiftAWSClient.endpoint(of:)` does.
    func endpoint() async throws -> (host: String, port: Int)?
}

extension RedshiftCredentialProvider {
    /// Nothing is kept, so there's nothing to forget.
    public func credentialRefused() async {}

    /// The sign-in has no AWS credentials of its own to look the endpoint up with.
    public func endpoint() async throws -> (host: String, port: Int)? { nil }
}

/// Everything a credential provider may sign in with: the connection's settings and secrets, the person, and the
/// environment that AWS keys may come from.
public struct RedshiftSignInContext: Sendable {
    public var profile: RedshiftProfile
    public var secrets: ConnectionSecrets
    /// What a sign-in asks of the person; nil where nobody can answer (a task running on a schedule).
    public var interaction: (any RedshiftSignInInteraction)?
    /// The environment AWS keys and named profiles may be read from.
    public var environment: [String: String]
    /// The AWS folder's files that named AWS profiles are read from (`RedshiftAWSCredentialSource.profile(name:)`), as
    /// the app gives them; nil when the person hasn't allowed PuggleDB to read the folder.
    public var awsProfileFiles: (any RedshiftAWSProfileFiles)?

    public init(profile: RedshiftProfile, secrets: ConnectionSecrets, interaction: (any RedshiftSignInInteraction)? = nil,
                environment: [String: String] = ProcessInfo.processInfo.environment, awsProfileFiles: (any RedshiftAWSProfileFiles)? = nil) {
        self.profile = profile
        self.secrets = secrets
        self.interaction = interaction
        self.environment = environment
        self.awsProfileFiles = awsProfileFiles
    }
}

extension RedshiftAuthentication {
    /// The provider that hands the client this method's credentials: the password from the keychain, or the provider
    /// that the method's settings make. Throws, with a sentence, when the method can't be used as it's set up.
    public func credentialProvider(in context: RedshiftSignInContext) throws -> any RedshiftCredentialProvider {
        switch self {
        case .password: try RedshiftPasswordProvider(profile: context.profile, secrets: context.secrets)
        case .secretsManager(let settings): try settings.credentialProvider(in: context)
        case .iam(let settings): try settings.credentialProvider(in: context)
        case .browserSSO(let settings): try settings.credentialProvider(in: context)
        case .identityProviderToken(let settings): try settings.credentialProvider(in: context)
        }
    }
}

/// The database user's own password, from the keychain.
struct RedshiftPasswordProvider: RedshiftCredentialProvider {
    let credential: RedshiftPasswordCredential

    /// Throws when the profile has no user name.
    init(profile: RedshiftProfile, secrets: ConnectionSecrets) throws {
        let user = profile.user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty else {
            throw DatabaseError.configuration(message: "Enter the database user name to sign in to Amazon Redshift with a password.")
        }
        credential = RedshiftPasswordCredential(user: user, password: secrets.password ?? "")
    }

    func credential(for database: String) async throws -> RedshiftCredential {
        .password(credential)
    }
}
