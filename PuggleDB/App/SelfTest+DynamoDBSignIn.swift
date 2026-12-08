#if DEBUG
import AppKit
import PuggleDBKit

/// Amazon DynamoDB's sign-in checks, part of its editor checks (SelfTest+DynamoDBEditors.swift), on the made-up
/// account's IAM Identity Center (`SampleDynamoDB+Connect.swift`), its browser played by the self-test: Test Connection
/// registers PuggleDB, opens the authorization address, takes the code the browser brings back to this Mac, offers the
/// accounts' roles, and keeps the refresh token; a second test signs in from what this run kept, asking nothing; a kept
/// refresh token signs in again without the browser; and Cancel on the role's choice stops the test. Nothing is opened
/// in a browser and no sheet shows. Check names start with "editors: dynamodb sign-in".
extension SelfTest {
    /// The port of this Mac the made-up browser comes back to.
    private static let dynamoDBSignInPort = 47_893

    static func checkDynamoDBSignIn(app: AppModel) async {
        DynamoDBSignInPrompter.selfTestOpened = []
        DynamoDBSignInPrompter.selfTestWaits = []
        DynamoDBSignInPrompter.selfTestKept = []
        DynamoDBSignInPrompter.selfTestOfferedAccountRoles = []
        DynamoDBSignInPrompter.selfTestAccountRole = { offered in offered.first { $0.roleName == "PugShopReader" } }
        SampleDynamoDB.forgetSignIns()
        defer {
            DynamoDBSignInPrompter.selfTestOpened = nil
            DynamoDBSignInPrompter.selfTestWaits = []
            DynamoDBSignInPrompter.selfTestKept = nil
            DynamoDBSignInPrompter.selfTestOfferedAccountRoles = []
            DynamoDBSignInPrompter.selfTestAccountRole = nil
            SampleDynamoDB.forgetSignIns()
        }
        var center = AWSIdentityCenterSettings(startURL: SampleDynamoDB.identityCenterStartURL, region: SampleDynamoDB.region)
        center.listenPort = dynamoDBSignInPort
        let saved = SavedConnection(dynamoDB: DynamoDBProfile(name: "Self-Test DynamoDB Identity Center", deployment: .aws, region: SampleDynamoDB.region,
                                                              aws: AWSConnectionSettings(keys: .identityCenter(center))))
        let editor = dynamoDBEditor(app: app, draft: DynamoDBConnectionDraft(saved: saved))

        // The first sign-in: the browser, then the account's roles.
        editor.test()
        let opened = await waitFor(10) { !(DynamoDBSignInPrompter.selfTestOpened ?? []).isEmpty }
        let address = DynamoDBSignInPrompter.selfTestOpened?.first
        let answered = await answerDynamoDBBrowser(address, code: "pugshop-code")
        let done = await waitFor(15) { !editor.isTesting }
        let query = address.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        let offered = DynamoDBSignInPrompter.selfTestOfferedAccountRoles.first?.map(\.roleName) ?? []
        let kept = DynamoDBSignInPrompter.selfTestKept ?? []
        let waits = DynamoDBSignInPrompter.selfTestWaits
        check("editors: dynamodb sign-in: Test Connection signs in to IAM Identity Center in the browser, comes back to this Mac, offers the account’s roles and takes the one chosen",
              opened && answered && done && editor.testFailure == nil && address?.host == "oidc.us-west-2.amazonaws.com"
                  && query.contains { $0.name == "redirect_uri" && $0.value == "http://127.0.0.1:\(dynamoDBSignInPort)" }
                  && offered.sorted() == ["PugShopAdmin", "PugShopReader"]
                  && SampleDynamoDB.signIns == ["RegisterClient", "CreateToken authorization_code", "ListAccounts", "ListAccountRoles", "GetRoleCredentials PugShopReader"]
                  && editor.testResult?.keys.contains("PugShopReader") == true && waits.count >= 2 && waits.last == .some(nil),
              "\(editor.testFailure ?? "") \(SampleDynamoDB.signIns) \(offered) \(editor.testResult?.keys ?? "")")
        let grant = kept.first.flatMap { $0.hasPrefix("oauthRefreshToken=") ? String($0.dropFirst("oauthRefreshToken=".count)) : nil }
        check("editors: dynamodb sign-in: the refresh token IAM Identity Center gives is kept for the connection, with its registration",
              kept.count == 1 && grant?.contains("pugshop-refresh") == true && grant?.contains("pugshop-client") == true, kept.joined(separator: " | "))

        // A second test in this run signs in from what's kept, asking nothing.
        SampleDynamoDB.forgetSignIns()
        DynamoDBSignInPrompter.selfTestOpened = []
        editor.test()
        let again = await waitFor(10) { !editor.isTesting }
        check("editors: dynamodb sign-in: a second Test Connection in this run uses the keys it got, asking nothing and opening no browser",
              again && editor.testFailure == nil && SampleDynamoDB.signIns.isEmpty && DynamoDBSignInPrompter.selfTestOpened == [],
              "\(editor.testFailure ?? "") \(SampleDynamoDB.signIns)")
        editor.close()

        // In a new run (what this one kept forgotten), the kept refresh token signs in without the browser.
        DynamoDBSignIn.forgetSignIns(of: saved.id)
        SampleDynamoDB.forgetSignIns()
        DynamoDBSignInPrompter.selfTestOpened = []
        var draft = DynamoDBConnectionDraft(saved: saved)
        draft.keptTokens = ConnectionSecrets(oauthRefreshToken: grant)
        let refreshing = dynamoDBEditor(app: app, draft: draft)
        refreshing.test()
        let refreshed = await waitFor(10) { !refreshing.isTesting }
        check("editors: dynamodb sign-in: a kept refresh token signs in to IAM Identity Center again without the browser",
              refreshed && refreshing.testFailure == nil && DynamoDBSignInPrompter.selfTestOpened == []
                  && SampleDynamoDB.signIns.first == "CreateToken refresh_token" && SampleDynamoDB.signIns.last == "GetRoleCredentials PugShopReader",
              "\(refreshing.testFailure ?? "") \(SampleDynamoDB.signIns)")

        // Cancel on the role's choice stops the test.
        DynamoDBSignIn.forgetSignIns(of: saved.id)
        DynamoDBSignInPrompter.selfTestAccountRole = { _ in nil }
        refreshing.test()
        let cancelled = await waitFor(10) { !refreshing.isTesting }
        check("editors: dynamodb sign-in: Cancel on the choice of account and role stops Test Connection",
              cancelled && refreshing.testFailure == "Stopped." && refreshing.testResult == nil, refreshing.testFailure ?? "")
        refreshing.close()
        DynamoDBSignIn.forgetSignIns(of: saved.id)
    }

    /// Plays the browser for an authorization address: comes back to its redirect address on this Mac with `code` and
    /// its state, as the identity provider would send the browser. True when PuggleDB's listener answered.
    private static func answerDynamoDBBrowser(_ address: URL?, code: String) async -> Bool {
        guard let address, let items = URLComponents(url: address, resolvingAgainstBaseURL: false)?.queryItems,
              let redirect = items.first(where: { $0.name == "redirect_uri" })?.value, var back = URLComponents(string: redirect) else { return false }
        back.queryItems = [URLQueryItem(name: "code", value: code), URLQueryItem(name: "state", value: items.first { $0.name == "state" }?.value)]
        guard let url = back.url else { return false }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        guard let (_, response) = try? await session.data(from: url) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}
#endif
