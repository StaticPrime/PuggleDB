import Foundation
import os

/// What a front's check of an identity provider's token (Redshift's code 14) found.
public enum RedshiftStandInTokenVerdict: Sendable, Hashable {
    /// The token is good: the session runs as `user` ("aad:alice@puggledb.test", "awsidc:alice@puggledb.test"), made on
    /// first use, with `roles` ("aad:puggledb-analysts") granted from the token's groups.
    case accepted(user: String, roles: [String])
    /// The token is refused, with a sentence saying why.
    case refused(String)
}

/// The local Redshift stand-in's test identity providers: who they sign in, the key their tokens are signed with, and
/// every token, code and assertion they've issued. Their HTTP listener, the fake AWS endpoint's IAM Identity Center and
/// STS, and the fronts' code-14 check share one of these.
///
/// They play three kinds of provider, all made up and local:
/// - a Microsoft Entra ID-like tenant for Redshift's native identity provider integration (`puggle_entra`, type
///   azure): access tokens are RS256 JWTs whose issuer is `<base URL>/<tenant>/v2.0` and whose audience is
///   `api://<client ID>`;
/// - an OpenID Connect provider for IAM federation (AssumeRoleWithWebIdentity), whose issuer is the base URL;
/// - an IAM Identity Center instance (`puggle_idc`, type awsidc), whose access tokens are opaque, as AWS's are.
public final class RedshiftStandInIdentityProviders: Sendable {
    /// A person the test identity providers sign in.
    public struct Person: Sendable, Hashable {
        /// "alice@puggledb.test": the user name every provider knows them by (`upn`, `email`, IAM Identity Center's
        /// user name).
        public var userName: String
        public var displayName: String
        /// The identity provider's groups, which Redshift's native integration grants as roles ("aad:puggledb-analysts").
        public var groups: [String]
        /// The database user SAML's `DbUser` names, the groups its `DbGroups` names, and its `AutoCreate`.
        public var databaseUser: String
        public var databaseGroups: [String]
        public var autoCreate: Bool
        /// A made-up object ID: the tokens' `oid` and `sub`.
        public var objectID: String

        public init(userName: String, displayName: String, groups: [String], databaseUser: String, databaseGroups: [String], autoCreate: Bool,
                    objectID: String) {
            self.userName = userName
            self.displayName = displayName
            self.groups = groups
            self.databaseUser = databaseUser
            self.databaseGroups = databaseGroups
            self.autoCreate = autoCreate
            self.objectID = objectID
        }

        /// Signed in unless a sign-in names someone else: in group "puggledb-analysts", and for SAML the database user
        /// "alice", made on first use, in "puggle_readers".
        public static let alice = Person(userName: "alice@puggledb.test", displayName: "Alice Puggle", groups: ["puggledb-analysts"],
                                         databaseUser: "alice", databaseGroups: ["puggle_readers"], autoCreate: true,
                                         objectID: "a11ce000-0000-4000-8000-000000000001")
        /// In no group, and for SAML the database user "bob", not made on first use.
        public static let bob = Person(userName: "bob@puggledb.test", displayName: "Bob Puggle", groups: [], databaseUser: "bob", databaseGroups: [],
                                       autoCreate: false, objectID: "b0b00000-0000-4000-8000-000000000002")
    }

    /// Everyone the providers sign in.
    public static let people: [Person] = [.alice, .bob]

    /// The Entra-like tenant's directory ID.
    public static let tenantID = "c0ffee12-3abc-4000-8000-000000007e57"
    /// The application (client) ID of the Entra-like app registered for Redshift.
    public static let entraClientID = "c0ffee12-3abc-4000-8000-00000000c11e"
    /// The audience Redshift's `puggle_entra` provider takes: `api://<client ID>`.
    public static let entraAudience = "api://" + entraClientID
    /// The scope a sign-in for Redshift asks for.
    public static let entraScope = entraAudience + "/jdbc_login"
    /// The OpenID Connect provider's client for IAM federation (a public client, with PKCE).
    public static let oidcClientID = "puggledb-oidc"
    /// The IAM Identity Center instance's issuer URL.
    public static let identityCenterIssuer = "https://identitycenter.amazonaws.com/ssoins-c0ffee123abc0001"
    /// How long access and ID tokens last, in seconds.
    public static let tokenLifetime: TimeInterval = 3600

