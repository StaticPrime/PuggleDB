import Foundation
import Testing
@testable import PuggleDBKit

/// GSSAPI, MONGODB-AWS and MONGODB-OIDC in connection strings: the authentication spec's connection-string cases for
/// them, round trips of `authMechanismProperties`, and the properties a string can't hold (a session token, which is
/// a secret, and ALLOWED_HOSTS, which the spec keeps out of strings).
@Suite("Connection string mechanism properties")
struct ConnectionStringMechanismPropertyTests {
    struct ParseCase: Sendable, CustomTestStringConvertible {
        var uri: String
        var auth: Authentication
        var password: String?
        var testDescription: String { uri }
    }

    /// The spec's valid cases, as PuggleDB keeps them: properties only when set (defaults apply at sign-in), and the
    /// auth database always $external.
    static let validCases: [ParseCase] = [
        ParseCase(uri: "mongodb://user%40DOMAIN.COM@localhost/?authMechanism=GSSAPI", auth: Authentication(mechanism: .gssapi, username: "user@DOMAIN.COM")),
        ParseCase(uri: "mongodb://user%40DOMAIN.COM@localhost/foo?authMechanism=GSSAPI", auth: Authentication(mechanism: .gssapi, username: "user@DOMAIN.COM")),
        ParseCase(
            uri: "mongodb://user%40DOMAIN.COM@localhost/?authMechanism=GSSAPI&authMechanismProperties=SERVICE_NAME:other,CANONICALIZE_HOST_NAME:forward,SERVICE_HOST:example.com",
            auth: Authentication(
                mechanism: .gssapi, username: "user@DOMAIN.COM",
                properties: ["SERVICE_NAME": "other", "CANONICALIZE_HOST_NAME": "forward", "SERVICE_HOST": "example.com"]
            )
        ),
        ParseCase(
            uri: "mongodb://user%40DOMAIN.COM@localhost/?authMechanism=GSSAPI&authMechanismProperties=SERVICE_NAME:other,CANONICALIZE_HOST_NAME:forwardAndReverse",
            auth: Authentication(mechanism: .gssapi, username: "user@DOMAIN.COM", properties: ["SERVICE_NAME": "other", "CANONICALIZE_HOST_NAME": "forwardAndReverse"])
        ),
        ParseCase(
            uri: "mongodb://user%40DOMAIN.COM@localhost/?authMechanism=GSSAPI&authMechanismProperties=service_name:other,canonicalize_host_name:true,SERVICE_REALM:EXAMPLE.ORG",
            auth: Authentication(
                mechanism: .gssapi, username: "user@DOMAIN.COM",
                properties: ["SERVICE_NAME": "other", "CANONICALIZE_HOST_NAME": "forwardAndReverse", "SERVICE_REALM": "EXAMPLE.ORG"]
            )
        ),
        ParseCase(uri: "mongodb://localhost/?authMechanism=MONGODB-AWS", auth: Authentication(mechanism: .aws)),
        ParseCase(uri: "mongodb://localhost/?authMechanism=MONGODB-AWS&authSource=$external", auth: Authentication(mechanism: .aws, source: "$external")),
        ParseCase(
            uri: "mongodb://user%21%40%23%24%25%5E%26%2A%28%29_%2B:pass%21%40%23%24%25%5E%26%2A%28%29_%2B@localhost/?authMechanism=MONGODB-AWS",
            auth: Authentication(mechanism: .aws, username: "user!@#$%^&*()_+"), password: "pass!@#$%^&*()_+"
        ),
        ParseCase(uri: "mongodb://!$&'()*+,;=:!$&'()*+,;=@127.0.0.1/admin?authMechanism=MONGODB-AWS", auth: Authentication(mechanism: .aws, username: "!$&'()*+,;="),
                  password: "!$&'()*+,;="),
        ParseCase(uri: "mongodb://localhost/?authMechanism=MONGODB-OIDC", auth: Authentication(mechanism: .oidc)),
        ParseCase(uri: "mongodb://alice@localhost/?authMechanism=MONGODB-OIDC", auth: Authentication(mechanism: .oidc, username: "alice")),
        ParseCase(
            uri: "mongodb://localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:test",
            auth: Authentication(mechanism: .oidc, properties: ["ENVIRONMENT": "test"])
        ),
        ParseCase(
            uri: "mongodb://localhost/?authMechanism=MONGODB-OIDC&authSource=$external&authMechanismProperties=ENVIRONMENT:test",
            auth: Authentication(mechanism: .oidc, source: "$external", properties: ["ENVIRONMENT": "test"])
        ),
        ParseCase(
            uri: "mongodb://user@localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:azure,TOKEN_RESOURCE:foo",
            auth: Authentication(mechanism: .oidc, username: "user", properties: ["ENVIRONMENT": "azure", "TOKEN_RESOURCE": "foo"])
        ),
        ParseCase(
            uri: "mongodb://user@localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:azure,TOKEN_RESOURCE:mongodb%3A%2F%2Ftest-cluster",
            auth: Authentication(mechanism: .oidc, username: "user", properties: ["ENVIRONMENT": "azure", "TOKEN_RESOURCE": "mongodb://test-cluster"])
        ),
        ParseCase(
            uri: "mongodb://user@localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:azure,TOKEN_RESOURCE:mongodb://test-cluster",
            auth: Authentication(mechanism: .oidc, username: "user", properties: ["ENVIRONMENT": "azure", "TOKEN_RESOURCE": "mongodb://test-cluster"])
        ),
        ParseCase(
            uri: "mongodb://user@localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:azure,TOKEN_RESOURCE:abcd%25ef%3Ag%26hi",
            auth: Authentication(mechanism: .oidc, username: "user", properties: ["ENVIRONMENT": "azure", "TOKEN_RESOURCE": "abcd%ef:g&hi"])
        ),
        ParseCase(
            uri: "mongodb://user@localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:azure,TOKEN_RESOURCE:a$b",
            auth: Authentication(mechanism: .oidc, username: "user", properties: ["ENVIRONMENT": "azure", "TOKEN_RESOURCE": "a$b"])
        ),
        ParseCase(
            uri: "mongodb://localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:gcp,TOKEN_RESOURCE:foo",
            auth: Authentication(mechanism: .oidc, properties: ["ENVIRONMENT": "gcp", "TOKEN_RESOURCE": "foo"])
        ),
        ParseCase(
            uri: "mongodb://localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:k8s",
            auth: Authentication(mechanism: .oidc, properties: ["ENVIRONMENT": "k8s"])
        ),
    ]

