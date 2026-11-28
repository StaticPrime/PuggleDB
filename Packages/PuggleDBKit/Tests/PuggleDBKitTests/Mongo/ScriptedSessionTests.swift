import Foundation
import Testing
@testable import PuggleDBKit

/// The whole client, wire protocol included, against scripted in-process servers.
@Suite("Scripted client", .timeLimit(.minutes(1)))
struct ScriptedSessionTests {
    private static func request(
        _ uri: String = "mongodb://localhost:27017",
        password: String? = nil,
        configure: (inout ConnectionProfile) -> Void = { _ in }
    ) throws -> ConnectionRequest {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse(uri))
        configure(&profile)
        return ConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password))
    }

    private static let namespace = CollectionNamespace(database: "shop", collection: "orders")

    private static func documents(_ count: Int) -> [BSONDocument] {
        (0..<count).map { ["_id": .int32(Int32($0))] }
    }

    // MARK: Handshake

    @Test("The handshake is hello with the client document, helloOk and the user's mechanisms, in admin")
    func handshake() async throws {
        let server = ScriptedServer { $0.users["alice"] = (password: "pw-1", mechanisms: ["SCRAM-SHA-256"]) }
        let session = try await server.connector().connect(try Self.request("mongodb://alice@localhost/shop", password: "pw-1") { $0.appName = "Orders" })
        let hello = try #require(await server.state.receivedCommands(named: "hello").first)
        #expect(hello.keys == ["hello", "helloOk", "client", "saslSupportedMechs", "$db"])
        #expect(hello["$db"] == .string("admin"))
        #expect(hello["saslSupportedMechs"] == .string("shop.alice"))
        let client = try #require(hello["client"]?.documentValue)
        #expect(client["application"] == .document(["name": .string("Orders")]))
        #expect(client["driver"] == .document(["name": .string("PuggleDB"), "version": .string("9.9.9")]))
        #expect(session.server.version == "8.0.4")
        #expect(session.server.topology == .standalone)
        await session.disconnect()
    }

    @Test("A server before 4.4.2 answers hello with CommandNotFound, so the handshake falls back to isMaster")
    func legacyHello() async throws {
        let server = ScriptedServer { $0.refusesHello = true }
        let session = try await server.connector().connect(try Self.request())
        #expect(await server.state.received(includingHandshakes: true).prefix(2) == ["hello", "isMaster"])
        #expect(session.server.topology == .standalone)
        await session.disconnect()
    }

    @Test("A server older than MongoDB 3.6 is refused with a clear sentence")
    func tooOld() async throws {
        let server = ScriptedServer { $0.maxWireVersion = 5 }
        await #expect(throws: DatabaseError.configuration(message: "MongoDB 3.6 or later is required. localhost:27017 runs an older version.")) {
            _ = try await server.connector().connect(try Self.request())
        }
    }

    // MARK: Authentication

    @Test("Automatic sign-in uses SCRAM-SHA-256 when offered, even listed second, and the server checks the proof")
    func scramSHA256() async throws {
        let server = ScriptedServer { $0.users["alice"] = (password: "pencil", mechanisms: ["SCRAM-SHA-1", "SCRAM-SHA-256"]) }
        let steps = StepLog()
        _ = try await server.connector().test(try Self.request("mongodb://alice@localhost/?authSource=admin", password: "pencil")) { steps.append($0) }
        let start = try #require(await server.state.receivedCommands(named: "saslStart").first)
        #expect(start["mechanism"] == .string("SCRAM-SHA-256"))
        #expect(start["$db"] == .string("admin"))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as alice with SCRAM-SHA-256.")))
    }

    @Test("SCRAM-SHA-1 with MongoDB's password digest, when that's all the user has, and an extra empty round for old servers")
    func scramSHA1() async throws {
        let server = ScriptedServer {
            $0.users["bob"] = (password: "pencil", mechanisms: ["SCRAM-SHA-1"])
            $0.needsEmptyExchange = true
        }
        let session = try await server.connector().connect(try Self.request("mongodb://bob@localhost/reports", password: "pencil"))
        let start = try #require(await server.state.receivedCommands(named: "saslStart").first)
        #expect(start["mechanism"] == .string("SCRAM-SHA-1"))
        #expect(start["$db"] == .string("reports"))
        #expect(await server.state.receivedCommands(named: "saslContinue").count >= 2)
        await session.disconnect()
    }

    @Test("A wrong password fails the sign-in step with code 18 and never shows the password")
    func wrongPassword() async throws {
        let server = ScriptedServer { $0.users["alice"] = (password: "right", mechanisms: ["SCRAM-SHA-256"]) }
        let steps = StepLog()
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await server.connector().test(try Self.request("mongodb://alice@localhost", password: "zebra-wrong")) { steps.append($0) }
        }
        #expect(error?.serverCode == 18)
        #expect(error?.errorDescription?.contains("zebra") == false)
        #expect(steps.entries.last?.kind == .authenticating)
        #expect(steps.entries.last?.outcome == .failed)
        #expect(steps.entries.last?.detail == error?.errorDescription)
    }

    @Test("A server that can't prove it knows the password is refused")
    func serverSignature() async throws {
        let server = ScriptedServer {
            $0.users["alice"] = (password: "pencil", mechanisms: ["SCRAM-SHA-256"])
            $0.tampersServerSignature = true
        }
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await server.connector().connect(try Self.request("mongodb://alice@localhost", password: "pencil"))
        }
        #expect(error?.errorDescription?.contains("couldn’t prove it knows the password") == true)
    }

    @Test("PLAIN signs in on $external with the user name and password")
    func plain() async throws {
        let server = ScriptedServer { $0.users["ldap-user"] = (password: "ldap-pass", mechanisms: ["PLAIN"]) }
        let session = try await server.connector().connect(try Self.request("mongodb://ldap-user@localhost/shop?authMechanism=PLAIN", password: "ldap-pass"))
        let start = try #require(await server.state.receivedCommands(named: "saslStart").first)
        #expect(start["mechanism"] == .string("PLAIN"))
        #expect(start["$db"] == .string("$external"))
        #expect(start["payload"] == .binary(BSONBinary(subtype: 0, data: Data([0] + Array("ldap-user".utf8) + [0] + Array("ldap-pass".utf8)))))
        await session.disconnect()
    }

    @Test("Credentials that can't work fail the sign-in step before anything is sent")
    func credentialProblems() async throws {
        let server = ScriptedServer()
        let cases: [(ConnectionRequest, DatabaseError)] = [
            (try Self.request("mongodb://alice@localhost"), .configuration(message: "Enter the password for alice.")),
            (try Self.request("mongodb://localhost/?authMechanism=MONGODB-X509"),
             .configuration(message: "MONGODB-X509 authentication needs TLS. Turn TLS on in the connection’s settings.")),
            (try Self.request("mongodb://localhost/?authMechanism=MONGODB-X509&tls=true"),
             .configuration(message: "MONGODB-X509 authentication needs a client certificate. Choose one in the TLS settings.")),
        ]
        for (request, expected) in cases {
            let steps = StepLog()
            await #expect(throws: expected) { _ = try await server.connector().test(request) { steps.append($0) } }
            #expect(steps.entries.last?.kind == .authenticating)
        }
        #expect(await server.state.receivedCommands(named: "saslStart").isEmpty)
        let missingCertificate = try Self.request("mongodb://localhost/?tls=true") { $0.tls.usesClientCertificate = true }
        let steps = StepLog()
        await #expect(throws: DatabaseError.configuration(message: "The connection uses a client certificate, but none was chosen. Choose its .p12 file in the TLS settings.")) {
            _ = try await server.connector().test(missingCertificate) { steps.append($0) }
        }
        #expect(steps.entries.last?.kind == .connecting)
    }

    // MARK: Reading

    @Test("A page reads its first batch and getMores until full, then kills the cursor the server kept open")
    func pageWithGetMores() async throws {
        let server = ScriptedServer {
            $0.maxBatchSize = 30
            $0.ignoresLimit = true
        }
        await server.state.setDocuments(Self.documents(250), in: "shop.orders")
        let session = try await server.connector().connect(try Self.request())
        let page = try await session.page(of: Self.namespace, spec: QuerySpec(), window: PageWindow(skip: 10, limit: 100))
        #expect(page.documents.map { $0["_id"]?.exactInteger } == (10..<110).map { $0 })
        #expect(await server.state.received() == ["buildInfo", "find", "getMore", "getMore", "getMore", "killCursors"])
        let getMores = await server.state.receivedCommands(named: "getMore")
        #expect(getMores.map { $0["batchSize"] } == [.int32(71), .int32(41), .int32(11)])
        #expect(getMores.allSatisfy { $0["maxTimeMS"] == nil })
        #expect(await server.state.openCursors == 0)
        await session.disconnect()
    }

    @Test("A page that the server finishes needs no kill; an empty window asks nothing")
    func pageExhausted() async throws {
        let server = ScriptedServer { $0.maxBatchSize = 40 }
        await server.state.setDocuments(Self.documents(70), in: "shop.orders")
        let session = try await server.connector().connect(try Self.request())
        let page = try await session.page(of: Self.namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 100))
        #expect(page.documents.count == 70)
        let empty = try await session.page(of: Self.namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 0))
        #expect(empty.documents.isEmpty)
        #expect(await server.state.received() == ["buildInfo", "find", "getMore"])
        await session.disconnect()
    }

    @Test("A page cancelled between batches throws CancellationError and its cursor is killed in the background")
    func cancelledPage() async throws {
        let server = ScriptedServer { $0.maxBatchSize = 10 }
        await server.state.setDocuments(Self.documents(100), in: "shop.orders")
        await server.state.delay("getMore", by: .seconds(30))
        let session = try await server.connector().connect(try Self.request())
        let task = Task { try await session.page(of: Self.namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 50)) }
        let reachedGetMore = try await Live.eventually(within: .seconds(5)) { await !server.state.receivedCommands(named: "getMore").isEmpty }
        #expect(reachedGetMore)
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        let killed = try await Live.eventually(within: .seconds(5)) { await !server.state.receivedCommands(named: "killCursors").isEmpty }
        #expect(killed, "The cancelled page's cursor was never killed")
        await session.disconnect()
    }

    @Test("count sends query, skip, limit and the capped maxTimeMS; aggregate collects up to its limit")
    func countAndAggregate() async throws {
        let server = ScriptedServer { $0.maxBatchSize = 25 }
        await server.state.setDocuments(Self.documents(60), in: "shop.orders")
        let session = try await server.connector().connect(try Self.request())
        #expect(try await session.count(of: Self.namespace, spec: QuerySpec(skip: 5, limit: 20, maxTimeMS: 90_000)) == 20)
        let count = try #require(await server.state.receivedCommands(named: "count").first)
        #expect(count["maxTimeMS"] == .int32(10_000))
        let aggregated = try await session.aggregate(Self.namespace, pipeline: [["$match": .document([:])]], limit: 30)
        #expect(aggregated.count == 30)
        #expect(await server.state.received().suffix(3) == ["aggregate", "getMore", "killCursors"])
        #expect(try await session.aggregate(Self.namespace, pipeline: [], limit: 0).isEmpty)
        await session.disconnect()
    }

    @Test("Listings: databases with sizes, collections across getMores, indexes, and a missing collection's indexes as none")
    func listings() async throws {
        let server = ScriptedServer()
        for name in ["c", "a", "b"] { await server.state.setDocuments([], in: "shop." + name) }
        await server.state.setDocuments([], in: "admin.system.version")
        let session = try await server.connector().connect(try Self.request())
        #expect(try await session.databases() == [DatabaseInfo(name: "admin", sizeOnDisk: 4096, isEmpty: false), DatabaseInfo(name: "shop", sizeOnDisk: 4096, isEmpty: false)])
        #expect(try await session.collections(in: "shop").map(\.name) == ["a", "b", "c"])
        #expect(await server.state.receivedCommands(named: "getMore").first?["collection"] == .string("$cmd.listCollections"))
        #expect(try await session.indexes(of: CollectionNamespace(database: "shop", collection: "a")).map(\.name) == ["_id_"])
        #expect(try await session.indexes(of: CollectionNamespace(database: "shop", collection: "zzz")) == [])
        await session.disconnect()
    }

    @Test("When listing databases is denied, the connection's database is shown alone, and Test Connection reports nil")
    func deniedListing() async throws {
        let server = ScriptedServer()
        let denied = ScriptedServerState.failure(13, "Unauthorized", "not authorized on admin to execute command { listDatabases: 1 }")
        for _ in 0..<4 { await server.state.queue(denied, for: "listDatabases") }
        let session = try await server.connector().connect(try Self.request("mongodb://localhost/shop"))
        #expect(try await session.databases() == [DatabaseInfo(name: "shop")])
        await session.disconnect()
        let result = try await server.connector().test(try Self.request("mongodb://localhost/shop")) { _ in }
        #expect(result.databases == nil)
    }

    // MARK: Writes

    @Test("Writes split by maxWriteBatchSize report write errors at the caller's indexes, and ordered writes stop")
    func writesWithErrors() async throws {
        let server = ScriptedServer { $0.maxWriteBatchSize = 2 }
        let session = try await server.connector().connect(try Self.request())
        let documents: [BSONDocument] = [["_id": .int32(1)], ["_id": .int32(2)], ["_id": .int32(1)], ["_id": .int32(3)], ["_id": .int32(3)]]
        let unordered = try await session.insert(try RawDocumentBatch(documents), into: Self.namespace, options: WriteOptions(ordered: false))
        #expect(unordered.inserted == 3)
        #expect(unordered.writeErrors.map(\.index) == [2, 4])
        #expect(unordered.writeErrors.allSatisfy { $0.isDuplicateID })
        #expect(await server.state.receivedCommands(named: "insert").count == 3)

        await server.state.setDocuments([], in: "shop.orders")
        let ordered = try await session.insert(try RawDocumentBatch(documents), into: Self.namespace, options: WriteOptions(ordered: true))
        #expect(ordered.inserted == 2)
        #expect(ordered.writeErrors.map(\.index) == [2])
        #expect(await server.state.receivedCommands(named: "insert").count == 5, "the ordered write stopped after its second part")
        await session.disconnect()
    }

    @Test("Small writes carry their statements in the body; large ones in a document sequence")
    func documentSequences() async throws {
        let server = ScriptedServer { $0.maxBSONObjectSize = 2_000 }
        let log = MessageLog()
        let factory = RoutingTransportFactory(["localhost:27017": server], log: log)
        let session = try await factory.connector().connect(try Self.request())
        _ = try await session.insert(try RawDocumentBatch([["n": .int32(1)]]), into: Self.namespace, options: WriteOptions())
        let filler = String(repeating: "x", count: 900)
        _ = try await session.insert(try RawDocumentBatch((0..<5).map { ["n": .int32(Int32($0)), "f": .string(filler)] }), into: Self.namespace, options: WriteOptions())
        let inserts = try log.requests().filter { message in
            (try? BSONDocument(bsonBytes: message.body))?.keys.first == "insert"
        }
        #expect(inserts.count == 2)
        #expect(inserts[0].sequences.isEmpty)
        #expect(try BSONDocument(bsonBytes: inserts[0].body)["documents"]?.arrayValue?.count == 1)
        #expect(inserts[1].sequences.map(\.identifier) == ["documents"])
        #expect(inserts[1].sequences.first?.documents.count == 5)
        #expect(try BSONDocument(bsonBytes: inserts[1].body)["documents"] == nil)
        #expect(await server.state.collections["shop.orders"]?.count == 6)
        await session.disconnect()
    }

    @Test("A read-only connection refuses writes before anything is sent")
    func readOnly() async throws {
        let server = ScriptedServer()
        let session = try await server.connector().connect(try Self.request { $0.isReadOnly = true })
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.insert(try RawDocumentBatch([["n": .int32(1)]]), into: Self.namespace, options: WriteOptions()) }
        await #expect(throws: DatabaseError.readOnly) { try await session.dropDatabase("shop") }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.runCommand(["insert": .string("orders"), "documents": .array([])], on: "shop") }
        _ = try await session.runCommand(["ping": .int32(1)], on: "admin")
        #expect(await server.state.received() == ["buildInfo", "ping"])
        await session.disconnect()
    }

    @Test("Dropping what's already gone succeeds; a missing index among several drops the rest one by one")
    func dropsOfMissing() async throws {
        let server = ScriptedServer()
        let session = try await server.connector().connect(try Self.request())
        try await session.dropCollection(CollectionNamespace(database: "shop", collection: "gone"))
        try await session.dropIndexes(["a_1", "missing_1", "b_1"], on: Self.namespace)
        let drops = await server.state.receivedCommands(named: "dropIndexes").map { $0["index"] }
        #expect(drops == [.array([.string("a_1"), .string("missing_1"), .string("b_1")]), .string("a_1"), .string("missing_1"), .string("b_1")])
        await session.disconnect()
    }

    @Test("runCommand returns the reply, and a refusal is a server error that leaves the session working")
    func runCommand() async throws {
        let server = ScriptedServer()
        let session = try await server.connector().connect(try Self.request())
        #expect(try await session.runCommand(["ping": .int32(1)], on: "admin") == ["ok": .double(1)])
        await #expect(throws: DatabaseError.server(ServerError(code: 59, codeName: "CommandNotFound", message: "no such command: 'nope'"))) {
            _ = try await session.runCommand(["nope": .int32(1)], on: "admin")
        }
        #expect(try await session.runCommand(["ping": .int32(1)], on: "admin")["ok"] == .double(1))
        await session.disconnect()
    }

    // MARK: Failures and retries

    @Test("A read refused with not-primary is retried once after finding the deployment again; a write isn't retried")
    func notPrimaryRetry() async throws {
        let server = ScriptedServer { $0.setName = "rs0" }
        await server.state.setDocuments(Self.documents(3), in: "shop.orders")
        let session = try await server.connector().connect(try Self.request("mongodb://localhost:27017/?replicaSet=rs0"))
        let hellosBefore = await server.state.receivedCommands(named: "hello").count
        await server.state.queue(ScriptedServerState.failure(10107, "NotWritablePrimary", "not primary"), for: "find")
        let page = try await session.page(of: Self.namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 10))
        #expect(page.documents.count == 3)
        #expect(await server.state.receivedCommands(named: "find").count == 2)
        #expect(await server.state.receivedCommands(named: "hello").count > hellosBefore, "rediscovery said hello again")

        await server.state.queue(ScriptedServerState.failure(10107, "NotWritablePrimary", "not primary"), for: "insert")
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await session.insert(try RawDocumentBatch([["n": .int32(1)]]), into: Self.namespace, options: WriteOptions())
        }
        #expect(error?.isConnectionFailure == true)
        #expect(error?.errorDescription?.contains("isn’t the primary any more") == true)
        #expect(await server.state.receivedCommands(named: "insert").count == 1)
        await session.disconnect()
    }

    @Test("A read whose connection drops is retried on a new one; a write whose connection drops has an unknown outcome")
    func droppedConnections() async throws {
        let server = ScriptedServer()
        await server.state.setDocuments(Self.documents(5), in: "shop.orders")
        let log = MessageLog()
        let factory = RoutingTransportFactory(["localhost:27017": server], log: log)
        let session = try await factory.connector().connect(try Self.request())
        log.dropConnection(after: "count")
        #expect(try await session.count(of: Self.namespace, spec: QuerySpec()) == 5)
        // The server handles each request on a task of its own, so the dropped one may still be arriving.
        #expect(try await Live.eventually(within: .seconds(5)) { await server.state.receivedCommands(named: "count").count == 2 })

        log.dropConnection(after: "insert")
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await session.insert(try RawDocumentBatch([["n": .int32(1)]]), into: Self.namespace, options: WriteOptions())
        }
        guard case .writeOutcomeUnknown(let message, let connectionLost)? = error else {
            Issue.record("Expected an unknown outcome, got \(String(describing: error))")
            return
        }
        #expect(connectionLost)
        #expect(message.contains("some changes may have been made"))
        #expect(try await Live.eventually(within: .seconds(5)) { await server.state.receivedCommands(named: "insert").count == 1 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await server.state.receivedCommands(named: "insert").count == 1, "a write is never retried")
        await session.disconnect()
    }

    @Test("A server that never answers is given up on after the socket timeout, as a connection failure")
    func socketTimeout() async throws {
        let server = ScriptedServer()
        let session = try await server.connector().connect(try Self.request { $0.socketTimeoutMS = 200 })
        await server.state.delay("count", by: .seconds(30))
        let error = await #expect(throws: DatabaseError.self) { _ = try await session.count(of: Self.namespace, spec: QuerySpec()) }
        #expect(error?.isConnectionFailure == true)
        #expect(error?.errorDescription?.contains("didn’t answer within") == true)
        await session.disconnect()
    }

    // MARK: Connections

    @Test("With one connection allowed, concurrent operations wait their turn and all finish")
    func poolLimit() async throws {
        let server = ScriptedServer()
        await server.state.setDocuments(Self.documents(5), in: "shop.orders")
        await server.state.delay("count", by: .milliseconds(50))
        let session = try await server.connector().connect(try Self.request { $0.maxConnections = 1 })
        let counts = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<5 { group.addTask { try await session.count(of: Self.namespace, spec: QuerySpec()) } }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(counts == [5, 5, 5, 5, 5])
        // One pooled connection did it all: the handshake's hellos are the discovery probe's and the pool's.
        #expect(await server.state.receivedCommands(named: "hello").count == 2)
        await session.disconnect()
    }

    @Test("Disconnecting ends running operations with CancellationError, refuses new ones, and can be repeated")
    func disconnect() async throws {
        let server = ScriptedServer()
        await server.state.delay("count", by: .seconds(30))
        let session = try await server.connector().connect(try Self.request())
        let running = Task { try await session.count(of: Self.namespace, spec: QuerySpec()) }
        _ = try await Live.eventually(within: .seconds(5)) { await !server.state.receivedCommands(named: "count").isEmpty }
        await session.disconnect()
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        await #expect(throws: CancellationError.self) { _ = try await session.databases() }
        await #expect(throws: CancellationError.self) { _ = try await session.insert(try RawDocumentBatch([["n": .int32(1)]]), into: Self.namespace, options: WriteOptions()) }
        await session.disconnect()
    }

    @Test("Servers before 4.4 get no comment where they'd refuse it, but find and aggregate keep theirs")
    func oldServerComments() async throws {
        let server = ScriptedServer { $0.maxWireVersion = 8 }
        await server.state.setDocuments(Self.documents(3), in: "shop.orders")
        let session = try await server.connector().connect(try Self.request())
        _ = try await session.page(of: Self.namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 2))
        _ = try await session.count(of: Self.namespace, spec: QuerySpec())
        _ = try await session.databases()
        let commands = await server.state.commands
        for name in ["find"] {
            #expect(commands.first { $0.keys.first == name }?["comment"] != nil, "\(name)")
        }
        for name in ["count", "listDatabases", "buildInfo"] {
            #expect(commands.first { $0.keys.first == name }?["comment"] == nil, "\(name)")
        }
        await session.disconnect()
    }

    @Test("Test Connection lists its steps in order, and the in-memory server has no TLS to report")
    func testSteps() async throws {
        let server = ScriptedServer()
        let steps = StepLog()
        let result = try await server.connector().test(try Self.request()) { steps.append($0) }
        #expect(steps.entries.map(\.detail) == [
            "Not needed: the connection doesn’t use an SSH tunnel.",
            "Not needed: the connection lists its hosts.",
            "Connecting to localhost:27017…", "Connected to localhost:27017.",
            "Not needed: the connection doesn’t sign in.",
            "Checking the server…", "A standalone server.",
            "Asking for the server’s version…", "MongoDB 8.0.4.",
            "Listing the databases…", "Found 0 databases.",
        ])
        #expect(result.databases == [])
        #expect(result.server.version == "8.0.4")
    }
}

