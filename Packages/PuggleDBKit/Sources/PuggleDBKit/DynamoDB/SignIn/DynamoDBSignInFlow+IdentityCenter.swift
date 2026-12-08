import Foundation

// IAM Identity Center: an access token from a sign-in in the browser (or a kept refresh token), then the AWS account
// and role's keys from the AWS access portal.
extension DynamoDBSignInFlow {
    /// The name PuggleDB registers itself under when the settings give none.
    static let defaultClientDisplayName = "PuggleDB"

    /// The scope that lets an access token list and use the AWS accounts and roles the person is assigned.
    static let identityCenterScope = "sso:account:access"

    /// The instance the settings name: its start URL (or issuer URL) and region. Throws a sentence when either is
    /// missing or the address isn't HTTPS.
    func identityCenterInstance(_ settings: AWSIdentityCenterSettings) throws -> (startURL: String, region: String) {
        guard let url = try AWSSignInError.address(settings.startURL, named: "AWS access portal’s start URL") else {
            throw AWSSignInError.configuration("Enter the AWS access portal’s start URL, like https://example.awsapps.com/start, or IAM Identity "
                + "Center’s issuer URL.")
        }
        guard let region = Self.cleaned(settings.region) else {
            throw AWSSignInError.configuration("Enter the region IAM Identity Center is in, like us-east-1.")
        }
        return (url.absoluteString, region)
    }

    /// The keys of the account and role the settings name, or the one the person chose (now, or earlier in this run),
    /// from the AWS access portal with IAM Identity Center's access token. A kept token the portal no longer takes is
    /// forgotten and the sign-in tried once more.
    func identityCenterKeys(_ settings: AWSIdentityCenterSettings) async throws -> AWSTemporaryCredentials {
        let instance = try identityCenterInstance(settings)
        let displayName = Self.cleaned(settings.clientDisplayName) ?? Self.defaultClientDisplayName
        let portal = AWSPortalClient(aws: aws, region: instance.region, endpoint: DynamoDBSignInEndpoints.portal(region: instance.region, profile: profile))
        var token = try await identityCenterToken(startURL: instance.startURL, region: instance.region, listenPort: settings.listenPort,
                                                  responseTimeoutSeconds: settings.responseTimeoutSeconds, displayName: displayName)
        while true {
            do {
                let assignment = try await assignment(settings, token: token.text, portal: portal)
                return try await portal.roleCredentials(token: token.text, accountID: assignment.accountID, roleName: assignment.roleName)
            } catch let error as AWSSignInError where error.message == AWSPortalClient.signInAgain && !token.isNew {
                memory.setAccessToken(nil, lifetime: nil, for: DynamoDBSignInMemory.instanceKey(startURL: instance.startURL, region: instance.region))
                token = try await identityCenterToken(startURL: instance.startURL, region: instance.region, listenPort: settings.listenPort,
                                                      responseTimeoutSeconds: settings.responseTimeoutSeconds, displayName: displayName)
            }
        }
    }

    /// The account and role to take: the ones the settings name, the one the person chose earlier in this run, the only
    /// one IAM Identity Center gives, or the one the person chooses now. Throws a sentence when IAM Identity Center
    /// gives none that the settings allow.
    func assignment(_ settings: AWSIdentityCenterSettings, token: String, portal: AWSPortalClient) async throws -> AWSIdentityCenterAssignment {
        let account = Self.cleaned(settings.accountID)
        let role = Self.cleaned(settings.roleName)
        if let account, let role { return AWSIdentityCenterAssignment(accountID: account, roleName: role) }
        func allowed(_ assignment: AWSIdentityCenterAssignment) -> Bool {
            (account == nil || assignment.accountID == account) && (role == nil || assignment.roleName == role)
        }
        if let chosen = memory.assignment, allowed(chosen) { return chosen }
        let offered = try await portal.assignments(token: token).filter(allowed)
        guard !offered.isEmpty else {
            let what = if let account { "a role in the AWS account \(account)" } else if let role { "the role “\(role)” in any account" } else { "any AWS account" }
            throw AWSSignInError(.refused, "IAM Identity Center doesn’t give you \(what). Check the connection’s account and role, or ask whoever "
                + "manages IAM Identity Center to assign you a permission set.")
        }
        if offered.count == 1 { return offered[0] }
        let chosen = try await person().chooseAccountRole(from: offered, for: subject)
        memory.setAssignment(chosen)
        return chosen
    }

