import Foundation
import Testing
@testable import PuggleDBKit

/// Profiles are stored as versioned JSON in the SwiftData record's payload. Old payloads
/// must keep decoding as fields are added, and a newer or damaged one must fail to decode so the
/// store keeps it untouched.
@Suite("Connection profile coding")
struct ConnectionProfileCodingTests {
    static let idText = "6F9619FF-8B86-D011-B42D-00C04FC964FF"

    struct PayloadCase: Sendable, CustomTestStringConvertible {
        var name: String
        var json: String
        var testDescription: String { name }
    }

    static func fixedID() throws -> ConnectionProfile.ID {
        ConnectionProfile.ID(try #require(UUID(uuidString: idText)))
    }

    static func fullProfile() throws -> ConnectionProfile {
        ConnectionProfile(
            id: try fixedID(),
            name: "Orders (prod)",
            color: .purple,
            isReadOnly: true,
            endpoint: .hosts([HostAddress(host: "db1.example.com", port: 27018), HostAddress(host: "::1")]),
            auth: Authentication(mechanism: .scramSHA256, username: "alice", source: "admin"),
            tls: TLSSettings(
                isEnabled: true,
                caCertificate: CACertificate(fileName: "ca.pem", pem: "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"),
                allowsInvalidCertificates: true,
                allowsInvalidHostnames: true,
                usesClientCertificate: true
            ),
            defaultDatabase: "shop",
            appName: "PuggleDB",
            connectTimeoutMS: 5000,
            socketTimeoutMS: 45000,
            serverSelectionTimeoutMS: 20000,
            maxConnections: 8,
            readPreference: .nearest,
            replicaSetName: "rs0",
            directConnection: false,
            extraOptions: [ConnectionOption(key: "w", value: "majority")],
            transport: .direct,
            lastConnectedAt: Date(timeIntervalSinceReferenceDate: 812_345_678.5)
        )
    }

    private static func decode(_ json: String) throws -> ConnectionProfile {
        try JSONDecoder().decode(ConnectionProfile.self, from: Data(json.utf8))
    }

    // MARK: Round trips

    @Test("A fully populated profile survives encode and decode: catches a field that isn't written or read back")
    func roundTrip() throws {
        let profile = try Self.fullProfile()
        let decoded = try JSONDecoder().decode(ConnectionProfile.self, from: try JSONEncoder().encode(profile))
        #expect(decoded == profile)
    }

    @Test("A seed-list profile with unset TLS survives encode and decode: catches nil TLS coming back as off")
    func roundTripSRV() throws {
        var profile = try Self.fullProfile()
        profile.endpoint = .srv(hostname: "cluster0.example.net")
        profile.tls = TLSSettings()
        profile.defaultDatabase = nil
        profile.lastConnectedAt = nil
        let decoded = try JSONDecoder().decode(ConnectionProfile.self, from: try JSONEncoder().encode(profile))
        #expect(decoded == profile)
        #expect(decoded.tls.isEnabled == nil)
        #expect(decoded.usesTLS)
    }

    @Test("The payload carries schemaVersion 1: catches a store that can't tell old payloads from new ones")
    func writesSchemaVersion() throws {
        let object = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(try Self.fullProfile()))
        let payload = try #require(object as? [String: Any])
        #expect(payload["schemaVersion"] as? Int == 1)
    }

