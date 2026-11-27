import Testing
@testable import PuggleDBKit

private func address(_ text: String) -> ServerAddress {
    ServerAddress(hostPort: text) ?? ServerAddress(host: text, port: 27017)
}

private func member(
    _ name: String,
    primary: Bool = false,
    secondary: Bool = false,
    setName: String? = "rs0",
    hosts: [String] = [],
    passives: [String] = [],
    arbiters: [String] = [],
    me: String? = nil,
    hidden: Bool = false,
    rtt: Int = 1,
    extra: BSONDocument = [:]
) -> ServerDescription {
    var hello: BSONDocument = ["isWritablePrimary": .bool(primary), "secondary": .bool(secondary), "maxWireVersion": .int32(21), "ok": .double(1)]
    if let setName {
        hello["setName"] = .string(setName)
        hello["hosts"] = .array(hosts.map(BSONValue.string))
        if !passives.isEmpty { hello["passives"] = .array(passives.map(BSONValue.string)) }
        if !arbiters.isEmpty { hello["arbiters"] = .array(arbiters.map(BSONValue.string)) }
        hello["me"] = .string(me ?? name)
    }
    if hidden { hello["hidden"] = .bool(true) }
    for element in extra { hello[element.key] = element.value }
    return ServerDescription(address: address(name), hello: hello, roundTripTime: .milliseconds(rtt))
}

/// What a `hello` says a server is, and which server an operation picks.
@Suite("Topology and server selection")
struct TopologyTests {
    @Test("hello replies read as the right server types, the legacy ismaster field included")
    func serverTypes() {
        func type(_ hello: BSONDocument) -> ServerType { ServerDescription(address: address("a:1"), hello: hello, roundTripTime: .zero).type }
        #expect(type(["isWritablePrimary": .bool(true)]) == .standalone)
        #expect(type(["ismaster": .bool(true), "msg": .string("isdbgrid")]) == .mongos)
        #expect(type(["ismaster": .bool(true), "setName": .string("rs0")]) == .rsPrimary)
        #expect(type(["isWritablePrimary": .bool(false), "secondary": .bool(true), "setName": .string("rs0")]) == .rsSecondary)
        #expect(type(["secondary": .bool(true), "hidden": .bool(true), "setName": .string("rs0")]) == .rsOther)
        #expect(type(["arbiterOnly": .bool(true), "setName": .string("rs0")]) == .rsArbiter)
        #expect(type(["setName": .string("rs0")]) == .rsOther)
        #expect(type(["isreplicaset": .bool(true)]) == .rsGhost)
        #expect(type(["isWritablePrimary": .bool(true), "serviceId": .objectId(ObjectId(head: 1, tail: 2))]) == .loadBalancer)
    }

    @Test("hello's limits, members and SASL mechanisms are read, with MongoDB's defaults for missing limits")
    func limitsAndMembers() {
        let server = member("a:1", primary: true, hosts: ["A:1", "b:2"], passives: ["c:3"], arbiters: ["d:4"], extra: [
            "maxBsonObjectSize": .int32(1_000), "maxWriteBatchSize": .int32(10), "saslSupportedMechs": .array([.string("SCRAM-SHA-1")]),
        ])
        #expect(server.limits == WireLimits(maxBSONObjectSize: 1_000, maxMessageSize: 48_000_000, maxWriteBatchSize: 10))
        #expect(server.hosts == [address("a:1"), address("b:2")], "host names compare in lowercase")
        #expect(server.dataMembers == [address("a:1"), address("b:2"), address("c:3")])
        #expect(server.allMembers.last == address("d:4"))
        #expect(server.saslSupportedMechanisms == ["SCRAM-SHA-1"])
        #expect(ServerDescription(address: address("x:1"), hello: [:], roundTripTime: .zero).limits == .standard)
    }

