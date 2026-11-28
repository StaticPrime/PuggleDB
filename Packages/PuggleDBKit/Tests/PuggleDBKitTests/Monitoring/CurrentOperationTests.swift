import Foundation
import Testing
@testable import PuggleDBKit

/// The Current Operations list: reading `$currentOp` entries, the request its filter makes, putting a listing in order,
/// falling back to the user's own operations, and killing one.
@Suite("Current operations")
struct CurrentOperationTests {
    private static func operation(_ text: String) throws -> CurrentOperation {
        try #require(CurrentOperation(document: try MonitoringTest.document(text)))
    }

    // MARK: Reading entries

    @Test("A running query reads with its opid, client, user, command, plan and running time")
    func runningQuery() throws {
        let query = try Self.operation(MonitoringTest.slowQuery)
        #expect(query.opid == .int32(35_841))
        #expect(query.id == "35841")
        #expect(query.type == "op")
        #expect(query.operation == "query")
        #expect(query.namespace == "shop.one")
        #expect(query.isActive)
        #expect(query.secondsRunning == 8)
        #expect(query.microsecondsRunning == 8_418_688)
        #expect(query.client == "127.0.0.1:41378")
        #expect(query.appName == "Orders")
        #expect(query.description == "conn20")
        #expect(query.connectionID == 20)
        #expect(query.host == "db1.example.net:27017")
        #expect(query.shard == nil)
        #expect(query.users == ["ann@shop"])
        #expect(query.command?.keys.first == "find")
        #expect(query.planSummary == "COLLSCAN")
        #expect(query.waitingForLock == false)
        #expect(query.numYields == 0)
        #expect(!query.isSystem)
    }

    @Test("An idle connection is an op that isn't active, with no opid, known by its description")
    func idleConnection() throws {
        let idle = try Self.operation(MonitoringTest.idleConnection)
        #expect(idle.opid == nil)
        #expect(idle.id == "conn28")
        #expect(idle.type == "op")
        #expect(!idle.isActive)
        #expect(idle.operation == "none")
        #expect(idle.command == nil)
        #expect(idle.secondsRunning == nil)
        #expect(!idle.isSystem)
    }

