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
