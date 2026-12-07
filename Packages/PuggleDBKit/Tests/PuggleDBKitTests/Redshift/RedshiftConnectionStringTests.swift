import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift connection strings")
struct RedshiftConnectionStringTests {
    static let cluster = "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com"
    static let workgroup = "default-workgroup.123456789012.us-east-1.redshift-serverless.amazonaws.com"

    @Test("The AWS console's JDBC URL, ODBC URL and endpoint read as the cluster")
    func console() throws {
        let jdbc = try RedshiftConnectionString.parse("jdbc:redshift://\(Self.cluster):5439/dev")
        #expect(jdbc.profile.host == Self.cluster)
        #expect(jdbc.profile.port == 5439)
        #expect(jdbc.profile.database == "dev")
        #expect(jdbc.profile.deployment == .provisioned)
        #expect(jdbc.profile.authentication == .password)
        #expect(jdbc.profile.sslMode == .verifyFull)
        #expect(jdbc.profile.effectiveClusterIdentifier == "examplecluster")
        #expect(jdbc.profile.effectiveRegion == "us-west-2")
        #expect(jdbc.password == nil)

        let odbc = try RedshiftConnectionString.parse(
            "Driver={Amazon Redshift (x64)}; Server=\(Self.cluster); Database=dev; UID=awsuser; PWD=insert_your_master_user_password_here; Port=5439")
        #expect(odbc.profile.host == Self.cluster)
        #expect(odbc.profile.user == "awsuser")
        #expect(odbc.profile.database == "dev")
        #expect(odbc.password == nil)
        #expect(odbc.profile.extraParameters.isEmpty)

        let endpoint = try RedshiftConnectionString.parse("\(Self.workgroup):5439/dev").profile
        #expect(endpoint.host == Self.workgroup)
        #expect(endpoint.deployment == .serverless)
        #expect(endpoint.effectiveWorkgroupName == "default-workgroup")
        #expect(endpoint.effectiveAccountID == "123456789012")
        let china = try RedshiftConnectionString.parse("examplecluster.abc123xyz789.cn-north-1.redshift.amazonaws.com.cn").profile
        #expect(china.effectiveRegion == "cn-north-1")
        #expect(china.database == RedshiftProfile.defaultDatabase)
    }

    @Test("JDBC properties after ; or ?, and the session's settings")
    func jdbcProperties() throws {
        let (profile, password) = try RedshiftConnectionString.parse(
            "jdbc:redshift://\(Self.cluster):5440/sales;UID=jsmith@example.com;PWD=p%40ss;ApplicationName=Reports;QueryGroup=etl;loginTimeout=12;tcpKeepAlive=false;readOnly=true;sslmode=verify-ca")
        #expect(profile.port == 5440)
        #expect(profile.database == "sales")
        #expect(profile.user == "jsmith@example.com")
        #expect(password == "p@ss")
        #expect(profile.applicationName == "Reports")
        #expect(profile.queryGroup == "etl")
        #expect(profile.loginTimeoutSeconds == 12)
        #expect(!profile.usesKeepalives)
        #expect(profile.isReadOnly)
        #expect(profile.sslMode == .verifyCA)

        let kept = try RedshiftConnectionString.parse("jdbc:redshift://\(Self.cluster)/dev?LogLevel=6&currentSchema=sales&DbUser=analyst").profile
        #expect(kept.authentication == .password)
        #expect(kept.extraParameters == ["loglevel": "6", "currentschema": "sales", "dbuser": "analyst"])
    }