    @Test("Reads follow the read preference; writes and commands always want the primary")
    func replicaSetSelection() throws {
        let primary = member("p:1", primary: true, rtt: 30)
        let near = member("s1:1", secondary: true, rtt: 2)
        let far = member("s2:1", secondary: true, rtt: 100)
        let topology = Topology(kind: .replicaSet, setName: "rs0", servers: [primary.address: primary, near.address: near, far.address: far], members: [])
        let first: ([ServerDescription]) -> ServerDescription? = { $0.first }
        #expect(topology.select(.read(.primary), pick: first)?.server.address == primary.address)
        #expect(topology.select(.write, pick: first)?.server.address == primary.address)
        #expect(topology.select(.command, pick: first)?.server.address == primary.address)
        #expect(topology.select(.read(.primaryPreferred), pick: first)?.server.address == primary.address)
        #expect(topology.select(.read(.secondary), pick: first)?.server.address == near.address)
        #expect(topology.select(.read(.secondaryPreferred), pick: first)?.server.address == near.address)
        #expect(topology.select(.read(.nearest), pick: first)?.server.address == near.address)
        // Within 15 ms of the fastest: the primary at 30 ms isn't, so nearest picks only s1.
        #expect(Topology.nearest([primary, near, far]).map(\.address) == [near.address])
        let close = member("s3:1", secondary: true, rtt: 16)
        #expect(Topology.nearest([near, close, far]).map(\.address) == [near.address, close.address])
    }

    @Test("Without a primary: primary reads and writes find none; preferred modes fall back")
    func noPrimary() {
        let secondary = member("s:1", secondary: true)
        let topology = Topology(kind: .replicaSet, setName: "rs0", servers: [secondary.address: secondary], members: [secondary.address])
        #expect(topology.select(.read(.primary)) == nil)
        #expect(topology.select(.write) == nil)
        #expect(topology.select(.read(.primaryPreferred))?.server.address == secondary.address)
        #expect(topology.unavailableReason(for: .write).contains("has no primary right now"))
        let primaryOnly = Topology(kind: .replicaSet, setName: "rs0", servers: [address("p:1"): member("p:1", primary: true)], members: [])
        #expect(primaryOnly.select(.read(.secondary)) == nil)
        #expect(primaryOnly.select(.read(.secondaryPreferred))?.server.type == .rsPrimary)
        #expect(primaryOnly.unavailableReason(for: .read(.secondary)).contains("has no secondary"))
    }

    @Test("$readPreference: sent for a non-primary mode, never for writes; a direct connection to a secondary sends primaryPreferred")
    func readPreferenceDocuments() {
        let primary = member("p:1", primary: true)
        let secondary = member("s:1", secondary: true)
        let set = Topology(kind: .replicaSet, setName: "rs0", servers: [primary.address: primary, secondary.address: secondary], members: [])
        #expect(set.select(.read(.primary))?.readPreference == nil)
        #expect(set.select(.read(.secondary))?.readPreference == ["mode": .string("secondary")])
        #expect(set.select(.read(.primaryPreferred))?.readPreference == ["mode": .string("primaryPreferred")])
        #expect(set.select(.write)?.readPreference == nil)

        let router = member("m:1", setName: nil, extra: ["msg": .string("isdbgrid")])
        let sharded = Topology(kind: .sharded, setName: nil, servers: [router.address: router], members: [router.address])
        #expect(sharded.select(.read(.nearest))?.readPreference == ["mode": .string("nearest")])
        #expect(sharded.select(.read(.primary))?.readPreference == nil)
        #expect(sharded.select(.write)?.server.address == router.address)

        let direct = Topology(kind: .single, setName: "rs0", servers: [secondary.address: secondary], members: [secondary.address])
        #expect(direct.select(.read(.primary))?.readPreference == ["mode": .string("primaryPreferred")])
        #expect(direct.select(.command)?.readPreference == ["mode": .string("primaryPreferred")])
        #expect(direct.select(.write)?.readPreference == nil)
        let standalone = member("x:1", primary: true, setName: nil)
        let single = Topology(kind: .single, setName: nil, servers: [standalone.address: standalone], members: [standalone.address])
        #expect(single.select(.read(.secondary))?.readPreference == nil)
    }

