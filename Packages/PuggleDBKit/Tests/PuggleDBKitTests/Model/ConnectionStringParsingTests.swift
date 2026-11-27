import Foundation
import Testing
@testable import PuggleDBKit

private func address(_ host: String, _ port: Int? = nil) -> HostAddress {
    ModelTestSupport.address(host, port)
}

/// What a `mongodb://` string parses to: no auth unless `user` is given, in which case the
/// mechanism is negotiated (`.automatic`), as the connection-string spec implies.
private func components(
    _ addresses: [HostAddress],
    user: String? = nil,
    password: String? = nil,
    database: String? = nil,
    extras: [ConnectionOption] = []
) -> ConnectionStringComponents {
    ConnectionStringComponents(
        endpoint: .hosts(addresses),
        auth: user.map { Authentication(mechanism: .automatic, username: $0) } ?? Authentication(),
        password: password,
        defaultDatabase: database,
        extraOptions: extras
    )
}

/// Connection strings parse per MongoDB's connection-string spec. The cases follow the
/// spec's own test files (host identifiers, auth, invalid URIs), rewritten here as arguments.
/// Where PuggleDB deviates on purpose, a case expects our behavior. Options are in
/// `ConnectionStringOptionTests`; credentials leaking into errors in `ConnectionStringLeakTests`.
@Suite("Connection string parsing")
struct ConnectionStringParsingTests {
    struct ValidCase: Sendable, CustomTestStringConvertible {
        var name: String
        var uri: String
        var expected: ConnectionStringComponents
        var testDescription: String { name }
    }

    struct InvalidCase: Sendable, CustomTestStringConvertible {
        var name: String
        var uri: String
        var expected: ConnectionStringError
        var testDescription: String { name }
    }

    // MARK: Hosts and user info

    static let hostCases: [ValidCase] = [
        ValidCase(name: "IPv4 host without port", uri: "mongodb://127.0.0.1", expected: components([address("127.0.0.1")])),
        ValidCase(name: "IPv4 host with port", uri: "mongodb://127.0.0.1:27018", expected: components([address("127.0.0.1", 27018)])),
        ValidCase(name: "IP literal without port", uri: "mongodb://[::1]", expected: components([address("::1")])),
        ValidCase(name: "IP literal with port", uri: "mongodb://[::1]:27019", expected: components([address("::1", 27019)])),
        ValidCase(name: "hostname without port", uri: "mongodb://example.com", expected: components([address("example.com")])),
        ValidCase(name: "hostname with port", uri: "mongodb://example.com:27020", expected: components([address("example.com", 27020)])),
        ValidCase(name: "hostname resembling IPv4", uri: "mongodb://256.0.0.1", expected: components([address("256.0.0.1")])),
        ValidCase(
            name: "several hosts in mixed formats", uri: "mongodb://127.0.0.1,[::1]:27018,example.com:27019",
            expected: components([address("127.0.0.1"), address("::1", 27018), address("example.com", 27019)])
        ),
        ValidCase(
            name: "UTF-8 hosts", uri: "mongodb://bücher.example.com,umläut.example.com/",
            expected: components([address("bücher.example.com"), address("umläut.example.com")])
        ),
    ]

    @Test("Host identifiers split into hosts and optional ports, IP literals without brackets: catches a misread host list",
          arguments: hostCases)
    func hostIdentifiers(_ testCase: ValidCase) throws {
        #expect(try ConnectionString.parse(testCase.uri) == testCase.expected)
    }

