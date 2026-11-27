import Foundation
import Testing
@testable import PuggleDBKit

private func address(_ host: String, _ port: Int? = nil) -> HostAddress {
    ModelTestSupport.address(host, port)
}

private func option(_ key: String, _ value: String) -> ConnectionOption {
    ModelTestSupport.option(key, value)
}

/// The editor's connection-string field is a view of the profile: the form writes it with
/// `format`, and typed text comes back through `parse`, so the two must agree exactly and the
/// password must never appear.
@Suite("Connection string formatting")
struct ConnectionStringFormattingTests {
    struct RoundTripCase: Sendable, CustomTestStringConvertible {
        var name: String
        /// As `parse` would produce it, without a password.
        var components: ConnectionStringComponents
        var testDescription: String { name }
    }

    // MARK: Output

    @Test("The password never appears, not even masked, when the components carry one: catches a password shown in the field")
    func omitsPassword() {
        var components = ConnectionStringComponents(
            endpoint: .hosts([address("localhost")]), auth: Authentication(mechanism: .scramSHA256, username: "alice")
        )
        components.password = "zebraquartz"
        let text = ConnectionString.format(components)
        #expect(text == "mongodb://alice@localhost/?authMechanism=SCRAM-SHA-256")
        #expect(!text.contains("zebraquartz"))
        #expect(!text.contains(ConnectionString.redactionMark))
    }