    @Test("The summary names the topology, set, members and primary as host:port")
    func summary() {
        let primary = member("p:1", primary: true, hosts: ["p:1", "s:2"])
        let topology = Topology(kind: .replicaSet, setName: "rs0", servers: [primary.address: primary], members: [address("p:1"), address("s:2")])
        let summary = topology.summary(version: "8.0.4", selected: primary)
        #expect(summary == ServerSummary(version: "8.0.4", topology: .replicaSet, replicaSetName: "rs0", hosts: ["p:1", "s:2"], primary: "p:1", maxWireVersion: 21))
        let ipv6 = ServerAddress(host: "::1", port: 27017)
        #expect(ipv6.description == "[::1]:27017")
    }
}

/// Discovery's rules, fed answers directly.
@Suite("Discovery")
struct DiscoveryTests {
    @Test("A replica set is followed from one seed to the members it lists, and the primary's list is the truth")
    func followsMembers() throws {
        var discovery = Discovery(mode: .discover, seeds: [address("a:1")], requiredSetName: nil)
        #expect(discovery.nextRound() == [address("a:1")])
        discovery.absorb(member("a:1", secondary: true, hosts: ["a:1", "b:1", "c:1"]), tlsVersion: "TLS 1.3")
        #expect(discovery.nextRound() == [address("b:1"), address("c:1")])
        discovery.absorb(member("b:1", primary: true, hosts: ["a:1", "b:1"], arbiters: ["d:1"]), tlsVersion: nil)
        discovery.absorb(member("c:1", secondary: true, hosts: ["a:1", "b:1", "c:1"]), tlsVersion: nil)
        #expect(!discovery.hasPending)
        let topology = try discovery.topology()
        #expect(topology.kind == .replicaSet)
        #expect(topology.setName == "rs0")
        #expect(topology.members == [address("a:1"), address("b:1"), address("d:1")])
        #expect(Set(topology.servers.keys) == [address("a:1"), address("b:1")], "c isn't in the primary's list")
        #expect(discovery.firstAnswered == address("a:1"))
        #expect(discovery.firstTLSVersion == "TLS 1.3")
        #expect(discovery.authenticationTarget?.address == address("b:1"))
    }

    @Test("A member reached under another name is used under the name the set gives it")
    func alias() throws {
        var discovery = Discovery(mode: .discover, seeds: [address("localhost:27993")], requiredSetName: "rs0")
        _ = discovery.nextRound()
        discovery.absorb(member("localhost:27993", primary: true, hosts: ["127.0.0.1:27993"], me: "127.0.0.1:27993"), tlsVersion: nil)
        #expect(discovery.nextRound() == [address("127.0.0.1:27993")])
        discovery.absorb(member("127.0.0.1:27993", primary: true, hosts: ["127.0.0.1:27993"]), tlsVersion: nil)
        let topology = try discovery.topology()
        #expect(Array(topology.servers.keys) == [address("127.0.0.1:27993")])
    }

