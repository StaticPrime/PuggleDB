import Foundation

extension PGQueryCode.Language {
    /// The extension a file of this code takes, without the dot.
    public var fileExtension: String {
        switch self {
        case .python: "py"
        case .javascript: "js"
        case .java: "java"
        case .csharp: "cs"
        case .go: "go"
        case .ruby: "rb"
        case .php: "php"
        case .rust: "rs"
        }
    }

    /// The library the program uses: "psycopg 3", "node-postgres"…
    public var libraryName: String {
        switch self {
        case .python: "psycopg 3"
        case .javascript: "node-postgres"
        case .java: "JDBC"
        case .csharp: "Npgsql"
        case .go: "pgx v5"
        case .ruby: "pg"
        case .php: "PDO"
        case .rust: "tokio-postgres"
        }
    }
}

/// What every program states: the statement, its parameters, and where it connects.
struct PGQueryCodeInput {
    var sql: String
    /// The parameters `$1`… the statement uses (the highest it names), each a value given or NULL.
    var parameters: [String?]
    var host: String
    var port: Int
    var database: String
    var user: String
    var sslMode: PostgresSSLMode
    /// Whether the connection signs in with a password, read from `PGPASSWORD`.
    var usesPassword: Bool

    init(sql: String, parameters: [String?], profile: PostgresProfile, database: String) {
        var trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.unicodeScalars.last == ";" { trimmed = String(trimmed.unicodeScalars.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        self.sql = trimmed
        let used = PGQueryCodeSQL.highestParameter(in: trimmed)
        self.parameters = (0..<used).map { $0 < parameters.count ? parameters[$0] : nil }
        host = profile.hosts.first?.host ?? "localhost"
        port = profile.hosts.first?.port ?? PostgresHost.defaultPort
        self.database = database.isEmpty ? profile.initialDatabase : database
        user = profile.username
        sslMode = profile.sslMode
        usesPassword = profile.auth == .password || profile.auth == .awsIAM
    }

    static let passwordVariable = "PGPASSWORD"
}

/// A statement's SQL as the libraries take it: `$n` parameters found outside strings, quoted names, comments and
/// dollar-quoted bodies, and rewritten for libraries that number them otherwise.
enum PGQueryCodeSQL {
    private enum Piece {
        case text(String)
        /// A string, a quoted name, a comment or a dollar-quoted body, as written.
        case quoted(String)
        /// `$n`.
        case parameter(Int)
        /// A `?` outside strings and comments: an operator (jsonb's `?`), which `?` placeholders make a library misread.
        case questionMark
    }

    private static func pieces(_ sql: String) -> [Piece] {
        let scalars = Array(sql.unicodeScalars)
        var pieces: [Piece] = []
        var text = String.UnicodeScalarView()
        var index = 0
        func flush() {
            if !text.isEmpty { pieces.append(.text(String(text))) }
            text = String.UnicodeScalarView()
        }
        // Any scalar outside ASCII is a letter to PostgreSQL.
        func isWord(_ scalar: Unicode.Scalar) -> Bool {
            scalar == "_" || scalar == "$" || !scalar.isASCII || scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
        }
        func take(through end: Int) {
            flush()
            var quoted = String.UnicodeScalarView()
            quoted.append(contentsOf: scalars[index..<min(end, scalars.count)])
            pieces.append(.quoted(String(quoted)))
            index = min(end, scalars.count)
        }
        while index < scalars.count {
            let scalar = scalars[index]
            let next = index + 1 < scalars.count ? scalars[index + 1] : nil
            switch scalar {
            case "'", "\"":
                let escapes = scalar == "'" && index > 0 && (scalars[index - 1] == "e" || scalars[index - 1] == "E") && (index < 2 || !isWord(scalars[index - 2]))
                var end = index + 1
                while end < scalars.count {
                    if escapes, scalars[end] == "\\" {
                        end += 2
                        continue
                    }
                    if scalars[end] == scalar {
                        if end + 1 < scalars.count, scalars[end + 1] == scalar {
                            end += 2
                            continue
                        }
                        break
                    }
                    end += 1
                }
                take(through: end + 1)
            case "-" where next == "-":
                var end = index
                while end < scalars.count, scalars[end] != "\n" { end += 1 }
                take(through: end)
            case "/" where next == "*":
                var depth = 0
                var end = index
                while end < scalars.count {
                    if scalars[end] == "/", end + 1 < scalars.count, scalars[end + 1] == "*" {
                        depth += 1
                        end += 2
                    } else if scalars[end] == "*", end + 1 < scalars.count, scalars[end + 1] == "/" {
                        depth -= 1
                        end += 2
                        if depth == 0 { break }
                    } else {
                        end += 1
                    }
                }
                take(through: end)
            case "$" where index == 0 || !isWord(scalars[index - 1]):
                if let next, ("0"..."9").contains(next) {
                    var end = index + 1
                    while end < scalars.count, ("0"..."9").contains(scalars[end]) { end += 1 }
                    var digits = String.UnicodeScalarView()
                    digits.append(contentsOf: scalars[(index + 1)..<end])
                    flush()
                    pieces.append(.parameter(Int(String(digits)) ?? 0))
                    index = end
                    continue
                }
                // A dollar quote: `$$` or `$tag$`, to the same tag.
                var tagEnd = index + 1
                while tagEnd < scalars.count, scalars[tagEnd] != "$", isWord(scalars[tagEnd]) { tagEnd += 1 }
                guard tagEnd < scalars.count, scalars[tagEnd] == "$" else {
                    text.append(scalar)
                    index += 1
                    continue
                }
                let tag = Array(scalars[index...tagEnd])
                var end = tagEnd + 1
                while end < scalars.count {
                    if scalars[end] == "$", end + tag.count <= scalars.count, Array(scalars[end..<end + tag.count]) == tag {
                        end += tag.count
                        break
                    }
                    end += 1
                }
                take(through: end)
            case "?":
                flush()
                pieces.append(.questionMark)
                index += 1
            default:
                text.append(scalar)
                index += 1
            }
        }
        flush()
        return pieces
    }

    /// The highest `$n` the statement names: how many parameters it takes.
    static func highestParameter(in sql: String) -> Int {
        pieces(sql).reduce(0) { highest, piece in
            if case .parameter(let number) = piece { return max(highest, number) }
            return highest
        }
    }

    /// For libraries with `?` placeholders: each `$n` a `?`, a `?` operator written `??`, and the parameters in the
    /// order the `?`s take them (`$1` used twice is passed twice).
    static func questionMarks(_ sql: String) -> (sql: String, order: [Int]) {
        var result = ""
        var order: [Int] = []
        for piece in pieces(sql) {
            switch piece {
            case .text(let text), .quoted(let text): result += text
            case .parameter(let number):
                result += "?"
                order.append(number)
            case .questionMark: result += "??"
            }
        }
        return (result, order)
    }

    /// For psycopg: each `$n` a `%s` when they come in order once each (otherwise `%(pn)s`), and every `%` doubled,
    /// as psycopg reads `%` everywhere in a statement with parameters.
    static func pyformat(_ sql: String) -> (sql: String, named: Bool) {
        let all = pieces(sql)
        let numbers = all.compactMap { piece -> Int? in
            if case .parameter(let number) = piece { return number }
            return nil
        }
        let named = numbers != (0..<numbers.count).map { $0 + 1 }
        var result = ""
        for piece in all {
            switch piece {
            case .text(let text), .quoted(let text): result += ScalarText.doubling("%", in: text)
            case .parameter(let number): result += named ? "%(p\(number))s" : "%s"
            case .questionMark: result += "?"
            }
        }
        return (result, named)
    }

    /// Whether the statement returns rows that can be read as a query's: it starts with SELECT, VALUES or TABLE, or
    /// WITH without a data-changing statement inside.
    static func returnsRows(_ sql: String) -> Bool {
        let words = pieces(sql).compactMap { piece -> String? in
            if case .text(let text) = piece { return text }
            return nil
        }.joined(separator: " ").uppercased().split(whereSeparator: { !$0.isLetter && $0 != "_" }).map(String.init)
        guard let first = words.first else { return false }
        if ["SELECT", "VALUES", "TABLE"].contains(first) { return true }
        if first == "WITH" { return !words.contains { ["INSERT", "UPDATE", "DELETE", "MERGE"].contains($0) } }
        return false
    }

    /// A `key=value` connection string's value: as it is, or in single quotes with `\` and `'` escaped when it needs them.
    static func connectionStringValue(_ value: String) -> String {
        guard value.isEmpty || value.unicodeScalars.contains(where: { $0 == "'" || $0 == "\\" || $0 == ";" || $0.properties.isWhitespace }) else { return value }
        return "'" + ScalarText.rewriting(value) { $0 == "\\" || $0 == "'" ? "\\" + String($0) : nil } + "'"
    }

    /// Whether `sql` holds `part` as a language reads it, scalar for scalar, whatever mark joins its ends.
    static func holds(_ sql: String, _ part: String) -> Bool {
        sql.range(of: part, options: .literal) != nil
    }
}

// MARK: Programs

/// The programs, one per language. Each connects with the profile's settings (the password from the `PGPASSWORD`
/// environment variable), runs the statement with its parameters bound and sent untyped so the server reads each as
/// the type it needs, and prints each row (or, for a statement without rows, what it did).
enum PGQueryCodePrograms {
    static func program(_ input: PGQueryCodeInput, language: PGQueryCode.Language) -> String {
        let lines: [String] = switch language {
        case .python: python(input)
        case .javascript: javascript(input)
        case .java: java(input)
        case .csharp: csharp(input)
        case .go: go(input)
        case .ruby: ruby(input)
        case .php: php(input)
        case .rust: rust(input)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Python

    static func python(_ input: PGQueryCodeInput) -> [String] {
        let (sql, named) = input.parameters.isEmpty ? (input.sql, false) : PGQueryCodeSQL.pyformat(input.sql)
        var lines: [String] = []
        if input.usesPassword { lines += ["import os", ""] }
        lines += ["import psycopg", "from psycopg.rows import dict_row", ""]
        lines += ["QUERY = " + pythonQuery(sql), ""]
        lines.append("with psycopg.connect(")
        lines.append("    host=" + PythonQueryCode.string(input.host) + ",")
        lines.append("    port=\(input.port),")
        lines.append("    dbname=" + PythonQueryCode.string(input.database) + ",")
        if !input.user.isEmpty { lines.append("    user=" + PythonQueryCode.string(input.user) + ",") }
        if input.usesPassword { lines.append("    password=os.environ[" + PythonQueryCode.string(PGQueryCodeInput.passwordVariable) + "],") }
        lines.append("    sslmode=" + PythonQueryCode.string(input.sslMode.rawValue) + ",")
        lines.append("    row_factory=dict_row,")
        lines.append(") as conn:")
        if input.parameters.isEmpty {
            lines.append("    cursor = conn.execute(QUERY)")
        } else {
            let values = input.parameters.map { $0.map(PythonQueryCode.string) ?? "None" }
            let parameters: String
            if named {
                parameters = "{" + values.enumerated().map { PythonQueryCode.string("p\($0.offset + 1)") + ": " + $0.element }.joined(separator: ", ") + "}"
            } else {
                parameters = "(" + values.joined(separator: ", ") + (values.count == 1 ? ",)" : ")")
            }
            lines.append("    cursor = conn.execute(QUERY, " + parameters + ")")
        }
        lines += [
            "    if cursor.description is None:",
            "        print(cursor.statusmessage)",
            "    else:",
            "        for row in cursor:",
            "            print(row)",
        ]
        return lines
    }

    /// A triple-quoted string for SQL of several lines, when nothing in it needs an escape; a plain literal otherwise.
    private static func pythonQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "\"\"\""), !PGQueryCodeSQL.holds(sql, "\\"), !sql.hasSuffix("\""),
              !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return PythonQueryCode.string(sql)
        }
        return "\"\"\"\n" + sql + "\n\"\"\""
    }

    // MARK: JavaScript

    static func javascript(_ input: PGQueryCodeInput) -> [String] {
        var lines = ["const { Client } = require(\"pg\");", "", "const query = " + javascriptQuery(input.sql) + ";", ""]
        lines.append("const client = new Client({")
        lines.append("  host: " + JavaScriptQueryCode.string(input.host) + ",")
        lines.append("  port: \(input.port),")
        lines.append("  database: " + JavaScriptQueryCode.string(input.database) + ",")
        if !input.user.isEmpty { lines.append("  user: " + JavaScriptQueryCode.string(input.user) + ",") }
        if input.usesPassword { lines.append("  password: process.env." + PGQueryCodeInput.passwordVariable + ",") }
        switch input.sslMode {
        case .disable, .allow, .prefer: break
        case .require: lines.append("  ssl: { rejectUnauthorized: false },")
        case .verifyCA, .verifyFull: lines.append("  ssl: true,")
        }
        lines += ["});", "", "async function main() {", "  await client.connect();", "  try {"]
        if input.parameters.isEmpty {
            lines.append("    const result = await client.query(query);")
        } else {
            let values = input.parameters.map { $0.map(JavaScriptQueryCode.string) ?? "null" }
            lines.append("    const result = await client.query(query, [" + values.joined(separator: ", ") + "]);")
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

    /// A template literal for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func javascriptQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "`"), !PGQueryCodeSQL.holds(sql, "${"), !PGQueryCodeSQL.holds(sql, "\\"),
              !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return JavaScriptQueryCode.string(sql)
        }
        return "`\n" + sql + "\n`"
    }

    // MARK: Java

    static func java(_ input: PGQueryCodeInput) -> [String] {
        let (sql, order) = PGQueryCodeSQL.questionMarks(input.sql)
        let host = input.host.contains(":") ? "[" + input.host + "]" : input.host
        let database = input.database.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? input.database
        var lines = [
            "import java.sql.Connection;",
            "import java.sql.DriverManager;",
            "import java.sql.PreparedStatement;",
            "import java.sql.ResultSet;",
            "import java.sql.ResultSetMetaData;",
        ]
        if order.contains(where: { input.parameters[$0 - 1] == nil }) { lines.append("import java.sql.Types;") }
        lines += ["import java.util.LinkedHashMap;", "import java.util.Map;", "import java.util.Properties;", ""]
        lines += ["public class Query {", "    static final String QUERY = " + javaQuery(sql) + ";", ""]
        lines.append("    public static void main(String[] args) throws Exception {")
        lines.append("        String url = " + JavaQueryCode.string("jdbc:postgresql://" + host + ":\(input.port)/" + database) + ";")
        lines.append("        Properties properties = new Properties();")
        if !input.user.isEmpty { lines.append("        properties.setProperty(\"user\", " + JavaQueryCode.string(input.user) + ");") }
        if input.usesPassword {
            lines.append("        String password = System.getenv(\"" + PGQueryCodeInput.passwordVariable + "\");")
            lines.append("        if (password != null) {")
            lines.append("            properties.setProperty(\"password\", password);")
            lines.append("        }")
        }
        lines.append("        properties.setProperty(\"sslmode\", " + JavaQueryCode.string(input.sslMode.rawValue) + ");")
        if !order.isEmpty {
            lines.append("        // Parameters are sent untyped, so the server reads each as the type it needs.")
            lines.append("        properties.setProperty(\"stringtype\", \"unspecified\");")
        }
        lines.append("        try (Connection connection = DriverManager.getConnection(url, properties);")
        lines.append("             PreparedStatement statement = connection.prepareStatement(QUERY)) {")
        for (position, number) in order.enumerated() {
            if let value = input.parameters[number - 1] {
                lines.append("            statement.setString(\(position + 1), " + JavaQueryCode.string(value) + ");")
            } else {
                lines.append("            statement.setNull(\(position + 1), Types.OTHER);")
            }
        }
        lines += [
            "            if (!statement.execute()) {",
            "                System.out.println(statement.getUpdateCount() + \" rows\");",
            "                return;",
            "            }",
            "            try (ResultSet rows = statement.getResultSet()) {",
            "                ResultSetMetaData columns = rows.getMetaData();",
            "                while (rows.next()) {",
            "                    Map<String, Object> row = new LinkedHashMap<>();",
            "                    for (int i = 1; i <= columns.getColumnCount(); i++) {",
            "                        row.put(columns.getColumnLabel(i), rows.getObject(i));",
            "                    }",
            "                    System.out.println(row);",
            "                }",
            "            }",
            "        }",
            "    }",
            "}",
        ]
        return lines
    }

    /// A text block for SQL of several lines, when nothing in it needs an escape and no line ends in a space (which a
    /// text block drops); a plain string otherwise.
    private static func javaQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "\"\"\""), !PGQueryCodeSQL.holds(sql, "\\"),
              !PGQueryCodeSQL.holds(sql + "\n", " \n"), !PGQueryCodeSQL.holds(sql + "\n", "\t\n"),
              !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return JavaQueryCode.string(sql)
        }
        let body = sql.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "            " + $0 }
        return "\"\"\"\n" + body.joined(separator: "\n") + "\n            \"\"\""
    }

    // MARK: C#

    static func csharp(_ input: PGQueryCodeInput) -> [String] {
        var lines = ["using System;", "using System.Collections.Generic;", "using Npgsql;"]
        if !input.parameters.isEmpty { lines.append("using NpgsqlTypes;") }
        lines += ["", "const string query = " + csharpQuery(input.sql) + ";", ""]
        lines.append("var builder = new NpgsqlConnectionStringBuilder")
        lines.append("{")
        lines.append("    Host = " + CSharpQueryCode.string(input.host) + ",")
        lines.append("    Port = \(input.port),")
        lines.append("    Database = " + CSharpQueryCode.string(input.database) + ",")
        if !input.user.isEmpty { lines.append("    Username = " + CSharpQueryCode.string(input.user) + ",") }
        if input.usesPassword { lines.append("    Password = Environment.GetEnvironmentVariable(\"" + PGQueryCodeInput.passwordVariable + "\"),") }
        lines.append("    SslMode = SslMode." + csharpSSLMode(input.sslMode) + ",")
        lines += ["};", "", "await using var connection = new NpgsqlConnection(builder.ConnectionString);", "await connection.OpenAsync();", ""]
        lines.append("await using var command = new NpgsqlCommand(query, connection);")
        if !input.parameters.isEmpty {
            lines.append("// Parameters are sent untyped, so the server reads each as the type it needs.")
            for value in input.parameters {
                let text = value.map(CSharpQueryCode.string) ?? "DBNull.Value"
                lines.append("command.Parameters.Add(new NpgsqlParameter { Value = " + text + ", NpgsqlDbType = NpgsqlDbType.Unknown });")
            }
        }
        lines += [
            "",
            "await using var reader = await command.ExecuteReaderAsync();",
            "if (reader.FieldCount == 0)",
            "{",
            "    Console.WriteLine($\"{reader.RecordsAffected} rows\");",
            "}",
            "while (await reader.ReadAsync())",
            "{",
            "    var fields = new List<string>();",
            "    for (var i = 0; i < reader.FieldCount; i++)",
            "    {",
            "        fields.Add($\"{reader.GetName(i)}: {(reader.IsDBNull(i) ? \"NULL\" : reader.GetValue(i))}\");",
            "    }",
            "    Console.WriteLine(string.Join(\", \", fields));",
            "}",
        ]
        return lines
    }

    /// A verbatim string for SQL of several lines (its quotes doubled), when it holds no character that needs an
    /// escape; a plain string otherwise.
    private static func csharpQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return CSharpQueryCode.string(sql)
        }
        return "@\"\n" + ScalarText.doubling("\"", in: sql) + "\n\""
    }

    private static func csharpSSLMode(_ mode: PostgresSSLMode) -> String {
        switch mode {
        case .disable: "Disable"
        case .allow: "Allow"
        case .prefer: "Prefer"
        case .require: "Require"
        case .verifyCA: "VerifyCA"
        case .verifyFull: "VerifyFull"
        }
    }

    // MARK: Go

    static func go(_ input: PGQueryCodeInput) -> [String] {
        var settings = ["host=" + PGQueryCodeSQL.connectionStringValue(input.host), "port=\(input.port)", "dbname=" + PGQueryCodeSQL.connectionStringValue(input.database)]
        if !input.user.isEmpty { settings.append("user=" + PGQueryCodeSQL.connectionStringValue(input.user)) }
        settings.append("sslmode=" + input.sslMode.rawValue)
        var lines = [
            "package main",
            "",
            "import (",
            "\t\"context\"",
            "\t\"database/sql/driver\"",
            "\t\"fmt\"",
            "\t\"os\"",
            "",
            "\t\"github.com/jackc/pgx/v5\"",
            ")",
            "",
            "const query = " + goQuery(input.sql),
            "",
            "func main() {",
            "\tctx := context.Background()",
            "\tconfig, err := pgx.ParseConfig(" + GoQueryCode.string(settings.joined(separator: " ")) + ")",
            "\tcheck(err)",
        ]
        if input.usesPassword { lines.append("\tconfig.Password = os.Getenv(\"" + PGQueryCodeInput.passwordVariable + "\")") }
        lines += ["\tconn, err := pgx.ConnectConfig(ctx, config)", "\tcheck(err)", "\tdefer conn.Close(ctx)", ""]
        if input.parameters.isEmpty {
            lines.append("\trows, err := conn.Query(ctx, query)")
        } else {
            lines.append("\t// The simple protocol sends each parameter as text, for the server to read as the type it needs.")
            let values = input.parameters.map { $0.map(GoQueryCode.string) ?? "nil" }
            lines.append("\trows, err := conn.Query(ctx, query, pgx.QueryExecModeSimpleProtocol, " + values.joined(separator: ", ") + ")")
        }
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

    /// A raw string for SQL of several lines, when it has no backquote or carriage return (a raw string drops those);
    /// an interpreted string otherwise.
    private static func goQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "`"), !sql.contains("\r"),
              !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return GoQueryCode.string(sql)
        }
        return "`\n" + sql + "\n`"
    }

    // MARK: Ruby

    static func ruby(_ input: PGQueryCodeInput) -> [String] {
        var lines = ["require \"pg\"", ""]
        lines += rubyQuery(input.sql)
        lines.append("")
        lines.append("connection = PG.connect(")
        var settings = [
            "  host: " + RubyQueryCode.string(input.host),
            "  port: \(input.port)",
            "  dbname: " + RubyQueryCode.string(input.database),
        ]
        if !input.user.isEmpty { settings.append("  user: " + RubyQueryCode.string(input.user)) }
        if input.usesPassword { settings.append("  password: ENV[\"" + PGQueryCodeInput.passwordVariable + "\"]") }
        settings.append("  sslmode: " + RubyQueryCode.string(input.sslMode.rawValue))
        lines.append(settings.joined(separator: ",\n"))
        lines += [")", "begin"]
        if input.parameters.isEmpty {
            lines.append("  result = connection.exec(QUERY)")
        } else {
            let values = input.parameters.map { $0.map(RubyQueryCode.string) ?? "nil" }
            lines.append("  result = connection.exec_params(QUERY, [" + values.joined(separator: ", ") + "])")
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

    /// `QUERY = …`: a heredoc that reads its text as written for SQL of several lines, when no line of it would end
    /// the heredoc; a string otherwise.
    private static func rubyQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "SQL" }), !sql.contains("\r"),
              !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return ["QUERY = " + RubyQueryCode.string(sql)]
        }
        return ["QUERY = <<~'SQL'"] + lines.map { $0.isEmpty ? "" : "  " + $0 } + ["SQL"]
    }

    // MARK: PHP

    static func php(_ input: PGQueryCodeInput) -> [String] {
        let (sql, order) = PGQueryCodeSQL.questionMarks(input.sql)
        var settings = ["host=" + PGQueryCodeSQL.connectionStringValue(input.host), "port=\(input.port)", "dbname=" + PGQueryCodeSQL.connectionStringValue(input.database)]
        settings.append("sslmode=" + input.sslMode.rawValue)
        var lines = ["<?php", ""]
        lines += phpQuery(sql)
        lines.append("")
        lines.append("$dsn = " + PHPQueryCode.string("pgsql:" + settings.joined(separator: ";")) + ";")
        let user = input.user.isEmpty ? "null" : PHPQueryCode.string(input.user)
        let password = input.usesPassword ? "getenv(\"" + PGQueryCodeInput.passwordVariable + "\") ?: null" : "null"
        lines.append("$pdo = new PDO($dsn, " + user + ", " + password + ", [")
        lines.append("    PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,")
        lines.append("]);")
        lines.append("")
        lines.append("$statement = $pdo->prepare($query);")
        let values = order.map { input.parameters[$0 - 1].map(PHPQueryCode.string) ?? "null" }
        lines.append("$statement->execute([" + values.joined(separator: ", ") + "]);")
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

    /// `$query = …`: a nowdoc, which reads its text as written, for SQL of several lines when no line of it would end
    /// the nowdoc; a string otherwise.
    private static func phpQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("SQL") }), !sql.unicodeScalars.contains("\r") else {
            return ["$query = " + PHPQueryCode.string(sql) + ";"]
        }
        return ["$query = <<<'SQL'"] + lines.map(String.init) + ["SQL;"]
    }

    // MARK: Rust

    static func rust(_ input: PGQueryCodeInput) -> [String] {
        let usesTLS = input.sslMode.requiresTLS
        let rows = PGQueryCodeSQL.returnsRows(input.sql)
        var lines = ["// Cargo.toml: tokio (with the \"macros\" and \"rt-multi-thread\" features), tokio-postgres" + (input.parameters.isEmpty ? "" : ", bytes")
            + (usesTLS ? ", native-tls, postgres-native-tls" : "") + "."]
        // In the order rustfmt sorts them.
        if !input.parameters.isEmpty { lines.append("use bytes::BytesMut;") }
        if usesTLS { lines += ["use native_tls::TlsConnector;", "use postgres_native_tls::MakeTlsConnector;"] }
        lines.append("use std::error::Error;")
        lines.append("use tokio_postgres::config::SslMode;")
        if !input.parameters.isEmpty { lines.append("use tokio_postgres::types::{to_sql_checked, Format, IsNull, ToSql, Type};") }
        lines.append(usesTLS ? "use tokio_postgres::Config;" : "use tokio_postgres::{Config, NoTls};")
        lines.append("")
        if rows {
            lines.append("// Each row comes back as JSON text, which prints whatever the columns' types.")
            lines.append("const QUERY: &str = " + rustRaw("SELECT row_to_json(result)::text FROM (\n" + input.sql + "\n) AS result") + ";")
        } else {
            lines.append("const QUERY: &str = " + rustRaw(input.sql) + ";")
        }
        lines.append("")
        if !input.parameters.isEmpty {
            lines += [
                "/// A parameter sent as text, for the server to read as the type it needs.",
                "#[derive(Debug)]",
                "struct Text(Option<&'static str>);",
                "",
                "impl ToSql for Text {",
                "    fn to_sql(&self, _: &Type, out: &mut BytesMut) -> Result<IsNull, Box<dyn Error + Sync + Send>> {",
                "        match self.0 {",
                "            Some(text) => {",
                "                out.extend_from_slice(text.as_bytes());",
                "                Ok(IsNull::No)",
                "            }",
                "            None => Ok(IsNull::Yes),",
                "        }",
                "    }",
                "",
                "    fn accepts(_: &Type) -> bool {",
                "        true",
                "    }",
                "",
                "    fn encode_format(&self, _: &Type) -> Format {",
                "        Format::Text",
                "    }",
                "",
                "    to_sql_checked!();",
                "}",
                "",
            ]
        }
        lines += ["#[tokio::main]", "async fn main() -> Result<(), Box<dyn Error>> {", "    let mut config = Config::new();", "    config"]
        lines.append("        .host(" + rustString(input.host) + ")")
        lines.append("        .port(\(input.port))")
        lines.append("        .dbname(" + rustString(input.database) + ")")
        if !input.user.isEmpty { lines.append("        .user(" + rustString(input.user) + ")") }
        if input.usesPassword { lines.append("        .password(std::env::var(\"" + PGQueryCodeInput.passwordVariable + "\").unwrap_or_default())") }
        lines.append("        .ssl_mode(SslMode::" + (input.sslMode == .disable ? "Disable" : usesTLS ? "Require" : "Prefer") + ");")
        if usesTLS {
            let builder = input.sslMode == .require ? "TlsConnector::builder().danger_accept_invalid_certs(true).build()?" : "TlsConnector::builder().build()?"
            lines.append("    let (client, connection) = config.connect(MakeTlsConnector::new(" + builder + ")).await?;")
        } else {
            lines.append("    let (client, connection) = config.connect(NoTls).await?;")
        }
        lines += [
            "    tokio::spawn(async move {",
            "        if let Err(error) = connection.await {",
            "            eprintln!(\"connection error: {error}\");",
            "        }",
            "    });",
            "",
        ]
        let parameters: String
        if input.parameters.isEmpty {
            parameters = "&[]"
        } else {
            let values = input.parameters.map { "&Text(" + ($0.map { "Some(" + rustString($0) + ")" } ?? "None") + ")" }
            lines.append("    let parameters: [&(dyn ToSql + Sync); \(values.count)] = [" + values.joined(separator: ", ") + "];")
            parameters = "&parameters"
        }
        if rows {
            lines += [
                "    for row in client.query(QUERY, " + parameters + ").await? {",
                "        let json: String = row.get(0);",
                "        println!(\"{json}\");",
                "    }",
            ]
        } else {
            lines += [
                "    let count = client.execute(QUERY, " + parameters + ").await?;",
                "    println!(\"{count} rows\");",
            ]
        }
        lines += ["    Ok(())", "}"]
        return lines
    }

    /// A raw string, with enough `#`s that nothing in it ends it early.
    private static func rustRaw(_ text: String) -> String {
        guard !text.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else { return rustString(text) }
        var hashes = "#"
        while PGQueryCodeSQL.holds(text, "\"" + hashes) { hashes += "#" }
        return "r" + hashes + "\"" + text + "\"" + hashes
    }

    /// A string literal: quotes and backslashes escaped, invisible characters as `\u{…}`.
    static func rustString(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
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
}
