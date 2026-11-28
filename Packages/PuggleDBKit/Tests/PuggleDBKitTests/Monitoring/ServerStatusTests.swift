import Foundation
import Testing
@testable import PuggleDBKit

/// Reading `serverStatus` for the Server Status charts, the rates between two readings, and the other descriptions a
/// server gives of itself.
@Suite("Server status")
struct ServerStatusTests {
    private static let arrival = Date(timeIntervalSince1970: 1_800_000_000)

    private static func sample(_ text: String = MonitoringTest.standaloneStatus, change: (inout BSONDocument) -> Void = { _ in }) throws -> ServerStatusSample {
        var document = try MonitoringTest.document(text)
        change(&document)
        return ServerStatusSample(document: document, receivedAt: arrival)
    }

    // MARK: One reading

    @Test("A real 8.0 reply gives every number the charts draw: catches Int64 counters or Int32 gauges read as missing")
    func realReply() throws {
        let sample = try Self.sample()
        #expect(sample.time == BSONDate(iso8601: "2026-11-28T00:06:50.766Z")?.date)
        #expect(sample.host == "db1.example.net")
        #expect(sample.version == "8.0.38")
        #expect(sample.process == "mongod")
        #expect(sample.uptime == 94.492)
        #expect(sample.storageEngine == "wiredTiger")
        #expect(sample.operations == OperationCounts(query: 1, command: 21))
        #expect(sample.currentConnections == 1)
        #expect(sample.availableConnections == 100_299)
        #expect(sample.activeConnections == 1)
        #expect(sample.totalConnectionsCreated == 9)
        #expect(sample.bytesIn == 4_430)
        #expect(sample.bytesOut == 242_198)
        #expect(sample.requests == 20)
        #expect(sample.residentMemoryMB == 196)
        #expect(sample.virtualMemoryMB == 3_657)
        #expect([sample.queuedReaders, sample.queuedWriters, sample.activeReaders, sample.activeWriters] == [0, 0, 0, 0])
        #expect(sample.cacheBytes == 52_290)
        #expect(sample.cacheMaximumBytes == 3_571_449_856)
        #expect(sample.replicaSetName == nil)
        #expect(sample.isWritablePrimary == nil)
        #expect(sample.document["asserts"]?.documentValue?["user"] == .int32(14))
    }

    @Test("A replica set member's reply names its set and says whether it's the primary")
    func replicaSetMember() throws {
        let replication = try MonitoringTest.document(MonitoringTest.primaryReplication)
        let primary = try Self.sample { $0["repl"] = .document(replication) }
        #expect(primary.replicaSetName == "rs0")
        #expect(primary.isWritablePrimary == true)
        var secondaryReplication = replication
        secondaryReplication["isWritablePrimary"] = .bool(false)
        secondaryReplication["secondary"] = .bool(true)
        #expect(try Self.sample { $0["repl"] = .document(secondaryReplication) }.isWritablePrimary == false)
    }

    @Test("A router's reply, without a storage engine, cache, memory or lock figures, leaves those nil: catches zeros drawn for a mongos")
    func routerReply() throws {
        let sample = try Self.sample {
            $0["process"] = .string("mongos")
            for section in ["storageEngine", "wiredTiger", "mem", "globalLock"] { $0[section] = nil }
            $0["connections"] = .document(["current": .int32(3), "available": .int32(838_857), "totalCreated": .int32(12)])
        }
        #expect(sample.process == "mongos")
        #expect(sample.storageEngine == nil)
        #expect(sample.cacheBytes == nil && sample.cacheMaximumBytes == nil)
        #expect(sample.residentMemoryMB == nil && sample.virtualMemoryMB == nil)
        #expect(sample.queuedReaders == nil && sample.activeWriters == nil)
        #expect(sample.activeConnections == nil)
        #expect(sample.currentConnections == 3)
    }

    @Test("Numbers read whatever their BSON type: catches Doubles or Int32s from other versions read as missing")
    func numberTypes() throws {
        let sample = try Self.sample {
            $0["opcounters"] = .document(["insert": .int32(5), "query": .double(7), "update": .int64(9), "delete": .double(2.9)])
            $0["mem"] = .document(["resident": .int64(512), "virtual": .double(2_048)])
            $0["connections"] = .document(["current": .double(4), "available": .int64(10), "totalCreated": .int32(3)])
            $0["uptimeMillis"] = nil
            $0["uptime"] = .double(12.5)
        }
        #expect(sample.operations == OperationCounts(insert: 5, query: 7, update: 9, delete: 2))
        #expect(sample.residentMemoryMB == 512)
        #expect(sample.virtualMemoryMB == 2_048)
        #expect(sample.currentConnections == 4)
        #expect(sample.availableConnections == 10)
        #expect(sample.totalConnectionsCreated == 3)
        #expect(sample.uptime == 12.5)
    }

