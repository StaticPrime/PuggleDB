import Foundation
import Testing
@testable import PuggleDBKit

/// T-SQL batches as programs in eight languages: each connects the profile’s way (secrets from the environment), sends
/// the parameters the batch uses as Unicode text, and prints every result set.
@Suite("SQL Server Query Code", .timeLimit(.minutes(1)))
struct SQLServerQueryCodeTests {
    private static let profile = SQLServerProfile(name: "Shop", host: "db.example.com", port: 1433, database: "shop", authentication: .sqlLogin(user: "app"))
    private static let select = "SELECT id, name\nFROM dbo.Orders\nWHERE total > @total AND name LIKE N'A%' AND note = '@total';"
    private static let parameters = [RelationalParameter(name: "@total", value: "10"), RelationalParameter(name: "@unused", value: "x")]

    private func code(_ language: SQLServerQueryCode.Language, sql: String = select, parameters: [RelationalParameter] = parameters,
                      profile: SQLServerProfile = profile, database: String = "") -> String {
        SQLServerQueryCode.generate(sql: sql, parameters: parameters, profile: profile, database: database, language: language)
    }

    /// The comment at the top of a program, its lines joined back into sentences.
    private func header(_ program: String) -> String {
        let lines = program.split(separator: "\n", omittingEmptySubsequences: false).drop { $0 == "<?php" || $0.isEmpty }
        return lines.prefix { $0.hasPrefix("# ") || $0.hasPrefix("// ") }.map { $0.drop { $0 == "#" || $0 == "/" }.dropFirst() }.joined(separator: " ")
    }

    private func profile(_ authentication: SQLServerAuthentication, encryption: SQLServerEncryption = .mandatory) -> SQLServerProfile {
        var profile = Self.profile
        profile.authentication = authentication
        profile.encryption = encryption
        return profile
    }

