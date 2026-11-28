import Foundation
import Testing
@testable import PuggleDBKit

/// The sample server describes what it's running, and itself, as MongoDB 8.0 does: `$currentOp`, `currentOp`, `killOp`,
/// `replSetGetStatus`, `getCmdLineOpts` and `serverStatus`.
@Suite("Sample server: operations and status")
struct CurrentOpServerTests {
    private static func error(_ reply: BSONDocument) -> String {
        "\(reply["code"]?.exactInteger ?? 0) \(reply["codeName"]?.stringValue ?? "") \(reply["errmsg"]?.stringValue ?? "")"
    }

    private static func currentOp(_ server: InMemoryMongoServer, _ options: String = "{}", then stages: String = "", cursor: String = "{}") async throws -> BSONDocument {
        try await SampleTest.run(server, "{ aggregate: 1, pipeline: [{ $currentOp: \(options) }\(stages)], cursor: \(cursor) }", on: "admin")
    }

    @Test("$currentOp lists the aggregate running it, with 8.0's fields: catches a listing without the operation asking")
    func runningOperation() async throws {
        let server = try SampleTest.server()
        let reply = try await Self.currentOp(server)
        let entries = SampleTest.batch(reply)
        #expect(reply["cursor"]?.documentValue?["ns"] == .string("admin.$cmd.aggregate"))
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(entry.keys == [
            "type", "host", "desc", "connectionId", "client", "active", "currentOpTime", "isFromUserConnection", "threaded", "opid",
            "secs_running", "microsecs_running", "op", "ns", "redacted", "command", "numYields", "locks", "waitingForLock", "lockStats",
            "waitingForFlowControl", "flowControlStats",
        ])
        #expect(entry["type"] == .string("op"))
        #expect(entry["host"] == .string("localhost:27017"))
        #expect(entry["desc"] == .string("conn1"))
        #expect(entry["connectionId"] == .int32(1))
        #expect(entry["client"] == .string("127.0.0.1:52001"))
        #expect(entry["active"] == .bool(true))
        #expect(entry["currentOpTime"] == .string("2026-11-02T12:00:00.000+00:00"))
        #expect(entry["opid"] == .int32(1))
        #expect(entry["secs_running"] == .int64(0))
        #expect(entry["op"] == .string("command"))
        #expect(entry["ns"] == .string("admin.$cmd.aggregate"))
        let command = try #require(entry["command"]?.documentValue)
        #expect(command["aggregate"] == .int32(1))
        #expect(command["$db"] == .string("admin"))
        #expect(command["pipeline"]?.arrayValue?.count == 1)
        // Each command is a new operation.
        #expect(SampleTest.batch(try await Self.currentOp(server)).first?["opid"] == .int32(2))
    }