    @Test("A reply without localTime is dated when it arrived; one without counters counts zero")
    func missingParts() {
        let sample = ServerStatusSample(document: ["ok": .double(1)], receivedAt: Self.arrival)
        #expect(sample.time == Self.arrival)
        #expect(sample.host.isEmpty)
        #expect(sample.uptime == 0)
        #expect(sample.operations == OperationCounts())
        #expect(sample.bytesIn == 0)
    }

    // MARK: Rates

    @Test("Rates are each counter's change per second between the samples' times")
    func rates() throws {
        let earlier = try Self.sample()
        let later = try Self.sample {
            $0["localTime"] = .date(BSONDate(iso8601: "2026-11-28T00:06:52.766Z")!)
            $0["uptimeMillis"] = .int64(96_492)
            $0["opcounters"] = .document([
                "insert": .int64(10), "query": .int64(5), "update": .int64(4), "delete": .int64(2), "getmore": .int64(6), "command": .int64(41),
            ])
            $0["network"] = .document(["bytesIn": .int64(6_430), "bytesOut": .int64(252_198), "numRequests": .int64(60)])
            $0["connections"] = .document(["current": .int32(2), "available": .int32(100_298), "totalCreated": .int32(13)])
        }
        let rates = try #require(ServerStatusRates(from: earlier, to: later))
        #expect(rates.interval == 2)
        #expect(rates.insert == 5)
        #expect(rates.query == 2)
        #expect(rates.update == 2)
        #expect(rates.delete == 1)
        #expect(rates.getmore == 3)
        #expect(rates.command == 10)
        #expect(rates.bytesInPerSecond == 1_000)
        #expect(rates.bytesOutPerSecond == 5_000)
        #expect(rates.requestsPerSecond == 20)
        #expect(rates.connectionsCreatedPerSecond == 2)
    }

    @Test("A restart gives no rates, whether the uptime shrank or a counter went backwards: catches negative spikes after a restart")
    func restart() throws {
        let earlier = try Self.sample()
        let restarted = try Self.sample {
            $0["localTime"] = .date(BSONDate(iso8601: "2026-11-28T00:07:50.766Z")!)
            $0["uptimeMillis"] = .int64(3_000)
        }
        #expect(ServerStatusRates(from: earlier, to: restarted) == nil)
        let countersReset = try Self.sample {
            $0["localTime"] = .date(BSONDate(iso8601: "2026-11-28T00:07:50.766Z")!)
            $0["uptimeMillis"] = .int64(154_492)
            $0["opcounters"] = .document(["command": .int64(3)])
        }
        #expect(ServerStatusRates(from: earlier, to: countersReset) == nil)
    }

    @Test("Samples from different servers give no rates: catches a jump drawn when the window reconnects elsewhere")
    func differentServers() throws {
        let earlier = try Self.sample()
        let other = try Self.sample {
            $0["host"] = .string("db9.example.net")
            $0["localTime"] = .date(BSONDate(iso8601: "2026-11-28T00:07:50.766Z")!)
            $0["uptimeMillis"] = .int64(500_000)
        }
        #expect(ServerStatusRates(from: earlier, to: other) == nil)
    }

    @Test("No time between the samples gives no rates; the same localTime falls back to the uptimes: catches a division by zero")
    func interval() throws {
        let earlier = try Self.sample()
        #expect(ServerStatusRates(from: earlier, to: earlier) == nil)
        let sameTime = try Self.sample {
            $0["uptimeMillis"] = .int64(95_492)
            $0["opcounters"] = .document(["query": .int64(1), "command": .int64(31)])
        }
        let rates = try #require(ServerStatusRates(from: earlier, to: sameTime))
        #expect(rates.interval == 1)
        #expect(rates.command == 10)
        let backwards = try Self.sample {
            $0["localTime"] = .date(BSONDate(iso8601: "2026-11-28T00:06:40.766Z")!)
            $0["uptimeMillis"] = .int64(94_492)
        }
        #expect(ServerStatusRates(from: earlier, to: backwards) == nil)
    }

