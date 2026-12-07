import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Snowflake profiles")
struct SnowflakeProfileTests {
    @Test("Account identifiers: orgname-accountname and account locators give their host and the account name sign-ins send: catches a region or privatelink part sent as the account, or an underscore in a host")
    func accountIdentifiers() throws {
        let org = try #require(SnowflakeAccountIdentifier("MyOrg-My_Account"))
        #expect(org.identifier == "myorg-my_account" && org.organization == "myorg" && !org.isAccountLocator)
        #expect(org.accountName == "MYORG-MY_ACCOUNT" && org.host == "myorg-my-account.snowflakecomputing.com")
        // A hyphen where the account name has an underscore, as URLs write it, names the same account.
        #expect(SnowflakeAccountIdentifier("myorg-my-account")?.accountName == "MYORG-MY_ACCOUNT")

        let locator = try #require(SnowflakeAccountIdentifier(" xy12345.us-east-2.aws "))
        #expect(locator.isAccountLocator && locator.accountName == "XY12345" && locator.suffix == "us-east-2.aws")
        #expect(locator.host == "xy12345.us-east-2.aws.snowflakecomputing.com")
        #expect(SnowflakeAccountIdentifier("xy12345")?.host == "xy12345.snowflakecomputing.com")

        let link = try #require(SnowflakeAccountIdentifier("myorg-myaccount.privatelink"))
        #expect(link.accountName == "MYORG-MYACCOUNT" && link.host == "myorg-myaccount.privatelink.snowflakecomputing.com")

        // Pasted hosts and URLs.
        #expect(SnowflakeAccountIdentifier("https://xy12345.us-east-2.aws.snowflakecomputing.com/console#/")?.identifier == "xy12345.us-east-2.aws")
        #expect(SnowflakeAccountIdentifier(host: "MYORG-MYACCOUNT.snowflakecomputing.com")?.accountName == "MYORG-MYACCOUNT")
        let china = try #require(SnowflakeAccountIdentifier(host: "xy12345.cn-north-1.snowflakecomputing.cn"))
        #expect(china.host == "xy12345.cn-north-1.snowflakecomputing.cn" && china.accountName == "XY12345")
        #expect(SnowflakeAccountIdentifier(host: "db.example.com") == nil)

        for bad in ["", "  ", "my org", "-myaccount", "myorg-", "xy12345..aws", "xy12345.", "acct!"] {
            #expect(SnowflakeAccountIdentifier(bad) == nil, "\(bad)")
        }
    }

    @Test("A profile reaches its account's host over HTTPS, or its own host; plain HTTP only names a host on this Mac: catches the port or scheme lost from a stand-in's address")
    func reaching() {
        var profile = SnowflakeProfile(account: "myorg-myaccount", user: "pug", database: "SALES")
        #expect(profile.effectiveHost == "myorg-myaccount.snowflakecomputing.com")
        #expect(profile.baseURL?.absoluteString == "https://myorg-myaccount.snowflakecomputing.com")
        #expect(profile.serverDescription == "myorg-myaccount.snowflakecomputing.com")
        #expect(profile.suggestedName == "myorg-myaccount/SALES" && profile.accountName == "MYORG-MYACCOUNT")

        profile.host = "127.0.0.1"
        profile.port = 16461
        profile.usesTLS = false
        #expect(profile.baseURL?.absoluteString == "http://127.0.0.1:16461" && profile.isLoopbackHost)
        #expect(profile.serverDescription == "127.0.0.1:16461")
        #expect(SnowflakeProfile.isLoopback("localhost") && SnowflakeProfile.isLoopback("[::1]") && !SnowflakeProfile.isLoopback("10.0.0.1"))

        let empty = SnowflakeProfile()
        #expect(empty.suggestedName == "Snowflake" && empty.baseURL == nil && empty.serverDescription.isEmpty)
    }

