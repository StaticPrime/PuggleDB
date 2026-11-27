import Testing
@testable import PuggleDBKit

/// The Initial DNS Seedlist Discovery rules, applied to what `DNSResolver` returns. The
/// domain check is what stops a spoofed SRV answer from sending credentials to another host.
@Suite("DNS seed lists")
struct SeedListTests {
    struct DomainCase: Sendable, CustomTestStringConvertible {
        var seed: String
        var target: String
        var testDescription: String { "\(target) for \(seed)" }
    }

    @Test("SRV records are looked up at _mongodb._tcp.<hostname>: catches querying the bare hostname")
    func srvQueryName() {
        #expect(SeedList.srvQueryName(for: "cluster0.example.net") == "_mongodb._tcp.cluster0.example.net")
    }

    @Test("Targets become hosts in the resolver's order, with their ports: catches every host defaulting to 27017")
    func hostsKeepPortsAndOrder() throws {
        let records = [
            SRVRecord(target: "shard-00-01.example.net", port: 27017),
            SRVRecord(target: "shard-00-00.example.net", port: 27018, priority: 1, weight: 5),
        ]
        #expect(try SeedList.hosts(from: records, seed: "cluster0.example.net") == [
            HostAddress(host: "shard-00-01.example.net", port: 27017),
            HostAddress(host: "shard-00-00.example.net", port: 27018),
        ])
    }

    static let acceptedCases: [DomainCase] = [
        DomainCase(seed: "cluster0.example.net", target: "shard-00.example.net"),
        DomainCase(seed: "cluster0.example.net", target: "a.b.example.net"),
        DomainCase(seed: "localhost", target: "a.localhost"),
        DomainCase(seed: "mongo.local", target: "a.mongo.local"),
    ]

    @Test("Targets in the seed's domain (parent domain for 3+ labels, else the seed) are accepted: catches refusing a valid cluster",
          arguments: acceptedCases)
    func acceptsTargetsInDomain(_ testCase: DomainCase) throws {
        let hosts = try SeedList.hosts(from: [SRVRecord(target: testCase.target, port: 27017)], seed: testCase.seed)
        #expect(hosts == [HostAddress(host: testCase.target, port: 27017)])
    }

    static let rejectedCases: [DomainCase] = [
        DomainCase(seed: "cluster0.example.net", target: "evil.com"),
        DomainCase(seed: "cluster0.example.net", target: "example.net.evil.com"),
        DomainCase(seed: "cluster0.example.net", target: "shard-00.notexample.net"),
        DomainCase(seed: "cluster0.example.net", target: "shard-00.net"),
        DomainCase(seed: "localhost", target: "localhost"),
        DomainCase(seed: "localhost", target: "evil.com"),
        DomainCase(seed: "mongo.local", target: "mongo.local"),
        DomainCase(seed: "mongo.local", target: "other.local"),
    ]

    @Test("A target outside the seed's domain is refused, lookalikes included: catches credentials sent to a spoofed host",
          arguments: rejectedCases)
    func rejectsTargetsOutsideDomain(_ testCase: DomainCase) throws {
        let error = try #require(throws: ConnectionStringError.self) {
            try SeedList.hosts(from: [SRVRecord(target: testCase.target, port: 27017)], seed: testCase.seed)
        }
        guard case .srvHostOutsideDomain(let host, _) = error else {
            Issue.record("Expected srvHostOutsideDomain, got \(error)")
            return
        }
        #expect(host == testCase.target)
    }

    @Test("One bad target fails the whole answer rather than being skipped: catches connecting to a half-spoofed seed list")
    func oneBadTargetFailsAll() {
        let records = [SRVRecord(target: "shard-00.example.net", port: 27017), SRVRecord(target: "evil.com", port: 27017)]
        #expect(throws: ConnectionStringError.srvHostOutsideDomain(host: "evil.com", domain: "example.net")) {
            try SeedList.hosts(from: records, seed: "cluster0.example.net")
        }
    }

    @Test("DNS names compare without case and without the root's trailing dot: catches refusing a valid answer")
    func normalizesNames() throws {
        let hosts = try SeedList.hosts(from: [SRVRecord(target: "SHARD-00.Example.NET.", port: 27017)], seed: "Cluster0.EXAMPLE.net.")
        #expect(hosts == [HostAddress(host: "shard-00.example.net", port: 27017)])
    }

    @Test("An empty answer is an error naming the query: catches connecting to no hosts")
    func noRecords() {
        #expect(throws: ConnectionStringError.noSRVRecords("_mongodb._tcp.cluster0.example.net")) {
            try SeedList.hosts(from: [], seed: "cluster0.example.net")
        }
    }

    // MARK: TXT records

    @Test("No TXT record means no options; one record's options come back decoded and in order: catches a dropped replicaSet")
    func txtOptions() throws {
        #expect(try SeedList.options(fromTXT: []).isEmpty)
        #expect(try SeedList.options(fromTXT: ["authSource=my%3Ddb&replicaSet=rs0&loadBalanced=false"]) == [
            ConnectionOption(key: "authSource", value: "my=db"),
            ConnectionOption(key: "replicaSet", value: "rs0"),
            ConnectionOption(key: "loadBalanced", value: "false"),
        ])
        #expect(try SeedList.options(fromTXT: ["AUTHSOURCE=admin"]) == [ConnectionOption(key: "AUTHSOURCE", value: "admin")])
    }

    @Test("More than one TXT record is refused: catches picking one of them at random")
    func multipleTXTRecords() {
        #expect(throws: ConnectionStringError.multipleTXTRecords) {
            try SeedList.options(fromTXT: ["authSource=admin", "replicaSet=rs0"])
        }
    }

    @Test("A TXT record may only set authSource, replicaSet and loadBalanced: catches DNS turning TLS off or adding credentials",
          arguments: [
              ("ssl=false", "ssl"), ("tls=false", "tls"), ("authMechanism=PLAIN", "authMechanism"),
              ("replicaSet=rs0&tlsInsecure=true", "tlsInsecure"),
          ])
    func unsupportedTXTOption(_ record: String, _ key: String) {
        #expect(throws: ConnectionStringError.unsupportedTXTOption(key)) { try SeedList.options(fromTXT: [record]) }
    }

    @Test("A TXT option without a value is refused: catches reading a truncated record")
    func incompleteTXTOption() {
        #expect(throws: ConnectionStringError.incompleteOption("authSource")) { try SeedList.options(fromTXT: ["authSource"]) }
    }

    @Test("The TXT record's authSource is its last one, found without regard to case: catches authenticating against admin")
    func txtAuthSource() {
        let options = [
            ConnectionOption(key: "authSource", value: "first"),
            ConnectionOption(key: "replicaSet", value: "rs0"),
            ConnectionOption(key: "AuthSource", value: "last"),
        ]
        #expect(SeedList.authSource(in: options) == "last")
        #expect(SeedList.authSource(in: [ConnectionOption(key: "replicaSet", value: "rs0")]) == nil)
    }
}