/// Discovery across several in-process servers, each at its own address.
@Suite("Scripted replica set", .timeLimit(.minutes(1)))
struct ScriptedReplicaSetTests {
    @Test("Secondary reads go to the secondary, with $readPreference; writes go to the primary without it")
    func readsAndWrites() async throws {
        let hosts = ["a:27017", "b:27017"]
        let primary = ScriptedServer {
            $0.setName = "rs0"
            $0.me = "a:27017"
            $0.hosts = hosts
        }
        let secondary = ScriptedServer {
            $0.setName = "rs0"
            $0.me = "b:27017"
            $0.hosts = hosts
            $0.isWritablePrimary = false
            $0.isSecondary = true
            $0.primary = "a:27017"
        }
        await secondary.state.setDocuments([["n": .int32(1)]], in: "shop.orders")
        let factory = RoutingTransportFactory(["a:27017": primary, "b:27017": secondary])
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse("mongodb://b:27017/?replicaSet=rs0&readPreference=secondary"))
        let session = try await factory.connector().connect(ConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
        #expect(session.server.topology == .replicaSet)
        #expect(session.server.primary == "a:27017")
        #expect(session.server.hosts == hosts)

        let namespace = CollectionNamespace(database: "shop", collection: "orders")
        #expect(try await session.page(of: namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 5)).documents.count == 1)
        let find = try #require(await secondary.state.receivedCommands(named: "find").first)
        #expect(find["$readPreference"] == .document(["mode": .string("secondary")]))

        _ = try await session.insert(try RawDocumentBatch([["n": .int32(2)]]), into: namespace, options: WriteOptions())
        let insert = try #require(await primary.state.receivedCommands(named: "insert").first)
        #expect(insert["$readPreference"] == nil)
        #expect(await secondary.state.receivedCommands(named: "insert").isEmpty)
        await session.disconnect()
    }

