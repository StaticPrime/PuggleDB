import Foundation

// Amazon Redshift's names for the sign-in pieces it shares with Amazon DynamoDB (Kit/AWS/SignIn), and what in them is
// Redshift's own: IAM Identity Center's `redshift:connect` scope and its sentences, the `/redshift/` redirect path,
// Microsoft Entra ID's client for Redshift's native identity provider integration, and the Redshift attributes of a
// SAML response.

typealias RedshiftIdentityCenterRegistration = AWSIdentityCenterRegistration
typealias RedshiftIdentityCenterGrant = AWSIdentityCenterGrant
typealias RedshiftIdentityCenterTokens = AWSIdentityCenterTokens
typealias RedshiftIdentityCenterClient = AWSIdentityCenterClient
typealias RedshiftGrantRefused = AWSGrantRefused
typealias RedshiftOAuthClient = AWSOAuthClient
typealias RedshiftOAuthTokens = AWSOAuthTokens
typealias RedshiftOAuthGrant = AWSOAuthGrant
typealias RedshiftJWTClaims = AWSJWTClaims
typealias RedshiftPKCE = AWSPKCE
typealias RedshiftSAMLResponse = AWSSAMLResponse
typealias RedshiftSAMLElement = AWSSAMLElement
public typealias RedshiftSAMLRole = AWSSAMLRole
typealias RedshiftSignInHTTPRequest = AWSSignInHTTPRequest
typealias RedshiftSignInHTTPReply = AWSSignInHTTPReply
typealias RedshiftSignInHTTP = AWSSignInHTTP
typealias RedshiftURLSessionHTTP = AWSURLSessionSignInHTTP
typealias RedshiftSignInListener = AWSSignInListener
public typealias RedshiftSignInError = AWSSignInError
typealias RedshiftSignInTurns = AWSSignInTurns

// MARK: IAM Identity Center

extension AWSIdentityCenterClient {
    /// The scope Redshift's IAM Identity Center application grants.
    static let scope = "redshift:connect"

    /// Amazon Redshift's client for an instance: the scope `redshift:connect`, refusals that name Redshift's IAM Identity
    /// Center application, and registrations kept as Redshift has always kept them, without their scopes.
    init(aws: AWSHTTPClient, region: String, issuerURL: String, displayName: String) {
        self.init(aws: aws, region: region, issuerURL: issuerURL, displayName: displayName, scopes: [Self.scope],
                  refusals: Refusals(notAssigned: "IAM Identity Center refused the sign-in: the user isn’t assigned to Redshift’s IAM Identity Center application. Ask whoever manages IAM Identity Center to assign them, or a group they’re in.",
                                     scopeRefused: "IAM Identity Center refused the scope redshift:connect. Redshift’s IAM Identity Center application must be set up for the instance."))
        recordsScopes = false
    }
}

// MARK: Identity providers

extension AWSOAuthClient {
    /// The path the browser comes back to.
    static let redirectPath = "/redshift/"

    /// `http://localhost:<port>/redshift/`: the redirect address for a listener on `port`.
    static func redirectURI(port: UInt16) -> String {
        "http://localhost:\(port)" + redirectPath
    }