    static let authCases: [ValidCase] = [
        ValidCase(
            name: "IPv4 host, no database", uri: "mongodb://alice:foo@127.0.0.1",
            expected: components([address("127.0.0.1")], user: "alice", password: "foo")
        ),
        ValidCase(
            name: "IPv4 host with database", uri: "mongodb://alice:foo@127.0.0.1/test",
            expected: components([address("127.0.0.1")], user: "alice", password: "foo", database: "test")
        ),
        ValidCase(
            name: "IP literal, no database", uri: "mongodb://bob:bar@[::1]:27018",
            expected: components([address("::1", 27018)], user: "bob", password: "bar")
        ),
        ValidCase(
            name: "IP literal with database", uri: "mongodb://bob:bar@[::1]:27018/admin",
            expected: components([address("::1", 27018)], user: "bob", password: "bar", database: "admin")
        ),
        ValidCase(
            name: "hostname with database", uri: "mongodb://eve:baz@example.com/db2",
            expected: components([address("example.com")], user: "eve", password: "baz", database: "db2")
        ),
        ValidCase(
            name: "several hosts, no database", uri: "mongodb://alice:secret@127.0.0.1,example.com:27018",
            expected: components([address("127.0.0.1"), address("example.com", 27018)], user: "alice", password: "secret")
        ),
        ValidCase(
            name: "several hosts with database", uri: "mongodb://alice:secret@example.com,[::1]:27019/admin",
            expected: components([address("example.com"), address("::1", 27019)], user: "alice", password: "secret", database: "admin")
        ),
        ValidCase(
            name: "username without password: password is nil", uri: "mongodb://alice@127.0.0.1",
            expected: components([address("127.0.0.1")], user: "alice")
        ),
        ValidCase(
            name: "username with empty password: password is empty", uri: "mongodb://alice:@127.0.0.1",
            expected: components([address("127.0.0.1")], user: "alice", password: "")
        ),
        ValidCase(
            name: "escaped username and database", uri: "mongodb://%40l%3Ace%2F%3D@example.com/my%3Ddb",
            expected: components([address("example.com")], user: "@l:ce/=", database: "my=db")
        ),
        ValidCase(
            name: "sub-delimiters in user info need no escaping", uri: "mongodb://!$&'()*+,;=:!$&'()*+,;=@127.0.0.1/admin",
            expected: components([address("127.0.0.1")], user: "!$&'()*+,;=", password: "!$&'()*+,;=", database: "admin")
        ),
        // MongoDB's spec reads a raw `@` in an option as part of the value. PuggleDB refuses it
        // (ConnectionStringLeakTests), so an encoded one is the way to write it.
        ValidCase(
            name: "an encoded at-sign in an option isn't user info", uri: "mongodb://alice:secret@example.com/admin?srvServiceName=my%40service",
            expected: components(
                [address("example.com")], user: "alice", password: "secret", database: "admin",
                extras: [ModelTestSupport.option("srvServiceName", "my@service")]
            )
        ),
    ]

    @Test("User info splits into a decoded username and password, and the path is the database: catches credentials read as hosts",
          arguments: authCases)
    func userInfo(_ testCase: ValidCase) throws {
        #expect(try ConnectionString.parse(testCase.uri) == testCase.expected)
    }

    @Test("A username without authMechanism negotiates, and no username means no auth: catches connecting without credentials")
    func mechanismImpliedByUserInfo() throws {
        #expect(try ConnectionString.parse("mongodb://alice@localhost").auth == Authentication(mechanism: .automatic, username: "alice"))
        #expect(try ConnectionString.parse("mongodb://localhost").auth == Authentication())
        #expect(try ConnectionString.parse("mongodb://@localhost").auth == Authentication())
    }

    // MARK: Text handling

    @Test("Leading and trailing whitespace is ignored: catches a pasted newline failing the parse")
    func trimsWhitespace() throws {
        let parsed = try ConnectionString.parse("  \tmongodb://localhost:27017/shop \n")
        #expect(parsed == components([address("localhost", 27017)], database: "shop"))
    }

    @Test("The scheme matches in any case: catches rejecting MongoDB:// copied from documentation",
          arguments: ["MONGODB://localhost", "MongoDB://localhost", "mongoDB://localhost/"])
    func schemeIgnoresCase(_ uri: String) throws {
        #expect(try ConnectionString.parse(uri) == components([address("localhost")]))
    }

    @Test("The SRV scheme matches in any case: catches MONGODB+SRV:// read as a plain host list")
    func srvSchemeIgnoresCase() throws {
        #expect(try ConnectionString.parse("MongoDB+SRV://cluster0.example.net").endpoint == .srv(hostname: "cluster0.example.net"))
    }

    @Test("A plus sign stays a plus, never a space: catches form-decoding user info or option values")
    func plusIsLiteral() throws {
        let parsed = try ConnectionString.parse("mongodb://a+b:c+d@localhost/?appName=x+y&replicaSet=r+s&w=m+n")
        #expect(parsed.auth.username == "a+b")
        #expect(parsed.password == "c+d")
        #expect(parsed.appName == "x+y")
        #expect(parsed.replicaSetName == "r+s")
        #expect(parsed.extraOptions == [ModelTestSupport.option("w", "m+n")])
    }

    @Test("Username, password, database and option values are percent-decoded: catches saving %40 instead of @")
    func percentDecoding() throws {
        let parsed = try ConnectionString.parse(
            "mongodb://al%69ce:p%40ss%3Aw%2Frd@localhost/caf%C3%A9?appName=Puggle%20DB&replicaSet=rs%2F0&w=a%2Fb"
        )
        #expect(parsed.auth.username == "alice")
        #expect(parsed.password == "p@ss:w/rd")
        #expect(parsed.defaultDatabase == "café")
        #expect(parsed.appName == "Puggle DB")
        #expect(parsed.replicaSetName == "rs/0")
        #expect(parsed.extraOptions == [ModelTestSupport.option("w", "a/b")])
    }