    // MARK: Through a session

    @Test("The sample server's status reads: the in-memory engine with no cache, and an empty lock queue: catches the charts failing without WiredTiger")
    func sampleServerStatus() async throws {
        let server = try SampleTest.server(collections: ["c": ["{ _id: 1 }"]])
        let session = try await MonitoringTest.session(server)
        let first = try await session.serverStatusSample()
        #expect(first.process == "mongod")
        #expect(first.version == "8.0.4")
        #expect(first.storageEngine == "inMemory")
        #expect(first.cacheBytes == nil && first.cacheMaximumBytes == nil)
        #expect(first.queuedReaders == 0 && first.queuedWriters == 0)
        #expect(first.activeReaders == 0 && first.activeWriters == 0)
        #expect(first.activeConnections == 1)
        #expect(first.residentMemoryMB != nil)
        #expect(first.time == SampleTest.fixedDate)
        _ = try await session.page(of: CollectionNamespace(database: "test", collection: "c"), spec: QuerySpec(), window: PageWindow(skip: 0, limit: 10))
        let second = try await session.serverStatusSample()
        #expect(second.operations.query == first.operations.query + 1)
        #expect(second.requests > first.requests)
        #expect(second.bytesIn > first.bytesIn)
        // The sample server's clock stands still, and so does its uptime: no time passed.
        #expect(ServerStatusRates(from: first, to: second) == nil)
        await session.disconnect()
    }

    @Test("serverStatus, buildInfo, hostInfo and getCmdLineOpts go to admin with the app's comment and a time limit")
    func descriptions() async throws {
        let tap = CommandTap(inner: try SampleTest.server())
        let session = try await MonitoringTest.session(tap)
        #expect(try await session.serverStatus()["host"] == .string("localhost"))
        #expect(try await session.buildInfo()["version"] == .string("8.0.4"))
        #expect(try await session.hostInfo()["system"]?.documentValue?["hostname"] == .string("localhost"))
        let options = try await session.commandLineOptions()
        #expect(options["argv"]?.arrayValue?.first == .string("mongod"))
        #expect(options["parsed"]?.documentValue?["storage"] == .document(["engine": .string("inMemory")]))
        for name in ["serverStatus", "buildInfo", "hostInfo", "getCmdLineOpts"] {
            let sent = try #require(tap.received(name).last, "\(name)")
            #expect(sent["$db"] == .string("admin"), "\(name)")
            #expect(sent["comment"] == .string("PuggleDB"), "\(name)")
            #expect(sent["maxTimeMS"] == .int32(15_000), "\(name)")
        }
        await session.disconnect()
    }

    // MARK: Replica set status

    @Test("A standalone has no replica set status: catches NoReplicationEnabled shown as an error")
    func standaloneReplicaSet() async throws {
        let session = try await MonitoringTest.session(try SampleTest.server())
        #expect(try await session.replicaSetStatus() == nil)
        await session.disconnect()
    }

    @Test("A router isn't asked for replica set status; a member's comes back whole; other refusals throw")
    func replicaSetStatus() async throws {
        let router = ScriptedServer { $0.isMongos = true }
        let routed = try await MonitoringTest.session(router)
        #expect(try await routed.replicaSetStatus() == nil)
        #expect(await router.state.receivedCommands(named: "replSetGetStatus").isEmpty)
        await routed.disconnect()

        let member = ScriptedServer { $0.setName = "rs0" }
        let session = try await MonitoringTest.session(member)
        await member.state.queue(["set": .string("rs0"), "myState": .int32(1), "members": .array([]), "ok": .double(1)], for: "replSetGetStatus")
        #expect(try await session.replicaSetStatus()?["set"] == .string("rs0"))
        await member.state.queue(ScriptedServerState.failure(13, "Unauthorized", "not authorized on admin to execute command { replSetGetStatus: 1 }"), for: "replSetGetStatus")
        let refusal = await #expect(throws: DatabaseError.self) { _ = try await session.replicaSetStatus() }
        #expect(refusal?.serverCode == 13)
        await member.state.queue(ScriptedServerState.failure(94, "NotYetInitialized", "no replset config has been received"), for: "replSetGetStatus")
        let uninitiated = await #expect(throws: DatabaseError.self) { _ = try await session.replicaSetStatus() }
        #expect(uninitiated?.errorDescription == "no replset config has been received (code 94, NotYetInitialized)")
        await session.disconnect()
    }
}
