import Foundation

/// What a sign-in gives: the session's tokens and the facts it starts with.
struct SnowflakeLoginResult: Sendable {
    var sessionToken: String
    var masterToken: String
    var sessionID: String
    /// The account's Snowflake version: "9.2.1".
    var serverVersion: String
    /// The session's parameters, by name in upper case (TIMEZONE, CLIENT_SESSION_KEEP_ALIVE…).
    var parameters: [String: String]
    /// Where the session starts, as Snowflake says.
    var context: SnowflakeSessionContext
    /// How long the session token is good for, in seconds.
    var sessionValidity: Int
    /// How long the master token is good for, in seconds.
    var masterValidity: Int
}

/// Signs in to a Snowflake account (`/session/v1/login-request`) with a profile's sign-in and secrets: a password (with
/// MFA by passcode or push), a key pair's JWT, a programmatic access token, single sign-on or OAuth in the browser, or a
/// pasted OAuth access token. Sign-ins that need the person ask `interaction`; tokens Snowflake gives that skip the
/// person next time are kept in `tokens` and through `interaction`.
struct SnowflakeSignIn: Sendable {
    let profile: SnowflakeProfile
    let secrets: ConnectionSecrets
    let interaction: (any SnowflakeSignInInteraction)?
    /// The tokens this connection's sign-ins share in this run.
    let tokens: SnowflakeSignInTokens
    /// The time JWTs are issued at.
    var now: @Sendable () -> Date = { Date() }
    /// How long a sign-in in the browser may take.
    var browserTimeout: Duration = .seconds(300)

    init(profile: SnowflakeProfile, secrets: ConnectionSecrets, interaction: (any SnowflakeSignInInteraction)?) {
        self.profile = profile
        self.secrets = secrets
        self.interaction = interaction
        tokens = SnowflakeSignInTokens(profile: profile, secrets: secrets)
    }

    /// Who is signing in, for what the person sees.
    var context: SnowflakeSignInContext {
        SnowflakeSignInContext(connectionID: profile.id, connectionName: profile.name.isEmpty ? profile.suggestedName : profile.name,
                               account: profile.account, user: profile.user)
    }

    /// Whether a sign-in can run without the person: everything but MFA, single sign-on and OAuth in the browser, unless
    /// a token kept from an earlier sign-in stands in for them.
    var isSilent: Bool {
        switch profile.authentication {
        case .password, .keyPair, .programmaticAccessToken, .oauthAccessToken: true
        case .passwordWithMFA: tokens.token(.mfaToken) != nil
        case .browserSSO: tokens.token(.idToken) != nil
        case .oauth: tokens.token(.oauthRefreshToken) != nil
        }
    }

    /// The session parameters every sign-in sends.
    var sessionParameters: [String: Any] {
        var parameters: [String: Any] = ["CLIENT_SESSION_KEEP_ALIVE": profile.keepsSessionAlive, "CLIENT_VALIDATE_DEFAULT_PARAMETERS": true]
        if !profile.queryTag.isEmpty { parameters["QUERY_TAG"] = profile.queryTag }
        return parameters
    }

    /// How long a request of the sign-in may wait, besides the time a person takes.
    var loginTimeout: TimeInterval { TimeInterval(max(profile.loginTimeoutSeconds, 5)) }