    @Test("idleConnections lists the other connections idle and a few of the server's threads; idleCursors its open cursors")
    func idleEntries() async throws {
        let server = try SampleTest.server(collections: ["c": (1...5).map { "{ _id: \($0) }" }])
        let second = await server.openConnection()
        let third = await server.openConnection()
        _ = await SampleTest.run(second, ["ping": .int32(1)])
        _ = await SampleTest.run(third, ["find": .string("c"), "batchSize": .int32(2)])
        let entries = SampleTest.batch(try await Self.currentOp(server, "{ idleConnections: true, idleCursors: true }"))
        #expect(entries.map { $0["desc"]?.stringValue ?? $0["type"]?.stringValue ?? "" } == [
            "conn1", "conn3", "conn2", "LogicalSessionCacheReap", "LogicalSessionCacheRefresh", "clientcursormon", "TTLMonitor", "ftdc", "idleCursor",
        ])
        let idle = entries[1]
        #expect(idle.keys == ["type", "host", "desc", "connectionId", "client", "active", "currentOpTime", "isFromUserConnection", "threaded"])
        #expect(idle["active"] == .bool(false))
        #expect(idle["opid"] == nil)
        let thread = entries[6]
        #expect(thread.keys == ["type", "host", "desc", "active", "currentOpTime", "effectiveUsers", "isFromUserConnection"])
        #expect(thread["isFromUserConnection"] == .bool(false))
        let cursor = try #require(entries.last)
        #expect(cursor["ns"] == .string("test.c"))
        #expect(cursor["cursor"]?.documentValue?["cursorId"]?.type == .int64)
        // Without the options, only what's running.
        #expect(SampleTest.batch(try await Self.currentOp(server, "{ allUsers: true }")).count == 1)
    }

    @Test("Later stages work on the entries as on any aggregate: $match, $project, a small batch and getMore")
    func laterStages() async throws {
        let server = try SampleTest.server()
        let reply = try await Self.currentOp(server, "{ idleConnections: true }", then: #", { $match: { active: false, desc: /^L/ } }, { $project: { _id: 0, desc: 1 } }"#,
                                             cursor: "{ batchSize: 1 }")
        #expect(SampleTest.batch(reply) == [["desc": .string("LogicalSessionCacheReap")]])
        let id = try #require(SampleTest.cursorID(reply))
        let more = try await SampleTest.run(server, "{ getMore: NumberLong(\(id)), collection: \"$cmd.aggregate\" }", on: "admin")
        #expect(SampleTest.batch(more) == [["desc": .string("LogicalSessionCacheRefresh")]])
    }

    @Test("Misused, $currentOp fails with 8.0's errors")
    func errors() async throws {
        let server = try SampleTest.server(collections: ["c": ["{ _id: 1 }"]])
        let wrongPlace = "73 InvalidNamespace $currentOp must be run against the 'admin' database with {aggregate: 1}"
        #expect(Self.error(try await SampleTest.run(server, "{ aggregate: 1, pipeline: [{ $currentOp: {} }], cursor: {} }", on: "test")) == wrongPlace)
        #expect(Self.error(try await SampleTest.run(server, #"{ aggregate: "c", pipeline: [{ $currentOp: {} }], cursor: {} }"#, on: "admin")) == wrongPlace)
        #expect(Self.error(try await SampleTest.run(server, #"{ aggregate: "c", pipeline: [{ $match: {} }, { $currentOp: {} }], cursor: {} }"#)) == wrongPlace)
        #expect(Self.error(try await SampleTest.run(server, "{ aggregate: 1, pipeline: [{ $match: {} }, { $currentOp: {} }], cursor: {} }", on: "admin"))
            == "73 InvalidNamespace {aggregate: 1} is not valid for '$match'; a collection is required.")
        #expect(Self.error(try await Self.currentOp(server, then: ", { $currentOp: {} }"))
            == "40602 Location40602 $currentOp is only valid as the first stage in a pipeline")
        #expect(Self.error(try await Self.currentOp(server, then: ", { $facet: { a: [{ $currentOp: {} }] } }"))
            == "40600 Location40600 $currentOp is not allowed to be used within a $facet stage")
        #expect(Self.error(try await Self.currentOp(server, then: ", { $documents: [] }"))
            == "40602 Location40602 $documents is only valid as the first stage in a pipeline")
        #expect(Self.error(try await Self.currentOp(server, "{ bogus: true }")) == "40415 IDLUnknownField BSON field '$currentOp.bogus' is an unknown field.")
        #expect(Self.error(try await Self.currentOp(server, "1")) == "14 TypeMismatch $currentOp options must be specified in an object, but found: int")
        #expect(Self.error(try await Self.currentOp(server, #"{ allUsers: "yes" }"#))
            == "14 TypeMismatch The 'allUsers' parameter of the $currentOp stage must be a boolean value, but found: string")
        #expect(Self.error(try await Self.currentOp(server, "{ idleConnections: 1 }"))
            == "14 TypeMismatch Field 'idleConnections' should be a boolean value, but found: int")
        #expect(Self.error(try await Self.currentOp(server, "{ targetAllNodes: true }"))
            == "9 FailedToParse $currentOp supports targetAllNodes parameter only for sharded clusters")
        #expect(Self.error(try await SampleTest.run(server, "{ aggregate: 1, pipeline: [{ $currentOp: {} }] }", on: "admin"))
            == "9 FailedToParse The 'cursor' option is required, except for aggregate with the explain argument")
        #expect(SampleTest.isOK(try await Self.currentOp(server, "{ localOps: true, truncateOps: false, backtrace: false, idleSessions: false }")))
    }

    @Test("With users, allUsers: false keeps the signed-in user's connections; the server's threads aren't theirs")
    func ownOperations() async throws {
        let server = InMemoryMongoServer(users: [
            SampleUser(username: "ann", password: "pw-ann", database: "admin"), SampleUser(username: "bob", password: "pw-bob", database: "admin"),
        ], configuration: SampleTest.configuration())
        let ann = try await MonitoringTest.signedIn(server, user: "ann", password: "pw-ann")
        _ = try await MonitoringTest.signedIn(server, user: "ann", password: "pw-ann")
        _ = try await MonitoringTest.signedIn(server, user: "bob", password: "pw-bob")
        let own = SampleTest.batch(await SampleTest.run(ann, try SampleTest.document("{ aggregate: 1, pipeline: [{ $currentOp: { idleConnections: true } }], cursor: {} }"), on: "admin"))
        #expect(own.count == 2)
        #expect(own.allSatisfy { $0["effectiveUsers"] == .array([.document(["user": .string("ann"), "db": .string("admin")])]) })
        let everyone = SampleTest.batch(await SampleTest.run(ann, try SampleTest.document("{ aggregate: 1, pipeline: [{ $currentOp: { allUsers: true, idleConnections: true } }], cursor: {} }"), on: "admin"))
        #expect(everyone.count == 3 + 5)
    }

    @Test("currentOp answers in inprog: $all adds idle entries, $ownOps the user's own, other fields filter; only on admin")
    func currentOpCommand() async throws {
        let server = try SampleTest.server()
        let second = await server.openConnection()
        _ = await SampleTest.run(second, ["ping": .int32(1)])
        let plain = try await SampleTest.run(server, "{ currentOp: 1 }", on: "admin")
        let running = plain["inprog"]?.arrayValue?.compactMap(\.documentValue) ?? []
        #expect(running.count == 1)
        #expect(running.first?["command"]?.documentValue?["currentOp"] == .int32(1))
        #expect(running.first?["ns"] == .string("admin.$cmd.aggregate"))
        #expect(try await SampleTest.run(server, "{ currentOp: 1, $all: true }", on: "admin")["inprog"]?.arrayValue?.count == 7)
        let filtered = try await SampleTest.run(server, #"{ currentOp: 1, $all: true, desc: "TTLMonitor" }"#, on: "admin")
        #expect(filtered["inprog"]?.arrayValue?.compactMap { $0.documentValue?["desc"] } == [.string("TTLMonitor")])
        #expect(try await SampleTest.run(server, "{ currentOp: 1, $ownOps: true, active: true }", on: "admin")["inprog"]?.arrayValue?.count == 1)
        #expect(Self.error(try await SampleTest.run(server, "{ currentOp: 1 }")) == "13 Unauthorized currentOp may only be run against the admin database.")
    }

    @Test("killOp accepts an operation ID that fits in 32 bits, on admin, and refuses anything else as 8.0 does")
    func killOp() async throws {
        let server = try SampleTest.server()
        #expect(try await SampleTest.run(server, "{ killOp: 1, op: 12 }", on: "admin") == ["info": .string("attempting to kill op"), "ok": .double(1)])
        #expect(SampleTest.isOK(try await SampleTest.run(server, "{ killOp: 1, op: NumberLong(12) }", on: "admin")))
        #expect(SampleTest.isOK(try await SampleTest.run(server, "{ killOp: 1, op: 12.0 }", on: "admin")))
        #expect(SampleTest.isOK(try await SampleTest.run(server, "{ killOp: 1, op: -3 }", on: "admin")))
        let refusals: [(String, String)] = [
            (#"{ killOp: 1, op: "12" }"#, #"14 TypeMismatch Expected field "op" to have numeric type, but found string"#),
            ("{ killOp: 1, op: true }", #"14 TypeMismatch Expected field "op" to have numeric type, but found bool"#),
            ("{ killOp: 1, op: null }", #"14 TypeMismatch Expected field "op" to have numeric type, but found null"#),
            ("{ killOp: 1, op: 12.5 }", #"2 BadValue Expected field "op" to have a value exactly representable as a 64-bit integer, but found op: 12.5"#),
            ("{ killOp: 1, op: NumberLong(\"9223372036854775807\") }", "26823 Location26823 invalid op : 9223372036854775807. Op ID cannot be represented with 32 bits"),
            ("{ killOp: 1 }", #"4 NoSuchKey Missing expected field "op""#),
        ]
        for (command, expected) in refusals {
            #expect(Self.error(try await SampleTest.run(server, command, on: "admin")) == expected, "\(command)")
        }
        #expect(Self.error(try await SampleTest.run(server, "{ killOp: 1, op: 12 }")) == "13 Unauthorized killOp may only be run against the admin database.")
    }

    @Test("replSetGetStatus is a standalone's refusal; getCmdLineOpts describes how the server started; both only on admin")
    func replicaSetAndOptions() async throws {
        let server = try SampleTest.server()
        #expect(Self.error(try await SampleTest.run(server, "{ replSetGetStatus: 1 }", on: "admin")) == "76 NoReplicationEnabled not running with --replSet")
        #expect(Self.error(try await SampleTest.run(server, "{ replSetGetStatus: 1 }")) == "13 Unauthorized replSetGetStatus may only be run against the admin database.")
        let options = try await SampleTest.run(server, "{ getCmdLineOpts: 1 }", on: "admin")
        #expect(options["argv"] == .array(["mongod", "--storageEngine", "inMemory", "--port", "27017", "--bind_ip", "localhost"].map(BSONValue.string)))
        #expect(options["parsed"] == .document([
            "net": .document(["bindIp": .string("localhost"), "port": .int32(27_017)]), "storage": .document(["engine": .string("inMemory")]),
        ]))
        #expect(Self.error(try await SampleTest.run(server, "{ getCmdLineOpts: 1 }")) == "13 Unauthorized getCmdLineOpts may only be run against the admin database.")
        let secured = InMemoryMongoServer(users: [SampleUser(username: "ann", password: "pw", database: "admin")], configuration: SampleTest.configuration())
        let ann = try await MonitoringTest.signedIn(secured, user: "ann", password: "pw")
        let securedOptions = await SampleTest.run(ann, ["getCmdLineOpts": .int32(1)], on: "admin")
        #expect(securedOptions["argv"]?.arrayValue?.last == .string("--auth"))
        #expect(securedOptions["parsed"]?.documentValue?["security"] == .document(["authorization": .string("enabled")]))
    }

    @Test("serverStatus has 8.0's global lock, network and connection figures, and no WiredTiger section")
    func serverStatus() async throws {
        let server = try SampleTest.server()
        _ = try await SampleTest.run(server, "{ ping: 1 }")
        let status = try await SampleTest.run(server, "{ serverStatus: 1 }", on: "admin")
        let globalLock = try #require(status["globalLock"]?.documentValue)
        #expect(globalLock.keys == ["totalTime", "currentQueue", "activeClients"])
        #expect(globalLock["totalTime"]?.type == .int64)
        #expect(globalLock["currentQueue"] == .document(["total": .int32(0), "readers": .int32(0), "writers": .int32(0)]))
        let network = try #require(status["network"]?.documentValue)
        #expect(network.keys == ["bytesIn", "bytesOut", "physicalBytesIn", "physicalBytesOut", "numSlowDNSOperations", "numSlowSSLOperations", "numRequests"])
        #expect(network["numRequests"] == .int64(2))
        #expect(network["physicalBytesIn"] == network["bytesIn"])
        #expect(status["connections"]?.documentValue?["active"] == .int32(1))
        #expect(status["storageEngine"]?.documentValue?["name"] == .string("inMemory"))
        #expect(status["wiredTiger"] == nil)
        #expect(status.keys.last == "ok")
    }
}

extension MonitoringTest {
    /// A connection to `server` that the client signed in on, for commands sent to it directly after. The server
    /// keeps the sign-in when the client's session is gone.
    static func signedIn(_ server: InMemoryMongoServer, user: String, password: String) async throws -> InMemoryMongoServer.Connection {
        let connection = await server.openConnection()
        let session = try await MongoClientConnector(
            transportFactory: InMemoryTransportFactory(handler: connection), dnsResolver: StaticDNSResolver(), appVersion: "9.9.9"
        ).connect(try connectionRequest(user: user, password: password))
        await session.disconnect()
        return connection
    }

    private static func connectionRequest(user: String, password: String) throws -> ConnectionRequest {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Signed in")
        profile.apply(try ConnectionString.parse("mongodb://\(user)@localhost/?authSource=admin"))
        return ConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password))
    }
}
