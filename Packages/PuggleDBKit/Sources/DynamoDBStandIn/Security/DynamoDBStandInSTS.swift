import AuroraStandIn
import Foundation
import PuggleDBKit

/// AWS STS's signed actions as the stand-in plays them, for the keys the front took: GetCallerIdentity, and AssumeRole
/// with the trust policies of the stand-in's roles (an external ID, MFA), each role's longest session, and role
/// chaining's one-hour limit. Its keys come from the embedded Redshift endpoint's sessions, so every service the
/// stand-in answers takes them. AssumeRoleWithSAML and AssumeRoleWithWebIdentity go to the embedded endpoint, signed or
/// not.
struct DynamoDBStandInSTS: Sendable {
    let identity: DynamoDBStandInIdentity

    /// The reply to a signed AWS STS request.
    func answer(_ call: DynamoDBStandInCall) async -> StandInHTTPServer.Response {
        let parameters = call.request.query + (call.request.method == "POST" ? call.request.form : [])
        let action = Self.value("Action", in: parameters) ?? ""
        do throws(DynamoDBStandInError) {
            switch action {
            case "GetCallerIdentity":
                return callerIdentity(call)
            case "AssumeRole":
                return try assumeRole(call, parameters)
            case "AssumeRoleWithSAML", "AssumeRoleWithWebIdentity":
                return await identity.aws.respond(to: call.request)
            default:
                call.front.events.record(.gap(what: "sts:" + action))
                throw DynamoDBStandInRules.stsUnknownAction.error(["action": action.isEmpty ? "(no action)" : action])
            }
        } catch {
            return Self.errorResponse(error, requestID: call.requestID)
        }
    }

    // MARK: GetCallerIdentity

    private func callerIdentity(_ call: DynamoDBStandInCall) -> StandInHTTPServer.Response {
        Self.document("GetCallerIdentity", requestID: call.requestID) { xml in
            xml.element("Arn", call.caller.arn)
            xml.element("UserId", call.caller.userID)
            xml.element("Account", call.caller.account)
        }
    }

    // MARK: AssumeRole

    private func assumeRole(_ call: DynamoDBStandInCall, _ parameters: [(name: String, value: String)]) throws(DynamoDBStandInError) -> StandInHTTPServer.Response {
        let roleARN = Self.value("RoleArn", in: parameters)
        let sessionName = Self.value("RoleSessionName", in: parameters)
        let externalID = Self.value("ExternalId", in: parameters)
        let serialNumber = Self.value("SerialNumber", in: parameters)
        let tokenCode = Self.value("TokenCode", in: parameters)
        try Self.check("roleArn", roleARN, length: 20...2048, pattern: nil)
        try Self.check("roleSessionName", sessionName, length: 2...64, pattern: Self.sessionNameCharacters, patternText: "[\\w+=,.@-]*")
        let duration: Int?
        if let text = Self.value("DurationSeconds", in: parameters) {
            guard let seconds = Int(text) else {
                throw DynamoDBStandInRules.stsValidation.error(["value": text, "member": "durationSeconds", "constraint": "Member must be a number"])
            }
            if seconds < 900 {
                throw DynamoDBStandInRules.stsValidation.error(["value": text, "member": "durationSeconds",
                                                                 "constraint": "Member must have value greater than or equal to 900"])
            }
            if seconds > 43200 {
                throw DynamoDBStandInRules.stsValidation.error(["value": text, "member": "durationSeconds",
                                                                 "constraint": "Member must have value less than or equal to 43200"])
            }
            duration = seconds
        } else {
            duration = nil
        }
        if let externalID {
            try Self.check("externalId", externalID, length: 2...1224, pattern: Self.externalIDCharacters, patternText: "[\\w+=,.@:\\/-]*")
        }
        if let serialNumber {
            try Self.check("serialNumber", serialNumber, length: 9...256, pattern: Self.serialCharacters, patternText: "[\\w+=/:,.@-]*")
        }
        if let tokenCode {
            try Self.check("tokenCode", tokenCode, length: 6...6, pattern: Set("0123456789"), patternText: "[\\d]*")
        }
        guard let roleARN else { throw DynamoDBStandInRules.stsMissingParameter.error(["member": "RoleArn"]) }
        guard let sessionName else { throw DynamoDBStandInRules.stsMissingParameter.error(["member": "RoleSessionName"]) }
        let refused = ["caller": call.caller.arn, "role": roleARN]
        guard let role = identity.roles.first(where: { $0.arn == roleARN }),
              identity.configuration.accounts.contains(where: { $0.id == call.caller.account }) else {
            throw DynamoDBStandInRules.assumeNotAuthorized.error(refused)
        }
        if let required = role.externalID, externalID != required {
            throw DynamoDBStandInRules.assumeExternalID.error(refused)
        }
        if (serialNumber == nil) != (tokenCode == nil) {
            throw DynamoDBStandInRules.assumeMFAIncomplete.error()
        }
        if let serialNumber, let tokenCode {
            guard serialNumber == DynamoDBStandInMFA.serialNumber(account: identity.configuration.account.id),
                  let counter = DynamoDBStandInMFA.matchingCounter(tokenCode, at: call.date),
                  identity.takeCode(serialNumber: serialNumber, counter: counter) else {
                throw DynamoDBStandInRules.assumeMFAInvalid.error()
            }
        } else if role.requiresMFA {
            throw DynamoDBStandInRules.assumeMFARequired.error(refused)
        }
        if call.caller.isTemporary, let duration, duration > 3600 {
            throw DynamoDBStandInRules.assumeChainedDuration.error()
        }
        if let duration, duration > role.maxSessionDuration {
            throw DynamoDBStandInRules.assumeMaxDuration.error()
        }
        let caller = identity.issue(role: role, sessionName: sessionName, duration: TimeInterval(duration ?? 3600), at: call.date)
        return Self.document("AssumeRole", requestID: call.requestID) { xml in
            Self.write(caller, into: &xml)
            xml.element("PackedPolicySize", 0)
        }
    }