    /// An access token for the instance: the one kept while it's good, one a kept refresh token gets, or one from a
    /// sign-in in the browser (`isNew`). PuggleDB registers itself with the instance once per run, asking for
    /// `sso:account:access`; the refresh token is kept with its registration in the connection's keychain item.
    func identityCenterToken(startURL: String, region: String, listenPort: Int, responseTimeoutSeconds: Int, displayName: String) async throws
        -> (text: String, isNew: Bool) {
        let instance = DynamoDBSignInMemory.instanceKey(startURL: startURL, region: region)
        if let kept = memory.accessToken(for: instance) { return (kept, false) }
        let client = identityCenterClient(region: region, startURL: startURL, displayName: displayName)

        if let kept = memory.refreshToken.flatMap(AWSIdentityCenterGrant.init(kept:)), kept.registration.matches(issuerURL: startURL, region: region),
           kept.registration.isValid(at: now()) {
            do {
                let given = try await client.refreshed(kept.refreshToken, registration: kept.registration)
                memory.setRegistration(kept.registration)
                if let rotated = given.refreshToken, rotated != kept.refreshToken {
                    await keepRefreshToken(AWSIdentityCenterGrant(refreshToken: rotated, registration: kept.registration).keptText)
                }
                memory.setAccessToken(given.accessToken, lifetime: given.lifetime, for: instance)
                return (given.accessToken, false)
            } catch is AWSGrantRefused {
                await forgetRefreshToken()
            }
        }

        let interaction = try person()
        let pkce = AWSPKCE()
        let state = AWSPKCE.randomText()
        var registered: AWSIdentityCenterRegistration?
        let received = try await browserSignIn(port: listenPort, timeoutSeconds: responseTimeoutSeconds, expecting: .authorizationCode(state: state, path: "/"),
                                               interaction: interaction) { port in
            let redirectURI = "http://127.0.0.1:\(port)"
            let current: AWSIdentityCenterRegistration
            if let kept = memory.registration, kept.matches(issuerURL: startURL, region: region, redirectURI: redirectURI) {
                current = kept
            } else {
                current = try await client.register(redirectURI: redirectURI)
                memory.setRegistration(current)
            }
            registered = current
            return client.authorizationAddress(current, state: state, challenge: pkce.challenge)
        }
        guard let registration = registered else {
            throw AWSSignInError(.invalidReply, "IAM Identity Center didn’t register PuggleDB.")
        }
        let code = try AWSBrowserSignIn.code(in: received, from: "IAM Identity Center")
        let given = try await client.tokens(forCode: code, verifier: pkce.verifier, registration: registration)
        if registration.refreshes, let refreshToken = given.refreshToken {
            await keepRefreshToken(AWSIdentityCenterGrant(refreshToken: refreshToken, registration: registration).keptText)
        }
        memory.setAccessToken(given.accessToken, lifetime: given.lifetime, for: instance)
        return (given.accessToken, true)
    }

    /// IAM Identity Center's OIDC client for the instance, asking for `sso:account:access`, at the FIPS or dual-stack
    /// host the connection's settings ask for.
    func identityCenterClient(region: String, startURL: String, displayName: String) -> AWSIdentityCenterClient {
        let refusals = AWSIdentityCenterClient.Refusals(
            notAssigned: "IAM Identity Center refused the sign-in: you aren’t assigned to an AWS account through it. Ask whoever manages IAM "
                + "Identity Center to assign you a permission set.",
            scopeRefused: "IAM Identity Center refused the scope sso:account:access, which lets PuggleDB use the AWS accounts and roles you’re "
                + "assigned.")
        var client = AWSIdentityCenterClient(aws: aws, region: region, issuerURL: startURL, displayName: displayName, scopes: [Self.identityCenterScope],
                                             refusals: refusals)
        client.endpoint = DynamoDBSignInEndpoints.oidc(region: region, profile: profile)
        client.now = now
        return client
    }
}

/// PuggleDB's own IAM Identity Center sign-in for an AWS profile whose sign-in in the AWS folder (`sso/cache`) is
/// missing or has expired: a sign-in in the browser for the profile's start URL, its refresh token kept in the
/// connection's own keychain item. The AWS folder's sign-in is never refreshed or written.
struct DynamoDBProfileIdentityCenter: AWSIdentityCenterTokenSource {
    let flow: DynamoDBSignInFlow

    func accessToken(startURL: String, region: String, profile: String, problem: String) async throws -> String {
        do {
            return try await flow.identityCenterToken(startURL: startURL, region: region, listenPort: AWSBrowserSignInDefaults.listenPort,
                                                      responseTimeoutSeconds: AWSBrowserSignInDefaults.responseTimeoutSeconds,
                                                      displayName: DynamoDBSignInFlow.defaultClientDisplayName).text
        } catch let error as AWSSignInError where error.reason == .needsPerson {
            throw AWSSignInError(.needsPerson, problem + " Connect from “\(flow.subject.connectionName)”’s window to sign in in the browser; PuggleDB "
                + "then reuses the sign-in until it expires.")
        }
    }

    func refused(startURL: String, region: String) async {
        flow.memory.setAccessToken(nil, lifetime: nil, for: DynamoDBSignInMemory.instanceKey(startURL: startURL, region: region))
    }
}
