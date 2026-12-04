import Foundation

/// The programs, one per language. Each connects with the profile’s settings (a password from `MYSQL_PASSWORD`, an IAM
/// token made with the language’s AWS library, or a Secrets Manager secret read with it), with TLS as the profile says
/// (Amazon RDS’s bundle as `global-bundle.pem`; an IAM token only over TLS, as PuggleDB sends it), sets the profile’s
/// session settings, runs the statement with its parameters sent as text, and prints every result set’s rows, or how
/// many rows the statement changed. Where a library can’t do something the connection’s way, a comment at the top says
/// so and what the program does instead.
enum MySQLQueryCodePrograms {
    /// What a program states.
    typealias Input = MySQLQueryCodeInput

    /// The program in `language`, with its notes in a comment at the top.
    static func program(_ input: Input, language: MySQLQueryCode.Language) -> String {
        var notes = QueryCodeNotes()
        if input.usesSSH {
            notes.add("PuggleDB reaches this server through an SSH tunnel; this program connects to it directly, so run it where the server can be reached.")
        }
        if input.usesClientCertificate {
            notes.add("The connection presents a client certificate in PuggleDB; add your certificate and key to the TLS settings here to do the same.")
        }
        if input.hasInitStatements {
            notes.add("The connection’s init statements aren’t run here: run them after connecting if the statement needs them.")
        }
        if input.usesAmazonRDSBundle, input.verification == .authority || input.verification == .identity {
            notes.add("Keep Amazon RDS’s CA certificate bundle, \(MySQLQueryCode.amazonRDSBundleFile), beside this program: AWS publishes it at "
                + "\(MySQLQueryCode.amazonRDSBundleURL) for every commercial region.")
        }
        if case .awsIAM = input.authentication, input.tlsMode != input.connectionTLSMode {
            notes.add("An IAM sign-in token goes in clear, so PuggleDB sends it only over TLS, and this program connects with the TLS mode Required "
                + "in place of the connection’s \(input.connectionTLSMode.displayName).")
        }
        let lines: [String] = switch language {
        case .python: python(input, notes: &notes)
        case .javascript: javascript(input, notes: &notes)
        case .go: go(input, notes: &notes)
        case .java: java(input, notes: &notes)
        case .csharp: csharp(input, notes: &notes)
        case .php: php(input, notes: &notes)
        case .ruby: ruby(input, notes: &notes)
        case .swift: swift(input, notes: &notes)
        }
        let prefix = language == .python || language == .ruby ? "# " : "// "
        // A note may hold an account’s name: every line of it is a comment.
        var header = notes.commentLines().flatMap { $0.split(whereSeparator: \.isNewline) }.map { prefix + $0 }
        if !header.isEmpty { header.append("") }
        // PHP’s comments go after its opening tag.
        if language == .php { return (["<?php", ""] + header + lines).joined(separator: "\n") + "\n" }
        return (header + lines).joined(separator: "\n") + "\n"
    }

    // MARK: Python

    /// A PyMySQL program, with boto3 for AWS.
    static func python(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let hasValues = !input.values.isEmpty
        // PyMySQL formats the statement with % when it has parameters: %s marks each, and other % are doubled.
        let sql = hasValues ? input.sql(marking: { _ in "%s" }, escapingPercent: true) : input.sql
        let iam = if case .awsIAM = input.authentication { true } else { false }
        // PyMySQL 1.2 and later try TLS by default, checking no certificate, and go on without it when the server offers
        // none, as Preferred does; given an SSL context, they require TLS. Earlier versions use TLS only when given a
        // context, and go on without it when the server offers none.
        let usesContext = input.tlsMode == .required || input.tlsMode == .verifyCA || input.tlsMode == .verifyIdentity
        var imports: [String] = []
        if input.authentication.usesPassword { imports.append("import os") }
        if usesContext { imports.append("import ssl") }
        if case .secretsManager = input.authentication { imports.append("import json") }
        var external = ["import pymysql"]
        if input.authentication.usesAWS { external.append("import boto3") }
        var lines = imports.sorted() + (imports.isEmpty ? [] : [""]) + external.sorted()
        lines += ["", "QUERY = " + pythonQuery(sql)]
        if hasValues { lines.append("PARAMETERS = (" + input.values.map { $0.map(PythonQueryCode.string) ?? "None" }.joined(separator: ", ") + (input.values.count == 1 ? ",)" : ")")) }
        lines += ["", "HOST = " + PythonQueryCode.string(input.host), "PORT = \(input.port)", ""]
        var arguments = ["host=HOST", "port=PORT"]
        switch input.authentication {
        case .password(let user):
            arguments += ["user=" + PythonQueryCode.string(user), "password=os.environ[" + PythonQueryCode.string(input.passwordVariable) + "]"]
        case .awsIAM(let user):
            lines += ["# A sign-in token lasts 15 minutes; it’s made for the host and port connected to.",
                      "token = boto3.client(\"rds\", region_name=" + PythonQueryCode.string(input.region) + ").generate_db_auth_token(",
                      "    DBHostname=HOST, Port=PORT, DBUsername=" + PythonQueryCode.string(user), ")", ""]
            arguments += ["user=" + PythonQueryCode.string(user), "password=token"]
        case .secretsManager(let secretID):
            lines += ["secrets = boto3.client(\"secretsmanager\", region_name=" + PythonQueryCode.string(input.region) + ")",
                      "secret = json.loads(secrets.get_secret_value(SecretId=" + PythonQueryCode.string(secretID) + ")[\"SecretString\"])", ""]
            arguments += ["user=secret[\"username\"]", "password=secret[\"password\"]"]
        }
        if !input.database.isEmpty { arguments.append("database=" + PythonQueryCode.string(input.database)) }
        if usesContext {
            // TLS that checks no certificate needs no CA file, and loading one that isn’t there would stop the program.
            let caFile = input.verification == .encrypt ? nil : input.caFile
            lines.append("context = ssl.create_default_context(" + (caFile.map { "cafile=" + PythonQueryCode.string($0) } ?? "") + ")")
            switch input.verification {
            case .encrypt: lines += ["context.check_hostname = False", "context.verify_mode = ssl.CERT_NONE"]
            case .authority: lines.append("context.check_hostname = False")
            default: break
            }
            lines.append("")
            arguments.append("ssl=context")
            // An IAM program says so with the token.
            if !iam { notes.add("Use PyMySQL 1.2 or later: earlier versions go on without TLS when the server offers none.") }
        } else if input.tlsMode == .disabled {
            arguments.append("ssl_disabled=True")
        } else {
            notes.add("PyMySQL 1.2 and later try TLS first without checking the certificate, as Preferred does; earlier versions connect without TLS.")
        }
        arguments += ["charset=\"utf8mb4\"", "autocommit=True"]
        if let session = input.sessionStatement { arguments.append("init_command=" + PythonQueryCode.string(session)) }
        if iam {
            // Neither PyMySQL nor MySQL holds the token back without TLS: MySQL checks an account’s REQUIRE SSL only after
            // the sign-in’s exchange.
            notes.add("PyMySQL sends the token in clear (mysql_clear_password) whenever the server asks for it, with or without TLS.")
            notes.add("Use PyMySQL 1.2 or later: earlier versions go on without TLS when the server offers none, and would then send the token in clear.")
        }
        lines.append("connection = pymysql.connect(")
        lines += arguments.map { "    " + $0 + "," }
        lines += [
            ")",
            "with connection:",
            "    with connection.cursor() as cursor:",
            "        cursor.execute(" + (hasValues ? "QUERY, PARAMETERS" : "QUERY") + ")",
            "        while True:",
            "            if cursor.description is None:",
            "                print(f\"({cursor.rowcount} rows affected)\")",
            "            else:",
            "                columns = [column[0] for column in cursor.description]",
            "                for row in cursor.fetchall():",
            "                    print(dict(zip(columns, row)))",
            "            if not cursor.nextset():",
            "                break",
        ]
        return lines
    }