    public let configuration: RedshiftStandInConfiguration
    let key: RedshiftStandInSigningKey
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// What they've issued.
    struct State: Sendable {
        /// The listener's base URL ("http://127.0.0.1:52011") once it runs.
        var baseURL = "http://127.0.0.1"
        /// IAM Identity Center's access tokens, by token.
        var identityCenterTokens: [String: IssuedToken] = [:]
        /// Refresh tokens (IAM Identity Center's and the OAuth provider's), by token.
        var refreshTokens: [String: IssuedToken] = [:]
        /// Authorization codes not yet used, by code.
        var codes: [String: AuthorizationCode] = [:]
        /// SAML assertions issued, by ID, and whether STS has taken each.
        var assertions: [String: SAMLAssertion] = [:]
        /// IAM Identity Center's registered clients, by client ID.
        var clients: [String: RegisteredClient] = [:]
        /// Tokens issued before this have expired (SIGUSR2, `/standin/expire`).
        var expiredBefore: Date?
        /// When each JWT the providers signed was minted, by its token ID (an Entra-like token's `uti`, an OpenID
        /// Connect token's `jti`). A JWT's `iat` keeps whole seconds only, so it alone can't tell a token minted just
        /// after `expiredBefore` from one minted just before it in the same second. Entries from before the cutoff are
        /// dropped as it moves: their `iat` says the same.
        var mintedAt: [String: Date] = [:]
        /// Who signs in when a sign-in doesn't say.
        var defaultPerson = Person.alice
        /// Whether the next sign-in is refused, as a person who cancels would.
        var refusesNextSignIn = false
    }

    /// A token they issued: for whom, to which client, until when.
    struct IssuedToken: Sendable {
        var person: Person
        var clientID: String
        var scopes: [String]
        var issuedAt: Date
        var expiresAt: Date
    }

    /// An authorization code waiting to be exchanged.
    struct AuthorizationCode: Sendable {
        var person: Person
        var clientID: String
        var redirectURI: String
        var codeChallenge: String?
        var scopes: [String]
        var nonce: String?
        /// The issuer whose sign-in made it: the OpenID Connect provider's, the Entra-like tenant's or IAM Identity
        /// Center's; only that issuer's token endpoint takes it.
        var issuer: String
        var tenant: String?
        var expiresAt: Date
        /// How long the tokens it's exchanged for last, in seconds.
        var lifetime: TimeInterval = RedshiftStandInIdentityProviders.tokenLifetime
    }

    /// A SAML assertion the provider issued.
    struct SAMLAssertion: Sendable {
        var person: Person
        var roles: [String]
        var issuedAt: Date
        var expiresAt: Date
        var isUsed: Bool
    }

    /// A client registered with IAM Identity Center (RegisterClient).
    struct RegisteredClient: Sendable {
        var name: String
        var secret: String
        var redirectURIs: [String]
        var grantTypes: [String]
        var scopes: [String]
        var issuedAt: Date
        var expiresAt: Date
    }

    /// Providers for the identity providers and namespaces `configuration` names. Throws when Security can't make the
    /// signing key.
    public init(configuration: RedshiftStandInConfiguration) throws {
        self.configuration = configuration
        key = try RedshiftStandInSigningKey()
    }

    // MARK: Settings

    /// The listener's base URL: "http://127.0.0.1:52011".
    public var baseURL: String { state.withLock { $0.baseURL } }

    /// Sets the listener's base URL once it runs.
    func setBaseURL(_ url: String) {
        state.withLock { $0.baseURL = url }
    }

    /// Signs in `person` when a sign-in doesn't say who (`login_hint`), from now on.
    public func signInByDefault(as person: Person) {
        state.withLock { $0.defaultPerson = person }
    }

    /// Refuses the next sign-in in the browser, as one the person cancels: the provider sends `access_denied` back.
    public func refuseNextSignIn() {
        state.withLock { $0.refusesNextSignIn = true }
    }

    /// Expires every token, code and assertion issued so far, as SIGUSR2 asks: one issued after `date` is never expired
    /// by it, one issued before it always is, in the same second too.
    public func expireEverything(at date: Date = Date()) {
        state.withLock { state in
            let cutoff = max(state.expiredBefore ?? date, date)
            state.expiredBefore = cutoff
            state.mintedAt = state.mintedAt.filter { $0.value >= cutoff }
            state.identityCenterTokens = state.identityCenterTokens.mapValues { token in
                var token = token
                token.expiresAt = min(date, token.expiresAt)
                return token
            }
            state.refreshTokens = state.refreshTokens.mapValues { token in
                var token = token
                token.expiresAt = min(date, token.expiresAt)
                return token
            }
            state.codes.removeAll()
            state.assertions = state.assertions.mapValues { assertion in
                var assertion = assertion
                assertion.expiresAt = min(date, assertion.expiresAt)
                return assertion
            }
        }
    }