    @Test("The server's own threads are system work; idle cursors and sessions aren't: catches a client's open cursor hidden as the server's")
    func systemWork() throws {
        let checkpointer = try Self.operation(MonitoringTest.checkpointer)
        #expect(checkpointer.isSystem)
        #expect(checkpointer.isActive)
        #expect(checkpointer.id == "4097")
        #expect(checkpointer.namespace == nil)
        #expect(checkpointer.command == nil)
        let ttl = try Self.operation(MonitoringTest.ttlMonitor)
        #expect(ttl.isSystem)
        #expect(ttl.id == "TTLMonitor")
        #expect(ttl.users == ["__system@local"])
        let cursor = try Self.operation(MonitoringTest.idleCursor)
        #expect(!cursor.isSystem)
        let session = try Self.operation(#"{ type: "idleSession", host: "db1.example.net:27017", lsid: { id: UUID("5ae26b54-ceef-41da-9ce8-31874e4d1065") } }"#)
        #expect(!session.isSystem)
        #expect(session.id == "session 5ae26b54-ceef-41da-9ce8-31874e4d1065")
        // Without isFromUserConnection, as from older servers: no client and no connection is the server's.
        #expect(try Self.operation(#"{ desc: "ReplBatcher", active: true, opid: 12 }"#).isSystem)
        #expect(try !Self.operation(#"{ desc: "conn3", active: true, opid: 13, client: "10.0.0.2:5000" }"#).isSystem)
    }

    @Test("An idle cursor shows the command that opened it, and its ID: catches an idle cursor without a command")
    func idleCursor() throws {
        let cursor = try Self.operation(MonitoringTest.idleCursor)
        #expect(cursor.type == "idleCursor")
        #expect(cursor.id == "cursor 4241657957863859533")
        #expect(cursor.operation == "none")
        #expect(!cursor.isActive)
        #expect(cursor.namespace == "shop.big")
        #expect(cursor.command?["find"] == .string("big"))
        #expect(cursor.planSummary == "COLLSCAN")
    }

    @Test("A getMore shows the command that opened its cursor: catches getMore shown instead of the query")
    func getMore() throws {
        let getMore = try Self.operation(#"""
            { type: "op", opid: 77, active: true, op: "getmore", ns: "shop.big", client: "10.0.0.2:5000",
              command: { getMore: NumberLong(4241657957863859533), collection: "big", $db: "shop" },
              cursor: { cursorId: NumberLong(4241657957863859533), originatingCommand: { find: "big", filter: { n: { $gte: 0 } } } } }
            """#)
        #expect(getMore.command == ["find": .string("big"), "filter": .document(["n": .document(["$gte": .int32(0)])])])
        let older = try Self.operation(#"""
            { opid: 78, active: true, op: "getmore", client: "10.0.0.2:5000", command: { getMore: NumberLong(5), collection: "big" },
              originatingCommand: { aggregate: "big", pipeline: [] } }
            """#)
        #expect(older.command?.keys.first == "aggregate")
    }

    @Test("A router's entry carries its shard, a shard:opid ID and client_s")
    func routerEntry() throws {
        let entry = try Self.operation(#"""
            { shard: "shard01", type: "op", host: "s1.example.net:27018", desc: "conn12", active: true, opid: "shard01:2201",
              secs_running: NumberLong(3), op: "update", ns: "shop.orders", client_s: "10.0.0.5:51000" }
            """#)
        #expect(entry.opid == .string("shard01:2201"))
        #expect(entry.id == "shard01:2201")
        #expect(entry.shard == "shard01")
        #expect(entry.client == "10.0.0.5:51000")
        #expect(!entry.isSystem)
        let idle = try Self.operation(#"{ shard: "shard02", type: "op", desc: "conn12", active: false, client_s: "10.0.0.5:51001" }"#)
        #expect(idle.id == "shard02 conn12")
    }

    @Test("A document that describes no operation isn't one")
    func notAnOperation() {
        #expect(CurrentOperation(document: [:]) == nil)
        #expect(CurrentOperation(document: ["ok": .double(1)]) == nil)
    }

    // MARK: A listing

    @Test("A listing numbers repeated IDs and puts the longest-running first, idle entries after: catches duplicate IDs breaking the table")
    func listingOrder() throws {
        let entries = try MonitoringTest.listing().compactMap(CurrentOperation.init(document:))
        let listed = CurrentOperationListing.listed(entries)
        #expect(Set(listed.map(\.id)).count == listed.count)
        #expect(listed.map(\.id) == ["35841", "45058", "conn28", "js", "js (2)", "4097", "TTLMonitor", "cursor 4241657957863859533"])
    }

    // MARK: The request

    @Test("$currentOp gets the filter's choices and $match its conditions: catches idle entries asked for but never shown")
    func request() {
        let filter = CurrentOperationFilter(includesIdle: true, includesSystem: false, minimumSeconds: 5, operations: ["update", "query"], namespace: "shop")
        let command = MonitoringCommands.currentOperations(filter, allUsers: true)
        #expect(command.keys == ["aggregate", "pipeline", "cursor", "maxTimeMS", "comment"])
        #expect(command["aggregate"] == .int32(1))
        #expect(command["comment"] == .string("PuggleDB current operations"))
        let stages = command["pipeline"]?.arrayValue?.compactMap(\.documentValue) ?? []
        #expect(stages.first == ["$currentOp": .document([
            "allUsers": .bool(true), "idleConnections": .bool(true), "idleSessions": .bool(true), "idleCursors": .bool(true),
        ])])
        let match = stages.last?["$match"]?.documentValue ?? [:]
        #expect(match.keys == ["command.comment", "secs_running", "op", "ns", "isFromUserConnection", "$or"])
        #expect(match["secs_running"] == .document(["$gte": .int32(5)]))
        #expect(match["op"] == .document(["$in": .array([.string("query"), .string("update")])]))
        #expect(match["ns"] == .document(["$regex": .string("^shop\\.")]))
        let plain = MonitoringCommands.currentOperationsPipeline(CurrentOperationFilter(), allUsers: false)
        #expect(plain.first?["$currentOp"]?.documentValue?["allUsers"] == .bool(false))
        #expect(plain.first?["$currentOp"]?.documentValue?["idleConnections"] == .bool(false))
        #expect(plain.last == ["$match": .document(["command.comment": .document(["$ne": .string("PuggleDB current operations")])])])
    }

    /// The descriptions of the entries of the real listing that a filter's `$match` keeps, as a server runs it.
    private static func kept(_ filter: CurrentOperationFilter) throws -> [String] {
        let pipeline = try AggregationPipeline([["$match": .document(MonitoringCommands.currentOperationsMatch(filter))]])
        return try pipeline.run(try MonitoringTest.listing()).map { document in
            document["desc"]?.stringValue ?? document["type"]?.stringValue ?? "?"
        }
    }

    @Test("Each filter's $match keeps the entries it should from a real listing: catches a filter that drops the wrong entries")
    func matching() throws {
        let everything = ["conn28", "conn20", "js", "js", "Checkpointer", "TTLMonitor", "idleCursor"]
        #expect(try Self.kept(CurrentOperationFilter()) == everything)
        #expect(try Self.kept(CurrentOperationFilter(includesSystem: false)) == ["conn28", "conn20", "idleCursor"])
        #expect(try Self.kept(CurrentOperationFilter(minimumSeconds: 5)) == ["conn20"])
        #expect(try Self.kept(CurrentOperationFilter(minimumSeconds: 0)) == everything)
        #expect(try Self.kept(CurrentOperationFilter(operations: ["query", "none"])) == ["conn20", "Checkpointer"])
        #expect(try Self.kept(CurrentOperationFilter(namespace: "shop")) == ["conn20", "idleCursor"])
        #expect(try Self.kept(CurrentOperationFilter(namespace: "shop.big")) == ["idleCursor"])
        #expect(try Self.kept(CurrentOperationFilter(namespace: "sho")) == [])
        #expect(try Self.kept(CurrentOperationFilter(namespace: " ")) == everything)
    }

    // MARK: Through a session

    @Test("The sample server's listing leaves out the listing itself; with idle entries, the other connections, its threads and cursors")
    func sampleServerListing() async throws {
        let server = try SampleTest.server(collections: ["c": (1...5).map { "{ _id: \($0) }" }])
        let other = await server.openConnection()
        _ = await SampleTest.run(other, ["find": .string("c"), "batchSize": .int32(2)])
        let session = try await MonitoringTest.session(server)
        #expect(try await session.currentOperations(CurrentOperationFilter()).isEmpty)

        let idle = try await session.currentOperations(CurrentOperationFilter(includesIdle: true))
        #expect(idle.map(\.id) == ["conn2", "LogicalSessionCacheReap", "LogicalSessionCacheRefresh", "clientcursormon", "TTLMonitor", "ftdc", idle.last?.id ?? ""])
        #expect(idle.first?.client == "127.0.0.1:52002")
        #expect(idle.last?.type == "idleCursor")
        #expect(idle.last?.namespace == "test.c")

        let clients = try await session.currentOperations(CurrentOperationFilter(includesIdle: true, includesSystem: false))
        #expect(clients.map(\.type) == ["op", "idleCursor"])
        #expect(try await session.currentOperations(CurrentOperationFilter(includesIdle: true, namespace: "test.c")).map(\.type) == ["idleCursor"])
        #expect(try await session.currentOperations(CurrentOperationFilter(includesIdle: true, namespace: "other")).isEmpty)
        let report = try await session.currentOperationsReport(CurrentOperationFilter(ownOnly: true))
        #expect(report.onlyOwn)
        await session.disconnect()
    }

    @Test("A user who may only see their own operations gets those, and says so: catches Unauthorized shown instead of a list")
    func ownOperationsFallback() async throws {
        let server = ScriptedServer()
        await server.state.setDocuments([["type": .string("op"), "desc": .string("conn5"), "opid": .int32(5), "active": .bool(true), "client": .string("10.0.0.2:1")]], in: "admin.")
        await server.state.queue(ScriptedServerState.failure(13, "Unauthorized", "not authorized on admin to execute command { aggregate: 1 }"), for: "aggregate")
        let session = try await MonitoringTest.session(server)
        let report = try await session.currentOperationsReport(CurrentOperationFilter())
        #expect(report.onlyOwn)
        #expect(report.operations.map(\.id) == ["5"])
        let sent = await server.state.receivedCommands(named: "aggregate")
        let allUsers = sent.map { $0["pipeline"]?.arrayValue?.first?.documentValue?["$currentOp"]?.documentValue?["allUsers"] }
        #expect(allUsers == [.bool(true), .bool(false)])
        #expect(sent.allSatisfy { $0["$db"] == .string("admin") })

        // Asked for the user's own already, a refusal is the answer.
        await server.state.queue(ScriptedServerState.failure(13, "Unauthorized", "not authorized"), for: "aggregate")
        await #expect(throws: DatabaseError.self) { _ = try await session.currentOperations(CurrentOperationFilter(ownOnly: true)) }
        let unrestricted = try await session.currentOperationsReport(CurrentOperationFilter())
        #expect(!unrestricted.onlyOwn)
        await session.disconnect()
    }

    @Test("A listing too long for one batch is read to its end with getMore: catches operations cut off at 101")
    func longListing() async throws {
        let server = ScriptedServer { $0.maxBatchSize = 100 }
        let entries: [BSONDocument] = (1...250).map { ["type": .string("op"), "desc": .string("conn\($0)"), "active": .bool(false), "connectionId": .int32(Int32($0))] }
        await server.state.setDocuments(entries, in: "admin.")
        let session = try await MonitoringTest.session(server)
        let operations = try await session.currentOperations(CurrentOperationFilter(includesIdle: true))
        #expect(operations.count == 250)
        #expect(Set(operations.map(\.id)).count == 250)
        let getMores = await server.state.receivedCommands(named: "getMore")
        #expect(getMores.count == 2)
        #expect(getMores.first?["collection"] == .string("$cmd.aggregate"))
        #expect(getMores.first?["$db"] == .string("admin"))
        await session.disconnect()
    }

    @Test("killOp is sent to admin with the opid as given, and refused before sending on a read-only connection")
    func killing() async throws {
        let server = ScriptedServer()
        await server.state.queue(["info": .string("attempting to kill op"), "ok": .double(1)], for: "killOp")
        let session = try await MonitoringTest.session(server)
        try await session.killOperation(.string("shard01:2201"))
        let sent = try #require(await server.state.receivedCommands(named: "killOp").first)
        #expect(sent["op"] == .string("shard01:2201"))
        #expect(sent["$db"] == .string("admin"))
        await session.disconnect()

        let readOnly = try await MonitoringTest.session(server, readOnly: true)
        await #expect(throws: DatabaseError.readOnly) { try await readOnly.killOperation(.int32(12)) }
        #expect(await server.state.receivedCommands(named: "killOp").count == 1)
        await readOnly.disconnect()

        let sample = try await MonitoringTest.session(try SampleTest.server())
        try await sample.killOperation(.int32(12))
        let refused = await #expect(throws: DatabaseError.self) { try await sample.killOperation(.string("12")) }
        #expect(refused?.serverCode == 14)
        await sample.disconnect()
    }
}
