import Foundation

extension RedshiftAuthentication {
    /// The prefix GetClusterCredentials gives a database user it doesn't create: "IAM:alice".
    static let uncreatedUserPrefix = "IAM:"

    /// The sentence that follows Redshift's refusal (SQLSTATE 28000 or 28P01) of a database user GetClusterCredentials
    /// gave a temporary password for without creating it ("IAM:alice"): AWS gives the password whether or not the user
    /// exists, and Redshift refuses it at sign-in when the user doesn't. Only the sign-ins that ask for a database user
    /// by name get it, naming the editor's own controls: IAM credentials as a database user, and SAML or OpenID Connect
    /// on a cluster.
    ///
    /// Nil for any other refusal or sign-in. Redshift makes the other users itself as they sign in: "IAMA:alice" when
    /// the connection creates the user, an IAM identity's own (GetClusterCredentialsWithIAM, Serverless GetCredentials),
    /// and an identity provider's ("aad:alice@example.com", "awsidc:alice@example.com"). A password names its user.
    func missingUserHint(for notice: PGNotice, user: String, deployment: RedshiftDeployment) -> String? {
        guard notice.code == "28000" || notice.code == "28P01", RedshiftSignInErrors.refusesCredential(notice),
              user.hasPrefix(Self.uncreatedUserPrefix) else { return nil }
        let name = String(user.dropFirst(Self.uncreatedUserPrefix.count))
        let missing = "The database user \(name) may not exist yet:"
        switch self {
        case .iam(let settings) where !settings.usesIAMIdentity:
            return missing + " turn on “Create the user when it doesn’t exist” in the connection’s Authentication settings, or enter a database user "
                + "that exists."
        case .browserSSO(let settings) where settings.signsInThroughIAM && deployment != .serverless:
            let create = " set “Create the user” to “When it doesn’t exist” in the connection’s Authentication settings"
            // The identity provider's user wins over the connection's while the connection prefers it.
            return missing + create + (settings.prefersIdentityProviderUser ? "." : ", or enter a database user that exists.")
        default:
            return nil
        }
    }
}
