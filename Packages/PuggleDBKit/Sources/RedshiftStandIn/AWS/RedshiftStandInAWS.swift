import AuroraStandIn
import Foundation
import os
import PuggleDBKit

/// The local Redshift stand-in's fake AWS endpoint and test identity providers, each on a free port of 127.0.0.1 over
/// plain HTTP, for the made-up account the configuration names.
///
/// The fake AWS endpoint answers every service at one address, as `AWSServiceEndpoints.override` sends them: Amazon
/// Redshift's Query API, Redshift Serverless, AWS STS, AWS Secrets Manager's GetSecretValue, IAM Identity Center's OIDC
/// service (with the browser's `/authorize`) and its portal's GetRoleCredentials, and Amazon S3's object calls
/// (path-style) over the host's object store. Signed requests are checked with Signature Version 4 against the test
/// keys and the role sessions it gave out. Clusters and workgroups move through
/// AWS's states on short timers in the host's control plane, which the fronts read.
public final class RedshiftStandInAWS: Sendable {
    public let configuration: RedshiftStandInConfiguration
    /// The test identity providers, which the fronts' code-14 check shares.
    public let identityProviders: RedshiftStandInIdentityProviders
    /// Where everything is.
    public let endpoints: RedshiftStandInAWSEndpoints
    private let router: RedshiftStandInAWSRouter
    private let awsServer: StandInHTTPServer
    private let identityProviderServer: StandInHTTPServer
    private let ticker: Task<Void, Never>

    /// Starts the fake AWS endpoint and the test identity providers for `configuration`, keeping state in `host`: seeds
    /// its control plane from the configuration unless something seeded it already, and moves it on every
    /// `tickInterval`. Uses `identityProviders` when given (the fronts' check must share them), else makes its own.
    /// Throws when a listener can't start or Security can't make the providers' signing key.
    public init(configuration: RedshiftStandInConfiguration, host: any RedshiftStandInAWSHost, identityProviders: RedshiftStandInIdentityProviders? = nil,
                tickInterval: Duration = .milliseconds(200)) async throws {
        let providers = try identityProviders ?? RedshiftStandInIdentityProviders(configuration: configuration)
        let start = Date()
        await host.withControlPlane { plane in
            if plane.isEmpty { plane = RedshiftStandInControlPlane(configuration: configuration, at: start) }
        }
        let router = RedshiftStandInAWSRouter(configuration: configuration, host: host, identityProviders: providers)
        let pages = RedshiftStandInIdentityProviderServer(configuration: configuration, identityProviders: providers) { [router] date in
            router.expireEverything(at: date)
        }
        let awsServer = try await StandInHTTPServer.start(label: "redshift-standin-aws") { request in
            await router.answer(request)
        }
        let identityProviderServer: StandInHTTPServer
        do {
            identityProviderServer = try await StandInHTTPServer.start(label: "redshift-standin-idp") { request in
                await pages.answer(request)
            }
        } catch {
            awsServer.stop()
            throw error
        }
        let awsURL = "http://127.0.0.1:\(awsServer.port)"
        let identityProviderURL = "http://127.0.0.1:\(identityProviderServer.port)"
        router.setBaseURL(awsURL)
        providers.setBaseURL(identityProviderURL)
        self.configuration = configuration
        self.identityProviders = providers
        self.router = router
        self.awsServer = awsServer
        self.identityProviderServer = identityProviderServer
        endpoints = RedshiftStandInAWSEndpoints(configuration: configuration, awsURL: awsURL, identityProviderURL: identityProviderURL,
                                                identityProviders: providers, samlRoleARN: pages.samlRoles(nil).first ?? "")
        ticker = Task { [host] in
            while !Task.isCancelled {
                try? await Task.sleep(for: tickInterval)
                await Self.settle(host, at: Date())
            }
        }
    }

    /// Moves the control plane on to `date` and passes on what changed: the new states to the record, and a classic
    /// resize's switch to the new nodes to the sessions it ends.
    static func settle(_ host: any RedshiftStandInAWSHost, at date: Date) async {
        for (target, reason) in await host.settleControlPlane(at: date) {
            await host.endSessions(on: target, reason: reason)
        }
    }

