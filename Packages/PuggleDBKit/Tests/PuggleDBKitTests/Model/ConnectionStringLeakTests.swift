import Testing
@testable import PuggleDBKit

/// Parse errors are shown under the connection-string field and may be logged, so their text
/// never quotes a password or a secret option's value. Secrets here use words no
/// message copy contains, so a piece of one showing up is a leak, not a coincidence.
@Suite("Connection string errors never leak secrets")
struct ConnectionStringLeakTests {
    struct LeakCase: Sendable, CustomTestStringConvertible {
        var uri: String
        /// What the user meant as secrets: the password, and any secret option values.
        var secrets: [String]
        var testDescription: String { uri }
    }

    static let cases: [LeakCase] = [
        LeakCase(uri: "mongodb://alice:zebra/quartz@localhost/db", secrets: ["zebra/quartz"]),
        LeakCase(uri: "mongodb://alice:zebra?quartz@localhost", secrets: ["zebra?quartz"]),
        LeakCase(uri: "mongodb://:zebraquartz@localhost", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@localhost:99999", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@host1,,host2", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@[::1", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@localhost/admin.sock", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@localhost/?w", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@localhost/?authMechanism=GSSAPI", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@localhost/?authMechanism=MONGODB-X509", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@localhost/?tls=maybe", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@localhost/?tls=true&ssl=false", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb+srv://alice:zebraquartz@a.example.net,b.example.net", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb+srv://alice:zebraquartz@cluster0.example.net:27017", secrets: ["zebraquartz"]),
        LeakCase(
            uri: "mongodb://alice:zebraquartz@localhost/?tlsCertificateKeyFilePassword=tangoyankee",
            secrets: ["zebraquartz", "tangoyankee"]
        ),
        LeakCase(uri: "mongodb://alice:zebraquartz@localhost/?proxyPassword=tangoyankee", secrets: ["zebraquartz", "tangoyankee"]),
        LeakCase(
            uri: "mongodb://alice:zebraquartz@localhost/?authMechanismProperties=AWS_SESSION_TOKEN:tangoyankee",
            secrets: ["zebraquartz", "tangoyankee"]
        ),
        LeakCase(
            uri: "mongodb://alice:zebraquartz@localhost/?authMechanism=MONGODB-AWS&authMechanismProperties=SERVICE_NAME:x,aws_session_token:tango/yankee,more",
            secrets: ["zebraquartz", "tango/yankee"]
        ),
        LeakCase(uri: "mongodb://alice:zebraquartz@localhost/?authMechanism=MONGODB-OIDC", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz@localhost/?authMechanism=GSSAPI&authMechanismProperties=SERVICE_NAME", secrets: ["zebraquartz"]),
        // No @host: the user info reads as host:port, so a host error must never quote past the colon.
        LeakCase(uri: "mongodb://alice:zebraquartz/admin", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebraquartz", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://alice:zebra:quartz/admin", secrets: ["zebra:quartz"]),
        LeakCase(uri: "mongodb://alice:zebra quartz/admin", secrets: ["zebra quartz"]),
        LeakCase(uri: "mongodb://al ice:zebraquartz/admin", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://:zebraquartz/admin", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb://localhost,alice:zebraquartz/admin", secrets: ["zebraquartz"]),
        LeakCase(uri: "mongodb+srv://alice:zebraquartz/admin", secrets: ["zebraquartz"]),
    ]

    /// Passwords the parser forgives (unencoded `@`, `:` or `%`, which have only one reading).
    static let forgivenCases: [LeakCase] = [
        LeakCase(uri: "mongodb://alice:zebra@quartz@127.0.0.1", secrets: ["zebra@quartz"]),
        LeakCase(uri: "mongodb://alice:zebra:quartz@127.0.0.1", secrets: ["zebra:quartz"]),
        LeakCase(uri: "mongodb://alice:zebra%zzquartz@localhost", secrets: ["zebra%zzquartz"]),
    ]

    @Test("A forgiven password ends up only in the password, never in the saved string: catches a split password on disk",
          arguments: forgivenCases)
    func forgivenPasswordsStaySecret(_ testCase: LeakCase) throws {
        let components = try ConnectionString.parse(testCase.uri)
        #expect(components.password == testCase.secrets.first)
        let saved = ConnectionString.format(components)
        for secret in testCase.secrets {
            #expect(!ModelTestSupport.text(saved, leaks: secret), "\(saved)")
        }
    }

    @Test("No parse error shows the password or a secret option's value, whole or in pieces: catches a credential in a log",
          arguments: cases)
    func errorsDontLeak(_ testCase: LeakCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        for secret in testCase.secrets {
            #expect(!ModelTestSupport.text(error.localizedDescription, leaks: secret), "\(error.localizedDescription)")
        }
    }

    /// An unencoded `@` in a password before its `/` or `?` makes the authority look complete, so
    /// the rest of the password lands in the path or query: read as a database (sometimes
    /// successfully) or quoted as an option. Without user info, an `@` there is already refused
    /// as unescaped user info (`atSignAfterHostsWithoutUserInfo`); these extend that rule.
    static let atBeforeDelimiterCases: [LeakCase] = [
        LeakCase(uri: "mongodb://alice:zebra@quartz/tango@localhost/db", secrets: ["zebra@quartz/tango"]),
        LeakCase(uri: "mongodb://alice:zebra@quartz?tango@localhost", secrets: ["zebra@quartz?tango"]),
        LeakCase(uri: "mongodb://alice:zebra@quartz/tango@localhost", secrets: ["zebra@quartz/tango"]),
    ]

    @Test("A password with an unencoded @ before its / or ? is refused as unescaped user info: catches the tail read as a database",
          arguments: atBeforeDelimiterCases)
    func atSignBeforeDelimiterInPassword(_ testCase: LeakCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        #expect(error == .unescapedUserInfo)
        for secret in testCase.secrets {
            #expect(!ModelTestSupport.text(error.localizedDescription, leaks: secret), "\(error.localizedDescription)")
        }
    }

    @Test("An @ after the hosts is refused as unescaped user info when there's no user info: pins the rule the case above extends")
    func atSignAfterHostsWithoutUserInfo() {
        #expect(throws: ConnectionStringError.unescapedUserInfo) { try ConnectionString.parse("mongodb://quartz/tango@localhost") }
    }

    @Test("A raw @ in an option value is refused, though MongoDB's spec allows it: catches a split password saved as an option")
    func atSignInOptionValue() {
        #expect(throws: ConnectionStringError.unescapedUserInfo) {
            try ConnectionString.parse("mongodb://alice:secret@example.com/admin?replicaset=my@replicaset")
        }
    }

    /// The `/` or `?` ends the host list inside the password, and the `@` after it fails these as
    /// `unescapedUserInfo`, whose message quotes nothing. The `=` once stopped that check, so
    /// `alice:zebra` was read as a host and port and the port error quoted it.
    static let equalsAfterDelimiterCases: [LeakCase] = [
        LeakCase(uri: "mongodb://alice:zebra?quartz=tango@localhost/db", secrets: ["zebra?quartz=tango"]),
        LeakCase(uri: "mongodb://alice:zebra/quartz=tango@localhost/db", secrets: ["zebra/quartz=tango"]),
    ]

    @Test("A password with an unencoded / or ? and then = is never quoted as a host and port: catches the password in the error",
          arguments: equalsAfterDelimiterCases)
    func equalsSignAfterDelimiterInPassword(_ testCase: LeakCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        for secret in testCase.secrets {
            #expect(!ModelTestSupport.text(error.localizedDescription, leaks: secret), "\(error.localizedDescription)")
        }
    }
}