    @Test("Owned options come in a fixed order, then extras in theirs: catches the field text reshuffling on every edit")
    func optionOrder() {
        let components = ConnectionStringComponents(
            endpoint: .hosts([address("localhost")]),
            auth: Authentication(mechanism: .scramSHA256, username: "alice", source: "admin"),
            isTLSEnabled: true,
            allowsInvalidCertificates: true,
            allowsInvalidHostnames: true,
            defaultDatabase: "shop",
            appName: "Puggle DB",
            connectTimeoutMS: 5000,
            socketTimeoutMS: 30000,
            serverSelectionTimeoutMS: 20000,
            maxConnections: 8,
            readPreference: .secondaryPreferred,
            replicaSetName: "rs0",
            directConnection: false,
            extraOptions: [option("retryWrites", "false")]
        )
        #expect(ConnectionString.format(components) == "mongodb://alice@localhost/shop?authSource=admin&authMechanism=SCRAM-SHA-256"
            + "&tls=true&tlsAllowInvalidCertificates=true&tlsAllowInvalidHostnames=true&appName=Puggle%20DB&connectTimeoutMS=5000"
            + "&socketTimeoutMS=30000&serverSelectionTimeoutMS=20000&maxPoolSize=8"
            + "&readPreference=secondaryPreferred&replicaSet=rs0&directConnection=false&retryWrites=false")
    }

    @Test("A slash always follows the hosts, with or without a database or options: catches mongodb://hostdb run together")
    func slashAfterHosts() {
        #expect(ConnectionString.format(ConnectionStringComponents(endpoint: .hosts([address("localhost")]))) == "mongodb://localhost/")
        #expect(ConnectionString.format(ConnectionStringComponents(endpoint: .hosts([address("localhost")]), isTLSEnabled: true))
            == "mongodb://localhost/?tls=true")
        #expect(ConnectionString.format(ConnectionStringComponents(endpoint: .srv(hostname: "cluster0.example.net")))
            == "mongodb+srv://cluster0.example.net/")
    }

    @Test("IPv6 hosts are bracketed and a nil port is left out: catches [::1] written bare, where its colons read as a port")
    func hostText() {
        let components = ConnectionStringComponents(endpoint: .hosts([
            address("::1"), address("fe80::1", 27018), address("localhost"), address("db.example.com", 27017), address("bücher.example.com"),
        ]))
        #expect(ConnectionString.format(components)
            == "mongodb://[::1],[fe80::1]:27018,localhost,db.example.com:27017,bücher.example.com/")
    }

    @Test("appName's space is escaped but readPreferenceTags' : and , stay readable: catches an unparseable or unreadable field")
    func optionValueEncoding() {
        let components = ConnectionStringComponents(
            endpoint: .hosts([address("localhost")]),
            appName: "Puggle DB",
            extraOptions: [option("readPreferenceTags", "dc:ny,rack:1"), option("tlsCAFile", "/etc/ssl/ca.pem")]
        )
        #expect(ConnectionString.format(components)
            == "mongodb://localhost/?appName=Puggle%20DB&readPreferenceTags=dc:ny,rack:1&tlsCAFile=/etc/ssl/ca.pem")
    }

    @Test("User info is written only for a mechanism that uses it, and authMechanism only when it's named: catches auth the user turned off")
    func userInfoAndMechanism() {
        let host = Endpoint.hosts([address("localhost")])
        let none = ConnectionStringComponents(endpoint: host, auth: Authentication(mechanism: .none, username: "alice"))
        let automatic = ConnectionStringComponents(endpoint: host, auth: Authentication(mechanism: .automatic, username: "alice"))
        let sha1 = ConnectionStringComponents(endpoint: host, auth: Authentication(mechanism: .scramSHA1, username: "al@ce:x"))
        let x509 = ConnectionStringComponents(endpoint: host, auth: Authentication(mechanism: .x509))
        let plain = ConnectionStringComponents(endpoint: host, auth: Authentication(mechanism: .plain, username: "ldap-user"))
        #expect(ConnectionString.format(none) == "mongodb://localhost/")
        #expect(ConnectionString.format(automatic) == "mongodb://alice@localhost/")
        #expect(ConnectionString.format(sha1) == "mongodb://al%40ce%3Ax@localhost/?authMechanism=SCRAM-SHA-1")
        #expect(ConnectionString.format(x509) == "mongodb://localhost/?authMechanism=MONGODB-X509")
        #expect(ConnectionString.format(plain) == "mongodb://ldap-user@localhost/?authMechanism=PLAIN")
    }

    @Test("A read preference setting replaces a kept readPreference instead of writing two: catches the kept one winning on re-parse")
    func ownedReadPreferenceWins() throws {
        let components = ConnectionStringComponents(
            endpoint: .hosts([address("localhost")]),
            readPreference: .secondaryPreferred,
            extraOptions: [option("a", "1"), option("readPreference", "nearest"), option("replicaSet", "old")]
        )
        let text = ConnectionString.format(components)
        #expect(text == "mongodb://localhost/?readPreference=secondaryPreferred&a=1")
        #expect(try ConnectionString.parse(text).readPreference == .secondaryPreferred)
    }

    @Test("Primary, the default read preference, is left out of the string: catches every string gaining readPreference=primary")
    func primaryIsLeftOut() {
        #expect(ConnectionString.format(ConnectionStringComponents(endpoint: .hosts([address("localhost")]), readPreference: .primary))
            == "mongodb://localhost/")
    }

    // MARK: Round trips

    static let roundTripCases: [RoundTripCase] = [
        RoundTripCase(name: "localhost with defaults", components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]))),
        RoundTripCase(
            name: "hosts with and without ports",
            components: ConnectionStringComponents(endpoint: .hosts([
                address("db1.example.com", 27017), address("db2.example.com"), address("db3.example.com", 27019),
            ]))
        ),
        RoundTripCase(
            name: "IPv6 literals",
            components: ConnectionStringComponents(endpoint: .hosts([address("::1"), address("fe80::1", 27018), address("2001:db8::7")]))
        ),
        RoundTripCase(name: "SRV seed, TLS unset", components: ConnectionStringComponents(endpoint: .srv(hostname: "cluster0.example.net"))),
        RoundTripCase(
            name: "SRV seed, TLS off",
            components: ConnectionStringComponents(endpoint: .srv(hostname: "cluster0.example.net"), isTLSEnabled: false)
        ),
        RoundTripCase(
            name: "automatic mechanism",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), auth: Authentication(mechanism: .automatic, username: "alice"))
        ),
        RoundTripCase(
            name: "SCRAM-SHA-1 with authSource",
            components: ConnectionStringComponents(
                endpoint: .hosts([address("localhost")]), auth: Authentication(mechanism: .scramSHA1, username: "bob", source: "admin")
            )
        ),
        RoundTripCase(
            name: "SCRAM-SHA-256",
            components: ConnectionStringComponents(
                endpoint: .hosts([address("localhost")]), auth: Authentication(mechanism: .scramSHA256, username: "carol")
            )
        ),
        RoundTripCase(
            name: "no auth, authSource kept",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), auth: Authentication(source: "admin"))
        ),
        RoundTripCase(
            name: "username needing escapes",
            components: ConnectionStringComponents(
                endpoint: .hosts([address("localhost")]), auth: Authentication(mechanism: .automatic, username: "al@ce:x/y?z%#&=+ é")
            )
        ),
        RoundTripCase(
            name: "TLS on, invalid certificates allowed",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), isTLSEnabled: true, allowsInvalidCertificates: true)
        ),
        RoundTripCase(
            name: "TLS off",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), isTLSEnabled: false)
        ),
        RoundTripCase(
            name: "database with special characters",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), defaultDatabase: "my=db@café+x#1&?%:*")
        ),
        RoundTripCase(
            name: "appName with &=?#% and Unicode",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), appName: "Puggle & Co = 100%? #1 ☕️ Ünïcödé /a:b,c")
        ),
        RoundTripCase(
            name: "extras with special characters, in order",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), extraOptions: [
                option("srvServiceName", "rs/0"), option("readPreferenceTags", "dc:ny,rack:1"), option("x&y", "a=b&c"),
                option("spacey key", "v a l+ue%"), option("w", "majority"), option("k=ey", "#?"), option("emoji", "🍃"),
            ])
        ),
        RoundTripCase(
            name: "timeouts and pool size",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), connectTimeoutMS: 0, maxConnections: 1)
        ),
        RoundTripCase(
            name: "long timeout, big pool",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), connectTimeoutMS: 30000, maxConnections: 100)
        ),
        RoundTripCase(
            name: "secondary reads",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), readPreference: .secondaryPreferred)
        ),
        RoundTripCase(
            name: "nearest, with extras around it",
            components: ConnectionStringComponents(
                endpoint: .hosts([address("localhost")]),
                readPreference: .nearest,
                extraOptions: [option("a", "1"), option("b", "2")]
            )
        ),
        RoundTripCase(
            name: "primary preferred and secondary",
            components: ConnectionStringComponents(endpoint: .hosts([address("a"), address("b")]), readPreference: .primaryPreferred)
        ),
        RoundTripCase(
            name: "secondary only",
            components: ConnectionStringComponents(endpoint: .hosts([address("a"), address("b")]), readPreference: .secondary)
        ),
        RoundTripCase(
            name: "replica set, direct connection off",
            components: ConnectionStringComponents(endpoint: .hosts([address("a", 27017), address("b", 27018)]), replicaSetName: "rs/0", directConnection: false)
        ),
        RoundTripCase(
            name: "direct connection",
            components: ConnectionStringComponents(endpoint: .hosts([address("127.0.0.1", 27993)]), directConnection: true)
        ),
        RoundTripCase(
            name: "socket and server selection timeouts",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), socketTimeoutMS: 0, serverSelectionTimeoutMS: 1)
        ),
        RoundTripCase(
            name: "invalid host names allowed",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), isTLSEnabled: true, allowsInvalidHostnames: true)
        ),
        RoundTripCase(
            name: "X.509 without a user name",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), auth: Authentication(mechanism: .x509), isTLSEnabled: true)
        ),
        RoundTripCase(
            name: "X.509 with the subject as user name",
            components: ConnectionStringComponents(
                endpoint: .hosts([address("localhost")]),
                auth: Authentication(mechanism: .x509, username: "CN=client,OU=PuggleDB,O=PuggleSoft"),
                isTLSEnabled: true
            )
        ),
        RoundTripCase(
            name: "PLAIN (LDAP)",
            components: ConnectionStringComponents(endpoint: .hosts([address("localhost")]), auth: Authentication(mechanism: .plain, username: "ldap-user"))
        ),
        RoundTripCase(
            name: "everything at once",
            components: ConnectionStringComponents(
                endpoint: .srv(hostname: "cluster0.ab1cd.example.net"),
                auth: Authentication(mechanism: .scramSHA256, username: "alice", source: "admin"),
                isTLSEnabled: true,
                allowsInvalidCertificates: true,
                allowsInvalidHostnames: true,
                defaultDatabase: "shop",
                appName: "PuggleDB",
                connectTimeoutMS: 5000,
                socketTimeoutMS: 60000,
                serverSelectionTimeoutMS: 30000,
                maxConnections: 8,
                readPreference: .secondaryPreferred,
                replicaSetName: "cluster0-shard-0",
                extraOptions: [option("retryWrites", "true"), option("w", "majority")]
            )
        ),
    ]

    @Test("Parsing the formatted string gives back the same components, minus the password: catches the field drifting from the form",
          arguments: roundTripCases)
    func roundTrip(_ testCase: RoundTripCase) throws {
        var withPassword = testCase.components
        withPassword.password = "zebraquartz"
        let text = ConnectionString.format(withPassword)
        #expect(!text.contains("zebraquartz"))
        #expect(try ConnectionString.parse(text) == testCase.components, "\(text)")
    }

    static let realWorldStrings = [
        "mongodb+srv://alice:zebraquartz@cluster0.ab1cd.example.net/?retryWrites=true&w=majority&appName=Cluster0",
        "mongodb://db1.example.com:27017,db2.example.com:27017,db3.example.com:27017/app?replicaSet=rs0&readPreference=nearest",
        "mongodb://127.0.0.1:27999/?directConnection=true",
        "mongodb://alice@localhost:27017/admin?authSource=admin&authMechanism=SCRAM-SHA-256&tls=true&tlsAllowInvalidCertificates=true",
        "MONGODB://Alice@LocalHost/?ssl=TRUE&connectTimeoutMS=5000&maxPoolSize=10&readPreference=secondaryPreferred",
        "mongodb://localhost",
    ]

    @Test("Formatting a parsed string is stable, so a second parse changes nothing: catches the field rewriting itself on focus loss",
          arguments: realWorldStrings)
    func formatIsIdempotent(_ uri: String) throws {
        let once = ConnectionString.format(try ConnectionString.parse(uri))
        let twice = ConnectionString.format(try ConnectionString.parse(once))
        #expect(once == twice)
        #expect(!once.contains("zebraquartz"))
    }

    @Test("A hosted cluster's string comes back with owned options first and extras after, without the password: catches reordering its options")
    func hostedClusterString() throws {
        let parsed = try ConnectionString.parse(
            "mongodb+srv://alice:zebraquartz@cluster0.ab1cd.example.net/?retryWrites=true&w=majority&appName=Cluster0"
        )
        #expect(ConnectionString.format(parsed) == "mongodb+srv://alice@cluster0.ab1cd.example.net/?appName=Cluster0&retryWrites=true&w=majority")
    }

    // MARK: Profiles

    @Test("Applying a parsed string keeps name, color, read-only, CA and history: catches a pasted string wiping the name")
    func applyKeepsProfileOnlyFields() throws {
        let certificate = CACertificate(fileName: "ca.pem", pem: "-----BEGIN CERTIFICATE-----")
        let connectedAt = Date(timeIntervalSinceReferenceDate: 812_345_678)
        var profile = ConnectionProfile(
            id: ConnectionProfile.ID(UUID()), name: "Orders", color: .red, isReadOnly: true,
            tls: TLSSettings(caCertificate: certificate), lastConnectedAt: connectedAt
        )
        var parsed = try ConnectionString.parse("mongodb://alice:zebraquartz@db.example.com/shop?tls=true&appName=Orders&foo=bar")
        profile.apply(parsed)
        #expect(profile.name == "Orders")
        #expect(profile.color == .red)
        #expect(profile.isReadOnly)
        #expect(profile.tls.caCertificate == certificate)
        #expect(profile.lastConnectedAt == connectedAt)
        parsed.password = nil
        #expect(profile.connectionStringComponents == parsed)
        #expect(ConnectionString.format(profile) == "mongodb://alice@db.example.com/shop?tls=true&appName=Orders&foo=bar")
    }
}
