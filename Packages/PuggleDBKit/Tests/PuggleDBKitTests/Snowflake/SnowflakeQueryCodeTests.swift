import Foundation
import Testing
@testable import PuggleDBKit

/// Query Code for Snowflake: programs with Snowflake's drivers that sign in the profile's way, secrets from the environment.
@Suite("Snowflake Query Code")
struct SnowflakeQueryCodeTests {
    static func profile(_ authentication: SnowflakeAuthentication = .password, host: String = "", port: Int = 443) -> SnowflakeProfile {
        SnowflakeProfile(name: "Shop", account: "myorg-shop", host: host, port: port, user: "ALICE", authentication: authentication, role: "ANALYST",
                         warehouse: "WH", database: "SHOP", schema: "PUBLIC")
    }

    static func text(_ value: String?) -> RelationalParameter {
        RelationalParameter(value: value, type: SnowflakeColumnTypes.textBind)
    }

    static func code(_ sql: String = "SELECT * FROM ORDERS WHERE ID = ?", _ parameters: [RelationalParameter] = [text("7")],
                     signIn authentication: SnowflakeAuthentication = .password, host: String = "", port: Int = 443,
                     language: SnowflakeQueryCode.Language) -> String {
        SnowflakeQueryCode.generate(sql: sql, parameters: parameters, profile: profile(authentication, host: host, port: port), language: language)
    }