    /// Expires every role session, token, code and assertion issued so far, as SIGUSR2 asks: AWS refuses their keys with
    /// ExpiredToken from then on, and the fronts refuse the tokens.
    public func expireEverything(at date: Date = Date()) {
        router.expireEverything(at: date)
    }

    /// Changes the password in the AWS Secrets Manager secret `name` (its name, or its ARN in either form) in place, as a
    /// rotation does: GetSecretValue then gives `password`, with everything else in the secret the same and a new
    /// VersionId, and the value before it stays as AWSPREVIOUS. The fronts aren't told: change the user's password there
    /// too (`RedshiftStandInState.setPassword(_:ofUser:)`), as a rotation changes both. Returns false, changing nothing,
    /// when there's no such secret.
    @discardableResult
    public func rotateSecret(named name: String, to password: String) -> Bool {
        router.setSecretValue(["password": password], ofSecret: name)
    }

    /// Stops both listeners and the timer.
    public func stop() {
        ticker.cancel()
        awsServer.stop()
        identityProviderServer.stop()
    }

    deinit {
        ticker.cancel()
    }
}

/// Where the fake AWS endpoint and the test identity providers are, and the made-up names a client needs for them.
public struct RedshiftStandInAWSEndpoints: Codable, Sendable, Hashable {
    /// The fake AWS endpoint: "http://127.0.0.1:52010", for `AWSServiceEndpoints.override` (and `-DBAWSEndpoint`).
    public var awsURL: String
    /// The test identity providers: "http://127.0.0.1:52011".
    public var identityProviderURL: String
    /// The SAML identity provider's sign-in page for the AWS app; add `?port=N` for a listener on another port than 7890.
    public var samlLoginURL: String
    /// The IAM role the SAML response offers, and IAM's SAML provider.
    public var samlRoleARN: String
    public var samlProviderARN: String
    /// The OpenID Connect provider's issuer and public client, and the IAM role its ID tokens take on.
    public var oidcIssuer: String
    public var oidcClientID: String
    public var oidcRoleARN: String
    /// The Entra-like tenant: the authority (its sign-in address), tenant ID, client ID and Redshift API scope.
    public var entraAuthority: String
    public var entraTenantID: String
    public var entraClientID: String
    public var entraScope: String
    /// IAM Identity Center: the instance's issuer URL, its region, and the account and permission set its sign-ins
    /// get role credentials for.
    public var identityCenterIssuerURL: String
    public var identityCenterRegion: String
    public var identityCenterAccountID: String
    public var identityCenterRoleName: String
    /// The account's region and the test keys.
    public var region: String
    public var accessKeyID: String
    public var secretAccessKey: String
    /// AWS Secrets Manager's secrets for the user puggle on the first cluster and on the first workgroup.
    public var secretName: String
    public var serverlessSecretName: String
    /// Where tests keep objects in the stand-in's Amazon S3, which COPY and UNLOAD may read and write:
    /// "s3://puggledb-test-data/puggledb/".
    public var s3Location: String
    /// The IAM role COPY and UNLOAD take on, the cluster's and the workgroup's default:
    /// "arn:aws:iam::123456789012:role/puggledb-copy".
    public var copyRoleARN: String

    init(configuration: RedshiftStandInConfiguration, awsURL: String, identityProviderURL: String, identityProviders: RedshiftStandInIdentityProviders,
         samlRoleARN: String) {
        self.awsURL = awsURL
        self.identityProviderURL = identityProviderURL
        samlLoginURL = identityProviderURL + "/saml/start"
        self.samlRoleARN = samlRoleARN
        samlProviderARN = configuration.samlProvider
        oidcIssuer = identityProviders.oidcIssuer
        oidcClientID = RedshiftStandInIdentityProviders.oidcClientID
        oidcRoleARN = RedshiftStandInSTSAPI.webIdentityRoles(in: configuration).first ?? ""
        entraAuthority = identityProviderURL
        entraTenantID = RedshiftStandInIdentityProviders.tenantID
        entraClientID = RedshiftStandInIdentityProviders.entraClientID
        entraScope = RedshiftStandInIdentityProviders.entraScope
        identityCenterIssuerURL = RedshiftStandInIdentityProviders.identityCenterIssuer
        identityCenterRegion = configuration.region
        identityCenterAccountID = configuration.account
        identityCenterRoleName = RedshiftStandInIdentityCenterAPI.permissionSet
        region = configuration.region
        accessKeyID = configuration.accessKeyID
        secretAccessKey = configuration.secretAccessKey
        secretName = RedshiftStandInSecretsAPI.clusterSecretName
        serverlessSecretName = RedshiftStandInSecretsAPI.serverlessSecretName
        s3Location = RedshiftStandInS3Store.testLocation
        copyRoleARN = configuration.iamRoles.first { $0.hasSuffix("/" + RedshiftStandInAWSSessions.copyRoleName) } ?? ""
    }

