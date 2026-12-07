import Foundation

/// Go: pgx, with the AWS SDK for Go for IAM's temporary credentials and AWS Secrets Manager.
extension RedshiftQueryCodePrograms {
    static func go(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        func string(_ text: String) -> String { GoQueryCode.string(text) }
        func setting(_ name: String, _ value: String) -> String { name + "=" + PGQueryCodeSQL.connectionStringValue(value) }
        let credentials = credentials(input, language: .go, notes: &notes)
        let (sql, values) = renumberedQuery(input)
        var settings = [setting("host", input.host), "port=\(input.port)", setting("dbname", input.database)]
        var imports = ["context", "database/sql/driver", "fmt", "os"]
        var modules = ["github.com/jackc/pgx/v5"]
        var setup: [String] = []

        if let call = awsCall(input, credentials) {
            let package = switch call.service {
            case .redshift: "redshift"
            case .redshiftServerless: "redshiftserverless"
            case .secretsManager: "secretsmanager"
            }
            modules += ["github.com/aws/aws-sdk-go-v2/aws", "awsconfig github.com/aws/aws-sdk-go-v2/config", "github.com/aws/aws-sdk-go-v2/service/" + package]
            var options = ["ctx"]
            if !call.region.isEmpty { options.append("awsconfig.WithRegion(" + string(call.region) + ")") }
            if let profile = input.awsProfile { options.append("awsconfig.WithSharedConfigProfile(" + string(profile) + ")") }
            let reply = call.reply == nil ? "reply" : "credentials"
            setup += [
                "\tawsConfig, err := awsconfig.LoadDefaultConfig(" + options.joined(separator: ", ") + ")",
                "\tcheck(err)",
                "\t\(reply), err := \(package).NewFromConfig(awsConfig).\(call.operation)(ctx, &\(package).\(call.operation)Input{",
            ]
            let width = call.arguments.map { pascalCase($0.name).count }.max() ?? 0
            setup += call.arguments.map { argument in
                let name = pascalCase(argument.name)
                return "\t\t" + name + ":" + String(repeating: " ", count: width - name.count + 1) + goValue(argument.value) + ","
            }
            setup += ["\t})", "\tcheck(err)"]
            if let names = call.reply {
                setup += ["\tconfig.User = aws.ToString(credentials.\(pascalCase(names.user)))",
                          "\tconfig.Password = aws.ToString(credentials.\(pascalCase(names.password)))"]
            } else {
                imports.append("encoding/json")
                setup += [
                    "\tvar secret struct {",
                    "\t\tUsername string `json:\"username\"`",
                    "\t\tPassword string `json:\"password\"`",
                    "\t}",
                    "\tcheck(json.Unmarshal([]byte(aws.ToString(reply.SecretString)), &secret))",
                    "\tconfig.User = secret.Username",
                    "\tconfig.Password = secret.Password",
                ]
            }
        } else {
            if input.user.isEmpty {
                setup.append("\tconfig.User = os.Getenv(" + string(Variable.user) + ")")
            } else {
                settings.append(setting("user", input.user))
            }
            setup.append("\tconfig.Password = os.Getenv(" + string(Variable.password) + ")")
        }
        settings.append("sslmode=" + input.sslMode.rawValue)
        if let caFile = input.caFile, input.sslMode == .verifyCA || input.sslMode == .verifyFull { settings.append(setting("sslrootcert", caFile)) }
        caFileNote(input, usesBundle: false, notes: &notes)
        if let name = input.applicationName { settings.append(setting("application_name", name)) }

        var lines = ["package main", "", "import ("]
        lines += imports.sorted().map { "\t\"" + $0 + "\"" }
        lines.append("")
        lines += modules.sorted { $0.split(separator: " ").last! < $1.split(separator: " ").last! }.map { module in
            let parts = module.split(separator: " ")
            return "\t" + (parts.count == 2 ? parts[0] + " \"" + parts[1] + "\"" : "\"" + module + "\"")
        }
        lines += [")", "", "const query = " + goQuery(sql), "", "func main() {", "\tctx := context.Background()"]
        lines += ["\tconfig, err := pgx.ParseConfig(" + string(settings.joined(separator: " ")) + ")", "\tcheck(err)"]
        lines += setup
        lines += [
            "\t// Each statement runs unprepared, its parameters sent as text for Redshift to read as the types their uses",
            "\t// need, and its values read back as text.",
            "\tconfig.DefaultQueryExecMode = pgx.QueryExecModeExec",
            "\tconn, err := pgx.ConnectConfig(ctx, config)",
            "\tcheck(err)",
            "\tdefer conn.Close(ctx)",
        ]
        if !input.sessionStatements.isEmpty {
            lines.append("\tfor _, setting := range []string{" + input.sessionStatements.map(string).joined(separator: ", ") + "} {")
            lines += ["\t\t_, err = conn.Exec(ctx, setting)", "\t\tcheck(err)", "\t}"]
        }
        lines.append("")
        lines.append("\trows, err := conn.Query(ctx, query" + values.map { ", " + ($0.map(string) ?? "nil") }.joined() + ")")
        lines += [
            "\tcheck(err)",
            "\tdefer rows.Close()",
            "\tfields := rows.FieldDescriptions()",
            "\tfor rows.Next() {",
            "\t\tvalues, err := rows.Values()",
            "\t\tcheck(err)",
            "\t\tfor i, value := range values {",
            "\t\t\t// Values pgx keeps in types of its own (numeric, interval) print as their text.",
            "\t\t\tif valuer, ok := value.(driver.Valuer); ok {",
            "\t\t\t\tif text, err := valuer.Value(); err == nil {",
            "\t\t\t\t\tvalue = text",
            "\t\t\t\t}",
            "\t\t\t}",
            "\t\t\tif i > 0 {",
            "\t\t\t\tfmt.Print(\", \")",
            "\t\t\t}",
            "\t\t\tfmt.Printf(\"%s: %v\", fields[i].Name, value)",
            "\t\t}",
            "\t\tfmt.Println()",
            "\t}",
            "\tcheck(rows.Err())",
            "\tif len(fields) == 0 {",
            "\t\tfmt.Println(rows.CommandTag())",
            "\t}",
            "}",
            "",
            "func check(err error) {",
            "\tif err != nil {",
            "\t\tfmt.Fprintln(os.Stderr, err)",
            "\t\tos.Exit(1)",
            "\t}",
            "}",
        ]
        return lines
    }

    private static func goValue(_ value: AWSCall.Value) -> String {
        switch value {
        case .string(let text): "aws.String(" + GoQueryCode.string(text) + ")"
        case .bool(let flag): "aws.Bool(" + (flag ? "true" : "false") + ")"
        case .strings(let texts): "[]string{" + texts.map(GoQueryCode.string).joined(separator: ", ") + "}"
        }
    }

    /// A raw string for SQL of several lines, when it has no backquote or carriage return (a raw string drops those);
    /// an interpreted string otherwise.
    private static func goQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "`"), !needsEscape(sql) else { return GoQueryCode.string(sql) }
        return "`\n" + sql + "\n`"
    }
}
