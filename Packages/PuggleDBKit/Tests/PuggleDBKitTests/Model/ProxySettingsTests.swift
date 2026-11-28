import Foundation
import Testing
@testable import PuggleDBKit

/// SOCKS5 proxies in connection strings (`proxyHost`, `proxyPort`, `proxyUsername`), and the proxy options a
/// connection is opened with.
@Suite("Proxy settings")
struct ProxySettingsTests {
    @Test("proxyHost, proxyPort and proxyUsername fill a SOCKS5 proxy, port 1080 by default, in any case")
    func parses() throws {
        let full = try ConnectionString.parse("mongodb://db.example.com/?proxyHost=proxy.example.com&proxyPort=1081&proxyUsername=alice")
        #expect(full.proxy == ProxySettings(kind: .socks5, host: "proxy.example.com", port: 1081, username: "alice"))
        #expect(full.extraOptions.isEmpty)
        let minimal = try ConnectionString.parse("mongodb://db.example.com/?PROXYHOST=10.0.0.5")
        #expect(minimal.proxy == ProxySettings(kind: .socks5, host: "10.0.0.5", port: 1080, username: ""))
        let ipv6 = try ConnectionString.parse("mongodb://db.example.com/?proxyHost=%5B%3A%3A1%5D&proxyPort=9050")
        #expect(ipv6.proxy?.host == "::1")
        #expect(try ConnectionString.parse("mongodb://db.example.com/").proxy == nil)
    }

    @Test("The proxy is written back and parses to the same components; an HTTP proxy, which a string can't hold, is left out")
    func roundTrips() throws {
        for text in [
            "mongodb://db.example.com/?proxyHost=proxy.example.com",
            "mongodb://db.example.com/?proxyHost=proxy.example.com&proxyPort=1081&proxyUsername=alice",
            "mongodb+srv://cluster0.example.net/?proxyHost=10.0.0.5&proxyUsername=a%40b",
        ] {
            let parsed = try ConnectionString.parse(text)
            #expect(ConnectionString.format(parsed) == text)
            #expect(try ConnectionString.parse(ConnectionString.format(parsed)) == parsed)
        }
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.proxy = ProxySettings(kind: .httpConnect, host: "proxy.example.com", port: 3128)
        #expect(ConnectionString.format(profile) == "mongodb://localhost/")
        profile.proxy = ProxySettings(kind: .socks5, host: "proxy.example.com", port: 1080, username: "alice")
        #expect(ConnectionString.format(profile) == "mongodb://localhost/?proxyHost=proxy.example.com&proxyUsername=alice")
    }

