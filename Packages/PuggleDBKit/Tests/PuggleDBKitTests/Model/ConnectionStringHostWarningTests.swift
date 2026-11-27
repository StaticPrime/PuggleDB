import Testing
@testable import PuggleDBKit

/// The editor's two connection-string hints from Core: the
/// name a new connection starts with, and a warning when a "host" may really be credentials.
@Suite("Connection strings: suggested names and the host-may-be-credentials warning")
struct ConnectionStringHostWarningTests {
    struct NameCase: Sendable, CustomTestStringConvertible {
        var endpoint: Endpoint
        var name: String
        var testDescription: String { name.isEmpty ? "blank host" : name }
    }

    static let nameCases: [NameCase] = [
        NameCase(endpoint: .hosts([HostAddress(host: "localhost")]), name: "localhost:27017"),
        NameCase(endpoint: .hosts([HostAddress(host: "db1.example.net", port: 27018), HostAddress(host: "db2.example.net")]), name: "db1.example.net:27018"),
        NameCase(endpoint: .hosts([HostAddress(host: "::1", port: 27019)]), name: "[::1]:27019"),
        NameCase(endpoint: .srv(hostname: "cluster0.example.net"), name: "cluster0.example.net"),
        NameCase(endpoint: .hosts([HostAddress(host: "")]), name: ""),
        NameCase(endpoint: .hosts([]), name: ""),
        NameCase(endpoint: .srv(hostname: ""), name: ""),
    ]

    // Catches: a new connection named without its port, by a later host, or ":27017" for a blank host.
    @Test("A new connection's suggested name is its first host with the port, or the SRV name; blank when the host is", arguments: nameCases)
    func suggestedName(_ testCase: NameCase) {
        #expect(testCase.endpoint.suggestedConnectionName == testCase.name)
    }

    struct WarningCase: Sendable, CustomTestStringConvertible {
        var string: String
        var warns: Bool
        var testDescription: String { string }
    }

    static let warningCases: [WarningCase] = [
        // The ambiguous shape: `user:password` with the `@host` missing.
        WarningCase(string: "mongodb://admin:12345/db", warns: true),
        WarningCase(string: "mongodb://admin:12345", warns: true),
        // Not that shape.
        WarningCase(string: "mongodb://localhost:27018/db", warns: false),
        WarningCase(string: "mongodb://LOCALHOST:27018", warns: false),
        WarningCase(string: "mongodb://db.example.net:27018", warns: false),
        WarningCase(string: "mongodb://10.0.0.5:27018", warns: false),
        WarningCase(string: "mongodb://[::1]:27018", warns: false),
        WarningCase(string: "mongodb://admin/db", warns: false),
        WarningCase(string: "mongodb://dev@admin:12345/db", warns: false),
        WarningCase(string: "mongodb://admin:12345,db2.example.net:27017", warns: false),
        WarningCase(string: "mongodb+srv://cluster0/db", warns: false),
    ]

    // Catches: a numeric password silently saved as a host and port, or the warning on ordinary hosts.
    @Test("Warns for a single dotless host other than localhost, with a port and no username; never refuses the string",
          arguments: warningCases)
    func hostMayBeCredentials(_ testCase: WarningCase) throws {
        let components = try ConnectionString.parse(testCase.string)
        #expect(components.hostMayBeCredentials == testCase.warns)
    }
}
