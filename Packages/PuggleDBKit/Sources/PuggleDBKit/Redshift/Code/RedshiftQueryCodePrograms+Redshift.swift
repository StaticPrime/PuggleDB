import Foundation

/// The programs on Redshift's own drivers, which sign in with IAM, SAML, IAM Identity Center and identity providers'
/// tokens themselves: redshift_connector for Python (with boto3 where the program asks AWS itself) and the JDBC driver
/// for Java (with the AWS SDK for Java for AWS Secrets Manager).
extension RedshiftQueryCodePrograms {
    /// A sign-in setting a Redshift driver takes: its name and the code for its value.
    typealias Setting = (name: String, value: String)

    // MARK: Python

    static func python(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let library = RedshiftQueryCode.Language.python.libraryName
        func string(_ text: String) -> String { PythonQueryCode.string(text) }
        func env(_ name: String) -> String { "os.environ[" + string(name) + "]" }
        var sql = input.sql
        var values: [String?] = []
        if !input.values.isEmpty {
            // redshift_connector formats a statement that has parameters with %s, so each other % is doubled, and reads
            // it as PostgreSQL does today: without backslash escapes, dollar quotes or nested comments.
            let rewrite = RedshiftQueryCodeSQL.rewritten(input.sql, style: .init(placeholder: { _, _ in "%s" }, doublesPercent: true,
                                                                                plainStrings: true, plainQuotes: true))
            sql = rewrite.sql
            values = rewrite.order.map { input.values[$0 - 1] }
            rewriteNotes(rewrite, library: library, notes: &notes)
        }
        var standard: Set<String> = []
        var usesBoto3 = false
        var setup: [String] = []
        var settings: [Setting] = [("host", string(input.host)), ("port", String(input.port)), ("database", string(input.database))]

        /// `boto3.client(…)` for a service, in the region and with the profile the connection names.
        func client(_ service: String, region: String) -> String {
            usesBoto3 = true
            let session = input.awsProfile.map { "boto3.Session(profile_name=" + string($0) + ")" } ?? "boto3"
            return session + ".client(" + string(service) + (region.isEmpty ? "" : ", region_name=" + string(region)) + ")"
        }
        func iam(_ request: Input.IAMRequest) {
            if input.deployment == .serverless, let user = request.user {
                // redshift_connector asks a workgroup for its IAM identity's credentials only, so the program asks for the
                // database user's itself.
                let call = input.iamCall(request)
                iamCallNotes(input, call: call, notes: &notes)
                var arguments = [("ClusterIdentifier", string(call.name)), ("DbUser", string(user)), ("DbName", string(input.database))]
                if request.autoCreate { arguments.append(("AutoCreate", "True")) }
                if !request.groups.isEmpty { arguments.append(("DbGroups", "[" + request.groups.map(string).joined(separator: ", ") + "]")) }
                setup += ["credentials = " + client("redshift", region: input.region) + ".get_cluster_credentials("]
                    + arguments.map { "    \($0.0)=\($0.1)," } + [")", ""]
                settings += [("user", "credentials[\"DbUser\"]"), ("password", "credentials[\"DbPassword\"]")]
                return
            }
            settings.append(("iam", "True"))
            settings += iamTarget(input, serverless: ("is_serverless", "True", "serverless_work_group"), cluster: "cluster_identifier",
                                  region: "region", string: string)
            if input.region.isEmpty { regionNote(notes: &notes) }
            if let user = request.user {
                settings.append(("db_user", string(user)))
                if request.autoCreate { settings.append(("auto_create", "True")) }
                if !request.groups.isEmpty { settings.append(("db_groups", "[" + request.groups.map(string).joined(separator: ", ") + "]")) }
            } else if input.deployment == .provisioned {
                settings.append(("group_federation", "True"))
            }
            if let profile = input.awsProfile { settings.append(("profile", string(profile))) }
        }

        switch input.signIn {
        case .password:
            standard.insert("os")
            settings += [("user", input.user.isEmpty ? env(Variable.user) : string(input.user)), ("password", env(Variable.password))]
            notes.add(input.user.isEmpty ? "Set \(Variable.user) to the user name and \(Variable.password) to the password before running it."
                : "Set \(Variable.password) to the password before running it.")
        case .secretsManager(let secretID):
            standard.insert("json")
            let region = input.secretRegion(secretID)
            awsKeysNote(input, notes: &notes)
            if region.isEmpty { regionNote(notes: &notes) }
            setup += ["secrets = " + client("secretsmanager", region: region),
                      "secret = json.loads(secrets.get_secret_value(SecretId=" + string(secretID) + ")[\"SecretString\"])", ""]
            settings += [("user", "secret[\"username\"]"), ("password", "secret[\"password\"]")]
        case .iam(let request):
            awsKeysNote(input, notes: &notes)
            iam(request)
        case .oidc(let settings):
            webIdentityNote(settings, library: library, keysFirst: true, notes: &notes)
            iam(input.federatedRequest(settings))
        case .saml(let sso):
            notes.add("It signs in through your identity provider's page in the browser, then gets the temporary password from IAM.")
            if input.deployment == .serverless {
                notes.add("\(library) signs in to a Serverless workgroup through SAML as the IAM role itself (GetCredentials), not as the database "
                    + "user your identity provider names.")
            }
            if input.region.isEmpty { regionNote(notes: &notes) }
            settings += [("iam", "True"), ("credentials_provider", "\"BrowserSamlCredentialsProvider\""), ("login_url", string(sso.loginURL))]
            if !sso.preferredRole.isEmpty { settings.append(("preferred_role", string(sso.preferredRole))) }
            settings += iamTarget(input, serverless: ("is_serverless", "True", "serverless_work_group"), cluster: "cluster_identifier",
                                  region: "region", string: string)
            if !input.user.isEmpty { settings.append(("db_user", string(input.user))) }
            let groups = Input.groups(sso.dbGroups)
            if !groups.isEmpty { settings.append(("db_groups", "[" + groups.map(string).joined(separator: ", ") + "]")) }
            if sso.autoCreate == true { settings.append(("auto_create", "True")) }
            if sso.forceLowercase { settings.append(("force_lowercase", "True")) }
            if sso.prefersIdentityProviderUser { settings.append(("allow_db_user_override", "True")) }
            settings += browserSettings(port: sso.listenPort, timeout: sso.responseTimeoutSeconds, portName: "listen_port",
                                        timeoutName: "idp_response_timeout", quoted: false)
        case .identityCenter(let sso):
            notes.add("It signs in through IAM Identity Center in the browser, and sends Redshift the token it gets.")
            settings += [("credentials_provider", "\"BrowserIdcAuthPlugin\"")] + identityCenterSettings(input, sso, string: string)
            settings += browserSettings(port: sso.listenPort, timeout: sso.responseTimeoutSeconds, portName: "listen_port",
                                        timeoutName: "idp_response_timeout", quoted: false)
        case .identityProviderToken(let token):
            settings += tokenSettings(input, token, library: library, notes: &notes, string: string, token: { name in
                standard.insert("os")
                return env(name)
            }, names: TokenSettingNames.python)
        }
        switch input.sslMode {
        case .disable, .allow:
            if input.sslMode == .allow {
                notes.add("\(library) has no allow mode, so this program connects without TLS, as allow does when the server takes that.")
            }
            settings.append(("ssl", "False"))
        case .prefer, .require:
            notes.add("\(library) checks the server's certificate whenever it uses TLS, so this program checks it as verify-ca does, in place of "
                + "\(input.sslMode.rawValue).")
            settings += [("ssl", "True"), ("sslmode", "\"verify-ca\"")]
        case .verifyCA, .verifyFull:
            settings += [("ssl", "True"), ("sslmode", string(input.sslMode.rawValue))]
        }
        if let caFile = input.caFile, input.sslMode != .disable, input.sslMode != .allow {
            notes.add("\(library) takes no CA file of its own: set SSL_CERT_FILE to \(caFile) when running it, so it trusts the connection's CA "
                + "certificate.")
        }
        if let name = input.applicationName { settings.append(("application_name", string(name))) }
        if input.hasNoHost {
            if input.deployment == .provisioned, !input.clusterIdentifier.isEmpty, settings.contains(where: { $0.name == "iam" }) {
                // redshift_connector looks a cluster's endpoint up itself, from the identifier its IAM sign-in names.
                settings.removeAll { $0.name == "host" || $0.name == "port" }
            } else {
                endpointNote(input, notes: &notes)
            }
        }

        var lines = standard.sorted().map { "import " + $0 } + (standard.isEmpty ? [] : [""])
        lines += (usesBoto3 ? ["import boto3"] : []) + ["import redshift_connector", ""]
        lines.append("QUERY = " + pythonQuery(sql))
        if !values.isEmpty {
            lines.append("PARAMETERS = (" + values.map { $0.map(string) ?? "None" }.joined(separator: ", ") + (values.count == 1 ? ",)" : ")"))
        }
        lines.append("")
        lines += setup
        lines.append("with redshift_connector.connect(")
        lines += settings.map { "    \($0.name)=\($0.value)," }
        lines += [") as connection:", "    connection.autocommit = True", "    cursor = connection.cursor()"]
        lines += input.sessionStatements.map { "    cursor.execute(" + string($0) + ")" }
        lines += [
            "    cursor.execute(QUERY" + (values.isEmpty ? "" : ", PARAMETERS") + ")",
            "    if cursor.description is None:",
            "        print(f\"({cursor.rowcount} rows affected)\")",
            "    else:",
            "        columns = [column[0] for column in cursor.description]",
            "        for row in cursor.fetchall():",
            "            print(dict(zip(columns, row)))",
        ]
        return lines
    }

