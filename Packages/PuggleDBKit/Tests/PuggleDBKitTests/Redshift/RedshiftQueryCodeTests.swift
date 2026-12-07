import Foundation
import Testing
@testable import PuggleDBKit

/// Query Code for Redshift: programs that connect with the connection's settings, sign in its way with secrets read from
/// environment variables, and send the statement as each driver reads it.
@Suite("Redshift Query Code")
struct RedshiftQueryCodeTests {
    typealias Language = RedshiftQueryCode.Language
    typealias Cases = RedshiftQueryCodeCases

    static func code(_ sql: String = Cases.select, _ values: [String?] = ["10", "open"], profile: RedshiftProfile = Cases.profile(),
                     database: String = "", language: Language) -> String {
        RedshiftQueryCode.generate(sql: sql, parameters: values.map { RelationalParameter(value: $0) }, profile: profile, database: database,
                                   language: language)
    }

    /// The program for one of the cases the export writes out.
    static func code(case name: String, language: Language) -> String {
        guard let found = Cases.all.first(where: { $0.name == name }) else {
            Issue.record("no case \(name)")
            return ""
        }
        return code(found.sql, found.values, profile: found.profile, language: language)
    }

    /// The notes at the top of a program, their lines joined into one.
    static func notes(_ program: String, language: Language) -> String {
        let prefix = language == .python || language == .ruby ? "# " : "// "
        var lines = program.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if language == .php { lines.removeFirst(min(2, lines.count)) }
        return lines.prefix { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.joined(separator: " ")
    }

    /// How each language reads an environment variable.
    static func environment(_ name: String, language: Language) -> String {
        switch language {
        case .python: "os.environ[\"\(name)\"]"
        case .javascript: "process.env.\(name)"
        case .java: "System.getenv(\"\(name)\")"
        case .csharp: "Environment.GetEnvironmentVariable(\"\(name)\")"
        case .go: "os.Getenv(\"\(name)\")"
        case .ruby: "ENV[\"\(name)\"]"
        case .php: "getenv('\(name)')"
        case .rust: "std::env::var(\"\(name)\")"
        }
    }

    @Test("Eight languages: Redshift's own drivers for Python and Java, each other language's usual PostgreSQL driver")
    func languages() {
        #expect(Language.allCases.map(\.libraryName) == ["redshift_connector", "pg", "redshift-jdbc42", "Npgsql", "pgx", "pg", "pdo_pgsql", "tokio-postgres"])
        #expect(Language.allCases.map(\.fileExtension) == ["py", "js", "java", "cs", "go", "rb", "php", "rs"])
        #expect(Language.allCases.map(\.displayName) == ["Python", "JavaScript (Node.js)", "Java", "C#", "Go", "Ruby", "PHP", "Rust"])
    }

    @Test("A Python program signs in with the password from the environment, sends each parameter as text and prints the rows")
    func python() {
        #expect(Self.code(language: .python) == #"""
        # Set REDSHIFT_PASSWORD to the password before running it.

        import os

        import redshift_connector

        QUERY = """
        SELECT o.id, o.total, 'it''s 100%' AS note
        FROM sales.orders o -- the "orders" table
        WHERE o.total > %s AND o.status = %s
        """
        PARAMETERS = ("10", "open")

        with redshift_connector.connect(
            host="examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com",
            port=5439,
            database="dev",
            user="awsuser",
            password=os.environ["REDSHIFT_PASSWORD"],
            ssl=True,
            sslmode="verify-full",
        ) as connection:
            connection.autocommit = True
            cursor = connection.cursor()
            cursor.execute(QUERY, PARAMETERS)
            if cursor.description is None:
                print(f"({cursor.rowcount} rows affected)")
            else:
                columns = [column[0] for column in cursor.description]
                for row in cursor.fetchall():
                    print(dict(zip(columns, row)))

        """#)
    }

    @Test("No program holds a secret: passwords and tokens come from environment variables, AWS keys from where the AWS SDK looks")
    func secrets() {
        for language in Language.allCases {
            for item in Cases.all {
                // The connection's own access key stays in PuggleDB; the program reads AWS_ACCESS_KEY_ID.
                #expect(!Self.code(item.sql, item.values, profile: item.profile, language: language).contains("AKIAEXAMPLE"), "\(language)/\(item.name)")
            }
            let password = Self.code(case: "password", language: language)
            #expect(password.contains(Self.environment("REDSHIFT_PASSWORD", language: language)), "\(language)")
            #expect(Self.notes(password, language: language).contains("Set REDSHIFT_PASSWORD to the password before running it."), "\(language)")
            let noUser = Self.code(case: "password-no-user-allow", language: language)
            #expect(noUser.contains(Self.environment("REDSHIFT_USER", language: language)), "\(language)")
            let accessKey = Self.notes(Self.code(case: "iam-cluster-identity", language: language), language: language)
            #expect(accessKey.contains("Set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY to the connection's AWS access key"), "\(language)")
        }
        #expect(Self.code(case: "pasted-jwt", language: .python).contains("web_identity_token=os.environ[\"REDSHIFT_TOKEN\"],"))
        #expect(Self.code(case: "pasted-identity-center", language: .python).contains("token=os.environ[\"REDSHIFT_TOKEN\"],"))
        #expect(Self.code(case: "pasted-jwt", language: .java).contains("String token = System.getenv(\"REDSHIFT_TOKEN\");"))
        #expect(Self.code(case: "pasted-jwt", language: .java).contains("properties.setProperty(\"webIdentityToken\", token);"))
        #expect(Self.code(case: "pasted-identity-center", language: .java).contains("properties.setProperty(\"token\", token);"))
    }

    @Test("Redshift's own drivers sign in every way the connection can: IAM on a cluster and a workgroup, SAML, IAM Identity Center and tokens")
    func redshiftDriverSignIns() {
        let cases: [(String, python: [String], java: [String])] = [
            ("iam-cluster-user", ["iam=True,", "cluster_identifier=\"examplecluster\",", "region=\"us-west-2\",", "db_user=\"report_user\",",
                                  "auto_create=True,", "db_groups=[\"analysts\", \"ops\"],"],
             ["\"jdbc:redshift:iam://examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439/dev\"",
              "properties.setProperty(\"ClusterID\", \"examplecluster\");", "properties.setProperty(\"DbUser\", \"report_user\");",
              "properties.setProperty(\"AutoCreate\", \"true\");", "properties.setProperty(\"DbGroups\", \"analysts,ops\");"]),
            ("iam-cluster-identity", ["iam=True,", "group_federation=True,"], ["properties.setProperty(\"groupFederation\", \"true\");"]),
            ("iam-serverless-identity", ["iam=True,", "is_serverless=True,", "serverless_work_group=\"analytics\",", "region=\"us-east-1\","],
             ["properties.setProperty(\"isServerless\", \"true\");", "properties.setProperty(\"serverlessWorkGroup\", \"analytics\");"]),
            // A workgroup's database user, through the cluster API.
            ("iam-serverless-user", ["boto3.Session(profile_name=\"analytics\").client(\"redshift\", region_name=\"us-east-1\").get_cluster_credentials(",
                                     "ClusterIdentifier=\"redshift-serverless-analytics\",", "user=credentials[\"DbUser\"],",
                                     "password=credentials[\"DbPassword\"],"],
             ["properties.setProperty(\"ClusterID\", \"redshift-serverless-analytics\");", "properties.setProperty(\"Profile\", \"analytics\");"]),
            ("iam-custom-domain", ["iam=True,", "db_user=\"report_user\","], ["\"jdbc:redshift:iam://redshift.example.com:5439/dev\""]),
            ("secret-arn", ["boto3.client(\"secretsmanager\", region_name=\"eu-west-1\")",
                            "secrets.get_secret_value(SecretId=\"arn:aws:secretsmanager:eu-west-1:123456789012:secret:redshift-AbCdEf\")",
                            "user=secret[\"username\"],", "password=secret[\"password\"],"],
             [".region(Region.of(\"eu-west-1\"))", "GetSecretValueRequest.builder().secretId(", "properties.setProperty(\"user\", secret.get(\"username\").asString());"]),
            ("secret-profile", ["boto3.Session(profile_name=\"analytics\").client(\"secretsmanager\", region_name=\"us-west-2\")"],
             [".credentialsProvider(ProfileCredentialsProvider.create(\"analytics\"))"]),
            ("saml-cluster", ["credentials_provider=\"BrowserSamlCredentialsProvider\",", "login_url=\"https://idp.example.com/app/redshift/sso/saml\",",
                              "preferred_role=\"arn:aws:iam::123456789012:role/Analyst\",", "db_groups=[\"analysts\"],", "listen_port=7891,",
                              "idp_response_timeout=60,"],
             ["properties.setProperty(\"plugin_name\", \"com.amazon.redshift.plugin.BrowserSamlCredentialsProvider\");",
              "properties.setProperty(\"listen_port\", \"7891\");", "properties.setProperty(\"idp_response_timeout\", \"60\");"]),
            ("saml-serverless", ["is_serverless=True,", "serverless_work_group=\"analytics\","],
             ["properties.setProperty(\"ClusterID\", \"redshift-serverless-analytics\");"]),
            ("oidc", ["iam=True,", "group_federation=True,"], ["\"jdbc:redshift:iam://", "properties.setProperty(\"groupFederation\", \"true\");"]),
            ("identity-center", ["credentials_provider=\"BrowserIdcAuthPlugin\",",
                                 "issuer_url=\"https://identitycenter.amazonaws.com/ssoins-1234567890abcdef\",", "idc_region=\"us-east-1\",",
                                 "idc_client_display_name=\"PuggleDB\",", "identity_namespace=\"AWSIDC\","],
             ["\"jdbc:redshift://", "properties.setProperty(\"plugin_name\", \"com.amazon.redshift.plugin.BrowserIdcAuthPlugin\");"]),
            ("entra-browser", ["credentials_provider=\"BrowserAzureOAuth2CredentialsProvider\",", "idp_tenant=\"00000000-0000-0000-0000-000000000001\",",
                               "client_id=\"00000000-0000-0000-0000-000000000002\",", "scope=\"api://redshift/session:role-any\",",
                               "provider_name=\"entra\",", "idp_partition=\"us-gov\","],
             ["\"jdbc:redshift://", "properties.setProperty(\"providerName\", \"entra\");", "properties.setProperty(\"idp_partition\", \"us-gov\");"]),
            ("pasted-jwt", ["credentials_provider=\"BasicJwtCredentialsProvider\","],
             ["\"jdbc:redshift:iam://", "properties.setProperty(\"plugin_name\", \"com.amazon.redshift.plugin.BasicJwtCredentialsProvider\");"]),
            ("pasted-identity-center", ["credentials_provider=\"IdpTokenAuthPlugin\",", "token_type=\"ACCESS_TOKEN\",", "identity_namespace=\"AWSIDC\","],
             ["\"jdbc:redshift://", "properties.setProperty(\"token_type\", \"ACCESS_TOKEN\");"]),
        ]
        for (name, python, java) in cases {
            let pythonCode = Self.code(case: name, language: .python)
            for snippet in python { #expect(pythonCode.contains(snippet), "python/\(name): \(snippet)") }
            let javaCode = Self.code(case: name, language: .java)
            for snippet in java { #expect(javaCode.contains(snippet), "java/\(name): \(snippet)") }
        }
        // The native sign-ins go without IAM, and a native plugin isn't given IAM's settings.
        for name in ["entra-browser", "pasted-jwt", "pasted-identity-center", "identity-center"] {
            #expect(!Self.code(case: name, language: .python).contains("iam=True"), "\(name)")
        }
        #expect(!Self.code(case: "saml-serverless", language: .python).contains("db_user="))
        #expect(Self.notes(Self.code(case: "saml-serverless", language: .python), language: .python)
                .contains("redshift_connector signs in to a Serverless workgroup through SAML as the IAM role itself (GetCredentials)"))
    }

    @Test("A connection without a host never gets localhost: Redshift's drivers find a cluster's endpoint from its identifier through IAM, and every other program connects to a placeholder its note says to fill in")
    func noHost() {
        for name in ["iam-cluster-no-host", "iam-serverless-no-host", "secret-no-host"] {
            for language in Language.allCases {
                #expect(!Self.code(case: name, language: language).contains("localhost"), "\(language.rawValue)/\(name)")
            }
        }
        let python = Self.code(case: "iam-cluster-no-host", language: .python)
        #expect(!python.contains("    host=") && !python.contains("    port=") && python.contains("    cluster_identifier=\"examplecluster\",")
                && python.contains("    region=\"us-west-2\",") && !python.contains("<cluster-endpoint>"), "\(python)")
        let java = Self.code(case: "iam-cluster-no-host", language: .java)
        #expect(java.contains("String url = \"jdbc:redshift:iam://examplecluster:us-west-2/dev\";") && !java.contains("<cluster-endpoint>"), "\(java)")

        let clusterNote = "The connection names no host, so PuggleDB finds the endpoint of the cluster examplecluster in AWS (DescribeClusters): put that endpoint "
            + "in place of <cluster-endpoint> below."
        let workgroupNote = "The connection names no host, so PuggleDB finds the endpoint of the workgroup analytics in AWS (GetWorkgroup): put that endpoint "
            + "in place of <workgroup-endpoint> below."
        let filledIn: [(name: String, language: Language, placeholder: String, note: String)] = [
            ("iam-cluster-no-host", .javascript, "<cluster-endpoint>", clusterNote), ("iam-cluster-no-host", .csharp, "<cluster-endpoint>", clusterNote),
            ("iam-cluster-no-host", .go, "<cluster-endpoint>", clusterNote), ("iam-cluster-no-host", .ruby, "<cluster-endpoint>", clusterNote),
            ("iam-cluster-no-host", .php, "<cluster-endpoint>", clusterNote), ("iam-cluster-no-host", .rust, "<cluster-endpoint>", clusterNote),
            ("iam-serverless-no-host", .python, "<workgroup-endpoint>", workgroupNote), ("iam-serverless-no-host", .java, "<workgroup-endpoint>", workgroupNote),
            ("iam-serverless-no-host", .go, "<workgroup-endpoint>", workgroupNote),
            ("secret-no-host", .python, "<cluster-endpoint>", clusterNote), ("secret-no-host", .java, "<cluster-endpoint>", clusterNote),
        ]
        for item in filledIn {
            let program = Self.code(case: item.name, language: item.language)
            let notes = Self.notes(program, language: item.language)
            #expect(notes.contains(item.note), "\(item.language.rawValue)/\(item.name): \(notes)")
            #expect(program.split(separator: "\n").contains { !$0.hasPrefix("#") && !$0.hasPrefix("//") && $0.contains(item.placeholder) },
                    "\(item.language.rawValue)/\(item.name)")
        }
        // A connection with a host keeps it, and says nothing of endpoints.
        #expect(!Self.notes(Self.code(language: .javascript), language: .javascript).contains("names no host"))
    }

    @Test("The PostgreSQL drivers' programs ask AWS for IAM's temporary credentials or the secret themselves, with each language's AWS SDK")
    func awsCalls() {
        let cases: [(String, [Language: [String]])] = [
            ("iam-cluster-user", [
                .javascript: ["const { RedshiftClient, GetClusterCredentialsCommand } = require(\"@aws-sdk/client-redshift\");",
                              "await aws.send(new GetClusterCredentialsCommand({", "DbGroups: [\"analysts\", \"ops\"],", "user: credentials.DbUser,",
                              "password: credentials.DbPassword,"],
                .csharp: ["new AmazonRedshiftClient(new EnvironmentVariablesAWSCredentials(), RegionEndpoint.GetBySystemName(\"us-west-2\"))",
                          "await aws.GetClusterCredentialsAsync(new GetClusterCredentialsRequest", "DbGroups = new List<string> { \"analysts\", \"ops\" },",
                          "Username = credentials.DbUser,"],
                .go: ["redshift.NewFromConfig(awsConfig).GetClusterCredentials(ctx, &redshift.GetClusterCredentialsInput{",
                      "DbGroups:          []string{\"analysts\", \"ops\"},", "config.Password = aws.ToString(credentials.DbPassword)"],
                .ruby: ["aws = Aws::Redshift::Client.new(region: \"us-west-2\")", "credentials = aws.get_cluster_credentials(",
                        "db_groups: [\"analysts\", \"ops\"],", "password: credentials.db_password,"],
                .php: ["$credentials = $aws->getClusterCredentials([", "'DbGroups' => ['analysts', 'ops'],",
                       "new PDO($dsn, $credentials['DbUser'], $credentials['DbPassword'], ["],
                .rust: ["aws_sdk_redshift::Client::new(&aws_config)", ".get_cluster_credentials()", ".db_groups(\"analysts\")", ".db_groups(\"ops\")",
                        ".password(credentials.db_password().unwrap_or_default())"],
            ]),
            ("iam-cluster-identity", [
                .javascript: ["new GetClusterCredentialsWithIAMCommand({"], .csharp: ["aws.GetClusterCredentialsWithIAMAsync(new GetClusterCredentialsWithIAMRequest"],
                .go: [".GetClusterCredentialsWithIAM(ctx, &redshift.GetClusterCredentialsWithIAMInput{"], .ruby: ["aws.get_cluster_credentials_with_iam("],
                .php: ["$aws->getClusterCredentialsWithIAM(["], .rust: [".get_cluster_credentials_with_iam()"],
            ]),
            ("iam-serverless-identity", [
                .javascript: ["require(\"@aws-sdk/client-redshift-serverless\")", "new GetCredentialsCommand({", "workgroupName: \"analytics\",",
                              "user: credentials.dbUser,"],
                .csharp: ["aws.GetCredentialsAsync(new GetCredentialsRequest", "WorkgroupName = \"analytics\","],
                .go: ["redshiftserverless.NewFromConfig(awsConfig).GetCredentials(ctx, &redshiftserverless.GetCredentialsInput{"],
                .ruby: ["Aws::RedshiftServerless::Client.new(region: \"us-east-1\")", "workgroup_name: \"analytics\","],
                .php: ["'workgroupName' => 'analytics',", "$credentials['dbUser'], $credentials['dbPassword']"],
                .rust: ["aws_sdk_redshiftserverless::Client::new(&aws_config)", ".workgroup_name(\"analytics\")"],
            ]),
            ("iam-custom-domain", [
                .javascript: ["CustomDomainName: \"redshift.example.com\","], .csharp: ["CustomDomainName = \"redshift.example.com\","],
                .go: ["CustomDomainName: aws.String(\"redshift.example.com\"),"], .ruby: ["custom_domain_name: \"redshift.example.com\","],
                .php: ["'CustomDomainName' => 'redshift.example.com',"], .rust: [".custom_domain_name(\"redshift.example.com\")"],
            ]),
            ("secret-arn", [
                .javascript: ["new SecretsManagerClient({ region: \"eu-west-1\" })", "const secret = JSON.parse(reply.SecretString);", "user: secret.username,"],
                .csharp: ["new AmazonSecretsManagerClient(RegionEndpoint.GetBySystemName(\"eu-west-1\"))", "JsonDocument.Parse(reply.SecretString)"],
                .go: ["secretsmanager.NewFromConfig(awsConfig).GetSecretValue(ctx, &secretsmanager.GetSecretValueInput{",
                      "json.Unmarshal([]byte(aws.ToString(reply.SecretString)), &secret)"],
                .ruby: ["Aws::SecretsManager::Client.new(region: \"eu-west-1\")", "secret = JSON.parse(reply.secret_string)"],
                .php: ["new SecretsManagerClient(['region' => 'eu-west-1', 'version' => 'latest'])", "json_decode($reply['SecretString'], true)"],
                .rust: ["aws_sdk_secretsmanager::Client::new(&aws_config)", ".secret_id(\"arn:aws:secretsmanager:eu-west-1:123456789012:secret:redshift-AbCdEf\")"],
            ]),
            ("secret-profile", [
                .javascript: ["credentials: fromIni({ profile: \"analytics\" })"],
                .csharp: ["new CredentialProfileStoreChain().TryGetAWSCredentials(\"analytics\", out var awsCredentials)"],
                .go: ["awsconfig.WithSharedConfigProfile(\"analytics\")"], .ruby: ["profile: \"analytics\")"], .php: ["'profile' => 'analytics'"],
                .rust: [".profile_name(\"analytics\")"],
            ]),
            ("oidc", [
                .javascript: ["credentials: fromTokenFile()"], .csharp: ["AssumeRoleWithWebIdentityCredentials.FromEnvironmentVariables()"],
                .rust: ["WebIdentityTokenCredentialsProvider::builder()", ".credentials_provider(web_identity)"],
            ]),
        ]
        for (name, expectations) in cases {
            for (language, snippets) in expectations {
                let program = Self.code(case: name, language: language)
                for snippet in snippets { #expect(program.contains(snippet), "\(language)/\(name): \(snippet)") }
            }
        }
    }

    @Test("Where a driver can't sign in the connection's way, the program says so and what it does instead")
    func unsupportedSignIns() {
        for language in Language.allCases where !language.isRedshiftDriver {
            let library = language.libraryName
            let saml = Self.notes(Self.code(case: "saml-cluster", language: language), language: language)
            #expect(saml.contains("\(library) can't sign in through SAML in the browser, so this program gets the temporary password from IAM"), "\(language)")
            let identityCenter = Self.notes(Self.code(case: "identity-center", language: language), language: language)
            #expect(identityCenter.contains("\(library) can't send IAM Identity Center's token to Redshift, so this program signs in with a password instead."),
                    "\(language)")
            #expect(identityCenter.contains("Set REDSHIFT_USER to the user name and REDSHIFT_PASSWORD to the password before running it."), "\(language)")
            let token = Self.code(case: "entra-browser", language: language)
            #expect(Self.notes(token, language: language)
                    .contains("\(library) can't send an identity provider's token to Redshift, so this program signs in with a password instead."), "\(language)")
            #expect(token.contains(Self.environment("REDSHIFT_PASSWORD", language: language)), "\(language)")
            let oidc = Self.notes(Self.code(case: "oidc", language: language), language: language)
            #expect(oidc.contains("set AWS_WEB_IDENTITY_TOKEN_FILE to that file, AWS_ROLE_ARN to arn:aws:iam::123456789012:role/Federated"), "\(language)")
            // The AWS SDKs that try AWS keys in the environment first are told to go without them.
            #expect(oidc.contains("with AWS_ACCESS_KEY_ID unset") == [.go, .ruby, .php].contains(language), "\(language)")
            #expect(Self.notes(Self.code(case: "password", language: language), language: language)
                    .contains("\(library) answers Redshift's MD5 password exchange, its default, but not the SHA-256 one"), "\(language)")
        }
        // Redshift's own drivers sign in to the identity provider themselves.
        for language in [Language.python, .java] {
            #expect(Self.notes(Self.code(case: "saml-cluster", language: language), language: language)
                    .contains("It signs in through your identity provider's page in the browser, then gets the temporary password from IAM."))
            #expect(Self.notes(Self.code(case: "identity-center", language: language), language: language)
                    .contains("It signs in through IAM Identity Center in the browser, and sends Redshift the token it gets."))
            #expect(!Self.notes(Self.code(case: "password", language: language), language: language).contains("MD5"))
        }
    }

    @Test("Each TLS mode is the driver's own where it has one, and the program says what it does where it hasn't")
    func tls() {
        let cases: [(String, [Language: [String]])] = [
            ("missing-values", [.python: ["ssl=False,"], .java: ["properties.setProperty(\"ssl\", \"false\");"], .javascript: ["ssl: false,"],
                                .csharp: ["SslMode = SslMode.Disable,"], .go: ["sslmode=disable"], .ruby: ["sslmode: \"disable\","],
                                .php: [";sslmode=disable'"], .rust: [".ssl_mode(SslMode::Disable);", "config.connect(NoTls)"]]),
            ("password-no-user-allow", [.python: ["ssl=False,"], .javascript: ["ssl: false,"], .csharp: ["SslMode = SslMode.Allow,"], .go: ["sslmode=allow"],
                                        .ruby: ["sslmode: \"allow\","], .php: [";sslmode=allow'"], .rust: [".ssl_mode(SslMode::Disable);"]]),
            ("password-prefer", [.python: ["sslmode=\"verify-ca\","], .java: ["com.amazon.redshift.ssl.NonValidatingFactory"],
                                 .javascript: ["ssl: { rejectUnauthorized: false },"], .csharp: ["SslMode = SslMode.Prefer,"], .go: ["sslmode=prefer"],
                                 .ruby: ["sslmode: \"prefer\","], .php: [";sslmode=prefer'"],
                                 .rust: [".ssl_mode(SslMode::Prefer);", ".danger_accept_invalid_certs(true)"]]),
            ("secret-profile", [.python: ["sslmode=\"verify-ca\","], .java: ["com.amazon.redshift.ssl.NonValidatingFactory"],
                                .javascript: ["ssl: { rejectUnauthorized: false },"], .csharp: ["SslMode = SslMode.Require,"], .go: ["sslmode=require"],
                                .ruby: ["sslmode: \"require\","], .php: [";sslmode=require'"], .rust: [".ssl_mode(SslMode::Require);"]]),
            ("password-session", [.python: ["sslmode=\"verify-ca\","], .java: ["properties.setProperty(\"sslrootcert\", \"my ca.pem\");"],
                                  .javascript: ["ssl: { ca: fs.readFileSync(\"my ca.pem\"), checkServerIdentity: () => undefined },"],
                                  .csharp: ["SslMode = SslMode.VerifyCA,", "RootCertificate = \"my ca.pem\","], .go: ["sslmode=verify-ca sslrootcert='my ca.pem'"],
                                  .ruby: ["sslmode: \"verify-ca\",", "sslrootcert: \"my ca.pem\","], .php: [";sslmode=verify-ca;sslrootcert=\\'my ca.pem\\''"],
                                  .rust: ["Certificate::from_pem(&std::fs::read(\"my ca.pem\")?)?", ".danger_accept_invalid_hostnames(true)"]]),
            ("password", [.python: ["sslmode=\"verify-full\","], .java: ["properties.setProperty(\"sslmode\", \"verify-full\");"], .javascript: ["ssl: true,"],
                          .csharp: ["SslMode = SslMode.VerifyFull,"], .go: ["sslmode=verify-full\""],
                          .ruby: ["sslmode: \"verify-full\",", "sslrootcert: \"amazon-trust-ca-bundle.crt\","],
                          .php: [";sslmode=verify-full;sslrootcert=amazon-trust-ca-bundle.crt'"], .rust: ["TlsConnector::builder().build()?"]]),
        ]
        for (name, expectations) in cases {
            for (language, snippets) in expectations {
                let program = Self.code(case: name, language: language)
                for snippet in snippets { #expect(program.contains(snippet), "\(language)/\(name): \(snippet)") }
            }
        }
        let prefer = Self.code(case: "password-prefer", language: .python)
        #expect(Self.notes(prefer, language: .python)
                .contains("redshift_connector checks the server's certificate whenever it uses TLS, so this program checks it as verify-ca does, in place of prefer."))
        for language in [Language.python, .java, .javascript, .rust] {
            #expect(Self.notes(Self.code(case: "password-no-user-allow", language: language), language: language)
                    .contains("\(language.libraryName) has no allow mode, so this program connects without TLS, as allow does when the server takes that."),
                    "\(language)")
        }
        // pg and pdo_pgsql trust no CAs of their own, so their programs name Amazon Redshift's bundle.
        for language in [Language.ruby, .php] {
            #expect(Self.notes(Self.code(case: "password", language: language), language: language)
                    .contains("Run it in a folder that holds Amazon Redshift's CA certificate bundle, amazon-trust-ca-bundle.crt, which AWS publishes at "
                        + RedshiftQueryCode.caBundleURL + "."), "\(language)")
        }
    }

    @Test("A sign-in PuggleDB does only over TLS keeps TLS in every program, and says so")
    func tlsForSignIns() {
        for language in Language.allCases {
            let program = Self.code(case: "iam-cluster-user", language: language)
            #expect(Self.notes(program, language: language)
                    .contains("IAM sign-in goes only over TLS, so this program uses the TLS mode require in place of the connection's disable."), "\(language)")
            #expect(!program.contains("ssl=False") && !program.contains("SslMode.Disable") && !program.contains("sslmode=disable")
                    && !program.contains("SslMode::Disable") && !program.contains("ssl: false"), "\(language)")
        }
    }

    @Test("A tunnel or a proxy, several statements and parameters without values are each said in a note")
    func notes() {
        for language in Language.allCases {
            let tunnel = Self.notes(Self.code(case: "ssh-and-proxy", language: language), language: language)
            #expect(tunnel.contains("PuggleDB reaches the cluster through an SSH tunnel and a proxy; this program connects to it directly, so run it where "
                + "the cluster can be reached."), "\(language)")
            let proxy = Self.notes(Self.code(case: "http-proxy", language: language), language: language)
            #expect(proxy.contains("PuggleDB reaches the cluster through the HTTP proxy at proxy.example.com:3128; this program connects to it directly"),
                    "\(language)")
            let several = Self.notes(Self.code(case: "several", language: language), language: language)
            #expect(several.contains("The SQL holds 2 statements, and \(language.libraryName) runs one at a time: this program runs the first."), "\(language)")
            let missing = Self.notes(Self.code(case: "missing-values", language: language), language: language)
            #expect(missing.contains("The parameters $2 and $3 have no values here, so the program sends NULL for them."), "\(language)")
            #expect(!Self.notes(Self.code(case: "password", language: language), language: language).contains("PuggleDB reaches"), "\(language)")
        }
        // The first statement only, and NULL for the missing values.
        #expect(Self.code(case: "several", language: .python).contains("QUERY = \"UPDATE sales.orders SET seen = TRUE WHERE id = %s\""))
        #expect(!Self.code(case: "several", language: .python).contains("COUNT(*)"))
        #expect(Self.code(case: "missing-values", language: .python).contains("PARAMETERS = (\"shipped\", None, None)"))
        #expect(Self.code(case: "missing-values", language: .java).contains("statement.setNull(2, Types.OTHER);"))
        #expect(Self.code(case: "missing-values", language: .javascript).contains("[\"shipped\", null, null]"))
    }

    @Test("A name from the connection can't end a program's notes early or turn into a line break in them")
    func notesStayComments() {
        var profile = Cases.profile()
        profile.tls.caCertificate = CACertificate(fileName: "odd?>\\u000a.pem", pem: "")
        let php = Self.code(profile: profile, language: .php)
        #expect(Self.notes(php, language: .php).contains("Run it in a folder that holds the connection's CA certificate, odd? >\\u000a.pem."))
        #expect(!php.components(separatedBy: "\n").contains { $0.hasPrefix("//") && $0.contains("?>") })
        let java = Self.code(profile: profile, language: .java)
        #expect(Self.notes(java, language: .java).contains("Run it in a folder that holds the connection's CA certificate, odd?>\\\\u000a.pem."))
        #expect(!java.components(separatedBy: "\n").contains { $0.hasPrefix("//") && $0.range(of: #"(^|[^\\])(\\\\)*\\u"#, options: .regularExpression) != nil })
    }

    @Test("Each driver gets the statement in the form it reads: its own placeholders, and Redshift's strings, quotes and comments kept whole")
    func statements() {
        let python = Self.code(case: "tricky", language: .python)
        // %s placeholders, a % outside strings doubled, \' written '', the dollar-quoted body as a string, nested comments apart.
        #expect(python.contains(#"'it''s' AS escaped, 'tab\\there' AS e, 'it''s ? :name %s $1 \\\\' AS body,"#))
        #expect(python.contains(#"/* outer / * ? :x * / still */"#))
        #expect(python.contains(#"WHERE a = %s AND b LIKE '%?%' AND c = %s\tAND d ?| ARRAY['x'] AND e::int = 1 AND f = :name AND g %% 2 = 0"#))
        #expect(python.contains(#"PARAMETERS = ("it's", "it's")"#))
        // ? placeholders and ?? for a ? of the statement's own.
        let java = Self.code(case: "tricky", language: .java)
        #expect(java.contains(#"$$it's ? :name %s $1 \\$$ AS body"#))
        #expect(java.contains(#"WHERE a = ? AND b LIKE '%?%' AND c = ?\tAND d ??| ARRAY['x']"#))
        #expect(java.contains("statement.setString(1, \"it's\");") && java.contains("statement.setString(2, \"it's\");"))
        // PDO's ? placeholders, and a space after a colon PDO would take for a :name.
        let php = Self.code(case: "tricky", language: .php)
        #expect(php.contains(#"WHERE a = ? AND b LIKE '%?%' AND c = ?\tAND d ??| ARRAY['x'] AND e::int = 1 AND f = : name AND g % 2 = 0"#))
        // $n kept, numbered by first use: $2 is the only one used, so it's sent as $1.
        for language in [Language.javascript, .csharp, .go, .ruby] {
            let program = Self.code(case: "tricky", language: language)
            #expect(program.contains(#"WHERE a = $1 AND b LIKE '%?%' AND c = $1\tAND d ?| ARRAY['x']"#), "\(language)")
            #expect(program.contains(#"E'tab\\there' AS e, $$it's ? :name %s $1 \\$$ AS body"#), "\(language)")
        }
        #expect(Self.code(case: "tricky", language: .javascript).contains("client.query(query, [\"it's\"])"))
        #expect(Self.code(case: "tricky", language: .go).contains("conn.Query(ctx, query, \"it's\")"))
        // Rust writes each parameter into the statement as a literal.
        let rust = Self.code("SELECT $2 || $1", ["a", "b"], language: .rust)
        #expect(rust.contains(##"const QUERY: [&str; 3] = [r#"SELECT "#, r#" || "#, r#""#];"##))
        #expect(rust.contains("const SLOTS: [usize; 2] = [2, 1];"))
        #expect(rust.contains("const PARAMETERS: [Option<&str>; 2] = [Some(\"a\"), Some(\"b\")];"))
    }

    @Test("A statement without parameters goes to Python's driver as it is, and the database asked for replaces the connection's")
    func withoutParameters() {
        let python = Self.code("SELECT '100%' AS share, 50 % 7", [], database: "analytics_db", language: .python)
        #expect(python.contains("QUERY = \"SELECT '100%' AS share, 50 % 7\""))
        #expect(python.contains("    cursor.execute(QUERY)\n"))
        #expect(!python.contains("PARAMETERS"))
        #expect(python.contains("database=\"analytics_db\","))
        #expect(Self.code(language: .python).contains("database=\"dev\","))
        #expect(Self.code("SELECT 1", [], database: "analytics_db", language: .java).contains(":5439/analytics_db\""))
    }

    @Test("The connection's query group and statement timeout start every program's session")
    func session() {
        let expectations: [Language: [String]] = [
            .python: [#"cursor.execute(r"SET query_group TO 'o''brien \\ reports'")"#, "cursor.execute(\"SET statement_timeout TO 90000\")"],
            .java: [#"session.execute("SET query_group TO 'o''brien \\\\ reports'");"#, "session.execute(\"SET statement_timeout TO 90000\");"],
            .php: [#"$pdo->exec('SET query_group TO \'o\'\'brien \\\ reports\'');"#],
            .rust: [#".batch_execute("SET query_group TO 'o''brien \\\\ reports'; SET statement_timeout TO 90000")"#],
        ]
        for language in Language.allCases {
            let program = Self.code(case: "password-session", language: language)
            #expect(program.contains("SET statement_timeout TO 90000"), "\(language)")
            #expect(program.contains("SET query_group TO "), "\(language)")
            #expect(program.contains("Nightly; report"), "\(language)")
            for snippet in expectations[language] ?? [] { #expect(program.contains(snippet), "\(language): \(snippet)") }
        }
    }

    // MARK: Reading Redshift's SQL

    @Test("Statements split at semicolons outside strings, names, comments and dollar quotes; a stretch of comments isn't one")
    func splitting() {
        #expect(RedshiftQueryCodeSQL.statements("SELECT ';' AS a; SELECT $$;$$, 'it\\';s', \"x;\" /* ; /* ; */ ; */; -- c;\n  ;\n/* only */")
                == ["SELECT ';' AS a", "SELECT $$;$$, 'it\\';s', \"x;\" /* ; /* ; */ ; */"])
        #expect(RedshiftQueryCodeSQL.statements("  \n") == [])
    }

    @Test("Parameters are found outside strings, names, comments and dollar quotes, in order of first use")
    func placeholders() {
        #expect(RedshiftQueryCodeSQL.placeholderNumbers(in: "SELECT $2, '$1', 'it\\'s $3', \"$4\", $tag$ $5 $tag$, /* $6 /* $7 */ $8 */ -- $9\n $1, $2, a$3, $0")
                == [2, 1])
    }

    @Test("Rewriting for a driver that reads strings as PostgreSQL does today keeps what Redshift reads")
    func rewriting() {
        let sql = "SELECT E'a\\'b', x'1F', 'c:\\\\', $$it's \\ $$, 1 % 2 /* a /* b */ c */*1, ? , :name, a::int, $2, $1"
        let plain = RedshiftQueryCodeSQL.rewritten(sql, style: .init(placeholder: { _, number in "<\(number)>" }, plainStrings: true, plainQuotes: true))
        #expect(plain.sql == "SELECT 'a''b', x'1F', 'c:\\\\', 'it''s \\\\ ', 1 % 2 /* a / * b * / c */ *1, ? , :name, a::int, <2>, <1>")
        #expect(plain.order == [2, 1])
        #expect(plain.changedStrings && plain.changedDollarStrings && plain.changedComments && !plain.changedColons)
        let marks = RedshiftQueryCodeSQL.rewritten(sql, style: .init(placeholder: { position, _ in "$\(position)" }, doublesPercent: true,
                                                                      escapesQuestionMarks: true, spacesColons: true))
        #expect(marks.sql == "SELECT E'a\\'b', x'1F', 'c:\\\\', $$it's \\ $$, 1 %% 2 /* a /* b */ c */*1, ?? , : name, a::int, $1, $2")
        #expect(marks.changedColons && !marks.changedStrings)
        // A word before a string gets a space after it, so no driver reads DATE'…' as an E'…' string.
        let typed = RedshiftQueryCodeSQL.rewritten("SELECT DATE'2024-01-01'", style: .init(placeholder: { _, _ in "" }, plainStrings: true))
        #expect(typed.sql == "SELECT DATE '2024-01-01'")
        #expect(typed.changedStrings)
    }

    @Test("Renumbering by first use, and splitting where the parameters go")
    func numbering() {
        let renumbered = RedshiftQueryCodeSQL.renumbered("SELECT $3, '$1', $1, $3")
        #expect(renumbered.sql == "SELECT $1, '$1', $2, $1")
        #expect(renumbered.order == [3, 1])
        let split = RedshiftQueryCodeSQL.split("a $2 b '$1' $1")
        #expect(split.pieces == ["a ", " b '$1' ", ""])
        #expect(split.order == [2, 1])
    }

    @Test("A backslash before a quote in a quoted name is found, since some drivers would read it as an escape")
    func backslashInName() {
        #expect(RedshiftQueryCodeSQL.hasBackslashQuoteInName(#"SELECT "a\""b" FROM t"#))
        #expect(!RedshiftQueryCodeSQL.hasBackslashQuoteInName(#"SELECT "a\\""b" FROM t"#))
        #expect(!RedshiftQueryCodeSQL.hasBackslashQuoteInName(#"SELECT 'a\"' FROM "t""#))
    }
}
