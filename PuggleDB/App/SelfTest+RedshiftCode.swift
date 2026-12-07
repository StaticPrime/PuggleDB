#if DEBUG
import AppKit
import PuggleDBKit

/// The Code area's checks: Query Code in a Redshift console, in each language, for each way of signing in.
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift) when `-DBSelfTestRedshiftAreas` names "code" or isn't given.
    /// Check names start "redshift code".
    static func checkRedshiftCode(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let languages = RedshiftQueryCodeSupport.languages
        check("redshift code: Query Code writes Python, JavaScript, Java, C#, Go, Ruby, PHP and Rust",
              languages.map(\.title) == ["Python", "JavaScript (Node.js)", "Java", "C#", "Go", "Ruby", "PHP", "Rust"]
                  && languages.map(\.id) == ["python", "javascript", "java", "csharp", "go", "ruby", "php", "rust"],
              languages.map(\.title).joined(separator: ", "))
        check("redshift code: the console's Query Code offers the same languages", open.consoleSupport?.queryCodeLanguages == languages,
              open.consoleSupport?.queryCodeLanguages.map(\.title).joined(separator: ", ") ?? "no console support")
        await checkRedshiftConsoleQueryCode(controller, open: open)

        let parameters = [RelationalParameter(value: "1", type: nil)]
        /// The program for `connection`, its notes' lines joined so a sentence reads whole.
        func code(_ connection: SavedConnection, _ language: String, database: String = "analytics") -> String? {
            RedshiftQueryCodeSupport.code(sql: "SELECT * FROM public.customers WHERE id = $1", parameters: parameters, connection: connection,
                                          database: database, language: language)?
                .replacingOccurrences(of: "\n// ", with: " ").replacingOccurrences(of: "\n# ", with: " ")
        }
        let programs = languages.map { code(open.saved, $0.id) ?? "" }
        let python = code(open.saved, "python") ?? ""
        check("redshift code: a console's statement becomes a program in each language that runs in the console's database and reads the password "
              + "from REDSHIFT_PASSWORD, never the saved one",
              python.contains("redshift_connector.connect(") && python.contains("database=\"analytics\",") && python.contains("PARAMETERS = (\"1\",)")
                  && python.contains("password=os.environ[\"REDSHIFT_PASSWORD\"],")
                  && programs.allSatisfy { $0.hasSuffix("\n") && $0.contains("REDSHIFT_PASSWORD") && !$0.contains("\"pw\"") && !$0.contains("'pw'") },
              programs.map { String($0.prefix(60)) }.joined(separator: " | "))
        check("redshift code: a program connects to the connection's own database when the console names none",
              code(open.saved, "python", database: "")?.contains("database=\"\(open.saved.redshift?.database ?? "")\",") == true)

        func connection(_ authentication: RedshiftAuthentication, deployment: RedshiftDeployment = .provisioned) -> SavedConnection {
            var saved = SampleRedshift.connection("Self-Test Redshift Code", deployment: deployment)
            saved.redshift?.authentication = authentication
            return saved
        }
        let saml = RedshiftSSOSettings(kind: .saml, loginURL: "https://idp.example.com/app/redshift/sso/saml")
        let identityCenter = RedshiftSSOSettings(kind: .identityCenter, issuerURL: "https://identitycenter.amazonaws.com/ssoins-1234567890abcdef",
                                                 region: "us-east-1")
        let signIns: [(name: String, connection: SavedConnection, snippets: [String: String])] = [
            ("IAM on a cluster", connection(.iam(RedshiftIAMSettings(databaseUser: "report_user"))),
             ["python": "iam=True,", "java": "jdbc:redshift:iam://", "javascript": "new GetClusterCredentialsCommand({",
              "csharp": "GetClusterCredentialsAsync(new GetClusterCredentialsRequest", "go": ".GetClusterCredentials(ctx, ",
              "ruby": "aws.get_cluster_credentials(", "php": "$aws->getClusterCredentials([", "rust": ".get_cluster_credentials()"]),
            ("IAM on a workgroup", connection(.iam(RedshiftIAMSettings(usesIAMIdentity: true)), deployment: .serverless),
             ["python": "is_serverless=True,", "java": "properties.setProperty(\"isServerless\", \"true\");", "javascript": "new GetCredentialsCommand({",
              "csharp": "GetCredentialsAsync(new GetCredentialsRequest", "go": "redshiftserverless.NewFromConfig(awsConfig).GetCredentials(ctx, ",
              "ruby": "aws.get_credentials(", "php": "$aws->getCredentials([", "rust": ".get_credentials()"]),
            ("AWS Secrets Manager", connection(.secretsManager(RedshiftSecretsManagerSettings(secretID: "prod/redshift"))),
             ["python": "get_secret_value(SecretId=\"prod/redshift\")", "java": ".secretId(\"prod/redshift\")", "javascript": "SecretId: \"prod/redshift\",",
              "csharp": "SecretId = \"prod/redshift\",", "go": "SecretId: aws.String(\"prod/redshift\"),", "ruby": "secret_id: \"prod/redshift\",",
              "php": "'SecretId' => 'prod/redshift',", "rust": ".secret_id(\"prod/redshift\")"]),
            ("SAML", connection(.browserSSO(saml)),
             ["python": "credentials_provider=\"BrowserSamlCredentialsProvider\",", "java": "com.amazon.redshift.plugin.BrowserSamlCredentialsProvider",
              "javascript": "pg can't sign in through SAML in the browser", "csharp": "Npgsql can't sign in through SAML in the browser",
              "go": "pgx can't sign in through SAML in the browser", "ruby": "pg can't sign in through SAML in the browser",
              "php": "pdo_pgsql can't sign in through SAML in the browser", "rust": "tokio-postgres can't sign in through SAML in the browser"]),
            ("IAM Identity Center", connection(.browserSSO(identityCenter), deployment: .serverless),
             ["python": "credentials_provider=\"BrowserIdcAuthPlugin\",", "java": "com.amazon.redshift.plugin.BrowserIdcAuthPlugin",
              "javascript": "pg can't send IAM Identity Center's token to Redshift", "csharp": "Npgsql can't send IAM Identity Center's token to Redshift",
              "go": "pgx can't send IAM Identity Center's token to Redshift", "ruby": "pg can't send IAM Identity Center's token to Redshift",
              "php": "pdo_pgsql can't send IAM Identity Center's token to Redshift", "rust": "tokio-postgres can't send IAM Identity Center's token to Redshift"]),
            ("a pasted token", connection(.identityProviderToken(RedshiftTokenSettings(source: .pasted, providerName: "entra"))),
             ["python": "web_identity_token=os.environ[\"REDSHIFT_TOKEN\"],", "java": "System.getenv(\"REDSHIFT_TOKEN\")",
              "javascript": "pg can't send an identity provider's token to Redshift", "csharp": "Npgsql can't send an identity provider's token to Redshift",
              "go": "pgx can't send an identity provider's token to Redshift", "ruby": "pg can't send an identity provider's token to Redshift",
              "php": "pdo_pgsql can't send an identity provider's token to Redshift",
              "rust": "tokio-postgres can't send an identity provider's token to Redshift"]),
        ]
        for signIn in signIns {
            let missing = languages.filter { language in
                guard let snippet = signIn.snippets[language.id], let program = code(signIn.connection, language.id) else { return true }
                return !program.contains(snippet)
            }
            check("redshift code: Query Code signs in with \(signIn.name) in every language, or says plainly what the program does instead",
                  missing.isEmpty, missing.map(\.title).joined(separator: ", "))
        }

        check("redshift code: Query Code writes nothing for a language it doesn't offer or a connection that isn't Redshift's",
              code(open.saved, "swift") == nil && code(SamplePostgres.connection("Self-Test Postgres"), "python") == nil)
    }

    /// Query Code in a console on the made-up account, as its Query Code pane shows it: the statement at the caret, in the
    /// console's database, with the values last given for its parameters (`$1` and `:name` alike), in each language. The
    /// language chosen in Settings is put back afterwards.
    private static func checkRedshiftConsoleQueryCode(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let script = "SELECT id, name FROM customers WHERE country = :country AND id > $1;\nSELECT 1;"
        let console = workspace.openConsole(in: open, database: "analytics", script: script)
        let chosen = console.queryCodeLanguage
        console.parameterValues = ["$1": "10", ":country": "US"]
        /// Each language's program for the statement at `caret`, by language id.
        func programs(caret: Int) async -> [String: String] {
            // The editor takes the script with the caret at its start: the caret moves after it has.
            _ = await waitFor(3) { console.editor.map { $0.string == script } ?? true }
            try? await Task.sleep(for: .milliseconds(40))
            console.editor?.setSelectedRange(NSRange(location: caret, length: 0))
            console.editorSelection = NSRange(location: caret, length: 0)
            var programs: [String: String] = [:]
            for language in RedshiftQueryCodeSupport.languages {
                console.setQueryCodeLanguage(language.id)
                programs[language.id] = console.queryCode ?? ""
            }
            return programs
        }
        let first = await programs(caret: 0)
        let python = first["python"] ?? ""
        check("redshift code: a console's Query Code writes the statement at the caret in each language, in the console's database, with the "
              + "values last given for its $1 and :name parameters in the order the statement uses them",
              python.contains("WHERE country = %s AND id > %s") && python.contains("PARAMETERS = (\"US\", \"10\")") && python.contains("database=\"analytics\",")
                  && first.count == 8
                  && first.values.allSatisfy { $0.contains("FROM customers WHERE country = ") && $0.contains("analytics") && !$0.contains("SELECT 1") },
              first.map { "\($0.key): \($0.value.prefix(100))" }.sorted().joined(separator: " | "))
        let second = await programs(caret: (script as NSString).range(of: "SELECT 1").location)
        check("redshift code: with the caret on another statement, Query Code writes that one, and one without parameters sends none",
              second["python"].map { $0.contains("QUERY = \"SELECT 1") && !$0.contains("PARAMETERS") } == true && second.count == 8
                  && second.values.allSatisfy { $0.contains("SELECT 1") && !$0.contains("country") },
              String((second["python"] ?? "").prefix(300)))
        console.setQueryCodeLanguage(chosen)
        workspace.closeTabs { $0.console === console }
    }
}
#endif
