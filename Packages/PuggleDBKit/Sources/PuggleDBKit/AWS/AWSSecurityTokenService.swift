import Foundation

/// AWS STS, the Security Token Service (the Query protocol, version 2011-06-15, at `sts.<region>.amazonaws.com`):
/// temporary AWS credentials for an IAM role, from an identity provider’s SAML assertion or OIDC token (both unsigned,
/// since whoever signs in this way may have no AWS keys), or from other credentials (signed, for a profile that takes on
/// a role); and whose keys a set of keys is. It calls AWS only when a sign-in or a test the person started needs it.
public struct AWSSecurityTokenService: Sendable {
    /// Sends the requests (tests shorten its waits).
    var http = AWSHTTPClient()

    public init() {}

    /// The API version every request names.
    static let version = "2011-06-15"

    /// Credentials for `roleARN` from a SAML response’s assertion (`AssumeRoleWithSAML`, unsigned): `principalARN` is
    /// the IAM identity provider the assertion names with the role, and `assertion` the response’s base64 text as the
    /// identity provider posted it. `durationSeconds` (900 to the role’s maximum) is AWS’s default of an hour when nil.
    /// Throws `AWSServiceError` with a sentence when AWS STS refuses the assertion or the role.
    public func assumeRoleWithSAML(roleARN: String, principalARN: String, assertion: String, durationSeconds: Int? = nil,
                                   region: String) async throws -> AWSTemporaryCredentials {
        var parameters: [(name: String, value: String)] = [("RoleArn", roleARN), ("PrincipalArn", principalARN), ("SAMLAssertion", assertion)]
        if let durationSeconds { parameters.append(("DurationSeconds", String(durationSeconds))) }
        let result = try await http.unsignedQuery(endpoint: "sts", iamPrefix: "sts", version: Self.version, action: "AssumeRoleWithSAML", parameters,
                                                  region: region)
        return try Self.credentials(in: result, action: "sts:AssumeRoleWithSAML", region: region)
    }

    /// Credentials for `roleARN` from an OIDC token an identity provider issued (`AssumeRoleWithWebIdentity`,
    /// unsigned). `sessionName` names the role session in AWS’s logs. Throws `AWSServiceError` with a sentence when
    /// AWS STS refuses the token or the role.
    public func assumeRoleWithWebIdentity(roleARN: String, sessionName: String, token: String, durationSeconds: Int? = nil,
                                          region: String) async throws -> AWSTemporaryCredentials {
        var parameters: [(name: String, value: String)] = [("RoleArn", roleARN), ("RoleSessionName", Self.sessionName(sessionName)),
                                                           ("WebIdentityToken", token)]
        if let durationSeconds { parameters.append(("DurationSeconds", String(durationSeconds))) }
        let result = try await http.unsignedQuery(endpoint: "sts", iamPrefix: "sts", version: Self.version, action: "AssumeRoleWithWebIdentity",
                                                  parameters, region: region)
        return try Self.credentials(in: result, action: "sts:AssumeRoleWithWebIdentity", region: region)
    }

    /// Credentials for `roleARN`, asked for with `credentials` (`AssumeRole`, signed), as a profile that takes on a
    /// role does; `externalID` when the role’s trust policy asks for one, and an MFA device's `serialNumber` with the
    /// `tokenCode` it shows (six digits) when it asks for MFA. Throws `AWSServiceError` with a sentence when the keys may
    /// not take on the role.
    public func assumeRole(roleARN: String, sessionName: String, externalID: String? = nil, durationSeconds: Int? = nil, serialNumber: String? = nil,
                           tokenCode: String? = nil, region: String, credentials: AWSCredentials) async throws -> AWSTemporaryCredentials {
        var parameters: [(name: String, value: String)] = [("RoleArn", roleARN), ("RoleSessionName", Self.sessionName(sessionName))]
        if let externalID, !externalID.isEmpty { parameters.append(("ExternalId", externalID)) }
        if let durationSeconds { parameters.append(("DurationSeconds", String(durationSeconds))) }
        if let serialNumber, !serialNumber.isEmpty, let tokenCode {
            parameters.append(("SerialNumber", serialNumber))
            parameters.append(("TokenCode", tokenCode))
        }
        let result = try await http.query(service: "sts", version: Self.version, action: "AssumeRole", parameters, region: region,
                                          credentials: credentials)
        return try Self.credentials(in: result, action: "sts:AssumeRole", region: region)
    }