    /// Signs in, starting in `start` (the profile's context, or the session's when the window's pickers changed it).
    /// Throws `SnowflakeError` with a sentence: `.configuration` for settings that can't work, `.unreachable`,
    /// `.signInRefused`, `.keyRefused`, `.mfa`; `CancellationError` when the task is cancelled.
    func signIn(over http: SnowflakeHTTPClient, start: SnowflakeSessionContext) async throws -> SnowflakeLoginResult {
        let user = profile.user.trimmingCharacters(in: .whitespaces)
        let account = profile.accountName
        guard !account.isEmpty else {
            throw SnowflakeError.configuration("Enter the Snowflake account identifier, like myorg-myaccount or xy12345.us-east-2.aws.")
        }
        let request = SnowflakeLoginRequest(user: user, account: account, start: start, sessionParameters: sessionParameters, http: http)
        var fields: [String: Any] = [:]
        switch profile.authentication {
        case .password:
            guard !user.isEmpty else { throw SnowflakeError.configuration("Enter the Snowflake user to sign in as.") }
            fields["AUTHENTICATOR"] = "SNOWFLAKE"
            fields["PASSWORD"] = try password()
        case .passwordWithMFA(let method):
            guard !user.isEmpty else { throw SnowflakeError.configuration("Enter the Snowflake user to sign in as.") }
            return try await signInWithMFA(method, request)
        case .keyPair:
            guard !user.isEmpty else { throw SnowflakeError.configuration("Enter the Snowflake user to sign in as.") }
            guard let keyFile = secrets.privateKey, !keyFile.isEmpty else {
                throw SnowflakeError.configuration("Choose the user’s private key file for the key-pair sign-in.")
            }
            let keyPair = try SnowflakeKeyPair(keyFile: keyFile, passphrase: secrets.privateKeyPassphrase)
            fields["AUTHENTICATOR"] = "SNOWFLAKE_JWT"
            fields["TOKEN"] = try keyPair.token(account: account, user: user, now: now())
        case .programmaticAccessToken:
            guard !user.isEmpty else { throw SnowflakeError.configuration("Enter the Snowflake user the programmatic access token belongs to.") }
            guard let token = secrets.programmaticAccessToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
                throw SnowflakeError.configuration("Enter the programmatic access token.")
            }
            fields["AUTHENTICATOR"] = "PROGRAMMATIC_ACCESS_TOKEN"
            fields["TOKEN"] = token
        case .oauthAccessToken:
            guard let token = SnowflakeAccessTokens.pastedToken(for: profile.id) else {
                throw SnowflakeError.configuration("Paste an OAuth access token for this connection: PuggleDB keeps it only until it quits.")
            }
            fields["AUTHENTICATOR"] = "OAUTH"
            fields["TOKEN"] = token
        case .browserSSO:
            guard !user.isEmpty else { throw SnowflakeError.configuration("Enter the Snowflake user to sign in as: the login name the identity provider signs in.") }
            return try await signInWithBrowser(request)
        case .oauth(let settings):
            return try await signInWithOAuth(settings, request)
        }
        return try Self.result(of: try await login(fields: fields, request))
    }

    /// The password, or a sentence asking for it.
    func password() throws -> String {
        guard let password = secrets.password, !password.isEmpty else {
            throw SnowflakeError.configuration("Enter the Snowflake user’s password.")
        }
        return password
    }

    /// Keeps a token Snowflake gave for the next sign-ins of this run and in the keychain, or forgets the kept one (nil)
    /// when Snowflake refused it.
    func keep(_ token: String?, as kind: SecretKind) async {
        tokens.set(token, as: kind)
        await interaction?.keep(token, as: kind, for: context)
    }

    // MARK: The request

    /// Sends a login request with the sign-in's fields, and returns its data. Throws Snowflake's refusal as a
    /// `SnowflakeError` with a sentence.
    func login(fields: [String: Any], _ request: SnowflakeLoginRequest, timeout: TimeInterval? = nil) async throws -> SnowflakeLoginData {
        let decoded = try await loginReply(fields: fields, request, timeout: timeout)
        guard decoded.success, let loginData = decoded.data else {
            throw Self.refusal(code: decoded.codeNumber ?? decoded.data?.errorCode.flatMap { Int($0) }, message: decoded.message,
                               authentication: profile.authentication, user: request.user)
        }
        return loginData
    }

    /// Sends a login request with the sign-in's fields (and `inFlightContext`, which goes on with an MFA sign-in), and
    /// returns Snowflake's reply as it came, refused or not.
    func loginReply(fields: [String: Any], inFlightContext: JSONValue? = nil, _ request: SnowflakeLoginRequest, timeout: TimeInterval? = nil) async throws
        -> SnowflakeReply<SnowflakeLoginData> {
        var data = clientData(account: request.account, user: request.user)
        data["SESSION_PARAMETERS"] = request.sessionParameters
        data.merge(fields) { _, new in new }
        var envelope: [String: Any] = ["data": data]
        if let inFlightContext { envelope["inFlightCtx"] = inFlightContext.snowflakeJSONObject }
        let body = try JSONSerialization.data(withJSONObject: envelope)
        var query: [(name: String, value: String)] = [("request_id", UUID().uuidString.lowercased()), ("request_guid", UUID().uuidString.lowercased())]
        let start = request.start
        if !start.database.isEmpty { query.append(("databaseName", start.database)) }
        if !start.schema.isEmpty { query.append(("schemaName", start.schema)) }
        if !start.warehouse.isEmpty { query.append(("warehouse", start.warehouse)) }
        if !start.role.isEmpty { query.append(("roleName", start.role)) }
        let httpRequest = SnowflakeHTTPRequest(method: "POST", path: "/session/v1/login-request", query: query,
                                               headers: [("Content-Type", "application/json"), ("Accept", "application/json")], body: body,
                                               timeout: timeout ?? loginTimeout)
        let reply = try await request.http.send(httpRequest)
        return try SnowflakeSessionLink.decode(SnowflakeLoginData.self, from: reply, during: "signing in")
    }

    /// What every sign-in request says of PuggleDB, the account and the user.
    func clientData(account: String, user: String) -> [String: Any] {
        var data: [String: Any] = [
            "CLIENT_APP_ID": SnowflakeClientInfo.appID,
            "CLIENT_APP_VERSION": SnowflakeClientInfo.appVersion,
            "ACCOUNT_NAME": account,
            "CLIENT_ENVIRONMENT": ["APPLICATION": SnowflakeClientInfo.appID, "OS": "macOS", "OS_VERSION": SnowflakeClientInfo.osVersion],
        ]
        if !user.isEmpty { data["LOGIN_NAME"] = user }
        return data
    }

    /// A sign-in's data as a result; throws when it lacks the tokens.
    static func result(of data: SnowflakeLoginData) throws -> SnowflakeLoginResult {
        guard let token = data.token, !token.isEmpty else {
            throw SnowflakeError(.invalidReply, message: "Snowflake’s reply to the sign-in had no session token.")
        }
        var parameters: [String: String] = [:]
        for parameter in data.parameters ?? [] {
            parameters[parameter.name.uppercased()] = parameter.value
        }
        let info = data.sessionInfo
        return SnowflakeLoginResult(sessionToken: token, masterToken: data.masterToken ?? "", sessionID: data.sessionID ?? "",
                                    serverVersion: data.serverVersion ?? "", parameters: parameters,
                                    context: SnowflakeSessionContext(database: info?.databaseName ?? "", schema: info?.schemaName ?? "",
                                                                     warehouse: info?.warehouseName ?? "", role: info?.roleName ?? ""),
                                    sessionValidity: data.validityInSeconds ?? 3600, masterValidity: data.masterValidityInSeconds ?? 14_400)
    }

    /// Snowflake's refusal of a sign-in, in a sentence.
    static func refusal(code: Int?, message: String?, authentication: SnowflakeAuthentication = .password, user: String = "") -> SnowflakeError {
        let said = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reason = code.map(SnowflakeError.reason(forCode:)) ?? .signInRefused
        let sentence: String
        switch code {
        case 390100:
            switch authentication {
            case .programmaticAccessToken: sentence = "Snowflake refused the sign-in: the user or the programmatic access token is wrong, or the token expired."
            case .oauthAccessToken: sentence = "Snowflake refused the OAuth access token: it’s wrong or it expired. Paste a new one."
            default: sentence = "Snowflake refused the sign-in: the user or the password is wrong."
            }
        case 390144:
            sentence = "Snowflake refused the key pair: the public key set for the user (RSA_PUBLIC_KEY) doesn’t match this private key, or the account or user is wrong."
        case 394400:
            sentence = "Snowflake refused the programmatic access token: it’s wrong, it expired or it was disabled."
        case 390303, 390318:
            sentence = authentication == .oauthAccessToken ? "Snowflake refused the OAuth access token: it’s wrong or it expired. Paste a new one."
                : "Snowflake refused the OAuth access token: it’s wrong or it expired."
        case 390309:
            sentence = "The OAuth token belongs to another user than this connection’s \(user.isEmpty ? "user" : user). Clear the connection’s user, or sign in to the browser as \(user.isEmpty ? "that user" : user)."
        case 390120:
            sentence = "The sign-in was denied on the phone, so Snowflake refused it."
        case 390126:
            sentence = "The sign-in wasn’t approved on the phone in time. Sign in again, and approve it when the notification comes."
        case 390127, 394507, 394633:
            sentence = "Snowflake refused the passcode: it’s wrong or it expired."
        case 390122:
            sentence = "This Snowflake user isn’t enrolled in MFA yet. Enroll in Snowflake’s web interface, then sign in again."
        case 390123:
            sentence = "Snowflake locked MFA for this user after too many tries. Wait a while, or ask an account administrator to unlock it."
        case 390132:
            sentence = "Snowflake can’t send this user a push to approve the sign-in. Choose Passcode for this connection’s MFA."
        case 394508:
            sentence = "Snowflake wants a passcode from the authenticator app with the password. Choose Passcode for this connection’s MFA."
        default:
            sentence = said.isEmpty ? "Snowflake refused the sign-in." : said
        }
        let detail = sentence == said || said.isEmpty ? nil : "Snowflake said: " + said
        return SnowflakeError(reason == .other ? .signInRefused : reason, code: code, message: sentence, detail: detail)
    }
}