    @Test("Endpoints are stored as {\"hosts\": […]} or {\"srv\": \"…\"}, with a nil port left out: catches a payload format change")
    func endpointShape() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let srv = String(decoding: try encoder.encode(Endpoint.srv(hostname: "cluster0.example.net")), as: UTF8.self)
        #expect(srv == #"{"srv":"cluster0.example.net"}"#)
        let hosts = String(
            decoding: try encoder.encode(Endpoint.hosts([HostAddress(host: "::1", port: 27018), HostAddress(host: "localhost")])),
            as: UTF8.self
        )
        #expect(hosts == #"{"hosts":[{"host":"::1","port":27018},{"host":"localhost"}]}"#)
    }

    // MARK: Stored payloads

    /// A v1 payload written before the read preference and the newer TLS and topology settings
    /// existed (sorted keys, dates as seconds since 2001).
    static let storedV1 = #"""
        {"allowsSecondaryReads":true,"appName":"PuggleDB",
         "auth":{"mechanism":"SCRAM-SHA-256","source":"admin","username":"alice"},
         "color":"red","connectTimeoutMS":5000,"defaultDatabase":"shop",
         "endpoint":{"srv":"cluster0.example.net"},"extraOptions":[{"key":"retryWrites","value":"true"}],
         "id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","isReadOnly":true,"lastConnectedAt":812345678,
         "maxConnections":8,"name":"Orders (prod)","schemaVersion":1,
         "tls":{"allowsInvalidCertificates":false,"caCertificate":{"fileName":"ca.pem","pem":"PEM"},"isEnabled":true},
         "transport":"direct"}
        """#

    @Test("A stored v1 payload keeps decoding, its secondary-reads flag as secondaryPreferred: catches a change that orphans every saved connection")
    func decodesStoredV1() throws {
        let expected = ConnectionProfile(
            id: try Self.fixedID(),
            name: "Orders (prod)",
            color: .red,
            isReadOnly: true,
            endpoint: .srv(hostname: "cluster0.example.net"),
            auth: Authentication(mechanism: .scramSHA256, username: "alice", source: "admin"),
            tls: TLSSettings(isEnabled: true, caCertificate: CACertificate(fileName: "ca.pem", pem: "PEM")),
            defaultDatabase: "shop",
            appName: "PuggleDB",
            connectTimeoutMS: 5000,
            maxConnections: 8,
            readPreference: .secondaryPreferred,
            extraOptions: [ConnectionOption(key: "retryWrites", value: "true")],
            lastConnectedAt: Date(timeIntervalSinceReferenceDate: 812_345_678)
        )
        #expect(try Self.decode(Self.storedV1) == expected)
    }

    /// A v1 payload with every setting this version added.
    static let storedV1WithSettings = #"""
        {"appName":"PuggleDB",
         "auth":{"mechanism":"MONGODB-X509","username":""},
         "color":"blue","connectTimeoutMS":5000,"directConnection":true,
         "endpoint":{"hosts":[{"host":"127.0.0.1","port":27993}]},"extraOptions":[],
         "id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","isReadOnly":false,
         "maxConnections":3,"name":"Replica","readPreference":"primaryPreferred","replicaSetName":"rs0","schemaVersion":1,
         "serverSelectionTimeoutMS":2500,"socketTimeoutMS":9000,
         "tls":{"allowsInvalidCertificates":false,"allowsInvalidHostnames":true,"isEnabled":true,"usesClientCertificate":true},
         "transport":"direct"}
        """#

    @Test("A v1 payload with the newer settings decodes each one: catches a setting saved but never read back")
    func decodesStoredSettings() throws {
        let expected = ConnectionProfile(
            id: try Self.fixedID(),
            name: "Replica",
            color: .blue,
            endpoint: .hosts([HostAddress(host: "127.0.0.1", port: 27993)]),
            auth: Authentication(mechanism: .x509),
            tls: TLSSettings(isEnabled: true, allowsInvalidHostnames: true, usesClientCertificate: true),
            appName: "PuggleDB",
            connectTimeoutMS: 5000,
            socketTimeoutMS: 9000,
            serverSelectionTimeoutMS: 2500,
            maxConnections: 3,
            readPreference: .primaryPreferred,
            replicaSetName: "rs0",
            directConnection: true
        )
        #expect(try Self.decode(Self.storedV1WithSettings) == expected)
    }

    @Test("An older payload's extra options that are now settings become those settings: catches replicaSet=rs0 still shown as Not supported")
    func adoptsExtraOptions() throws {
        let decoded = try Self.decode(
            #"{"schemaVersion":1,"id":"\#(Self.idText)","endpoint":{"hosts":[{"host":"a"},{"host":"b"}]},"#
                + #""allowsSecondaryReads":false,"extraOptions":[{"key":"replicaSet","value":"rs0"},{"key":"w","value":"majority"},"#
                + #"{"key":"ReadPreference","value":"nearest"},{"key":"directConnection","value":"false"},"#
                + #"{"key":"serverSelectionTimeoutMS","value":"abc"},{"key":"socketTimeoutMS","value":"7000"},"#
                + #"{"key":"tlsAllowInvalidHostnames","value":"true"}]}"#
        )
        #expect(decoded.replicaSetName == "rs0")
        #expect(decoded.readPreference == .nearest)
        #expect(decoded.directConnection == false)
        #expect(decoded.socketTimeoutMS == 7000)
        #expect(decoded.tls.allowsInvalidHostnames)
        // An invalid value stays where it was, as an extra.
        #expect(decoded.serverSelectionTimeoutMS == nil)
        #expect(decoded.extraOptions == [ConnectionOption(key: "w", value: "majority"), ConnectionOption(key: "serverSelectionTimeoutMS", value: "abc")])
    }

    @Test("A payload with readPreference keeps its extra options as they are: catches the adoption rewriting new payloads")
    func newerPayloadsKeepExtras() throws {
        let decoded = try Self.decode(
            #"{"schemaVersion":1,"id":"\#(Self.idText)","endpoint":{"hosts":[{"host":"a"}]},"readPreference":"primary","#
                + #""extraOptions":[{"key":"replicaSet","value":"rs0"}]}"#
        )
        #expect(decoded.replicaSetName == nil)
        #expect(decoded.extraOptions == [ConnectionOption(key: "replicaSet", value: "rs0")])
    }

    @Test("A payload with only the identity decodes with defaults, color graphite: catches older payloads failing as fields are added")
    func missingOptionalFields() throws {
        let decoded = try Self.decode(#"{"schemaVersion":1,"id":"\#(Self.idText)","endpoint":{"hosts":[{"host":"localhost"}]}}"#)
        #expect(decoded == ConnectionProfile(id: try Self.fixedID(), color: .graphite))
        #expect(decoded.tls == TLSSettings())
        #expect(decoded.auth == Authentication())
    }

    @Test("Nested settings missing optional fields decode with defaults: catches a TLS field added later breaking old payloads")
    func nestedDefaults() throws {
        let decoded = try Self.decode(
            #"{"schemaVersion":1,"id":"\#(Self.idText)","endpoint":{"hosts":[{"host":"localhost"}]},"tls":{},"#
                + #""auth":{"mechanism":"automatic","username":"alice"}}"#
        )
        #expect(decoded.tls == TLSSettings())
        #expect(decoded.auth == Authentication(mechanism: .automatic, username: "alice"))
    }

    static let missingIdentityCases: [PayloadCase] = [
        PayloadCase(name: "no schemaVersion", json: #"{"id":"\#(idText)","endpoint":{"hosts":[{"host":"localhost"}]}}"#),
        PayloadCase(name: "no id", json: #"{"schemaVersion":1,"endpoint":{"hosts":[{"host":"localhost"}]}}"#),
        PayloadCase(name: "no endpoint", json: #"{"schemaVersion":1,"id":"\#(idText)"}"#),
        PayloadCase(name: "endpoint with neither hosts nor srv", json: #"{"schemaVersion":1,"id":"\#(idText)","endpoint":{}}"#),
    ]

    @Test("A payload without its identity or endpoint fails instead of defaulting: catches connecting a damaged record to localhost",
          arguments: missingIdentityCases)
    func missingIdentityFails(_ testCase: PayloadCase) {
        #expect(throws: DecodingError.self) { try Self.decode(testCase.json) }
    }

    @Test("A newer schema version throws NewerSchemaError before reading anything else: catches misreading a newer payload")
    func newerSchema() {
        #expect(throws: ConnectionProfile.NewerSchemaError(schemaVersion: 2)) {
            try Self.decode(#"{"schemaVersion":2,"id":"\#(Self.idText)","endpoint":{"hosts":[{"host":"localhost"}]}}"#)
        }
        #expect(throws: ConnectionProfile.NewerSchemaError(schemaVersion: 7)) {
            try Self.decode(#"{"schemaVersion":7,"identity":{"uuid":"\#(Self.idText)"},"endpoints":[]}"#)
        }
    }

    static let unknownValueCases: [PayloadCase] = [
        PayloadCase(
            name: "unknown transport",
            json: #"{"schemaVersion":1,"id":"\#(idText)","endpoint":{"hosts":[{"host":"localhost"}]},"transport":"someFutureTransport"}"#
        ),
        PayloadCase(
            name: "unknown auth mechanism",
            json: #"{"schemaVersion":1,"id":"\#(idText)","endpoint":{"hosts":[{"host":"localhost"}]},"#
                + #""auth":{"mechanism":"SOME-FUTURE-MECHANISM","username":"alice"}}"#
        ),
        PayloadCase(
            name: "unknown read preference",
            json: #"{"schemaVersion":1,"id":"\#(idText)","endpoint":{"hosts":[{"host":"localhost"}]},"readPreference":"fastest"}"#
        ),
    ]

    @Test("An unknown transport, mechanism or read preference fails to decode, so the store keeps the record: catches a newer version's transport connecting direct",
          arguments: unknownValueCases)
    func unknownValuesFail(_ testCase: PayloadCase) {
        #expect(throws: DecodingError.self) { try Self.decode(testCase.json) }
    }

    @Test("An unknown color decodes as graphite instead of failing the profile: catches a newer preset hiding a connection")
    func unknownColor() throws {
        let decoded = try Self.decode(
            #"{"schemaVersion":1,"id":"\#(Self.idText)","endpoint":{"hosts":[{"host":"localhost"}]},"color":"ultraviolet"}"#
        )
        #expect(decoded.color == .graphite)
    }

    @Test("Stored raw values never change: renaming one would orphan saved profiles and Keychain items")
    func storedRawValuesAreStable() {
        #expect(Authentication.Mechanism.allCases.map(\.rawValue) == [
            "none", "automatic", "SCRAM-SHA-1", "SCRAM-SHA-256", "MONGODB-X509", "PLAIN", "GSSAPI", "MONGODB-AWS", "MONGODB-OIDC",
        ])
        #expect(Transport.direct.rawValue == "direct")
        #expect(Transport.ssh.rawValue == "ssh")
        #expect(SecretKind.allCases.map(\.rawValue) == [
            "password", "clientCertificate", "clientCertificatePassword", "sshPassword", "sshPrivateKey", "sshPrivateKeyPassphrase",
            "proxyPassword", "awsSessionToken", "sentinelPassword", "clientSecret", "awsSecretAccessKey", "privateKey", "privateKeyPassphrase",
            "programmaticAccessToken", "mfaToken", "idToken", "oauthRefreshToken",
        ])
        #expect(ProxySettings.Kind.allCases.map(\.rawValue) == ["socks5", "httpConnect"])
        #expect(SSHSettings.AuthMethod.allCases.map(\.rawValue) == ["password", "privateKey"])
        #expect(ReadPreference.allCases.map(\.rawValue) == ["primary", "primaryPreferred", "secondary", "secondaryPreferred", "nearest"])
    }
}