    @Test("When the set's own names can't be reached, the error says so and suggests a direct connection")
    func unreachableMemberNames() {
        var discovery = Discovery(mode: .discover, seeds: [address("127.0.0.1:27993")], requiredSetName: "rs0")
        _ = discovery.nextRound()
        discovery.absorb(member("127.0.0.1:27993", primary: true, hosts: ["a1b2c3:27017"], me: "a1b2c3:27017"), tlsVersion: nil)
        _ = discovery.nextRound()
        discovery.absorb(address("a1b2c3:27017"), failure: .connection(message: "Couldn’t find a1b2c3: DNS has no address for it."))
        #expect {
            try discovery.topology()
        } throws: { error in
            let text = (error as? DatabaseError)?.errorDescription ?? ""
            return text.contains("the replica set calls it a1b2c3:27017") && text.contains("directConnection=true")
        }
    }

    @Test("Members of another set are left out, and naming the wrong set is an error that names the right one")
    func setNames() {
        var discovery = Discovery(mode: .discover, seeds: [address("a:1")], requiredSetName: "rs1")
        _ = discovery.nextRound()
        discovery.absorb(member("a:1", primary: true, hosts: ["a:1"]), tlsVersion: nil)
        #expect(throws: DatabaseError.self) { try discovery.topology() }
        #expect(discovery.excluded[address("a:1")] == "it belongs to replica set rs0, not rs1")
    }

    @Test("Routers make a sharded cluster; standalones among several seeds are refused; one standalone seed is used alone")
    func otherKinds() throws {
        var sharded = Discovery(mode: .discover, seeds: [address("m1:1"), address("m2:1")], requiredSetName: nil)
        _ = sharded.nextRound()
        sharded.absorb(member("m1:1", setName: nil, extra: ["msg": .string("isdbgrid")]), tlsVersion: nil)
        sharded.absorb(member("m2:1", setName: nil, extra: ["msg": .string("isdbgrid")]), tlsVersion: nil)
        let routers = try sharded.topology()
        #expect(routers.kind == .sharded)
        #expect(routers.members == [address("m1:1"), address("m2:1")])

        var two = Discovery(mode: .discover, seeds: [address("a:1"), address("b:1")], requiredSetName: nil)
        _ = two.nextRound()
        two.absorb(member("a:1", primary: true, setName: nil), tlsVersion: nil)
        two.absorb(address("b:1"), failure: .connection(message: "refused"))
        #expect(throws: DatabaseError.self) { try two.topology() }

        var one = Discovery(mode: .discover, seeds: [address("a:1")], requiredSetName: nil)
        _ = one.nextRound()
        one.absorb(member("a:1", primary: true, setName: nil), tlsVersion: nil)
        #expect(try one.topology().kind == .single)
    }

    @Test("Of two primaries, the one with the newer election wins: catches writes sent to a stale primary")
    func stalePrimary() throws {
        var discovery = Discovery(mode: .discover, seeds: [address("a:1"), address("b:1")], requiredSetName: "rs0")
        _ = discovery.nextRound()
        discovery.absorb(member("a:1", primary: true, hosts: ["a:1", "b:1"], extra: ["electionId": .objectId(ObjectId(head: 0x7FFF_FFFF_0000_0001, tail: 0))]), tlsVersion: nil)
        discovery.absorb(member("b:1", primary: true, hosts: ["a:1", "b:1"], extra: ["electionId": .objectId(ObjectId(head: 0x7FFF_FFFF_0000_0002, tail: 0))]), tlsVersion: nil)
        #expect(try discovery.topology().primary?.address == address("b:1"))
    }

    @Test("When no seed answers, one seed's error stands alone, several are combined, and a certificate problem comes first")
    func failures() {
        let refused = DatabaseError.connection(message: "Couldn’t reach a:1: connection refused.")
        #expect(Discovery.combined([address("a:1"): refused], seeds: [address("a:1")]) == refused)
        let combined = Discovery.combined([address("a:1"): refused, address("b:1"): .connection(message: "Couldn’t reach b:1: timed out.")], seeds: [address("a:1"), address("b:1")])
        #expect(combined.errorDescription == "Couldn’t reach any of the 2 servers. Couldn’t reach a:1: connection refused. Couldn’t reach b:1: timed out.")
        let untrusted = DatabaseError.configuration(message: "The server’s certificate isn’t trusted: it has expired.")
        #expect(Discovery.combined([address("a:1"): refused, address("b:1"): untrusted], seeds: [address("a:1"), address("b:1")]) == untrusted)
    }

    @Test("A direct connection uses its one server whatever it is, but refuses a replica set name it doesn't have")
    func singleMode() throws {
        var discovery = Discovery(mode: .single, seeds: [address("s:1")], requiredSetName: nil)
        _ = discovery.nextRound()
        discovery.absorb(member("s:1", secondary: true, hosts: ["p:1", "s:1"]), tlsVersion: nil)
        #expect(!discovery.hasPending, "a direct connection doesn't follow members")
        #expect(try discovery.topology().kind == .single)
        var named = Discovery(mode: .single, seeds: [address("s:1")], requiredSetName: "other")
        _ = named.nextRound()
        named.absorb(member("s:1", secondary: true, hosts: ["s:1"]), tlsVersion: nil)
        #expect(throws: DatabaseError.self) { try named.topology() }
    }
}