    /// Microsoft Entra ID's client for the connection's token settings: the tenant's endpoints under the authority, the
    /// app's client ID, its API scope with `openid` and `offline_access`, and the form-post redirect Redshift's native
    /// identity provider sign-in uses.
    static func entra(_ settings: RedshiftTokenSettings, clientSecret: String?, port: UInt16) throws -> RedshiftOAuthClient {
        let tenant = settings.tenantID.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientID = settings.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = settings.scope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tenant.isEmpty else { throw RedshiftSignInError.configuration("Enter the directory (tenant) ID of the organization’s Microsoft Entra ID.") }
        guard tenant.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else {
            throw RedshiftSignInError.configuration("\(tenant) isn’t a directory (tenant) ID: it’s a GUID or a domain name, like contoso.onmicrosoft.com.")
        }
        guard !clientID.isEmpty else { throw RedshiftSignInError.configuration("Enter the application (client) ID of the app registered for Redshift in Microsoft Entra ID.") }
        guard !scope.isEmpty else {
            throw RedshiftSignInError.configuration("Enter the scope of the app’s API that Redshift’s identity provider expects, like api://\(clientID)/jdbc_login.")
        }
        let authorityText = settings.authority.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let authority = try RedshiftSignInError.address(authorityText.isEmpty ? RedshiftTokenSettings.defaultAuthority : authorityText,
                                                              named: "Microsoft Entra ID sign-in address") else {
            throw RedshiftSignInError.configuration("Enter where Microsoft Entra ID signs people in, like https://login.microsoftonline.com.")
        }
        let base = authority.appending(path: tenant).appending(path: "oauth2/v2.0")
        let given = scope.split(separator: " ").map(String.init)
        let scopes = ["openid", "offline_access"].filter { !given.contains($0) } + given
        return RedshiftOAuthClient(authorizationURL: base.appending(path: "authorize"), tokenURL: base.appending(path: "token"), clientID: clientID,
                                   clientSecret: clientSecret, scope: scopes.joined(separator: " "), redirectURI: redirectURI(port: port),
                                   responseMode: "form_post", providerName: "Microsoft Entra ID")
    }

    /// The OpenID Connect client for the connection's single sign-on settings: the endpoints it names, else those the
    /// issuer's discovery document names.
    static func openIDConnect(_ settings: RedshiftSSOSettings, clientSecret: String?, port: UInt16, http: any RedshiftSignInHTTP,
                              timeout: TimeInterval = 30) async throws -> RedshiftOAuthClient {
        try await openIDConnect(issuerURL: settings.issuerURL, authorizationURL: settings.authorizationURL, tokenURL: settings.tokenURL,
                                clientID: settings.clientID, clientSecret: clientSecret, scope: settings.scope,
                                defaultScopes: ["openid", "email", "profile", "offline_access"], redirectURI: redirectURI(port: port), http: http,
                                timeout: timeout)
    }
}

// MARK: SAML

/// The Redshift attributes of a SAML response, which say who signs in to the database and which groups they join:
/// `https://redshift.amazon.com/SAML/Attributes/DbUser`, `…/AutoCreate`, `…/DbGroups` (one value per group),
/// `…/ForceLowercase` and `…/AllowDbUserOverride`; RoleSessionName names the database user when there's no DbUser.
extension AWSSAMLResponse {
    static let dbUserAttribute = "https://redshift.amazon.com/SAML/Attributes/DbUser"
    static let autoCreateAttribute = "https://redshift.amazon.com/SAML/Attributes/AutoCreate"
    static let dbGroupsAttribute = "https://redshift.amazon.com/SAML/Attributes/DbGroups"
    static let forceLowercaseAttribute = "https://redshift.amazon.com/SAML/Attributes/ForceLowercase"
    static let allowDbUserOverrideAttribute = "https://redshift.amazon.com/SAML/Attributes/AllowDbUserOverride"

    /// The database user it names (DbUser, else RoleSessionName).
    var dbUser: String? { first(Self.dbUserAttribute) ?? first(Self.roleSessionNameAttribute) }

    /// Whether it says to create the database user when it doesn't exist.
    var autoCreate: Bool? { flag(Self.autoCreateAttribute) }

    /// The database groups it names.
    var dbGroups: [String] {
        // One value per group, though some identity providers send them in one value with commas.
        (attributes[Self.dbGroupsAttribute] ?? []).flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Whether it says to lowercase the groups.
    var forceLowercase: Bool? { flag(Self.forceLowercaseAttribute) }

    /// Whether it says its database user wins over the connection's.
    var allowsDbUserOverride: Bool? { flag(Self.allowDbUserOverrideAttribute) }
}
