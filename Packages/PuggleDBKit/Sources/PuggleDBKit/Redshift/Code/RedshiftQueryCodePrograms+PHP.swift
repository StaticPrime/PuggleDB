import Foundation

/// PHP: PDO with pdo_pgsql, with the AWS SDK for PHP for IAM's temporary credentials and AWS Secrets Manager.
extension RedshiftQueryCodePrograms {
    static func php(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let library = Language.php.libraryName
        func string(_ text: String) -> String { PHPQueryCode.string(text) }
        let credentials = credentials(input, language: .php, notes: &notes)
        // PDO reads every statement for its ? and :name placeholders, PHP before 8.4 with backslash escapes in strings
        // and quoted names and without dollar quotes or nested comments, PHP 8.4 the other way about.
        let rewrite = RedshiftQueryCodeSQL.rewritten(input.sql, style: .init(placeholder: { _, _ in "?" }, escapesQuestionMarks: true,
                                                                            spacesColons: true, plainStrings: true, plainQuotes: true))
        rewriteNotes(rewrite, library: library, notes: &notes)
        if RedshiftQueryCodeSQL.hasBackslashQuoteInName(input.sql) {
            notes.add("PDO before PHP 8.4 reads a backslash before a quote in a quoted name as an escape, so run this program with PHP 8.4 or "
                + "later.")
        }
        let values = rewrite.order.map { input.values[$0 - 1] }
        var setup: [String] = []
        var uses: [String] = []
        var user: String
        var password: String

        if let call = awsCall(input, credentials) {
            let (namespace, client) = switch call.service {
            case .redshift: ("Aws\\Redshift", "RedshiftClient")
            case .redshiftServerless: ("Aws\\RedshiftServerless", "RedshiftServerlessClient")
            case .secretsManager: ("Aws\\SecretsManager", "SecretsManagerClient")
            }
            uses.append(namespace + "\\" + client)
            var options: [String] = []
            if !call.region.isEmpty { options.append("'region' => " + string(call.region)) }
            options.append("'version' => 'latest'")
            if let profile = input.awsProfile { options.append("'profile' => " + string(profile)) }
            let reply = call.reply == nil ? "$reply" : "$credentials"
            let method = call.operation.prefix(1).lowercased() + call.operation.dropFirst()
            setup.append("$aws = new \(client)([" + options.joined(separator: ", ") + "]);")
            setup.append(reply + " = $aws->" + method + "([")
            setup += call.arguments.map { "    " + string($0.name) + " => " + phpValue($0.value) + "," }
            setup += ["]);"]
            if let names = call.reply {
                user = "$credentials[" + string(names.user) + "]"
                password = "$credentials[" + string(names.password) + "]"
            } else {
                setup.append("$secret = json_decode($reply['SecretString'], true);")
                user = "$secret['username']"
                password = "$secret['password']"
            }
            setup.append("")
        } else {
            user = input.user.isEmpty ? "getenv(" + string(Variable.user) + ") ?: null" : string(input.user)
            password = "getenv(" + string(Variable.password) + ") ?: null"
        }

        // pdo_pgsql turns every semicolon in its DSN into a space, and reads a setting the DSN leaves out from the
        // environment.
        var settings = ["host=" + PGQueryCodeSQL.connectionStringValue(input.host), "port=\(input.port)"]
        var environment: [(variable: String, setting: String, value: String)] = []
        func add(_ name: String, _ value: String, variable: String) {
            if value.unicodeScalars.contains(";") {
                environment.append((variable, name, value))
            } else {
                settings.append(name + "=" + PGQueryCodeSQL.connectionStringValue(value))
            }
        }
        add("dbname", input.database, variable: "PGDATABASE")
        settings.append("sslmode=" + input.sslMode.rawValue)
        if input.sslMode == .verifyCA || input.sslMode == .verifyFull {
            // pdo_pgsql trusts no CAs of its own.
            add("sslrootcert", input.caFile ?? RedshiftQueryCode.caBundleFile, variable: "PGSSLROOTCERT")
        }
        caFileNote(input, usesBundle: true, notes: &notes)
        if let name = input.applicationName { add("application_name", name, variable: "PGAPPNAME") }

        var lines: [String] = []
        if !uses.isEmpty { lines += ["// Composer: aws/aws-sdk-php.", "require 'vendor/autoload.php';", ""] + uses.map { "use \($0);" } + [""] }
        lines += phpQuery(rewrite.sql)
        lines.append("")
        lines += setup
        for entry in environment {
            lines.append("// PDO turns every semicolon in a DSN into a space, so pdo_pgsql reads the \(entry.setting) from \(entry.variable).")
            lines.append("putenv(" + string(entry.variable + "=" + entry.value) + ");")
        }
        lines.append("$dsn = " + string("pgsql:" + settings.joined(separator: ";")) + ";")
        lines += [
            "$pdo = new PDO($dsn, " + user + ", " + password + ", [",
            "    PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,",
            "]);",
        ]
        lines += input.sessionStatements.map { "$pdo->exec(" + string($0) + ");" }
        lines += ["", "$statement = $pdo->prepare($query);"]
        if values.isEmpty {
            lines.append("$statement->execute();")
        } else {
            lines.append("// Each parameter is sent as text, for Redshift to read as the type its use needs.")
            lines.append("$statement->execute([" + values.map { $0.map(string) ?? "null" }.joined(separator: ", ") + "]);")
        }
        lines += [
            "if ($statement->columnCount() === 0) {",
            "    echo $statement->rowCount(), \" rows\\n\";",
            "}",
            "while ($row = $statement->fetch(PDO::FETCH_ASSOC)) {",
            "    print_r($row);",
            "}",
        ]
        return lines
    }

    private static func phpValue(_ value: AWSCall.Value) -> String {
        switch value {
        case .string(let text): PHPQueryCode.string(text)
        case .bool(let flag): flag ? "true" : "false"
        case .strings(let texts): "[" + texts.map(PHPQueryCode.string).joined(separator: ", ") + "]"
        }
    }

    /// `$query = …`: a nowdoc, which reads its text as written, for SQL of several lines when no line of it would end
    /// the nowdoc; a string otherwise.
    private static func phpQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("SQL") }), !needsEscape(sql) else {
            return ["$query = " + PHPQueryCode.string(sql) + ";"]
        }
        return ["$query = <<<'SQL'"] + lines.map(String.init) + ["SQL;"]
    }
}
