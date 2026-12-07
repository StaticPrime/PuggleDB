import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift sign-in settings")
struct RedshiftSignInSettingsTests {
    @Test("Single sign-on settings start with SAML, port 7890, two minutes for the browser and 15-minute passwords, and older files read with those defaults: catches a missing field failing the whole connection")
    func singleSignOnDefaults() throws {
        let settings = RedshiftSSOSettings()
        #expect(settings.kind == .saml && settings.listenPort == 7890 && settings.responseTimeoutSeconds == 120 && settings.durationSeconds == 900)
        #expect(settings.autoCreate == nil && settings.dbGroups.isEmpty && !settings.forceLowercase && !settings.prefersIdentityProviderUser)
        #expect(try JSONDecoder().decode(RedshiftSSOSettings.self, from: Data("{}".utf8)) == settings)

        let older = try JSONDecoder().decode(RedshiftSSOSettings.self, from: Data(#"{"kind": "identityCenter", "issuerURL": "https://identitycenter.amazonaws.com/ssoins-1"}"#.utf8))
        #expect(older.kind == .identityCenter && older.issuerURL == "https://identitycenter.amazonaws.com/ssoins-1")
        #expect(older.listenPort == RedshiftSSOSettings.defaultListenPort && older.region.isEmpty && older.clientDisplayName.isEmpty)
    }

    @Test("Every single sign-on field survives saving and reading back, a yes-or-no left unset staying unset: catches AutoCreate read as no")
    func singleSignOnRoundTrip() throws {
        let settings = RedshiftSSOSettings(kind: .oidc, loginURL: "https://idp.example.com/app/aws/sso", preferredRole: "arn:aws:iam::123456789012:role/Analyst",
                                           issuerURL: "https://login.example.com", authorizationURL: "https://login.example.com/authorize",
                                           tokenURL: "https://login.example.com/token", clientID: "puggledb", scope: "openid email", roleARN: "arn:aws:iam::123456789012:role/Web",
                                           roleSessionName: "alice", region: "us-east-1", identityNamespace: "AWSIDC", clientDisplayName: "PuggleDB on alice's Mac",
                                           dbGroups: ["analysts", "Readers"], autoCreate: true, forceLowercase: true, prefersIdentityProviderUser: true,
                                           durationSeconds: 3600, listenPort: 7891, responseTimeoutSeconds: 300)
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(RedshiftSSOSettings.self, from: data) == settings)

        var unset = settings
        unset.autoCreate = nil
        #expect(try JSONDecoder().decode(RedshiftSSOSettings.self, from: JSONEncoder().encode(unset)).autoCreate == nil)
    }

    @Test("Single sign-on names its kind, says which kinds go through IAM, and which secrets each keeps: catches IAM Identity Center asking for a client secret")
    func singleSignOnKinds() {
        #expect(RedshiftSSOSettings(kind: .saml).displayName == "Single Sign-On (SAML)")
        #expect(RedshiftSSOSettings(kind: .identityCenter).displayName == "Single Sign-On (IAM Identity Center)")
        #expect(RedshiftSSOSettings(kind: .saml).signsInThroughIAM && RedshiftSSOSettings(kind: .oidc).signsInThroughIAM)
        #expect(!RedshiftSSOSettings(kind: .identityCenter).signsInThroughIAM)
        #expect(RedshiftSSOSettings(kind: .saml).secretKinds.isEmpty)
        #expect(RedshiftSSOSettings(kind: .oidc).secretKinds == [.clientSecret, .oauthRefreshToken])
        #expect(RedshiftSSOSettings(kind: .identityCenter).secretKinds == [.oauthRefreshToken])
    }

    @Test("Token settings start with Microsoft Entra ID in the browser at login.microsoftonline.com, read older files with defaults and keep every field: catches a national cloud's address lost on saving")
    func tokenSettings() throws {
        let defaults = RedshiftTokenSettings()
        #expect(defaults.source == .browser && defaults.pastedKind == .identityProviderJWT && defaults.authority == "https://login.microsoftonline.com")
        #expect(defaults.listenPort == 7890 && defaults.responseTimeoutSeconds == 120)
        #expect(try JSONDecoder().decode(RedshiftTokenSettings.self, from: Data("{}".utf8)) == defaults)

        let settings = RedshiftTokenSettings(source: .pasted, pastedKind: .identityCenterJWT, providerName: "entra_idp", identityNamespace: "AWSIDC",
                                             tenantID: "contoso.onmicrosoft.com", clientID: "11111111-2222-3333-4444-555555555555",
                                             scope: "api://11111111-2222-3333-4444-555555555555/jdbc_login", authority: "https://login.microsoftonline.us",
                                             listenPort: 8123, responseTimeoutSeconds: 60)
        #expect(try JSONDecoder().decode(RedshiftTokenSettings.self, from: JSONEncoder().encode(settings)) == settings)
        #expect(settings.displayName == "Identity Provider Token (Pasted Token)" && settings.secretKinds.isEmpty)
        #expect(defaults.secretKinds == [.clientSecret, .oauthRefreshToken])
        #expect(!RedshiftPastedTokenKind.identityProviderJWT.isIdentityCenter && RedshiftPastedTokenKind.identityCenterAccessToken.isIdentityCenter)
    }

    @Test("A pasted token is kept per connection in memory, trimmed, and an empty one forgets it: catches whitespace from the clipboard sent to Redshift")
    func pastedTokens() {
        let first = ConnectionProfile.ID(UUID())
        let second = ConnectionProfile.ID(UUID())
        RedshiftPastedTokens.setPastedToken("  eyJ.token.one \n", for: first)
        #expect(RedshiftPastedTokens.hasPastedToken(for: first) && !RedshiftPastedTokens.hasPastedToken(for: second))
        #expect(RedshiftPastedTokens.pastedToken(for: first) == "eyJ.token.one")
        RedshiftPastedTokens.setPastedToken("   ", for: first)
        #expect(!RedshiftPastedTokens.hasPastedToken(for: first))
        RedshiftPastedTokens.setPastedToken("eyJ.token.two", for: second)
        RedshiftPastedTokens.forget(second)
        #expect(!RedshiftPastedTokens.hasPastedToken(for: second))
    }
}
