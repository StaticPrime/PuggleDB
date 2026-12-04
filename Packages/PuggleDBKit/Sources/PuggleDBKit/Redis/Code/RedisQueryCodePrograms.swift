import Foundation

// MARK: Programs

/// The programs, one per language. Each connects with the profile’s host, port, user, TLS and database, keeps to one
/// connection (so `SELECT` and transactions apply to the commands after them), sends each command with the library’s
/// generic call, and prints the reply, or the error and goes on. Arguments that aren’t UTF-8 are written as bytes.
enum RedisQueryCodePrograms {
    static func program(_ input: RedisQueryCodeInput, language: RedisQueryCode.Language) -> String {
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

    /// An argument as text when it’s UTF-8, else nil (it’s written as bytes).
    private static func text(_ data: Data) -> String? {
        String(data: data, encoding: .utf8)
    }

    /// The deployment note as comment lines.
    private static func note(_ input: RedisQueryCodeInput, prefix: String) -> [String] {
        guard let note = input.deploymentNote else { return [] }
        var writer = QueryCodeNotes()
        writer.add(note)
        return writer.commentLines().map { prefix + " " + $0 }
    }

    /// A byte’s escape inside a double-quoted literal that reads `\xHH`, `\\` and `\"`, with printable ASCII as it is.
    private static func byteEscapes(_ data: Data, uppercase: Bool = false) -> String {
        var result = ""
        for byte in data {
            switch byte {
            case 0x5C: result += "\\\\"
            case 0x22: result += "\\\""
            case 0x20...0x7E: result.unicodeScalars.append(Unicode.Scalar(byte))
            default: result += "\\x" + QueryCodeText.hexDigits(byte, width: 2, uppercase: uppercase)
            }
        }
        return result
    }

    // MARK: Python

    static func python(_ input: RedisQueryCodeInput) -> [String] {
        var lines = ["import os", "", "import redis", ""]
        lines += note(input, prefix: "#")
        lines.append("r = redis.Redis(")
        lines.append("    host=" + PythonQueryCode.string(input.host) + ",")
        lines.append("    port=\(input.port),")
        if !input.username.isEmpty { lines.append("    username=" + PythonQueryCode.string(input.username) + ",") }
        lines.append("    password=os.environ.get(\"" + RedisQueryCode.passwordVariable + "\"),")
        if input.database != 0 { lines.append("    db=\(input.database),") }
        if input.usesTLS {
            lines.append("    ssl=True,")
            if input.allowsInvalidCertificates {
                lines.append("    ssl_cert_reqs=\"none\",")
                lines.append("    ssl_check_hostname=False,")
            }
        }
        lines.append("    single_connection_client=True,")
        lines.append(")")
        lines.append("# Replies print as the server sends them.")
        lines.append("r.response_callbacks.clear()")
        lines += [
            "",
            "",
            "def run(*args):",
            "    try:",
            "        print(r.execute_command(*args))",
            "    except redis.ResponseError as error:",
            "        print(f\"(error) {error}\")",
            "",
            "",
        ]
        for step in input.steps {
            let call = "run(" + step.arguments.map(pythonArgument).joined(separator: ", ") + ")"
            lines.append("# " + step.comment)
            if step.repeatCount > 1 {
                lines += ["for _ in range(\(step.repeatCount)):", "    " + call]
            } else {
                lines.append(call)
            }
        }
        return lines
    }

    private static func pythonArgument(_ data: Data) -> String {
        if let text = text(data) { return PythonQueryCode.string(text) }
        return "b\"" + byteEscapes(data) + "\""
    }

    // MARK: JavaScript

    static func javascript(_ input: RedisQueryCodeInput) -> [String] {
        var lines = ["const { createClient } = require(\"redis\");", ""]
        lines += note(input, prefix: "//")
        lines.append("const client = createClient({")
        if !input.username.isEmpty { lines.append("  username: " + JavaScriptQueryCode.string(input.username) + ",") }
        lines.append("  password: process.env." + RedisQueryCode.passwordVariable + ",")
        if input.database != 0 { lines.append("  database: \(input.database),") }
        lines.append("  socket: {")
        lines.append("    host: " + JavaScriptQueryCode.string(input.host) + ",")
        lines.append("    port: \(input.port),")
        if input.usesTLS {
            lines.append("    tls: true,")
            if let name = input.tlsServerName { lines.append("    servername: " + JavaScriptQueryCode.string(name) + ",") }
            if input.allowsInvalidCertificates { lines.append("    rejectUnauthorized: false,") }
        }
        lines += [
            "  },",
            "});",
            "client.on(\"error\", (error) => console.error(error));",
            "",
            "async function run(...args) {",
            "  try {",
            "    console.log(await client.sendCommand(args));",
            "  } catch (error) {",
            "    console.log(`(error) ${error.message}`);",
            "  }",
            "}",
            "",
            "async function main() {",
            "  await client.connect();",
            "  try {",
        ]
        for step in input.steps {
            let call = "await run(" + step.arguments.map(javascriptArgument).joined(separator: ", ") + ");"
            lines.append("    // " + step.comment)
            if step.repeatCount > 1 {
                lines += ["    for (let i = 0; i < \(step.repeatCount); i++) {", "      " + call, "    }"]
            } else {
                lines.append("    " + call)
            }
        }
        lines += [
            "  } finally {",
            "    // close() in node-redis 5, quit() before it.",
            "    await (client.close ? client.close() : client.quit());",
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

    private static func javascriptArgument(_ data: Data) -> String {
        if let text = text(data) { return JavaScriptQueryCode.string(text) }
        return "Buffer.from(\"" + QueryCodeText.hex(data) + "\", \"hex\")"
    }

    // MARK: Java

    static func java(_ input: RedisQueryCodeInput) -> [String] {
        let binary = input.steps.contains { $0.arguments.contains { text($0) == nil } }
        var lines = ["import java.nio.charset.StandardCharsets;"]
        if binary { lines.append("import java.util.HexFormat;") }
        lines += [
            "import java.util.List;",
            "",
            "import redis.clients.jedis.DefaultJedisClientConfig;",
            "import redis.clients.jedis.HostAndPort;",
            "import redis.clients.jedis.Jedis;",
            "import redis.clients.jedis.commands.ProtocolCommand;",
            "import redis.clients.jedis.exceptions.JedisDataException;",
            "",
        ]
        lines += note(input, prefix: "//")
        lines += ["public class Query {", "    public static void main(String[] args) {"]
        lines.append("        DefaultJedisClientConfig config = DefaultJedisClientConfig.builder()")
        if !input.username.isEmpty { lines.append("            .user(" + JavaQueryCode.string(input.username) + ")") }
        lines.append("            .password(System.getenv(\"" + RedisQueryCode.passwordVariable + "\"))")
        if input.database != 0 { lines.append("            .database(\(input.database))") }
        if input.usesTLS { lines.append("            .ssl(true)") }
        lines.append("            .build();")
        if input.usesTLS, input.allowsInvalidCertificates {
            lines.append("        // The connection accepts invalid certificates; give Jedis an SSLSocketFactory that does, or add the server’s")
            lines.append("        // certificate to Java’s trust store.")
        }
        lines.append("        try (Jedis jedis = new Jedis(new HostAndPort(" + JavaQueryCode.string(input.host) + ", \(input.port)), config)) {")
        for step in input.steps {
            let call = "run(jedis, " + step.arguments.map(javaArgument).joined(separator: ", ") + ");"
            // Java reads \u escapes even in comments.
            lines.append("            // " + step.comment.replacingOccurrences(of: "\\u", with: "\\ u", options: .literal))
            if step.repeatCount > 1 {
                lines += ["            for (int i = 0; i < \(step.repeatCount); i++) {", "                " + call, "            }"]
            } else {
                lines.append("            " + call)
            }
        }
        lines += [
            "        }",
            "    }",
            "",
            "    /** Sends a command and prints its reply, or its error. */",
            "    static void run(Jedis jedis, Object... arguments) {",
            "        byte[] name = bytes(arguments[0]);",
            "        byte[][] rest = new byte[arguments.length - 1][];",
            "        for (int i = 1; i < arguments.length; i++) {",
            "            rest[i - 1] = bytes(arguments[i]);",
            "        }",
            "        ProtocolCommand command = () -> name;",
            "        try {",
            "            System.out.println(text(jedis.sendCommand(command, rest)));",
            "        } catch (JedisDataException error) {",
            "            System.out.println(\"(error) \" + error.getMessage());",
            "        }",
            "    }",
            "",
            "    static byte[] bytes(Object argument) {",
            "        return argument instanceof byte[] raw ? raw : argument.toString().getBytes(StandardCharsets.UTF_8);",
            "    }",
            "",
            "    static String text(Object reply) {",
            "        if (reply instanceof byte[] raw) {",
            "            return new String(raw, StandardCharsets.UTF_8);",
            "        }",
            "        if (reply instanceof List<?> list) {",
            "            StringBuilder builder = new StringBuilder(\"[\");",
            "            for (int i = 0; i < list.size(); i++) {",
            "                builder.append(i == 0 ? \"\" : \", \").append(text(list.get(i)));",
            "            }",
            "            return builder.append(\"]\").toString();",
            "        }",
            "        return String.valueOf(reply);",
            "    }",
            "}",
        ]
        return lines
    }

    private static func javaArgument(_ data: Data) -> String {
        if let text = text(data) { return JavaQueryCode.string(text) }
        return "HexFormat.of().parseHex(\"" + QueryCodeText.hex(data) + "\")"
    }

    // MARK: C#

    static func csharp(_ input: RedisQueryCodeInput) -> [String] {
        var lines = ["using System;", "using System.Linq;", "using System.Threading.Tasks;", "using StackExchange.Redis;", ""]
        lines += note(input, prefix: "//")
        lines += ["var options = new ConfigurationOptions", "{"]
        lines.append("    EndPoints = { { " + CSharpQueryCode.string(input.host) + ", \(input.port) } },")
        if !input.username.isEmpty { lines.append("    User = " + CSharpQueryCode.string(input.username) + ",") }
        lines.append("    Password = Environment.GetEnvironmentVariable(\"" + RedisQueryCode.passwordVariable + "\"),")
        if input.database != 0 { lines.append("    DefaultDatabase = \(input.database),") }
        if input.usesTLS {
            lines.append("    Ssl = true,")
            if let name = input.tlsServerName { lines.append("    SslHost = " + CSharpQueryCode.string(name) + ",") }
        }
        lines.append("};")
        if input.usesTLS, input.allowsInvalidCertificates {
            lines.append("// The connection accepts invalid certificates.")
            lines.append("options.CertificateValidation += (_, _, _, _) => true;")
        }
        lines += [
            "using var redis = await ConnectionMultiplexer.ConnectAsync(options);",
            "var db = redis.GetDatabase(\(input.database));",
            "",
        ]
        var sends = false
        for step in input.steps {
            lines.append("// " + step.comment)
            switch step.name {
            case "SELECT":
                let index = step.arguments.count > 1 ? Int(String(decoding: step.arguments[1], as: UTF8.self)) : nil
                if let index {
                    lines.append("db = redis.GetDatabase(\(index));")
                } else {
                    lines.append("// StackExchange.Redis picks a database with GetDatabase(number), so this SELECT isn’t sent.")
                }
                continue
            case "MULTI", "EXEC", "DISCARD", "WATCH", "UNWATCH":
                lines.append("// StackExchange.Redis shares its connection between callers, so it runs transactions with db.CreateTransaction()")
                lines.append("// instead of sending \(step.name).")
                continue
            default:
                if RedisCommandTraits.blockingCommands.contains(step.name) {
                    lines.append("// StackExchange.Redis shares its connection between callers, so it doesn’t send commands that block it.")
                    continue
                }
            }
            let arguments = step.arguments.dropFirst().map(csharpArgument)
            let call = "await Run(" + ([CSharpQueryCode.string(String(decoding: step.arguments[0], as: UTF8.self))] + arguments).joined(separator: ", ") + ");"
            if step.repeatCount > 1 {
                lines += ["for (var i = 0; i < \(step.repeatCount); i++)", "{", "    " + call, "}"]
            } else {
                lines.append(call)
            }
            sends = true
        }
        // C# warns of a local function that’s never called, so Run and Text come only with a command to send.
        guard sends else {
            while lines.last == "" { lines.removeLast() }
            return lines
        }
        lines += [
            "",
            "// Sends a command and prints its reply, or its error.",
            "async Task Run(string command, params object[] arguments)",
            "{",
            "    try",
            "    {",
            "        Console.WriteLine(Text(await db.ExecuteAsync(command, arguments)));",
            "    }",
            "    catch (RedisServerException error)",
            "    {",
            "        Console.WriteLine($\"(error) {error.Message}\");",
            "    }",
            "}",
            "",
            "static string Text(RedisResult result) =>",
            "    result.IsNull ? \"(nil)\"",
            "    : result.Resp2Type == ResultType.Array ? \"[\" + string.Join(\", \", ((RedisResult[])result!).Select(Text)) + \"]\"",
            "    : result.ToString()!;",
        ]
        return lines
    }

    private static func csharpArgument(_ data: Data) -> String {
        if let text = text(data) { return CSharpQueryCode.string(text) }
        return "Convert.FromHexString(\"" + QueryCodeText.hex(data).uppercased() + "\")"
    }

    // MARK: Go

    static func go(_ input: RedisQueryCodeInput) -> [String] {
        var imports = ["\t\"context\""]
        if input.usesTLS { imports.append("\t\"crypto/tls\"") }
        imports += ["\t\"errors\"", "\t\"fmt\"", "\t\"os\"", "", "\t\"github.com/redis/go-redis/v9\""]
        var lines = ["package main", "", "import ("] + imports + [")", ""]
        lines += note(input, prefix: "//")
        var fields: [(String, String)] = [("Addr:", GoQueryCode.string(RedisHost(host: input.host, port: input.port).displayString) + ",")]
        if !input.username.isEmpty { fields.append(("Username:", GoQueryCode.string(input.username) + ",")) }
        fields.append(("Password:", "os.Getenv(\"" + RedisQueryCode.passwordVariable + "\"),"))
        if input.database != 0 { fields.append(("DB:", "\(input.database),")) }
        if input.usesTLS {
            var settings = ["ServerName: " + GoQueryCode.string(input.tlsServerName ?? input.host)]
            if input.allowsInvalidCertificates { settings.append("InsecureSkipVerify: true") }
            fields.append(("TLSConfig:", "&tls.Config{" + settings.joined(separator: ", ") + "},"))
        }
        // Lined up the way gofmt lines up a composite literal’s values.
        let width = fields.map(\.0.count).max() ?? 0
        lines.append("func main() {")
        // Go refuses a variable that’s never used, so ctx comes only with a command to send.
        if !input.steps.isEmpty { lines.append("\tctx := context.Background()") }
        lines.append("\tclient := redis.NewClient(&redis.Options{")
        for (key, value) in fields {
            lines.append("\t\t" + key + String(repeating: " ", count: width - key.count + 1) + value)
        }
        lines += [
            "\t})",
            "\tdefer client.Close()",
            "\t// One connection, so SELECT and transactions apply to the commands after them.",
            "\tconn := client.Conn()",
            "\tdefer conn.Close()",
        ]
        if !input.steps.isEmpty { lines.append("") }
        for step in input.steps {
            let call = "run(ctx, conn, " + step.arguments.map(goArgument).joined(separator: ", ") + ")"
            lines.append("\t// " + step.comment)
            if step.repeatCount > 1 {
                lines += ["\tfor i := 0; i < \(step.repeatCount); i++ {", "\t\t" + call, "\t}"]
            } else {
                lines.append("\t" + call)
            }
        }
        lines += [
            "}",
            "",
            "// run sends a command and prints its reply, or its error.",
            "func run(ctx context.Context, conn *redis.Conn, args ...interface{}) {",
            "\treply, err := conn.Do(ctx, args...).Result()",
            "\tswitch {",
            "\tcase errors.Is(err, redis.Nil):",
            "\t\tfmt.Println(\"(nil)\")",
            "\tcase err != nil:",
            "\t\tfmt.Println(\"(error)\", err)",
            "\tdefault:",
            "\t\tfmt.Printf(\"%v\\n\", reply)",
            "\t}",
            "}",
        ]
        return lines
    }

    private static func goArgument(_ data: Data) -> String {
        if let text = text(data) { return GoQueryCode.string(text) }
        return "[]byte(\"" + byteEscapes(data) + "\")"
    }

    // MARK: Ruby

    static func ruby(_ input: RedisQueryCodeInput) -> [String] {
        var lines: [String] = []
        if input.usesTLS, input.allowsInvalidCertificates { lines.append("require \"openssl\"") }
        lines += ["require \"redis\"", ""]
        lines += note(input, prefix: "#")
        var settings = ["  host: " + RubyQueryCode.string(input.host), "  port: \(input.port)"]
        if !input.username.isEmpty { settings.append("  username: " + RubyQueryCode.string(input.username)) }
        settings.append("  password: ENV[\"" + RedisQueryCode.passwordVariable + "\"]")
        if input.database != 0 { settings.append("  db: \(input.database)") }
        if input.usesTLS {
            settings.append("  ssl: true")
            if input.allowsInvalidCertificates { settings.append("  ssl_params: { verify_mode: OpenSSL::SSL::VERIFY_NONE }") }
        }
        lines.append("redis = Redis.new(")
        lines.append(settings.joined(separator: ",\n"))
        lines += [
            ")",
            "",
            "def run(redis, *arguments)",
            "  p redis.call(*arguments)",
            "rescue Redis::CommandError => error",
            "  puts \"(error) #{error.message}\"",
            "end",
            "",
        ]
        for step in input.steps {
            let call = "run(redis, " + step.arguments.map(rubyArgument).joined(separator: ", ") + ")"
            lines.append("# " + step.comment)
            lines.append(step.repeatCount > 1 ? "\(step.repeatCount).times { " + call + " }" : call)
        }
        return lines
    }

    private static func rubyArgument(_ data: Data) -> String {
        if let text = text(data) { return RubyQueryCode.string(text) }
        return "\"" + byteEscapes(data, uppercase: true).replacingOccurrences(of: "#", with: "\\#") + "\".b"
    }

    // MARK: PHP

    static func php(_ input: RedisQueryCodeInput) -> [String] {
        var lines = ["<?php", "", "require __DIR__ . '/vendor/autoload.php';", ""]
        lines += note(input, prefix: "//")
        lines.append("$client = new Predis\\Client([")
        lines.append("    'scheme' => '" + (input.usesTLS ? "tls" : "tcp") + "',")
        lines.append("    'host' => " + PHPQueryCode.string(input.host) + ",")
        lines.append("    'port' => \(input.port),")
        if !input.username.isEmpty { lines.append("    'username' => " + PHPQueryCode.string(input.username) + ",") }
        lines.append("    'password' => getenv('" + RedisQueryCode.passwordVariable + "') ?: null,")
        if input.database != 0 { lines.append("    'database' => \(input.database),") }
        if input.usesTLS {
            var ssl: [String] = []
            if let name = input.tlsServerName { ssl.append("'peer_name' => " + PHPQueryCode.string(name)) }
            if input.allowsInvalidCertificates { ssl += ["'verify_peer' => false", "'verify_peer_name' => false"] }
            if !ssl.isEmpty { lines.append("    'ssl' => [" + ssl.joined(separator: ", ") + "],") }
        }
        lines += [
            "]);",
            "",
            "// Sends a command and prints its reply, or its error.",
            "function run(Predis\\Client $client, array $arguments): void",
            "{",
            "    $reply = $client->executeRaw($arguments, $error);",
            "    if ($error) {",
            "        echo \"(error) {$reply}\\n\";",
            "    } else {",
            "        var_export($reply);",
            "        echo \"\\n\";",
            "    }",
            "}",
            "",
        ]
        for step in input.steps {
            let call = "run($client, [" + step.arguments.map(phpArgument).joined(separator: ", ") + "]);"
            // `?>` would end the PHP code, even in a comment.
            lines.append("// " + step.comment.replacingOccurrences(of: "?>", with: "? >", options: .literal))
            if step.repeatCount > 1 {
                lines += ["for ($i = 0; $i < \(step.repeatCount); $i++) {", "    " + call, "}"]
            } else {
                lines.append(call)
            }
        }
        return lines
    }

    private static func phpArgument(_ data: Data) -> String {
        if let text = text(data) { return PHPQueryCode.string(text) }
        return "\"" + byteEscapes(data).replacingOccurrences(of: "$", with: "\\$") + "\""
    }

    // MARK: Rust

    static func rust(_ input: RedisQueryCodeInput) -> [String] {
        let scheme = input.usesTLS ? "rediss" : "redis"
        let address = RedisHost(host: input.host, port: input.port).displayString
        let url = scheme + "://" + address + (input.usesTLS && input.allowsInvalidCertificates ? "/#insecure" : "")
        var lines = ["// Cargo.toml: redis" + (input.usesTLS ? " (with the \"tls-native-tls\" feature)" : "") + "."]
        lines += note(input, prefix: "//")
        lines += [
            "use redis::{Connection, Value};",
            "",
            "fn main() -> redis::RedisResult<()> {",
            "    let client = redis::Client::open(" + rustString(url) + ")?;",
            "    let mut con = client.get_connection()?;",
            "    if let Ok(password) = std::env::var(\"" + RedisQueryCode.passwordVariable + "\") {",
        ]
        if input.username.isEmpty {
            lines.append("        redis::cmd(\"AUTH\").arg(password).query::<()>(&mut con)?;")
        } else {
            lines.append("        redis::cmd(\"AUTH\").arg(" + rustString(input.username) + ").arg(password).query::<()>(&mut con)?;")
        }
        lines.append("    }")
        if input.database != 0 { lines.append("    redis::cmd(\"SELECT\").arg(\(input.database)).query::<()>(&mut con)?;") }
        lines.append("")
        for step in input.steps {
            let name = rustString(String(decoding: step.arguments[0], as: UTF8.self))
            let call = "run(&mut con, redis::cmd(" + name + ")" + step.arguments.dropFirst().map { ".arg(" + rustArgument($0) + ")" }.joined() + ");"
            lines.append("    // " + step.comment)
            if step.repeatCount > 1 {
                lines += ["    for _ in 0..\(step.repeatCount) {", "        " + call, "    }"]
            } else {
                lines.append("    " + call)
            }
        }
        lines += [
            "    Ok(())",
            "}",
            "",
            "/// Sends a command and prints its reply, or its error.",
            "fn run(con: &mut Connection, command: &redis::Cmd) {",
            "    match command.query::<Value>(con) {",
            "        Ok(value) => println!(\"{}\", show(&value)),",
            "        Err(error) => println!(\"(error) {error}\"),",
            "    }",
            "}",
            "",
            "fn show(value: &Value) -> String {",
            "    match value {",
            "        Value::Nil => \"(nil)\".to_string(),",
            "        Value::Int(number) => number.to_string(),",
            "        Value::BulkString(bytes) => format!(\"{:?}\", String::from_utf8_lossy(bytes)),",
            "        Value::Array(items) => format!(\"[{}]\", items.iter().map(show).collect::<Vec<_>>().join(\", \")),",
            "        Value::SimpleString(text) => text.clone(),",
            "        Value::Okay => \"OK\".to_string(),",
            "        other => format!(\"{other:?}\"),",
            "    }",
            "}",
        ]
        return lines
    }

    private static func rustArgument(_ data: Data) -> String {
        if let text = text(data) { return rustString(text) }
        return "&b\"" + byteEscapes(data) + "\"[..]"
    }

    /// A Rust string literal: quotes and backslashes escaped, invisible characters as `\u{…}`.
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