    /// Whose keys `credentials` are (`GetCallerIdentity`, which needs no permission): the account’s 12 digits and the
    /// user’s or role session’s ARN. A test of AWS keys, before anything else is asked of them.
    public func callerIdentity(region: String, credentials: AWSCredentials) async throws -> (account: String, arn: String) {
        let result = try await http.query(service: "sts", version: Self.version, action: "GetCallerIdentity", [], region: region,
                                          credentials: credentials)
        guard let account = result.string("Account"), let arn = result.string("Arn") else {
            throw AWSServiceError.unreadableReply(action: "sts:GetCallerIdentity", status: 200, region: AWSRegion.named(region).code)
        }
        return (account, arn)
    }

    // MARK: Replies

    /// The `<Credentials>` of an `AssumeRole…` result, with the role session’s ARN.
    static func credentials(in result: AWSXMLElement, action: String, region: String) throws -> AWSTemporaryCredentials {
        guard let element = result.child("Credentials"), let id = element.string("AccessKeyId"), let secret = element.string("SecretAccessKey"),
              let token = element.string("SessionToken"), let expiration = element.date("Expiration") else {
            throw AWSServiceError.unreadableReply(action: action, status: 200, region: AWSRegion.named(region).code)
        }
        return AWSTemporaryCredentials(credentials: AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: token), expiration: expiration,
                                       assumedRoleARN: result.child("AssumedRoleUser")?.string("Arn"))
    }

    /// Whether `code` is an MFA code AWS STS takes: exactly six digits.
    public static func isMFACode(_ code: String) -> Bool {
        code.count == 6 && code.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Whether AWS STS refused an MFA code (an access denial that says MultiFactorAuthentication failed), so another
    /// code may work where the same one won't.
    static func refusedMFACode(_ error: AWSServiceError) -> Bool {
        error.isAccessDenied && error.message.range(of: "MultiFactorAuthentication", options: .caseInsensitive) != nil
    }

    /// A role session’s name as AWS takes it: 2 to 64 of letters, digits and `+=,.@-`, others made `-`; "PuggleDB" for
    /// one too short.
    static func sessionName(_ name: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+=,.@-_")
        let cleaned = String(name.map { allowed.contains($0) ? $0 : "-" }.prefix(64))
        return cleaned.count < 2 ? "PuggleDB" : cleaned
    }
}

/// Temporary AWS credentials and when they stop working, as AWS STS (or IAM Identity Center) hands them out. Printing
/// or dumping them never shows the secret access key or the session token.
public struct AWSTemporaryCredentials: Hashable, Sendable {
    /// The keys, with their session token.
    public var credentials: AWSCredentials
    /// When AWS stops taking them.
    public var expiration: Date
    /// The role session they belong to (`arn:aws:sts::123456789012:assumed-role/Analyst/alice`), when AWS says.
    public var assumedRoleARN: String?
    /// The AWS account they belong to, when their source says (IAM Identity Center, a console sign-in); nil otherwise.
    public var accountID: String?

    public init(credentials: AWSCredentials, expiration: Date, assumedRoleARN: String? = nil, accountID: String? = nil) {
        self.credentials = credentials
        self.expiration = expiration
        self.assumedRoleARN = assumedRoleARN
        self.accountID = accountID
    }

    /// The account they belong to: the source's, else the one the role session's ARN names
    /// (`arn:aws:sts::123456789012:assumed-role/…`); nil when neither says.
    public var account: String? {
        if let accountID, !accountID.isEmpty { return accountID }
        guard let arn = assumedRoleARN else { return nil }
        let parts = arn.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 6, parts[0] == "arn", parts[4].count == 12, parts[4].allSatisfy(\.isNumber) else { return nil }
        return String(parts[4])
    }

    /// Whether they still work at `date` with `margin` seconds to spare, so a request signed with them won’t reach AWS
    /// after they’ve expired.
    public func isFresh(at date: Date = Date(), margin: TimeInterval = 300) -> Bool {
        expiration.timeIntervalSince(date) > margin
    }
}
