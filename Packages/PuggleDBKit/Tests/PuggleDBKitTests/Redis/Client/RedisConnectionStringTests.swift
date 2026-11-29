import Foundation
import Testing
@testable import PuggleDBKit

/// `redis://` and `rediss://` connection strings, and bare `host:port`, read into settings and written back.
@Suite("Redis connection strings", .timeLimit(.minutes(1)))
struct RedisConnectionStringTests {
    private func parse(_ text: String) throws -> (profile: RedisProfile, password: String?) {
        try RedisConnectionString.parse(text)
    }

    private func error(_ text: String) -> ConnectionStringError? {
        do {
            _ = try RedisConnectionString.parse(text)
            return nil
        } catch {
            return error as? ConnectionStringError
        }
    }

    // MARK: Reading

    @Test("A full string fills the user, password, host, port, database and TLS: catches a part dropped or misread")
    func fullString() throws {
        let (profile, password) = try parse("rediss://alice:s3cret@cache.example.com:6380/4")
        #expect(profile.username == "alice")
        #expect(password == "s3cret")
        #expect(profile.hosts == [RedisHost(host: "cache.example.com", port: 6380)])
        #expect(profile.database == 4)
        #expect(profile.usesTLS)
        let plain = try parse("redis://localhost")
        #expect(plain.profile.hosts == [RedisHost(host: "localhost", port: 6379)])
        #expect(!plain.profile.usesTLS)
        #expect(plain.password == nil)
        #expect(plain.profile.database == 0)
    }

    @Test("User info splits at the last @, then the first colon: catches passwords holding @ or : cut apart", arguments: [
        ("redis://:p@ss:w@rd@host", "", "p@ss:w@rd"),
        ("redis://user:pa:ss@host", "user", "pa:ss"),
        ("redis://:secret@host", "", "secret"),
        ("redis://alice@host", "alice", nil),
        ("redis://alice:@host", "alice", ""),
        ("redis://al%40ice:p%2Fw%3F@host", "al@ice", "p/w?"),
        ("redis://u:100%sure@host", "u", "100%sure"),
    ] as [(String, String, String?)])
    func userInfo(_ text: String, _ user: String, _ password: String?) throws {
        let parsed = try parse(text)
        #expect(parsed.profile.username == user)
        #expect(parsed.password == password)
        #expect(parsed.profile.hosts == [RedisHost(host: "host")])
    }

    @Test("Bracketed IPv6, several hosts and bare host:port read as servers: catches IPv6 colons taken for ports", arguments: [
        ("redis://[::1]:6380", [RedisHost(host: "::1", port: 6380)]),
        ("redis://[fe80::1%25en0]", [RedisHost(host: "fe80::1%en0")]),
        ("redis://a:7000,b:7001,[::1]:7002", [RedisHost(host: "a", port: 7000), RedisHost(host: "b", port: 7001), RedisHost(host: "::1", port: 7002)]),
        ("redis://", [RedisHost(host: "localhost")]),
        ("redis://:pw@", [RedisHost(host: "localhost")]),
        ("db.example.com", [RedisHost(host: "db.example.com")]),
        ("10.0.0.5:6390", [RedisHost(host: "10.0.0.5", port: 6390)]),
        ("[2001:db8::7]:6379", [RedisHost(host: "2001:db8::7")]),
        ("REDIS://Host:1", [RedisHost(host: "Host", port: 1)]),
    ])
    func hosts(_ text: String, _ hosts: [RedisHost]) throws {
        #expect(try parse(text).profile.hosts == hosts)
    }

    @Test("Options fill their fields, unknown ones are kept as written: catches options lost on the way in")
    func options() throws {
        let (profile, _) = try parse(
            "rediss://host/2?protocol=2&timeout=1.5&command_timeout=0&name=Reports%20app&sni=cache.internal&ssl_cert_reqs=none&ssl_check_hostname=false&retry=3&family=6"
        )
        #expect(profile.protocolPreference == .resp2)
        #expect(profile.connectTimeoutSeconds == 2)
        #expect(profile.commandTimeoutSeconds == 0)
        #expect(profile.clientName == "Reports app")
        #expect(profile.tlsServerName == "cache.internal")
        #expect(profile.tls.allowsInvalidCertificates)
        #expect(profile.tls.allowsInvalidHostnames)
        #expect(profile.extraParameters == ["retry": "3", "family": "6"])
        #expect(profile.database == 2)
        #expect(try parse("redis://h?protocol=3&connect_timeout=500ms&client_name=x").profile.protocolPreference == .resp3)
        #expect(try parse("redis://h?connect_timeout=500ms").profile.connectTimeoutSeconds == 1)
        #expect(try parse("redis://h?timeout=10s").profile.connectTimeoutSeconds == 10)
        #expect(try parse("redis://h?socket_timeout=7").profile.commandTimeoutSeconds == 7)
        #expect(try parse("redis://h?client_name=x").profile.clientName == "x")
        #expect(try parse("redis://h?db=9").profile.database == 9)
        #expect(try parse("redis://h?ssl_cert_reqs=required").profile.tls.allowsInvalidCertificates == false)
    }

