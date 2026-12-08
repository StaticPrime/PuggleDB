#if DEBUG
import Foundation
import os
import PuggleDBKit

/// The made-up account's sign-ins, answered where AWS would answer them: AWS STS (AssumeRole, with an MFA device on one
/// role), IAM Identity Center's OIDC service (RegisterClient, CreateToken) and its AWS access portal (the account, its
/// roles and their keys). The Kit's connector sends them through `signInSession`, whose protocol answers every request
/// in place of the network, so the sign-in code above the HTTP exchange runs as it would on AWS. Signing in again ends
/// the made-up expiry (`account.expireCredentials()`), as new keys would.
nonisolated extension SampleDynamoDB {
    /// The answer to one of the area's DynamoDB requests (see `SampleDynamoDB.answer`): none, since signing in goes to
    /// AWS STS and IAM Identity Center, not DynamoDB.
    static func connectAnswer(service: DynamoDBService, target: String, body: Data, state: inout SampleDynamoDBState) -> Data? {
        nil
    }

    /// The made-up account's roles: one anyone may take on, and one that asks for the MFA device's code.
    static let readerRoleARN = "arn:aws:iam::\(accountID):role/PugShopReader"
    static let adminRoleARN = "arn:aws:iam::\(accountID):role/PugShopAdmin"
    /// The MFA device the admin role asks for, and the one code AWS STS refuses.
    static let mfaSerial = "arn:aws:iam::\(accountID):mfa/pug"
    static let refusedMFACode = "000000"
    /// The keys the roles and IAM Identity Center hand out.
    static let roleAccessKeyID = "ASIAPUGSHOPROLE00001"
    /// IAM Identity Center's start URL for the made-up account, in us-west-2.
    static let identityCenterStartURL = "https://pugshop.awsapps.com/start"

    /// What the made-up AWS STS and IAM Identity Center were asked, in order: "AssumeRole PugShopAdmin 123456",
    /// "CreateToken refresh_token", "GetRoleCredentials PugShopReader".
    static var signIns: [String] { signInLog.withLock { $0 } }
    static func forgetSignIns() { signInLog.withLock { $0 = [] } }
    private static let signInLog = OSAllocatedUnfairLock<[String]>(initialState: [])

    /// The URLSession the made-up account's sign-ins go through.
    static let signInSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SampleDynamoDBSignInProtocol.self]
        return URLSession(configuration: configuration)
    }()

    /// The Kit's connector on the made-up account, its sign-ins answered by it: the editor's Test Connection and Choose
    /// Cluster…, and the self-test's windows.
    static func signInConnector(awsFolder: (any AWSProfileFiles)? = nil) -> DynamoDBConnector {
        var connector = DynamoDBConnector(exchange: SampleDynamoDBExchange(), awsProfileFiles: awsFolder)
        connector.signInSession = signInSession
        return connector
    }

    // MARK: Answers

    /// The made-up AWS's answer to a sign-in's request: its status, headers and body.
    static func signInAnswer(host: String, method: String, path: String, query: [String: String], headers: [String: String], body: Data)
        -> (status: Int, headers: [String: String], body: Data) {
        if host.hasPrefix("sts.") || host.hasPrefix("sts-fips.") { return stsAnswer(form: formFields(body)) }
        if host.hasPrefix("oidc.") || host.hasPrefix("oidc-fips.") { return oidcAnswer(path: path, json: json(body)) }
        if host.hasPrefix("portal.sso.") { return portalAnswer(path: path, query: query, token: headers["x-amz-sso_bearer_token"] ?? "") }
        return (404, [:], Data())
    }

    private static func stsAnswer(form: [String: String]) -> (status: Int, headers: [String: String], body: Data) {
        guard form["Action"] == "AssumeRole", let roleARN = form["RoleArn"] else {
            return stsError("InvalidAction", "The action \(form["Action"] ?? "") isn’t valid for this web service.", status: 400)
        }
        let roleName = String(roleARN.split(separator: "/").last ?? "")
        let code = form["TokenCode"]
        signInLog.withLock { $0.append(["AssumeRole", roleName, code].compactMap { $0 }.joined(separator: " ")) }
        guard roleARN == readerRoleARN || roleARN == adminRoleARN else {
            return stsError("AccessDenied", "User: arn:aws:iam::\(accountID):user/pug is not authorized to perform: sts:AssumeRole on resource: \(roleARN)",
                            status: 403)
        }
        if roleARN == adminRoleARN {
            guard form["SerialNumber"] == mfaSerial, let code else {
                return stsError("AccessDenied", "User: arn:aws:iam::\(accountID):user/pug is not authorized to perform: sts:AssumeRole on resource: \(roleARN)",
                                status: 403)
            }
            if code == refusedMFACode {
                return stsError("AccessDenied", "MultiFactorAuthentication failed with invalid MFA one time pass code.", status: 403)
            }
        }
        account.withState { $0.expiresCredentials = false }
        let seconds = Double(form["DurationSeconds"] ?? "") ?? 3600
        let session = form["RoleSessionName"] ?? "PuggleDB"
        let result = """
            <Credentials><AccessKeyId>\(roleAccessKeyID)</AccessKeyId><SecretAccessKey>PugShopRoleSecret</SecretAccessKey>\
            <SessionToken>PugShopRoleSessionToken</SessionToken><Expiration>\(timestamp(Date().addingTimeInterval(seconds)))</Expiration></Credentials>\
            <AssumedRoleUser><AssumedRoleId>AROAPUGSHOP:\(session)</AssumedRoleId>\
            <Arn>arn:aws:sts::\(accountID):assumed-role/\(roleName)/\(session)</Arn></AssumedRoleUser>
            """
        let xml = #"<AssumeRoleResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/"><AssumeRoleResult>"# + result
            + "</AssumeRoleResult><ResponseMetadata><RequestId>5f1c2a3b-0000-4000-8000-00000000beef</RequestId></ResponseMetadata></AssumeRoleResponse>"
        return (200, ["Content-Type": "text/xml"], Data(xml.utf8))
    }

    private static func stsError(_ code: String, _ message: String, status: Int) -> (status: Int, headers: [String: String], body: Data) {
        let xml = #"<ErrorResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/"><Error><Type>Sender</Type><Code>"# + code + "</Code><Message>"
            + message + "</Message></Error><RequestId>5f1c2a3b-0000-4000-8000-00000000dead</RequestId></ErrorResponse>"
        return (status, ["Content-Type": "text/xml"], Data(xml.utf8))
    }

    private static func oidcAnswer(path: String, json: [String: Any]) -> (status: Int, headers: [String: String], body: Data) {
        switch path {
        case "/client/register":
            signInLog.withLock { $0.append("RegisterClient") }
            let expires = Int(Date().addingTimeInterval(86_400).timeIntervalSince1970)
            return signInReply(["clientId": "pugshop-client", "clientSecret": "pugshop-client-secret", "clientIdIssuedAt": expires - 86_400,
                          "clientSecretExpiresAt": expires])
        case "/token":
            let grant = json["grantType"] as? String ?? ""
            signInLog.withLock { $0.append("CreateToken " + grant) }
            if grant == "refresh_token", json["refreshToken"] as? String != "pugshop-refresh" {
                return identityCenterError("InvalidGrantException", "invalid_grant", "Refresh token has expired.")
            }
            return signInReply(["accessToken": "pugshop-access", "expiresIn": 3600, "refreshToken": "pugshop-refresh", "tokenType": "Bearer"])
        default:
            return (404, [:], Data())
        }
    }

    private static func portalAnswer(path: String, query: [String: String], token: String) -> (status: Int, headers: [String: String], body: Data) {
        guard token == "pugshop-access" else {
            return (401, ["Content-Type": "application/json", "x-amzn-ErrorType": "UnauthorizedException"],
                    Data(#"{"message": "Session token not found or invalid"}"#.utf8))
        }
        switch path {
        case "/assignment/accounts":
            signInLog.withLock { $0.append("ListAccounts") }
            return signInReply(["accountList": [["accountId": accountID, "accountName": "Pug Shop", "emailAddress": "aws@pugshop.example"]]])
        case "/assignment/roles":
            signInLog.withLock { $0.append("ListAccountRoles") }
            return signInReply(["roleList": [["roleName": "PugShopReader", "accountId": accountID], ["roleName": "PugShopAdmin", "accountId": accountID]]])
        case "/federation/credentials":
            let role = query["role_name"] ?? ""
            signInLog.withLock { $0.append("GetRoleCredentials " + role) }
            guard query["account_id"] == accountID, role == "PugShopReader" || role == "PugShopAdmin" else {
                return (403, ["Content-Type": "application/json", "x-amzn-ErrorType": "ForbiddenException"], Data(#"{"message": "No access"}"#.utf8))
            }
            account.withState { $0.expiresCredentials = false }
            let expiration = Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000)
            return signInReply(["roleCredentials": ["accessKeyId": roleAccessKeyID, "secretAccessKey": "PugShopRoleSecret", "sessionToken": "PugShopRoleSessionToken",
                                              "expiration": expiration]])
        default:
            return (404, [:], Data())
        }
    }

    private static func identityCenterError(_ type: String, _ error: String, _ description: String) -> (status: Int, headers: [String: String], body: Data) {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": error, "error_description": description])) ?? Data()
        return (400, ["Content-Type": "application/json", "x-amzn-ErrorType": type], body)
    }

    private static func signInReply(_ object: [String: Any]) -> (status: Int, headers: [String: String], body: Data) {
        (200, ["Content-Type": "application/json"], (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    private static func formFields(_ body: Data) -> [String: String] {
        var components = URLComponents()
        components.percentEncodedQuery = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "+", with: "%20")
        return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    private static func timestamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle())
    }
}

/// Answers the made-up account's sign-in requests in place of the network (`SampleDynamoDB.signInAnswer`).
nonisolated final class SampleDynamoDBSignInProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 16_384)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value }
        let answer = SampleDynamoDB.signInAnswer(host: url.host ?? "", method: request.httpMethod ?? "GET", path: url.path, query: query, headers: headers,
                                                 body: body)
        guard let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
