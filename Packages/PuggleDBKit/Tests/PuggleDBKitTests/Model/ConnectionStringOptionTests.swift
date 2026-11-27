import Foundation
import Testing
@testable import PuggleDBKit

private func option(_ key: String, _ value: String) -> ConnectionOption {
    ModelTestSupport.option(key, value)
}

/// Options PuggleDB acts on fill the profile; the rest are kept in order and labeled
/// "Not supported". Deliberate deviations from the connection-string spec are pinned here:
/// unsupported mechanisms and secret-bearing options are errors, and so are invalid values for
/// options PuggleDB acts on, where the spec would only warn.
@Suite("Connection string options")
struct ConnectionStringOptionTests {
    struct MechanismCase: Sendable, CustomTestStringConvertible {
        var query: String
        var expected: Authentication.Mechanism
        var testDescription: String { query }
    }

    struct ErrorCase: Sendable, CustomTestStringConvertible {
        var uri: String
        var expected: ConnectionStringError
        var testDescription: String { uri }
    }

    struct ExtrasCase: Sendable, CustomTestStringConvertible {
        var query: String
        var extras: [ConnectionOption]
        var testDescription: String { query }
    }

    struct ReadPreferenceCase: Sendable, CustomTestStringConvertible {
        var query: String
        var readPreference: ReadPreference
        var extras: [ConnectionOption]
        var testDescription: String { query }
    }

    // MARK: Authentication

    static let mechanismCases: [MechanismCase] = [
        MechanismCase(query: "authMechanism=SCRAM-SHA-1", expected: .scramSHA1),
        MechanismCase(query: "authMechanism=SCRAM-SHA-256", expected: .scramSHA256),
        MechanismCase(query: "authMechanism=scram-sha-256", expected: .scramSHA256),
        MechanismCase(query: "authMechanism=scram_sha_1", expected: .scramSHA1),
        MechanismCase(query: "AUTHMechanism=Scram_Sha_256", expected: .scramSHA256),
        MechanismCase(query: "authMechanism=PLAIN", expected: .plain),
        MechanismCase(query: "authMechanism=plain", expected: .plain),
        MechanismCase(query: "authMechanism=MONGODB-X509", expected: .x509),
        MechanismCase(query: "authMechanism=mongodb_x509", expected: .x509),
    ]

    @Test("Supported mechanisms parse in any case, with _ for -, and option names ignore case: catches refusing a valid string",
          arguments: mechanismCases)
    func supportedMechanisms(_ testCase: MechanismCase) throws {
        let parsed = try ConnectionString.parse("mongodb://alice@localhost/?" + testCase.query)
        #expect(parsed.auth == Authentication(mechanism: testCase.expected, username: "alice"))
    }

    static let unsupportedMechanismCases: [ErrorCase] = [
        ErrorCase(uri: "mongodb://alice@localhost/?authMechanism=GSSAPI", expected: .unsupportedAuthMechanism("GSSAPI")),
        ErrorCase(uri: "mongodb://alice@localhost/?authMechanism=MONGODB-AWS", expected: .unsupportedAuthMechanism("MONGODB-AWS")),
        ErrorCase(uri: "mongodb://alice@localhost/?authMechanism=MONGODB-OIDC", expected: .unsupportedAuthMechanism("MONGODB-OIDC")),
        ErrorCase(uri: "mongodb://alice@localhost/?authMechanism=SCRAM-SHA-512", expected: .unsupportedAuthMechanism("SCRAM-SHA-512")),
        ErrorCase(
            uri: "mongodb://alice:secret@example.com/admin?AUTHMechanism=GSSAPI",
            expected: .unsupportedAuthMechanism("GSSAPI")
        ),
        ErrorCase(
            uri: "mongodb://!$&'()*+,;=:!$&'()*+,;=@127.0.0.1/admin?authMechanism=MONGODB-AWS",
            expected: .unsupportedAuthMechanism("MONGODB-AWS")
        ),
        // No username: the mechanism is refused before the missing username is noticed.
        ErrorCase(uri: "mongodb://localhost/?authMechanism=GSSAPI", expected: .unsupportedAuthMechanism("GSSAPI")),
    ]