    /// A triple-quoted string for SQL of several lines, when nothing in it needs an escape; a plain literal otherwise.
    private static func pythonQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !holds(sql, "\"\"\""), !holds(sql, "\\"), !sql.hasSuffix("\""), !needsEscape(sql) else {
            return PythonQueryCode.string(sql)
        }
        return "\"\"\"\n" + sql + "\n\"\"\""
    }

    // MARK: JavaScript

    /// A Node.js program with the mysql2 package, and the AWS SDK for JavaScript for AWS.
    static func javascript(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        var lines: [String] = []
        if input.caFile != nil, input.verification == .authority || input.verification == .identity { lines.append("const fs = require(\"fs\");") }
        lines.append("const mysql = require(\"mysql2/promise\");")
        switch input.authentication {
        case .awsIAM: lines.append("const { Signer } = require(\"@aws-sdk/rds-signer\");")
        case .secretsManager: lines.append("const { SecretsManagerClient, GetSecretValueCommand } = require(\"@aws-sdk/client-secrets-manager\");")
        case .password: break
        }
        lines += ["", "const query = " + javascriptQuery(input.sql) + ";"]
        if !input.values.isEmpty { lines.append("const parameters = [" + input.values.map { $0.map(JavaScriptQueryCode.string) ?? "null" }.joined(separator: ", ") + "];") }
        lines += ["", "async function main() {"]
        var config = ["    host: " + JavaScriptQueryCode.string(input.host) + ",", "    port: \(input.port),"]
        switch input.authentication {
        case .password(let user):
            config += ["    user: " + JavaScriptQueryCode.string(user) + ",", "    password: process.env." + input.passwordVariable + ","]
        case .awsIAM(let user):
            lines += ["  // A sign-in token lasts 15 minutes; it’s made for the host and port connected to.",
                      "  const signer = new Signer({ hostname: " + JavaScriptQueryCode.string(input.host) + ", port: \(input.port), username: "
                        + JavaScriptQueryCode.string(user) + ", region: " + JavaScriptQueryCode.string(input.region) + " });",
                      "  const token = await signer.getAuthToken();"]
            config += ["    user: " + JavaScriptQueryCode.string(user) + ",", "    password: token,",
                       "    // The token goes in clear (mysql_clear_password) whenever the server asks for it, so ssl below requires TLS.",
                       "    authPlugins: { mysql_clear_password: () => () => Buffer.from(token + \"\\0\") },"]
        case .secretsManager(let secretID):
            lines += ["  const secrets = new SecretsManagerClient({ region: " + JavaScriptQueryCode.string(input.region) + " });",
                      "  const { SecretString } = await secrets.send(new GetSecretValueCommand({ SecretId: " + JavaScriptQueryCode.string(secretID) + " }));",
                      "  const secret = JSON.parse(SecretString);"]
            config += ["    user: secret.username,", "    password: secret.password,"]
        }
        if !input.database.isEmpty { config.append("    database: " + JavaScriptQueryCode.string(input.database) + ",") }
        let ca = input.caFile.map { "ca: fs.readFileSync(" + JavaScriptQueryCode.string($0) + ")" }
        switch input.verification {
        case .none: break
        case .encrypt: config.append("    ssl: { rejectUnauthorized: false },")
        case .authority: config.append("    ssl: { " + (ca.map { $0 + ", " } ?? "") + "checkServerIdentity: () => undefined },")
        case .identity: config.append("    ssl: { " + (ca ?? "rejectUnauthorized: true") + " },")
        }
        if input.tlsMode == .preferred {
            notes.add("mysql2 has no preferred TLS mode, so this program uses TLS without checking the server’s certificate.")
        }
        lines += ["  const connection = await mysql.createConnection({"] + config + ["  });", "  try {"]
        if let session = input.sessionStatement { lines.append("    await connection.query(" + JavaScriptQueryCode.string(session) + ");") }
        lines.append(input.values.isEmpty ? "    const [results] = await connection.query(query);" : "    const [results] = await connection.execute(query, parameters);")
        lines += [
            "    if (Array.isArray(results)) {",
            "      for (const row of results) {",
            "        console.log(row);",
            "      }",
            "    } else {",
            "      console.log(`${results.affectedRows} rows affected`);",
            "    }",
            "  } finally {",
            "    await connection.end();",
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

    /// A template literal for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func javascriptQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !holds(sql, "`"), !holds(sql, "${"), !holds(sql, "\\"), !needsEscape(sql) else {
            return JavaScriptQueryCode.string(sql)
        }
        return "`\n" + sql + "\n`"
    }

    // MARK: Go

    /// A Go program with the Go MySQL Driver through database/sql, and the AWS SDK for Go v2 for AWS.
    static func go(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let usesAWS = input.authentication.usesAWS
        let customTLS = input.verification == .authority || (input.verification == .identity && input.caFile != nil)
        var imports = ["\"database/sql\"", "\"fmt\"", "\"os\""]
        if usesAWS { imports.append("\"context\"") }
        if customTLS { imports += ["\"crypto/tls\"", "\"crypto/x509\""] }
        if case .secretsManager = input.authentication { imports.append("\"encoding/json\"") }
        var external = ["\"github.com/go-sql-driver/mysql\""]
        if usesAWS { external.append("\"github.com/aws/aws-sdk-go-v2/config\"") }
        if case .awsIAM = input.authentication { external.append("\"github.com/aws/aws-sdk-go-v2/feature/rds/auth\"") }
        if case .secretsManager = input.authentication {
            external += ["\"github.com/aws/aws-sdk-go-v2/aws\"", "\"github.com/aws/aws-sdk-go-v2/service/secretsmanager\""]
        }
        var lines = ["package main", "", "import ("] + imports.sorted().map { "\t" + $0 } + [""] + external.sorted().map { "\t" + $0 } + [")", ""]
        lines += ["const query = " + goQuery(input.sql), "", "func main() {"]
        let address = (input.host.contains(":") ? "[" + input.host + "]" : input.host) + ":\(input.port)"
        if usesAWS {
            lines += ["\tctx := context.Background()",
                      "\tawsConfig, err := config.LoadDefaultConfig(ctx, config.WithRegion(" + GoQueryCode.string(input.region) + "))", "\tcheck(err)"]
        }
        lines += ["\tsettings := mysql.NewConfig()", "\tsettings.Net = \"tcp\"", "\tsettings.Addr = " + GoQueryCode.string(address)]
        switch input.authentication {
        case .password(let user):
            lines += ["\tsettings.User = " + GoQueryCode.string(user), "\tsettings.Passwd = os.Getenv(" + GoQueryCode.string(input.passwordVariable) + ")"]
        case .awsIAM(let user):
            lines += ["\t// A sign-in token lasts 15 minutes; it’s made for the host and port connected to.",
                      "\ttoken, err := auth.BuildAuthToken(ctx, " + GoQueryCode.string(address) + ", " + GoQueryCode.string(input.region) + ", "
                        + GoQueryCode.string(user) + ", awsConfig.Credentials)",
                      "\tcheck(err)",
                      "\tsettings.User = " + GoQueryCode.string(user), "\tsettings.Passwd = token",
                      "\t// The token goes in clear (mysql_clear_password) whenever the server asks for it, so TLSConfig below requires TLS.",
                      "\tsettings.AllowCleartextPasswords = true"]
        case .secretsManager(let secretID):
            lines += ["\tout, err := secretsmanager.NewFromConfig(awsConfig).GetSecretValue(ctx, &secretsmanager.GetSecretValueInput{SecretId: aws.String("
                        + GoQueryCode.string(secretID) + ")})",
                      "\tcheck(err)",
                      "\tvar secret struct {", "\t\tUsername string `json:\"username\"`", "\t\tPassword string `json:\"password\"`", "\t}",
                      "\tcheck(json.Unmarshal([]byte(*out.SecretString), &secret))",
                      "\tsettings.User = secret.Username", "\tsettings.Passwd = secret.Password"]
        }
        if !input.database.isEmpty { lines.append("\tsettings.DBName = " + GoQueryCode.string(input.database)) }
        if !input.sessionSettings.isEmpty {
            // The driver sets system variables from Params, each value as SQL. Lined up the way gofmt lines up a map literal’s
            // values.
            lines.append("\tsettings.Params = map[string]string{")
            let keys = input.sessionSettings.map { GoQueryCode.string($0.name) + ":" }
            let width = keys.map(\.count).max() ?? 0
            for (key, setting) in zip(keys, input.sessionSettings) {
                lines.append("\t\t" + key + String(repeating: " ", count: width - key.count + 1) + GoQueryCode.string(MySQLQueryText.literal(setting.value)) + ",")
            }
            lines.append("\t}")
        }
        switch input.verification {
        case .none:
            break
        case .encrypt:
            lines.append("\tsettings.TLSConfig = " + (input.tlsMode == .preferred ? "\"preferred\"" : "\"skip-verify\""))
        case .identity where input.caFile == nil:
            lines.append("\tsettings.TLSConfig = \"true\"")
        case .identity, .authority:
            if let caFile = input.caFile {
                lines += ["\tpool := x509.NewCertPool()", "\tpem, err := os.ReadFile(" + GoQueryCode.string(caFile) + ")", "\tcheck(err)",
                          "\tif !pool.AppendCertsFromPEM(pem) {", "\t\tcheck(fmt.Errorf(\"no certificates in %s\", " + GoQueryCode.string(caFile) + "))", "\t}"]
            } else {
                lines += ["\tpool, err := x509.SystemCertPool()", "\tcheck(err)"]
            }
            if input.verification == .identity {
                lines.append("\tcheck(mysql.RegisterTLSConfig(\"puggledb\", &tls.Config{RootCAs: pool, ServerName: " + GoQueryCode.string(input.host) + "}))")
            } else {
                lines += [
                    "\t// The certificate must chain to the CA, whatever name it holds.",
                    "\tcheck(mysql.RegisterTLSConfig(\"puggledb\", &tls.Config{",
                    "\t\tInsecureSkipVerify: true,",
                    "\t\tVerifyPeerCertificate: func(raw [][]byte, _ [][]*x509.Certificate) error {",
                    "\t\t\tintermediates := x509.NewCertPool()",
                    "\t\t\tvar leaf *x509.Certificate",
                    "\t\t\tfor i, der := range raw {",
                    "\t\t\t\tcertificate, err := x509.ParseCertificate(der)",
                    "\t\t\t\tif err != nil {",
                    "\t\t\t\t\treturn err",
                    "\t\t\t\t}",
                    "\t\t\t\tif i == 0 {",
                    "\t\t\t\t\tleaf = certificate",
                    "\t\t\t\t} else {",
                    "\t\t\t\t\tintermediates.AddCert(certificate)",
                    "\t\t\t\t}",
                    "\t\t\t}",
                    "\t\t\tif leaf == nil {",
                    "\t\t\t\treturn fmt.Errorf(\"the server sent no certificate\")",
                    "\t\t\t}",
                    "\t\t\t_, err := leaf.Verify(x509.VerifyOptions{Roots: pool, Intermediates: intermediates})",
                    "\t\t\treturn err",
                    "\t\t},",
                    "\t}))",
                ]
            }
            lines.append("\tsettings.TLSConfig = \"puggledb\"")
        }
        lines += ["\tconnector, err := mysql.NewConnector(settings)", "\tcheck(err)", "\tdb := sql.OpenDB(connector)", "\tdefer db.Close()", ""]
        let arguments = (["query"] + input.values.map { $0.map(GoQueryCode.string) ?? "nil" }).joined(separator: ", ")
        if !input.values.isEmpty { lines.append("\t// Parameters are sent as text, which \(input.serverName) converts to the type each use needs.") }
        guard input.returnsRows else {
            lines += ["\tresult, err := db.Exec(" + arguments + ")", "\tcheck(err)", "\tcount, err := result.RowsAffected()", "\tcheck(err)",
                      "\tfmt.Printf(\"(%d rows affected)\\n\", count)", "}"] + goCheck
            return lines
        }
        lines += [
            "\trows, err := db.Query(" + arguments + ")",
            "\tcheck(err)",
            "\tdefer rows.Close()",
            "\tfor {",
            "\t\tcolumns, err := rows.Columns()",
            "\t\tcheck(err)",
            "\t\tvalues := make([]any, len(columns))",
            "\t\tpointers := make([]any, len(columns))",
            "\t\tfor i := range values {",
            "\t\t\tpointers[i] = &values[i]",
            "\t\t}",
            "\t\tfor rows.Next() {",
            "\t\t\tcheck(rows.Scan(pointers...))",
            "\t\t\tfor i, value := range values {",
            "\t\t\t\t// Text, decimals and dates come back as their text’s bytes.",
            "\t\t\t\tif text, ok := value.([]byte); ok {",
            "\t\t\t\t\tvalue = string(text)",
            "\t\t\t\t}",
            "\t\t\t\tif i > 0 {",
            "\t\t\t\t\tfmt.Print(\", \")",
            "\t\t\t\t}",
            "\t\t\t\tfmt.Printf(\"%s: %v\", columns[i], value)",
            "\t\t\t}",
            "\t\t\tfmt.Println()",
            "\t\t}",
            "\t\tif !rows.NextResultSet() {",
            "\t\t\tbreak",
            "\t\t}",
            "\t}",
            "\tcheck(rows.Err())",
            "}",
        ] + goCheck
        return lines
    }

    /// The Go program’s error check, after its main function.
    private static let goCheck = ["", "func check(err error) {", "\tif err != nil {", "\t\tfmt.Fprintln(os.Stderr, err)", "\t\tos.Exit(1)", "\t}", "}"]

    /// A raw string for SQL of several lines, when it has no backquote or carriage return; an interpreted string otherwise.
    private static func goQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !holds(sql, "`"), !sql.contains("\r"), !needsEscape(sql) else { return GoQueryCode.string(sql) }
        return "`\n" + sql + "\n`"
    }

    // MARK: Java

    /// A JDBC program for MySQL Connector/J, with the AWS SDK for Java 2.x for AWS.
    static func java(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        // MariaDB Connector/J reads a CA certificate’s file itself, and needs no trust store.
        let usesTrustStore = !input.isMariaDB && input.caFile != nil && (input.verification == .authority || input.verification == .identity)
        var url = (input.isMariaDB ? "jdbc:mariadb://" : "jdbc:mysql://") + (input.host.contains(":") ? "[" + input.host + "]" : input.host) + ":\(input.port)/"
        if !input.database.isEmpty { url += input.database.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? input.database }
        var imports = ["java.sql.Connection", "java.sql.DriverManager", "java.sql.PreparedStatement", "java.sql.ResultSet", "java.sql.ResultSetMetaData",
                       "java.util.LinkedHashMap", "java.util.Map", "java.util.Properties"]
        if input.values.contains(where: { $0 == nil }) { imports.append("java.sql.Types") }
        if usesTrustStore {
            imports += ["java.io.File", "java.io.FileInputStream", "java.io.FileOutputStream", "java.io.InputStream", "java.io.OutputStream",
                        "java.security.KeyStore", "java.security.cert.Certificate", "java.security.cert.CertificateFactory"]
        }
        switch input.authentication {
        case .awsIAM:
            imports += ["software.amazon.awssdk.auth.credentials.DefaultCredentialsProvider", "software.amazon.awssdk.regions.Region",
                        "software.amazon.awssdk.services.rds.RdsUtilities", "software.amazon.awssdk.services.rds.model.GenerateAuthenticationTokenRequest"]
        case .secretsManager:
            imports += ["com.fasterxml.jackson.databind.JsonNode", "com.fasterxml.jackson.databind.ObjectMapper", "software.amazon.awssdk.regions.Region",
                        "software.amazon.awssdk.services.secretsmanager.SecretsManagerClient",
                        "software.amazon.awssdk.services.secretsmanager.model.GetSecretValueRequest"]
            notes.add("The secret’s JSON is read with Jackson (com.fasterxml.jackson.core:jackson-databind) beside the AWS SDK.")
        case .password:
            break
        }
        var lines = imports.sorted().map { "import " + $0 + ";" } + ["", "public class Query {", "    static final String QUERY = " + javaQuery(input.sql) + ";", ""]
        lines.append("    public static void main(String[] args) throws Exception {")
        lines.append("        String url = " + JavaQueryCode.string(url) + ";")
        lines.append("        Properties properties = new Properties();")
        func set(_ name: String, _ value: String) { lines.append("        properties.setProperty(\"\(name)\", " + value + ");") }
        switch input.authentication {
        case .password(let user):
            set("user", JavaQueryCode.string(user))
            lines += ["        String password = System.getenv(\"\(input.passwordVariable)\");",
                      "        if (password != null) {", "            properties.setProperty(\"password\", password);", "        }"]
        case .awsIAM(let user):
            lines += [
                "        // A sign-in token lasts 15 minutes; it’s made for the host and port connected to.",
                "        RdsUtilities utilities = RdsUtilities.builder()",
                "            .region(Region.of(" + JavaQueryCode.string(input.region) + "))",
                "            .credentialsProvider(DefaultCredentialsProvider.create())",
                "            .build();",
                "        String token = utilities.generateAuthenticationToken(GenerateAuthenticationTokenRequest.builder()",
                "            .hostname(" + JavaQueryCode.string(input.host) + ").port(\(input.port)).username(" + JavaQueryCode.string(user) + ").build());",
            ]
            set("user", JavaQueryCode.string(user))
            set("password", "token")
            notes.add((input.isMariaDB ? "MariaDB Connector/J" : "Connector/J") + " sends the token in clear (mysql_clear_password) when the server asks for it, and only over TLS.")
        case .secretsManager(let secretID):
            lines += [
                "        String secretText;",
                "        try (SecretsManagerClient secrets = SecretsManagerClient.builder().region(Region.of(" + JavaQueryCode.string(input.region) + ")).build()) {",
                "            secretText = secrets.getSecretValue(GetSecretValueRequest.builder().secretId(" + JavaQueryCode.string(secretID) + ").build()).secretString();",
                "        }",
                "        JsonNode secret = new ObjectMapper().readTree(secretText);",
            ]
            set("user", "secret.get(\"username\").asText()")
            set("password", "secret.get(\"password\").asText()")
        }
        if input.isMariaDB {
            set("sslMode", JavaQueryCode.string(MySQLQueryCodeInput.mariaDBSSLMode(input.tlsMode)))
            if let caFile = input.caFile, input.verification == .authority || input.verification == .identity {
                set("serverSslCert", JavaQueryCode.string(caFile))
            }
            if input.tlsMode == .preferred {
                notes.add("MariaDB Connector/J has no preferred TLS mode, so this program uses TLS without checking the server’s certificate.")
            }
        } else {
            set("sslMode", JavaQueryCode.string(input.tlsMode.sslModeName))
        }
        if usesTrustStore, let caFile = input.caFile {
            lines.append("        char[] storePassword = \"puggledb\".toCharArray();")
            set("trustCertificateKeyStoreUrl", "trustStore(" + JavaQueryCode.string(caFile) + ", storePassword)")
            set("trustCertificateKeyStoreType", "\"PKCS12\"")
            set("trustCertificateKeyStorePassword", "new String(storePassword)")
        }
        if !input.isMariaDB { set("connectionCollation", "\"utf8mb4_0900_ai_ci\"") }
        if !input.sessionSettings.isEmpty {
            set("sessionVariables", JavaQueryCode.string(input.sessionSettings.map { $0.name + "=" + MySQLQueryText.literal($0.value) }.joined(separator: ",")))
        }
        lines.append("        try (Connection connection = DriverManager.getConnection(url, properties);")
        lines.append("             PreparedStatement statement = connection.prepareStatement(QUERY)) {")
        for (position, value) in input.values.enumerated() {
            if let value {
                lines.append("            statement.setString(\(position + 1), " + JavaQueryCode.string(value) + ");")
            } else {
                lines.append("            statement.setNull(\(position + 1), Types.VARCHAR);")
            }
        }
        lines += [
            "            boolean isResultSet = statement.execute();",
            "            while (true) {",
            "                if (isResultSet) {",
            "                    try (ResultSet rows = statement.getResultSet()) {",
            "                        ResultSetMetaData columns = rows.getMetaData();",
            "                        while (rows.next()) {",
            "                            Map<String, Object> row = new LinkedHashMap<>();",
            "                            for (int i = 1; i <= columns.getColumnCount(); i++) {",
            "                                row.put(columns.getColumnLabel(i), rows.getObject(i));",
            "                            }",
            "                            System.out.println(row);",
            "                        }",
            "                    }",
            "                } else {",
            "                    int count = statement.getUpdateCount();",
            "                    if (count == -1) {",
            "                        break;",
            "                    }",
            "                    System.out.println(\"(\" + count + \" rows affected)\");",
            "                }",
            "                isResultSet = statement.getMoreResults();",
            "            }",
            "        }",
            "    }",
        ]
        if usesTrustStore {
            lines += [
                "",
                "    /** A PKCS #12 trust store holding the PEM file’s certificates: Connector/J reads CA certificates from a trust store. */",
                "    static String trustStore(String pemFile, char[] password) throws Exception {",
                "        KeyStore store = KeyStore.getInstance(\"PKCS12\");",
                "        store.load(null, null);",
                "        try (InputStream input = new FileInputStream(pemFile)) {",
                "            int index = 0;",
                "            for (Certificate certificate : CertificateFactory.getInstance(\"X.509\").generateCertificates(input)) {",
                "                store.setCertificateEntry(\"ca\" + index++, certificate);",
                "            }",
                "        }",
                "        File file = File.createTempFile(\"mysql-ca\", \".p12\");",
                "        file.deleteOnExit();",
                "        try (OutputStream output = new FileOutputStream(file)) {",
                "            store.store(output, password);",
                "        }",
                "        return file.toURI().toString();",
                "    }",
            ]
        }
        lines.append("}")
        return lines
    }

    /// A text block for SQL of several lines, when nothing in it needs an escape and no line ends in a space (which a text
    /// block drops); a plain string otherwise.
    private static func javaQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !holds(sql, "\"\"\""), !holds(sql, "\\"), !holds(sql + "\n", " \n"), !holds(sql + "\n", "\t\n"), !needsEscape(sql) else {
            return JavaQueryCode.string(sql)
        }
        let body = sql.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "            " + $0 }
        return "\"\"\"\n" + body.joined(separator: "\n") + "\n            \"\"\""
    }

    // MARK: C#

    /// A C# program (top-level statements) with MySqlConnector, and the AWS SDK for .NET for AWS.
    static func csharp(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        var usings = ["System", "System.Collections.Generic", "MySqlConnector"]
        switch input.authentication {
        case .awsIAM: usings += ["Amazon", "Amazon.RDS.Util"]
        case .secretsManager: usings += ["System.Text.Json", "Amazon", "Amazon.SecretsManager", "Amazon.SecretsManager.Model"]
        case .password: break
        }
        var lines = usings.map { "using " + $0 + ";" } + ["", "const string query = " + csharpQuery(input.sql) + ";", ""]
        var builder = ["    Server = " + CSharpQueryCode.string(input.host) + ",", "    Port = \(input.port),"]
        switch input.authentication {
        case .password(let user):
            builder += ["    UserID = " + CSharpQueryCode.string(user) + ",",
                        "    Password = Environment.GetEnvironmentVariable(\"\(input.passwordVariable)\") ?? \"\","]
        case .awsIAM(let user):
            lines += ["// A sign-in token lasts 15 minutes; it’s made for the host and port connected to.",
                      "var token = RDSAuthTokenGenerator.GenerateAuthToken(RegionEndpoint.GetBySystemName(" + CSharpQueryCode.string(input.region) + "), "
                        + CSharpQueryCode.string(input.host) + ", \(input.port), " + CSharpQueryCode.string(user) + ");", ""]
            builder += ["    UserID = " + CSharpQueryCode.string(user) + ",", "    Password = token,"]
            notes.add("MySqlConnector sends the token in clear (mysql_clear_password) when the server asks for it, and only over TLS or to this machine.")
        case .secretsManager(let secretID):
            lines += ["using var secrets = new AmazonSecretsManagerClient(RegionEndpoint.GetBySystemName(" + CSharpQueryCode.string(input.region) + "));",
                      "var response = await secrets.GetSecretValueAsync(new GetSecretValueRequest { SecretId = " + CSharpQueryCode.string(secretID) + " });",
                      "using var secret = JsonDocument.Parse(response.SecretString);", ""]
            builder += ["    UserID = secret.RootElement.GetProperty(\"username\").GetString(),",
                        "    Password = secret.RootElement.GetProperty(\"password\").GetString(),"]
        }
        if !input.database.isEmpty { builder.append("    Database = " + CSharpQueryCode.string(input.database) + ",") }
        let mode = switch input.tlsMode {
        case .disabled: "None"
        case .preferred: "Preferred"
        case .required: "Required"
        case .verifyCA: "VerifyCA"
        case .verifyIdentity: "VerifyFull"
        }
        builder.append("    SslMode = MySqlSslMode." + mode + ",")
        if let caFile = input.caFile, input.verification == .authority || input.verification == .identity {
            builder.append("    SslCa = " + CSharpQueryCode.string(caFile) + ",")
        }
        lines += ["var builder = new MySqlConnectionStringBuilder", "{"] + builder + ["};", ""]
        lines += ["await using var connection = new MySqlConnection(builder.ConnectionString);", "await connection.OpenAsync();"]
        if let session = input.sessionStatement {
            lines += ["await using (var session = new MySqlCommand(" + CSharpQueryCode.string(session) + ", connection))", "{",
                      "    await session.ExecuteNonQueryAsync();", "}"]
        }
        lines += ["", "await using var command = new MySqlCommand(query, connection);"]
        if !input.values.isEmpty {
            lines.append("// The ? parameters, in order, are sent as text, which \(input.serverName) converts to the type each use needs.")
            for value in input.values {
                lines.append("command.Parameters.Add(new MySqlParameter { Value = " + (value.map(CSharpQueryCode.string) ?? "DBNull.Value") + " });")
            }
        }
        lines += [
            "",
            "await using var reader = await command.ExecuteReaderAsync();",
            "do",
            "{",
            "    while (await reader.ReadAsync())",
            "    {",
            "        var fields = new List<string>();",
            "        for (var i = 0; i < reader.FieldCount; i++)",
            "        {",
            "            fields.Add($\"{reader.GetName(i)}: {(reader.IsDBNull(i) ? \"NULL\" : reader.GetValue(i))}\");",
            "        }",
            "        Console.WriteLine(string.Join(\", \", fields));",
            "    }",
            "} while (await reader.NextResultAsync());",
            "if (reader.RecordsAffected >= 0)",
            "{",
            "    Console.WriteLine($\"{reader.RecordsAffected} rows affected\");",
            "}",
        ]
        return lines
    }

    /// A verbatim string for SQL of several lines (its quotes doubled), when it holds no character that needs an escape;
    /// a plain string otherwise.
    private static func csharpQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !needsEscape(sql) else { return CSharpQueryCode.string(sql) }
        return "@\"\n" + MySQLQuoting.doubling("\"", in: sql) + "\n\""
    }

    // MARK: PHP

    /// A PHP program with PDO and mysqlnd, and the AWS SDK for PHP for AWS.
    static func php(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        var lines: [String] = []
        if input.authentication.usesAWS { lines += ["require 'vendor/autoload.php';", ""] }
        switch input.authentication {
        case .awsIAM: lines += ["use Aws\\Credentials\\CredentialProvider;", "use Aws\\Rds\\AuthTokenGenerator;", ""]
        case .secretsManager: lines += ["use Aws\\SecretsManager\\SecretsManagerClient;", ""]
        case .password: break
        }
        lines += phpQuery(input.sql)
        lines.append("")
        // PDO reads a doubled semicolon as one, and a single one as the setting’s end.
        var dsn = ["host=" + MySQLQuoting.doubling(";", in: input.host), "port=\(input.port)"]
        if !input.database.isEmpty { dsn.append("dbname=" + MySQLQuoting.doubling(";", in: input.database)) }
        dsn.append("charset=utf8mb4")
        let user: String
        let password: String
        switch input.authentication {
        case .password(let name):
            user = PHPQueryCode.string(name)
            password = "getenv('\(input.passwordVariable)') ?: null"
        case .awsIAM(let name):
            lines += ["// A sign-in token lasts 15 minutes; it’s made for the host and port connected to.",
                      "$generator = new AuthTokenGenerator(CredentialProvider::defaultProvider());",
                      "$token = $generator->createToken(" + PHPQueryCode.string(input.host + ":\(input.port)") + ", " + PHPQueryCode.string(input.region) + ", "
                        + PHPQueryCode.string(name) + ");", ""]
            user = PHPQueryCode.string(name)
            password = "$token"
            notes.add("mysqlnd sends the token in clear (mysql_clear_password) whenever the server asks for it, with or without TLS, so this program requires TLS.")
        case .secretsManager(let secretID):
            lines += ["$secrets = new SecretsManagerClient(['region' => " + PHPQueryCode.string(input.region) + ", 'version' => 'latest']);",
                      "$secret = json_decode($secrets->getSecretValue(['SecretId' => " + PHPQueryCode.string(secretID) + "])['SecretString'], true);", ""]
            user = "$secret['username']"
            password = "$secret['password']"
        }
        var options = ["    PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,"]
        // A MySQL setting of PDO’s by the name the PHP running it gives it: PHP 8.5 deprecates PDO::MYSQL_ATTR_… for
        // Pdo\Mysql::ATTR_…, which earlier versions don’t have.
        func mysql(_ name: String) -> String { "    ($php85 ? Pdo\\Mysql::ATTR_" + name + " : PDO::MYSQL_ATTR_" + name + ") => " }
        switch input.verification {
        case .none:
            break
        case .encrypt:
            // mysqlnd turns TLS on when it’s given any TLS setting: pdo_mysql hands a key, certificate, CA file, CA folder
            // or cipher list to mysql_ssl_set (mysql_driver.c), and mysqlnd asks for TLS (CLIENT_SSL) when any of them is
            // set (mysqlnd_connection.c’s get_updated_connect_flags). The cipher list DEFAULT, OpenSSL’s own, turns it on
            // without naming a CA file, which a program that checks no certificate doesn’t need.
            options += ["    // Any TLS setting turns TLS on; this one asks for OpenSSL’s default cipher list.",
                        mysql("SSL_CIPHER") + "'DEFAULT',", mysql("SSL_VERIFY_SERVER_CERT") + "false,"]
            if input.tlsMode == .preferred {
                notes.add("PDO has no preferred TLS mode, so this program uses TLS without checking the server’s certificate.")
            }
        case .authority, .identity:
            if input.verification == .authority {
                notes.add("PDO checks the server’s name whenever it checks its certificate, so this program does both (VERIFY_IDENTITY rather than VERIFY_CA).")
            }
            if input.caFile == nil { notes.add("Name the file of the CA certificates this Mac trusts in the SSL_CA setting.") }
            options += [mysql("SSL_CA") + PHPQueryCode.string(input.caFile ?? "ca.pem") + ",", mysql("SSL_VERIFY_SERVER_CERT") + "true,"]
        }
        if let session = input.sessionStatement { options.append(mysql("INIT_COMMAND") + PHPQueryCode.string(session) + ",") }
        if options.count > 1 {
            lines += ["// PHP 8.5 deprecates PDO::MYSQL_ATTR_… for Pdo\\Mysql::ATTR_…, which earlier versions don’t have.", "$php85 = PHP_VERSION_ID >= 80500;"]
        }
        lines.append("$pdo = new PDO(" + PHPQueryCode.string("mysql:" + dsn.joined(separator: ";")) + ", " + user + ", " + password + ", [")
        lines += options + ["]);", "", "$statement = $pdo->prepare($query);"]
        if !input.values.isEmpty { lines.append("// The ? parameters, in order, are sent as text, which \(input.serverName) converts to the type each use needs.") }
        lines.append("$statement->execute([" + input.values.map { $0.map(PHPQueryCode.string) ?? "null" }.joined(separator: ", ") + "]);")
        lines += [
            "do {",
            "    if ($statement->columnCount() > 0) {",
            "        while ($row = $statement->fetch(PDO::FETCH_ASSOC)) {",
            "            print_r($row);",
            "        }",
            "    } else {",
            "        echo $statement->rowCount(), \" rows affected\\n\";",
            "    }",
            "} while ($statement->nextRowset());",
        ]
        return lines
    }

    /// `$query = …`: a nowdoc, which reads its text as written, for SQL of several lines when no line of it would end the
    /// nowdoc; a string otherwise.
    private static func phpQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        // A carriage return is a line break to PHP, and joins the line feed after it to Swift.
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("SQL") }), !holds(sql, "\r") else {
            return ["$query = " + PHPQueryCode.string(sql) + ";"]
        }
        return ["$query = <<<'SQL'"] + lines.map(String.init) + ["SQL;"]
    }

    // MARK: Ruby

    /// A Ruby program with the mysql2 gem, and the AWS SDK for Ruby for AWS.
    static func ruby(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        var lines = ["require \"mysql2\""]
        switch input.authentication {
        case .awsIAM: lines.append("require \"aws-sdk-rds\"")
        case .secretsManager: lines += ["require \"json\"", "require \"aws-sdk-secretsmanager\""]
        case .password: break
        }
        lines += [""] + rubyQuery(input.sql)
        if !input.values.isEmpty { lines += ["", "PARAMETERS = [" + input.values.map { $0.map(RubyQueryCode.string) ?? "nil" }.joined(separator: ", ") + "].freeze"] }
        lines.append("")
        var settings = ["  host: " + RubyQueryCode.string(input.host), "  port: \(input.port)"]
        switch input.authentication {
        case .password(let user):
            settings += ["  username: " + RubyQueryCode.string(user), "  password: ENV[\"\(input.passwordVariable)\"]"]
        case .awsIAM(let user):
            lines += ["# A sign-in token lasts 15 minutes; it’s made for the host and port connected to.",
                      "credentials = Aws::RDS::Client.new(region: " + RubyQueryCode.string(input.region) + ").config.credentials",
                      "token = Aws::RDS::AuthTokenGenerator.new(credentials: credentials).auth_token(",
                      "  region: " + RubyQueryCode.string(input.region) + ",",
                      "  endpoint: " + RubyQueryCode.string(input.host + ":\(input.port)") + ",",
                      "  user_name: " + RubyQueryCode.string(user) + ",",
                      ")", ""]
            settings += ["  username: " + RubyQueryCode.string(user), "  password: token",
                         "  # The token goes in clear (mysql_clear_password) whenever the server asks for it, so ssl_mode below requires TLS.",
                         "  enable_cleartext_plugin: true"]
        case .secretsManager(let secretID):
            lines += ["secrets = Aws::SecretsManager::Client.new(region: " + RubyQueryCode.string(input.region) + ")",
                      "secret = JSON.parse(secrets.get_secret_value(secret_id: " + RubyQueryCode.string(secretID) + ").secret_string)", ""]
            settings += ["  username: secret[\"username\"]", "  password: secret[\"password\"]"]
        }
        if !input.database.isEmpty { settings.append("  database: " + RubyQueryCode.string(input.database)) }
        settings.append("  encoding: \"utf8mb4\"")
        let mode = switch input.tlsMode {
        case .disabled: "disabled"
        case .preferred: "preferred"
        case .required: "required"
        case .verifyCA: "verify_ca"
        case .verifyIdentity: "verify_identity"
        }
        settings.append("  ssl_mode: :" + mode)
        if let caFile = input.caFile, input.verification == .authority || input.verification == .identity {
            settings.append("  sslca: " + RubyQueryCode.string(caFile))
        } else if input.verification == .authority || input.verification == .identity {
            notes.add("Name the file of the CA certificates this Mac trusts in sslca.")
        }
        if let session = input.sessionStatement { settings.append("  init_command: " + RubyQueryCode.string(session)) }
        lines += ["client = Mysql2::Client.new("] + settings.map { $0.hasPrefix("  #") ? $0 : $0 + "," } + [")", "begin"]
        if input.values.isEmpty {
            lines.append("  result = client.query(QUERY)")
        } else {
            lines += ["  # The ? parameters, in order, are sent as text, which \(input.serverName) converts to the type each use needs.",
                      "  result = client.prepare(QUERY).execute(*PARAMETERS)"]
        }
        lines += [
            "  if result",
            "    result.each do |row|",
            "      p row",
            "    end",
            "  else",
            "    puts \"(#{client.affected_rows} rows affected)\"",
            "  end",
            "ensure",
            "  client.close",
            "end",
        ]
        return lines
    }

    /// `QUERY = …`: a heredoc that reads its text as written for SQL of several lines, when no line of it would end the
    /// heredoc; a string otherwise.
    private static func rubyQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "SQL" }), !sql.contains("\r"), !needsEscape(sql) else {
            return ["QUERY = " + RubyQueryCode.string(sql)]
        }
        return ["QUERY = <<~'SQL'"] + lines.map { $0.isEmpty ? "" : "  " + $0 } + ["SQL"]
    }

    // MARK: Swift

    /// A Swift program with MySQLNIO (and SwiftNIO’s TLS), and the AWS SDK for Swift to read a secret.
    static func swift(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        var authentication = input.authentication
        if case .awsIAM(let user) = authentication {
            notes.add("The AWS SDK for Swift has no short way to make an IAM sign-in token, and MySQLNIO doesn’t send passwords in clear, so this program "
                + "signs in as \(user) with a password from \(input.passwordVariable) instead.")
            authentication = .password(user: user)
        }
        var lines = ["// Package.swift: mysql-nio (https://github.com/vapor/mysql-nio.git), with swift-nio’s NIOPosix and swift-nio-ssl’s NIOSSL."]
        if case .secretsManager = authentication {
            lines.append("// And the AWS SDK for Swift (https://github.com/awslabs/aws-sdk-swift.git) for its AWSSecretsManager library.")
        }
        lines += ["import Foundation", "import MySQLNIO", "import NIOPosix"]
        if input.verification != .none { lines.append("import NIOSSL") }
        if case .secretsManager = authentication { lines.append("import AWSSecretsManager") }
        lines += ["", "let query = " + swiftQuery(input.sql), ""]
        lines += ["@main", "struct Query {", "    static func main() async throws {"]
        let user: String
        let password: String
        switch authentication {
        case .password(let name), .awsIAM(let name):
            user = swiftString(name)
            password = "ProcessInfo.processInfo.environment[" + swiftString(input.passwordVariable) + "]"
        case .secretsManager(let secretID):
            lines += [
                "        struct Secret: Decodable {", "            let username: String", "            let password: String", "        }",
                "        let secrets = try SecretsManagerClient(region: " + swiftString(input.region) + ")",
                "        let output = try await secrets.getSecretValue(input: GetSecretValueInput(secretId: " + swiftString(secretID) + "))",
                "        let secret = try JSONDecoder().decode(Secret.self, from: Data((output.secretString ?? \"\").utf8))",
            ]
            user = "secret.username"
            password = "secret.password"
        }
        lines.append("        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)")
        var tls = "nil"
        if input.verification != .none {
            lines.append("        var tls = TLSConfiguration.makeClientConfiguration()")
            if let caFile = input.caFile, input.verification != .encrypt { lines.append("        tls.trustRoots = .file(" + swiftString(caFile) + ")") }
            switch input.verification {
            case .encrypt: lines.append("        tls.certificateVerification = .none")
            case .authority: lines.append("        tls.certificateVerification = .noHostnameVerification")
            default: lines.append("        tls.certificateVerification = .fullVerification")
            }
            tls = "tls"
            if input.tlsMode == .preferred {
                notes.add("MySQLNIO has no preferred TLS mode, so this program uses TLS without checking the server’s certificate.")
            }
        }
        lines += [
            "        let connection = try await MySQLConnection.connect(",
            "            to: SocketAddress.makeAddressResolvingHost(" + swiftString(input.host) + ", port: \(input.port)),",
            "            username: " + user + ",",
            "            database: " + swiftString(input.database) + ",",
            "            password: " + password + ",",
            "            tlsConfiguration: " + tls + ",",
            "            serverHostname: " + swiftString(input.host) + ",",
            "            on: group.next()",
            "        ).get()",
        ]
        if let session = input.sessionStatement { lines.append("        _ = try await connection.simpleQuery(" + swiftString(session) + ").get()") }
        let binds = "[" + input.values.map { $0.map { "MySQLData(string: " + swiftString($0) + ")" } ?? ".null" }.joined(separator: ", ") + "]"
        if !input.values.isEmpty { lines.append("        // The ? parameters, in order, are sent as text, which \(input.serverName) converts to the type each use needs.") }
        if input.returnsRows {
            lines += [
                "        let rows = try await connection.query(query, " + binds + ").get()",
                "        for row in rows {",
                "            let fields = row.columnDefinitions.map { column in column.name + \": \" + (row.column(column.name)?.description ?? \"NULL\") }",
                "            print(fields.joined(separator: \", \"))",
                "        }",
            ]
        } else {
            lines += [
                "        _ = try await connection.query(query, " + binds + ", onMetadata: { metadata in",
                "            print(\"(\\(metadata.affectedRows) rows affected)\")",
                "        }).get()",
            ]
        }
        lines += ["        try await connection.close().get()", "        try await group.shutdownGracefully()", "    }", "}"]
        return lines
    }

    /// A multi-line string for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func swiftQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !holds(sql, "\"\"\""), !holds(sql, "\\"), !needsEscape(sql) else { return swiftString(sql) }
        return "\"\"\"\n" + sql.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "    " + $0 }.joined(separator: "\n")
            + "\n    \"\"\""
    }

    /// A Swift string literal: quotes and backslashes escaped, invisible characters as `\u{…}`.
    static func swiftString(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\0": result += "\\0"
            default:
                if QueryCodeText.needsEscape(scalar) {
                    result += "\\u{" + String(scalar.value, radix: 16) + "}"
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }

    // MARK: Text

    /// Whether `sql` holds `part` as a language reads it, scalar for scalar, whatever mark joins its ends.
    private static func holds(_ sql: String, _ part: String) -> Bool {
        sql.utf8.contains(part.utf8)
    }

    /// Whether text holds a character a literal must escape, other than line breaks and tabs.
    private static func needsEscape(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }
    }
}