    @Test("jdbc:redshift:iam:// signs in with IAM, by an endpoint or a cluster and its region")
    func iam() throws {
        let byCluster = try RedshiftConnectionString.parse(
            "jdbc:redshift:iam://examplecluster:us-west-2/dev?DbUser=analyst&AutoCreate=true&DbGroups=analysts,%20readers&IAMDuration=1800&Profile=work")
        #expect(byCluster.profile.host.isEmpty)
        #expect(byCluster.profile.clusterIdentifier == "examplecluster")
        #expect(byCluster.profile.region == "us-west-2")
        #expect(byCluster.profile.authentication == .iam(RedshiftIAMSettings(databaseUser: "analyst", autoCreate: true,
                                                                               databaseGroups: ["analysts", "readers"], durationSeconds: 1800)))
        #expect(byCluster.profile.aws == RedshiftAWSSettings(credentials: .profile(name: "work")))
        #expect(byCluster.profile.extraParameters.isEmpty)

        let serverless = try RedshiftConnectionString.parse("jdbc:redshift:iam://\(Self.workgroup):5439/dev;AccessKeyID=AKIAEXAMPLE;groupFederation=true")
        #expect(serverless.profile.deployment == .serverless)
        #expect(serverless.profile.authentication == .iam(RedshiftIAMSettings(usesIAMIdentity: true)))
        #expect(serverless.profile.aws == RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIAEXAMPLE")))
        #expect(try RedshiftConnectionString.parse("Server=\(Self.cluster);IAM=1;DbUser=etl").profile.authentication
            == .iam(RedshiftIAMSettings(databaseUser: "etl")))
    }

    @Test("Single sign-on and identity-provider tokens come from plugin_name, with their settings")
    func plugins() throws {
        let saml = try RedshiftConnectionString.parse(
            "jdbc:redshift:iam://\(Self.cluster):5439/dev;plugin_name=com.amazon.redshift.plugin.BrowserSamlCredentialsProvider;login_url=https://idp.example.com/app/redshift/sso/saml;listen_port=7891;idp_response_timeout=60;DbUser=jsmith@example.com;DbGroups=analysts;preferred_role=arn:aws:iam::123456789012:role/Analyst;AutoCreate=false")
        #expect(saml.profile.user == "jsmith@example.com")
        #expect(saml.profile.authentication == .browserSSO(RedshiftSSOSettings(
            kind: .saml, loginURL: "https://idp.example.com/app/redshift/sso/saml", preferredRole: "arn:aws:iam::123456789012:role/Analyst",
            dbGroups: ["analysts"], autoCreate: false, listenPort: 7891, responseTimeoutSeconds: 60)))
        #expect(saml.profile.extraParameters.isEmpty)

        let identityCenter = try RedshiftConnectionString.parse(
            "jdbc:redshift://\(Self.cluster):5439/dev?plugin_name=BrowserIdcAuthPlugin&issuer_url=https://identitycenter.amazonaws.com/ssoins-1234&idc_region=us-east-1&idc_client_display_name=Reports&identity_namespace=corp")
        #expect(identityCenter.profile.authentication == .browserSSO(RedshiftSSOSettings(
            kind: .identityCenter, issuerURL: "https://identitycenter.amazonaws.com/ssoins-1234", region: "us-east-1", identityNamespace: "corp",
            clientDisplayName: "Reports")))

        let entra = try RedshiftConnectionString.parse(
            "jdbc:redshift://\(Self.cluster):5439/dev;plugin_name=com.amazon.redshift.plugin.BrowserAzureOAuth2CredentialsProvider;idp_tenant=tenant-1;client_id=client-1;scope=api://client-1/jdbc_login_scope;provider_name=entra")
        #expect(entra.profile.authentication == .identityProviderToken(RedshiftTokenSettings(
            source: .browser, providerName: "entra", tenantID: "tenant-1", clientID: "client-1", scope: "api://client-1/jdbc_login_scope")))

        let pasted = try RedshiftConnectionString.parse(
            "jdbc:redshift://\(Self.cluster):5439/dev;plugin_name=com.amazon.redshift.plugin.IdpTokenAuthPlugin;token_type=EXT_JWT;identity_namespace=corp")
        #expect(pasted.profile.authentication == .identityProviderToken(RedshiftTokenSettings(
            source: .pasted, pastedKind: .identityCenterJWT, identityNamespace: "corp")))
        let jwt = try RedshiftConnectionString.parse("jdbc:redshift://\(Self.cluster)/dev;plugin_name=BasicJwtCredentialsProvider;provider_name=entra")
        #expect(jwt.profile.authentication == .identityProviderToken(RedshiftTokenSettings(source: .pasted, providerName: "entra")))

        #expect(throws: ConnectionStringError.invalidOptionValue(
            key: "plugin_name", value: "com.example.OtherProvider",
            expected: "BrowserSamlCredentialsProvider, BrowserIdcAuthPlugin, BrowserAzureOAuth2CredentialsProvider, IdpTokenAuthPlugin or BasicJwtCredentialsProvider")) {
            try RedshiftConnectionString.parse("jdbc:redshift://\(Self.cluster)/dev;plugin_name=com.example.OtherProvider")
        }
    }

    @Test("Secrets other than the password are turned down")
    func secrets() {
        for (key, text) in [
            ("SecretAccessKey", "jdbc:redshift:iam://\(Self.cluster)/dev;AccessKeyID=AKIAEXAMPLE;SecretAccessKey=abc"),
            ("SessionToken", "jdbc:redshift:iam://\(Self.cluster)/dev?SessionToken=abc"),
            ("client_secret", "jdbc:redshift://\(Self.cluster)/dev?plugin_name=BrowserAzureOAuth2CredentialsProvider&client_secret=abc"),
            ("token", "jdbc:redshift://\(Self.cluster)/dev?plugin_name=IdpTokenAuthPlugin&token=eyJ"),
            ("ProxyPwd", "Server=\(Self.cluster);ProxyPwd=abc"),
        ] {
            #expect(throws: ConnectionStringError.unsupportedSecretOption(key)) { try RedshiftConnectionString.parse(text) }
        }
    }

    @Test("ODBC braces, the first setting of a name, and any host")
    func odbc() throws {
        let (profile, password) = try RedshiftConnectionString.parse("Server=analytics.example.com;Port=5440;Database=sales;UID=bob;PWD={p;w}}d};UID=other")
        #expect(profile.host == "analytics.example.com")
        #expect(profile.port == 5440)
        #expect(profile.user == "bob")
        #expect(password == "p;w}d")
        #expect(profile.deployment == .provisioned)
        #expect(try RedshiftConnectionString.parse("Server=reports.example.com;IsServerless=1;serverless_work_group=reports").profile.deployment == .serverless)
        #expect(try RedshiftConnectionString.parse("Server=10.0.0.5;Database=dev;KeepAlive=0;KeepAliveTime=30").profile.keepaliveIdleSeconds == 30)
        #expect(throws: ConnectionStringError.unterminatedRedshiftBrace("Driver")) {
            try RedshiftConnectionString.parse("Driver={Amazon Redshift (x64);Server=\(Self.cluster)")
        }
    }

    @Test("postgresql:// URIs and key=value settings read with any host")
    func postgresForms() throws {
        let (uri, password) = try RedshiftConnectionString.parse("postgresql://bob:s3cret@127.0.0.1:15439/dev?sslmode=disable&application_name=Stand-in")
        #expect(uri.host == "127.0.0.1")
        #expect(uri.port == 15439)
        #expect(uri.user == "bob")
        #expect(password == "s3cret")
        #expect(uri.sslMode == .disable)
        #expect(uri.applicationName == "Stand-in")

        let keywords = try RedshiftConnectionString.parse("host=\(Self.cluster) port=5439 dbname=sales user=awsuser password='a b'")
        #expect(keywords.profile.host == Self.cluster)
        #expect(keywords.profile.database == "sales")
        #expect(keywords.password == "a b")
    }

    @Test("TLS: sslmode wins, ssl=false turns it off, and IAM falls back to prefer")
    func tls() throws {
        #expect(try RedshiftConnectionString.parse("jdbc:redshift://\(Self.cluster)/dev").profile.sslMode == .verifyFull)
        #expect(try RedshiftConnectionString.parse("jdbc:redshift://\(Self.cluster)/dev?ssl=false").profile.sslMode == .disable)
        #expect(try RedshiftConnectionString.parse("jdbc:redshift:iam://\(Self.cluster)/dev?ssl=false").profile.sslMode == .prefer)
        #expect(try RedshiftConnectionString.parse("jdbc:redshift://\(Self.cluster)/dev?sslmode=require&ssl=false").profile.sslMode == .require)
        #expect(try RedshiftConnectionString.parse("jdbc:redshift://\(Self.cluster)/dev?ssl").profile.sslMode == .verifyFull)
        #expect(throws: ConnectionStringError.invalidOptionValue(key: "sslmode", value: "bogus",
                                                                 expected: "verify-full, verify-ca, require, prefer, allow or disable")) {
            try RedshiftConnectionString.parse("redshift://\(Self.cluster)/dev?sslmode=bogus")
        }
    }

    @Test("Strings that aren't Redshift's, or can't be read, say why")
    func errors() {
        #expect(throws: ConnectionStringError.emptyRedshift) { try RedshiftConnectionString.parse("  ") }
        #expect(throws: ConnectionStringError.notRedshift) { try RedshiftConnectionString.parse("mysql://db.example.com/shop") }
        #expect(throws: ConnectionStringError.notRedshift) { try RedshiftConnectionString.parse("hello world") }
        #expect(throws: ConnectionStringError.invalidPort(Self.cluster)) { try RedshiftConnectionString.parse("jdbc:redshift://\(Self.cluster):99999/dev") }
        #expect(throws: ConnectionStringError.missingRedshiftEndpoint) { try RedshiftConnectionString.parse("redshift:///dev") }
        #expect(throws: ConnectionStringError.unescapedUserInfo) { try RedshiftConnectionString.parse("redshift://bob:pa/ss@\(Self.cluster)/dev") }
        #expect(throws: ConnectionStringError.unsupportedRedshiftSetting(key: "DSN", reason: "PuggleDB doesn’t read ODBC data sources. Paste the data source’s settings instead.")) {
            try RedshiftConnectionString.parse("DSN=Reports;UID=bob")
        }
        #expect(throws: ConnectionStringError.unsupportedRedshiftSetting(key: "A list of hosts", reason: "an Amazon Redshift connection reaches one endpoint.")) {
            try RedshiftConnectionString.parse("postgresql://a.example.com,b.example.com/dev")
        }
        #expect(throws: ConnectionStringError.invalidOptionValue(key: "Region", value: "Oregon", expected: "an AWS Region’s code, like us-west-2")) {
            try RedshiftConnectionString.parse("Server=\(Self.cluster);Region=Oregon")
        }
        #expect(ConnectionStringError.notRedshift.errorDescription?.contains("jdbc:redshift://") == true)
        #expect(ConnectionStringError.unterminatedRedshiftBrace("PWD").errorDescription == "The value of PWD opens a brace ({) that never closes.")
    }

    @Test("Pasted text is Redshift's by its scheme, its driver, its settings or its host")
    func looksLike() {
        for text in [
            "jdbc:redshift://\(Self.cluster):5439/dev", "jdbc:redshift:iam://examplecluster:us-west-2/dev", "redshift://awsuser@host/dev",
            "postgresql://awsuser@\(Self.cluster):5439/dev", "Driver={Amazon Redshift (x64)}; Server=db.example.com; Database=dev",
            "Server=\(Self.workgroup);Database=dev", "Server=db.example.com;ClusterID=examplecluster", "\(Self.cluster):5439/dev",
            "host=\(Self.cluster) port=5439 dbname=dev",
        ] {
            #expect(RedshiftConnectionString.looksLikeConnectionString(text), "\(text)")
        }
        for text in [
            "", "postgresql://localhost:5432/shop", "Server=db.example.com;Database=shop", "mysql://db.example.com/shop", "localhost:5432",
            "myorg-myaccount.snowflakecomputing.com", "Server=db;Port=3306;Database=shop;Uid=admin", "host=localhost dbname=shop",
        ] {
            #expect(!RedshiftConnectionString.looksLikeConnectionString(text), "\(text)")
        }
    }

    @Test("redshift:// links carry every setting but secrets, and read back the same")
    func links() throws {
        var profile = RedshiftProfile(host: Self.cluster, database: "sales", user: "awsuser")
        profile.sslMode = .verifyCA
        profile.queryGroup = "etl"
        profile.statementTimeoutSeconds = 300
        profile.loginTimeoutSeconds = 10
        profile.isReadOnly = true
        #expect(RedshiftConnectionString.format(profile)
            == "redshift://awsuser@\(Self.cluster)/sales?sslmode=verify-ca&query_group=etl&statement_timeout=300s&login_timeout=10&read_only=true")
        #expect(RedshiftConnectionString.format(RedshiftProfile(host: "::1", port: 15439)) == "redshift://[::1]:15439/dev")

        let sso = RedshiftSSOSettings(kind: .oidc, issuerURL: "https://login.example.com", clientID: "client-1", scope: "openid email",
                                      roleARN: "arn:aws:iam::123456789012:role/Analyst", dbGroups: ["analysts"], autoCreate: true, durationSeconds: 1200)
        let methods: [RedshiftAuthentication] = [
            .password,
            .secretsManager(RedshiftSecretsManagerSettings(secretID: "arn:aws:secretsmanager:us-west-2:123456789012:secret:reports")),
            .iam(RedshiftIAMSettings(databaseUser: "analyst", autoCreate: true, databaseGroups: ["a", "b"], durationSeconds: 3600, usesIAMIdentity: true)),
            .browserSSO(sso),
            .browserSSO(RedshiftSSOSettings(kind: .saml, loginURL: "https://idp.example.com/sso?app=1&x=2", preferredRole: "Analyst", listenPort: 7891)),
            .browserSSO(RedshiftSSOSettings(kind: .identityCenter, issuerURL: "https://identitycenter.amazonaws.com/ssoins-1", region: "us-east-1",
                                            identityNamespace: "corp", clientDisplayName: "Reports", responseTimeoutSeconds: 30)),
            .identityProviderToken(RedshiftTokenSettings(source: .browser, providerName: "entra", tenantID: "t", clientID: "c", scope: "api://c/s",
                                                         authority: "https://login.microsoftonline.us")),
            .identityProviderToken(RedshiftTokenSettings(source: .pasted, pastedKind: .identityCenterAccessToken, identityNamespace: "corp")),
            .identityProviderToken(RedshiftTokenSettings(source: .pasted, providerName: "entra")),
        ]
        for authentication in methods {
            var original = RedshiftProfile(host: "reports.example.com", port: 5440, database: "sales", user: "jsmith@example.com", workgroupName: "reports",
                                           region: "us-east-2", accountID: "123456789012", authentication: authentication, sslMode: .require)
            original.applicationName = "Reports & more"
            original.keepaliveIdleSeconds = 45
            original.usesKeepalives = false
            original.aws = RedshiftAWSSettings(credentials: .profile(name: "work"))
            original.extraParameters = ["currentschema": "sales"]
            let link = RedshiftConnectionString.format(original)
            #expect(!link.contains("@example.com"), "\(link)")
            var read = try RedshiftConnectionString.parse(link).profile
            read.id = original.id
            #expect(read == original, "\(link)")
        }
    }
}
