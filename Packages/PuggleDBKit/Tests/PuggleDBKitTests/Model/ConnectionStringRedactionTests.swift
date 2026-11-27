import Testing
@testable import PuggleDBKit

/// Any text that may hold a connection string (a server or driver message) is redacted before
/// it's shown or logged: `mongodb://user:****@host`.
@Suite("Connection string redaction")
struct ConnectionStringRedactionTests {
    struct RedactionCase: Sendable, CustomTestStringConvertible {
        var text: String
        var expected: String
        var testDescription: String { text }
    }

    struct LeakCase: Sendable, CustomTestStringConvertible {
        var text: String
        var secret: String
        var testDescription: String { text }
    }

    static let cases: [RedactionCase] = [
        RedactionCase(text: "mongodb://user:secret@host/db", expected: "mongodb://user:****@host/db"),
        RedactionCase(
            text: "mongodb+srv://user:secret@cluster0.example.net/?retryWrites=true",
            expected: "mongodb+srv://user:****@cluster0.example.net/?retryWrites=true"
        ),
        RedactionCase(
            text: "Couldn’t connect to mongodb://alice:zebra@db.example.com:27017/admin (timed out after 10 s).",
            expected: "Couldn’t connect to mongodb://alice:****@db.example.com:27017/admin (timed out after 10 s)."
        ),
        RedactionCase(
            text: "Tried mongodb://a:zebra@h1/db, then mongodb+srv://b:quartz@cluster0.example.net.",
            expected: "Tried mongodb://a:****@h1/db, then mongodb+srv://b:****@cluster0.example.net."
        ),
        RedactionCase(text: #"URI "mongodb://alice:zebra@localhost/db" is invalid"#, expected: #"URI "mongodb://alice:****@localhost/db" is invalid"#),
        RedactionCase(text: "MongoDB://alice:zebra@localhost", expected: "MongoDB://alice:****@localhost"),
        RedactionCase(text: "MONGODB+SRV://alice:zebra@cluster0.example.net", expected: "MONGODB+SRV://alice:****@cluster0.example.net"),
        RedactionCase(text: "mongodb://alice@localhost:27017/admin", expected: "mongodb://alice@localhost:27017/admin"),
        RedactionCase(text: "mongodb://localhost:27017/admin?replicaSet=rs0", expected: "mongodb://localhost:27017/admin?replicaSet=rs0"),
        RedactionCase(text: "Authentication failed.", expected: "Authentication failed."),
        RedactionCase(text: "The mongodb server refused: mongodb is down", expected: "The mongodb server refused: mongodb is down"),
        RedactionCase(text: "", expected: ""),
        RedactionCase(
            text: "mongodb://localhost/?tlsCertificateKeyFilePassword=zebra&appName=x",
            expected: "mongodb://localhost/?tlsCertificateKeyFilePassword=****&appName=x"
        ),
        RedactionCase(
            text: "mongodb://alice:zebra@localhost/?proxyPassword=quartz",
            expected: "mongodb://alice:****@localhost/?proxyPassword=****"
        ),
        RedactionCase(
            text: "mongodb://localhost/?SSLPEMKeyPassword=zebra&authMechanismProperties=AWS_SESSION_TOKEN:quartz",
            expected: "mongodb://localhost/?SSLPEMKeyPassword=****&authMechanismProperties=****"
        ),
        RedactionCase(text: "mongodb://localhost/?proxy%50assword=zebra", expected: "mongodb://localhost/?proxy%50assword=****"),
    ]

    @Test("Passwords and secret option values become ****, and nothing else changes: catches a credential in a shown or logged error",
          arguments: cases)
    func redacts(_ testCase: RedactionCase) {
        #expect(ConnectionString.redactingCredentials(in: testCase.text) == testCase.expected)
    }

    static let malformedCases: [LeakCase] = [
        LeakCase(text: "mongodb://alice:zebra/quartz@localhost/db", secret: "zebra/quartz"),
        LeakCase(text: "mongodb://alice:zebra?quartz@localhost/db", secret: "zebra?quartz"),
        LeakCase(text: "mongodb://alice:zebra#quartz@localhost/db", secret: "zebra#quartz"),
        LeakCase(text: "mongodb://alice:zebra=quartz@localhost/db", secret: "zebra=quartz"),
        LeakCase(text: "mongodb://alice:zebra@quartz@localhost/db", secret: "zebra@quartz"),
        LeakCase(text: "mongodb://alice:zebra:quartz@localhost/db", secret: "zebra:quartz"),
        LeakCase(text: "mongodb://alice:zebra/quartz?tango=yankee@localhost/db", secret: "zebra/quartz?tango=yankee"),
        LeakCase(text: "mongodb://alice:zebra/quartz@localhost/db?appName=me@work", secret: "zebra/quartz"),
        LeakCase(text: "mongodb://alice:zebra?quartz@localhost/?proxyPassword=tangoyankee", secret: "zebra?quartz"),
        LeakCase(text: "Login failed for mongodb://alice:zebra/quartz@localhost.", secret: "zebra/quartz"),
    ]

    @Test("A password with unencoded / ? # = @ : never shows, even if some hosts are hidden with it: catches a split password leaking",
          arguments: malformedCases)
    func malformedPasswordsDontLeak(_ testCase: LeakCase) {
        let redacted = ConnectionString.redactingCredentials(in: testCase.text)
        #expect(!ModelTestSupport.text(redacted, leaks: testCase.secret), "\(redacted)")
        #expect(redacted.contains(ConnectionString.redactionMark))
    }

    /// The redactor looks for the user info's end in the host list first. When the password has
    /// an unencoded `@` before its `/` or `?`, the host list holds that `@`, so only the part of
    /// the password before it is hidden.
    static let atBeforeDelimiterCases: [LeakCase] = [
        LeakCase(text: "mongodb://alice:zebra@quartz/tango@localhost/db", secret: "zebra@quartz/tango"),
        LeakCase(text: "mongodb://alice:zebra@quartz?tango@localhost/db", secret: "zebra@quartz?tango"),
    ]

    @Test("A password with an unencoded @ before its / or ? never shows: catches hiding only the part before the first @",
          arguments: atBeforeDelimiterCases)
    func atSignBeforeDelimiterDoesntLeak(_ testCase: LeakCase) {
        let redacted = ConnectionString.redactingCredentials(in: testCase.text)
        #expect(!ModelTestSupport.text(redacted, leaks: testCase.secret), "\(redacted)")
    }

    /// Quotes, angle brackets and backticks often surround a connection string in prose, but a
    /// password or secret option may hold them too, so only whitespace ends the string.
    static let punctuationCases: [LeakCase] = [
        LeakCase(text: "mongodb://alice:zebra'quartz@localhost/db", secret: "zebra'quartz"),
        LeakCase(text: #"mongodb://alice:zebra"quartz@localhost/db"#, secret: #"zebra"quartz"#),
        LeakCase(text: "mongodb://alice:zebra<quartz@localhost/db", secret: "zebra<quartz"),
        LeakCase(text: "mongodb://alice:zebra>quartz@localhost/db", secret: "zebra>quartz"),
        LeakCase(text: "mongodb://alice:zebra`quartz@localhost/db", secret: "zebra`quartz"),
        LeakCase(text: "Login failed for 'mongodb://alice:zebra'quartz@localhost/' (code 18)", secret: "zebra'quartz"),
        LeakCase(text: "mongodb://localhost/?proxyPassword=zebra'quartz&appName=x", secret: "zebra'quartz"),
        LeakCase(text: #"mongodb://localhost/?tlsCertificateKeyFilePassword=zebra"quartz"#, secret: #"zebra"quartz"#),
    ]

    @Test("A password or secret option holding ' \" < > or ` never shows: catches the scan stopping before the password's @",
          arguments: punctuationCases)
    func punctuationInSecretsDoesntLeak(_ testCase: LeakCase) {
        let redacted = ConnectionString.redactingCredentials(in: testCase.text)
        #expect(!ModelTestSupport.text(redacted, leaks: testCase.secret), "\(redacted)")
        #expect(redacted.contains(ConnectionString.redactionMark))
    }

    @Test("A secret option's value is hidden in a string that also has a password: catches stopping after the first secret")
    func secretOptionAfterPassword() {
        let redacted = ConnectionString.redactingCredentials(
            in: "mongodb://alice:zebra@localhost/db?appName=x&tlsCertificateKeyFilePassword=quartz&proxyPassword=tango1"
        )
        #expect(redacted == "mongodb://alice:****@localhost/db?appName=x&tlsCertificateKeyFilePassword=****&proxyPassword=****")
    }
}
