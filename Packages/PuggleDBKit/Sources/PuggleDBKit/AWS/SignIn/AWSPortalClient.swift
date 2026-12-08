import Foundation

/// An AWS account and a role in it that IAM Identity Center lets someone signed in use: what the AWS access portal's
/// ListAccounts and ListAccountRoles list, and what GetRoleCredentials gives keys for.
public struct AWSIdentityCenterAssignment: Hashable, Sendable, Identifiable {
    /// The account's 12 digits.
    public var accountID: String
    /// The account's name, when the portal gives it.
    public var accountName: String
    /// The account's email address, when the portal gives it.
    public var emailAddress: String
    /// The permission set's role: "AdministratorAccess".
    public var roleName: String

    public init(accountID: String, accountName: String = "", emailAddress: String = "", roleName: String) {
        self.accountID = accountID
        self.accountName = accountName
        self.emailAddress = emailAddress
        self.roleName = roleName
    }

    public var id: String { accountID + "/" + roleName }

    /// The account as a person reads it: "Production (123456789012)", or the digits alone.
    public var accountTitle: String {
        let name = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? accountID : name + " (" + accountID + ")"
    }
}

/// The AWS access portal of an IAM Identity Center instance (`https://portal.sso.<region>.amazonaws.com`, or the test
/// hook's address): the accounts and roles an access token may use (ListAccounts, ListAccountRoles), and a role's
/// temporary keys (GetRoleCredentials). Its calls go unsigned through `AWSHTTPClient`, with the access token in
/// `x-amz-sso_bearer_token`.
struct AWSPortalClient: Sendable {
    /// Sends the calls (tests shorten its waits).
    var aws: AWSHTTPClient
    /// The instance's region: "us-east-1".
    let region: String
    /// The portal's address in the region; nil for `portal.sso.<region>.amazonaws.com` (or the test hook's).
    var endpoint: URL?

    init(aws: AWSHTTPClient = AWSHTTPClient(), region: String, endpoint: URL? = nil) {
        self.aws = aws
        self.region = region
        self.endpoint = endpoint
    }

    /// What IAM policies call the portal's calls.
    static let roleCredentialsAction = "sso:GetRoleCredentials"
    static let listAccountsAction = "sso:ListAccounts"
    static let listAccountRolesAction = "sso:ListAccountRoles"

    /// The most pages of a list read, so a portal that never stops paging can't keep a sign-in waiting.
    static let maxPages = 50

    /// Every account and role the access token may use, accounts in the portal's order and roles by name. Throws
    /// `AWSSignInError` with a sentence when the token no longer works.
    func assignments(token: String) async throws -> [AWSIdentityCenterAssignment] {
        var assignments: [AWSIdentityCenterAssignment] = []
        for account in try await pages(path: "/assignment/accounts", query: [], list: "accountList", token: token, action: Self.listAccountsAction) {
            guard let id = account.string("accountId") else { continue }
            let roles = try await pages(path: "/assignment/roles", query: [("account_id", id)], list: "roleList", token: token,
                                        action: Self.listAccountRolesAction)
            let names = roles.compactMap { $0.string("roleName") }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            for name in names {
                assignments.append(AWSIdentityCenterAssignment(accountID: id, accountName: account.string("accountName") ?? "",
                                                               emailAddress: account.string("emailAddress") ?? "", roleName: name))
            }
        }
        return assignments
    }

    /// The role's temporary keys in the account. Throws `AWSSignInError` with a sentence when the token no longer
    /// works, or the role isn't assigned.
    func roleCredentials(token: String, accountID: String, roleName: String) async throws -> AWSTemporaryCredentials {
        let reply = try await call(path: "/federation/credentials", query: [("account_id", accountID), ("role_name", roleName)], token: token,
                                   action: Self.roleCredentialsAction, notAssigned: "IAM Identity Center doesn’t give this sign-in the role “\(roleName)” in the "
                                       + "AWS account \(accountID). Check the account and role, or ask whoever manages IAM Identity Center to assign you the role.")
        guard let credentials = reply.object("roleCredentials"), let id = credentials.string("accessKeyId"),
              let secret = credentials.string("secretAccessKey"), let milliseconds = credentials.double("expiration") else {
            throw AWSServiceError.unreadableReply(action: Self.roleCredentialsAction, status: 200, region: AWSRegion.named(region).code)
        }
        return AWSTemporaryCredentials(credentials: AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: credentials.string("sessionToken")),
                                       expiration: Date(timeIntervalSince1970: milliseconds / 1000), accountID: accountID)
    }

    /// Every item of a list, page by page (`nextToken`).
    private func pages(path: String, query: [(name: String, value: String)], list: String, token: String, action: String) async throws -> [AWSJSONValue] {
        var items: [AWSJSONValue] = []
        var next: String?
        for _ in 0..<Self.maxPages {
            var pageQuery = query + [("max_result", "100")]
            if let next { pageQuery.append(("next_token", next)) }
            let reply = try await call(path: path, query: pageQuery, token: token, action: action,
                                       notAssigned: "IAM Identity Center doesn’t let this sign-in list its AWS accounts and roles.")
            items += reply.array(list)
            guard let token = reply.string("nextToken"), !token.isEmpty else { break }
            next = token
        }
        return items
    }

    /// One GET with the access token; its JSON. A refusal is thrown as a sentence: `UnauthorizedException` (the token
    /// no longer works) as `.refused` with `AWSPortalClient.signInAgain`, a role or account it may not use as
    /// `notAssigned`.
    private func call(path: String, query: [(name: String, value: String)], token: String, action: String, notAssigned: String) async throws -> AWSJSONValue {
        var aws = aws
        if AWSServiceEndpoints.override == nil, let endpoint { aws.endpoint = endpoint }
        let reply: (status: Int, headers: [String: String], body: Data)
        do {
            reply = try await aws.sendUnsigned(endpoint: "portal.sso", region: region, method: "GET", path: path, query: query,
                                               headers: [("x-amz-sso_bearer_token", token)], action: action)
        } catch let error as AWSServiceError where error.code == "UnauthorizedException" {
            throw AWSSignInError(.refused, Self.signInAgain, detail: Self.said(error))
        } catch let error as AWSServiceError where ["ForbiddenException", "ResourceNotFoundException", "AccessDeniedException"].contains(error.code) {
            throw AWSSignInError(.refused, notAssigned, detail: Self.said(error))
        }
        guard let value = AWSJSONValue.parse(reply.body), case .object = value else {
            throw AWSServiceError.unreadableReply(action: action, status: reply.status, region: AWSRegion.named(region).code)
        }
        return value
    }

    /// The sentence for an access token the portal no longer takes.
    static let signInAgain = "IAM Identity Center no longer takes the sign-in. Sign in again."

    /// "IAM Identity Center said: …", with its code; nil when it said nothing.
    static func said(_ error: AWSServiceError) -> String? {
        let text = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return error.code.isEmpty ? nil : "IAM Identity Center said: \(error.code)." }
        return "IAM Identity Center said: \(text) (\(error.code))"
    }
}
