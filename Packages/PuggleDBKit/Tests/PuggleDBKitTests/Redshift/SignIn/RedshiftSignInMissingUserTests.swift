import Foundation
import Testing
@testable import PuggleDBKit

/// The sentence after Redshift's refusal of a database user that may not exist yet: an IAM: user (GetClusterCredentials
/// without AutoCreate) refused with SQLSTATE 28000 or 28P01, for the sign-ins that ask for a database user by name; and
/// nothing for the users Redshift makes itself, or a password's.
@Suite("Redshift sign-ins refused for a database user that may not exist yet", .timeLimit(.minutes(1)))
struct RedshiftSignInMissingUserTests {
    static let iamSentence = "The database user alice may not exist yet: turn on “Create the user when it doesn’t exist” in the connection’s "
        + "Authentication settings, or enter a database user that exists."
    static let ssoSentence = "The database user alice may not exist yet: set “Create the user” to “When it doesn’t exist” in the connection’s "
        + "Authentication settings, or enter a database user that exists."

    static let iamUser = RedshiftAuthentication.iam(RedshiftIAMSettings())
    static let iamIdentity = RedshiftAuthentication.iam(RedshiftIAMSettings(usesIAMIdentity: true))
    static let saml = RedshiftAuthentication.browserSSO(RedshiftSSOSettings(kind: .saml))
    static let oidc = RedshiftAuthentication.browserSSO(RedshiftSSOSettings(kind: .oidc))
    static let identityCenter = RedshiftAuthentication.browserSSO(RedshiftSSOSettings(kind: .identityCenter))
    static let entra = RedshiftAuthentication.identityProviderToken(RedshiftTokenSettings(source: .browser))
    static let pastedJWT = RedshiftAuthentication.identityProviderToken(RedshiftTokenSettings(source: .pasted, pastedKind: .identityProviderJWT))
    static let pastedIdentityCenter = RedshiftAuthentication.identityProviderToken(
        RedshiftTokenSettings(source: .pasted, pastedKind: .identityCenterAccessToken))
    static let secretsManager = RedshiftAuthentication.secretsManager(RedshiftSecretsManagerSettings(secretID: "puggledb-test"))

    /// Redshift refusing `user` at sign-in, in the words it's believed to use.
    static func refusal(_ user: String, code: String = "28000") -> PGNotice {
        PGNotice(severity: "FATAL", code: code, message: "password authentication failed for user \"\(user)\"")
    }

    static func hint(_ authentication: RedshiftAuthentication, _ user: String, code: String = "28000",
                     deployment: RedshiftDeployment = .provisioned) -> String? {
        authentication.missingUserHint(for: refusal(user, code: code), user: user, deployment: deployment)
    }