    /// A triple-quoted string for SQL of several lines, when nothing in it needs an escape; a plain literal otherwise.
    private static func pythonQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "\"\"\""), !PGQueryCodeSQL.holds(sql, "\\"), !sql.hasSuffix("\""), !needsEscape(sql) else {
            return PythonQueryCode.string(sql)
        }
        return "\"\"\"\n" + sql + "\n\"\"\""
    }

    // MARK: Java

    static func java(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let library = RedshiftQueryCode.Language.java.libraryName
        func string(_ text: String) -> String { JavaQueryCode.string(text) }
        // The JDBC driver takes ? placeholders, and ?? for a ? of the SQL's own.
        let rewrite = RedshiftQueryCodeSQL.rewritten(input.sql, style: .init(placeholder: { _, _ in "?" }, escapesQuestionMarks: true, plainStrings: true))
        rewriteNotes(rewrite, library: library, notes: &notes)
        var usesIAMURL = false
        var settings: [Setting] = []
        var setup: [String] = []
        var secret: (id: String, region: String)?

        func iam(_ request: Input.IAMRequest) {
            usesIAMURL = true
            if input.region.isEmpty { regionNote(notes: &notes) }
            if input.deployment == .serverless, request.user != nil {
                // The driver asks for a workgroup's database user as the cluster API names it.
                let call = input.iamCall(request)
                iamCallNotes(input, call: call, notes: &notes)
                settings.append(("ClusterID", string(call.name)))
                if !input.region.isEmpty { settings.append(("Region", string(input.region))) }
            } else {
                settings += iamTarget(input, serverless: ("isServerless", "\"true\"", "serverlessWorkGroup"), cluster: "ClusterID", region: "Region",
                                      string: string)
            }
            if let user = request.user {
                settings.append(("DbUser", string(user)))
                if request.autoCreate { settings.append(("AutoCreate", "\"true\"")) }
                if !request.groups.isEmpty { settings.append(("DbGroups", string(request.groups.joined(separator: ",")))) }
            } else if input.deployment == .provisioned {
                settings.append(("groupFederation", "\"true\""))
            }
            if let profile = input.awsProfile { settings.append(("Profile", string(profile))) }
        }

        switch input.signIn {
        case .password:
            if input.user.isEmpty {
                setup += environmentSetting(Variable.user, property: "user", variable: "user")
                notes.add("Set \(Variable.user) to the user name and \(Variable.password) to the password before running it.")
            } else {
                settings.append(("user", string(input.user)))
                notes.add("Set \(Variable.password) to the password before running it.")
            }
            setup += environmentSetting(Variable.password, property: "password", variable: "password")
        case .secretsManager(let secretID):
            secret = (secretID, input.secretRegion(secretID))
            awsKeysNote(input, notes: &notes)
            if secret?.region.isEmpty == true { regionNote(notes: &notes) }
        case .iam(let request):
            awsKeysNote(input, notes: &notes)
            iam(request)
        case .oidc(let sso):
            webIdentityNote(sso, library: library, keysFirst: true, notes: &notes)
            iam(input.federatedRequest(sso))
        case .saml(let sso):
            usesIAMURL = true
            notes.add("It signs in through your identity provider's page in the browser, then gets the temporary password from IAM.")
            if input.region.isEmpty { regionNote(notes: &notes) }
            settings += [("plugin_name", "\"com.amazon.redshift.plugin.BrowserSamlCredentialsProvider\""), ("login_url", string(sso.loginURL))]
            if !sso.preferredRole.isEmpty { settings.append(("preferred_role", string(sso.preferredRole))) }
            if input.deployment == .serverless {
                // As PuggleDB asks: the database user the identity provider names, through the cluster API.
                let call = input.iamCall(Input.IAMRequest(user: ""))
                iamCallNotes(input, call: call, notes: &notes)
                settings.append(("ClusterID", string(call.name)))
                if !input.region.isEmpty { settings.append(("Region", string(input.region))) }
            } else {
                settings += iamTarget(input, serverless: ("isServerless", "\"true\"", "serverlessWorkGroup"), cluster: "ClusterID", region: "Region",
                                      string: string)
            }
            if !input.user.isEmpty { settings.append(("DbUser", string(input.user))) }
            let groups = Input.groups(sso.dbGroups)
            if !groups.isEmpty { settings.append(("DbGroups", string(groups.joined(separator: ",")))) }
            if sso.autoCreate == true { settings.append(("AutoCreate", "\"true\"")) }
            if sso.forceLowercase { settings.append(("ForceLowercase", "\"true\"")) }
            if sso.prefersIdentityProviderUser { settings.append(("AllowDbUserOverride", "\"true\"")) }
            settings += browserSettings(port: sso.listenPort, timeout: sso.responseTimeoutSeconds, portName: "listen_port",
                                        timeoutName: "idp_response_timeout", quoted: true)
        case .identityCenter(let sso):
            notes.add("It signs in through IAM Identity Center in the browser, and sends Redshift the token it gets.")
            settings += [("plugin_name", "\"com.amazon.redshift.plugin.BrowserIdcAuthPlugin\"")] + identityCenterSettings(input, sso, string: string)
            settings += browserSettings(port: sso.listenPort, timeout: sso.responseTimeoutSeconds, portName: "listen_port",
                                        timeoutName: "idp_response_timeout", quoted: true)
        case .identityProviderToken(let token):
            if token.source == .pasted, token.pastedKind == .identityProviderJWT { usesIAMURL = true }
            settings += tokenSettings(input, token, library: library, notes: &notes, string: string, token: { name in
                setup += environmentSetting(name, property: token.pastedKind == .identityProviderJWT ? "webIdentityToken" : "token", variable: "token")
                return nil
            }, names: TokenSettingNames.java)
        }
        switch input.sslMode {
        case .disable, .allow:
            if input.sslMode == .allow {
                notes.add("\(library) has no allow mode, so this program connects without TLS, as allow does when the server takes that.")
            }
            settings.append(("ssl", "\"false\""))
        case .prefer, .require:
            if input.sslMode == .prefer {
                notes.add("\(library) has no prefer mode, so this program uses TLS without checking the server's certificate, as require does.")
            }
            settings.append(("sslfactory", "\"com.amazon.redshift.ssl.NonValidatingFactory\""))
        case .verifyCA, .verifyFull:
            settings.append(("sslmode", string(input.sslMode.rawValue)))
            if let caFile = input.caFile { settings.append(("sslrootcert", string(caFile))) }
        }
        caFileNote(input, usesBundle: false, notes: &notes)
        if let name = input.applicationName { settings.append(("ApplicationName", string(name))) }
        if !rewrite.order.isEmpty { settings.append(("stringtype", "\"unspecified\"")) }

        let database = input.database.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#;")))
            ?? input.database
        // Without a host, the JDBC driver's IAM URL names a cluster by its identifier and Region, and the driver looks its
        // endpoint up; a workgroup, and a sign-in without IAM, need the endpoint filled in.
        let byIdentifier = input.hasNoHost && usesIAMURL && input.deployment == .provisioned && !input.clusterIdentifier.isEmpty && !input.region.isEmpty
        if input.hasNoHost, !byIdentifier { endpointNote(input, notes: &notes) }
        let address = byIdentifier ? input.clusterIdentifier + ":" + input.region : input.urlHost + ":\(input.port)"
        let values = rewrite.order.map { input.values[$0 - 1] }
        var lines = ["// Maven: com.amazon.redshift:redshift-jdbc42" + (secret == nil ? "" : ", software.amazon.awssdk:secretsmanager") + "."]
        lines += ["import java.sql.Connection;", "import java.sql.DriverManager;", "import java.sql.PreparedStatement;", "import java.sql.ResultSet;",
                  "import java.sql.ResultSetMetaData;"]
        if !input.sessionStatements.isEmpty { lines.append("import java.sql.Statement;") }
        if values.contains(where: { $0 == nil }) { lines.append("import java.sql.Types;") }
        lines += ["import java.util.LinkedHashMap;", "import java.util.Map;", "import java.util.Properties;"]
        if secret != nil {
            if input.awsProfile != nil { lines.append("import software.amazon.awssdk.auth.credentials.ProfileCredentialsProvider;") }
            lines.append("import software.amazon.awssdk.protocols.jsoncore.JsonNode;")
            if secret?.region.isEmpty == false { lines.append("import software.amazon.awssdk.regions.Region;") }
            lines += ["import software.amazon.awssdk.services.secretsmanager.SecretsManagerClient;",
                      "import software.amazon.awssdk.services.secretsmanager.model.GetSecretValueRequest;"]
        }
        lines += ["", "public class Query {", "    static final String QUERY = " + javaQuery(rewrite.sql) + ";", ""]
        lines.append("    public static void main(String[] args) throws Exception {")
        lines.append("        String url = " + string("jdbc:redshift:" + (usesIAMURL ? "iam:" : "") + "//" + address + "/" + database) + ";")
        lines.append("        Properties properties = new Properties();")
        lines += settings.map { "        properties.setProperty(" + string($0.name) + ", " + $0.value + ");" }
        lines += setup
        if let secret {
            lines.append("        try (SecretsManagerClient secrets = SecretsManagerClient.builder()")
            if !secret.region.isEmpty { lines.append("                .region(Region.of(" + string(secret.region) + "))") }
            if let profile = input.awsProfile {
                lines.append("                .credentialsProvider(ProfileCredentialsProvider.create(" + string(profile) + "))")
            }
            lines += [
                "                .build()) {",
                "            String text = secrets.getSecretValue(GetSecretValueRequest.builder().secretId(" + string(secret.id) + ").build()).secretString();",
                "            Map<String, JsonNode> secret = JsonNode.parser().parse(text).asObject();",
                "            properties.setProperty(\"user\", secret.get(\"username\").asString());",
                "            properties.setProperty(\"password\", secret.get(\"password\").asString());",
                "        }",
            ]
        }
        lines.append("        try (Connection connection = DriverManager.getConnection(url, properties)) {")
        if !input.sessionStatements.isEmpty {
            lines.append("            try (Statement session = connection.createStatement()) {")
            lines += input.sessionStatements.map { "                session.execute(" + string($0) + ");" }
            lines.append("            }")
        }
        lines.append("            try (PreparedStatement statement = connection.prepareStatement(QUERY)) {")
        if !values.isEmpty { lines.append("                // Each parameter is sent untyped, so Redshift reads it as the type its use needs.") }
        for (position, value) in values.enumerated() {
            if let value {
                lines.append("                statement.setString(\(position + 1), " + string(value) + ");")
            } else {
                lines.append("                statement.setNull(\(position + 1), Types.OTHER);")
            }
        }
        lines += [
            "                if (!statement.execute()) {",
            "                    System.out.println(statement.getUpdateCount() + \" rows\");",
            "                    return;",
            "                }",
            "                try (ResultSet rows = statement.getResultSet()) {",
            "                    ResultSetMetaData columns = rows.getMetaData();",
            "                    while (rows.next()) {",
            "                        Map<String, Object> row = new LinkedHashMap<>();",
            "                        for (int i = 1; i <= columns.getColumnCount(); i++) {",
            "                            row.put(columns.getColumnLabel(i), rows.getObject(i));",
            "                        }",
            "                        System.out.println(row);",
            "                    }",
            "                }",
            "            }",
            "        }",
            "    }",
            "}",
        ]
        return lines
    }

    /// `String variable = System.getenv(…)`, set as `property` when it's there (Properties takes no null).
    private static func environmentSetting(_ name: String, property: String, variable: String) -> [String] {
        [
            "        String \(variable) = System.getenv(" + JavaQueryCode.string(name) + ");",
            "        if (\(variable) != null) {",
            "            properties.setProperty(" + JavaQueryCode.string(property) + ", \(variable));",
            "        }",
        ]
    }

    /// A text block for SQL of several lines, when nothing in it needs an escape and no line ends in a space (which a
    /// text block drops); a plain string otherwise.
    private static func javaQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "\"\"\""), !PGQueryCodeSQL.holds(sql, "\\"), !PGQueryCodeSQL.holds(sql + "\n", " \n"),
              !PGQueryCodeSQL.holds(sql + "\n", "\t\n"), !needsEscape(sql) else {
            return JavaQueryCode.string(sql)
        }
        let body = sql.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "            " + $0 }
        return "\"\"\"\n" + body.joined(separator: "\n") + "\n            \"\"\""
    }

    // MARK: Settings both drivers share

    /// The cluster or workgroup IAM asks about, by each driver's names: the cluster's identifier, or that it's a
    /// Serverless workgroup and its name; and the region. A custom domain the driver asks AWS about itself.
    private static func iamTarget(_ input: Input, serverless: (flag: String, on: String, workgroup: String), cluster: String, region: String,
                                  string: (String) -> String) -> [Setting] {
        var settings: [Setting] = []
        if input.deployment == .serverless {
            settings.append((serverless.flag, serverless.on))
            if !input.workgroupName.isEmpty { settings.append((serverless.workgroup, string(input.workgroupName))) }
        } else if !input.clusterIdentifier.isEmpty {
            settings.append((cluster, string(input.clusterIdentifier)))
        }
        if !input.region.isEmpty { settings.append((region, string(input.region))) }
        return settings
    }

    /// The browser's port and wait, when they aren't the drivers' own (7890 and 120 seconds).
    private static func browserSettings(port: Int, timeout: Int, portName: String, timeoutName: String, quoted: Bool) -> [Setting] {
        var settings: [Setting] = []
        func value(_ number: Int) -> String { quoted ? "\"\(number)\"" : String(number) }
        if port != RedshiftSSOSettings.defaultListenPort, port > 0 { settings.append((portName, value(port))) }
        let seconds = max(timeout, RedshiftSSOSettings.minimumResponseTimeoutSeconds)
        if seconds != RedshiftSSOSettings.defaultResponseTimeoutSeconds { settings.append((timeoutName, value(seconds))) }
        return settings
    }

    /// IAM Identity Center in the browser: its issuer and region, PuggleDB's name for itself when the connection gives
    /// another, and Redshift's namespace for it.
    private static func identityCenterSettings(_ input: Input, _ sso: RedshiftSSOSettings, string: (String) -> String) -> [Setting] {
        var settings: [Setting] = [("issuer_url", string(sso.issuerURL.trimmingCharacters(in: .whitespaces)))]
        let region = sso.region.trimmingCharacters(in: .whitespaces)
        if !(region.isEmpty ? input.region : region).isEmpty { settings.append(("idc_region", string(region.isEmpty ? input.region : region))) }
        let name = sso.clientDisplayName.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { settings.append(("idc_client_display_name", string(name))) }
        let namespace = sso.identityNamespace.trimmingCharacters(in: .whitespaces)
        if !namespace.isEmpty { settings.append(("identity_namespace", string(namespace))) }
        return settings
    }

    /// Each driver's names for a token's settings.
    struct TokenSettingNames {
        var plugin: String
        var prefix: String
        var webIdentityToken: String
        var providerName: String
        static let python = TokenSettingNames(plugin: "credentials_provider", prefix: "", webIdentityToken: "web_identity_token",
                                              providerName: "provider_name")
        static let java = TokenSettingNames(plugin: "plugin_name", prefix: "com.amazon.redshift.plugin.", webIdentityToken: "webIdentityToken",
                                            providerName: "providerName")
    }

    /// An identity provider's token: Microsoft Entra ID in the browser, or a pasted one read from `REDSHIFT_TOKEN`
    /// (`token` writes the code that reads it, or returns nil when the program sets it apart).
    private static func tokenSettings(_ input: Input, _ token: RedshiftTokenSettings, library: String, notes: inout QueryCodeNotes,
                                      string: (String) -> String, token read: (String) -> String?, names: TokenSettingNames) -> [Setting] {
        var settings: [Setting] = []
        let provider = token.providerName.trimmingCharacters(in: .whitespaces)
        let namespace = token.identityNamespace.trimmingCharacters(in: .whitespaces)
        func plugin(_ name: String) { settings.append((names.plugin, string(names.prefix + name))) }
        switch token.source {
        case .browser:
            notes.add("It signs in to Microsoft Entra ID in the browser, and sends Redshift the token it gets.")
            plugin("BrowserAzureOAuth2CredentialsProvider")
            settings += [("idp_tenant", string(token.tenantID.trimmingCharacters(in: .whitespaces))),
                         ("client_id", string(token.clientID.trimmingCharacters(in: .whitespaces)))]
            let scope = token.scope.trimmingCharacters(in: .whitespaces)
            if !scope.isEmpty { settings.append(("scope", string(scope))) }
            if !provider.isEmpty { settings.append((names.providerName, string(provider))) }
            let host = URL(string: token.authority.trimmingCharacters(in: .whitespaces))?.host?.lowercased() ?? ""
            switch host {
            case "", "login.microsoftonline.com":
                break
            case "login.microsoftonline.us":
                settings.append(("idp_partition", "\"us-gov\""))
            case "login.chinacloudapi.cn", "login.partner.microsoftonline.cn":
                settings.append(("idp_partition", "\"cn\""))
            default:
                notes.add("\(library) signs in to Microsoft Entra ID only at login.microsoftonline.com, login.microsoftonline.us or "
                    + "login.chinacloudapi.cn, so this program can't use the connection's \(host).")
            }
            settings += browserSettings(port: token.listenPort, timeout: token.responseTimeoutSeconds, portName: "listen_port",
                                        timeoutName: "idp_response_timeout", quoted: names.prefix != "")
        case .pasted:
            notes.add("Set \(Variable.token) to the token before running it.")
            let value = read(Variable.token)
            switch token.pastedKind {
            case .identityProviderJWT:
                plugin("BasicJwtCredentialsProvider")
                if let value { settings.append((names.webIdentityToken, value)) }
                if !provider.isEmpty { settings.append((names.providerName, string(provider))) }
            case .identityCenterAccessToken, .identityCenterJWT:
                plugin("IdpTokenAuthPlugin")
                if let value { settings.append(("token", value)) }
                settings.append(("token_type", token.pastedKind == .identityCenterJWT ? "\"EXT_JWT\"" : "\"ACCESS_TOKEN\""))
                if !namespace.isEmpty { settings.append(("identity_namespace", string(namespace))) }
            }
        }
        return settings
    }

    /// The notes on how a driver's form of the SQL differs from the connection's.
    static func rewriteNotes(_ rewrite: RedshiftQueryCodeSQL.Rewrite, library: String, notes: inout QueryCodeNotes) {
        if rewrite.changedStrings {
            notes.add("A \\' in a string is written '' here, which Redshift reads the same way, so \(library) finds where each string ends.")
        }
        if rewrite.changedDollarStrings {
            notes.add("\(library) doesn't read dollar quotes, so a dollar-quoted body is written as a '…' string here, its quotes and backslashes "
                + "doubled.")
        }
        if rewrite.changedComments {
            notes.add("\(library) doesn't read comments inside comments, so their marks are written apart here.")
        }
        if rewrite.changedColons {
            notes.add("A space after a colon keeps \(library) from taking what follows for a :name placeholder.")
        }
    }
}
