import Foundation
import Testing
@testable import PuggleDBKit

/// Profile behavior the editor, the Connections sheet and the client rely on.
@Suite("Connection profiles")
struct ConnectionProfileTests {
    struct SourceCase: Sendable, CustomTestStringConvertible {
        var source: String?
        var txtAuthSource: String?
        var defaultDatabase: String?
        var expected: String
        var testDescription: String { "source \(source ?? "nil"), TXT \(txtAuthSource ?? "nil"), database \(defaultDatabase ?? "nil")" }
    }

    struct TLSCase: Sendable, CustomTestStringConvertible {
        var endpoint: Endpoint
        var isEnabled: Bool?
        var expected: Bool
        var testDescription: String { "\(endpoint.isSRV ? "SRV" : "hosts"), TLS \(isEnabled.map(String.init) ?? "unset")" }
    }

    @Test("Duplicate makes \"<Name> Copy\" with the new ID and no history, and keeps the rest: catches a copy sharing Keychain items")
    func duplicate() {
        let original = ConnectionProfile(
            id: ConnectionProfile.ID(UUID()),
            name: "Orders",
            color: .red,
            isReadOnly: true,
            endpoint: .srv(hostname: "cluster0.example.net"),
            auth: Authentication(mechanism: .scramSHA256, username: "alice", source: "admin"),
            defaultDatabase: "shop",
            extraOptions: [ConnectionOption(key: "w", value: "majority")],
            lastConnectedAt: Date(timeIntervalSinceReferenceDate: 812_345_678)
        )
        let newID = ConnectionProfile.ID(UUID())
        let copy = original.duplicate(id: newID)
        var expected = original
        expected.id = newID
        expected.name = "Orders Copy"
        expected.lastConnectedAt = nil
        #expect(copy == expected)
    }

    @Test("Duplicating an unnamed profile names the copy \"Copy\": catches a copy named \" Copy\"")
    func duplicateUnnamed() {
        let copy = ConnectionProfile(id: ConnectionProfile.ID(UUID())).duplicate(id: ConnectionProfile.ID(UUID()))
        #expect(copy.name == "Copy")
    }

    static let sourceCases: [SourceCase] = [
        SourceCase(source: "profile", txtAuthSource: "txt", defaultDatabase: "shop", expected: "profile"),
        SourceCase(source: nil, txtAuthSource: "txt", defaultDatabase: "shop", expected: "txt"),
        SourceCase(source: nil, txtAuthSource: nil, defaultDatabase: "shop", expected: "shop"),
        SourceCase(source: nil, txtAuthSource: nil, defaultDatabase: nil, expected: "admin"),
        SourceCase(source: "profile", txtAuthSource: nil, defaultDatabase: nil, expected: "profile"),
    ]

    @Test("The auth database is authSource, then TXT authSource, then the default database, then admin: catches an admin default",
          arguments: sourceCases)
    func resolvedSource(_ testCase: SourceCase) {
        let auth = Authentication(mechanism: .scramSHA256, username: "alice", source: testCase.source)
        #expect(auth.resolvedSource(txtAuthSource: testCase.txtAuthSource, defaultDatabase: testCase.defaultDatabase) == testCase.expected)
    }

    @Test("X.509 and LDAP always authenticate against $external, whatever the other sources say: catches looking for the user in admin",
          arguments: [Authentication.Mechanism.x509, .plain])
    func externalSource(_ mechanism: Authentication.Mechanism) {
        let auth = Authentication(mechanism: mechanism, username: "alice", source: "admin")
        #expect(auth.resolvedSource(txtAuthSource: "txt", defaultDatabase: "shop") == "$external")
    }

    @Test("Unset timeouts and pool size mean 10 s, 15 s and 10 connections, and set values win: catches a zero-connection pool")
    func effectiveDefaults() {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        #expect(profile.effectiveConnectTimeoutMS == 10_000)
        #expect(profile.effectiveServerSelectionTimeoutMS == 15_000)
        #expect(profile.effectiveMaxConnections == 10)
        #expect(profile.readPreference == .primary)
        profile.connectTimeoutMS = 0
        profile.maxConnections = 12
        profile.serverSelectionTimeoutMS = 500
        #expect(profile.effectiveConnectTimeoutMS == 0)
        #expect(profile.effectiveMaxConnections == 12)
        #expect(profile.effectiveServerSelectionTimeoutMS == 500)
    }

    @Test("Mechanisms say whether they need a user name and a password: catches X.509 asking for a password")
    func mechanismNeeds() {
        #expect(Authentication.Mechanism.x509.requiresUsername == false)
        #expect(Authentication.Mechanism.x509.usesPassword == false)
        #expect(Authentication.Mechanism.plain.requiresUsername)
        #expect(Authentication.Mechanism.plain.usesPassword)
        #expect(Authentication.Mechanism.automatic.usesPassword)
        #expect(Authentication.Mechanism.none.requiresUsername == false)
    }

    static let tlsCases: [TLSCase] = [
        TLSCase(endpoint: .hosts([HostAddress(host: "localhost")]), isEnabled: nil, expected: false),
        TLSCase(endpoint: .hosts([HostAddress(host: "localhost")]), isEnabled: true, expected: true),
        TLSCase(endpoint: .hosts([HostAddress(host: "localhost")]), isEnabled: false, expected: false),
        TLSCase(endpoint: .srv(hostname: "cluster0.example.net"), isEnabled: nil, expected: true),
        TLSCase(endpoint: .srv(hostname: "cluster0.example.net"), isEnabled: false, expected: false),
        TLSCase(endpoint: .srv(hostname: "cluster0.example.net"), isEnabled: true, expected: true),
    ]

    @Test("TLS is on by default for SRV only, and an explicit setting always wins: catches a hosted cluster reached in plain text", arguments: tlsCases)
    func usesTLS(_ testCase: TLSCase) {
        let profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), endpoint: testCase.endpoint, tls: TLSSettings(isEnabled: testCase.isEnabled))
        #expect(profile.usesTLS == testCase.expected)
    }

    @Test("A host's display string brackets IPv6 and leaves out a nil port: catches [::1]:27017 shown as ::1:27017")
    func hostDisplayString() {
        #expect(HostAddress(host: "::1", port: 27018).displayString == "[::1]:27018")
        #expect(HostAddress(host: "::1").displayString == "[::1]")
        #expect(HostAddress(host: "localhost").displayString == "localhost")
        #expect(HostAddress(host: "localhost").effectivePort == 27017)
    }
}