    @Test("The spec's valid strings for the three mechanisms parse, properties named in any case: catches refusing a working string",
          arguments: validCases)
    func valid(_ testCase: ParseCase) throws {
        let parsed = try ConnectionString.parse(testCase.uri)
        #expect(parsed.auth == testCase.auth)
        #expect(parsed.password == testCase.password)
        #expect(parsed.auth.resolvedSource(defaultDatabase: parsed.defaultDatabase) == "$external")
    }

    struct ErrorCase: Sendable, CustomTestStringConvertible {
        var uri: String
        var expected: ConnectionStringError
        var testDescription: String { uri }
    }

    static let invalidCases: [ErrorCase] = [
        ErrorCase(
            uri: "mongodb://user%40DOMAIN.COM@localhost/?authMechanism=GSSAPI&authMechanismProperties=SERVICE_NAME:other,CANONICALIZE_HOST_NAME:invalid",
            expected: .invalidMechanismProperty(name: "CANONICALIZE_HOST_NAME", value: "invalid", expected: "none, forward or forwardAndReverse")
        ),
        ErrorCase(uri: "mongodb://localhost/?authMechanism=GSSAPI", expected: .mechanismNeedsUsername("GSSAPI")),
        ErrorCase(uri: "mongodb://user%40DOMAIN.COM:password@localhost/?authMechanism=GSSAPI", expected: .mechanismTakesNoPassword("GSSAPI")),
        ErrorCase(
            uri: "mongodb://user%40DOMAIN.COM@localhost/?authMechanism=GSSAPI&authMechanismProperties=SERVICE_NAME:",
            expected: .invalidMechanismProperty(name: "SERVICE_NAME", value: "", expected: "")
        ),
        ErrorCase(
            uri: "mongodb://localhost/?authMechanism=MONGODB-AWS&authMechanismProperties=AWS_SESSION_TOKEN:token",
            expected: .secretMechanismProperty("AWS_SESSION_TOKEN")
        ),
        ErrorCase(
            uri: "mongodb://user:password@localhost/?authMechanism=MONGODB-AWS&authMechanismProperties=aws_session_token:token%21%40%23%24%25%5E%26%2A%28%29_%2B",
            expected: .secretMechanismProperty("AWS_SESSION_TOKEN")
        ),
        ErrorCase(
            uri: "mongodb://localhost/?authMechanism=MONGODB-AWS&authMechanismProperties=AWS_CREDENTIAL_PROVIDER:default",
            expected: .unsupportedMechanismProperty(name: "AWS_CREDENTIAL_PROVIDER", mechanism: "MONGODB-AWS")
        ),
        ErrorCase(uri: "mongodb://user:pass@localhost/?authMechanism=MONGODB-OIDC", expected: .mechanismTakesNoPassword("MONGODB-OIDC")),
        ErrorCase(
            uri: "mongodb://principalName@localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:test",
            expected: .environmentTakesNoUsername("test")
        ),
        ErrorCase(
            uri: "mongodb://localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:invalid",
            expected: .invalidMechanismProperty(name: "ENVIRONMENT", value: "invalid", expected: "test, azure, gcp or k8s")
        ),
        ErrorCase(
            uri: "mongodb://localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=UnsupportedProperty:unexisted",
            expected: .unsupportedMechanismProperty(name: "UnsupportedProperty", mechanism: "MONGODB-OIDC")
        ),
        ErrorCase(
            uri: "mongodb://username@localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:azure",
            expected: .environmentNeedsTokenResource("azure")
        ),
        ErrorCase(uri: "mongodb://localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=TOKEN_RESOURCE:foo", expected: .tokenResourceNeedsEnvironment),
        ErrorCase(
            uri: "mongodb://user:pass@localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:k8s",
            expected: .mechanismTakesNoPassword("MONGODB-OIDC")
        ),
        ErrorCase(
            uri: "mongodb://localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ALLOWED_HOSTS:*.example.com",
            expected: .mechanismPropertyNotAllowed("ALLOWED_HOSTS")
        ),
        ErrorCase(
            uri: "mongodb://alice@localhost/?authMechanism=SCRAM-SHA-256&authMechanismProperties=SERVICE_NAME:other",
            expected: .unsupportedMechanismProperty(name: "SERVICE_NAME", mechanism: "SCRAM-SHA-256")
        ),
        ErrorCase(
            uri: "mongodb://localhost/?authMechanismProperties=SERVICE_NAME:other",
            expected: .unsupportedMechanismProperty(name: "SERVICE_NAME", mechanism: nil)
        ),
        ErrorCase(uri: "mongodb://alice@localhost/?authMechanism=GSSAPI&authMechanismProperties=SERVICE_NAME", expected: .malformedMechanismProperties),
    ]