    @Test("Profiles round-trip through the library's coding, every sign-in included, and an old entry missing fields decodes with defaults: catches a sign-in's settings lost on save")
    func coding() throws {
        let sign: [SnowflakeAuthentication] = [
            .password, .passwordWithMFA(.passcode), .passwordWithMFA(.push), .keyPair(keyFileName: "rsa_key.p8"), .keyPair(keyFileName: nil),
            .programmaticAccessToken, .browserSSO,
            .oauth(SnowflakeOAuthSettings(provider: .external, clientID: "c", authorizationURL: "https://idp/authorize", tokenURL: "https://idp/token",
                                          scope: "session:role-any", redirectURI: "http://127.0.0.1:8001")),
            .oauthAccessToken,
        ]
        for authentication in sign {
            let profile = SnowflakeProfile(name: "Prod", color: .red, account: "xy12345.us-east-2.aws", user: "PUG", authentication: authentication,
                                           role: "ANALYST", warehouse: "WH", database: "SALES", schema: "PUBLIC", transport: .ssh,
                                           ssh: SSHSettings(host: "bastion"), proxy: ProxySettings(kind: .httpConnect, host: "proxy", port: 3128),
                                           queryTag: "puggledb", loginTimeoutSeconds: 30, keepsSessionAlive: false, isReadOnly: true)
            let saved = SavedConnection(snowflake: profile)
            #expect(saved.kind == .snowflake && saved.snowflake == profile && saved.isReadOnly)
            let data = try JSONEncoder().encode(profile)
            #expect(try JSONDecoder().decode(SnowflakeProfile.self, from: data) == profile)
        }

        let id = UUID()
        let old = try JSONDecoder().decode(SnowflakeProfile.self, from: Data(#"{"id": "\#(id.uuidString)", "account": "myorg-myaccount"}"#.utf8))
        #expect(old.account == "myorg-myaccount" && old.port == 443 && old.usesTLS && old.authentication == .password && old.keepsSessionAlive)
        #expect(old.loginTimeoutSeconds == SnowflakeProfile.defaultLoginTimeoutSeconds && old.transport == .direct)
    }

    @Test("Duplicating keeps the settings under a new ID, named “… copy”, never connected")
    func duplicate() {
        let profile = SnowflakeProfile(name: "Prod", account: "myorg-myaccount", lastConnectedAt: Date())
        let copy = SavedConnection(snowflake: profile).duplicate(id: SnowflakeProfile.ID(UUID())).snowflake
        #expect(copy?.name == "Prod copy" && copy?.id != profile.id && copy?.lastConnectedAt == nil && copy?.account == profile.account)
    }

    @Test("The secrets a key pair, a programmatic access token and the kept tokens use are keychain secrets of their own, never printed: catches a key lost on save or shown in a log")
    func secrets() {
        var secrets = ConnectionSecrets(password: "pw")
        secrets[.privateKey] = Data("-----BEGIN PRIVATE KEY-----".utf8)
        secrets[.privateKeyPassphrase] = Data("zebra-pass".utf8)
        secrets[.programmaticAccessToken] = Data("zebra-pat".utf8)
        secrets[.mfaToken] = Data("zebra-mfa".utf8)
        secrets[.idToken] = Data("zebra-id".utf8)
        secrets[.oauthRefreshToken] = Data("zebra-refresh".utf8)
        #expect(secrets.privateKeyPassphrase == "zebra-pass" && secrets.programmaticAccessToken == "zebra-pat" && secrets.mfaToken == "zebra-mfa")
        #expect(secrets.idToken == "zebra-id" && secrets.oauthRefreshToken == "zebra-refresh" && secrets.password == "pw")
        let printed = String(describing: secrets)
        #expect(!printed.contains("zebra") && !printed.contains("BEGIN") && printed.contains("programmaticAccessToken: ****"))
        #expect(Array(SecretKind.allCases.map(\.rawValue).suffix(6)) == [
            "privateKey", "privateKeyPassphrase", "programmaticAccessToken", "mfaToken", "idToken", "oauthRefreshToken",
        ])
    }

    @Test("Saved queries keep Snowflake's SQL under its own kind")
    func savedQueries() throws {
        let body = QueryBody.snowflake("SELECT 1")
        #expect(body.kind == .snowflake && body.kind.displayName == "Snowflake Query" && body.text == "SELECT 1")
        #expect(try JSONDecoder().decode(QueryBody.self, from: try JSONEncoder().encode(body)) == body)
    }
}