    @Test("Options may follow the hosts without a slash: catches ?tls=true read as part of the host")
    func optionsWithoutSlash() throws {
        let parsed = try ConnectionString.parse("mongodb://example.com?tls=true")
        #expect(parsed.endpoint == .hosts([address("example.com")]))
        #expect(parsed.isTLSEnabled == true)
        #expect(parsed.defaultDatabase == nil)
    }

    // MARK: DNS seed lists

    @Test("A seed list keeps its hostname and leaves TLS unset, so the profile turns TLS on: catches SRV sent in plain text")
    func srvSeed() throws {
        let parsed = try ConnectionString.parse("mongodb+srv://alice:zebra@cluster0.example.net/shop?authSource=admin")
        #expect(parsed.endpoint == .srv(hostname: "cluster0.example.net"))
        #expect(parsed.isTLSEnabled == nil)
        #expect(parsed.auth == Authentication(mechanism: .automatic, username: "alice", source: "admin"))
        #expect(parsed.password == "zebra")
        #expect(parsed.defaultDatabase == "shop")
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(parsed)
        #expect(profile.usesTLS)
    }

    @Test("tls=false on a seed list turns TLS off: catches the SRV default overriding the user's choice")
    func srvWithTLSOff() throws {
        let parsed = try ConnectionString.parse("mongodb+srv://cluster0.example.net/?tls=false")
        #expect(parsed.isTLSEnabled == false)
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(parsed)
        #expect(!profile.usesTLS)
    }

