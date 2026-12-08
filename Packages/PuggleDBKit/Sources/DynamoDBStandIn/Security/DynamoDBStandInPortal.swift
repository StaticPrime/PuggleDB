import AuroraStandIn
import Foundation
import PuggleDBKit

/// IAM Identity Center's portal as the stand-in plays it, unsigned as AWS's is, with the access token in
/// `x-amz-sso_bearer_token`: ListAccounts and ListAccountRoles (paged), GetRoleCredentials, which gives a role session in
/// the chosen account for the chosen permission set, and Logout. The tokens come from the embedded Redshift endpoint's
/// IAM Identity Center (its OIDC service's CreateToken, or a test that asks it for one).
struct DynamoDBStandInPortal: Sendable {
    let identity: DynamoDBStandInIdentity

    /// The paths it answers, by method and path, with the operation's name.
    static let operations: [String: String] = [
        "GET /assignment/accounts": "ListAccounts", "GET /assignment/roles": "ListAccountRoles", "GET /federation/credentials": "GetRoleCredentials",
        "POST /logout": "Logout",
    ]

    /// The operation and the reply for a portal request; nil when it isn't one.
    func answer(_ request: StandInHTTPServer.Request, requestID: String, at date: Date) -> (action: String, response: StandInHTTPServer.Response)? {
        guard let action = Self.operations[request.method + " " + request.path] else { return nil }
        do throws(DynamoDBStandInError) {
            let token = request.header("x-amz-sso_bearer_token")?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !token.isEmpty, let issued = identity.aws.identityCenterToken(token), date < issued.expiration, !identity.isSignedOut(token) else {
                throw DynamoDBStandInRules.portalUnauthorized.error()
            }
            let query = request.query
            switch action {
            case "ListAccounts":
                let (page, next) = try Self.page(identity.assignments, query: query)
                let accounts: [DynamoDBStandInJSON] = page.map { .object(["accountId": .string($0.accountID), "accountName": .string($0.accountName),
                                                                           "emailAddress": .string($0.emailAddress)]) }
                return (action, Self.reply(["accountList": .array(accounts), "nextToken": next.map(DynamoDBStandInJSON.string) ?? .null], requestID: requestID))
            case "ListAccountRoles":
                let assignment = try assignment(in: query)
                let (page, next) = try Self.page(assignment.permissionSets, query: query)
                let roles: [DynamoDBStandInJSON] = page.map { .object(["roleName": .string($0), "accountId": .string(assignment.accountID)]) }
                return (action, Self.reply(["roleList": .array(roles), "nextToken": next.map(DynamoDBStandInJSON.string) ?? .null], requestID: requestID))
            case "GetRoleCredentials":
                let assignment = try assignment(in: query)
                guard let permissionSet = Self.value("role_name", in: query) else {
                    throw DynamoDBStandInRules.portalInvalidRequest.error(["problem": "role_name is required."])
                }
                guard assignment.permissionSets.contains(permissionSet) else { throw DynamoDBStandInRules.portalForbidden.error() }
                let session = identity.issue(permissionSet: permissionSet, account: assignment.accountID, userName: issued.userName, at: date)
                let credentials: DynamoDBStandInJSON = [
                    "accessKeyId": .string(session.credentials.accessKeyID), "secretAccessKey": .string(session.credentials.secretAccessKey),
                    "sessionToken": .string(session.credentials.sessionToken ?? ""),
                    "expiration": .number(String(Int((session.expiration.timeIntervalSince1970 * 1000).rounded()))),
                ]
                return (action, Self.reply(["roleCredentials": credentials], requestID: requestID))
            default:
                identity.signOut(token)
                return (action, StandInHTTPServer.Response(status: 200, headers: [("x-amzn-RequestId", requestID)], body: Data()))
            }
        } catch {
            return (action, Self.errorReply(error, requestID: requestID))
        }
    }

    /// The assignment of the account `account_id` names: InvalidRequestException without one, ForbiddenException when
    /// the person isn't assigned to it.
    private func assignment(in query: [(name: String, value: String)]) throws(DynamoDBStandInError) -> DynamoDBStandInIdentity.Assignment {
        guard let account = Self.value("account_id", in: query) else {
            throw DynamoDBStandInRules.portalInvalidRequest.error(["problem": "account_id is required."])
        }
        guard let assignment = identity.assignments.first(where: { $0.accountID == account }) else { throw DynamoDBStandInRules.portalForbidden.error() }
        return assignment
    }

    /// One page of `items` as `max_result` and `next_token` ask (at most 100 a page; the token is where the page starts),
    /// and the next page's token; nil when it's the last.
    private static func page<Item>(_ items: [Item], query: [(name: String, value: String)]) throws(DynamoDBStandInError) -> ([Item], String?) {
        var size = 100
        if let text = value("max_result", in: query) {
            guard let number = Int(text), (1...100).contains(number) else {
                throw DynamoDBStandInRules.portalInvalidRequest.error(["problem": "max_result must be between 1 and 100."])
            }
            size = number
        }
        var start = 0
        if let token = value("next_token", in: query) {
            guard let decoded = Data(base64Encoded: token).map({ String(decoding: $0, as: UTF8.self) }), decoded.hasPrefix("page:"),
                  let offset = Int(decoded.dropFirst(5)), (0...items.count).contains(offset) else {
                throw DynamoDBStandInRules.portalInvalidRequest.error(["problem": "The next_token isn't one the portal gave."])
            }
            start = offset
        }
        let end = min(items.count, start + size)
        let next = end < items.count ? Data("page:\(end)".utf8).base64EncodedString() : nil
        return (Array(items[start..<end]), next)
    }

    /// The last value of the query parameter `name`; nil when it isn't there or is empty.
    private static func value(_ name: String, in query: [(name: String, value: String)]) -> String? {
        query.last { $0.name == name }.map(\.value).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A portal reply: REST JSON.
    private static func reply(_ members: [String: DynamoDBStandInJSON], requestID: String) -> StandInHTTPServer.Response {
        StandInHTTPServer.Response(status: 200, headers: [("x-amzn-RequestId", requestID), ("Content-Type", "application/json")],
                                   body: DynamoDBStandInJSON.object(members).data)
    }

    /// A portal error: REST JSON's `{"message":…}` with the code in `x-amzn-ErrorType`.
    private static func errorReply(_ error: DynamoDBStandInError, requestID: String) -> StandInHTTPServer.Response {
        StandInHTTPServer.Response(status: error.status, headers: [("x-amzn-RequestId", requestID), ("Content-Type", "application/json"),
                                                                   ("x-amzn-ErrorType", error.code)],
                                   body: DynamoDBStandInJSON.object(["message": .string(error.message ?? "")]).data)
    }
}