    @Test("Applying a string sets or clears a SOCKS5 proxy but keeps an HTTP proxy, which a string can't describe")
    func apply() throws {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse("mongodb://db/?proxyHost=p1"))
        #expect(profile.proxy == ProxySettings(kind: .socks5, host: "p1"))
        profile.apply(try ConnectionString.parse("mongodb://db/"))
        #expect(profile.proxy == nil)
        let http = ProxySettings(kind: .httpConnect, host: "proxy", port: 3128)
        profile.proxy = http
        profile.apply(try ConnectionString.parse("mongodb://db/"))
        #expect(profile.proxy == http)
        profile.apply(try ConnectionString.parse("mongodb://db/?proxyHost=p2&proxyPort=1081"))
        #expect(profile.proxy == ProxySettings(kind: .socks5, host: "p2", port: 1081))
    }

    @Test("A proxy password is still refused, and port or user name without a host, or invalid values, are errors: catches a password in the saved string")
    func refusals() {
        #expect(throws: ConnectionStringError.unsupportedSecretOption("proxyPassword")) {
            try ConnectionString.parse("mongodb://db/?proxyHost=p&proxyUsername=a&proxyPassword=secret")
        }
        #expect(throws: ConnectionStringError.proxyOptionWithoutHost("proxyPort")) { try ConnectionString.parse("mongodb://db/?proxyPort=1080") }
        #expect(throws: ConnectionStringError.proxyOptionWithoutHost("proxyUsername")) { try ConnectionString.parse("mongodb://db/?proxyUsername=a") }
        #expect(throws: ConnectionStringError.invalidOptionValue(key: "proxyPort", value: "70000", expected: "a port number from 1 to 65535")) {
            try ConnectionString.parse("mongodb://db/?proxyHost=p&proxyPort=70000")
        }
        #expect(throws: ConnectionStringError.invalidOptionValue(key: "proxyHost", value: "a b", expected: "the proxy’s host name or IP address")) {
            try ConnectionString.parse("mongodb://db/?proxyHost=a%20b")
        }
        #expect(throws: ConnectionStringError.invalidOptionValue(key: "proxyHost", value: "", expected: "the proxy’s host name or IP address")) {
            try ConnectionString.parse("mongodb://db/?proxyHost=")
        }
        #expect(ConnectionStringError.proxyOptionWithoutHost("proxyPort").errorDescription == "proxyPort needs proxyHost, the SOCKS5 proxy’s host name.")
    }

    @Test("Proxy options a profile saved before proxies were settings become its proxy when the profile loads")
    func adoptsSavedOptions() throws {
        let id = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
        let json = #"{"schemaVersion":1,"id":"\#(id)","endpoint":{"hosts":[{"host":"db"}]},"readPreference":"primary","#
            + #""extraOptions":[{"key":"proxyHost","value":"proxy.example.com"},{"key":"zlibCompressionLevel","value":"3"},{"key":"proxyPort","value":"1090"}]}"#
        let profile = try JSONDecoder().decode(ConnectionProfile.self, from: Data(json.utf8))
        #expect(profile.proxy == ProxySettings(kind: .socks5, host: "proxy.example.com", port: 1090))
        #expect(profile.extraOptions == [ConnectionOption(key: "zlibCompressionLevel", value: "3")])
        // An invalid one leaves everything as it was.
        let invalid = json.replacingOccurrences(of: "1090", with: "99999")
        let kept = try JSONDecoder().decode(ConnectionProfile.self, from: Data(invalid.utf8))
        #expect(kept.proxy == nil)
        #expect(kept.extraOptions.count == 3)
    }

    @Test("Proxy options need a host, a valid port, and a password when there's a user name, and never print it")
    func options() throws {
        let secrets = ConnectionSecrets(proxyPassword: "zebra-quartz")
        let options = try ProxyOptions(settings: ProxySettings(kind: .socks5, host: " proxy.example.com ", port: 1080, username: "alice"), secrets: secrets)
        #expect(options.host == "proxy.example.com")
        #expect(options.displayName == "the SOCKS5 proxy proxy.example.com:1080")
        #expect(!options.description.contains("zebra"))
        #expect(!String(reflecting: options).contains("zebra"))
        var dumped = ""
        dump(options, to: &dumped)
        #expect(!dumped.contains("zebra"))
        #expect(try ProxyOptions(settings: ProxySettings(kind: .httpConnect, host: "proxy", port: 3128), secrets: ConnectionSecrets()).displayName == "the HTTP proxy proxy:3128")

        #expect(throws: DatabaseError.configuration(message: "Enter the proxy’s host name, or turn the proxy off.")) {
            _ = try ProxyOptions(settings: ProxySettings(host: "  "), secrets: secrets)
        }
        #expect(throws: DatabaseError.configuration(message: "0 isn’t a valid port for the proxy proxy. Use a number from 1 to 65535.")) {
            _ = try ProxyOptions(settings: ProxySettings(host: "proxy", port: 0), secrets: secrets)
        }
        #expect(throws: DatabaseError.configuration(message: "Enter the password for the proxy’s user alice.")) {
            _ = try ProxyOptions(settings: ProxySettings(host: "proxy", username: "alice"), secrets: ConnectionSecrets())
        }
        #expect(throws: DatabaseError.configuration(message: "A SOCKS5 proxy takes a user name and password of at most 255 bytes each.")) {
            _ = try ProxyOptions(settings: ProxySettings(host: "proxy", username: String(repeating: "a", count: 256)), secrets: secrets)
        }
    }

    @Test("A proxy that isn't there is named in the error, not the database server")
    func unreachableProxy() async throws {
        let proxy = try ProxyOptions(settings: ProxySettings(kind: .socks5, host: "127.0.0.1", port: 1), secrets: ConnectionSecrets())
        await #expect(throws: DatabaseError.connection(message: "Couldn’t reach the SOCKS5 proxy 127.0.0.1:1: connection refused.")) {
            _ = try await NetworkTransportFactory().connect(to: HostAddress(host: "db.example.com", port: 27017), options: TransportOptions(connectTimeout: .seconds(5), proxy: proxy))
        }
        let steps = StepLog()
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), endpoint: .hosts([HostAddress(host: "db.example.com")]))
        profile.proxy = ProxySettings(kind: .httpConnect, host: "127.0.0.1", port: 1)
        profile.connectTimeoutMS = 5_000
        await #expect(throws: DatabaseError.connection(message: "Couldn’t reach the HTTP proxy 127.0.0.1:1: connection refused.")) {
            _ = try await MongoClientConnector(appVersion: "1").test(ConnectionRequest(profile: profile, secrets: ConnectionSecrets())) { steps.append($0) }
        }
        #expect(steps.entries.last?.kind == .connecting)
    }
}
