import dnssd
import Foundation
import Testing
@testable import PuggleDBKit

/// SRV and TXT handling: wire-format parsing, dnssd's callbacks, and the seed list rules applied
/// to a resolver's answers.
@Suite("DNS seed list resolution")
struct DNSTests {
    /// SRV record data: priority, weight, port, then the target as labels.
    private static func srvData(priority: UInt16 = 0, weight: UInt16 = 0, port: UInt16, target: String) -> [UInt8] {
        var bytes: [UInt8] = []
        for value in [priority, weight, port] { bytes += [UInt8(value >> 8), UInt8(value & 0xFF)] }
        for label in target.split(separator: ".") {
            bytes.append(UInt8(label.utf8.count))
            bytes += Array(label.utf8)
        }
        bytes.append(0)
        return bytes
    }

    @Test("SRV data reads as target, port, priority and weight; truncated or bad labels are refused")
    func srvParsing() throws {
        let record = try DNSRecordParsing.srv(Self.srvData(priority: 1, weight: 5, port: 27018, target: "shard-00.example.net"))
        #expect(record == SRVRecord(target: "shard-00.example.net", port: 27018, priority: 1, weight: 5))
        #expect(throws: DNSRecordParsing.MalformedRecordError.self) { try DNSRecordParsing.srv([0, 0, 0]) }
        var cut = Self.srvData(port: 1, target: "a.example.net")
        cut.removeLast(3)
        #expect(throws: DNSRecordParsing.MalformedRecordError.self) { try DNSRecordParsing.srv(cut) }
        #expect(throws: DNSRecordParsing.MalformedRecordError.self) { try DNSRecordParsing.srv([0, 0, 0, 0, 0, 1, 2, 0xFF, 0xFE, 0]) }
    }

    @Test("A TXT record's strings are joined into one; a length past the end is refused")
    func txtParsing() throws {
        let data: [UInt8] = [11] + Array("authSource=".utf8) + [5] + Array("admin".utf8)
        #expect(try DNSRecordParsing.txt(data) == "authSource=admin")
        #expect(throws: DNSRecordParsing.MalformedRecordError.self) { try DNSRecordParsing.txt([9, 0x61]) }
    }

    @Test("dnssd's CNAME answers are skipped, not read as SRV data, and the answer ends when no more are coming")
    func answersSkipCNAMEs() throws {
        var answers = DNSAnswers(type: UInt16(kDNSServiceType_SRV))
        let more = DNSServiceFlags(kDNSServiceFlagsMoreComing | kDNSServiceFlagsAdd)
        let last = DNSServiceFlags(kDNSServiceFlagsAdd)
        let cname: [UInt8] = [3] + Array("abc".utf8) + [0]
        #expect(answers.receive(flags: last, error: DNSServiceErrorType(kDNSServiceErr_NoError), type: UInt16(kDNSServiceType_CNAME), data: cname) == nil)
        let record = Self.srvData(port: 27017, target: "a.example.net")
        #expect(answers.receive(flags: more, error: DNSServiceErrorType(kDNSServiceErr_NoError), type: UInt16(kDNSServiceType_SRV), data: record) == nil)
        let outcome = answers.receive(flags: last, error: DNSServiceErrorType(kDNSServiceErr_NoError), type: UInt16(kDNSServiceType_SRV), data: record)
        #expect(try outcome?.get() == [record, record])
    }

    @Test("NoSuchRecord means no records, and another dnssd error fails the lookup")
    func answersErrors() throws {
        var none = DNSAnswers(type: UInt16(kDNSServiceType_TXT))
        #expect(try none.receive(flags: 0, error: DNSServiceErrorType(kDNSServiceErr_NoSuchRecord), type: 0, data: nil)?.get() == [])
        var failed = DNSAnswers(type: UInt16(kDNSServiceType_TXT))
        let outcome = failed.receive(flags: 0, error: DNSServiceErrorType(kDNSServiceErr_Timeout), type: 0, data: nil)
        #expect(throws: DNSLookupError.self) { try outcome?.get() }
        #expect(DNSLookupError(code: Int32(kDNSServiceErr_Timeout)).localizedDescription == "the lookup timed out")
    }