    // MARK: Parts

    /// The characters a role session's name may have.
    static let sessionNameCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+=,.@-_")
    /// The characters an external ID may have.
    static let externalIDCharacters = sessionNameCharacters.union(":/")
    /// The characters an MFA serial number may have.
    static let serialCharacters = sessionNameCharacters.union("/:")

    /// The last value of the parameter `name`; nil when it isn't there.
    static func value(_ name: String, in parameters: [(name: String, value: String)]) -> String? {
        parameters.last { $0.name == name }?.value
    }

    /// Throws AWS STS's ValidationError when `value` (when given) is outside `length` or has a character outside `pattern`.
    private static func check(_ member: String, _ value: String?, length: ClosedRange<Int>, pattern: Set<Character>?,
                              patternText: String = "") throws(DynamoDBStandInError) {
        guard let value else { return }
        if value.count < length.lowerBound {
            throw DynamoDBStandInRules.stsValidation.error(["value": value, "member": member,
                                                             "constraint": "Member must have length greater than or equal to \(length.lowerBound)"])
        }
        if value.count > length.upperBound {
            throw DynamoDBStandInRules.stsValidation.error(["value": value, "member": member,
                                                             "constraint": "Member must have length less than or equal to \(length.upperBound)"])
        }
        if let pattern, !value.allSatisfy(pattern.contains) {
            throw DynamoDBStandInRules.stsValidation.error(["value": value, "member": member,
                                                             "constraint": "Member must satisfy regular expression pattern: \(patternText)"])
        }
    }

    /// `<Credentials>` and `<AssumedRoleUser>` for a new session.
    private static func write(_ session: DynamoDBStandInIdentity.IssuedSession, into xml: inout StandInXML) {
        xml.group("Credentials") { credentials in
            credentials.element("AccessKeyId", session.credentials.accessKeyID)
            credentials.element("SecretAccessKey", session.credentials.secretAccessKey)
            credentials.element("SessionToken", session.credentials.sessionToken)
            credentials.element("Expiration", session.expiration.formatted(Date.ISO8601FormatStyle()))
        }
        xml.group("AssumedRoleUser") { user in
            user.element("AssumedRoleId", session.caller.userID)
            user.element("Arn", session.caller.arn)
        }
    }

    /// AWS STS's reply document for `action`: `<ActionResponse><ActionResult>…</ActionResult><ResponseMetadata>`.
    static func document(_ action: String, requestID: String, _ body: (inout StandInXML) -> Void) -> StandInHTTPServer.Response {
        var xml = StandInXML()
        xml.open(action + "Response", namespace: DynamoDBStandInRules.stsNamespace)
        xml.group(action + "Result", body)
        xml.group("ResponseMetadata") { $0.element("RequestId", requestID) }
        xml.close(action + "Response")
        return StandInHTTPServer.Response(status: 200, headers: [("x-amzn-RequestId", requestID), ("Content-Type", "text/xml")], body: Data(xml.text.utf8))
    }

    /// AWS STS's error document.
    static func errorResponse(_ error: DynamoDBStandInError, requestID: String) -> StandInHTTPServer.Response {
        var xml = StandInXML()
        xml.open("ErrorResponse", namespace: DynamoDBStandInRules.stsNamespace)
        xml.group("Error") { inner in
            inner.element("Type", error.status >= 500 ? "Receiver" : "Sender")
            inner.element("Code", error.code)
            inner.element("Message", error.message)
        }
        xml.element("RequestId", requestID)
        xml.close("ErrorResponse")
        return StandInHTTPServer.Response(status: error.status, headers: [("x-amzn-RequestId", requestID), ("Content-Type", "text/xml")],
                                          body: Data(xml.text.utf8))
    }
}