    @Test("A host list leaves TLS off unless the string turns it on: catches TLS forced on for a local server")
    func hostListTLSDefault() throws {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse("mongodb://localhost"))
        #expect(!profile.usesTLS)
        profile.apply(try ConnectionString.parse("mongodb://localhost/?ssl=true"))
        #expect(profile.usesTLS)
    }

    // MARK: Invalid strings

    static let invalidCases: [InvalidCase] = [
        InvalidCase(name: "empty string", uri: "", expected: .empty),
        InvalidCase(name: "only whitespace", uri: "  \n", expected: .empty),
        InvalidCase(name: "invalid scheme", uri: "mongo://localhost:27017", expected: .invalidScheme),
        InvalidCase(name: "no scheme", uri: "localhost:27017", expected: .invalidScheme),
        InvalidCase(name: "missing host", uri: "mongodb://", expected: .missingHost),
        InvalidCase(name: "only a path, no host", uri: "mongodb:///tmp/mongodb-27017.sock/", expected: .missingHost),
        InvalidCase(name: "user info without a host", uri: "mongodb://alice:foo@", expected: .missingHost),
        InvalidCase(name: "double colon", uri: "mongodb://localhost::27017", expected: .invalidPort("localhost")),
        InvalidCase(name: "double colon, trailing slash", uri: "mongodb://localhost::27017/", expected: .invalidPort("localhost")),
        InvalidCase(name: "double colon, no host or port", uri: "mongodb://::", expected: .invalidPort("")),
        InvalidCase(name: "double colon in the second host", uri: "mongodb://localhost,localhost::", expected: .invalidPort("localhost")),
        InvalidCase(name: "double colon before a second host", uri: "mongodb://localhost::27017,abc", expected: .invalidPort("localhost")),
        InvalidCase(name: "negative port", uri: "mongodb://localhost:-1", expected: .invalidPort("localhost")),
        InvalidCase(name: "port zero", uri: "mongodb://localhost:0/", expected: .invalidPort("localhost")),
        InvalidCase(name: "port above 65535", uri: "mongodb://localhost:65536", expected: .invalidPort("localhost")),
        InvalidCase(name: "port above 65535, trailing slash", uri: "mongodb://localhost:65536/", expected: .invalidPort("localhost")),
        InvalidCase(name: "non-numeric port", uri: "mongodb://localhost:foo", expected: .invalidPort("localhost")),
        InvalidCase(name: "port with a plus sign", uri: "mongodb://localhost:+27017", expected: .invalidPort("localhost")),
        InvalidCase(name: "empty port", uri: "mongodb://localhost:", expected: .invalidPort("localhost")),
        InvalidCase(name: "IP literal, negative port", uri: "mongodb://[::1]:-1", expected: .invalidPort("[::1]")),
        InvalidCase(name: "IP literal, port zero", uri: "mongodb://[::1]:0/", expected: .invalidPort("[::1]")),
        InvalidCase(name: "IP literal, port above 65535", uri: "mongodb://[::1]:65536", expected: .invalidPort("[::1]")),
        InvalidCase(name: "IP literal, port above 65535, slash", uri: "mongodb://[::1]:65536/", expected: .invalidPort("[::1]")),
        InvalidCase(name: "IP literal, non-numeric port", uri: "mongodb://[::1]:foo", expected: .invalidPort("[::1]")),
        InvalidCase(name: "unclosed IP literal", uri: "mongodb://[::1", expected: .invalidHost("[::1")),
        InvalidCase(name: "text after an IP literal", uri: "mongodb://[::1]x", expected: .invalidHost("[::1]x")),
        InvalidCase(name: "bracketed hostname", uri: "mongodb://[localhost]", expected: .invalidHost("[localhost]")),
        InvalidCase(name: "space in a host", uri: "mongodb://local host", expected: .invalidHost("local host")),
        InvalidCase(name: "empty host between commas", uri: "mongodb://host1,,host2", expected: .emptyHost),
        InvalidCase(name: "trailing comma", uri: "mongodb://host1,", expected: .emptyHost),
        InvalidCase(name: "incomplete option", uri: "mongodb://example.com/?w", expected: .incompleteOption("w")),
        InvalidCase(name: "username with an unescaped slash", uri: "mongodb://alice/@localhost/db", expected: .unescapedUserInfo),
        InvalidCase(name: "username with a slash, and a password", uri: "mongodb://alice/bob:foo@localhost/db", expected: .unescapedUserInfo),
        InvalidCase(name: "password with an unescaped slash", uri: "mongodb://alice:foo/bar@localhost/db", expected: .unescapedUserInfo),
        InvalidCase(name: "password with an unescaped question mark", uri: "mongodb://u:pa?ss@host", expected: .unescapedUserInfo),
        InvalidCase(name: "password without a username", uri: "mongodb://:foo@localhost", expected: .missingUsername),
        InvalidCase(name: "space in a password", uri: "mongodb://alice:correct horse@localhost", expected: .unescapedUserInfo),
        InvalidCase(
            name: "unescaped percent in the database", uri: "mongodb://localhost/sh%zzop",
            expected: .invalidPercentEncoding(part: "database name")
        ),
        InvalidCase(
            name: "SRV with two hostnames", uri: "mongodb+srv://test5.test.example.com,test6.test.example.com",
            expected: .srvWithMultipleHosts
        ),
        InvalidCase(name: "SRV with a port", uri: "mongodb+srv://test7.test.example.com:27018", expected: .srvWithPort),
    ]

    /// The spec refuses these, but each has only one reading: the user info ends at the host
    /// list's last `@`, and a `%` that doesn't start an escape means the part was typed unencoded
    /// (the user's call, 2026-09-30: forgive what can't be misread).
    static let forgivenUserInfoCases: [ValidCase] = [
        ValidCase(
            name: "password with an unescaped colon", uri: "mongodb://alice:foo:bar@127.0.0.1",
            expected: components([address("127.0.0.1")], user: "alice", password: "foo:bar")
        ),
        ValidCase(
            name: "password with an unescaped at-sign", uri: "mongodb://alice:p@ss@db.example.com/shop",
            expected: components([address("db.example.com")], user: "alice", password: "p@ss", database: "shop")
        ),
        ValidCase(
            name: "username with an unescaped at-sign", uri: "mongodb://alice@@127.0.0.1",
            expected: components([address("127.0.0.1")], user: "alice@")
        ),
        ValidCase(
            name: "username with an unescaped at-sign, and a password", uri: "mongodb://alice@foo:bar@127.0.0.1",
            expected: components([address("127.0.0.1")], user: "alice@foo", password: "bar")
        ),
        ValidCase(
            name: "unescaped percent in the username", uri: "mongodb://alice%foo:bar@127.0.0.1",
            expected: components([address("127.0.0.1")], user: "alice%foo", password: "bar")
        ),
        ValidCase(
            name: "a stray percent keeps the whole part as typed", uri: "mongodb://user%20%:password@localhost",
            expected: components([address("localhost")], user: "user%20%", password: "password")
        ),
        ValidCase(
            name: "percent before a non-hex digit", uri: "mongodb://user%w:password@localhost",
            expected: components([address("localhost")], user: "user%w", password: "password")
        ),
        ValidCase(
            name: "unescaped percent in the password", uri: "mongodb://alice:100%zz@localhost",
            expected: components([address("localhost")], user: "alice", password: "100%zz")
        ),
        ValidCase(
            name: "an escape that isn't UTF-8 is taken as typed", uri: "mongodb://alice:%FF@localhost",
            expected: components([address("localhost")], user: "alice", password: "%FF")
        ),
    ]

    @Test("User info with only one possible reading is accepted as typed: catches refusing a password the parser can't misread",
          arguments: forgivenUserInfoCases)
    func forgivesUnambiguousUserInfo(_ testCase: ValidCase) throws {
        #expect(try ConnectionString.parse(testCase.uri) == testCase.expected)
    }

    @Test("Malformed strings throw the specific error the editor explains: catches accepting them or blaming the wrong part",
          arguments: invalidCases)
    func rejects(_ testCase: InvalidCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        #expect(error == testCase.expected)
    }

    @Test("Host and port errors quote only the host: catches the password quoted when user:password is read as host:port")
    func hostErrorsQuoteOnlyTheHost() throws {
        let port = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse("mongodb://admin:hunter2secret/admin") }
        #expect(port.localizedDescription == "The port after “admin” must be a number from 1 to 65535.")
        let host = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse("mongodb://ad min:hunter2secret/admin") }
        #expect(host.localizedDescription == "“ad min” isn’t a valid host.")
        let noHost = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse("mongodb://:hunter2secret/admin") }
        #expect(noHost.localizedDescription == "A host is missing before the port, like localhost:27017.")
        // The message never shows a port, even for an error made from a whole host:port piece.
        #expect(ConnectionStringError.invalidPort("db.example.net:99999").localizedDescription
            == "The port after “db.example.net” must be a number from 1 to 65535.")
        #expect(ConnectionStringError.invalidPort("[::1]:hunter2").localizedDescription
            == "The port after “[::1]” must be a number from 1 to 65535.")
        #expect(ConnectionStringError.invalidPort("").localizedDescription == "The port must be a number from 1 to 65535.")
    }

    // MARK: Deliberate deviations from the spec

    static let unixSocketURIs = [
        "mongodb://%2Ftmp%2Fmongodb-27017.sock/",
        "mongodb://%2Ftmp%2Fmongodb-27017.sock",
        "mongodb://rel%2Fmongodb-27017.sock",
        "mongodb://%2Ftmp%2Fmongodb-27017.sock,%2Ftmp%2Fmongodb-27018.sock",
        "mongodb://127.0.0.1:27017,%2Ftmp%2Fmongodb-27017.sock",
        "mongodb://mongodb-27017.sock,%2Ftmp%2Fmongodb-27018.sock",
        "mongodb://mongodb-27017.sock",
        "mongodb://localhost:27017,mongodb-27018.sock/admin",
        "mongodb://alice:foo@%2Ftmp%2Fmongodb-27017.sock/admin",
        "mongodb://%2Ftmp%2Fpath.to.sock%2Fmongodb-27017.sock/",
    ]

    @Test("Unix domain sockets are refused rather than read as hostnames: catches a profile the client can't connect",
          arguments: unixSocketURIs)
    func unixSocketsAreRefused(_ uri: String) {
        #expect(throws: ConnectionStringError.unixSocketNotSupported) { try ConnectionString.parse(uri) }
    }

    static let invalidDatabaseCases: [InvalidCase] = [
        InvalidCase(name: "dotted name resembling a socket", uri: "mongodb://localhost/admin.sock", expected: .invalidDatabaseName("admin.sock")),
        InvalidCase(name: "dotted name resembling a path", uri: "mongodb://localhost/admin.shoe", expected: .invalidDatabaseName("admin.shoe")),
        InvalidCase(name: "escaped dot", uri: "mongodb://localhost/my%2Edb", expected: .invalidDatabaseName("my.db")),
        InvalidCase(name: "escaped space", uri: "mongodb://localhost/a%20b", expected: .invalidDatabaseName("a b")),
        InvalidCase(name: "dollar sign", uri: "mongodb://localhost/a$b", expected: .invalidDatabaseName("a$b")),
        InvalidCase(name: "escaped backslash", uri: "mongodb://localhost/a%5Cb", expected: .invalidDatabaseName("a\\b")),
        InvalidCase(name: "escaped quote", uri: "mongodb://localhost/a%22b", expected: .invalidDatabaseName("a\"b")),
        InvalidCase(name: "escaped NUL", uri: "mongodb://localhost/a%00b", expected: .invalidDatabaseName("a\u{0}b")),
    ]

    @Test("Database names MongoDB can't hold are refused, dots included (a namespace, not a database): catches a dead default DB",
          arguments: invalidDatabaseCases)
    func invalidDatabaseNames(_ testCase: InvalidCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        #expect(error == testCase.expected)
    }
}
