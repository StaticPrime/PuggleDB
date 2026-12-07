import AuroraStandIn
import Foundation
import PuggleDBKit

/// AWS STS as the fake AWS endpoint plays it: GetCallerIdentity and AssumeRole signed with the test keys or a session's,
/// and the federation calls a sign-in sends unsigned, AssumeRoleWithSAML with a SAML response from the test identity
/// provider and AssumeRoleWithWebIdentity with its OpenID Connect ID token. Every role is one of the configuration's
/// `iamRoles`, and every session lasts at most an hour, as a role's default maximum says.
struct RedshiftStandInSTSAPI: Sendable {
    static let namespace = "https://sts.amazonaws.com/doc/2011-06-15/"
    static let version = "2011-06-15"
    /// The longest session a role here allows, in seconds (IAM's default MaxSessionDuration).
    static let longestSession = 3600

    let configuration: RedshiftStandInConfiguration
    let identityProviders: RedshiftStandInIdentityProviders
    let sessions: RedshiftStandInAWSSessions

    /// Answers `action`, signed by `caller` (nil for the unsigned federation calls).
    func answer(_ action: String, _ parameters: RedshiftStandInQueryParameters, caller: RedshiftStandInAWSCaller?, requestID: String,
                at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        switch action {
        case "GetCallerIdentity":
            guard let caller else { throw Self.unsigned(action) }
            return RedshiftStandInAWSFormat.queryDocument(action, namespace: Self.namespace, requestID: requestID) { xml in
                xml.element("Arn", caller.arn)
                xml.element("UserId", caller.userID)
                xml.element("Account", configuration.account)
            }
        case "AssumeRole":
            guard let caller else { throw Self.unsigned(action) }
            return try assumeRole(parameters, caller: caller, requestID: requestID, at: date)
        case "AssumeRoleWithSAML":
            return try assumeRoleWithSAML(parameters, requestID: requestID, at: date)
        case "AssumeRoleWithWebIdentity":
            return try assumeRoleWithWebIdentity(parameters, requestID: requestID, at: date)
        default:
            throw RedshiftStandInAWSError(code: "InvalidAction", message: "Could not find operation \(action) for version \(Self.version)")
        }
    }

    // MARK: AssumeRole

    private func assumeRole(_ parameters: RedshiftStandInQueryParameters, caller: RedshiftStandInAWSCaller, requestID: String,
                            at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let roleARN = try parameters.required("RoleArn")
        let sessionName = try Self.sessionName(parameters.required("RoleSessionName"))
        let duration = try Self.duration(parameters)
        if let externalID = parameters.string("ExternalId"), !(2...1224).contains(externalID.count) {
            throw Self.validation("externalId", externalID, "Member must have length between 2 and 1224")
        }
        guard configuration.iamRoles.contains(roleARN) else {
            throw RedshiftStandInAWSError(code: "AccessDenied", message: "User: \(caller.arn) is not authorized to perform: sts:AssumeRole on resource: \(roleARN)",
                                          status: 403)
        }
        let session = sessions.issue(roleARN: roleARN, sessionName: sessionName, duration: TimeInterval(duration), at: date)
        return RedshiftStandInAWSFormat.queryDocument("AssumeRole", namespace: Self.namespace, requestID: requestID) { xml in
            Self.write(session, into: &xml)
            xml.element("PackedPolicySize", 0)
        }
    }

    // MARK: AssumeRoleWithSAML

