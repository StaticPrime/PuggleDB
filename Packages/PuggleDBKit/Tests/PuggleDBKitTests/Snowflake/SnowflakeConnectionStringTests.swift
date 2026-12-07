import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Snowflake connection strings")
struct SnowflakeConnectionStringTests {
    @Test("snowflake:// links name the account, the user, the database and schema, and the warehouse and role")
    func links() throws {
        let (profile, password) = try SnowflakeConnectionString.parse(
            "snowflake://jsmith:p%40ss@MyOrg-MyAccount/SALES/Q%201?warehouse=COMPUTE_WH&role=ANALYST&query_tag=puggle")
        #expect(profile.account == "myorg-myaccount")
        #expect(profile.host.isEmpty)
        #expect(profile.user == "jsmith")
        #expect(password == "p@ss")
        #expect(profile.database == "SALES")
        #expect(profile.schema == "Q 1")
        #expect(profile.warehouse == "COMPUTE_WH")
        #expect(profile.role == "ANALYST")
        #expect(profile.queryTag == "puggle")
        #expect(profile.authentication == .password)
        #expect(profile.effectiveHost == "myorg-myaccount.snowflakecomputing.com")

        let locator = try SnowflakeConnectionString.parse("snowflake://jsmith@xy12345.us-east-2.aws/SALES").profile
        #expect(locator.account == "xy12345.us-east-2.aws")
        let host = try SnowflakeConnectionString.parse("snowflake://jsmith@myorg-myaccount.snowflakecomputing.com:443").profile
        #expect(host.account == "myorg-myaccount")
        #expect(host.port == 443)
    }

    @Test("JDBC strings and pasted URLs read as the account")
    func jdbcAndURLs() throws {
        let jdbc = try SnowflakeConnectionString.parse(
            "jdbc:snowflake://myorg-myaccount.snowflakecomputing.com/?user=jsmith&db=SALES&schema=PUBLIC&warehouse=WH&authenticator=snowflake_jwt&private_key_file=/Users/j/rsa_key.p8")
        #expect(jdbc.profile.account == "myorg-myaccount")
        #expect(jdbc.profile.user == "jsmith")
        #expect(jdbc.profile.database == "SALES")
        #expect(jdbc.profile.schema == "PUBLIC")
        #expect(jdbc.profile.authentication == .keyPair(keyFileName: "rsa_key.p8"))
        #expect(jdbc.password == nil)

        #expect(try SnowflakeConnectionString.parse("https://xy12345.eu-central-1.snowflakecomputing.com/console#/").profile.account == "xy12345.eu-central-1")
        #expect(try SnowflakeConnectionString.parse("https://app.snowflake.com/myorg/myaccount/#/data").profile.account == "myorg-myaccount")
        #expect(try SnowflakeConnectionString.parse("https://app.snowflake.com/us-east-2.aws/xy12345/").profile.account == "xy12345.us-east-2.aws")
        #expect(try SnowflakeConnectionString.parse("myorg-myaccount.snowflakecomputing.com").profile.account == "myorg-myaccount")
    }

    @Test("A stand-in on this Mac keeps its host, port and plain HTTP")
    func standIn() throws {
        let profile = try SnowflakeConnectionString.parse("snowflake://puggle@puggle?host=127.0.0.1&port=16461&protocol=http").profile
        #expect(profile.account == "puggle")
        #expect(profile.host == "127.0.0.1")
        #expect(profile.port == 16461)
        #expect(!profile.usesTLS)
        #expect(profile.baseURL?.absoluteString == "http://127.0.0.1:16461")
        #expect(SnowflakeConnectionString.format(profile) == "snowflake://puggle@puggle?host=127.0.0.1&port=16461&protocol=http")
    }

    @Test("Sign-ins come from authenticator, and secrets are turned down")
    func signIns() throws {
        func authentication(_ value: String) throws -> SnowflakeAuthentication {
            try SnowflakeConnectionString.parse("snowflake://jsmith@myorg-myaccount?authenticator=" + value).profile.authentication
        }
        #expect(try authentication("username_password_mfa") == .passwordWithMFA(.push))
        #expect(try authentication("PROGRAMMATIC_ACCESS_TOKEN") == .programmaticAccessToken)
        #expect(try authentication("externalbrowser") == .browserSSO)
        #expect(try authentication("oauth") == .oauthAccessToken)
        #expect(try authentication("oauth_authorization_code") == .oauth(SnowflakeOAuthSettings()))
        #expect(throws: ConnectionStringError.self) { try authentication("https://example.com/sso") }
        for secret in ["token=abc", "private_key_file_pwd=x", "passcode=123456", "oauthClientSecret=s"] {
            #expect(throws: ConnectionStringError.self) { try SnowflakeConnectionString.parse("snowflake://jsmith@myorg-myaccount?" + secret) }
        }
        #expect(try SnowflakeConnectionString.parse("snowflake://jsmith@myorg-myaccount?password=x%26y").password == "x&y")
        #expect(try SnowflakeConnectionString.parse("snowflake://jsmith@myorg-myaccount?tracing=all").profile.account == "myorg-myaccount")
    }

    @Test("Strings that aren't Snowflake's say what one looks like")
    func refusals() {
        #expect(throws: ConnectionStringError.emptySnowflake) { try SnowflakeConnectionString.parse("  ") }
        #expect(throws: ConnectionStringError.notSnowflake) { try SnowflakeConnectionString.parse("mysql://db.example.com") }
        #expect(throws: ConnectionStringError.invalidSnowflakeAccount("")) { try SnowflakeConnectionString.parse("snowflake://jsmith@/SALES") }
        #expect(throws: ConnectionStringError.self) { try SnowflakeConnectionString.parse("snowflake://myorg-myaccount?port=99999") }
        #expect(SnowflakeConnectionString.looksLikeConnectionString("jdbc:snowflake://myorg-myaccount.snowflakecomputing.com/"))
        #expect(SnowflakeConnectionString.looksLikeConnectionString("https://app.snowflake.com/myorg/myaccount"))
        #expect(!SnowflakeConnectionString.looksLikeConnectionString("postgres://db.example.com"))
        #expect(!SnowflakeConnectionString.looksLikeConnectionString("https://example.com"))
    }

    @Test("Profiles write as links that read back the same, without secrets")
    func roundTrip() throws {
        let profile = SnowflakeProfile(account: "myorg-myaccount", user: "j smith", authentication: .passwordWithMFA(.passcode), role: "ANALYST",
                                       warehouse: "WH", database: "SALES", schema: "PUBLIC", queryTag: "a&b", loginTimeoutSeconds: 30,
                                       keepsSessionAlive: false)
        let text = SnowflakeConnectionString.format(profile)
        #expect(text == "snowflake://j%20smith@myorg-myaccount/SALES/PUBLIC?warehouse=WH&role=ANALYST&authenticator=username_password_mfa&query_tag=a%26b&login_timeout=30&client_session_keep_alive=false")
        let read = try SnowflakeConnectionString.parse(text)
        #expect(read.password == nil)
        #expect(read.profile.account == profile.account)
        #expect(read.profile.user == profile.user)
        #expect(read.profile.database == profile.database)
        #expect(read.profile.schema == profile.schema)
        #expect(read.profile.warehouse == profile.warehouse)
        #expect(read.profile.role == profile.role)
        #expect(read.profile.queryTag == profile.queryTag)
        #expect(read.profile.loginTimeoutSeconds == 30)
        #expect(!read.profile.keepsSessionAlive)
        #expect(read.profile.authentication == .passwordWithMFA(.push))
    }
}