    @Test("Six languages, each with Snowflake's own driver")
    func languages() {
        #expect(SnowflakeQueryCode.Language.allCases.map(\.libraryName)
                == ["snowflake-connector-python", "snowflake-sdk", "Snowflake JDBC", "Snowflake.Data", "gosnowflake", "PDO Snowflake"])
        #expect(SnowflakeQueryCode.Language.allCases.map(\.fileExtension) == ["py", "js", "java", "cs", "go", "php"])
    }

    @Test("A Python program signs in with the password from the environment, binds each ? on the server and prints rows")
    func python() {
        #expect(Self.code(language: .python) == """
        # Set SNOWFLAKE_PASSWORD to the password before running it.

        import os

        import snowflake.connector

        # Binds each ? on the server.
        snowflake.connector.paramstyle = "qmark"

        QUERY = "SELECT * FROM ORDERS WHERE ID = ?"
        PARAMETERS = ("7",)

        connection = snowflake.connector.connect(
            account="myorg-shop",
            user="ALICE",
            password=os.environ["SNOWFLAKE_PASSWORD"],
            role="ANALYST",
            warehouse="WH",
            database="SHOP",
            schema="PUBLIC",
        )
        try:
            cursor = connection.cursor()
            cursor.execute(QUERY, PARAMETERS)
            if cursor.description is None:
                print(f"({cursor.rowcount} rows affected)")
            else:
                columns = [column[0] for column in cursor.description]
                for row in cursor:
                    print(dict(zip(columns, row)))
        finally:
            connection.close()

        """)
    }

    @Test("Every way of signing in, in every language, reads its secrets from the environment")
    func signIns() {
        let cases: [(SnowflakeAuthentication, [SnowflakeQueryCode.Language: [String]])] = [
            (.passwordWithMFA(.passcode), [.python: ["authenticator=\"username_password_mfa\"", "passcode=os.environ[\"SNOWFLAKE_PASSCODE\"]"],
                                           .javascript: ["authenticator: \"USERNAME_PASSWORD_MFA\"", "passcode: process.env.SNOWFLAKE_PASSCODE"],
                                           .java: ["properties.put(\"passcode\", variable(\"SNOWFLAKE_PASSCODE\"));"],
                                           .csharp: ["[\"passcode\"] = Environment.GetEnvironmentVariable(\"SNOWFLAKE_PASSCODE\"),"],
                                           .go: ["Authenticator: sf.AuthTypeUsernamePasswordMFA,", "Passcode:      os.Getenv(\"SNOWFLAKE_PASSCODE\"),"],
                                           .php: [";authenticator=username_password_mfa;", "getenv('SNOWFLAKE_PASSWORD')",
                                                  "$dsn .= \";passcode=\" . str_replace(';', ';;', getenv('SNOWFLAKE_PASSCODE'));"]]),
            (.passwordWithMFA(.push), [.php: [";authenticator=username_password_mfa;", "getenv('SNOWFLAKE_PASSWORD')"]]),
            (.keyPair(keyFileName: "rsa_key.p8"), [.python: ["private_key_file=os.environ[\"SNOWFLAKE_PRIVATE_KEY_FILE\"]"],
                                                   .javascript: ["privateKeyPath: process.env.SNOWFLAKE_PRIVATE_KEY_FILE"],
                                                   .java: ["properties.put(\"private_key_pwd\", passphrase);"],
                                                   .csharp: ["settings[\"private_key_pwd\"] = passphrase;"],
                                                   .go: ["PrivateKey:    privateKey(),", "pkcs8.ParsePKCS8PrivateKeyRSA"],
                                                   .php: ["authenticator=SNOWFLAKE_JWT;priv_key_file="]]),
            (.programmaticAccessToken, [.python: ["password=os.environ[\"SNOWFLAKE_TOKEN\"]"], .javascript: ["password: process.env.SNOWFLAKE_TOKEN"],
                                        .java: ["properties.put(\"password\", variable(\"SNOWFLAKE_TOKEN\"));"],
                                        .csharp: ["new NetworkCredential(\"\", Environment.GetEnvironmentVariable(\"SNOWFLAKE_TOKEN\")).SecurePassword"],
                                        .go: ["Password:  os.Getenv(\"SNOWFLAKE_TOKEN\"),"], .php: ["getenv('SNOWFLAKE_TOKEN')"]]),
            (.browserSSO, [.python: ["authenticator=\"externalbrowser\""], .javascript: ["authenticator: \"EXTERNALBROWSER\"", "connectAsync"],
                           .java: ["\"externalbrowser\""], .csharp: ["\"externalbrowser\""], .go: ["sf.AuthTypeExternalBrowser"],
                           .php: [";authenticator=externalbrowser;", "new PDO($dsn, 'ALICE', \"\", "]]),
            (.oauthAccessToken, [.python: ["authenticator=\"oauth\"", "token=os.environ[\"SNOWFLAKE_TOKEN\"]"], .javascript: ["authenticator: \"OAUTH\""],
                                 .java: ["properties.put(\"token\", variable(\"SNOWFLAKE_TOKEN\"));"], .csharp: ["[\"authenticator\"] = \"oauth\","],
                                 .go: ["Token:         os.Getenv(\"SNOWFLAKE_TOKEN\"),"],
                                 .php: ["can’t sign in with an OAuth access token", "getenv('SNOWFLAKE_TOKEN')"]]),
        ]
        for (authentication, expected) in cases {
            for (language, fragments) in expected {
                let code = Self.code(signIn: authentication, language: language)
                for fragment in fragments {
                    #expect(code.contains(fragment), "\(authentication.displayName), \(language): \(fragment)\n\(code)")
                }
            }
        }
        #expect(!Self.code(signIn: .browserSSO, language: .go).contains("\"os\""))
        // PHP gives way only where its driver can't: an OAuth access token.
        #expect(!Self.code(signIn: .browserSSO, language: .php).contains("getenv"))
        #expect(!Self.code(signIn: .passwordWithMFA(.passcode), language: .php).contains("can’t"))
        #expect(Self.code(signIn: .oauth(SnowflakeOAuthSettings()), language: .php).contains("can’t sign in with an OAuth access token"))
        #expect(!Self.code(signIn: .browserSSO, language: .python).contains("import os"))
        #expect(Self.code(signIn: .keyPair(keyFileName: nil), language: .python).contains("\nimport os\n\nimport snowflake.connector\n"))
        #expect(!Self.code(signIn: .browserSSO, language: .java).contains("static String variable"))
    }

    @Test(":N parameters go as ? in order, missing values as NULL, and of several statements the first runs")
    func parameters() {
        let code = Self.code("SELECT :2, :1, :2;", [Self.text("a"), Self.text(nil)], language: .javascript)
        #expect(code.contains("const QUERY = \"SELECT ?, ?, ?\";") && code.contains("const PARAMETERS = [null, \"a\", null];"))
        let missing = Self.code("UPDATE T SET A = ? WHERE B = ?; DELETE FROM T", [Self.text("x")], language: .java)
        #expect(missing.contains("runs the first") && missing.contains("?2 has no value"))
        #expect(missing.contains("static final String QUERY = \"UPDATE T SET A = ? WHERE B = ?\";"))
        #expect(missing.contains("statement.setString(1, \"x\");") && missing.contains("statement.setNull(2, Types.VARCHAR);"))
        let none = Self.code("SHOW TABLES", [], language: .csharp)
        #expect(!none.contains("parameters") && none.contains("const string Query = \"SHOW TABLES\";"))
        #expect(!none.contains("using System.Data;") && Self.code(language: .csharp).contains("using System.Data;\nusing System.Data.Common;"))
        #expect(Self.code("SELECT ?", [Self.text("it's")], language: .go).contains("rows, err := db.Query(query, \"it's\")"))
    }

    @Test("A host the profile names goes into each driver's settings")
    func hosts() {
        let host = "myorg-shop.privatelink.snowflakecomputing.com"
        #expect(Self.code(host: host, language: .java).contains("\"jdbc:snowflake://\(host)/\""))
        #expect(Self.code(host: host, port: 8443, language: .javascript).contains("accessUrl: \"https://\(host):8443\""))
        #expect(Self.code(host: host, language: .python).contains("    host=\"\(host)\","))
        #expect(Self.code(host: host, language: .go).contains("Host:      \"\(host)\","))
        #expect(Self.code(host: host, language: .php).contains("host=\(host);port=443"))
        #expect(Self.code(language: .java).contains("\"jdbc:snowflake://myorg-shop.snowflakecomputing.com/\""))
        #expect(Self.code(language: .go).contains("\tsf \"github.com/snowflakedb/gosnowflake/v2\"\n"))
    }

    @Test("An SSH tunnel or a proxy is noted, plain HTTP to a host on this Mac goes into each driver's settings, and a ; stays in PHP's DSN values")
    func reaching() {
        func prose(_ code: String) -> String { code.replacingOccurrences(of: "\n// ", with: " ").replacingOccurrences(of: "\n# ", with: " ") }
        func code(_ profile: SnowflakeProfile, _ language: SnowflakeQueryCode.Language) -> String {
            SnowflakeQueryCode.generate(sql: "SELECT 1", parameters: [], profile: profile, language: language)
        }
        var tunneled = Self.profile()
        tunneled.transport = .ssh
        tunneled.ssh = SSHSettings(host: "bastion.example.com", username: "pug")
        tunneled.proxy = ProxySettings(host: "proxy.example.com")
        var proxied = Self.profile()
        proxied.proxy = ProxySettings(kind: .httpConnect, host: "proxy.example.com", port: 3128)
        for language in SnowflakeQueryCode.Language.allCases {
            #expect(prose(code(tunneled, language)).contains("through an SSH tunnel and a proxy; this program connects to it directly"), "\(language)")
            #expect(prose(code(proxied, language)).contains("through the HTTP proxy at proxy.example.com:3128; this program connects to it directly"),
                    "\(language)")
        }
        var local = Self.profile(host: "127.0.0.1", port: 16461)
        local.usesTLS = false
        let settings: [SnowflakeQueryCode.Language: String] = [
            .python: "    protocol=\"http\",", .javascript: "    accessUrl: \"http://127.0.0.1:16461\",", .java: "properties.put(\"ssl\", \"off\");",
            .csharp: "    [\"scheme\"] = \"http\",", .go: "\"http\",", .php: ";host=127.0.0.1;port=16461;protocol=http;",
        ]
        for (language, setting) in settings {
            let program = code(local, language)
            #expect(program.contains(setting) && !program.contains("https"), "\(language)\n\(program)")
            #expect(prose(program).contains("PuggleDB connects to 127.0.0.1:16461 on this Mac over plain HTTP, and so does this program."), "\(language)")
        }
        // Plain HTTP goes only to this Mac: to another host the programs use HTTPS, and PuggleDB refuses plain HTTP.
        var remote = Self.profile(host: "snowflake.example.com")
        remote.usesTLS = false
        #expect(code(remote, .go).contains("\"https\",") && !code(remote, .python).contains("protocol"))
        var semicolons = Self.profile()
        semicolons.database = "shop;host=evil"
        #expect(code(semicolons, .php).contains(";database=shop;;host=evil;schema=PUBLIC'"))
        #expect(Self.code(signIn: .keyPair(keyFileName: nil), language: .php).contains("str_replace(';', ';;', getenv('SNOWFLAKE_PRIVATE_KEY_PASSPHRASE'))"))
    }
}
