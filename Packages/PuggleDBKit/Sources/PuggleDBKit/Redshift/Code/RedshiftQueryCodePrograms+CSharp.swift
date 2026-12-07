import Foundation

/// C#: Npgsql, with the AWS SDK for .NET for IAM's temporary credentials and AWS Secrets Manager. Npgsql tells Redshift
/// from PostgreSQL itself when it connects and marks its old compatibility setting obsolete, so the program sets none.
extension RedshiftQueryCodePrograms {
    static func csharp(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let library = Language.csharp.libraryName
        func string(_ text: String) -> String { CSharpQueryCode.string(text) }
        let credentials = credentials(input, language: .csharp, notes: &notes)
        var (sql, values) = renumberedQuery(input)
        if values.isEmpty {
            // Npgsql reads a statement without parameters to split it at its semicolons, and may read its strings
            // without backslash escapes; with parameters it sends the statement as it is.
            let rewrite = RedshiftQueryCodeSQL.rewritten(sql, style: .init(placeholder: { _, number in "$\(number)" }, plainStrings: true))
            sql = rewrite.sql
            rewriteNotes(rewrite, library: library, notes: &notes)
        }
        var packages = ["Npgsql"]
        var usings = ["System", "System.Collections.Generic"]
        var setup: [String] = []
        var user: String
        var password: String

        if let call = awsCall(input, credentials) {
            let (package, namespace, client) = switch call.service {
            case .redshift: ("AWSSDK.Redshift", "Amazon.Redshift", "AmazonRedshiftClient")
            case .redshiftServerless: ("AWSSDK.RedshiftServerless", "Amazon.RedshiftServerless", "AmazonRedshiftServerlessClient")
            case .secretsManager: ("AWSSDK.SecretsManager", "Amazon.SecretsManager", "AmazonSecretsManagerClient")
            }
            packages.append(package)
            usings += [namespace, namespace + ".Model"]
            var arguments: [String] = []
            // The AWS SDK for .NET looks in your AWS files before the environment, so the program names where the keys are.
            if case .oidc = input.signIn {
                packages.append("AWSSDK.SecurityToken")
                usings.append("Amazon.Runtime")
                arguments.append("AssumeRoleWithWebIdentityCredentials.FromEnvironmentVariables()")
            } else if let profile = input.awsProfile {
                usings.append("Amazon.Runtime.CredentialManagement")
                setup += [
                    "if (!new CredentialProfileStoreChain().TryGetAWSCredentials(" + string(profile) + ", out var awsCredentials))",
                    "{",
                    "    throw new InvalidOperationException(" + string("Your AWS config and credentials files have no profile " + profile + ".") + ");",
                    "}",
                ]
                arguments.append("awsCredentials")
            } else if input.awsKeys == .environment || input.awsKeys == .accessKey {
                usings.append("Amazon.Runtime")
                arguments.append("new EnvironmentVariablesAWSCredentials()")
            }
            if !call.region.isEmpty {
                usings.append("Amazon")
                arguments.append("RegionEndpoint.GetBySystemName(" + string(call.region) + ")")
            }
            let reply = call.reply == nil ? "reply" : "credentials"
            setup += [
                "using var aws = new \(client)(" + arguments.joined(separator: ", ") + ");",
                "var \(reply) = await aws.\(call.operation)Async(new \(call.operation)Request",
                "{",
            ]
            setup += call.arguments.map { "    \(pascalCase($0.name)) = " + csharpValue($0.value) + "," }
            setup += ["});", ""]
            if let names = call.reply {
                user = "credentials." + pascalCase(names.user)
                password = "credentials." + pascalCase(names.password)
            } else {
                usings.append("System.Text.Json")
                setup += ["using var secret = JsonDocument.Parse(reply.SecretString);", ""]
                user = "secret.RootElement.GetProperty(\"username\").GetString()"
                password = "secret.RootElement.GetProperty(\"password\").GetString()"
            }
        } else {
            user = input.user.isEmpty ? "Environment.GetEnvironmentVariable(" + string(Variable.user) + ")" : string(input.user)
            password = "Environment.GetEnvironmentVariable(" + string(Variable.password) + ")"
        }
        if !values.isEmpty { usings.append("NpgsqlTypes") }
        usings.append("Npgsql")
        caFileNote(input, usesBundle: false, notes: &notes)

        var lines = ["// NuGet: " + packages.joined(separator: ", ") + "."]
        lines += orderedUsings(usings).map { "using \($0);" }
        lines += ["", "const string query = " + csharpQuery(sql) + ";", ""]
        lines += setup
        lines += [
            "var builder = new NpgsqlConnectionStringBuilder",
            "{",
            "    Host = " + string(input.host) + ",",
            "    Port = \(input.port),",
            "    Database = " + string(input.database) + ",",
            "    Username = " + user + ",",
            "    Password = " + password + ",",
            "    SslMode = SslMode." + csharpSSLMode(input.sslMode) + ",",
        ]
        if let caFile = input.caFile, input.sslMode == .verifyCA || input.sslMode == .verifyFull {
            lines.append("    RootCertificate = " + string(caFile) + ",")
        }
        if let name = input.applicationName { lines.append("    ApplicationName = " + string(name) + ",") }
        lines += [
            "};",
            "",
            "await using var connection = new NpgsqlConnection(builder.ConnectionString);",
            "await connection.OpenAsync();",
        ]
        if !input.sessionStatements.isEmpty {
            lines.append("foreach (var setting in new[] { " + input.sessionStatements.map(string).joined(separator: ", ") + " })")
            lines += ["{", "    await using var session = new NpgsqlCommand(setting, connection);", "    await session.ExecuteNonQueryAsync();", "}"]
        }
        lines += [
            "",
            "await using var command = new NpgsqlCommand(query, connection)",
            "{",
            "    // Every value comes back as text, which reads the same whatever its type.",
            "    AllResultTypesAreUnknown = true,",
            "};",
        ]
        if !values.isEmpty {
            lines.append("// Each parameter is sent as text, for Redshift to read as the type its use needs.")
            for value in values {
                lines.append("command.Parameters.Add(new NpgsqlParameter { Value = " + (value.map(string) ?? "DBNull.Value")
                    + ", NpgsqlDbType = NpgsqlDbType.Unknown });")
            }
        }
        lines += [
            "",
            "await using var reader = await command.ExecuteReaderAsync();",
            "if (reader.FieldCount == 0)",
            "{",
            "    Console.WriteLine($\"{reader.RecordsAffected} rows\");",
            "}",
            "while (await reader.ReadAsync())",
            "{",
            "    var fields = new List<string>();",
            "    for (var i = 0; i < reader.FieldCount; i++)",
            "    {",
            "        fields.Add($\"{reader.GetName(i)}: {(reader.IsDBNull(i) ? \"NULL\" : reader.GetValue(i))}\");",
            "    }",
            "    Console.WriteLine(string.Join(\", \", fields));",
            "}",
        ]
        return lines
    }