    /// The variables `rs-run.sh` exports for live tests.
    public var environment: [String: String] {
        ["PUGGLEDB_LIVE_REDSHIFT_AWS": awsURL,
         "PUGGLEDB_LIVE_REDSHIFT_AWS_ACCESS_KEY_ID": accessKeyID,
         "PUGGLEDB_LIVE_REDSHIFT_AWS_SECRET_ACCESS_KEY": secretAccessKey,
         "PUGGLEDB_LIVE_REDSHIFT_REGION": region,
         "PUGGLEDB_LIVE_REDSHIFT_IDP": identityProviderURL,
         "PUGGLEDB_LIVE_REDSHIFT_SAML_LOGIN_URL": samlLoginURL,
         "PUGGLEDB_LIVE_REDSHIFT_SAML_ROLE_ARN": samlRoleARN,
         "PUGGLEDB_LIVE_REDSHIFT_SAML_PROVIDER_ARN": samlProviderARN,
         "PUGGLEDB_LIVE_REDSHIFT_OIDC_ISSUER": oidcIssuer,
         "PUGGLEDB_LIVE_REDSHIFT_OIDC_CLIENT_ID": oidcClientID,
         "PUGGLEDB_LIVE_REDSHIFT_OIDC_ROLE_ARN": oidcRoleARN,
         "PUGGLEDB_LIVE_REDSHIFT_ENTRA_AUTHORITY": entraAuthority,
         "PUGGLEDB_LIVE_REDSHIFT_ENTRA_TENANT_ID": entraTenantID,
         "PUGGLEDB_LIVE_REDSHIFT_ENTRA_CLIENT_ID": entraClientID,
         "PUGGLEDB_LIVE_REDSHIFT_ENTRA_SCOPE": entraScope,
         "PUGGLEDB_LIVE_REDSHIFT_IDC_ISSUER_URL": identityCenterIssuerURL,
         "PUGGLEDB_LIVE_REDSHIFT_IDC_REGION": identityCenterRegion,
         "PUGGLEDB_LIVE_REDSHIFT_IDC_ACCOUNT_ID": identityCenterAccountID,
         "PUGGLEDB_LIVE_REDSHIFT_IDC_ROLE_NAME": identityCenterRoleName,
         "PUGGLEDB_LIVE_REDSHIFT_SECRET": secretName,
         "PUGGLEDB_LIVE_REDSHIFT_SERVERLESS_SECRET": serverlessSecretName,
         "PUGGLEDB_LIVE_REDSHIFT_S3": s3Location,
         "PUGGLEDB_LIVE_REDSHIFT_COPY_ROLE": copyRoleARN]
    }
}

/// Sends each request to the service that answers it, and records it.
final class RedshiftStandInAWSRouter: Sendable {
    let configuration: RedshiftStandInConfiguration
    let host: any RedshiftStandInAWSHost
    let identityProviders: RedshiftStandInIdentityProviders
    let names: RedshiftStandInAWSNames
    let sessions: RedshiftStandInAWSSessions
    private let check: StandInAWSRequestCheck
    private let redshift: RedshiftStandInRedshiftAPI
    private let serverless: RedshiftStandInServerlessAPI
    private let sts: RedshiftStandInSTSAPI
    private let secrets: RedshiftStandInSecretsAPI
    private let identityCenter: RedshiftStandInIdentityCenterAPI
    private let s3: RedshiftStandInS3API
    private let baseURL = OSAllocatedUnfairLock(initialState: "http://127.0.0.1")

    /// The services whose replies are JSON.
    static let jsonServices: Set<String> = ["secretsmanager", "redshift-serverless"]

