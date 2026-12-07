import Foundation

/// Hands the wire client what a single sign-on or an identity provider's token gives, through `RedshiftSignIn`, which
/// keeps it for the connection until shortly before it expires; the client asks for every connection it opens.
struct RedshiftSignInProvider: RedshiftCredentialProvider {
    let signIn: RedshiftSignIn

    /// What the connection signs in with, whichever database it opens: a temporary password from IAM works for any
    /// database its user may open, and a token for any database.
    func credential(for database: String) async throws -> RedshiftCredential {
        try await signIn.credentials()
    }

    func credentialRefused() async {
        signIn.refused()
    }

    /// Where the cluster or workgroup takes connections, for a connection with no host: single sign-on through IAM asks
    /// AWS with the IAM role's credentials it got; IAM Identity Center and identity providers' tokens have no AWS
    /// credentials to ask with (nil).
    func endpoint() async throws -> (host: String, port: Int)? {
        try await signIn.endpoint()
    }
}

extension RedshiftSSOSettings {
    /// The provider that signs in through the browser when the client signs in, or with what an earlier sign-in kept.
    public func credentialProvider(in context: RedshiftSignInContext) throws -> any RedshiftCredentialProvider {
        RedshiftSignInProvider(signIn: RedshiftSignIn(target: RedshiftSignInTarget(profile: context.profile), method: .singleSignOn(self),
                                                      secrets: context.secrets, interaction: context.interaction,
                                                      databaseLogins: RedshiftSignInDatabaseLogins()))
    }
}

extension RedshiftTokenSettings {
    /// The provider that gets the token when the client signs in: from Microsoft Entra ID, or pasted.
    public func credentialProvider(in context: RedshiftSignInContext) throws -> any RedshiftCredentialProvider {
        RedshiftSignInProvider(signIn: RedshiftSignIn(target: RedshiftSignInTarget(profile: context.profile), method: .identityProviderToken(self),
                                                      secrets: context.secrets, interaction: context.interaction,
                                                      databaseLogins: RedshiftSignInDatabaseLogins()))
    }
}

/// What Redshift's single sign-on and identity-provider token sign-ins hold in this run of PuggleDB, to sign out of:
/// temporary database passwords and the IAM roles' credentials that got them, the roles chosen, ID and access tokens,
/// IAM Identity Center registrations, pasted tokens, and the refresh tokens connections were given or started with.
/// Sessions already open stay open; the next session a signed-out connection opens signs in again. The refresh tokens
/// in the keychain are the app's to delete.
public enum RedshiftSignInMemory {
    /// Signs these connections out.
    public static func signOut(_ connections: some Sequence<ConnectionProfile.ID>) {
        let ids = Set(connections)
        RedshiftSignInTokens.signOut(ids)
        for id in ids { RedshiftPastedTokens.forget(id) }
    }

    /// Signs every connection out.
    public static func signOutAll() {
        RedshiftSignInTokens.signOut(nil)
        RedshiftPastedTokens.forgetAll()
    }
}