    /// The Entra-like tenant's issuer: "<base URL>/<tenant>/v2.0".
    public func entraIssuer(tenant: String = RedshiftStandInIdentityProviders.tenantID) -> String {
        baseURL + "/" + tenant + "/v2.0"
    }

    /// The OpenID Connect provider's issuer: the base URL.
    public var oidcIssuer: String { baseURL }

    /// The SAML identity provider's issuer (its entity ID): "<base URL>/saml".
    public var samlIssuer: String { baseURL + "/saml" }

    /// The person with `userName` (any case), or nil.
    public static func person(named userName: String) -> Person? {
        people.first { $0.userName.caseInsensitiveCompare(userName.trimmingCharacters(in: .whitespaces)) == .orderedSame }
    }

    /// The person a sign-in names, by user name ("alice@puggledb.test"), the part before the "@" ("alice") or database
    /// user, in any case; nil when no one has that name.
    public static func person(matching name: String) -> Person? {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return person(named: name) ?? people.first { person in
            let short = person.userName.split(separator: "@").first.map(String.init) ?? person.userName
            return short.caseInsensitiveCompare(name) == .orderedSame || person.databaseUser.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    /// Whether PKCE's `verifier` answers `challenge`: its SHA-256 in base64url (S256). With no challenge there's nothing
    /// to answer, so any verifier, or none, does.
    static func verifies(_ verifier: String?, challenge: String?) -> Bool {
        guard let challenge else { return true }
        guard let verifier, (43...128).contains(verifier.utf8.count) else { return false }
        return RedshiftStandInJWT.base64URL(RedshiftStandInDigest.sha256(Array(verifier.utf8))) == challenge
    }

    // MARK: Tokens for tests

    /// An Entra-like access token for Redshift's native integration: RS256, for `person`, lasting `lifetime` seconds
    /// from `date`, with the tenant's issuer and `audience`.
    public func entraAccessToken(for person: Person = .alice, audience: String = RedshiftStandInIdentityProviders.entraAudience,
                                 lifetime: TimeInterval = RedshiftStandInIdentityProviders.tokenLifetime, at date: Date = Date()) -> String {
        signedToken(entraClaims(for: person, audience: audience, tenant: Self.tenantID, scopes: ["jdbc_login"], lifetime: lifetime, at: date),
                    idClaim: "uti", at: date)
    }

    /// The claims of an Entra-like access token.
    func entraClaims(for person: Person, audience: String, tenant: String, scopes: [String], lifetime: TimeInterval, at date: Date) -> [String: Any] {
        let issued = Int(date.timeIntervalSince1970)
        return ["iss": entraIssuer(tenant: tenant), "aud": audience, "iat": issued, "nbf": issued, "exp": issued + Int(lifetime),
                "upn": person.userName, "preferred_username": person.userName, "email": person.userName, "name": person.displayName,
                "groups": person.groups, "oid": person.objectID, "sub": person.objectID, "tid": tenant, "azp": Self.entraClientID,
                "scp": scopes.joined(separator: " "), "ver": "2.0"]
    }

    /// An OpenID Connect ID token for `person`, for `clientID`, as IAM federation and IAM Identity Center's trusted
    /// token issuers take it.
    public func oidcIDToken(for person: Person = .alice, clientID: String = RedshiftStandInIdentityProviders.oidcClientID, nonce: String? = nil,
                            lifetime: TimeInterval = RedshiftStandInIdentityProviders.tokenLifetime, at date: Date = Date()) -> String {
        let issued = Int(date.timeIntervalSince1970)
        var claims: [String: Any] = ["iss": oidcIssuer, "aud": clientID, "iat": issued, "nbf": issued, "exp": issued + Int(lifetime),
                                     "sub": person.objectID, "email": person.userName, "email_verified": true, "name": person.displayName,
                                     "preferred_username": person.userName, "groups": person.groups]
        if let nonce { claims["nonce"] = nonce }
        return signedToken(claims, idClaim: "jti", at: date)
    }

    /// A JWT of `claims` signed with the providers' key, minted at `date`: it gets a token ID in `idClaim` ("uti" for
    /// the Entra-like tenant, "jti" for OpenID Connect), and the providers keep when it was minted, so expiring
    /// everything at a moment of the same second still tells it apart (`isExpiredByCutoff`).
    func signedToken(_ claims: [String: Any], idClaim: String, at date: Date) -> String {
        let id = RedshiftStandInJWT.base64URL(RedshiftStandInDigest.randomBytes(16))
        var claims = claims
        claims[idClaim] = id
        state.withLock { $0.mintedAt[id] = date }
        return RedshiftStandInJWT.make(claims: claims, key: key)
    }

    /// Whether everything issued before the token's mint has expired (`expireEverything`): by when the providers minted
    /// it, when its token ID (`uti` or `jti`) is theirs, else by its `iat`.
    func isExpiredByCutoff(_ claims: [String: Any]) -> Bool {
        let id = (claims["uti"] as? String) ?? (claims["jti"] as? String)
        let (cutoff, minted) = state.withLock { state in (state.expiredBefore, id.flatMap { state.mintedAt[$0] }) }
        guard let cutoff else { return false }
        if let minted { return minted < cutoff }
        guard let issued = (claims["iat"] as? NSNumber)?.doubleValue else { return false }
        return issued < cutoff.timeIntervalSince1970
    }

    /// An IAM Identity Center access token for `person` (opaque, as AWS's are), lasting `lifetime` seconds from `date`.
    public func identityCenterAccessToken(for person: Person = .alice, clientID: String = "puggledb-tests",
                                          lifetime: TimeInterval = RedshiftStandInIdentityProviders.tokenLifetime, at date: Date = Date()) -> String {
        identityCenterAccessToken(for: person, clientID: clientID, scopes: ["redshift:connect"], lifetime: lifetime, at: date)
    }

    /// An IAM Identity Center access token for `person`, for a registered client and the scopes it was given.
    func identityCenterAccessToken(for person: Person, clientID: String, scopes: [String], lifetime: TimeInterval, at date: Date) -> String {
        let token = "aoa" + RedshiftStandInJWT.base64URL(RedshiftStandInDigest.randomBytes(48))
        let issued = IssuedToken(person: person, clientID: clientID, scopes: scopes, issuedAt: date, expiresAt: date.addingTimeInterval(lifetime))
        state.withLock { $0.identityCenterTokens[token] = issued }
        return token
    }

    // MARK: The fronts' check

    /// Checks a token a client sent for code 14, as Redshift would:
    /// - `startup` is the client's startup parameters: `idp_type` ("AzureAD" or "AwsIdc"), `provider_name`,
    ///   `token_type` ("ACCESS_TOKEN" or "EXT_JWT") and `identity_namespace`;
    /// - an Entra-like token must be signed by the test provider, from the tenant's issuer, for `api://<client ID>`,
    ///   and not expired; the user is `<namespace>:<upn>`, and its groups become `<namespace>:<group>` roles;
    /// - an IAM Identity Center access token must be one the fake IAM Identity Center issued and not expired; a JWT
    ///   (`EXT_JWT`) must come from the OpenID Connect provider, which the instance trusts as a token issuer. The user is
    ///   `<namespace>:<user name>`.
    ///
    /// Whether Redshift wants the startup's `user` to match is unknown, so `user` doesn't change the verdict.
    public func check(token: String, startup: [String: String], user: String?, at date: Date = Date()) -> RedshiftStandInTokenVerdict {
        let token = token.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
        guard !token.isEmpty else { return .refused("The identity provider token is empty.") }
        let parameters = Dictionary(startup.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        let idpType = parameters["idp_type"]?.lowercased() ?? ""
        let tokenType = parameters["token_type"]?.uppercased() ?? ""
        switch idpType {
        case "azuread":
            guard let provider = provider(named: parameters["provider_name"], type: "azure") else {
                return .refused("There’s no identity provider named “\(parameters["provider_name"] ?? "")” of type azure.")
            }
            return checkEntraToken(token, provider: provider, at: date)
        case "awsidc":
            guard let provider = provider(named: parameters["provider_name"], type: "awsidc") else {
                return .refused("There’s no IAM Identity Center identity provider" + (parameters["provider_name"].map { " named “\($0)”" } ?? "") + ".")
            }
            if let namespace = parameters["identity_namespace"], !namespace.isEmpty, namespace.lowercased() != provider.namespace.lowercased() {
                return .refused("The identity namespace “\(namespace)” isn’t the IAM Identity Center provider’s (“\(provider.namespace)”).")
            }
            return tokenType == "EXT_JWT" ? checkTrustedIssuerToken(token, provider: provider, at: date)
                : checkIdentityCenterToken(token, provider: provider, at: date)
        case "":
            return .refused("The startup names no identity provider type (idp_type).")
        default:
            return .refused("The identity provider type “\(parameters["idp_type"] ?? "")” isn’t one Redshift knows.")
        }
    }

    /// The configured provider named `name` of `type`; with no name, the only one of that type.
    private func provider(named name: String?, type: String) -> RedshiftStandInConfiguration.IdentityProvider? {
        let ofType = configuration.identityProviders.filter { $0.type.lowercased() == type }
        guard let name, !name.isEmpty else { return ofType.count == 1 ? ofType[0] : nil }
        return ofType.first { $0.name.lowercased() == name.lowercased() }
    }

    /// An Entra-like access token.
    private func checkEntraToken(_ token: String, provider: RedshiftStandInConfiguration.IdentityProvider, at date: Date) -> RedshiftStandInTokenVerdict {
        guard let (_, claims) = RedshiftStandInJWT.verified(token, key: key) else {
            return .refused(RedshiftStandInJWT.unverifiedClaims(token) == nil ? "The identity provider token isn’t a JSON Web Token."
                : "The identity provider token isn’t signed by \(provider.name)’s issuer.")
        }
        guard claims["iss"] as? String == entraIssuer() else {
            return .refused("The identity provider token’s issuer (“\(claims["iss"] as? String ?? "")”) isn’t \(provider.name)’s.")
        }
        guard audiences(in: claims).contains(where: { [Self.entraAudience, Self.entraClientID].contains($0) }) else {
            return .refused("The identity provider token isn’t for \(provider.name)’s audience.")
        }
        if let problem = timeProblem(in: claims, at: date) { return .refused(problem) }
        guard let name = ["upn", "preferred_username", "email", "unique_name", "sub"].lazy.compactMap({ claims[$0] as? String }).first(where: { !$0.isEmpty })
        else { return .refused("The identity provider token names no user.") }
        let groups = (claims["groups"] as? [String]) ?? []
        return .accepted(user: provider.namespace + ":" + name, roles: groups.map { provider.namespace + ":" + $0 })
    }

    /// An IAM Identity Center access token.
    private func checkIdentityCenterToken(_ token: String, provider: RedshiftStandInConfiguration.IdentityProvider,
                                          at date: Date) -> RedshiftStandInTokenVerdict {
        guard let issued = state.withLock({ $0.identityCenterTokens[token] }) else {
            return .refused("IAM Identity Center doesn’t recognize the access token.")
        }
        guard date < issued.expiresAt else { return .refused("The IAM Identity Center access token has expired.") }
        return .accepted(user: provider.namespace + ":" + issued.person.userName, roles: issued.person.groups.map { provider.namespace + ":" + $0 })
    }

    /// A JWT from the OpenID Connect provider, which the IAM Identity Center instance trusts as a token issuer.
    private func checkTrustedIssuerToken(_ token: String, provider: RedshiftStandInConfiguration.IdentityProvider,
                                         at date: Date) -> RedshiftStandInTokenVerdict {
        guard let (_, claims) = RedshiftStandInJWT.verified(token, key: key), claims["iss"] as? String == oidcIssuer else {
            return .refused("The token isn’t from an issuer IAM Identity Center trusts.")
        }
        guard audiences(in: claims).contains(Self.oidcClientID) else { return .refused("The token isn’t for the trusted issuer’s client.") }
        if let problem = timeProblem(in: claims, at: date) { return .refused(problem) }
        guard let email = claims["email"] as? String, let person = Self.person(named: email) else {
            return .refused("IAM Identity Center has no user for the token’s email address.")
        }
        return .accepted(user: provider.namespace + ":" + person.userName, roles: person.groups.map { provider.namespace + ":" + $0 })
    }

    /// The `aud` claim's audiences, whether it's one or a list.
    private func audiences(in claims: [String: Any]) -> [String] {
        if let audience = claims["aud"] as? String { return [audience] }
        return (claims["aud"] as? [String]) ?? []
    }

    /// What's wrong with a token's times at `date` (expired, not yet valid, or issued before everything expired); nil
    /// when nothing is.
    private func timeProblem(in claims: [String: Any], at date: Date) -> String? {
        let now = date.timeIntervalSince1970
        guard let expiry = (claims["exp"] as? NSNumber)?.doubleValue else { return "The identity provider token has no expiry." }
        if now >= expiry { return "The identity provider token has expired." }
        if let notBefore = (claims["nbf"] as? NSNumber)?.doubleValue, now + 60 < notBefore { return "The identity provider token isn’t valid yet." }
        if isExpiredByCutoff(claims) { return "The identity provider token has expired." }
        return nil
    }

    // MARK: Shared with the listener and the fake AWS endpoint

    /// Runs `body` on what the providers have issued.
    func withState<Result: Sendable>(_ body: @Sendable (inout State) -> Result) -> Result {
        state.withLock(body)
    }
}
