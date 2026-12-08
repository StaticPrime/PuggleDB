import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the DynamoDB sign-in suites: connections whose keys come from each source, a person who answers MFA
// prompts, picks roles and plays the browser's part without opening one, and AWS STS's and IAM Identity Center's
// answers for a scripted endpoint.

enum DynamoDBSignInTestSupport {
    /// The access key every source starts from here: the one the scripted endpoint takes.
    static let keys = AuroraTestSupport.credentials
    /// The role's keys AWS STS and IAM Identity Center hand out here.
    static let roleKeys = RedshiftSignInTestSupport.roleCredentials
    /// The keys a scripted endpoint takes: the access key, the role's and the temporary ones.
    static let taken = [AuroraTestSupport.credentials, AuroraTestSupport.temporaryCredentials, RedshiftSignInTestSupport.roleCredentials]

    static let analystARN = "arn:aws:iam::123456789012:role/Analyst"
    static let mfaSerial = "arn:aws:iam::123456789012:mfa/pug"

    /// A connection to us-east-1 (or `deployment`) signing with `keys`, taking on `role` when given, with a new ID.
    static func profile(_ keys: AWSKeySource = .accessKey(accessKeyID: AuroraTestSupport.credentials.accessKeyID), role: AWSAssumeRoleSettings? = nil,
                        deployment: DynamoDBDeployment = .aws, region: String = "us-east-1") -> DynamoDBProfile {
        var profile = DynamoDBProfile(name: "Orders", deployment: deployment, region: region)
        if deployment == .local { profile.endpointURL = "http://localhost:8000" }
        profile.aws = AWSConnectionSettings(keys: keys, assumeRole: role)
        return profile
    }

    /// The secret of the access key, and a kept refresh token when given.
    static func secrets(refreshToken: String? = nil) -> ConnectionSecrets {
        var secrets = ConnectionSecrets(awsSecretAccessKey: keys.secretAccessKey)
        secrets.oauthRefreshToken = refreshToken
        return secrets
    }

    /// What the connection's sign-in works with.
    static func context(_ profile: DynamoDBProfile, secrets: ConnectionSecrets = secrets(), person: DynamoDBSignInTestPerson? = nil,
                        environment: [String: String] = [:], files: (any AWSProfileFiles)? = nil) -> DynamoDBSignInContext {
        DynamoDBSignInContext(profile: profile, secrets: secrets, interaction: person, environment: environment, awsProfileFiles: files)
    }

    /// The flow for a context, sending without waiting between tries, its clock at `now`.
    static func flow(_ context: DynamoDBSignInContext, now: (@Sendable () -> Date)? = nil) -> DynamoDBSignInFlow {
        var flow = DynamoDBSignInFlow(context: context)
        flow.awsClient = RedshiftSignInTestSupport.aws
        flow.keyCache = AWSKeyCache()
        flow.timeout = 5
        if let now { flow.now = now }
        return flow
    }

    /// The provider for a context, as `DynamoDBSignIn.credentialsProvider(in:)` makes it but sending without waiting.
    static func provider(_ context: DynamoDBSignInContext, now: (@Sendable () -> Date)? = nil) async throws -> DynamoDBCredentialsProvider {
        let flow = flow(context, now: now)
        try await flow.check()
        return DynamoDBCredentialsProvider(flow: flow)
    }

    // MARK: AWS's answers

    /// AWS STS's AssumeRole answer with the role's keys for `seconds`, for the session named.
    static func assumedRole(session: String = "PuggleDB", seconds: TimeInterval = 3600, accessKeyID: String = roleKeys.accessKeyID) -> TestHTTPServer.Response {
        let expiration = Date().addingTimeInterval(seconds).formatted(Date.ISO8601FormatStyle())
        return AWSReplies.query("AssumeRole", """
            <Credentials>
              <AccessKeyId>\(accessKeyID)</AccessKeyId>
              <SecretAccessKey>\(roleKeys.secretAccessKey)</SecretAccessKey>
              <SessionToken>\(roleKeys.sessionToken ?? "")</SessionToken>
              <Expiration>\(expiration)</Expiration>
            </Credentials>
            <AssumedRoleUser><AssumedRoleId>AROAPUGGLE:\(session)</AssumedRoleId><Arn>arn:aws:sts::123456789012:assumed-role/Analyst/\(session)</Arn></AssumedRoleUser>
            """, namespace: RedshiftSignInTestSupport.stsNamespace)
    }

    /// AWS STS refusing an MFA code, as it does.
    static var refusedCode: TestHTTPServer.Response {
        AWSReplies.xmlError("AccessDenied", "MultiFactorAuthentication failed with invalid MFA one time pass code.", status: 403)
    }