    /// The sentence opening a session fails with, signing in with `credentials`.
    static func failure(_ server: RedshiftScriptedServer, _ profile: RedshiftProfile, secrets: ConnectionSecrets = ConnectionSecrets(),
                        credentials: any RedshiftCredentialProvider) async -> String {
        do {
            let session = try await RedshiftConnector.scripted(credentials).open(profile, secrets: secrets)
            await session.disconnect()
            return "connected"
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    @Test("An IAM: user refused with 28000 or 28P01, in whatever words, may not exist yet: IAM credentials as a database user (a cluster's, or a workgroup's through the cluster API) and SAML or OpenID Connect on a cluster say so with the editor's own controls, and one that prefers the identity provider's user isn't told to enter one: catches the bare refusal of a user AutoCreate would have made")
    func mayNotExist() {
        for code in ["28000", "28P01"] {
            #expect(Self.hint(Self.iamUser, "IAM:alice", code: code) == Self.iamSentence)
            #expect(Self.hint(Self.iamUser, "IAM:alice", code: code, deployment: .serverless) == Self.iamSentence)
            #expect(Self.hint(Self.saml, "IAM:alice", code: code) == Self.ssoSentence)
            #expect(Self.hint(Self.oidc, "IAM:alice", code: code) == Self.ssoSentence)
        }
        let otherWords = PGNotice(severity: "FATAL", code: "28000", message: "user \"IAM:alice\" does not exist")
        #expect(Self.saml.missingUserHint(for: otherWords, user: "IAM:alice", deployment: .provisioned) == Self.ssoSentence)
        let prefers = RedshiftAuthentication.browserSSO(RedshiftSSOSettings(kind: .oidc, prefersIdentityProviderUser: true))
        #expect(Self.hint(prefers, "IAM:alice")
            == "The database user alice may not exist yet: set “Create the user” to “When it doesn’t exist” in the connection’s Authentication settings.")
    }

    @Test("Nothing is added where Redshift makes the user itself, the sign-in has nothing to turn on, or the refusal is about something else: IAMA:, the IAM identity itself, SAML and OpenID Connect on Serverless, IAM Identity Center, Microsoft Entra ID, pasted tokens, AWS Secrets Manager, a plain password, and an IAM: user refused for TLS, a missing database, a permission or a cluster that's starting: catches a sentence that sends someone to a setting that can't help")
    func notMissing() {
        // AutoCreate is on, so the cluster makes the user as it signs in.
        #expect(Self.hint(Self.iamUser, "IAMA:alice") == nil)
        #expect(Self.hint(Self.saml, "IAMA:alice") == nil)
        #expect(Self.hint(Self.oidc, "IAMA:alice@puggledb.test") == nil)
        // The IAM identity's own user, which Redshift maps to it.
        #expect(Self.hint(Self.iamIdentity, "IAM:alice") == nil)
        #expect(Self.hint(Self.iamIdentity, "IAMR:analyst", deployment: .serverless) == nil)
        // A Serverless workgroup names the user after the IAM role (GetCredentials).
        for sso in [Self.saml, Self.oidc] {
            #expect(Self.hint(sso, "IAMR:puggledb-saml", deployment: .serverless) == nil)
            #expect(Self.hint(sso, "IAM:alice", deployment: .serverless) == nil)
        }
        // Identity providers' users, which Redshift makes when they first sign in.
        #expect(Self.hint(Self.identityCenter, "awsidc:alice@puggledb.test") == nil)
        #expect(Self.hint(Self.entra, "aad:alice@puggledb.test") == nil)
        #expect(Self.hint(Self.pastedJWT, "aad:bob@puggledb.test") == nil)
        #expect(Self.hint(Self.pastedIdentityCenter, "awsidc:bob@puggledb.test") == nil)
        // Whatever the name, these sign-ins have no AutoCreate to turn on.
        for other in [Self.identityCenter, Self.entra, Self.pastedJWT, Self.secretsManager, RedshiftAuthentication.password] {
            #expect(Self.hint(other, "IAM:alice") == nil)
        }
        #expect(Self.hint(.password, "alice") == nil)
        #expect(Self.hint(Self.secretsManager, "puggle") == nil)
        // Refusals about something else.
        let tls = PGNotice(severity: "FATAL", code: "28000",
                           message: "no pg_hba.conf entry for host \"::ffff:10.0.0.1\", user \"IAM:alice\", database \"dev\", SSL off")
        #expect(Self.saml.missingUserHint(for: tls, user: "IAM:alice", deployment: .provisioned) == nil)
        for (code, message) in [("3D000", "database \"sales\" does not exist"), ("42501", "permission denied for database sales"),
                                ("57P03", "the database system is starting up")] {
            let notice = PGNotice(severity: "FATAL", code: code, message: message)
            #expect(Self.iamUser.missingUserHint(for: notice, user: "IAM:alice", deployment: .provisioned) == nil)
            #expect(Self.saml.missingUserHint(for: notice, user: "IAM:alice", deployment: .provisioned) == nil)
        }
    }

    @Test("Through the client, an IAM: password Redshift refuses, after its provider was told and had nothing new, ends with the sentence for SAML, OpenID Connect (28P01, in other words) and IAM credentials; a plain password, one whose user is named IAM:alice, and an aad: user's token end as before: catches the sentence left off the window's error, or put on the wrong one")
    func throughTheClient() async throws {
        let server = try await RedshiftScriptedServer.start { $0.auth = .md5(password: "temporary-password") }
        defer { server.stop() }
        let refused = "Amazon Redshift refused the temporary credentials for IAM:alice: password authentication failed for user \"IAM:alice\"."
        let stale = RedshiftTestCredentials.password("stale", user: "IAM:alice")

        let saml = RedshiftTestCredentials([stale])
        #expect(await Self.failure(server, server.profile(user: "alice") { $0.authentication = Self.saml }, credentials: saml)
            == refused + " " + Self.ssoSentence)
        #expect(await saml.refusals == 1)

        let iam = RedshiftTestCredentials([stale])
        let iamProfile = server.profile(user: "alice") { profile in
            profile.authentication = Self.iamUser
            profile.aws = RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIAPUGGLEDBRSTEST01"))
            profile.region = "us-west-2"
        }
        let keys = ConnectionSecrets(awsSecretAccessKey: "PuggleDBRedshiftTestSecretAccessKey00001")
        #expect(await Self.failure(server, iamProfile, secrets: keys, credentials: iam) == refused + " " + Self.iamSentence)

        let password = RedshiftTestCredentials([RedshiftTestCredentials.password("wrong")])
        #expect(await Self.failure(server, server.profile(), credentials: password)
            == "Amazon Redshift refused the password for puggle: it’s wrong, or puggle can’t sign in with a password.")
        #expect(await Self.failure(server, server.profile(user: "IAM:alice"), credentials: RedshiftTestCredentials([stale])) == refused)

        let otherWords = try await RedshiftScriptedServer.start { settings in
            settings.startupRefusal = { startup in
                PGNotice(severity: "FATAL", code: "28P01", message: "user \"\(startup["user"] ?? "")\" does not exist")
            }
        }
        defer { otherWords.stop() }
        let oidc = RedshiftTestCredentials([stale])
        #expect(await Self.failure(otherWords, otherWords.profile(user: "") { $0.authentication = Self.oidc }, credentials: oidc)
            == "Amazon Redshift refused to sign in IAM:alice: user \"IAM:alice\" does not exist. " + Self.ssoSentence)

        let tokens = try await RedshiftScriptedServer.start { settings in
            settings.offersTLS = true
            settings.auth = .token("tok-123")
            settings.startupRefusal = { _ in Self.refusal("aad:bob@puggledb.test") }
        }
        defer { tokens.stop() }
        let token = RedshiftTestCredentials([.identityProviderToken(RedshiftIdentityProviderToken(token: "tok-123", identityProviderType: "AzureAD"))])
        let entraProfile = tokens.profile(user: "", sslMode: .require) { profile in
            profile.host = "localhost"
            profile.authentication = Self.entra
        }
        #expect(await Self.failure(tokens, entraProfile, credentials: token)
            == "Amazon Redshift refused the identity provider’s token: password authentication failed for user \"aad:bob@puggledb.test\".")
    }
}
