import AuroraStandIn
import CryptoKit
import Foundation
import os
import PuggleDBKit
import RedshiftStandIn

/// One IAM role the stand-in's AWS STS lets callers assume, with what its trust policy asks for.
package struct DynamoDBStandInRole: Sendable, Hashable {
    /// "arn:aws:iam::123456789012:role/puggledb-dynamodb".
    package var arn: String
    /// The account the role is in, whose tables its sessions reach.
    package var account: String
    package var name: String
    /// The external ID its trust policy asks for (sts:ExternalId); nil for none.
    package var externalID: String?
    /// Whether its trust policy asks for MFA (aws:MultiFactorAuthPresent).
    package var requiresMFA: Bool
    /// The longest session it allows, in seconds: 3600 to 43200.
    package var maxSessionDuration: Int
}

/// The stand-in's sign-in services: the Redshift stand-in's fake AWS endpoint and test identity providers, embedded in
/// process (AWS STS's federation calls, IAM Identity Center's OIDC service, Amazon S3 over the front's store, the SAML,
/// OpenID Connect and tenant-style identity providers on their own port), with the DynamoDB stand-in's own AWS STS
/// (`DynamoDBStandInSTS`) and IAM Identity Center portal (`DynamoDBStandInPortal`) in front of it.
///
/// Every temporary key lives in the embedded endpoint's sessions, so the front, Amazon S3 and AWS STS all take it, and
/// `expireEverything` (SIGUSR2, `POST /_puggledb/expire`) ends them all. The stand-in keeps who each one is: the role's
/// account and the session's ARN.
package final class DynamoDBStandInIdentity: Sendable {
    /// A permission set the IAM Identity Center test person is assigned in an account.
    package struct Assignment: Sendable, Hashable {
        package var accountID: String
        package var accountName: String
        package var emailAddress: String
        package var permissionSets: [String]
    }

    /// A session the stand-in gave out: its keys, when they stop working, and who signs with them.
    package struct IssuedSession: Sendable, Hashable {
        package var credentials: AWSCredentials
        package var expiration: Date
        package var caller: DynamoDBStandInCaller
    }

    /// What it keeps for the run.
    private struct State: Sendable {
        /// Who each session the stand-in gave out is, by access key ID.
        var sessions: [String: DynamoDBStandInCaller] = [:]
        /// The MFA steps taken, as "serial|step".
        var usedCodes: Set<String> = []
        /// Access tokens signed out of the portal.
        var signedOut: Set<String> = []
        /// The account of each temporary key the front has been shown, by access key ID.
        var seen: [String: String] = [:]
        /// When each temporary key a scoped expire named stopped working, by access key ID.
        var expired: [String: Date] = [:]
    }

    /// The role any caller of the two accounts may assume, for up to 12 hours.
    package static let roleName = "puggledb-dynamodb"
    /// The role whose trust policy asks for `externalID`.
    package static let externalRoleName = "puggledb-dynamodb-external"
    /// The role whose trust policy asks for MFA.
    package static let mfaRoleName = "puggledb-dynamodb-mfa"
    /// The second account's role, which the first account's callers may assume.
    package static let crossAccountRoleName = "puggledb-dynamodb-cross"
    /// The external ID `externalRoleName` asks for.
    package static let externalID = "puggledb-external-id-0001"
    /// IAM Identity Center's permission sets: every account has the first; the first account has the second too.
    package static let permissionSet = "PuggleDBDynamoDBAccess"
    package static let adminPermissionSet = "PuggleDBDynamoDBAdmin"
    /// How long a permission set's role session lasts (IAM Identity Center's default).
    package static let permissionSetSession: TimeInterval = 3600

    package let configuration: DynamoDBStandInConfiguration
    /// The embedded fake AWS endpoint and identity providers.
    package let aws: RedshiftStandInAWS
    /// The roles AssumeRole takes.
    package let roles: [DynamoDBStandInRole]
    /// What the IAM Identity Center test person is assigned, account by account.
    package let assignments: [Assignment]
    private let state = OSAllocatedUnfairLock(initialState: State())

    private init(configuration: DynamoDBStandInConfiguration, aws: RedshiftStandInAWS) {
        self.configuration = configuration
        self.aws = aws
        roles = Self.roles(configuration)
        let main = configuration.account.id
        assignments = [Assignment(accountID: main, accountName: "PuggleDB DynamoDB tests", emailAddress: "dynamodb-tests@puggledb.test",
                                  permissionSets: [Self.permissionSet, Self.adminPermissionSet])]
            + (configuration.extraAccount.map {
                [Assignment(accountID: $0.id, accountName: "PuggleDB DynamoDB second account", emailAddress: "dynamodb-second@puggledb.test",
                            permissionSets: [Self.permissionSet])]
            } ?? [])
    }

    /// Starts the embedded endpoint for `configuration`'s first account and region, its Amazon S3 serving `objectStore`.
    package static func start(configuration: DynamoDBStandInConfiguration, objectStore: RedshiftStandInS3Store) async throws -> DynamoDBStandInIdentity {
        let account = configuration.account
        let redshift = RedshiftStandInConfiguration(
            backend: RedshiftStandInConfiguration.Backend(password: "unused"), identity: nil, region: configuration.region, account: account.id,
            accessKeyID: account.accessKeyID, secretAccessKey: account.secretAccessKey, clusters: [], workgroups: [],
            iamRoles: ["arn:aws:iam::\(account.id):role/puggledb-saml", "arn:aws:iam::\(account.id):role/puggledb-oidc"],
            samlProvider: "arn:aws:iam::\(account.id):saml-provider/puggledb-idp")
        let aws = try await RedshiftStandInAWS(configuration: redshift, host: RedshiftStandInAWSMemoryHost(objectStore: objectStore))
        return DynamoDBStandInIdentity(configuration: configuration, aws: aws)
    }

    /// The roles for `configuration`'s accounts.
    static func roles(_ configuration: DynamoDBStandInConfiguration) -> [DynamoDBStandInRole] {
        let main = configuration.account.id
        func role(_ account: String, _ name: String, externalID: String? = nil, mfa: Bool = false, longest: Int = 3600) -> DynamoDBStandInRole {
            DynamoDBStandInRole(arn: "arn:aws:iam::\(account):role/\(name)", account: account, name: name, externalID: externalID, requiresMFA: mfa,
                                maxSessionDuration: longest)
        }
        var roles = [role(main, roleName, longest: 43200), role(main, externalRoleName, externalID: externalID), role(main, mfaRoleName, mfa: true)]
        if let extra = configuration.extraAccount { roles.append(role(extra.id, crossAccountRoleName)) }
        return roles
    }

    /// Stops the embedded endpoint's listeners.
    package func stop() {
        aws.stop()
    }

    // MARK: Keys

    /// The temporary key with the access key ID `accessKeyID`, for the front's request check.
    package func temporaryKey(_ accessKeyID: String) -> StandInAWSTemporaryKey? {
        guard var key = aws.temporaryKey(accessKeyID) else { return nil }
        let account = caller(ofKey: accessKeyID)?.account
        let expired = state.withLock { state -> Date? in
            if let account { state.seen[accessKeyID] = account }
            return state.expired[accessKeyID]
        }
        if let expired { key.expiration = min(key.expiration, expired) }
        return key
    }

    /// Who signs with the temporary key `accessKeyID`: the session the stand-in gave out, or one the embedded endpoint
    /// gave out (SAML, OpenID Connect), which is the first account's; nil when it's neither.
    package func caller(ofKey accessKeyID: String) -> DynamoDBStandInCaller? {
        if let caller = state.withLock({ $0.sessions[accessKeyID] }) { return caller }
        guard let session = aws.session(accessKeyID) else { return nil }
        let fields = session.arn.split(separator: ":", omittingEmptySubsequences: false)
        let account = fields.count > 4 && !fields[4].isEmpty ? String(fields[4]) : configuration.account.id
        return DynamoDBStandInCaller(account: account, accessKeyID: accessKeyID, arn: session.arn, userID: session.userID, isTemporary: true)
    }

    /// Ends every role session, token, code and assertion given out so far.
    package func expireEverything(at date: Date = Date()) {
        aws.expireEverything(at: date)
    }

    /// Ends the temporary keys `scope` names: its access keys, and every key of its accounts given out or used so far;
    /// with an empty scope, everything (`expireEverything`).
    package func expire(_ scope: DynamoDBStandInScope, at date: Date = Date()) {
        guard !scope.isEverything else { return expireEverything(at: date) }
        state.withLock { state in
            var keys = scope.accessKeys
            for (key, caller) in state.sessions where scope.accounts.contains(caller.account) { keys.insert(key) }
            for (key, account) in state.seen where scope.accounts.contains(account) { keys.insert(key) }
            for key in keys where state.expired[key] == nil { state.expired[key] = date }
        }
    }

    /// A new session of `role` named `sessionName`, lasting `duration` seconds from `date`.
    func issue(role: DynamoDBStandInRole, sessionName: String, duration: TimeInterval, at date: Date) -> IssuedSession {
        issue(roleARN: role.arn, roleName: role.name, account: role.account, sessionName: sessionName, duration: duration, at: date)
    }

    /// A new session of the permission set `permissionSet` in `account` for the IAM Identity Center person `userName`,
    /// as the portal's GetRoleCredentials gives it: the role IAM Identity Center made for the set
    /// ("AWSReservedSSO_<set>_<16 hex digits>"), the person's name as the session's.
    func issue(permissionSet: String, account: String, userName: String, at date: Date) -> IssuedSession {
        let suffix = SHA256.hash(data: Data(("permission-set|" + permissionSet).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let roleName = "AWSReservedSSO_\(permissionSet)_\(suffix)"
        return issue(roleARN: "arn:aws:iam::\(account):role/aws-reserved/sso.amazonaws.com/\(roleName)", roleName: roleName, account: account,
                     sessionName: Self.sessionName(userName), duration: Self.permissionSetSession, at: date)
    }

    private func issue(roleARN: String, roleName: String, account: String, sessionName: String, duration: TimeInterval, at date: Date) -> IssuedSession {
        let session = aws.issueSession(roleARN: roleARN, sessionName: sessionName, duration: duration, at: date)
        let caller = DynamoDBStandInCaller(account: account, accessKeyID: session.credentials.accessKeyID,
                                           arn: "arn:aws:sts::\(account):assumed-role/\(roleName)/\(sessionName)", userID: session.userID, isTemporary: true)
        state.withLock { $0.sessions[session.credentials.accessKeyID] = caller }
        return IssuedSession(credentials: session.credentials, expiration: session.expiration, caller: caller)
    }

    /// A role session's name made from `text`: the characters AWS STS doesn't allow made hyphens, at most 64.
    static func sessionName(_ text: String) -> String {
        let cleaned = String(text.map { DynamoDBStandInSTS.sessionNameCharacters.contains($0) ? $0 : "-" }.prefix(64))
        return cleaned.count < 2 ? "puggledb-session" : cleaned
    }

    // MARK: MFA and the portal

    /// Takes the MFA step `counter` of `serialNumber`: false when it was taken already.
    func takeCode(serialNumber: String, counter: UInt64) -> Bool {
        state.withLock { $0.usedCodes.insert("\(serialNumber)|\(counter)").inserted }
    }

    /// Signs the access token out of the portal.
    func signOut(_ token: String) {
        state.withLock { _ = $0.signedOut.insert(token) }
    }

    /// Whether the access token was signed out of the portal.
    func isSignedOut(_ token: String) -> Bool {
        state.withLock { $0.signedOut.contains(token) }
    }

    // MARK: The summary

    /// Writes what a client needs of the sign-in services into `summary`.
    package func describe(into summary: inout DynamoDBStandInSummary) {
        let endpoints = aws.endpoints
        let main = configuration.account.id
        summary.identityProviderURL = endpoints.identityProviderURL
        summary.samlLoginURL = endpoints.samlLoginURL
        summary.samlRoleARN = endpoints.samlRoleARN
        summary.samlProviderARN = endpoints.samlProviderARN
        summary.oidcIssuer = endpoints.oidcIssuer
        summary.oidcClientID = endpoints.oidcClientID
        summary.oidcRoleARN = endpoints.oidcRoleARN
        summary.identityCenterIssuerURL = endpoints.identityCenterIssuerURL
        summary.identityCenterRegion = configuration.region
        summary.identityCenterAccount = main
        summary.identityCenterRole = Self.permissionSet
        summary.s3Location = endpoints.s3Location
        summary.roleARN = roles.first { $0.name == Self.roleName }?.arn
        summary.externalRoleARN = roles.first { $0.name == Self.externalRoleName }?.arn
        summary.externalID = Self.externalID
        summary.mfaRoleARN = roles.first { $0.name == Self.mfaRoleName }?.arn
        summary.mfaSerial = DynamoDBStandInMFA.serialNumber(account: main)
        summary.mfaSecret = DynamoDBStandInMFA.secret
        summary.crossAccountRoleARN = roles.first { $0.name == Self.crossAccountRoleName }?.arn
    }

    // MARK: Routing

    /// The front's hooks: the early route and the AWS STS service.
    static let route: DynamoDBStandInEarlyRoute = { front, request, requestID in
        await front.identity.route(request, requestID: requestID, objectStore: front.objectStore)
    }
    static let services: [String: DynamoDBStandInServiceHandler] = [
        "sts": { call in await DynamoDBStandInSTS(identity: call.front.identity).answer(call) },
    ]

    /// The paths of IAM Identity Center's OIDC service, which the embedded endpoint answers unsigned.
    static let oidcPaths: [String: String] = ["POST /client/register": "RegisterClient", "GET /authorize": "Authorize", "POST /token": "CreateToken"]

    /// What the front sends here before its signature check: Amazon S3 (signed for s3, or naming a bucket of the
    /// store) and AWS Secrets Manager to the embedded endpoint, which checks their signatures; AWS STS's unsigned
    /// federation calls and IAM Identity Center's OIDC calls to it too; the portal's calls to `DynamoDBStandInPortal`.
    func route(_ request: StandInHTTPServer.Request, requestID: String, objectStore: RedshiftStandInS3Store) async -> DynamoDBStandInRouted? {
        let signed = DynamoDBStandInRequestCheck.service(of: request)
        let unsigned = request.header("Authorization") == nil && request.header("X-Amz-Target") == nil
        if signed == "s3" || (unsigned && Self.namesBucket(request, in: objectStore)) {
            return DynamoDBStandInRouted(service: "s3", action: Self.s3Action(request, in: objectStore), response: await aws.respond(to: request))
        }
        if signed == "secretsmanager" {
            return DynamoDBStandInRouted(service: "secretsmanager", action: DynamoDBStandInFront.operation(of: request.header("X-Amz-Target")),
                                         response: await aws.respond(to: request))
        }
        guard unsigned else { return nil }
        let key = request.method + " " + request.path
        if let action = Self.oidcPaths[key] {
            return DynamoDBStandInRouted(service: "sso-oauth", action: action, response: await aws.respond(to: request))
        }
        if let (action, response) = DynamoDBStandInPortal(identity: self).answer(request, requestID: requestID, at: Date()) {
            return DynamoDBStandInRouted(service: "portal.sso", action: action, response: response)
        }
        let parameters = request.query + (request.method == "POST" ? request.form : [])
        if let action = DynamoDBStandInSTS.value("Action", in: parameters), ["AssumeRoleWithSAML", "AssumeRoleWithWebIdentity"].contains(action) {
            return DynamoDBStandInRouted(service: "sts", action: action, response: await aws.respond(to: request))
        }
        return nil
    }

    /// Whether an unsigned request's path starts with a bucket of the store.
    private static func namesBucket(_ request: StandInHTTPServer.Request, in store: RedshiftStandInS3Store) -> Bool {
        guard let first = request.path.split(separator: "/").first else { return false }
        return store.hasBucket(String(first).removingPercentEncoding ?? String(first))
    }

    /// Amazon S3's name for a request's operation, for the record: path-style, or virtual-hosted when its `Host` names
    /// one of the store's buckets, as the S3 API reads it.
    private static func s3Action(_ request: StandInHTTPServer.Request, in store: RedshiftStandInS3Store) -> String {
        let path = request.path.removingPercentEncoding ?? request.path
        let (bucket, key) = RedshiftStandInS3API.address(path: path, virtualHostedBucket: store.virtualHostedBucket(request.header("Host")))
        let action = RedshiftStandInS3API.action(request, bucket: bucket, key: key)
        return action.isEmpty ? request.method : action
    }
}
