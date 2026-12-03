import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL statements as programs in eight languages: each connects the profile’s way (a password from the environment,
/// an IAM token or a Secrets Manager secret made or read with the language’s AWS library), with TLS as the profile says,
/// sends the statement’s `?` parameters as text, and prints every result set.
@Suite("MySQL Query Code", .timeLimit(.minutes(1)))
struct MySQLQueryCodeTests {
    private static let host = "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com"
    private static let select = "SELECT id, name\nFROM orders\nWHERE total > ? AND name LIKE '50%' AND note = '?';"

    private static func profile(_ authentication: MySQLAuthentication = .password(user: "admin"), tls: MySQLTLSMode = .verifyIdentity,
                                authorities: MySQLCertificateAuthorities = .amazonRDS) -> MySQLProfile {
        var profile = MySQLProfile(name: "Shop", kind: .auroraMySQL, host: host, database: "shop", authentication: authentication)
        profile.tlsMode = tls
        profile.certificateAuthorities = authorities
        return profile
    }

    private func code(_ language: MySQLQueryCode.Language, sql: String = select, values: [String?] = ["10"], profile: MySQLProfile = profile(),
                      database: String = "") -> String {
        MySQLQueryCode.generate(sql: sql, parameters: values.map { RelationalParameter(value: $0) }, profile: profile, database: database, language: language)
    }

    /// The comment at the top of a program, its lines joined back into sentences.
    private func header(_ program: String) -> String {
        let lines = program.split(separator: "\n", omittingEmptySubsequences: false).drop { $0 == "<?php" || $0.isEmpty }
        return lines.prefix { $0.hasPrefix("# ") || $0.hasPrefix("// ") }.map { $0.drop { $0 == "#" || $0 == "/" }.dropFirst() }.joined(separator: " ")
    }

    @Test("Python is PyMySQL with %s for each ? and other % doubled, TLS against Amazon RDS’s bundle, and the password from the environment: catches '50%' read as a format")
    func python() {
        var profile = Self.profile()
        profile.sessionTimeZone = "+00:00"
        #expect(code(.python, profile: profile) == """
            # Keep Amazon RDS’s CA certificate bundle, global-bundle.pem, beside this
            # program: AWS publishes it at
            # https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem for every
            # commercial region.

            import os
            import ssl

            import pymysql

            QUERY = \"\"\"
            SELECT id, name
            FROM orders
            WHERE total > %s AND name LIKE '50%%' AND note = '?'
            \"\"\"
            PARAMETERS = ("10",)

            HOST = "\(Self.host)"
            PORT = 3306

            context = ssl.create_default_context(cafile="global-bundle.pem")

            connection = pymysql.connect(
                host=HOST,
                port=PORT,
                user="admin",
                password=os.environ["MYSQL_PASSWORD"],
                database="shop",
                ssl=context,
                charset="utf8mb4",
                autocommit=True,
                init_command="SET SESSION time_zone = '+00:00'",
            )
            with connection:
                with connection.cursor() as cursor:
                    cursor.execute(QUERY, PARAMETERS)
                    while True:
                        if cursor.description is None:
                            print(f"({cursor.rowcount} rows affected)")
                        else:
                            columns = [column[0] for column in cursor.description]
                            for row in cursor.fetchall():
                                print(dict(zip(columns, row)))
                        if not cursor.nextset():
                            break

            """)
        // Without parameters, PyMySQL doesn’t format the statement, so % stays single.
        #expect(code(.python, sql: "SELECT '50%'", values: []).contains("QUERY = \"SELECT '50%'\"\n"))
    }

    @Test("Every language connects with the host, port and database, and sends each ? its value in order, never touching a ? in a string: catches a parameter bound into a literal")
    func everyLanguage() {
        for language in MySQLQueryCode.Language.allCases {
            let program = code(language)
            #expect(program.contains(Self.host), "\(language)")
            #expect(program.contains("3306"), "\(language)")
            #expect(program.contains("shop"), "\(language)")
            #expect(program.contains("\"10\"") || program.contains("'10'"), "\(language)")
            #expect(program.contains("note = '?'"), "\(language)")
            #expect(program.contains(MySQLQueryCode.passwordVariable), "\(language)")
            #expect(!program.contains(";\n\"\"\"") && !program.contains("'?';"), "\(language): the semicolon stays out")
        }
    }

    @Test("Each language’s TLS follows the profile: verify identity, verify CA, required and disabled: catches a program that skips the certificate the connection checks")
    func tlsModes() {
        func tls(_ language: MySQLQueryCode.Language, _ mode: MySQLTLSMode, _ authorities: MySQLCertificateAuthorities = .amazonRDS) -> String {
            code(language, profile: Self.profile(tls: mode, authorities: authorities))
        }
        #expect(tls(.python, .verifyCA).contains("context.check_hostname = False\n") && !tls(.python, .verifyCA).contains("CERT_NONE"))
        #expect(tls(.python, .required).contains("context.verify_mode = ssl.CERT_NONE"))
        #expect(!tls(.python, .disabled).contains("ssl"))
        #expect(tls(.javascript, .verifyIdentity).contains("ssl: { ca: fs.readFileSync(\"global-bundle.pem\") },"))
        #expect(tls(.javascript, .verifyCA).contains("checkServerIdentity: () => undefined"))
        #expect(tls(.javascript, .required).contains("ssl: { rejectUnauthorized: false },"))
        #expect(tls(.go, .verifyIdentity).contains("ServerName: \"\(Self.host)\""))
        #expect(tls(.go, .verifyCA).contains("InsecureSkipVerify: true") && tls(.go, .verifyCA).contains("leaf.Verify(x509.VerifyOptions{Roots: pool"))
        #expect(tls(.go, .verifyCA, .system).contains("pool, err := x509.SystemCertPool()") && !tls(.go, .verifyCA, .system).contains("NewCertPool()\n\tpool"))
        #expect(tls(.go, .verifyIdentity, .system).contains("settings.TLSConfig = \"true\""))
        #expect(tls(.go, .required).contains("settings.TLSConfig = \"skip-verify\"") && tls(.go, .preferred).contains("settings.TLSConfig = \"preferred\""))
        #expect(tls(.java, .verifyIdentity).contains("\"sslMode\", \"VERIFY_IDENTITY\"") && tls(.java, .verifyIdentity).contains("trustStore(\"global-bundle.pem\""))
        #expect(tls(.java, .required).contains("\"sslMode\", \"REQUIRED\"") && !tls(.java, .required).contains("trustStore("))
        #expect(tls(.csharp, .verifyIdentity).contains("SslMode = MySqlSslMode.VerifyFull,\n    SslCa = \"global-bundle.pem\","))
        #expect(tls(.csharp, .disabled).contains("SslMode = MySqlSslMode.None,"))
        #expect(tls(.php, .verifyIdentity).contains("PDO::MYSQL_ATTR_SSL_VERIFY_SERVER_CERT => true,"))
        #expect(tls(.php, .required, .system).contains("PDO::MYSQL_ATTR_SSL_CIPHER => 'DEFAULT',"))
        #expect(header(tls(.php, .verifyCA)).contains("VERIFY_IDENTITY rather than VERIFY_CA"))
        #expect(tls(.ruby, .verifyCA).contains("ssl_mode: :verify_ca,\n  sslca: \"global-bundle.pem\","))
        #expect(tls(.swift, .verifyCA).contains("tls.certificateVerification = .noHostnameVerification"))
        #expect(tls(.swift, .disabled).contains("tlsConfiguration: nil,") && !tls(.swift, .disabled).contains("import NIOSSL"))
        #expect(header(tls(.python, .verifyIdentity)).contains("global-bundle.pem") && !header(tls(.python, .verifyIdentity, .system)).contains("global-bundle"))
        let custom = MySQLCertificateAuthorities.custom(CACertificate(fileName: "company-ca.pem", pem: "-----BEGIN CERTIFICATE-----"))
        #expect(tls(.javascript, .verifyIdentity, custom).contains("fs.readFileSync(\"company-ca.pem\")"))
        #expect(!tls(.javascript, .verifyIdentity, custom).contains("-----BEGIN"))
    }

    @Test("IAM sign-in makes a token with each language’s AWS library for the host and port and sends it in clear over TLS; Swift says it can’t: catches a token made for the wrong endpoint")
    func iamTokens() {
        let iam = Self.profile(.awsIAM(user: "jane_iam"))
        let python = code(.python, profile: iam)
        #expect(python.contains("generate_db_auth_token(\n    DBHostname=HOST, Port=PORT, DBUsername=\"jane_iam\"\n)") && python.contains("password=token,"))
        #expect(python.contains("region_name=\"us-east-1\"") && !python.contains("import os"))
        #expect(code(.javascript, profile: iam).contains("new Signer({ hostname: \"\(Self.host)\", port: 3306, username: \"jane_iam\", region: \"us-east-1\" })"))
        #expect(code(.javascript, profile: iam).contains("mysql_clear_password: () => () => Buffer.from(token + \"\\0\")"))
        #expect(code(.go, profile: iam).contains("auth.BuildAuthToken(ctx, \"\(Self.host):3306\", \"us-east-1\", \"jane_iam\", awsConfig.Credentials)"))
        #expect(code(.go, profile: iam).contains("settings.AllowCleartextPasswords = true"))
        #expect(code(.java, profile: iam).contains(".hostname(\"\(Self.host)\").port(3306).username(\"jane_iam\")"))
        #expect(code(.csharp, profile: iam).contains("RDSAuthTokenGenerator.GenerateAuthToken(RegionEndpoint.GetBySystemName(\"us-east-1\"), \"\(Self.host)\", 3306, \"jane_iam\")"))
        #expect(code(.php, profile: iam).contains("$generator->createToken('\(Self.host):3306', 'us-east-1', 'jane_iam')"))
        #expect(code(.ruby, profile: iam).contains("endpoint: \"\(Self.host):3306\"") && code(.ruby, profile: iam).contains("enable_cleartext_plugin: true"))
        let swift = code(.swift, profile: iam)
        #expect(header(swift).contains("signs in as jane_iam with a password from MYSQL_PASSWORD instead") && swift.contains("username: \"jane_iam\""))
        // The region comes from the AWS settings, else from the host’s name.
        var elsewhere = iam
        elsewhere.aws = nil
        elsewhere.host = "db.cluster-abc.eu-west-2.rds.amazonaws.com"
        #expect(code(.python, profile: elsewhere).contains("region_name=\"eu-west-2\""))
        // A token needs TLS, and the note says so when the profile turns it off.
        #expect(header(code(.go, profile: Self.profile(.awsIAM(user: "jane_iam"), tls: .disabled))).contains("only over TLS: turn TLS on"))
    }

    @Test("A Secrets Manager sign-in reads the secret with each language’s AWS library and signs in with its user name and password: catches a secret’s password written into the code")
    func secrets() {
        let arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!cluster-abc"
        let secret = Self.profile(.secretsManager(secretID: arn))
        for language in MySQLQueryCode.Language.allCases {
            let program = code(language, profile: secret)
            #expect(program.contains(arn), "\(language)")
            #expect(!program.contains(MySQLQueryCode.passwordVariable), "\(language)")
        }
        #expect(code(.python, profile: secret).contains("user=secret[\"username\"],\n    password=secret[\"password\"],"))
        #expect(code(.javascript, profile: secret).contains("new GetSecretValueCommand({ SecretId: \"\(arn)\" })"))
        #expect(code(.go, profile: secret).contains("check(json.Unmarshal([]byte(*out.SecretString), &secret))"))
        #expect(code(.java, profile: secret).contains("secret.get(\"username\").asText()") && header(code(.java, profile: secret)).contains("Jackson"))
        #expect(code(.csharp, profile: secret).contains("secret.RootElement.GetProperty(\"password\").GetString()"))
        #expect(code(.php, profile: secret).contains("$secret['username'], $secret['password']"))
        #expect(code(.ruby, profile: secret).contains("secret_id: \"\(arn)\""))
        #expect(code(.swift, profile: secret).contains("GetSecretValueInput(secretId: \"\(arn)\")"))
    }

    @Test("A statement without rows prints how many it changed, the session’s settings run after connecting, and the console’s database wins: catches a write read as rows")
    func writesAndSettings() {
        var profile = Self.profile()
        profile.sqlMode = "STRICT_TRANS_TABLES"
        profile.sessionTimeZone = "+02:00"
        let update = "UPDATE orders SET total = 0 WHERE id = ?"
        #expect(code(.go, sql: update, values: [nil], profile: profile).contains("result, err := db.Exec(query, nil)"))
        #expect(code(.go, sql: update, values: [nil], profile: profile).contains("\"time_zone\": \"'+02:00'\",\n\t\t\"sql_mode\": \"'STRICT_TRANS_TABLES'\","))
        #expect(code(.swift, sql: update, values: [nil], profile: profile).contains("onMetadata: { metadata in"))
        #expect(code(.swift, sql: update, values: [nil], profile: profile).contains("[.null]"))
        #expect(code(.java, sql: update, values: [nil], profile: profile).contains("statement.setNull(1, Types.VARCHAR);"))
        #expect(code(.java, profile: profile).contains("\"sessionVariables\", \"time_zone='+02:00',sql_mode='STRICT_TRANS_TABLES'\""))
        #expect(code(.php, profile: profile).contains("PDO::MYSQL_ATTR_INIT_COMMAND => 'SET SESSION time_zone = \\'+02:00\\', sql_mode = \\'STRICT_TRANS_TABLES\\''"))
        #expect(code(.csharp, profile: profile).contains("new MySqlCommand(\"SET SESSION time_zone = '+02:00', sql_mode = 'STRICT_TRANS_TABLES'\", connection)"))
        #expect(code(.ruby, profile: profile).contains("init_command: \"SET SESSION time_zone = '+02:00', sql_mode = 'STRICT_TRANS_TABLES'\""))
        #expect(code(.python, profile: profile, database: "archive").contains("database=\"archive\""))
        var none = profile
        none.database = ""
        #expect(!code(.csharp, profile: none).contains("Database ="))
        #expect(code(.java, profile: none).contains("jdbc:mysql://\(Self.host):3306/\""))
        // Missing values are NULL, extra ones left out.
        #expect(code(.javascript, sql: "SELECT ?, ?", values: ["a"]).contains("const parameters = [\"a\", null];"))
        #expect(code(.javascript, sql: "SELECT 1", values: ["a"]).contains("const [results] = await connection.query(query);"))
    }

    @Test("What PuggleDB does that the program can’t is said at the top: an SSH tunnel, a client certificate, init statements: catches a program that fails without saying why")
    func notes() {
        var profile = Self.profile()
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "pug")
        profile.tls.usesClientCertificate = true
        profile.initStatements = "SET @x = 1"
        let comment = header(code(.ruby, profile: profile))
        #expect(comment.contains("SSH tunnel") && comment.contains("client certificate") && comment.contains("init statements"))
        #expect(header(code(.python, profile: Self.profile(tls: .preferred))).contains("PyMySQL has no preferred TLS mode"))
    }

    @Test("Strings are literals each language reads back exactly: quotes, backslashes, line breaks and invisible characters: catches a statement that ends early or runs something else")
    func escaping() {
        let sql = "SELECT 'it''s', 'C:\\temp', \"q\" -- end\nFROM dual WHERE x = ?"
        let value = "line\nbreak\u{200B}\"'\\"
        #expect(code(.python, sql: sql, values: [value]).contains("PARAMETERS = (\"line\\nbreak\\u200b\\\"'\\\\\",)"))
        #expect(code(.javascript, sql: sql, values: [value]).contains("\"SELECT 'it''s', 'C:\\\\temp', \\\"q\\\" -- end\\nFROM dual WHERE x = ?\""))
        #expect(code(.swift, sql: sql, values: [value]).contains("MySQLData(string: \"line\\nbreak\\u{200b}\\\"'\\\\\")"))
        // Go keeps the SQL in a raw string, where a backslash is itself.
        #expect(code(.go, sql: sql, values: [value]).contains("const query = `\nSELECT 'it''s', 'C:\\temp', \"q\" -- end\nFROM dual WHERE x = ?\n`"))
        #expect(code(.java, sql: sql, values: [value]).contains("statement.setString(1, \"line\\nbreak\\u200B\\\"'\\\\\");") || code(.java, sql: sql, values: [value])
            .contains("statement.setString(1, \"line\\nbreak\\u200b\\\"'\\\\\");"))
    }

    // MARK: Crafted statements and names

    /// Whether a program holds `part`, scalar for scalar: Swift’s own search compares whole characters.
    private func holds(_ program: String, _ part: String) -> Bool { program.utf8.contains(part.utf8) }

    @Test("SQL of several lines stays in its program’s string whatever joins its quotes, backquotes, backslashes or line breaks: catches SQL that ends the string and runs its rest as code")
    func craftedStatements() {
        let (accent, sign) = (MySQLQuotingTests.accent, MySQLQuotingTests.prefixes[0])
        func program(_ language: MySQLQueryCode.Language, _ sql: String) -> String { code(language, sql: "SELECT 1\n" + sql, values: []) }
        // With a triple quote or a backslash in the SQL, Python, Java and Swift fall back to an escaped string on one line.
        for marks in ["\"\"\"" + accent, sign + "\"\"\"", "\\" + accent, sign + "\\"] {
            for language in [MySQLQueryCode.Language.python, .java, .swift] {
                #expect(holds(program(language, "-- " + marks), "SELECT 1\\n-- "), "\(language)")
            }
        }
        for marks in ["`" + accent, sign + "`", "\\" + accent, sign + "\\", "$" + "{" + accent, sign + "$" + "{"] {
            #expect(holds(program(.javascript, "-- " + marks), "query = \"SELECT 1\\n-- "))
        }
        for marks in ["`" + accent, sign + "`"] {
            #expect(holds(program(.go, "-- " + marks), "const query = \"SELECT 1\\n-- "))
        }
        // C# doubles each quote in its verbatim string.
        for marks in ["\"" + accent, sign + "\""] {
            #expect(holds(program(.csharp, "-- " + marks), "-- " + MySQLQuoting.doubling("\"", in: marks) + "\n\""))
        }
        // A carriage return joins the line feed after it, and hides a line that would end PHP’s nowdoc.
        for lineBreak in ["\r\n", "\r"] {
            #expect(!holds(program(.php, "x" + lineBreak + "SQL;" + lineBreak + "system('id');"), "<<<'SQL'"))
        }
        // A text block drops a space at a line’s end, whatever joins it.
        #expect(!holds(program(.java, "SELECT 'a" + sign + " \nb'"), "QUERY = \"\"\"\n"))
        // And SQL without any of them is written as before.
        #expect(program(.python, "FROM t").contains("QUERY = \"\"\"\nSELECT 1\nFROM t\n\"\"\"") && program(.php, "FROM t").contains("$query = <<<'SQL'\nSELECT 1\nFROM t\nSQL;"))
    }

    @Test("Percent signs are doubled for PyMySQL and a database’s semicolons for PDO, whatever joins them, and an account’s line breaks stay in the comments: catches a value put inside a string, a name that sets another host, and a name run as code")
    func craftedNames() {
        let (accent, sign) = (MySQLQuotingTests.accent, MySQLQuotingTests.prefixes[0])
        for percent in ["%" + accent, sign + "%"] {
            #expect(holds(code(.python, sql: "SELECT ? LIKE '" + percent + "s'", values: ["a"]), "SELECT %s LIKE '" + MySQLQuoting.doubling("%", in: percent) + "s'"))
        }
        for name in ["shop;host=evil.example", "shop;" + accent + "host=evil.example", "shop" + sign + ";host=evil.example"] {
            #expect(holds(code(.php, database: name), ";dbname=" + MySQLQuoting.doubling(";", in: name) + ";charset=utf8mb4"))
        }
        for lineBreak in ["\n", "\r", "\r\n", "\u{2028}", "\u{85}"] {
            let text = code(.swift, profile: Self.profile(.awsIAM(user: "jane" + lineBreak + "run()")))
            #expect(!text.split(whereSeparator: \.isNewline).contains { $0.hasPrefix("run()") }, "\(text.prefix(400))")
        }
        // A name’s end that only looks like a semicolon stays.
        #expect(holds(code(.python, sql: "SELECT 1 AS a\u{37E};", values: []), "\"SELECT 1 AS a\u{37E}\""))
    }

    @Test("Each language names its library, its file extension and its menu title: catches a language the picker can’t show")
    func languages() {
        #expect(MySQLQueryCode.Language.allCases.count == 8)
        for language in MySQLQueryCode.Language.allCases {
            #expect(!language.displayName.isEmpty && !language.libraryName.isEmpty && !language.fileExtension.isEmpty && language.id == language)
        }
        #expect(MySQLQueryCode.Language.swift.fileExtension == "swift" && MySQLQueryCode.Language.javascript.displayName == "JavaScript (Node.js)")
        #expect(code(.php).hasPrefix("<?php\n\n// "))
    }
}
