import Foundation

/// JavaScript on Node.js: pg, with the AWS SDK for JavaScript for IAM's temporary credentials and AWS Secrets Manager.
extension RedshiftQueryCodePrograms {
    static func javascript(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let library = Language.javascript.libraryName
        func string(_ text: String) -> String { JavaScriptQueryCode.string(text) }
        let credentials = credentials(input, language: .javascript, notes: &notes)
        let (sql, values) = renumberedQuery(input)
        var packages = ["pg"]
        var requires: [String] = []
        var setup: [String] = []
        var user: String
        var password: String

        if let call = awsCall(input, credentials) {
            let package = switch call.service {
            case .redshift: "@aws-sdk/client-redshift"
            case .redshiftServerless: "@aws-sdk/client-redshift-serverless"
            case .secretsManager: "@aws-sdk/client-secrets-manager"
            }
            packages.append(package)
            requires.append("const { \(call.clientName)Client, \(call.operation)Command } = require(" + string(package) + ");")
            var options: [String] = []
            if !call.region.isEmpty { options.append("region: " + string(call.region)) }
            // The AWS SDK looks in your AWS files before it reads an ID token, so the program asks for the token's keys.
            let provider: (name: String, call: String)? = if case .oidc = input.signIn {
                ("fromTokenFile", "fromTokenFile()")
            } else if let profile = input.awsProfile {
                ("fromIni", "fromIni({ profile: " + string(profile) + " })")
            } else {
                nil
            }
            if let provider {
                packages.append("@aws-sdk/credential-providers")
                requires.append("const { \(provider.name) } = require(\"@aws-sdk/credential-providers\");")
                options.append("credentials: " + provider.call)
            }
            setup.append("  const aws = new \(call.clientName)Client({" + (options.isEmpty ? "" : " " + options.joined(separator: ", ") + " ") + "});")
            setup.append("  const " + (call.reply == nil ? "reply" : "credentials") + " = await aws.send(new \(call.operation)Command({")
            setup += call.arguments.map { "    \($0.name): " + javascriptValue($0.value) + "," }
            setup.append("  }));")
            if let reply = call.reply {
                user = "credentials." + reply.user
                password = "credentials." + reply.password
            } else {
                setup.append("  const secret = JSON.parse(reply.SecretString);")
                user = "secret.username"
                password = "secret.password"
            }
        } else {
            user = input.user.isEmpty ? "process.env." + Variable.user : string(input.user)
            password = "process.env." + Variable.password
        }

        let ssl: String
        switch input.sslMode {
        case .disable, .allow:
            if input.sslMode == .allow { noAllowNote(library: library, notes: &notes) }
            ssl = "false"
        case .prefer, .require:
            if input.sslMode == .prefer { noPreferNote(library: library, notes: &notes) }
            ssl = "{ rejectUnauthorized: false }"
        case .verifyCA:
            // Node.js checks the certificate's chain; the empty check of its name is what verify-ca leaves out.
            ssl = "{ " + (input.caFile.map { "ca: fs.readFileSync(" + string($0) + "), " } ?? "") + "checkServerIdentity: () => undefined }"
        case .verifyFull:
            ssl = input.caFile.map { "{ ca: fs.readFileSync(" + string($0) + ") }" } ?? "true"
        }
        caFileNote(input, usesBundle: false, notes: &notes)
        let readsFile = input.caFile != nil && (input.sslMode == .verifyCA || input.sslMode == .verifyFull)

        var lines = ["// npm: " + packages.joined(separator: ", ") + "."]
        if readsFile { lines.append("const fs = require(\"fs\");") }
        lines.append("const { Client } = require(\"pg\");")
        lines += requires
        lines += ["", "const query = " + javascriptQuery(sql) + ";", "", "async function main() {"]
        lines += setup
        lines += [
            "  const client = new Client({",
            "    host: " + string(input.host) + ",",
            "    port: \(input.port),",
            "    database: " + string(input.database) + ",",
            "    user: " + user + ",",
            "    password: " + password + ",",
            "    ssl: " + ssl + ",",
        ]
        if let name = input.applicationName { lines.append("    application_name: " + string(name) + ",") }
        lines += ["  });", "  await client.connect();", "  try {"]
        lines += input.sessionStatements.map { "    await client.query(" + string($0) + ");" }
        if values.isEmpty {
            lines.append("    const result = await client.query(query);")
        } else {
            lines.append("    // Each parameter is sent as text, for Redshift to read as the type its use needs.")
            lines.append("    const result = await client.query(query, [" + values.map { $0.map(string) ?? "null" }.joined(separator: ", ") + "]);")
        }
        lines += [
            "    if (result.fields.length === 0) {",
            "      console.log(`${result.command} ${result.rowCount}`);",
            "    }",
            "    for (const row of result.rows) {",
            "      console.log(row);",
            "    }",
            "  } finally {",
            "    await client.end();",
            "  }",
            "}",
            "",
            "main().catch((error) => {",
            "  console.error(error);",
            "  process.exitCode = 1;",
            "});",
        ]
        return lines
    }

    private static func javascriptValue(_ value: AWSCall.Value) -> String {
        switch value {
        case .string(let text): JavaScriptQueryCode.string(text)
        case .bool(let flag): flag ? "true" : "false"
        case .strings(let texts): "[" + texts.map(JavaScriptQueryCode.string).joined(separator: ", ") + "]"
        }
    }

    /// A template literal for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func javascriptQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "`"), !PGQueryCodeSQL.holds(sql, "${"), !PGQueryCodeSQL.holds(sql, "\\"),
              !needsEscape(sql) else {
            return JavaScriptQueryCode.string(sql)
        }
        return "`\n" + sql + "\n`"
    }
}