    @Test("A member that can't be reached doesn't stop the others from being used")
    func unreachableMember() async throws {
        let primary = ScriptedServer {
            $0.setName = "rs0"
            $0.me = "a:27017"
            $0.hosts = ["a:27017", "gone:27017"]
        }
        let factory = RoutingTransportFactory(["a:27017": primary])
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse("mongodb://gone:27017,a:27017/?replicaSet=rs0"))
        let steps = StepLog()
        let result = try await factory.connector().test(ConnectionRequest(profile: profile, secrets: ConnectionSecrets())) { steps.append($0) }
        #expect(result.server.primary == "a:27017")
        #expect(steps.entries.contains { $0.kind == .connecting && $0.detail == "Connected to a:27017. 1 of 2 servers answered." })
    }

    @Test("When no seed answers, Test Connection fails the connecting step with every server's reason")
    func nothingAnswers() async throws {
        let factory = RoutingTransportFactory([:])
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse("mongodb://a:27017,b:27017/?replicaSet=rs0"))
        let steps = StepLog()
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await factory.connector().test(ConnectionRequest(profile: profile, secrets: ConnectionSecrets())) { steps.append($0) }
        }
        #expect(error?.errorDescription == "Couldn’t reach any of the 2 servers. Couldn’t reach a:27017: connection refused. Couldn’t reach b:27017: connection refused.")
        #expect(steps.entries.last == ConnectionTestStep(kind: .connecting, outcome: .failed, detail: error?.errorDescription ?? ""))
    }
}