    /// `using` directives as .NET orders them: System's first, then the rest by name.
    private static func orderedUsings(_ names: [String]) -> [String] {
        let unique = Array(Set(names))
        let system = unique.filter { $0 == "System" || $0.hasPrefix("System.") }.sorted()
        return system + unique.filter { !system.contains($0) }.sorted()
    }

    private static func csharpValue(_ value: AWSCall.Value) -> String {
        switch value {
        case .string(let text): CSharpQueryCode.string(text)
        case .bool(let flag): flag ? "true" : "false"
        case .strings(let texts): "new List<string> { " + texts.map(CSharpQueryCode.string).joined(separator: ", ") + " }"
        }
    }

    /// A verbatim string for SQL of several lines (its quotes doubled), when it holds no character that needs an
    /// escape; a plain string otherwise.
    private static func csharpQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !needsEscape(sql) else { return CSharpQueryCode.string(sql) }
        return "@\"\n" + ScalarText.doubling("\"", in: sql) + "\n\""
    }

    private static func csharpSSLMode(_ mode: PostgresSSLMode) -> String {
        switch mode {
        case .disable: "Disable"
        case .allow: "Allow"
        case .prefer: "Prefer"
        case .require: "Require"
        case .verifyCA: "VerifyCA"
        case .verifyFull: "VerifyFull"
        }
    }
}
