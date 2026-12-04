import Foundation
import Testing
@testable import PuggleDBKit

/// SQL statements as programs in eight languages. Each program's form here was run against PostgreSQL 17 with its
/// library (psycopg 3, node-postgres, JDBC, Npgsql, pgx v5, pg, PDO and tokio-postgres) when it was written.
@Suite("PostgreSQL Query Code")
struct PGQueryCodeTests {
    private static let profile = PostgresProfile(name: "Shop", hosts: [PostgresHost(host: "db.example.com", port: 5433)], database: "postgres",
                                                 username: "app", sslMode: .require)
    private static let select = "SELECT id, name\nFROM orders\nWHERE total > $1 AND name LIKE 'A%' AND data ? 'a';"

    private func code(_ language: PGQueryCode.Language, sql: String = select, parameters: [String?] = ["10"],
                      profile: PostgresProfile = profile) -> String {
        PGQueryCode.generate(sql: sql, parameters: parameters, profile: profile, database: "shop", language: language)
    }

    @Test("Python is psycopg 3 with %s placeholders, every % doubled, and dict rows: catches LIKE 'A%' read as a placeholder")
    func python() {
        #expect(code(.python) == """
            import os

            import psycopg
            from psycopg.rows import dict_row

            QUERY = \"\"\"
            SELECT id, name
            FROM orders
            WHERE total > %s AND name LIKE 'A%%' AND data ? 'a'
            \"\"\"

            with psycopg.connect(
                host="db.example.com",
                port=5433,
                dbname="shop",
                user="app",
                password=os.environ["PGPASSWORD"],
                sslmode="require",
                row_factory=dict_row,
            ) as conn:
                cursor = conn.execute(QUERY, ("10",))
                if cursor.description is None:
                    print(cursor.statusmessage)
                else:
                    for row in cursor:
                        print(row)

            """)
        // A parameter used twice, or out of order, is named; without parameters nothing is doubled.
        let repeated = code(.python, sql: "SELECT $2, $1, $2", parameters: ["a", nil])
        #expect(repeated.contains("QUERY = \"SELECT %(p2)s, %(p1)s, %(p2)s\""))
        #expect(repeated.contains("cursor = conn.execute(QUERY, {\"p1\": \"a\", \"p2\": None})"))
        let plain = code(.python, sql: "SELECT '100%'", parameters: [])
        #expect(plain.contains("QUERY = \"SELECT '100%'\"") && plain.contains("cursor = conn.execute(QUERY)\n"))
    }

    @Test("JavaScript is node-postgres with $n parameters as they are: catches a parameter list longer than the statement takes")
    func javascript() {
        let text = code(.javascript, parameters: ["10", "unused"])
        #expect(text.hasPrefix("const { Client } = require(\"pg\");\n\nconst query = `\nSELECT id, name\nFROM orders\nWHERE total > $1 AND name LIKE 'A%' AND data ? 'a'\n`;\n"))
        #expect(text.contains("  password: process.env.PGPASSWORD,\n  ssl: { rejectUnauthorized: false },\n});"))
        #expect(text.contains("    const result = await client.query(query, [\"10\"]);"))
        // A template literal is never used for text it would read differently.
        #expect(code(.javascript, sql: "SELECT '${x}'\n, 1", parameters: []).contains("const query = \"SELECT '${x}'\\n, 1\";"))
    }

    @Test("Java is JDBC with ? placeholders in order, a ? operator doubled, and untyped parameters: catches jsonb's ? taken for a placeholder")
    func java() {
        let text = code(.java, sql: "SELECT $2, $1 FROM t WHERE data ? 'k' AND note = '$1?'", parameters: ["a", nil])
        #expect(text.contains("static final String QUERY = \"SELECT ?, ? FROM t WHERE data ?? 'k' AND note = '$1?'\";"))
        #expect(text.contains("            statement.setNull(1, Types.OTHER);\n            statement.setString(2, \"a\");"))
        #expect(text.contains("properties.setProperty(\"stringtype\", \"unspecified\");"))
        #expect(text.contains("String url = \"jdbc:postgresql://db.example.com:5433/shop\";"))
        #expect(code(.java).contains("    static final String QUERY = \"\"\"\n            SELECT id, name\n            FROM orders\n"))
        #expect(code(.java, profile: PostgresProfile(hosts: [PostgresHost(host: "::1")])).contains("jdbc:postgresql://[::1]:5432/shop"))
    }

    @Test("C# is Npgsql with $n parameters sent as Unknown: catches a text parameter compared with a numeric column")
    func csharp() {
        let text = code(.csharp, parameters: [nil])
        #expect(text.contains("const string query = @\"\nSELECT id, name\nFROM orders\n"))
        #expect(text.contains("command.Parameters.Add(new NpgsqlParameter { Value = DBNull.Value, NpgsqlDbType = NpgsqlDbType.Unknown });"))
        #expect(text.contains("    SslMode = SslMode.Require,"))
        #expect(code(.csharp, sql: "SELECT \"Name\" FROM t\nWHERE x", parameters: []).contains("@\"\nSELECT \"\"Name\"\" FROM t\nWHERE x\n\";"))
    }

    @Test("Go is pgx v5 with the simple protocol, so text parameters fit any column: catches a string sent where pgx wants an int")
    func go() {
        let text = code(.go, parameters: ["10"])
        #expect(text.contains("config, err := pgx.ParseConfig(\"host=db.example.com port=5433 dbname=shop user=app sslmode=require\")"))
        #expect(text.contains("rows, err := conn.Query(ctx, query, pgx.QueryExecModeSimpleProtocol, \"10\")"))
        #expect(text.contains("const query = `\nSELECT id, name\n"))
        let spaced = code(.go, profile: PostgresProfile(hosts: [PostgresHost(host: "db")], username: "o'neil"))
        #expect(spaced.contains("pgx.ParseConfig(`host=db port=5432 dbname=shop user='o\\'neil' sslmode=prefer`)"))
    }

    @Test("Ruby is the pg gem with exec_params, and its SQL in a heredoc that reads it as written: catches #{} in SQL run as Ruby")
    func ruby() {
        let text = code(.ruby, sql: "SELECT '#{x}', $1\nFROM t")
        #expect(text.contains("QUERY = <<~'SQL'\n  SELECT '#{x}', $1\n  FROM t\nSQL\n"))
        #expect(text.contains("  result = connection.exec_params(QUERY, [\"10\"])"))
        #expect(code(.ruby, sql: "SELECT 1", parameters: []).contains("  result = connection.exec(QUERY)"))
    }

    @Test("PHP is PDO with ? placeholders and its SQL in a nowdoc: catches $1 in SQL read as a PHP variable")
    func php() {
        let text = code(.php)
        #expect(text.hasPrefix("<?php\n\n$query = <<<'SQL'\nSELECT id, name\nFROM orders\nWHERE total > ? AND name LIKE 'A%' AND data ?? 'a'\nSQL;\n"))
        #expect(text.contains("$dsn = 'pgsql:host=db.example.com;port=5433;dbname=shop;sslmode=require';"))
        #expect(text.contains("$pdo = new PDO($dsn, 'app', getenv(\"PGPASSWORD\") ?: null, ["))
        #expect(text.contains("$statement->execute(['10']);"))
    }

    @Test("PHP names a database with a semicolon in PGDATABASE, as PDO turns every semicolon in a DSN into a space: catches a program that asks for another database")
    func phpSemicolonDatabase() {
        var profile = Self.profile
        profile.database = "my db's; x"
        let text = PGQueryCode.generate(sql: "SELECT 1", parameters: [], profile: profile, database: "", language: .php)
        #expect(text.contains("\n// PDO turns every semicolon in a DSN into a space, so the database’s name goes to libpq in PGDATABASE.\n"
            + "putenv('PGDATABASE=my db\\'s; x');\n$dsn = 'pgsql:host=db.example.com;port=5433;sslmode=require';\n"))
        #expect(!text.contains("dbname="))
        profile.database = "my db's x"
        let spaced = PGQueryCode.generate(sql: "SELECT 1", parameters: [], profile: profile, database: "", language: .php)
        #expect(spaced.contains("$dsn = 'pgsql:host=db.example.com;port=5433;dbname=\\'my db\\\\\\'s x\\';sslmode=require';") && !spaced.contains("putenv"))
    }

    @Test("PHP writes dollar-quoted strings as E'…' strings and a space after a colon PDO would take for a :name placeholder: catches PDO reading a ?, a quote or a comment inside a dollar quote, or the 2 of [:2], as part of the statement")
    func phpDollarQuotesAndColons() {
        let sql = "SELECT $$body ? $1$$, $q$it's \\ -- $$ :x$q$, $1::text, $$$$, a[:2], a[1:2], a[ :n], a[f(1):_b], a[$1:$2], 'p:q', \"r:s\", $tag$ unclosed"
        let pdo = PGQueryCodeSQL.pdo(sql)
        #expect(pdo.sql == "SELECT E'body ? $1', E'it''s \\\\ -- $$ :x', ?::text, E'', a[: 2], a[1:2], a[ : n], a[f(1): _b], a[?:?], 'p:q', \"r:s\", $tag$ unclosed")
        #expect(pdo.order == [1, 1, 2] && pdo.dollarQuotes && pdo.colons)
        let plain = PGQueryCodeSQL.pdo("SELECT a[1:2], x::int, $1 ? 'k'")
        #expect(plain.sql == "SELECT a[1:2], x::int, ? ?? 'k'" && !plain.dollarQuotes && !plain.colons)

        let text = code(.php, sql: "SELECT $$a ? b$$ AS body,\n  x[:2] AS head", parameters: [])
        #expect(text.hasPrefix("<?php\n\n// PDO doesn’t read dollar-quoted strings as PostgreSQL does, so they’re written as E'…' strings.\n"
            + "// A space after a colon keeps PDO from taking what follows for a :name placeholder.\n"
            + "$query = <<<'SQL'\nSELECT E'a ? b' AS body,\n  x[: 2] AS head\nSQL;\n"))
        #expect(text.contains("$statement->execute([]);"))
        #expect(!code(.php).contains("// PDO doesn’t") && !code(.php).contains("// A space after"))
    }

    @Test("PHP writes a string or quoted name with a backslash right before a quote as an E'…' string or U&\"…\" name of the same text, its backslashes doubled, with the parts a string continues with on later lines: catches PDO before PHP 8.4 reading the backslash as escaping the quote and reading on past the string")
    func phpBackslashBeforeQuote() {
        let sql = "SELECT 'C:\\' AS path, $1::text, x LIKE 'a\\_%' ESCAPE '\\', 'it\\''s', 'a\\\\', E'e\\'s', U&'\\0041', N'n\\', "
            + "'one\\'\n  -- note\n  'two\\', \"w\\\", DATE'2026-12-03\\', 'last', $2"
        let pdo = PGQueryCodeSQL.pdo(sql)
        #expect(pdo.sql == "SELECT E'C:\\\\' AS path, ?::text, x LIKE 'a\\_%' ESCAPE E'\\\\', E'it\\\\''s', 'a\\\\', E'e\\'s', U&'\\0041', NCHAR E'n\\\\', "
            + "E'one\\\\'\n  -- note\n  'two\\\\', U&\"w\\\\\", DATE E'2026-12-03\\\\', 'last', ?")
        #expect(pdo.order == [1, 2] && pdo.backslashes && !pdo.dollarQuotes && !pdo.colons)
        // Continued past a line comment before the line break, as PostgreSQL reads it; not after a comma.
        #expect(PGQueryCodeSQL.pdo("SELECT 'a' -- x\n'b\\', 'e\\',\n'f\\\\'").sql == "SELECT E'a' -- x\n'b\\\\', E'e\\\\',\n'f\\\\'")
        let plain = PGQueryCodeSQL.pdo("SELECT 'a\\\\', E'b\\'c', 'd\\e', \"f\\\\\"")
        #expect(plain.sql == "SELECT 'a\\\\', E'b\\'c', 'd\\e', \"f\\\\\"" && !plain.backslashes)

        let text = code(.php, sql: "SELECT 'C:\\' AS path,\n  1", parameters: [])
        #expect(text.hasPrefix("<?php\n\n// PDO before PHP 8.4 reads a backslash before a quote as an escape, so a string or quoted name with one is\n"
            + "// written as E'…' or U&\"…\" with its backslashes doubled.\n$query = <<<'SQL'\nSELECT E'C:\\\\' AS path,\n  1\nSQL;\n"))
        #expect(!code(.php).contains("// PDO before PHP 8.4"))
    }

    @Test("PHP writes a national string with a backslash right before a quote, N'…' or n'…', as NCHAR E'…' of the same text, its backslashes doubled with those of the parts it continues with: catches PDO before PHP 8.4 reading on past an N'…' string")
    func phpNationalStringBackslash() {
        let pdo = PGQueryCodeSQL.pdo("SELECT N'C:\\' AS path, n'it\\''s', $1::text, N'one\\'\n  'two\\', N'a\\\\', N'b\\c', N'd'")
        #expect(pdo.sql == "SELECT NCHAR E'C:\\\\' AS path, nchar E'it\\\\''s', ?::text, NCHAR E'one\\\\'\n  'two\\\\', N'a\\\\', N'b\\c', N'd'")
        #expect(pdo.order == [1] && pdo.backslashes)
        // E'…', B'…' and X'…' stay as written, and a type name ending in N isn't a national string's prefix.
        #expect(PGQueryCodeSQL.pdo("SELECT E'e\\'s', B'1', X'1F', JSON'x\\'").sql == "SELECT E'e\\'s', B'1', X'1F', JSON E'x\\\\'")
        let text = code(.php, sql: "SELECT N'C:\\' AS path,\n  1", parameters: [])
        #expect(text.contains("// PDO before PHP 8.4 reads a backslash before a quote") && text.contains("<<<'SQL'\nSELECT NCHAR E'C:\\\\' AS path,\n  1\nSQL;\n"))
    }

    @Test("PHP writes each backslash of a U&'…' string or U&\"…\" name with one right before a quote as its UESCAPE character and 005C, in every part, and leaves out a UESCAPE '\\': catches PDO before PHP 8.4 reading on past U&'C:\\' UESCAPE '!', or past the '\\' of UESCAPE '\\'")
    func phpUnicodeEscapeBackslash() {
        let pdo = PGQueryCodeSQL.pdo("SELECT U&'C:\\' UESCAPE '!' AS path, u&'it\\''s' uescape '#', $1::text, U&'one\\'\n  'two\\' -- note\n  UESCAPE '!', "
            + "U&\"w\\\" UESCAPE '!', U&'d!0061\\\\' UESCAPE '!', U&'a\\'")
        #expect(pdo.sql == "SELECT U&'C:!005C' UESCAPE '!' AS path, u&'it#005C''s' uescape '#', ?::text, U&'one!005C'\n  'two!005C' -- note\n  UESCAPE '!', "
            + "U&\"w!005C\" UESCAPE '!', U&'d!0061\\\\' UESCAPE '!', U&'a\\'")
        #expect(pdo.order == [1] && pdo.unicodeEscapes && !pdo.backslashes && !pdo.defaultEscapes)
        // UESCAPE '\' names the escape character the string or name has anyway; the line break ending a comment stays.
        let left = PGQueryCodeSQL.pdo("SELECT U&'d\\0061t\\+000061' UESCAPE '\\' AS data, U&\"\\0061\" -- name\nUESCAPE '\\', 'C:\\'")
        #expect(left.sql == "SELECT U&'d\\0061t\\+000061' AS data, U&\"\\0061\" -- name\n, E'C:\\\\'")
        #expect(left.defaultEscapes && left.backslashes && !left.unicodeEscapes)

        let text = code(.php, sql: "SELECT U&'C:\\' UESCAPE '!' AS path,\n  U&'x' UESCAPE '\\'", parameters: [])
        #expect(text.hasPrefix("<?php\n\n// PDO before PHP 8.4 reads a backslash before a quote as an escape, so in a U&'…' string or U&\"…\" name with\n"
            + "// UESCAPE each backslash is written as that escape character and 005C.\n"
            + "// PDO before PHP 8.4 reads '\\' as a string that doesn’t end, so UESCAPE '\\' is left out: a U&'…' string or\n"
            + "// U&\"…\" name has the backslash as its escape character without it.\n"
            + "$query = <<<'SQL'\nSELECT U&'C:!005C' UESCAPE '!' AS path,\n  U&'x'\nSQL;\n"))
    }

    @Test("PHP writes the backslashes of a U&'…' string or U&\"…\" name whose UESCAPE names its character with an E'…' or dollar-quoted string, as PostgreSQL 13 and later take, as it writes them for a plain one: catches PDO before PHP 8.4 reading on past U&'C:\\' UESCAPE E'!'")
    func phpUnicodeEscapeStringForms() {
        let pdo = PGQueryCodeSQL.pdo("SELECT U&'C:\\' UESCAPE E'!' AS a, U&\"w\\\" uescape /* c */ e'\\#' AS b, U&'D:\\' UESCAPE $$!$$ AS c, $1::text, "
            + "U&'E:\\' UESCAPE $t$~$t$, U&'F:\\' UESCAPE E'\\x21', U&'G:\\' UESCAPE E'\\041', U&'H:\\' UESCAPE E'\\u0021'")
        #expect(pdo.sql == "SELECT U&'C:!005C' UESCAPE E'!' AS a, U&\"w#005C\" uescape /* c */ e'\\#' AS b, U&'D:!005C' UESCAPE E'!' AS c, ?::text, "
            + "U&'E:~005C' UESCAPE E'~', U&'F:!005C' UESCAPE E'\\x21', U&'G:!005C' UESCAPE E'\\041', U&'H:!005C' UESCAPE E'\\u0021'")
        #expect(pdo.order == [1] && pdo.unicodeEscapes && pdo.dollarQuotes && !pdo.backslashes && !pdo.defaultEscapes)
        // A backslash named so needs nothing done, as PDO reads E'\\' to its end. A string naming no one character
        // PostgreSQL takes there, or an E apart from its string, names no escape character, so what's before it stays.
        let kept = PGQueryCodeSQL.pdo("SELECT U&'d\\0061t' UESCAPE E'\\\\' AS a, U&'w\\' UESCAPE E '!', U&'x\\' UESCAPE E'!!', "
            + "U&'y\\' UESCAPE E'\\n', U&'z\\' UESCAPE '+'")
        #expect(kept.sql == "SELECT U&'d\\0061t' UESCAPE E'\\\\' AS a, U&'w\\' UESCAPE E '!', U&'x\\' UESCAPE E'!!', "
            + "U&'y\\' UESCAPE E'\\n', U&'z\\' UESCAPE '+'")
        #expect(kept.order.isEmpty && !kept.unicodeEscapes && !kept.defaultEscapes && !kept.backslashes)
    }

    @Test("An IAM profile's programs make its sign-in token with the language's AWS library, for the host in lower case as PuggleDB signs it, the port, the user and the region, and sign in with it: catches a program reading PGPASSWORD, or a token made for MyDB.… that the endpoint mydb.… doesn't match")
    func iamToken() {
        var profile = PostgresProfile(name: "Shop", hosts: [PostgresHost(host: "MyDB.abc123.US-East-2.rds.amazonaws.com", port: 5433)], database: "shop",
                                      username: "o'neil", auth: .awsIAM, sslMode: .require)
        let host = "mydb.abc123.us-east-2.rds.amazonaws.com"
        let comment = "A sign-in token lasts 15 minutes; it’s made for the host and port connected to.\n"
        let expected: [PGQueryCode.Language: [String]] = [
            .python: ["import boto3\nimport psycopg\nfrom psycopg.rows import dict_row\n",
                      "# " + comment + "token = boto3.client(\"rds\", region_name=\"us-east-2\").generate_db_auth_token(\n"
                        + "    DBHostname=\"\(host)\", Port=5433, DBUsername=\"o'neil\"\n)\n\nwith psycopg.connect(\n",
                      "    user=\"o'neil\",\n    password=token,\n    sslmode=\"require\",\n"],
            .javascript: ["const { Client } = require(\"pg\");\nconst { Signer } = require(\"@aws-sdk/rds-signer\");\n",
                          "// " + comment + "const signer = new Signer({ hostname: \"\(host)\", port: 5433, username: \"o'neil\", region: \"us-east-2\" });\n\n"
                            + "const client = new Client({\n",
                          "  user: \"o'neil\",\n  password: () => signer.getAuthToken(),\n  ssl: { rejectUnauthorized: false },\n"],
            .java: ["import java.util.Properties;\nimport software.amazon.awssdk.auth.credentials.DefaultCredentialsProvider;\n"
                      + "import software.amazon.awssdk.regions.Region;\nimport software.amazon.awssdk.services.rds.RdsUtilities;\n"
                      + "import software.amazon.awssdk.services.rds.model.GenerateAuthenticationTokenRequest;\n\n",
                    "        properties.setProperty(\"user\", \"o'neil\");\n        // " + comment
                      + "        RdsUtilities utilities = RdsUtilities.builder()\n            .region(Region.of(\"us-east-2\"))\n"
                      + "            .credentialsProvider(DefaultCredentialsProvider.create())\n            .build();\n"
                      + "        String token = utilities.generateAuthenticationToken(GenerateAuthenticationTokenRequest.builder()\n"
                      + "            .hostname(\"\(host)\").port(5433).username(\"o'neil\").build());\n"
                      + "        properties.setProperty(\"password\", token);\n        properties.setProperty(\"sslmode\", \"require\");\n"],
            .csharp: ["using Npgsql;\nusing Amazon;\nusing Amazon.RDS.Util;\n\nconst string query = \"SELECT 1\";\n\n// " + comment
                        + "var token = RDSAuthTokenGenerator.GenerateAuthToken(RegionEndpoint.GetBySystemName(\"us-east-2\"), \"\(host)\", 5433, \"o'neil\");\n\n"
                        + "var builder = new NpgsqlConnectionStringBuilder\n",
                      "    Username = \"o'neil\",\n    Password = token,\n    SslMode = SslMode.Require,\n"],
            .go: ["\t\"os\"\n\n\tawsconfig \"github.com/aws/aws-sdk-go-v2/config\"\n\t\"github.com/aws/aws-sdk-go-v2/feature/rds/auth\"\n\t\"github.com/jackc/pgx/v5\"\n)\n",
                  "\tcheck(err)\n\t// " + comment + "\tawsConfig, err := awsconfig.LoadDefaultConfig(ctx, awsconfig.WithRegion(\"us-east-2\"))\n\tcheck(err)\n"
                    + "\ttoken, err := auth.BuildAuthToken(ctx, \"\(host):5433\", \"us-east-2\", \"o'neil\", awsConfig.Credentials)\n\tcheck(err)\n"
                    + "\tconfig.Password = token\n\tconn, err := pgx.ConnectConfig(ctx, config)\n"],
            .ruby: ["require \"pg\"\nrequire \"aws-sdk-rds\"\n",
                    "# " + comment + "credentials = Aws::RDS::Client.new(region: \"us-east-2\").config.credentials\n"
                      + "token = Aws::RDS::AuthTokenGenerator.new(credentials: credentials).auth_token(\n  region: \"us-east-2\",\n"
                      + "  endpoint: \"\(host):5433\",\n  user_name: \"o'neil\",\n)\n\nconnection = PG.connect(\n",
                    "  user: \"o'neil\",\n  password: token,\n  sslmode: \"require\"\n"],
            .php: ["<?php\n\nrequire 'vendor/autoload.php';\n\nuse Aws\\Credentials\\CredentialProvider;\nuse Aws\\Rds\\AuthTokenGenerator;\n\n$query = 'SELECT 1';\n",
                   "// " + comment + "$generator = new AuthTokenGenerator(CredentialProvider::defaultProvider());\n"
                     + "$token = $generator->createToken('\(host):5433', 'us-east-2', 'o\\'neil');\n$pdo = new PDO($dsn, 'o\\'neil', $token, [\n"],
            .rust: ["// Cargo.toml: tokio (with the \"macros\" and \"rt-multi-thread\" features), tokio-postgres, native-tls, postgres-native-tls, aws-config, "
                      + "aws-sdk-rds.\nuse aws_config::BehaviorVersion;\nuse aws_sdk_rds::auth_token::{AuthTokenGenerator, Config as AuthTokenConfig};\n"
                      + "use aws_sdk_rds::config::Region;\nuse native_tls::TlsConnector;\n",
                    "async fn main() -> Result<(), Box<dyn Error>> {\n    // " + comment
                      + "    let aws_config = aws_config::defaults(BehaviorVersion::latest())\n        .region(Region::new(\"us-east-2\"))\n        .load()\n"
                      + "        .await;\n    let token_config = AuthTokenConfig::builder()\n        .hostname(\"\(host)\")\n        .port(5433)\n"
                      + "        .username(\"o'neil\")\n        .build()\n        .map_err(|error| error.to_string())?;\n"
                      + "    let token = AuthTokenGenerator::new(token_config)\n        .auth_token(&aws_config)\n        .await\n"
                      + "        .map_err(|error| error.to_string())?;\n    let mut config = Config::new();\n",
                    "        .user(\"o'neil\")\n        .password(token.as_str())\n        .ssl_mode(SslMode::Require);\n"],
        ]
        for language in PGQueryCode.Language.allCases {
            let text = PGQueryCode.generate(sql: "SELECT 1", parameters: [], profile: profile, database: "", language: language)
            for part in expected[language] ?? [] { #expect(text.contains(part), "\(language)") }
            #expect(text.contains(host) && !text.contains("MyDB") && !text.contains("PGPASSWORD") && !text.contains("TLS"), "\(language)")
        }
        // The profile's region over the host's; without a user, this Mac's, as PuggleDB signs in.
        profile.awsRegion = "eu-west-3"
        profile.username = ""
        let go = code(.go, profile: profile)
        #expect(go.contains("awsconfig.WithRegion(\"eu-west-3\")") && go.contains("\(host):5433\", \"eu-west-3\", \"\(NSUserName())\", awsConfig.Credentials)"))
        #expect(!code(.go).contains("awsconfig") && code(.go).contains("config.Password = os.Getenv(\"PGPASSWORD\")"))
    }

    @Test("An IAM program connects only over TLS, as PuggleDB sends a token: require, in each library's own words, in place of an SSL mode that can go on without TLS (disable, allow, prefer), with a note saying so, and verify-ca and verify-full as they are: catches a program sending the token in clear where its library falls back to plain text, or has no prefer and never tries TLS")
    func iamRequiresTLS() {
        var profile = PostgresProfile(name: "Shop", hosts: [PostgresHost(host: "db.abc123.us-east-2.rds.amazonaws.com")], database: "shop",
                                      username: "app", auth: .awsIAM, sslMode: .prefer)
        let require: [PGQueryCode.Language: String] = [
            .python: "    sslmode=\"require\",\n",
            .javascript: "  ssl: { rejectUnauthorized: false },\n",
            .java: "        properties.setProperty(\"sslmode\", \"require\");\n",
            .csharp: "    SslMode = SslMode.Require,\n",
            .go: " sslmode=require\")\n",
            .ruby: "  sslmode: \"require\"\n)\n",
            .php: ";sslmode=require';\n",
            .rust: "        .ssl_mode(SslMode::Require);\n    let (client, connection) = config.connect(MakeTlsConnector::new("
                + "TlsConnector::builder().danger_accept_invalid_certs(true).build()?)).await?;\n",
        ]
        for mode in [PostgresSSLMode.disable, .allow, .prefer] {
            profile.sslMode = mode
            for language in PGQueryCode.Language.allCases {
                let text = code(language, profile: profile)
                let mark = language == .python || language == .ruby ? "# " : "// "
                #expect(text.contains(require[language] ?? "?"), "\(language), \(mode)")
                #expect(text.contains(mark + "A sign-in token lasts 15 minutes; it’s made for the host and port connected to.\n"), "\(language), \(mode)")
                #expect(text.contains(mark + "The token works like a password, so it goes only over TLS: this program uses the SSL mode require\n"),
                        "\(language), \(mode)")
                #expect(text.contains(mark + "in place of the connection’s \(mode.rawValue).\n"), "\(language), \(mode)")
                #expect(!text.contains("NoTls") && !text.contains("sslmode=\(mode.rawValue)") && !text.contains("SslMode.\(mode.rawValue.capitalized)"),
                        "\(language), \(mode)")
            }
        }
        // The modes that check the certificate stay as they are, and so do a password program's.
        profile.sslMode = .verifyFull
        #expect(code(.python, profile: profile).contains("    sslmode=\"verify-full\",\n") && code(.javascript, profile: profile).contains("  ssl: true,\n"))
        #expect(code(.rust, profile: profile).contains("config.connect(MakeTlsConnector::new(TlsConnector::builder().build()?)).await?;"))
        profile.sslMode = .verifyCA
        #expect(code(.csharp, profile: profile).contains("    SslMode = SslMode.VerifyCA,\n") && code(.go, profile: profile).contains(" sslmode=verify-ca\")\n"))
        for language in PGQueryCode.Language.allCases {
            #expect(!code(language, profile: profile).contains("only over TLS"), "\(language)")
        }
        profile.auth = .password
        profile.sslMode = .prefer
        #expect(code(.python, profile: profile).contains("    sslmode=\"prefer\",\n") && code(.rust, profile: profile).contains("config.connect(NoTls)"))
    }

    @Test("Rust is tokio-postgres with text parameters, rows printed as JSON, and TLS from native-tls when required: catches a parameter that only fits text columns")
    func rust() {
        let text = code(.rust)
        #expect(text.contains("use postgres_native_tls::MakeTlsConnector;"))
        #expect(text.contains("const QUERY: &str = r#\"SELECT row_to_json(result)::text FROM (\nSELECT id, name\nFROM orders\n"))
        #expect(text.contains("    fn encode_format(&self, _: &Type) -> Format {\n        Format::Text\n    }"))
        #expect(text.contains("    let parameters: [&(dyn ToSql + Sync); 1] = [&Text(Some(\"10\"))];"))
        #expect(text.contains("config.connect(MakeTlsConnector::new(TlsConnector::builder().danger_accept_invalid_certs(true).build()?)).await?;"))
        let update = code(.rust, sql: "UPDATE t SET a = 1 WHERE note = '\"#'", parameters: [], profile: PostgresProfile(sslMode: .disable))
        #expect(update.contains("const QUERY: &str = r##\"UPDATE t SET a = 1 WHERE note = '\"#'\"##;"))
        #expect(update.contains("let count = client.execute(QUERY, &[]).await?;") && update.contains("use tokio_postgres::{Config, NoTls};"))
    }

    @Test("Parameters are found outside strings, quoted names, comments and dollar quotes: catches a $1 inside a string bound as a parameter")
    func parameters() {
        let sql = "SELECT $1, '$2', \"$3\", $$ $4 $$, $tag$ $5 $tag$, a$6 -- $7\n/* $8 */ FROM t WHERE x = $2"
        #expect(PGQueryCodeSQL.highestParameter(in: sql) == 2)
        #expect(PGQueryCodeSQL.questionMarks("SELECT $2, E'it\\'s $1?', $1 ? 'k'").sql == "SELECT ?, E'it\\'s $1?', ? ?? 'k'")
        #expect(PGQueryCodeSQL.questionMarks("SELECT $2, $1, $2").order == [2, 1, 2])
        #expect(PGQueryCodeSQL.returnsRows("WITH x AS (SELECT 1) SELECT * FROM x"))
        #expect(!PGQueryCodeSQL.returnsRows("WITH x AS (DELETE FROM t RETURNING *) SELECT * FROM x"))
        #expect(!PGQueryCodeSQL.returnsRows("-- SELECT\nUPDATE t SET a = 1"))
        // Parameters past the ones given are NULL; ones the statement doesn't use are left out.
        #expect(code(.javascript, sql: "SELECT $3", parameters: ["a"]).contains("client.query(query, [\"a\", null, null]);"))
    }

    @Test("Without a password the programs read none, and every language names its file's extension: catches PGPASSWORD read for a connection that has none")
    func noPassword() {
        let profile = PostgresProfile(hosts: [PostgresHost(host: "localhost")], username: "", auth: .none, sslMode: .disable)
        for language in PGQueryCode.Language.allCases {
            let text = code(language, profile: profile)
            #expect(!text.contains("PGPASSWORD"), "\(language)")
            #expect(!text.contains("user"), "\(language)")
        }
        #expect(PGQueryCode.Language.allCases.map(\.fileExtension) == ["py", "js", "java", "cs", "go", "rb", "php", "rs"])
    }
}