    @Test("The spec's invalid strings for the three mechanisms are refused with the reason: catches a sign-in that could never work",
          arguments: invalidCases)
    func invalid(_ testCase: ErrorCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        #expect(error == testCase.expected)
        #expect(!(error.errorDescription ?? "").isEmpty)
    }

    @Test("A session token in a string is refused without quoting any of it, in any case and wherever it is: catches a token on disk")
    func sessionTokenNeverQuoted() throws {
        for uri in [
            "mongodb://AKIA:zebraquartz@localhost/?authMechanism=MONGODB-AWS&authMechanismProperties=AWS_SESSION_TOKEN:tango/yankee,more:stuff",
            "mongodb://localhost/?authMechanismProperties=SERVICE_NAME:x,aws_session_token:tango/yankee&authMechanism=MONGODB-AWS",
            "mongodb://localhost/?authMechanism=MONGODB-AWS&authMechanismProperties=AWS%5FSESSION%5FTOKEN%3Atango%2Fyankee",
        ] {
            let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(uri) }
            #expect(error == .secretMechanismProperty("AWS_SESSION_TOKEN"))
            let message = error.errorDescription ?? ""
            #expect(!ModelTestSupport.text(message, leaks: "tango/yankee") && !ModelTestSupport.text(message, leaks: "zebraquartz"), "\(message)")
            #expect(message.contains("keychain"))
        }
    }

    @Test("Each mechanism's properties round-trip through the string in a fixed order, readable: catches a property lost when the string is edited")
    func roundTrips() throws {
        let gssapi = ConnectionStringComponents(endpoint: .hosts([HostAddress(host: "db.example.com")]), auth: Authentication(
            mechanism: .gssapi, username: "alice@EXAMPLE.COM",
            properties: ["SERVICE_HOST": "replica.example.com", "SERVICE_NAME": "mongo-prod", "CANONICALIZE_HOST_NAME": "forward", "SERVICE_REALM": "EXAMPLE.ORG"]
        ))
        #expect(ConnectionString.format(gssapi) == "mongodb://alice%40EXAMPLE.COM@db.example.com/?authMechanism=GSSAPI"
            + "&authMechanismProperties=SERVICE_NAME:mongo-prod,SERVICE_REALM:EXAMPLE.ORG,CANONICALIZE_HOST_NAME:forward,SERVICE_HOST:replica.example.com")
        #expect(try ConnectionString.parse(ConnectionString.format(gssapi)) == gssapi)

        let oidc = ConnectionStringComponents(endpoint: .srv(hostname: "cluster0.example.mongodb.net"), auth: Authentication(
            mechanism: .oidc, username: "alice", properties: ["ENVIRONMENT": "azure", "TOKEN_RESOURCE": "mongodb://test-cluster"]
        ))
        #expect(ConnectionString.format(oidc) == "mongodb+srv://alice@cluster0.example.mongodb.net/?authMechanism=MONGODB-OIDC"
            + "&authMechanismProperties=ENVIRONMENT:azure,TOKEN_RESOURCE:mongodb://test-cluster")
        #expect(try ConnectionString.parse(ConnectionString.format(oidc)) == oidc)

        let aws = ConnectionStringComponents(endpoint: .hosts([HostAddress(host: "localhost")]), auth: Authentication(mechanism: .aws, username: "AKIAIOSFODNN7EXAMPLE"))
        #expect(ConnectionString.format(aws) == "mongodb://AKIAIOSFODNN7EXAMPLE@localhost/?authMechanism=MONGODB-AWS")
        #expect(try ConnectionString.parse(ConnectionString.format(aws)) == aws)
    }

    @Test("The string leaves out ALLOWED_HOSTS, other mechanisms' properties and a TOKEN_RESOURCE with a comma, which no string can hold")
    func leftOut() throws {
        let components = ConnectionStringComponents(endpoint: .hosts([HostAddress(host: "localhost")]), auth: Authentication(
            mechanism: .oidc, properties: ["ALLOWED_HOSTS": "*.example.com", "SERVICE_NAME": "kept-for-later", "ENVIRONMENT": "k8s"]
        ))
        let text = ConnectionString.format(components)
        #expect(text == "mongodb://localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:k8s")
        #expect(try ConnectionString.parse(text).auth.properties == ["ENVIRONMENT": "k8s"])
        let comma = ConnectionStringComponents(endpoint: .hosts([HostAddress(host: "localhost")]), auth: Authentication(
            mechanism: .oidc, properties: ["ENVIRONMENT": "azure", "TOKEN_RESOURCE": "api://a,b"]
        ))
        #expect(ConnectionString.format(comma) == "mongodb://localhost/?authMechanism=MONGODB-OIDC&authMechanismProperties=ENVIRONMENT:azure")
        let none = ConnectionStringComponents(endpoint: .hosts([HostAddress(host: "localhost")]), auth: Authentication(
            mechanism: .none, properties: ["SERVICE_NAME": "kept"]
        ))
        #expect(ConnectionString.format(none) == "mongodb://localhost/")
    }

    @Test("Pasting a string into a profile keeps its ALLOWED_HOSTS, which no string can hold: catches the setting vanishing on an edit")
    func applyKeepsAllowedHosts() throws {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.auth = Authentication(mechanism: .oidc, properties: ["ALLOWED_HOSTS": "*.example.com", "ENVIRONMENT": "k8s"])
        profile.apply(try ConnectionString.parse("mongodb://alice@db.example.com/?authMechanism=MONGODB-OIDC"))
        #expect(profile.auth == Authentication(mechanism: .oidc, username: "alice", properties: ["ALLOWED_HOSTS": "*.example.com"]))
    }

    @Test("Redaction hides authMechanismProperties' value in any text: catches a session token in a shown or logged message")
    func redaction() {
        #expect(ConnectionString.redactingCredentials(in: "mongodb://localhost/?authMechanism=MONGODB-AWS&authMechanismProperties=AWS_SESSION_TOKEN:zebra&w=1")
            == "mongodb://localhost/?authMechanism=MONGODB-AWS&authMechanismProperties=****&w=1")
        #expect(ConnectionString.redactingCredentials(in: "mongodb://AKIA:zebra@localhost/?AUTHMECHANISMPROPERTIES=aws_session_token:quartz")
            == "mongodb://AKIA:****@localhost/?AUTHMECHANISMPROPERTIES=****")
    }

    @Test("Properties are saved with the profile and left out of the file when there are none")
    func coding() throws {
        let auth = Authentication(mechanism: .gssapi, username: "alice@EXAMPLE.COM", properties: ["SERVICE_NAME": "mongo-prod"])
        let data = try JSONEncoder().encode(auth)
        #expect(try JSONDecoder().decode(Authentication.self, from: data) == auth)
        let plain = try JSONEncoder().encode(Authentication(mechanism: .scramSHA256, username: "alice"))
        #expect(!String(decoding: plain, as: UTF8.self).contains("properties"))
    }

    @Test("A profile's property values are checked when signing in, for its own mechanism only")
    func propertyProblems() {
        #expect(Authentication(mechanism: .gssapi, properties: ["CANONICALIZE_HOST_NAME": "sometimes"]).propertyProblem
            == .invalidValue(name: "CANONICALIZE_HOST_NAME", value: "sometimes", expected: "none, forward or forwardAndReverse"))
        #expect(Authentication(mechanism: .oidc, properties: ["CANONICALIZE_HOST_NAME": "sometimes"]).propertyProblem == nil)
        #expect(Authentication(mechanism: .gssapi, properties: ["SERVICE_NAME": ""]).propertyProblem == .missingValue(name: "SERVICE_NAME"))
        #expect(Authentication.propertyNames(of: .aws).isEmpty)
        #expect(Authentication.propertyNames(of: .gssapi) == ["SERVICE_NAME", "SERVICE_REALM", "CANONICALIZE_HOST_NAME", "SERVICE_HOST"])
    }
}