    init(configuration: RedshiftStandInConfiguration, host: any RedshiftStandInAWSHost, identityProviders: RedshiftStandInIdentityProviders) {
        self.configuration = configuration
        self.host = host
        self.identityProviders = identityProviders
        let names = RedshiftStandInAWSNames(configuration: configuration)
        let sessions = RedshiftStandInAWSSessions(names: names)
        self.names = names
        self.sessions = sessions
        check = StandInAWSRequestCheck(credentials: configuration.credentials, jsonServices: Self.jsonServices,
                                       temporaryKeys: { sessions.temporaryKey($0) })
        redshift = RedshiftStandInRedshiftAPI(configuration: configuration, names: names, host: host)
        serverless = RedshiftStandInServerlessAPI(configuration: configuration, names: names, host: host)
        sts = RedshiftStandInSTSAPI(configuration: configuration, identityProviders: identityProviders, sessions: sessions)
        secrets = RedshiftStandInSecretsAPI(configuration: configuration, names: names)
        identityCenter = RedshiftStandInIdentityCenterAPI(configuration: configuration, identityProviders: identityProviders, sessions: sessions)
        s3 = RedshiftStandInS3API(configuration: configuration, store: host.objectStore, sessions: sessions)
    }

    /// Sets the endpoint's own address once it listens.
    func setBaseURL(_ url: String) {
        baseURL.withLock { $0 = url }
    }

    /// Changes a Secrets Manager secret's value in place (`RedshiftStandInAWS.rotateSecret(named:to:)`).
    func setSecretValue(_ fields: [String: String], ofSecret secret: String) -> Bool {
        secrets.setValue(fields, ofSecret: secret)
    }

    /// Expires every role session, and everything the identity providers issued.
    func expireEverything(at date: Date) {
        sessions.expireAll(at: date)
        identityProviders.expireEverything(at: date)
    }

    /// Answers one request and records it.
    func answer(_ request: StandInHTTPServer.Request) async -> StandInHTTPServer.Response {
        let requestID = standInRequestID()
        let date = Date()
        // Changes that have ended are made final first, so the request sees them whole (a resize's new nodes with its
        // "available") and the record keeps them in the order they happened.
        await RedshiftStandInAWS.settle(host, at: date)
        let (service, action, response) = await route(request, requestID: requestID, at: date)
        await host.record(.awsRequest(service: service, action: action, status: response.status))
        return response
    }

    /// The service, the action and the reply.
    private func route(_ request: StandInHTTPServer.Request, requestID: String, at date: Date) async -> (String, String, StandInHTTPServer.Response) {
        // Amazon S3, which signs its own way: signed for s3, or naming one of its buckets.
        if s3.claims(request) {
            let (action, response) = s3.answer(request, requestID: requestID, at: date)
            return ("s3", action, response)
        }
        // IAM Identity Center's OIDC service and portal, unsigned, by path.
        if let (action, response) = identityCenter.answer(request, baseURL: baseURL.withLock { $0 }, requestID: requestID, at: date) {
            return (request.path == "/federation/credentials" ? "portal.sso" : "sso-oauth", action, response)
        }
        let isJSON = request.header("X-Amz-Target") != nil
        let parameters = RedshiftStandInQueryParameters(isJSON ? request.query : request.query + (request.method == "POST" ? request.form : []))
        let action = parameters.string("Action") ?? ""
        let signed = request.header("Authorization") != nil
        // AWS STS's federation calls, which aren't signed.
        if !signed, !isJSON, ["AssumeRoleWithSAML", "AssumeRoleWithWebIdentity"].contains(action),
           parameters.string("Version") == RedshiftStandInSTSAPI.version {
            return ("sts", action, stsReply(action, parameters, caller: nil, requestID: requestID, at: date))
        }
        if !signed, request.method == "GET", request.path == "/", action.isEmpty, !isJSON {
            return ("standin", "Index", index())
        }
        switch check.verify(request, now: date) {
        case .refused(let refusal, let style):
            let error = RedshiftStandInAWSError(code: refusal.code, message: refusal.message, status: refusal.status)
            let service = Self.service(of: request) ?? Self.unsignedService(request, version: parameters.string("Version"))
            if style == .json {
                return (service, Self.operation(in: request) ?? "", RedshiftStandInAWSFormat.jsonError(error, requestID: requestID))
            }
            let namespace = service == "sts" ? RedshiftStandInSTSAPI.namespace : RedshiftStandInRedshiftAPI.namespace
            return (service, action, RedshiftStandInAWSFormat.queryError(error, namespace: namespace, requestID: requestID))
        case .accepted(let service, let region, let signer):
            let caller = signer.accessKeyID == configuration.accessKeyID ? RedshiftStandInAWSCaller.testUser(names)
                : sessions.session(signer.accessKeyID)?.caller ?? RedshiftStandInAWSCaller.testUser(names)
            return await answer(request, service: service, region: region, action: action, parameters: parameters, caller: caller, requestID: requestID, at: date)
        }
    }