    // MARK: Refusals

    @Test("Strings that can't be read are refused with a sentence: catches a typo read as something else", arguments: [
        ("", ConnectionStringError.emptyRedis),
        ("   ", .emptyRedis),
        ("redis-sentinel://h:26379", .notRedis),
        ("http://h", .notRedis),
        ("h/0", .notRedis),
        ("redis://h/cache", .invalidRedisDatabase("cache")),
        ("redis://h/-1", .invalidRedisDatabase("-1")),
        ("redis://h:abc", .invalidPort("h")),
        ("redis://h:70000", .invalidPort("h")),
        ("redis://h:1:2", .invalidPort("h")),
        ("redis://[::1", .invalidHost("[")),
        ("redis://[::1]x", .invalidHost("[::1]")),
        ("redis://[abc]", .invalidHost("[abc]")),
        ("redis://a,,b", .emptyHost),
        ("redis://u:p@h/0?name=a@b", .unescapedUserInfo),
        ("redis://u:pa ss@h", .unescapedUserInfo),
        ("redis://h?protocol=4", .invalidOptionValue(key: "protocol", value: "4", expected: "2 or 3")),
        ("redis://h?timeout=soon", .invalidOptionValue(key: "timeout", value: "soon", expected: "a number of seconds, like 10")),
        ("redis://h?ssl_cert_reqs=maybe", .invalidOptionValue(key: "ssl_cert_reqs", value: "maybe", expected: "none, optional or required")),
        ("redis://h?verbose", .incompleteOption("verbose")),
        ("redis://h?password=hunter2", .unsupportedSecretOption("password")),
        ("redis://h?ssl_password=x", .unsupportedSecretOption("ssl_password")),
        ("redis://h/%zz", .invalidPercentEncoding(part: "database number")),
    ])
    func refusals(_ text: String, _ expected: ConnectionStringError) {
        #expect(error(text) == expected)
    }

    @Test("Error sentences never quote the password: catches a secret shown in an alert")
    func errorsKeepSecrets() {
        // Without the @host, "user:password" reads as a host and its port.
        let missingHost = error("redis://admin:hunter2")
        #expect(missingHost == .invalidPort("admin"))
        #expect(missingHost?.errorDescription?.contains("hunter2") == false)
        #expect(error("redis://h?password=hunter2")?.errorDescription?.contains("hunter2") == false)
        #expect(ConnectionStringError.invalidRedisDatabase("x").errorDescription == "“x” isn’t a database number. Redis numbers its databases from 0, like redis://localhost:6379/2.")
    }

    // MARK: Writing

    @Test("Settings write back as a string that reads back the same: catches a field formatting can't carry")
    func roundTrip() throws {
        var profile = RedisProfile(hosts: [RedisHost(host: "cache.example.com", port: 6380), RedisHost(host: "::1", port: 7000)], username: "al@ice",
                                   database: 3, tls: TLSSettings(isEnabled: true, allowsInvalidCertificates: true, allowsInvalidHostnames: true),
                                   tlsServerName: "redis.internal", protocolPreference: .resp3, connectTimeoutSeconds: 5, commandTimeoutSeconds: 0,
                                   clientName: "PuggleDB tests", extraParameters: ["family": "4"])
        profile.name = "Not in the string"
        let text = RedisConnectionString.format(profile, password: "p@ss:w/rd?")
        #expect(text == "rediss://al%40ice:p%40ss%3Aw%2Frd%3F@cache.example.com:6380,[::1]:7000/3?protocol=3&connect_timeout=5&command_timeout=0&name=PuggleDB%20tests&sni=redis.internal&ssl_cert_reqs=none&ssl_check_hostname=false&family=4")
        let (parsed, password) = try parse(text)
        #expect(password == "p@ss:w/rd?")
        #expect(parsed.hosts == profile.hosts)
        #expect(parsed.username == profile.username)
        #expect(parsed.database == profile.database)
        #expect(parsed.tls == profile.tls)
        #expect(parsed.tlsServerName == profile.tlsServerName)
        #expect(parsed.protocolPreference == profile.protocolPreference)
        #expect(parsed.connectTimeoutSeconds == profile.connectTimeoutSeconds)
        #expect(parsed.commandTimeoutSeconds == profile.commandTimeoutSeconds)
        #expect(parsed.clientName == profile.clientName)
        #expect(parsed.extraParameters == profile.extraParameters)
    }

    @Test("The password appears only when it's given, and default ports are left out: catches a secret written by accident")
    func formatWithoutPassword() {
        let profile = RedisProfile(hosts: [RedisHost(host: "localhost")])
        #expect(RedisConnectionString.format(profile) == "redis://localhost")
        #expect(RedisConnectionString.format(profile, password: "pw") == "redis://:pw@localhost")
        let user = RedisProfile(hosts: [RedisHost(host: "h", port: 6380)], username: "bob")
        #expect(RedisConnectionString.format(user) == "redis://bob@h:6380")
        #expect(RedisConnectionString.looksLikeConnectionString("  REDISS://x"))
        #expect(!RedisConnectionString.looksLikeConnectionString("mongodb://x"))
    }
}
