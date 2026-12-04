import Foundation
import Testing
@testable import PuggleDBKit

/// Redis commands as programs in eight languages: the connection’s settings (the password from REDIS_PASSWORD),
/// one connection kept for the whole program, each command sent with the library’s generic call, repeats as loops,
/// and arguments that aren’t UTF-8 written as bytes.
@Suite("Redis Query Code", .timeLimit(.minutes(1)))
struct RedisQueryCodeTests {
    private static let profile = RedisProfile(name: "Cache", hosts: [RedisHost(host: "cache.example.com", port: 6380)], username: "app", database: 2,
                                              tls: TLSSettings(isEnabled: true, allowsInvalidCertificates: true), tlsServerName: "redis.example.com")
    private static let script = RedisScript("SET greeting \"hello \\\"pug\\\"\"\n3 INCR visits\nSET bin \"\\xff\\x00#{$x}\"\nSELECT 4\nMULTI\nBLPOP jobs 5\nEXEC")
    private static let plain = RedisProfile(hosts: [RedisHost(host: "localhost")])

    private func code(_ language: RedisQueryCode.Language, profile: RedisProfile = profile) -> String {
        RedisQueryCode.generate(Self.script, profile: profile, language: language)
    }

    @Test("Languages have names, file extensions and the libraries they use")
    func languages() {
        #expect(RedisQueryCode.Language.allCases.count == 8)
        #expect(RedisQueryCode.Language.allCases.map(\.libraryName) == ["redis-py", "node-redis", "Jedis", "StackExchange.Redis", "go-redis", "redis-rb",
                                                                        "Predis", "redis-rs"])
        #expect(RedisQueryCode.Language.allCases.map(\.fileExtension) == ["py", "js", "java", "cs", "go", "rb", "php", "rs"])
        #expect(RedisQueryCode.Language.javascript.displayName == "JavaScript (Node.js)")
    }

    @Test("Python is redis-py on one connection, replies printed raw, errors printed and passed: catches SELECT landing on another pooled connection")
    func python() {
        #expect(code(.python) == """
            import os

            import redis

            r = redis.Redis(
                host="cache.example.com",
                port=6380,
                username="app",
                password=os.environ.get("REDIS_PASSWORD"),
                db=2,
                ssl=True,
                ssl_cert_reqs="none",
                ssl_check_hostname=False,
                single_connection_client=True,
            )
            # Replies print as the server sends them.
            r.response_callbacks.clear()


            def run(*args):
                try:
                    print(r.execute_command(*args))
                except redis.ResponseError as error:
                    print(f"(error) {error}")


            # SET greeting "hello \\"pug\\""
            run("SET", "greeting", 'hello "pug"')
            # 3 INCR visits
            for _ in range(3):
                run("INCR", "visits")
            # SET bin "\\xff\\x00#{$x}"
            run("SET", "bin", b"\\xff\\x00#{$x}")
            # SELECT 4
            run("SELECT", "4")
            # MULTI
            run("MULTI")
            # BLPOP jobs 5
            run("BLPOP", "jobs", "5")
            # EXEC
            run("EXEC")

            """)
        let plain = code(.python, profile: Self.plain)
        #expect(!plain.contains("ssl") && !plain.contains("db=") && !plain.contains("username"))
    }

    @Test("JavaScript is node-redis with sendCommand, a Buffer for bytes, and TLS settings on the socket: catches binary values sent as text")
    func javascript() {
        let text = code(.javascript)
        #expect(text.hasPrefix("const { createClient } = require(\"redis\");\n\nconst client = createClient({\n  username: \"app\",\n  password: process.env.REDIS_PASSWORD,\n  database: 2,\n"))
        #expect(text.contains("    tls: true,\n    servername: \"redis.example.com\",\n    rejectUnauthorized: false,\n"))
        #expect(text.contains("    await run(\"SET\", \"bin\", Buffer.from(\"ff00237b24787d\", \"hex\"));"))
        #expect(text.contains("    for (let i = 0; i < 3; i++) {\n      await run(\"INCR\", \"visits\");\n    }"))
        #expect(text.contains("    console.log(await client.sendCommand(args));"))
        #expect(!code(.javascript, profile: Self.plain).contains("tls"))
    }

    @Test("Java is Jedis with any command name and bytes from hex, printing replies as text: catches module commands Jedis has no enum for")
    func java() {
        let text = code(.java)
        #expect(text.contains("import java.util.HexFormat;"))
        #expect(text.contains("            .user(\"app\")\n            .password(System.getenv(\"REDIS_PASSWORD\"))\n            .database(2)\n            .ssl(true)\n            .build();"))
        #expect(text.contains("        try (Jedis jedis = new Jedis(new HostAndPort(\"cache.example.com\", 6380), config)) {"))
        #expect(text.contains("            run(jedis, \"SET\", \"bin\", HexFormat.of().parseHex(\"ff00237b24787d\"));"))
        #expect(text.contains("        ProtocolCommand command = () -> name;"))
        #expect(!RedisQueryCode.generate(commands: [RedisCommand("PING")], profile: Self.plain, language: .java).contains("HexFormat"))
        // Java reads \u escapes even in comments, so they’re broken up there.
        let unicode = RedisQueryCode.generate(RedisScript(#"ECHO \u000a"#), profile: Self.plain, language: .java)
        #expect(unicode.contains("            // ECHO \\ u000a"))
    }

    @Test("C# is StackExchange.Redis, switching databases with GetDatabase and leaving out what its shared connection can’t send: catches MULTI sent on a multiplexed connection")
    func csharp() {
        let text = code(.csharp)
        #expect(text.contains("    EndPoints = { { \"cache.example.com\", 6380 } },\n    User = \"app\",\n"))
        #expect(text.contains("    Ssl = true,\n    SslHost = \"redis.example.com\",\n};\n// The connection accepts invalid certificates.\noptions.CertificateValidation += (_, _, _, _) => true;"))
        #expect(text.contains("var db = redis.GetDatabase(2);"))
        #expect(text.contains("await Run(\"SET\", \"bin\", Convert.FromHexString(\"FF00237B24787D\"));"))
        #expect(text.contains("// SELECT 4\ndb = redis.GetDatabase(4);"))
        #expect(text.contains("// MULTI\n// StackExchange.Redis shares its connection between callers, so it runs transactions with db.CreateTransaction()\n// instead of sending MULTI."))
        #expect(text.contains("// BLPOP jobs 5\n// StackExchange.Redis shares its connection between callers, so it doesn’t send commands that block it."))
        #expect(!text.contains("Run(\"MULTI\"") && !text.contains("Run(\"BLPOP\""))
        #expect(text.contains("for (var i = 0; i < 3; i++)\n{\n    await Run(\"INCR\", \"visits\");\n}"))
    }

    @Test("With nothing to send, Go leaves out ctx and C# its Run and Text, and neither ends main in a blank line: catches Go refusing a variable never used, and C# warning of a function never called")
    func nothingToSend() {
        let go = RedisQueryCode.generate(RedisScript(""), profile: Self.plain, language: .go)
        #expect(!go.contains("ctx :="))
        #expect(go.contains("func main() {\n\tclient := redis.NewClient(&redis.Options{"))
        #expect(go.contains("\tconn := client.Conn()\n\tdefer conn.Close()\n}\n\n// run sends a command and prints its reply, or its error.\n"))
        for script in ["", "MULTI\nSELECT 1\nBLPOP q 0\nEXEC"] {
            let csharp = RedisQueryCode.generate(RedisScript(script), profile: Self.plain, language: .csharp)
            #expect(!csharp.contains("Run(") && !csharp.contains("Text("), "\(script)")
            #expect(!csharp.hasSuffix("\n\n"), "\(script)")
        }
        let sent = RedisQueryCode.generate(RedisScript("MULTI\nPING\nEXEC"), profile: Self.plain, language: .csharp)
        #expect(sent.contains("await Run(\"PING\");") && sent.contains("async Task Run(string command, params object[] arguments)"))
        #expect(RedisQueryCode.generate(RedisScript("PING"), profile: Self.plain, language: .go).contains("func main() {\n\tctx := context.Background()\n"))
    }

    @Test("Go is go-redis on one pinned connection, its options lined up as gofmt does: catches SELECT applied to a pooled connection")
    func go() {
        #expect(code(.go) == """
            package main

            import (
            \t"context"
            \t"crypto/tls"
            \t"errors"
            \t"fmt"
            \t"os"

            \t"github.com/redis/go-redis/v9"
            )

            func main() {
            \tctx := context.Background()
            \tclient := redis.NewClient(&redis.Options{
            \t\tAddr:      "cache.example.com:6380",
            \t\tUsername:  "app",
            \t\tPassword:  os.Getenv("REDIS_PASSWORD"),
            \t\tDB:        2,
            \t\tTLSConfig: &tls.Config{ServerName: "redis.example.com", InsecureSkipVerify: true},
            \t})
            \tdefer client.Close()
            \t// One connection, so SELECT and transactions apply to the commands after them.
            \tconn := client.Conn()
            \tdefer conn.Close()

            \t// SET greeting "hello \\"pug\\""
            \trun(ctx, conn, "SET", "greeting", "hello \\"pug\\"")
            \t// 3 INCR visits
            \tfor i := 0; i < 3; i++ {
            \t\trun(ctx, conn, "INCR", "visits")
            \t}
            \t// SET bin "\\xff\\x00#{$x}"
            \trun(ctx, conn, "SET", "bin", []byte("\\xff\\x00#{$x}"))
            \t// SELECT 4
            \trun(ctx, conn, "SELECT", "4")
            \t// MULTI
            \trun(ctx, conn, "MULTI")
            \t// BLPOP jobs 5
            \trun(ctx, conn, "BLPOP", "jobs", "5")
            \t// EXEC
            \trun(ctx, conn, "EXEC")
            }

            // run sends a command and prints its reply, or its error.
            func run(ctx context.Context, conn *redis.Conn, args ...interface{}) {
            \treply, err := conn.Do(ctx, args...).Result()
            \tswitch {
            \tcase errors.Is(err, redis.Nil):
            \t\tfmt.Println("(nil)")
            \tcase err != nil:
            \t\tfmt.Println("(error)", err)
            \tdefault:
            \t\tfmt.Printf("%v\\n", reply)
            \t}
            }

            """)
        let plain = code(.go, profile: Self.plain)
        #expect(!plain.contains("crypto/tls"))
        #expect(plain.contains("\t\tAddr:     \"localhost:6379\",\n\t\tPassword: os.Getenv(\"REDIS_PASSWORD\"),\n"))
        let ipv6 = RedisQueryCode.generate(commands: [RedisCommand("PING")], profile: RedisProfile(hosts: [RedisHost(host: "::1")]), language: .go)
        #expect(ipv6.contains("Addr:     \"[::1]:6379\","))
    }

    @Test("Ruby is redis-rb’s call, bytes as a binary string with # escaped, repeats as times: catches #{…} read as interpolation")
    func ruby() {
        let text = code(.ruby)
        #expect(text.hasPrefix("require \"openssl\"\nrequire \"redis\"\n"))
        #expect(text.contains("  db: 2,\n  ssl: true,\n  ssl_params: { verify_mode: OpenSSL::SSL::VERIFY_NONE }\n)"))
        #expect(text.contains("run(redis, \"SET\", \"bin\", \"\\xFF\\x00\\#{$x}\".b)"))
        #expect(text.contains("3.times { run(redis, \"INCR\", \"visits\") }"))
        #expect(text.contains("  p redis.call(*arguments)"))
        #expect(!code(.ruby, profile: Self.plain).contains("openssl"))
    }

    @Test("PHP is Predis’s executeRaw, bytes in double quotes with $ escaped, and ?> kept out of comments: catches a value read as a PHP variable")
    func php() {
        let text = code(.php)
        #expect(text.contains("    'scheme' => 'tls',\n"))
        #expect(text.contains("    'ssl' => ['peer_name' => 'redis.example.com', 'verify_peer' => false, 'verify_peer_name' => false],\n"))
        #expect(text.contains("run($client, ['SET', 'bin', \"\\xff\\x00#{\\$x}\"]);"))
        #expect(text.contains("    $reply = $client->executeRaw($arguments, $error);"))
        #expect(code(.php, profile: Self.plain).contains("    'scheme' => 'tcp',\n"))
        let closing = RedisQueryCode.generate(RedisScript("ECHO ?>"), profile: Self.plain, language: .php)
        #expect(closing.contains("// ECHO ? >\nrun($client, ['ECHO', '?>']);"))
    }

    @Test("A command stays in its comment in PHP and Java whatever joins its marks: catches a value that ends the PHP code, or an escape Java reads in a comment")
    func joinedComments() {
        for mark in ["\u{338}", "\u{301}"] {
            let php = RedisQueryCode.generate(RedisScript("ECHO \"?>" + mark + "<?php system('id');\""), profile: Self.plain, language: .php)
            let comment = php.split(separator: "\n").first { $0.hasPrefix("// ECHO") }
            #expect(comment?.utf8.contains("? >".utf8) == true && comment?.utf8.contains("?>".utf8) == false, "\(comment ?? "")")
            let java = RedisQueryCode.generate(RedisScript("ECHO x\\u" + mark + "000a"), profile: Self.plain, language: .java)
            #expect(java.utf8.contains("// ECHO x\\ u".utf8), "\(java.suffix(300))")
        }
    }

    @Test("Rust is redis-rs, signing in and selecting the database after connecting, with byte strings for bytes: catches a password written into the URL")
    func rust() {
        let text = code(.rust)
        #expect(text.hasPrefix("// Cargo.toml: redis (with the \"tls-native-tls\" feature).\nuse redis::{Connection, Value};\n"))
        #expect(text.contains("    let client = redis::Client::open(\"rediss://cache.example.com:6380/#insecure\")?;"))
        #expect(text.contains("        redis::cmd(\"AUTH\").arg(\"app\").arg(password).query::<()>(&mut con)?;"))
        #expect(text.contains("    redis::cmd(\"SELECT\").arg(2).query::<()>(&mut con)?;"))
        #expect(text.contains("    run(&mut con, redis::cmd(\"SET\").arg(\"bin\").arg(&b\"\\xff\\x00#{$x}\"[..]));"))
        #expect(text.contains("    for _ in 0..3 {\n        run(&mut con, redis::cmd(\"INCR\").arg(\"visits\"));\n    }"))
        let plain = code(.rust, profile: Self.plain)
        #expect(plain.contains("redis::Client::open(\"redis://localhost:6379\")"))
        #expect(plain.contains("        redis::cmd(\"AUTH\").arg(password).query::<()>(&mut con)?;"))
        #expect(!plain.contains("SELECT\").arg(2)"))
    }

    @Test("No program holds a password, every one reads REDIS_PASSWORD, and none names a tool: catches a secret in shared code")
    func noSecrets() {
        for language in RedisQueryCode.Language.allCases {
            let text = code(language)
            #expect(text.contains("REDIS_PASSWORD"), "\(language)")
            #expect(!text.lowercased().contains("password\": \"") && !text.contains("hunter2"))
        }
    }

    @Test("Commands that couldn’t be read are left out, and commands given directly are written as lines: catches a broken line turned into code")
    func inputs() {
        let script = RedisScript("PING\nSET \"open\nECHO hi")
        let text = RedisQueryCode.generate(script, profile: Self.plain, language: .python)
        #expect(text.contains("run(\"PING\")") && text.contains("run(\"ECHO\", \"hi\")") && !text.contains("open"))
        let direct = RedisQueryCode.generate(commands: [RedisCommand("SET", "a key", "v")], profile: Self.plain, language: .python)
        #expect(direct.contains("# SET \"a key\" v\nrun(\"SET\", \"a key\", \"v\")"))
    }

    @Test("Clusters and sentinels get a note, and a given node is where the program connects: catches a Sentinel program aimed at the sentinel")
    func deployments() {
        let sentinel = RedisProfile(deployment: .sentinel, hosts: [RedisHost(host: "sentinel.example.com", port: 26379)])
        let toSentinel = RedisQueryCode.generate(commands: [RedisCommand("PING")], profile: sentinel, language: .python)
        #expect(toSentinel.contains("# These are the first sentinel’s host and port"))
        let toPrimary = RedisQueryCode.generate(commands: [RedisCommand("PING")], profile: sentinel, node: RedisNode(host: "10.0.0.7", port: 6379),
                                                language: .python)
        #expect(toPrimary.contains("host=\"10.0.0.7\"") && toPrimary.contains("# This connects to the primary directly"))
        let cluster = RedisProfile(deployment: .cluster, hosts: [RedisHost(host: "node1", port: 7000)])
        #expect(RedisQueryCode.generate(commands: [RedisCommand("PING")], profile: cluster, language: .go).contains("// This connects to one node of the cluster"))
    }
}