    @Test("A seed list resolves to its hosts and TXT options: authSource, replicaSet and loadBalanced")
    func resolution() async throws {
        let resolver = StaticDNSResolver(
            srv: ["_mongodb._tcp.cluster0.example.net": [SRVRecord(target: "a.example.net", port: 27017), SRVRecord(target: "b.example.net", port: 27018)]],
            txt: ["cluster0.example.net": ["authSource=users&replicaSet=rs1"]]
        )
        let resolved = try await SeedListResolution.resolve("cluster0.example.net", with: resolver)
        #expect(resolved.hosts == [HostAddress(host: "a.example.net", port: 27017), HostAddress(host: "b.example.net", port: 27018)])
        #expect(resolved.authSource == "users")
        #expect(resolved.replicaSetName == "rs1")
        #expect(!resolved.isLoadBalanced)
        let balanced = StaticDNSResolver(srv: resolver.srv, txt: ["cluster0.example.net": ["loadBalanced=true"]])
        #expect(try await SeedListResolution.resolve("cluster0.example.net", with: balanced).isLoadBalanced)
    }

    @Test("A host outside the seed's domain, no records, or a forbidden TXT option is a configuration error; a failed lookup is a connection error")
    func resolutionErrors() async throws {
        let spoofed = StaticDNSResolver(srv: ["_mongodb._tcp.cluster0.example.net": [SRVRecord(target: "evil.com", port: 27017)]])
        await #expect(throws: DatabaseError.configuration(message: "The DNS seed list returned evil.com, which isn’t in example.net.")) {
            _ = try await SeedListResolution.resolve("cluster0.example.net", with: spoofed)
        }
        await #expect(throws: DatabaseError.configuration(message: "DNS has no SRV records for _mongodb._tcp.cluster0.example.net.")) {
            _ = try await SeedListResolution.resolve("cluster0.example.net", with: StaticDNSResolver())
        }
        let forbidden = StaticDNSResolver(
            srv: ["_mongodb._tcp.cluster0.example.net": [SRVRecord(target: "a.example.net", port: 27017)]],
            txt: ["cluster0.example.net": ["tls=false"]]
        )
        await #expect(throws: DatabaseError.self) { _ = try await SeedListResolution.resolve("cluster0.example.net", with: forbidden) }
        let failing = StaticDNSResolver(failure: DNSLookupError(code: Int32(kDNSServiceErr_Timeout)))
        await #expect(throws: DatabaseError.connection(message: "Couldn’t look up the SRV records of _mongodb._tcp.cluster0.example.net: the lookup timed out")) {
            _ = try await SeedListResolution.resolve("cluster0.example.net", with: failing)
        }
    }

    @Test("A mongodb+srv profile connects to the SRV hosts with TLS on, and its TXT authSource is where it signs in")
    func srvConnect() async throws {
        let server = ScriptedServer {
            $0.users["alice"] = (password: "secret-1", mechanisms: ["SCRAM-SHA-256"])
        }
        let resolver = StaticDNSResolver(
            srv: ["_mongodb._tcp.cluster0.example.net": [SRVRecord(target: "a.example.net", port: 27017)]],
            txt: ["cluster0.example.net": ["authSource=users"]]
        )
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: resolver, appVersion: "1")
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), endpoint: .srv(hostname: "cluster0.example.net"))
        profile.auth = Authentication(mechanism: .automatic, username: "alice")
        #expect(profile.usesTLS)
        let steps = StepLog()
        _ = try await connector.test(ConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: "secret-1"))) { steps.append($0) }
        let resolved = try #require(steps.entries.first { $0.kind == .resolving && $0.outcome == .succeeded })
        #expect(resolved.detail == "Found 1 server: a.example.net:27017. The TXT record sets authSource=users.")
        let starts = await server.state.receivedCommands(named: "saslStart")
        #expect(starts.first?["$db"] == .string("users"))
    }
}