    @Test("Mechanisms PuggleDB can't do are errors, not silently dropped: catches connecting with the wrong mechanism",
          arguments: unsupportedMechanismCases)
    func unsupportedMechanisms(_ testCase: ErrorCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        #expect(error == testCase.expected)
    }

    static let missingUsernameCases: [ErrorCase] = [
        ErrorCase(uri: "mongodb://localhost/?authMechanism=SCRAM-SHA-256", expected: .mechanismNeedsUsername("SCRAM-SHA-256")),
        ErrorCase(uri: "mongodb://localhost/?authMechanism=scram_sha_1", expected: .mechanismNeedsUsername("SCRAM-SHA-1")),
        ErrorCase(uri: "mongodb://@localhost/?authMechanism=SCRAM-SHA-1", expected: .mechanismNeedsUsername("SCRAM-SHA-1")),
        ErrorCase(uri: "mongodb://localhost/?authMechanism=PLAIN", expected: .mechanismNeedsUsername("PLAIN")),
    ]

    @Test("A SCRAM or PLAIN mechanism without a username is an error naming the mechanism: catches a profile that can never log in",
          arguments: missingUsernameCases)
    func mechanismNeedsUsername(_ testCase: ErrorCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        #expect(error == testCase.expected)
    }

    @Test("MONGODB-X509 takes an optional user name (the certificate's subject) and refuses a password: catches a password sent for nothing")
    func x509() throws {
        let anonymous = try ConnectionString.parse("mongodb://localhost/?authMechanism=MONGODB-X509&tls=true")
        #expect(anonymous.auth == Authentication(mechanism: .x509))
        let named = try ConnectionString.parse(
            "mongodb://CN%3DmyName%2COU%3DmyOrgUnit%2CO%3DmyOrg%2CL%3DmyLocality%2CST%3DmyState%2CC%3DmyCountry@localhost/"
                + "?authMechanism=MONGODB-X509"
        )
        #expect(named.auth == Authentication(mechanism: .x509, username: "CN=myName,OU=myOrgUnit,O=myOrg,L=myLocality,ST=myState,C=myCountry"))
        let error = try #require(throws: ConnectionStringError.self) {
            try ConnectionString.parse("mongodb://alice:zebraquartz@localhost/?authMechanism=MONGODB-X509")
        }
        #expect(error == .mechanismTakesNoPassword("MONGODB-X509"))
        #expect(error.localizedDescription.contains("zebraquartz") == false)
    }

    @Test("X.509 and LDAP users authenticate against $external whatever the string's database: catches signing in against admin")
    func externalSource() throws {
        let x509 = try ConnectionString.parse("mongodb://localhost/shop?authMechanism=MONGODB-X509")
        #expect(x509.auth.resolvedSource(defaultDatabase: x509.defaultDatabase) == "$external")
        let plain = try ConnectionString.parse("mongodb://ldap-user@localhost/shop?authMechanism=PLAIN&authSource=admin")
        #expect(plain.auth.resolvedSource(defaultDatabase: plain.defaultDatabase) == "$external")
    }

    @Test("authSource is decoded and kept; the auth database never defaults to admin in the parse: catches an admin default")
    func authSource() throws {
        #expect(try ConnectionString.parse("mongodb://alice@localhost/shop?authSource=my%3Ddb").auth.source == "my=db")
        #expect(try ConnectionString.parse("mongodb://alice@localhost/shop").auth.source == nil)
    }

    static let secretOptionCases: [ErrorCase] = [
        ErrorCase(uri: "mongodb://localhost/?tlsCertificateKeyFilePassword=quartz", expected: .unsupportedSecretOption("tlsCertificateKeyFilePassword")),
        ErrorCase(uri: "mongodb://localhost/?sslPEMKeyPassword=quartz", expected: .unsupportedSecretOption("sslPEMKeyPassword")),
        ErrorCase(uri: "mongodb://localhost/?proxyPassword=quartz", expected: .unsupportedSecretOption("proxyPassword")),
        ErrorCase(uri: "mongodb://localhost/?PROXYPASSWORD=quartz", expected: .unsupportedSecretOption("PROXYPASSWORD")),
        ErrorCase(
            uri: "mongodb://localhost/?authMechanismProperties=SERVICE_NAME:other,CANONICALIZE_HOST_NAME:forward",
            expected: .unsupportedSecretOption("authMechanismProperties")
        ),
        ErrorCase(
            uri: "mongodb://user%40EXAMPLE.COM:quartz@localhost/?authMechanismProperties=SERVICE_NAME:other&authMechanism=GSSAPI",
            expected: .unsupportedSecretOption("authMechanismProperties")
        ),
        ErrorCase(
            uri: "mongodb://example.com/?authMechanism=MONGODB-OIDC&authMechanismProperties=TOKEN_RESOURCE:mongodb://test-cluster,ENVIRONMENT:test",
            expected: .unsupportedSecretOption("authMechanismProperties")
        ),
    ]

    @Test("Options that carry secrets are refused, so a secret never lands in a saved profile: catches keeping them as extras",
          arguments: secretOptionCases)
    func secretOptionsAreRefused(_ testCase: ErrorCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        #expect(error == testCase.expected)
    }

    // MARK: Values of options PuggleDB acts on

    static let invalidValueCases: [ErrorCase] = [
        ErrorCase(uri: "mongodb://localhost/?tls=yes", expected: .invalidOptionValue(key: "tls", value: "yes", expected: "")),
        ErrorCase(uri: "mongodb://localhost/?ssl=1", expected: .invalidOptionValue(key: "ssl", value: "1", expected: "")),
        ErrorCase(uri: "mongodb://localhost/?tls=", expected: .invalidOptionValue(key: "tls", value: "", expected: "")),
        ErrorCase(
            uri: "mongodb://localhost/?tlsAllowInvalidCertificates=maybe",
            expected: .invalidOptionValue(key: "tlsAllowInvalidCertificates", value: "maybe", expected: "")
        ),
        ErrorCase(uri: "mongodb://localhost/?tlsInsecure=on", expected: .invalidOptionValue(key: "tlsInsecure", value: "on", expected: "")),
        ErrorCase(uri: "mongodb://localhost/?connectTimeoutMS=-1", expected: .invalidOptionValue(key: "connectTimeoutMS", value: "-1", expected: "")),
        ErrorCase(uri: "mongodb://localhost/?connectTimeoutMS=10s", expected: .invalidOptionValue(key: "connectTimeoutMS", value: "10s", expected: "")),
        ErrorCase(uri: "mongodb://localhost/?connectTimeoutMS=", expected: .invalidOptionValue(key: "connectTimeoutMS", value: "", expected: "")),
        ErrorCase(
            uri: "mongodb://localhost/?connectTimeoutMS=2147483648",
            expected: .invalidOptionValue(key: "connectTimeoutMS", value: "2147483648", expected: "")
        ),
        ErrorCase(uri: "mongodb://localhost/?maxPoolSize=0", expected: .invalidOptionValue(key: "maxPoolSize", value: "0", expected: "")),
        ErrorCase(uri: "mongodb://localhost/?maxPoolSize=-4", expected: .invalidOptionValue(key: "maxPoolSize", value: "-4", expected: "")),
        ErrorCase(uri: "mongodb://localhost/?authSource=", expected: .invalidOptionValue(key: "authSource", value: "", expected: "")),
        ErrorCase(
            uri: "mongodb://alice@localhost/?authMechanism=",
            expected: .invalidOptionValue(key: "authMechanism", value: "", expected: "")
        ),
        ErrorCase(uri: "mongodb://localhost/?readPreference=fastest", expected: .invalidOptionValue(key: "readPreference", value: "fastest", expected: "")),
        ErrorCase(uri: "mongodb://localhost/?readPreference=", expected: .invalidOptionValue(key: "readPreference", value: "", expected: "")),
        ErrorCase(uri: "mongodb://localhost/?replicaSet=", expected: .invalidOptionValue(key: "replicaSet", value: "", expected: "")),
        ErrorCase(uri: "mongodb://localhost/?directConnection=yes", expected: .invalidOptionValue(key: "directConnection", value: "yes", expected: "")),
        ErrorCase(
            uri: "mongodb://localhost/?serverSelectionTimeoutMS=0",
            expected: .invalidOptionValue(key: "serverSelectionTimeoutMS", value: "0", expected: "")
        ),
        ErrorCase(uri: "mongodb://localhost/?socketTimeoutMS=-1", expected: .invalidOptionValue(key: "socketTimeoutMS", value: "-1", expected: "")),
        ErrorCase(
            uri: "mongodb://localhost/?tlsAllowInvalidHostnames=maybe",
            expected: .invalidOptionValue(key: "tlsAllowInvalidHostnames", value: "maybe", expected: "")
        ),
    ]

    @Test("An invalid value for an option PuggleDB acts on is refused, where the spec only warns: catches silently connecting without TLS",
          arguments: invalidValueCases)
    func invalidValues(_ testCase: ErrorCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        #expect(error.withoutAdvice == testCase.expected.withoutAdvice)
    }

    @Test("Boundary values that are valid are accepted: catches off-by-one limits on timeouts and pool size")
    func validBoundaryValues() throws {
        #expect(try ConnectionString.parse("mongodb://localhost/?connectTimeoutMS=0").connectTimeoutMS == 0)
        #expect(try ConnectionString.parse("mongodb://localhost/?connectTimeoutMS=2147483647").connectTimeoutMS == 2_147_483_647)
        #expect(try ConnectionString.parse("mongodb://localhost/?maxPoolSize=1").maxConnections == 1)
        #expect(try ConnectionString.parse("mongodb://localhost/?TLS=TRUE").isTLSEnabled == true)
        #expect(try ConnectionString.parse("mongodb://localhost/?appName=").appName == nil)
        #expect(try ConnectionString.parse("mongodb://localhost/?appName=Puggle%20DB").appName == "Puggle DB")
        #expect(try ConnectionString.parse("mongodb://localhost/?socketTimeoutMS=0").socketTimeoutMS == 0)
        #expect(try ConnectionString.parse("mongodb://localhost/?serverSelectionTimeoutMS=1").serverSelectionTimeoutMS == 1)
        #expect(try ConnectionString.parse("mongodb://localhost/?SERVERSELECTIONTIMEOUTMS=2147483647").serverSelectionTimeoutMS == 2_147_483_647)
    }

    // MARK: Topology

    @Test("replicaSet and directConnection fill their settings, the last one winning: catches a replica set name lost among extras")
    func topologyOptions() throws {
        let parsed = try ConnectionString.parse("mongodb://a,b/?replicaSet=old&directConnection=false&replicaSet=rs0")
        #expect(parsed.replicaSetName == "rs0")
        #expect(parsed.directConnection == false)
        #expect(parsed.extraOptions.isEmpty)
        let direct = try ConnectionString.parse("mongodb://127.0.0.1:27993/?directConnection=TRUE")
        #expect(direct.directConnection == true)
        #expect(try ConnectionString.parse("mongodb://localhost").directConnection == nil)
    }

    @Test("directConnection=true needs exactly one host and no SRV: catches a direct connection that would pick a host at random")
    func directConnectionNeedsOneHost() throws {
        #expect(throws: ConnectionStringError.directConnectionWithMultipleHosts) {
            try ConnectionString.parse("mongodb://a,b/?directConnection=true")
        }
        #expect(throws: ConnectionStringError.directConnectionWithSRV) {
            try ConnectionString.parse("mongodb+srv://cluster0.example.net/?directConnection=true")
        }
        #expect(try ConnectionString.parse("mongodb+srv://cluster0.example.net/?directConnection=false").directConnection == false)
    }

    // MARK: Unsupported options

    static let extrasCases: [ExtrasCase] = [
        ExtrasCase(query: "foo=bar", extras: [option("foo", "bar")]),
        ExtrasCase(query: "fsync=ifPossible", extras: [option("fsync", "ifPossible")]),
        ExtrasCase(query: "maxIdleTimeMS=", extras: [option("maxIdleTimeMS", "")]),
        ExtrasCase(query: "journal=", extras: [option("journal", "")]),
        ExtrasCase(query: "wtimeout=5&wtimeoutMS=10", extras: [option("wtimeout", "5"), option("wtimeoutMS", "10")]),
        ExtrasCase(
            query: "retryWrites=true&tls=true&W=Majority&appName=x&directConnection=true",
            extras: [option("retryWrites", "true"), option("W", "Majority")]
        ),
        ExtrasCase(query: "tlsCertificateKeyFile=/etc/client.pem&loadBalanced=false", extras: [
            option("tlsCertificateKeyFile", "/etc/client.pem"), option("loadBalanced", "false"),
        ]),
        ExtrasCase(query: "&&foo=bar&", extras: [option("foo", "bar")]),
        ExtrasCase(query: "readPreferenceTags=dc:ny,rack:1", extras: [option("readPreferenceTags", "dc:ny,rack:1")]),
    ]

    @Test("Unknown options are kept in order with their original key spelling, shown as Not supported: catches reordering or dropping",
          arguments: extrasCases)
    func unknownOptionsAreKept(_ testCase: ExtrasCase) throws {
        #expect(try ConnectionString.parse("mongodb://localhost/?" + testCase.query).extraOptions == testCase.extras)
    }

    // MARK: TLS

    static let conflictCases: [ErrorCase] = [
        ErrorCase(uri: "mongodb://localhost/?tls=true&ssl=false", expected: .conflictingOptions("tls", "ssl")),
        ErrorCase(uri: "mongodb://localhost/?ssl=false&tls=true", expected: .conflictingOptions("ssl", "tls")),
        ErrorCase(uri: "mongodb://localhost/?tls=true&tls=false", expected: .conflictingOptions("tls", "tls")),
        ErrorCase(
            uri: "mongodb://localhost/?tlsInsecure=true&tlsAllowInvalidCertificates=true",
            expected: .conflictingOptions("tlsInsecure", "tlsAllowInvalidCertificates")
        ),
        ErrorCase(
            uri: "mongodb://localhost/?tlsAllowInvalidCertificates=false&tlsInsecure=false",
            expected: .conflictingOptions("tlsAllowInvalidCertificates", "tlsInsecure")
        ),
        ErrorCase(
            uri: "mongodb://localhost/?tlsInsecure=true&tlsAllowInvalidHostnames=true",
            expected: .conflictingOptions("tlsInsecure", "tlsAllowInvalidHostnames")
        ),
        ErrorCase(
            uri: "mongodb://localhost/?tlsAllowInvalidHostnames=false&tlsInsecure=false",
            expected: .conflictingOptions("tlsAllowInvalidHostnames", "tlsInsecure")
        ),
    ]

    @Test("Disagreeing tls/ssl, and tlsInsecure with either invalid-certificate option, are conflicts: catches the last value silently winning",
          arguments: conflictCases)
    func conflictingTLSOptions(_ testCase: ErrorCase) throws {
        let error = try #require(throws: ConnectionStringError.self) { try ConnectionString.parse(testCase.uri) }
        #expect(error == testCase.expected)
    }

    @Test("tls and ssl that agree are fine, and either spelling alone sets TLS: catches rejecting the legacy ssl option")
    func agreeingTLSOptions() throws {
        #expect(try ConnectionString.parse("mongodb://localhost/?tls=true&ssl=true").isTLSEnabled == true)
        #expect(try ConnectionString.parse("mongodb://localhost/?ssl=false&SSL=false").isTLSEnabled == false)
        #expect(try ConnectionString.parse("mongodb://localhost/?ssl=true").isTLSEnabled == true)
        #expect(try ConnectionString.parse("mongodb://localhost").isTLSEnabled == nil)
    }

    @Test("tlsInsecure or tlsAllowInvalidCertificates alone allows invalid certificates: catches ignoring one spelling",
          arguments: ["tlsInsecure=true", "tlsAllowInvalidCertificates=true", "TLSINSECURE=TRUE"])
    func invalidCertificates(_ query: String) throws {
        let parsed = try ConnectionString.parse("mongodb://localhost/?tls=true&" + query)
        #expect(parsed.allowsInvalidCertificates)
        #expect(parsed.extraOptions.isEmpty)
    }

    @Test("tlsAllowInvalidHostnames is its own setting, apart from invalid certificates: catches it turning off every check")
    func invalidHostnames() throws {
        let parsed = try ConnectionString.parse("mongodb://localhost/?tls=true&tlsAllowInvalidHostnames=true&tlsAllowInvalidCertificates=false")
        #expect(parsed.allowsInvalidHostnames)
        #expect(!parsed.allowsInvalidCertificates)
        #expect(parsed.extraOptions.isEmpty)
    }

    // MARK: Read preference

    static let readPreferenceCases: [ReadPreferenceCase] = [
        ReadPreferenceCase(query: "readPreference=secondaryPreferred", readPreference: .secondaryPreferred, extras: []),
        ReadPreferenceCase(query: "readpreference=SECONDARYPREFERRED", readPreference: .secondaryPreferred, extras: []),
        ReadPreferenceCase(query: "readPreference=primary", readPreference: .primary, extras: []),
        ReadPreferenceCase(query: "readPreference=primaryPreferred", readPreference: .primaryPreferred, extras: []),
        ReadPreferenceCase(query: "readPreference=secondary", readPreference: .secondary, extras: []),
        ReadPreferenceCase(
            query: "a=1&readPreference=nearest&b=2", readPreference: .nearest,
            extras: [option("a", "1"), option("b", "2")]
        ),
        ReadPreferenceCase(query: "readPreference=nearest&readPreference=secondaryPreferred", readPreference: .secondaryPreferred, extras: []),
        ReadPreferenceCase(query: "readPreference=secondaryPreferred&readPreference=primary", readPreference: .primary, extras: []),
        ReadPreferenceCase(
            query: "a=1&readPreference=nearest&b=2&ReadPreference=secondary&c=3", readPreference: .secondary,
            extras: [option("a", "1"), option("b", "2"), option("c", "3")]
        ),
        ReadPreferenceCase(
            query: "readPreference=nearest&readPreferenceTags=dc:ny&maxStalenessSeconds=120", readPreference: .nearest,
            extras: [option("readPreferenceTags", "dc:ny"), option("maxStalenessSeconds", "120")]
        ),
    ]

    @Test("readPreference: every mode fills the setting in any case, the last one wins, tags stay extras: catches a mode read as primary",
          arguments: readPreferenceCases)
    func readPreference(_ testCase: ReadPreferenceCase) throws {
        let parsed = try ConnectionString.parse("mongodb://localhost/?" + testCase.query)
        #expect(parsed.readPreference == testCase.readPreference)
        #expect(parsed.extraOptions == testCase.extras)
    }
}
