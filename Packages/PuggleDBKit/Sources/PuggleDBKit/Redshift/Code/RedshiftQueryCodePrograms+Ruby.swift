import Foundation

/// Ruby: pg, with the AWS SDK for Ruby for IAM's temporary credentials and AWS Secrets Manager.
extension RedshiftQueryCodePrograms {
    static func ruby(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        func string(_ text: String) -> String { RubyQueryCode.string(text) }
        let credentials = credentials(input, language: .ruby, notes: &notes)
        let (sql, values) = renumberedQuery(input)
        var gems = ["pg"]
        var requires = ["pg"]
        var setup: [String] = []
        var user: String
        var password: String

        if let call = awsCall(input, credentials) {
            let (gem, client) = switch call.service {
            case .redshift: ("aws-sdk-redshift", "Aws::Redshift::Client")
            case .redshiftServerless: ("aws-sdk-redshiftserverless", "Aws::RedshiftServerless::Client")
            case .secretsManager: ("aws-sdk-secretsmanager", "Aws::SecretsManager::Client")
            }
            gems.append(gem)
            requires.append(gem)
            var options: [String] = []
            if !call.region.isEmpty { options.append("region: " + string(call.region)) }
            if let profile = input.awsProfile { options.append("profile: " + string(profile)) }
            let reply = call.reply == nil ? "reply" : "credentials"
            setup.append("aws = \(client).new" + (options.isEmpty ? "" : "(" + options.joined(separator: ", ") + ")"))
            setup.append("\(reply) = aws.\(snakeCase(call.operation))(")
            setup += call.arguments.map { "  \(snakeCase($0.name)): " + rubyValue($0.value) + "," }
            setup += [")", ""]
            if let names = call.reply {
                user = "credentials." + snakeCase(names.user)
                password = "credentials." + snakeCase(names.password)
            } else {
                requires.append("json")
                setup += ["secret = JSON.parse(reply.secret_string)", ""]
                user = "secret[\"username\"]"
                password = "secret[\"password\"]"
            }
        } else {
            user = input.user.isEmpty ? "ENV[" + string(Variable.user) + "]" : string(input.user)
            password = "ENV[" + string(Variable.password) + "]"
        }
        var settings = [
            "  host: " + string(input.host),
            "  port: \(input.port)",
            "  dbname: " + string(input.database),
            "  user: " + user,
            "  password: " + password,
            "  sslmode: " + string(input.sslMode.rawValue),
        ]
        if input.sslMode == .verifyCA || input.sslMode == .verifyFull {
            // pg trusts no CAs of its own.
            settings.append("  sslrootcert: " + string(input.caFile ?? RedshiftQueryCode.caBundleFile))
        }
        caFileNote(input, usesBundle: true, notes: &notes)
        if let name = input.applicationName { settings.append("  application_name: " + string(name)) }

        var lines = ["# Gems: " + gems.joined(separator: ", ") + "."]
        lines += requires.sorted().map { "require " + string($0) }
        lines.append("")
        lines += rubyQuery(sql)
        lines.append("")
        lines += setup
        lines.append("connection = PG.connect(")
        lines += settings.map { $0 + "," }
        lines += [")", "begin"]
        lines += input.sessionStatements.map { "  connection.exec(" + string($0) + ")" }
        if values.isEmpty {
            lines.append("  result = connection.exec(QUERY)")
        } else {
            lines.append("  # Each parameter is sent as text, for Redshift to read as the type its use needs.")
            lines.append("  result = connection.exec_params(QUERY, [" + values.map { $0.map(string) ?? "nil" }.joined(separator: ", ") + "])")
        }
        lines += [
            "  puts result.cmd_status if result.nfields.zero?",
            "  result.each do |row|",
            "    p row",
            "  end",
            "ensure",
            "  connection.close",
            "end",
        ]
        return lines
    }

    private static func rubyValue(_ value: AWSCall.Value) -> String {
        switch value {
        case .string(let text): RubyQueryCode.string(text)
        case .bool(let flag): flag ? "true" : "false"
        case .strings(let texts): "[" + texts.map(RubyQueryCode.string).joined(separator: ", ") + "]"
        }
    }

    /// `QUERY = …`: a heredoc that reads its text as written for SQL of several lines, when no line of it would end
    /// the heredoc; a string otherwise.
    private static func rubyQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "SQL" }), !needsEscape(sql) else {
            return ["QUERY = " + RubyQueryCode.string(sql)]
        }
        return ["QUERY = <<~'SQL'"] + lines.map { $0.isEmpty ? "" : "  " + $0 } + ["SQL"]
    }
}