    private func assumeRoleWithSAML(_ parameters: RedshiftStandInQueryParameters, requestID: String,
                                    at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let roleARN = try parameters.required("RoleArn")
        let principalARN = try parameters.required("PrincipalArn")
        let encoded = try parameters.required("SAMLAssertion")
        let duration = try Self.duration(parameters)
        guard principalARN == configuration.samlProvider else {
            throw RedshiftStandInAWSError(code: "InvalidIdentityToken", message: "Specified provider doesn't exist (Service: AWSOpenIdDiscoveryService)")
        }
        guard let id = RedshiftStandInSAML.assertionID(inEncoded: encoded),
              let assertion = identityProviders.withState({ $0.assertions[id] }) else {
            throw RedshiftStandInAWSError(code: "InvalidIdentityToken",
                                          message: "Invalid SAML assertion: the local Redshift stand-in's identity provider didn't issue it.")
        }
        guard date < assertion.expiresAt else {
            throw RedshiftStandInAWSError(code: "ExpiredTokenException", message: "Token must be redeemed within 5 minutes of issuance")
        }
        guard assertion.roles.contains(roleARN), configuration.iamRoles.contains(roleARN) else {
            throw RedshiftStandInAWSError(code: "AccessDenied", message: "Not authorized to perform sts:AssumeRoleWithSAML", status: 403)
        }
        identityProviders.withState { $0.assertions[id]?.isUsed = true }
        let session = sessions.issue(roleARN: roleARN, sessionName: Self.sessionNameOrFallback(assertion.person.userName), duration: TimeInterval(duration),
                                     at: date)
        let issuer = identityProviders.samlIssuer
        let qualifier = Data(RedshiftStandInDigest.sha256(Array((issuer + configuration.account + "/puggledb-idp").utf8)).prefix(20)).base64EncodedString()
        return RedshiftStandInAWSFormat.queryDocument("AssumeRoleWithSAML", namespace: Self.namespace, requestID: requestID) { xml in
            Self.write(session, into: &xml)
            xml.element("PackedPolicySize", 0)
            xml.element("Subject", assertion.person.userName)
            xml.element("SubjectType", "persistent")
            xml.element("Issuer", issuer)
            xml.element("Audience", RedshiftStandInSAML.recipient)
            xml.element("NameQualifier", qualifier)
        }
    }

    // MARK: AssumeRoleWithWebIdentity