    @Test("Python is pyodbc with ? in place of each parameter it uses and every setting brace-quoted when it must be: catches @total inside a string bound as a parameter")
    func python() {
        #expect(code(.python) == """
            import os

            import pyodbc

            QUERY = \"\"\"
            SELECT id, name
            FROM dbo.Orders
            WHERE total > ? AND name LIKE N'A%' AND note = '@total';
            \"\"\"


            def odbc_value(text):
                \"\"\"A connection string value, in braces when a character in it would end or break the setting.\"\"\"
                if any(character in text for character in ";{}=") or text != text.strip():
                    return "{" + text.replace("}", "}}") + "}"
                return text


            settings = {
                "Server": "db.example.com,1433",
                "Database": "shop",
                "UID": "app",
                "PWD": os.environ["MSSQL_PASSWORD"],
                "Encrypt": "Mandatory",
                "TrustServerCertificate": "No",
            }
            connection_string = "Driver={ODBC Driver 18 for SQL Server};" + ";".join(
                f"{key}={odbc_value(value)}" for key, value in settings.items()
            )
            connection = pyodbc.connect(connection_string)
            cursor = connection.cursor()
            cursor.execute(QUERY, "10")
            while True:
                if cursor.description is None:
                    if cursor.rowcount >= 0:
                        print(f"({cursor.rowcount} rows affected)")
                else:
                    columns = [column[0] for column in cursor.description]
                    for row in cursor:
                        print(dict(zip(columns, row)))
                if not cursor.nextset():
                    break
            connection.close()

            """)
    }

    @Test("Python signs in to Microsoft Entra ID with an access token from azure-identity, and with Kerberos as a trusted connection: catches a token sent beside a password")
    func pythonSignIns() {
        let browser = code(.python, profile: profile(.entraInteractive(loginHint: "pug@example.com")))
        #expect(browser.contains("import struct\n\nimport pyodbc\nfrom azure.identity import InteractiveBrowserCredential\n"))
        #expect(browser.contains("token = InteractiveBrowserCredential(login_hint=\"pug@example.com\").get_token(\"https://database.windows.net/.default\")"
            + ".token.encode(\"utf-16-le\")"))
        #expect(browser.contains("connection = pyodbc.connect(connection_string, attrs_before={1256: struct.pack(f\"<I{len(token)}s\", len(token), token)})"))
        #expect(!browser.contains("\"UID\"") && !browser.contains("import os"))
        let principal = code(.python, profile: profile(.entraServicePrincipal(clientID: "client", tenantID: "tenant")))
        #expect(principal.contains("ClientSecretCredential(\"tenant\", \"client\", os.environ[\"MSSQL_CLIENT_SECRET\"])"))
        #expect(code(.python, profile: profile(.entraAccessToken)).contains("token = os.environ[\"MSSQL_ACCESS_TOKEN\"].encode(\"utf-16-le\")"))
        #expect(code(.python, profile: profile(.kerberos(principal: nil))).contains("    \"Trusted_Connection\": \"Yes\",\n"))
        let windows = code(.python, profile: profile(.windows(user: "pug", domain: "CORP")))
        #expect(header(windows).hasPrefix("The ODBC driver signs in to Windows accounts on macOS and Linux with Kerberos rather than NTLM, so this program uses a Kerberos ticket for CORP\\pug."))
        #expect(code(.python, profile: profile(.sqlLogin(user: "app"), encryption: .strict)).contains("\"Encrypt\": \"Strict\",\n}"))
    }

    @Test("JavaScript is mssql with each parameter it uses as NVarChar(MAX) by name, the SQL as written: catches a parameter list with a name the batch doesn’t use")
    func javascript() {
        let text = code(.javascript)
        #expect(text.hasPrefix("const sql = require(\"mssql\");\n\nconst query = `\nSELECT id, name\nFROM dbo.Orders\nWHERE total > @total AND name LIKE N'A%'"))
        #expect(text.contains("  server: \"db.example.com\",\n  port: 1433,\n  database: \"shop\",\n  user: \"app\",\n  password: process.env.MSSQL_PASSWORD,\n"))
        #expect(text.contains("  options: {\n    encrypt: true,\n    trustServerCertificate: false,\n  },\n"))
        #expect(text.contains("      .input(\"total\", sql.NVarChar(sql.MAX), \"10\")\n      .query(query);") && !text.contains("unused"))
        let windows = code(.javascript, profile: profile(.windows(user: "pug", domain: "CORP")))
        #expect(windows.contains("    type: \"ntlm\",\n    options: {\n      domain: \"CORP\",\n      userName: \"pug\",\n      password: process.env.MSSQL_PASSWORD,\n"))
        let device = code(.javascript, profile: profile(.entraDeviceCode, encryption: .strict))
        #expect(device.contains("const { DeviceCodeCredential } = require(\"@azure/identity\");"))
        #expect(device.contains("  const { token } = await credential.getToken(\"https://database.windows.net/.default\");"))
        #expect(device.contains("  config.authentication = { type: \"azure-active-directory-access-token\", options: { token } };"))
        #expect(device.contains("    encrypt: \"strict\",\n  },") && !device.contains("trustServerCertificate"))
        let kerberos = code(.javascript, profile: profile(.kerberos(principal: nil)))
        #expect(header(kerberos) == "tedious can’t sign in with Kerberos here, so this program signs in with a SQL Server login instead: set MSSQL_USER and MSSQL_PASSWORD.")
        #expect(kerberos.contains("  user: process.env.MSSQL_USER,"))
        var named = Self.profile
        named.port = nil
        named.instanceName = "SQLEXPRESS"
        #expect(code(.javascript, profile: named).contains("    instanceName: \"SQLEXPRESS\",") && !code(.javascript, profile: named).contains("port:"))
    }

    @Test("Java is JDBC with ? placeholders in order, a parameter used twice bound twice and NULL as NVARCHAR: catches the second use of a parameter left unbound")
    func java() {
        let text = code(.java, sql: "SELECT @a, @b, @a", parameters: [RelationalParameter(name: "@a", value: "1"), RelationalParameter(name: "b", value: nil)])
        #expect(text.contains("static final String QUERY = \"SELECT ?, ?, ?\";"))
        #expect(text.contains("            statement.setString(1, \"1\");\n            statement.setNull(2, Types.NVARCHAR);\n            statement.setString(3, \"1\");"))
        #expect(text.contains("import java.sql.Types;") && text.contains("String url = \"jdbc:sqlserver://db.example.com:1433\";"))
        #expect(text.contains("        properties.setProperty(\"databaseName\", \"shop\");\n        properties.setProperty(\"user\", \"app\");"))
        #expect(text.contains("        String passwordValue = System.getenv(\"MSSQL_PASSWORD\");"))
        #expect(text.contains("        properties.setProperty(\"encrypt\", \"true\");\n        properties.setProperty(\"trustServerCertificate\", \"false\");"))
        #expect(code(.java).contains("    static final String QUERY = \"\"\"\n            SELECT id, name\n            FROM dbo.Orders\n"))
        let kerberos = code(.java, profile: profile(.kerberos(principal: "pug@CORP.EXAMPLE")))
        #expect(kerberos.contains("\"integratedSecurity\", \"true\"") && kerberos.contains("\"authenticationScheme\", \"JavaKerberos\""))
        let token = code(.java, profile: profile(.entraAccessToken))
        #expect(token.contains("        String accessTokenValue = System.getenv(\"MSSQL_ACCESS_TOKEN\");"))
        #expect(header(code(.java, profile: profile(.entraDeviceCode))).hasPrefix("The JDBC driver signs in to Microsoft Entra ID in the browser rather than with a device code."))
        var named = Self.profile
        named.port = nil
        named.instanceName = "SQLEXPRESS"
        #expect(code(.java, profile: named).contains("String url = \"jdbc:sqlserver://db.example.com\\\\SQLEXPRESS\";"))
    }

    @Test("C# is Microsoft.Data.SqlClient with each parameter as NVarChar(max) by name, and Entra sign-ins its own: catches an access token set after the connection opens")
    func csharp() {
        let text = code(.csharp)
        #expect(text.contains("using System.Data;\nusing Microsoft.Data.SqlClient;\n\nconst string query = @\"\nSELECT id, name\n"))
        #expect(text.contains("    DataSource = \"db.example.com,1433\",\n    InitialCatalog = \"shop\",\n    UserID = \"app\","))
        #expect(text.contains("    Password = Environment.GetEnvironmentVariable(\"MSSQL_PASSWORD\") ?? \"\","))
        #expect(text.contains("    Encrypt = SqlConnectionEncryptOption.Mandatory,\n    TrustServerCertificate = false,"))
        #expect(text.contains("command.Parameters.Add(new SqlParameter(\"@total\", SqlDbType.NVarChar, -1) { Value = \"10\" });"))
        let token = code(.csharp, profile: profile(.entraAccessToken))
        #expect(token.contains("await using var connection = new SqlConnection(builder.ConnectionString);\n"
            + "connection.AccessToken = Environment.GetEnvironmentVariable(\"MSSQL_ACCESS_TOKEN\");\nawait connection.OpenAsync();"))
        #expect(code(.csharp, profile: profile(.entraDeviceCode)).contains("Authentication = SqlAuthenticationMethod.ActiveDirectoryDeviceCodeFlow,"))
        #expect(code(.csharp, profile: profile(.kerberos(principal: nil))).contains("    IntegratedSecurity = true,"))
        #expect(!code(.csharp, parameters: []).contains("using System.Data;"))
    }

    @Test("Go is go-mssqldb with named parameters and a URL built by net/url, so a password with @ or / survives: catches a DSN broken by its password")
    func go() {
        let text = code(.go)
        #expect(text.contains("\tsettings.Set(\"database\", \"shop\")\n\tsettings.Set(\"encrypt\", \"true\")\n\tsettings.Set(\"TrustServerCertificate\", \"false\")"))
        #expect(text.contains("\t\tUser:     url.UserPassword(\"app\", os.Getenv(\"MSSQL_PASSWORD\")),\n\t\tHost:     \"db.example.com:1433\","))
        #expect(text.contains("\trows, err := db.Query(query, sql.Named(\"total\", \"10\"))") && text.contains("\t_ \"github.com/microsoft/go-mssqldb\""))
        let principal = code(.go, profile: profile(.entraServicePrincipal(clientID: "client", tenantID: "tenant")))
        // The imports in the order gofmt sorts them.
        #expect(principal.contains("\t_ \"github.com/microsoft/go-mssqldb\"\n\t\"github.com/microsoft/go-mssqldb/azuread\"\n)\n"))
        #expect(principal.contains("settings.Set(\"fedauth\", \"ActiveDirectoryServicePrincipal\")"))
        #expect(principal.contains("url.UserPassword(\"client@tenant\", os.Getenv(\"MSSQL_CLIENT_SECRET\"))") && principal.contains("sql.Open(azuread.DriverName, "))
        let token = code(.go, profile: profile(.entraAccessToken))
        #expect(token.contains("\tmssql \"github.com/microsoft/go-mssqldb\"") && token.contains("mssql.NewAccessTokenConnector(address.String(), "))
        #expect(code(.go, profile: profile(.windows(user: "pug", domain: "CORP"))).contains("url.UserPassword(`CORP\\pug`, os.Getenv(\"MSSQL_PASSWORD\"))"))
        let update = code(.go, sql: "DELETE FROM t WHERE id = @id", parameters: [RelationalParameter(name: "@id", value: "1")])
        #expect(update.contains("\tresult, err := db.Exec(query, sql.Named(\"id\", \"1\"))\n\tcheck(err)\n\tcount, err := result.RowsAffected()"))
        #expect(update.contains("\tfmt.Printf(\"(%d rows affected)\\n\", count)\n}\n\nfunc check(err error) {") && !update.contains("rows.Next()"))
    }

    @Test("Ruby is TinyTDS, which can’t bind parameters, so they go through sp_executesql with quotes doubled: catches a value with a quote that breaks out of its string")
    func ruby() {
        let text = code(.ruby)
        #expect(text.contains("QUERY = <<~'SQL'\n  SELECT id, name\n  FROM dbo.Orders\n  WHERE total > @total AND name LIKE N'A%' AND note = '@total';\nSQL\n"))
        #expect(text.contains("PARAMETERS = { \"@total\" => \"10\" }.freeze"))
        #expect(text.contains("  result = client.execute(\"EXEC sp_executesql N'#{client.escape(QUERY)}', N'#{declarations}', #{values}\")"))
        #expect(text.contains("  host: \"db.example.com\",\n  port: 1433,\n  database: \"shop\",\n  username: \"app\",\n  password: ENV[\"MSSQL_PASSWORD\"],\n)"))
        #expect(code(.ruby, sql: "SELECT 1", parameters: []).contains("  result = client.execute(QUERY)"))
        let entra = code(.ruby, profile: profile(.entraInteractive(loginHint: nil)))
        #expect(header(entra).hasPrefix("TinyTDS can’t sign in to Microsoft Entra ID in the browser here, so this program signs in with a SQL Server login instead"))
        #expect(entra.contains("  username: ENV[\"MSSQL_USER\"],"))
    }

    @Test("PHP is PDO_SQLSRV with ? placeholders in a nowdoc, its comments after the opening tag: catches $ in SQL read as a PHP variable")
    func php() {
        let text = code(.php)
        #expect(text.hasPrefix("<?php\n\n$query = <<<'SQL'\nSELECT id, name\nFROM dbo.Orders\nWHERE total > ? AND name LIKE N'A%' AND note = '@total';\nSQL;\n"))
        #expect(text.contains("$dsn = 'sqlsrv:Server=db.example.com,1433;Database=shop;Encrypt=yes;TrustServerCertificate=no';"))
        #expect(text.contains("$pdo = new PDO($dsn, 'app', getenv('MSSQL_PASSWORD') ?: null, [") && text.contains("$statement->execute(['10']);"))
        #expect(code(.php, profile: profile(.kerberos(principal: nil))).contains("$pdo = new PDO($dsn, null, null, ["))
        let token = code(.php, profile: profile(.entraAccessToken))
        #expect(token.hasPrefix("<?php\n\n// ") && header(token).hasPrefix("PDO_SQLSRV can’t sign in with a Microsoft Entra ID access token here"))
        var odd = Self.profile
        odd.database = "a;b"
        #expect(code(.php, profile: odd).contains("Database={a;b};"))
    }

    @Test("Rust is Tiberius with @P1… in place of parameters, a NULL written in place, and the Browser’s feature for a named instance: catches a NULL bound as text")
    func rust() {
        let text = code(.rust)
        #expect(text.contains("const QUERY: &str = r#\"SELECT id, name\nFROM dbo.Orders\nWHERE total > @P1 AND name LIKE N'A%' AND note = '@total';\"#;"))
        #expect(text.contains("    let password = std::env::var(\"MSSQL_PASSWORD\").unwrap_or_default();\n"
            + "    config.authentication(AuthMethod::sql_server(\"app\", password));"))
        #expect(text.contains("    let results = client.query(QUERY, &[&\"10\"]).await?.into_results().await?;"))
        #expect(text.contains("    config.encryption(EncryptionLevel::Required);") && text.contains("let tcp = TcpStream::connect(config.get_addr()).await?;"))
        let nulls = code(.rust, sql: "UPDATE t SET a = @a WHERE b = @b", parameters: [RelationalParameter(name: "@a", value: nil), RelationalParameter(name: "@b", value: "2")])
        #expect(nulls.contains("const QUERY: &str = r#\"UPDATE t SET a = NULL WHERE b = @P1\"#;"))
        #expect(nulls.contains("    let result = client.execute(QUERY, &[&\"2\"]).await?;"))
        var named = Self.profile
        named.port = nil
        named.instanceName = "SQLEXPRESS"
        let browser = code(.rust, profile: named)
        #expect(browser.contains("tiberius (with \"sql-browser-tokio\").") && browser.contains("use tiberius::{AuthMethod, Client, Config, EncryptionLevel, SqlBrowser};"))
        #expect(browser.contains("    config.instance_name(\"SQLEXPRESS\");") && browser.contains("TcpStream::connect_named(&config).await?"))
        #expect(code(.rust, profile: profile(.kerberos(principal: nil))).contains("tiberius (with \"integrated-auth-gssapi\").") )
    }

    @Test("Parameters are found outside strings, quoted names and comments, matched whatever their case, each once in order of first use: catches @x in a comment bound")
    func parameters() {
        let sql = "SELECT @B, '@a', [@a], \"@a\", @a -- @c\n/* @c */ FROM t WHERE x = @@ROWCOUNT AND y = @b"
        let used = SQLServerQueryCodeSQL.used(sql, given: [RelationalParameter(name: "@a", value: "1"), RelationalParameter(name: "b", value: nil),
                                                           RelationalParameter(name: "@c", value: "3"), RelationalParameter(value: "4")])
        #expect(used.map(\.name) == ["@b", "@a"] && used.map(\.value) == [nil, "1"])
        let rewritten = SQLServerQueryCodeSQL.rewritten(sql, parameters: ["@a", "@b"]) { _ in "?" }
        #expect(rewritten.sql == "SELECT ?, '@a', [@a], \"@a\", ? -- @c\n/* @c */ FROM t WHERE x = @@ROWCOUNT AND y = ?")
        #expect(rewritten.order == ["@b", "@a", "@b"])
        #expect(SQLServerQueryCodeSQL.returnsRows("-- note\nSELECT 1") && SQLServerQueryCodeSQL.returnsRows("EXEC dbo.usp_orders"))
        #expect(!SQLServerQueryCodeSQL.returnsRows("WITH x AS (SELECT 1 AS a) DELETE FROM t WHERE a IN (SELECT a FROM x)"))
        #expect(!SQLServerQueryCodeSQL.returnsRows("UPDATE t SET a = 1"))
    }

    @Test("A batch with GO lines gets a comment saying the server won’t take it as one batch: catches a program that fails with a syntax error near GO")
    func batchSeparators() {
        let text = code(.python, sql: "SELECT 1\nGO\nSELECT 2", parameters: [])
        #expect(header(text) == "The SQL has GO lines, which only a client splits batches on: sent as one batch, the server refuses it, so run each batch on its own.")
        #expect(SQLServerQueryCodeSQL.hasBatchSeparators("SELECT 1\n  go 5\n") && !SQLServerQueryCodeSQL.hasBatchSeparators("SELECT 1 AS go\nGOTO done"))
    }

    @Test("Every language names its display name, file extension and library, and no program holds a secret: catches a password written into the code")
    func languages() {
        #expect(SQLServerQueryCode.Language.allCases.map(\.fileExtension) == ["py", "js", "java", "cs", "go", "rb", "php", "rs"])
        #expect(SQLServerQueryCode.Language.allCases.map(\.rawValue) == ["python", "javascript", "java", "csharp", "go", "ruby", "php", "rust"])
        #expect(SQLServerQueryCode.Language.csharp.libraryName == "Microsoft.Data.SqlClient" && SQLServerQueryCode.Language.go.displayName == "Go")
        for language in SQLServerQueryCode.Language.allCases {
            let text = code(language, database: "other")
            #expect(text.contains("other") && !text.contains("\"shop\"") && !text.contains("'shop'"), "\(language)")
            #expect(text.contains(SQLServerQueryCode.passwordVariable), "\(language)")
        }
    }

    // MARK: Joined marks

    @Test("SQL of several lines stays in its program’s string whatever joins its quotes, backquotes or backslashes: catches SQL that ends the string and runs its rest as code")
    func joinedQuotes() {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        /// The line or lines a program states its SQL in.
        func statement(_ language: SQLServerQueryCode.Language, _ sql: String) -> String {
            code(language, sql: "SELECT 1\n" + sql + "\n", parameters: [])
        }
        for quotes in ["\"\"\"" + accent, sign + "\"\"\"", "\\" + accent, sign + "\\"] {
            // With a triple quote or a backslash in the SQL, Python and Java fall back to an escaped string on one line.
            #expect(!statement(.python, "-- " + quotes).utf8.contains("QUERY = \"\"\"\n".utf8) && statement(.python, "-- " + quotes).utf8.contains("SELECT 1\\n-- ".utf8))
            #expect(!statement(.java, "-- " + quotes).utf8.contains("QUERY = \"\"\"\n".utf8) && statement(.java, "-- " + quotes).utf8.contains("SELECT 1\\n-- ".utf8))
        }
        for quotes in ["`" + accent, sign + "`", "\\" + accent, "$" + "{" + accent] {
            #expect(statement(.javascript, "-- " + quotes).utf8.contains("query = \"SELECT 1\\n-- ".utf8), "\(quotes)")
        }
        for quotes in ["`" + accent, sign + "`"] {
            #expect(statement(.go, "-- " + quotes).utf8.contains("const query = \"SELECT 1\\n-- ".utf8))
        }
        // C# doubles each quote in its verbatim string, and Rust’s raw string has enough #s.
        for quotes in ["\"" + accent, sign + "\""] {
            #expect(statement(.csharp, "-- " + quotes).utf8.contains(("-- " + SQLServerJoinedMarks.doubling("\"", in: quotes) + "\n\"").utf8))
        }
        for quotes in ["\"#" + accent, sign + "\"#"] {
            #expect(statement(.rust, "-- " + quotes).utf8.contains("r##\"SELECT 1".utf8))
        }
        // A trailing space a text block would drop is seen through a joining mark, and a carriage return in Go’s SQL too.
        #expect(statement(.java, "SELECT 2 " + accent + "\nFROM t").utf8.contains("QUERY = \"\"\"\n".utf8))
        #expect(statement(.go, "SELECT 2\r\nFROM t").utf8.contains("const query = \"SELECT 1\\n".utf8))
        // A carriage return joins the line break after it, and hides a line that would end PHP’s nowdoc.
        #expect(!statement(.php, "x\r\nSQL;\nsystem('x');").utf8.contains("<<<'SQL'".utf8))
        // And SQL without any of them is written as before.
        #expect(statement(.python, "FROM t").contains("QUERY = \"\"\"\nSELECT 1\nFROM t\n\"\"\"") && statement(.javascript, "FROM t").contains("`\nSELECT 1\nFROM t\n`"))
    }

    @Test("A setting’s text stays in its string or braces whatever joins its quotes, and an account’s line break stays in its comment: catches a name that ends the string and runs its rest as code")
    func joinedSettings() {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        let database = "a\\\"" + accent + "; Run(); //"
        let csharp = code(.csharp, sql: "SELECT 1", parameters: [], database: database)
        #expect(csharp.utf8.contains(("@\"a\\\"\"" + accent + "; Run(); //\"").utf8))
        for value in ["a}" + accent + "b", "a" + sign + "}b", "a;" + accent, "a" + sign + ";", "a" + sign + "="] {
            let php = code(.php, sql: "SELECT 1", parameters: [], database: value)
            #expect(php.utf8.contains(("Database={" + SQLServerJoinedMarks.doubling("}", in: value) + "}").utf8), "\(value)")
        }
        for language in [SQLServerQueryCode.Language.python, .csharp] {
            for lineBreak in ["\n", "\r", "\r\n", "\u{2028}", "\u{85}"] {
                let text = code(language, sql: "SELECT 1", parameters: [], profile: profile(.windows(user: "pug" + lineBreak + "run()", domain: "CORP")))
                let lines = text.split { $0.isNewline }
                #expect(!lines.contains { $0.hasPrefix("run()") }, "\(text.prefix(300))")
            }
        }
    }
}