    /// The AWS access portal's GetRoleCredentials answer with the role's keys for `seconds`.
    static func portalKeys(seconds: TimeInterval = 3600) -> TestHTTPServer.Response {
        let expiration = Int64(Date().addingTimeInterval(seconds).timeIntervalSince1970 * 1000)
        return AWSReplies.json(#"{"roleCredentials": {"accessKeyId": "\#(roleKeys.accessKeyID)", "secretAccessKey": "\#(roleKeys.secretAccessKey)", "#
            + #""sessionToken": "\#(roleKeys.sessionToken ?? "")", "expiration": \#(expiration)}}"#)
    }

    /// IAM Identity Center's CreateToken answer.
    static func identityCenterTokens(access: String = "access-1", refresh: String? = "refresh-2", seconds: Int = 3600) -> TestHTTPServer.Response {
        let refreshPart = refresh.map { #", "refreshToken": "\#($0)""# } ?? ""
        return AWSReplies.json(#"{"accessToken": "\#(access)", "expiresIn": \#(seconds), "tokenType": "Bearer"\#(refreshPart)}"#)
    }

    /// IAM Identity Center's RegisterClient answer, good for a day.
    static var registered: TestHTTPServer.Response {
        let expires = Int(Date().addingTimeInterval(86_400).timeIntervalSince1970)
        return AWSReplies.json(#"{"clientId": "client-1", "clientSecret": "secret-1", "clientIdIssuedAt": 1, "clientSecretExpiresAt": \#(expires)}"#)
    }

    /// A refresh token for the IAM Identity Center instance at `startURL` in `region`, kept as the keychain keeps it.
    static func keptIdentityCenterGrant(_ token: String = "refresh-1", startURL: String = "https://corp.awsapps.com/start",
                                        region: String = "us-east-1") -> String {
        let registration = AWSIdentityCenterRegistration(clientID: "client-0", clientSecret: "secret-0", expiresAt: Date().addingTimeInterval(86_400),
                                                         issuerURL: startURL, region: region, redirectURI: "http://127.0.0.1:7890", refreshes: true,
                                                         scopes: [DynamoDBSignInFlow.identityCenterScope])
        return AWSIdentityCenterGrant(refreshToken: token, registration: registration).keptText ?? ""
    }
}

// MARK: The person

/// The person at the Mac, scripted: enters MFA codes in turn, picks a role or an account's role, and plays the browser's
/// part when the sign-in opens it (`browser`), never opening a real one. Records what the sign-in asked, showed, opened
/// and kept.
final class DynamoDBSignInTestPerson: DynamoDBSignInInteraction, Sendable {
    typealias Browser = RedshiftSignInTestPerson.Browser

    private let browser: Browser
    private let codes = LockedValue<[String]>([])
    private let choose: @Sendable ([AWSSAMLRole]) -> AWSSAMLRole?
    private let chooseAssignment: @Sendable ([AWSIdentityCenterAssignment]) -> AWSIdentityCenterAssignment?
    private let log = LockedValue(Log())

    struct Log: Sendable {
        var waits: [DynamoDBSignInWait?] = []
        var opened: [URL] = []
        var mfaRequests: [DynamoDBMFARequest] = []
        var offeredRoles: [[AWSSAMLRole]] = []
        var offeredAssignments: [[AWSIdentityCenterAssignment]] = []
        var kept: [(token: String?, kind: SecretKind)] = []
    }

    init(codes: [String] = [], browser: @escaping Browser = { _ in }, choose: @escaping @Sendable ([AWSSAMLRole]) -> AWSSAMLRole? = { $0.last },
         chooseAssignment: @escaping @Sendable ([AWSIdentityCenterAssignment]) -> AWSIdentityCenterAssignment? = { $0.last }) {
        self.browser = browser
        self.choose = choose
        self.chooseAssignment = chooseAssignment
        self.codes.set(codes)
    }

    var waits: [DynamoDBSignInWait?] { log.value.waits }
    var opened: [URL] { log.value.opened }
    var mfaRequests: [DynamoDBMFARequest] { log.value.mfaRequests }
    var offeredRoles: [[AWSSAMLRole]] { log.value.offeredRoles }
    var offeredAssignments: [[AWSIdentityCenterAssignment]] { log.value.offeredAssignments }
    var kept: [(token: String?, kind: SecretKind)] { log.value.kept }

    func signInWaiting(_ wait: DynamoDBSignInWait?, for subject: DynamoDBSignInSubject) async {
        log.withLock { $0.waits.append(wait) }
    }

    func openInBrowser(_ url: URL, for subject: DynamoDBSignInSubject) async throws {
        log.withLock { $0.opened.append(url) }
        try await browser(url)
    }

    func chooseRole(from roles: [AWSSAMLRole], for subject: DynamoDBSignInSubject) async throws -> AWSSAMLRole {
        log.withLock { $0.offeredRoles.append(roles) }
        guard let role = choose(roles) else { throw CancellationError() }
        return role
    }

    func chooseAccountRole(from assignments: [AWSIdentityCenterAssignment], for subject: DynamoDBSignInSubject) async throws
        -> AWSIdentityCenterAssignment {
        log.withLock { $0.offeredAssignments.append(assignments) }
        guard let assignment = chooseAssignment(assignments) else { throw CancellationError() }
        return assignment
    }

    func mfaCode(_ request: DynamoDBMFARequest, for subject: DynamoDBSignInSubject) async throws -> String {
        log.withLock { $0.mfaRequests.append(request) }
        guard let code = codes.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else { throw CancellationError() }
        return code
    }

    func keep(_ token: String?, as kind: SecretKind, for subject: DynamoDBSignInSubject) async {
        log.withLock { $0.kept.append((token, kind)) }
    }
}