    private func assumeRoleWithWebIdentity(_ parameters: RedshiftStandInQueryParameters, requestID: String,
                                           at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let roleARN = try parameters.required("RoleArn")
        let sessionName = try Self.sessionName(parameters.required("RoleSessionName"))
        let token = try parameters.required("WebIdentityToken")
        let duration = try Self.duration(parameters)
        guard let claims = RedshiftStandInJWT.unverifiedClaims(token) else {
            throw RedshiftStandInAWSError(code: "InvalidIdentityToken", message: "The ID token provided is not a valid JSON Web Token.")
        }
        let issuer = claims["iss"] as? String ?? ""
        guard issuer == identityProviders.oidcIssuer else {
            throw RedshiftStandInAWSError(code: "InvalidIdentityToken", message: "No OpenIDConnect provider found in your account for \(issuer)")
        }
        guard RedshiftStandInJWT.verified(token, key: identityProviders.key) != nil else {
            throw RedshiftStandInAWSError(code: "InvalidIdentityToken", message: "The ID token's signature couldn't be verified with the provider's keys.")
        }
        let audiences = (claims["aud"] as? String).map { [$0] } ?? (claims["aud"] as? [String]) ?? []
        guard audiences.contains(RedshiftStandInIdentityProviders.oidcClientID) else {
            throw RedshiftStandInAWSError(code: "InvalidIdentityToken", message: "Incorrect token audience")
        }
        let now = date.timeIntervalSince1970
        let expiry = (claims["exp"] as? NSNumber)?.doubleValue ?? 0
        if now >= expiry || identityProviders.isExpiredByCutoff(claims) {
            throw RedshiftStandInAWSError(code: "ExpiredTokenException",
                                          message: "Token expired: current date/time \(Int(now)) must be before the expiration date/time \(Int(expiry))")
        }
        guard Self.webIdentityRoles(in: configuration).contains(roleARN) else {
            throw RedshiftStandInAWSError(code: "AccessDenied", message: "Not authorized to perform sts:AssumeRoleWithWebIdentity", status: 403)
        }
        let session = sessions.issue(roleARN: roleARN, sessionName: sessionName, duration: TimeInterval(duration), at: date)
        return RedshiftStandInAWSFormat.queryDocument("AssumeRoleWithWebIdentity", namespace: Self.namespace, requestID: requestID) { xml in
            Self.write(session, into: &xml)
            xml.element("PackedPolicySize", 0)
            xml.element("SubjectFromWebIdentityToken", claims["sub"] as? String)
            xml.element("Provider", issuer.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "https://", with: ""))
            xml.element("Audience", RedshiftStandInIdentityProviders.oidcClientID)
        }
    }

    /// The roles an OpenID Connect sign-in may take on: `…/puggledb-oidc` when the configuration has it, else every role
    /// but the one Redshift takes on for COPY.
    static func webIdentityRoles(in configuration: RedshiftStandInConfiguration) -> [String] {
        let oidc = configuration.iamRoles.filter { $0.hasSuffix("/puggledb-oidc") }
        return oidc.isEmpty ? configuration.iamRoles.filter { !$0.hasSuffix("/" + RedshiftStandInAWSSessions.copyRoleName) } : oidc
    }

    // MARK: Parts

    /// `<Credentials>` and `<AssumedRoleUser>` for a new session.
    private static func write(_ session: RedshiftStandInAWSSessions.Session, into xml: inout StandInXML) {
        xml.group("Credentials") { credentials in
            credentials.element("AccessKeyId", session.credentials.accessKeyID)
            credentials.element("SecretAccessKey", session.credentials.secretAccessKey)
            credentials.element("SessionToken", session.credentials.sessionToken)
            credentials.element("Expiration", RedshiftStandInAWSFormat.isoSeconds(session.expiration))
        }
        xml.group("AssumedRoleUser") { user in
            user.element("AssumedRoleId", session.caller.userID)
            user.element("Arn", session.caller.arn)
        }
    }

    /// `DurationSeconds`: 900 to the role's hour; an hour when it isn't given.
    private static func duration(_ parameters: RedshiftStandInQueryParameters) throws(RedshiftStandInAWSError) -> Int {
        guard let seconds = try parameters.int("DurationSeconds") else { return longestSession }
        guard seconds >= 900 else {
            throw validation("durationSeconds", String(seconds), "Member must have value greater than or equal to 900")
        }
        guard seconds <= longestSession else {
            throw RedshiftStandInAWSError(code: "ValidationError",
                                          message: "The requested DurationSeconds exceeds the MaxSessionDuration set for this role.")
        }
        return seconds
    }

    /// A role session's name as AWS STS allows it: 2 to 64 of letters, digits and `+=,.@_-`.
    private static func sessionName(_ name: String) throws(RedshiftStandInAWSError) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+=,.@-_")
        guard (2...64).contains(name.count) else { throw validation("roleSessionName", name, "Member must have length between 2 and 64") }
        guard name.allSatisfy({ allowed.contains($0) }) else {
            throw validation("roleSessionName", name, "Member must satisfy regular expression pattern: [\\w+=,.@-]*")
        }
        return name
    }

    /// A session name made from `text`, its characters AWS STS doesn't allow made hyphens.
    static func sessionNameOrFallback(_ text: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+=,.@-_")
        let cleaned = String(text.map { allowed.contains($0) ? $0 : "-" }.prefix(64))
        return cleaned.count < 2 ? "standin-session" : cleaned
    }

    /// AWS STS's ValidationError for a value that breaks a constraint.
    private static func validation(_ member: String, _ value: String, _ constraint: String) -> RedshiftStandInAWSError {
        RedshiftStandInAWSError(code: "ValidationError",
                                message: "1 validation error detected: Value '\(value)' at '\(member)' failed to satisfy constraint: \(constraint)")
    }

    /// AWS's refusal of a call that must be signed but wasn't.
    static func unsigned(_ action: String) -> RedshiftStandInAWSError {
        RedshiftStandInAWSError(code: "MissingAuthenticationToken", message: "Request is missing Authentication Token", status: 403)
    }
}