    /// A signed request's reply from its service.
    private func answer(_ request: StandInHTTPServer.Request, service: String, region: String, action: String, parameters: RedshiftStandInQueryParameters,
                        caller: RedshiftStandInAWSCaller, requestID: String, at date: Date) async -> (String, String, StandInHTTPServer.Response) {
        switch service {
        case "redshift":
            do throws(RedshiftStandInAWSError) {
                return (service, action, try await redshift.answer(action, parameters, region: region, caller: caller, requestID: requestID, at: date))
            } catch {
                return (service, action, RedshiftStandInAWSFormat.queryError(error, namespace: RedshiftStandInRedshiftAPI.namespace, requestID: requestID))
            }
        case "sts":
            return (service, action, stsReply(action, parameters, caller: caller, requestID: requestID, at: date))
        case "redshift-serverless":
            guard let operation = Self.operation(in: request, prefix: "RedshiftServerless") else {
                return (service, "", Self.unknownOperation(request, requestID: requestID))
            }
            do throws(RedshiftStandInAWSError) {
                return (service, operation, try await serverless.answer(operation, request.body, region: region, caller: caller, requestID: requestID, at: date))
            } catch {
                return (service, operation, RedshiftStandInAWSFormat.jsonError(error, requestID: requestID))
            }
        case "secretsmanager":
            guard let operation = Self.operation(in: request, prefix: "secretsmanager"), operation == "GetSecretValue" else {
                return (service, Self.operation(in: request) ?? "", Self.unknownOperation(request, requestID: requestID))
            }
            do throws(RedshiftStandInAWSError) {
                return (service, operation, try secrets.getSecretValue(request.body, region: region, caller: caller, requestID: requestID, at: date))
            } catch {
                return (service, operation, RedshiftStandInAWSFormat.jsonError(error, requestID: requestID))
            }
        default:
            let error = RedshiftStandInAWSError(code: Self.jsonServices.contains(service) || request.header("X-Amz-Target") != nil ? "UnknownOperationException" : "InvalidAction",
                                                message: "The local Redshift stand-in doesn't answer \(service).")
            if request.header("X-Amz-Target") != nil { return (service, Self.operation(in: request) ?? "", RedshiftStandInAWSFormat.jsonError(error, requestID: requestID)) }
            return (service, action, RedshiftStandInAWSFormat.queryError(error, namespace: RedshiftStandInRedshiftAPI.namespace, requestID: requestID))
        }
    }

    /// AWS STS's reply, or its error.
    private func stsReply(_ action: String, _ parameters: RedshiftStandInQueryParameters, caller: RedshiftStandInAWSCaller?, requestID: String,
                          at date: Date) -> StandInHTTPServer.Response {
        do throws(RedshiftStandInAWSError) {
            return try sts.answer(action, parameters, caller: caller, requestID: requestID, at: date)
        } catch {
            return RedshiftStandInAWSFormat.queryError(error, namespace: RedshiftStandInSTSAPI.namespace, requestID: requestID)
        }
    }

    /// The service a request is signed for, from its credential scope; nil when it isn't signed.
    static func service(of request: StandInHTTPServer.Request) -> String? {
        guard let authorization = request.header("Authorization"), let range = authorization.range(of: "Credential=") else { return nil }
        let scope = authorization[range.upperBound...].prefix { $0 != "," }.split(separator: "/", omittingEmptySubsequences: false)
        return scope.count == 5 ? String(scope[3]) : nil
    }

    /// The service an unsigned request is meant for: by its `X-Amz-Target`'s prefix, else by the API version it names;
    /// "" when neither says.
    static func unsignedService(_ request: StandInHTTPServer.Request, version: String?) -> String {
        if let target = request.header("X-Amz-Target") {
            if target.hasPrefix("RedshiftServerless.") { return "redshift-serverless" }
            if target.hasPrefix("secretsmanager.") { return "secretsmanager" }
            return ""
        }
        switch version {
        case RedshiftStandInSTSAPI.version: return "sts"
        case RedshiftStandInRedshiftAPI.version: return "redshift"
        default: return ""
        }
    }

    /// The JSON operation `X-Amz-Target` names ("GetCredentials" from "RedshiftServerless.GetCredentials"), when its
    /// prefix is `prefix` (any, when nil).
    static func operation(in request: StandInHTTPServer.Request, prefix: String? = nil) -> String? {
        guard let target = request.header("X-Amz-Target"), let dot = target.lastIndex(of: ".") else { return nil }
        guard prefix.map({ target[..<dot] == $0 }) ?? true else { return nil }
        let operation = String(target[target.index(after: dot)...])
        return operation.isEmpty ? nil : operation
    }

    /// JSON 1.1's refusal of an operation the service doesn't have.
    private static func unknownOperation(_ request: StandInHTTPServer.Request, requestID: String) -> StandInHTTPServer.Response {
        RedshiftStandInAWSFormat.jsonError(RedshiftStandInAWSError(code: "UnknownOperationException",
                                                                   message: "The local Redshift stand-in doesn't answer \(request.header("X-Amz-Target") ?? "this operation")."),
                                           requestID: requestID)
    }

    /// The front page: what the endpoint is.
    private func index() -> StandInHTTPServer.Response {
        RedshiftStandInAWSFormat.htmlPage("The local Redshift stand-in's fake AWS endpoint", [
            "It answers Amazon Redshift, Redshift Serverless, AWS STS, AWS Secrets Manager's GetSecretValue, IAM Identity Center and Amazon S3 (path-style) for the made-up account \(configuration.account) in \(configuration.region), over plain HTTP.",
            "Sign requests with Signature Version 4 for the service's own host, with the test keys or a role session's keys.",
        ])
    }
}

// MARK: Embedding

extension RedshiftStandInAWS {
    /// A role session the endpoint knows: its keys, when they stop working, and who signs with them.
    package struct Session: Sendable, Hashable {
        package var credentials: AWSCredentials
        package var expiration: Date
        /// "arn:aws:sts::123456789012:assumed-role/puggledb-saml/alice".
        package var arn: String
        /// "AROA…:alice".
        package var userID: String

        fileprivate init(_ session: RedshiftStandInAWSSessions.Session) {
            credentials = session.credentials
            expiration = session.expiration
            arn = session.caller.arn
            userID = session.caller.userID
        }
    }

    /// Answers `request` in process, as the endpoint's own listener would: for a stand-in that serves the endpoint
    /// behind its own front.
    package func respond(to request: StandInHTTPServer.Request) async -> StandInHTTPServer.Response {
        await router.answer(request)
    }

    /// The temporary key with the access key ID `accessKeyID` that the endpoint's role sessions hold, for another front's
    /// request check; nil when there's none.
    package func temporaryKey(_ accessKeyID: String) -> StandInAWSTemporaryKey? {
        router.sessions.temporaryKey(accessKeyID)
    }

    /// The role session whose access key ID is `accessKeyID`, expired or not; nil when there's none.
    package func session(_ accessKeyID: String) -> Session? {
        router.sessions.session(accessKeyID).map(Session.init)
    }

    /// New keys for a session of `roleARN` named `sessionName`, lasting `duration` seconds from `date`, which the
    /// endpoint's own services take too, and `expireEverything` ends.
    package func issueSession(roleARN: String, sessionName: String, duration: TimeInterval, at date: Date = Date()) -> Session {
        Session(router.sessions.issue(roleARN: roleARN, sessionName: sessionName, duration: duration, at: date))
    }

    /// The test person an IAM Identity Center access token was issued to (by CreateToken or
    /// `identityProviders.identityCenterAccessToken`), and when it stops working; nil when the endpoint didn't issue it.
    package func identityCenterToken(_ token: String) -> (userName: String, expiration: Date)? {
        identityProviders.withState { $0.identityCenterTokens[token] }.map { ($0.person.userName, $0.expiresAt) }
    }
}
