import Foundation
import Testing
@testable import PuggleDBKit

/// Command documents are pure functions: the command name first, a `comment` on every
/// command, and a `maxTimeMS` on every command the server lets time out. The client sends them
/// as they are, so a wrong key here is a wrong query on the server.
@Suite("Command builder")
struct CommandBuilderTests {
    struct NamedCommand: Sendable, CustomTestStringConvertible {
        var name: String
        var command: BSONDocument
        var testDescription: String { name }
    }

    private static let window = PageWindow(skip: 0, limit: 50)

    // MARK: find

    @Test("A plain find has the name first, an empty filter, limit, batchSize limit+1 and the defaults: catches a missing maxTimeMS")
    func minimalFind() throws {
        let command = try #require(CommandBuilder.find("orders", spec: QuerySpec(), window: Self.window))
        #expect(command.keys.first == "find")
        #expect(Set(command.keys) == ["find", "filter", "limit", "batchSize", "maxTimeMS", "comment"])
        #expect(command["find"] == .string("orders"))
        #expect(command["filter"] == .document([:]))
        #expect(command["limit"] == .int32(50))
        #expect(command["batchSize"] == .int32(51))
        #expect(command["maxTimeMS"] == .int32(60_000))
        #expect(command["comment"] == .string("PuggleDB"))
    }

    @Test("The sort goes to the server in the order typed: catches { b: 1, a: -1, c: 1 } sorting by a first")
    func findKeepsSortOrder() throws {
        let sort: BSONDocument = ["b": .int32(1), "a": .int32(-1), "c": .int32(1)]
        let command = try #require(CommandBuilder.find("orders", spec: QuerySpec(sort: sort), window: Self.window))
        #expect(command["sort"] == .document(sort))
        #expect(command["sort"]?.documentValue?.keys == ["b", "a", "c"])
    }

    @Test("Every option the spec sets is sent, with the spec's maxTimeMS and comment: catches a hint or collation silently dropped")
    func findWithEveryOption() throws {
        let spec = QuerySpec(
            filter: ["status": .string("shipped")],
            projection: ["name": .int32(1)],
            sort: ["createdAt": .int32(-1)],
            skip: 10,
            limit: 120,
            hint: .indexName("status_1"),
            collation: ["locale": .string("fr")],
            allowDiskUse: false,
            maxTimeMS: 5000,
            comment: "orders tab"
        )
        let command = try #require(CommandBuilder.find("orders", spec: spec, window: PageWindow(skip: 110, limit: 20)))
        #expect(command.keys.first == "find")
        #expect(command["filter"] == .document(["status": .string("shipped")]))
        #expect(command["projection"] == .document(["name": .int32(1)]))
        #expect(command["hint"] == .string("status_1"))
        #expect(command["collation"] == .document(["locale": .string("fr")]))
        #expect(command["allowDiskUse"] == .bool(false))
        #expect(command["skip"] == .int32(110))
        #expect(command["limit"] == .int32(20))
        #expect(command["batchSize"] == .int32(21))
        #expect(command["maxTimeMS"] == .int32(5000))
        #expect(command["comment"] == .string("orders tab"))
    }

    @Test("A hint by key pattern is sent as a document in its order: catches a compound index hinted backwards")
    func findHintByKeyPattern() throws {
        let pattern: BSONDocument = ["status": .int32(1), "createdAt": .int32(-1)]
        let command = try #require(CommandBuilder.find("orders", spec: QuerySpec(hint: .keyPattern(pattern)), window: Self.window))
        #expect(command["hint"] == .document(pattern))
    }

    @Test("Options the spec doesn't set are left out, and skip 0 isn't sent: catches sending projection {} or sort null")
    func findOmitsUnsetOptions() throws {
        let command = try #require(CommandBuilder.find("orders", spec: QuerySpec(), window: Self.window))
        for key in ["sort", "projection", "hint", "skip", "collation", "allowDiskUse"] {
            #expect(command[key] == nil, "\(key)")
        }
    }

    @Test("An empty window builds no find, because a limit of 0 means no limit: catches fetching the whole collection")
    func findForEmptyWindow() {
        #expect(CommandBuilder.find("orders", spec: QuerySpec(), window: PageWindow(skip: 160, limit: 0)) == nil)
    }

    @Test("Skips beyond Int32 go as Int64 and small ones as Int32: catches a truncated skip")
    func findIntegerWidths() throws {
        let command = try #require(CommandBuilder.find("orders", spec: QuerySpec(), window: PageWindow(skip: 3_000_000_000, limit: 50)))
        #expect(command["skip"] == .int64(3_000_000_000))
        #expect(command["limit"] == .int32(50))
    }

    @Test("Integers use Int32 when they fit and Int64 otherwise: catches overflow at the Int32 boundary",
          arguments: [
              (0, BSONValue.int32(0)), (Int(Int32.max), .int32(.max)), (Int(Int32.max) + 1, .int64(Int64(Int32.max) + 1)),
              (Int(Int32.min), .int32(.min)), (Int(Int32.min) - 1, .int64(Int64(Int32.min) - 1)), (-1, .int32(-1)),
          ])
    func integerWidth(_ value: Int, _ expected: BSONValue) {
        #expect(BSONValue.integer(value) == expected)
    }

    // MARK: getMore, count, killCursors

    @Test("getMore sends the cursor ID as Int64 and has no maxTimeMS, which the server rejects there: catches every page failing")
    func getMore() {
        let command = CommandBuilder.getMore(cursorID: 42, collection: "orders", batchSize: 8)
        #expect(command.keys.first == "getMore")
        #expect(command["getMore"] == .int64(42))
        #expect(command["collection"] == .string("orders"))
        #expect(command["batchSize"] == .int32(8))
        #expect(command["comment"] == .string("PuggleDB"))
        #expect(command["maxTimeMS"] == nil)
        #expect(CommandBuilder.getMore(cursorID: 42, collection: "orders", batchSize: 8, comment: "tab 2")["comment"] == .string("tab 2"))
    }

    @Test("count filters with query, not filter, and counts inside the user's skip and limit: catches counting everything")
    func count() {
        let spec = QuerySpec(filter: ["status": .string("shipped")], skip: 10, limit: 120, hint: .indexName("status_1"), collation: ["locale": .string("fr")])
        let command = CommandBuilder.count("orders", spec: spec)
        #expect(command.keys.first == "count")
        #expect(command["count"] == .string("orders"))
        #expect(command["query"] == .document(["status": .string("shipped")]))
        #expect(command["filter"] == nil)
        #expect(command["skip"] == .int32(10))
        #expect(command["limit"] == .int32(120))
        #expect(command["hint"] == .string("status_1"))
        #expect(command["collation"] == .document(["locale": .string("fr")]))
        #expect(command["comment"] == .string("PuggleDB"))
    }

    @Test("count leaves out skip 0 and a nil limit: catches limit 0 or null reaching the server")
    func countWithoutSkipOrLimit() {
        let command = CommandBuilder.count("orders", spec: QuerySpec())
        #expect(command["skip"] == nil)
        #expect(command["limit"] == nil)
        #expect(command["query"] == .document([:]))
    }

    @Test("count's maxTimeMS is capped at 10 s so the pager falls back to \"of many\" quickly: catches a count holding a lease",
          arguments: [(nil, 10_000), (60_000, 10_000), (5_000, 5_000), (10_000, 10_000), (0, 10_000)] as [(Int?, Int)])
    func countMaxTime(_ specMaxTime: Int?, _ expected: Int) {
        #expect(CommandBuilder.count("orders", spec: QuerySpec(maxTimeMS: specMaxTime))["maxTimeMS"] == .integer(expected))
    }

    @Test("A maxTimeMS of 0 goes to the server as 0, no limit, on find and explain: catches Never still stopping a query after 60 s")
    func noTimeLimit() throws {
        let spec = QuerySpec(maxTimeMS: 0)
        let find = try #require(CommandBuilder.find("orders", spec: spec, window: PageWindow(skip: 0, limit: 50)))
        #expect(find["maxTimeMS"] == .integer(0))
        let explain = CommandBuilder.explain("orders", spec: spec, verbosity: .executionStats)
        #expect(explain["explain"]?.documentValue?["maxTimeMS"] == .integer(0))
    }

    @Test("killCursors lists Int64 cursor IDs for the collection: catches cursors left open on the server after a cancel")
    func killCursors() {
        let command = CommandBuilder.killCursors("orders", cursorIDs: [1, 9_000_000_000])
        #expect(command.keys.first == "killCursors")
        #expect(command["killCursors"] == .string("orders"))
        #expect(command["cursors"] == .array([.int64(1), .int64(9_000_000_000)]))
    }

    // MARK: Metadata

    @Test("listDatabases asks for sizes and the user's authorized databases, names only as a fallback: catches a denied listing for a scoped user")
    func listDatabases() {
        let command = CommandBuilder.listDatabases()
        #expect(command.keys.first == "listDatabases")
        #expect(command["nameOnly"] == .bool(false))
        #expect(command["authorizedDatabases"] == .bool(true))
        #expect(CommandBuilder.listDatabases(nameOnly: true)["nameOnly"] == .bool(true))
    }

    @Test("listCollections asks for options, authorized collections and a cursor: catches a reply without views' options")
    func listCollections() {
        let command = CommandBuilder.listCollections()
        #expect(command.keys.first == "listCollections")
        #expect(command["nameOnly"] == .bool(false))
        #expect(command["authorizedCollections"] == .bool(true))
        #expect(command["cursor"] == .document([:]))
        #expect(CommandBuilder.listCollections(nameOnly: true)["nameOnly"] == .bool(true))
    }

    @Test("listIndexes, aggregate and explain lead with their names and carry their limits: catches an explain of the wrong query")
    func otherReads() {
        let indexes = CommandBuilder.listIndexes("orders")
        #expect(indexes.keys == ["listIndexes", "cursor", "maxTimeMS", "comment"])
        let stats = CommandBuilder.collStats("orders")
        #expect(stats.keys == ["collStats", "maxTimeMS", "comment"] && stats["collStats"] == .string("orders"))
        let pipeline: [BSONDocument] = [["$match": .document(["n": .int32(1)])]]
        let aggregate = CommandBuilder.aggregate("orders", pipeline: pipeline)
        #expect(aggregate.keys == ["aggregate", "pipeline", "cursor", "maxTimeMS", "comment"])
        #expect(aggregate["pipeline"] == .array([.document(["$match": .document(["n": .int32(1)])])]))
        #expect(aggregate["cursor"] == .document([:]))
        let spec = QuerySpec(filter: ["n": .int32(1)], sort: ["n": .int32(-1)], skip: 5, limit: 10, maxTimeMS: 2000)
        let explain = CommandBuilder.explain("orders", spec: spec, verbosity: .executionStats)
        #expect(explain.keys == ["explain", "verbosity", "comment"])
        #expect(explain["verbosity"] == .string("executionStats"))
        let find = explain["explain"]?.documentValue
        #expect(find?["find"] == .string("orders"))
        #expect(find?["skip"] == .int32(5))
        #expect(find?["limit"] == .int32(10))
        #expect(find?["batchSize"] == nil)
        #expect(find?["maxTimeMS"] == .int32(2000))
    }

    @Test("A pipeline writes only when its last stage is $out or $merge: catches a read-only connection refusing a $match")
    func pipelineWrites() {
        #expect(CommandBuilder.pipelineWrites([["$match": .document([:])], ["$out": .string("copy")]]))
        #expect(CommandBuilder.pipelineWrites([["$merge": .document(["into": .string("copy")])]]))
        #expect(!CommandBuilder.pipelineWrites([["$match": .document([:])]]))
        #expect(!CommandBuilder.pipelineWrites([]))
    }

    @Test("renameCollection names both collections in full and runs in admin: catches a rename into another database")
    func renameCollection() {
        let command = CommandBuilder.renameCollection(
            CollectionNamespace(database: "shop", collection: "orders"), to: "orders_2024", dropTarget: true, options: WriteOptions()
        )
        #expect(command.keys == ["renameCollection", "to", "dropTarget", "maxTimeMS", "comment"])
        #expect(command["renameCollection"] == .string("shop.orders"))
        #expect(command["to"] == .string("shop.orders_2024"))
        #expect(command["dropTarget"] == .bool(true))
    }

    @Test("dropIndexes sends one name as a string, which every server takes, and several as an array: catches 4.0 refusing a lone drop")
    func dropIndexes() {
        #expect(CommandBuilder.dropIndexes("orders", names: ["a_1"], options: WriteOptions())["index"] == .string("a_1"))
        #expect(CommandBuilder.dropIndexes("orders", names: ["a_1", "b_1"], options: WriteOptions())["index"] == .array([.string("a_1"), .string("b_1")]))
    }

    // MARK: Handshake

    private static let client = CommandBuilder.clientMetadata(appName: "Reports", driverVersion: "1.2.3")

    @Test("The handshake is hello with helloOk and the client document, or isMaster for old servers: catches a server before 4.4.2 refusing it")
    func hello() {
        let command = CommandBuilder.hello(client: Self.client)
        #expect(command.keys == ["hello", "helloOk", "client"])
        #expect(command["hello"] == .int32(1))
        #expect(command["helloOk"] == .bool(true))
        let legacy = CommandBuilder.hello(legacy: true, client: Self.client)
        #expect(legacy.keys == ["isMaster", "helloOk", "client"])
        #expect(command["comment"] == nil)
        #expect(command["maxTimeMS"] == nil)
    }

    @Test("The client document names the app, PuggleDB as the driver with the app's version, and the Mac: catches an anonymous client in the server's logs")
    func clientMetadata() throws {
        let client = Self.client
        #expect(client.keys == ["application", "driver", "os", "platform"])
        #expect(client["application"] == .document(["name": .string("Reports")]))
        #expect(client["driver"] == .document(["name": .string("PuggleDB"), "version": .string("1.2.3")]))
        let os = try #require(client["os"]?.documentValue)
        #expect(os.keys == ["type", "name", "architecture", "version"])
        #expect(os["type"] == .string("Darwin"))
        #expect(os["name"] == .string("macOS"))
        #expect(os["architecture"]?.stringValue?.isEmpty == false)
        #expect(os["version"]?.stringValue?.split(separator: ".").count == 3)
        #expect(try client.bsonBytes().count < 512, "The handshake spec caps the client document at 512 bytes")
    }

    @Test("A missing or empty app name sends the default the editor shows as its placeholder: catches an empty appName in the server's logs",
          arguments: [nil, ""] as [String?])
    func handshakeDefaultsTheAppName(_ appName: String?) {
        let client = CommandBuilder.clientMetadata(appName: appName, driverVersion: "1")
        #expect(client["application"]?.documentValue?["name"] == .string(ConnectionProfile.defaultAppName))
        #expect(ConnectionProfile.defaultAppName == "PuggleDB")
    }

    @Test("An app name over 128 bytes is shortened at a character boundary: catches the server refusing the handshake")
    func longAppName() {
        let name = String(repeating: "é", count: 100) // 200 bytes
        let sent = CommandBuilder.clientMetadata(appName: name, driverVersion: "1")["application"]?.documentValue?["name"]?.stringValue
        #expect(sent == String(repeating: "é", count: 64))
    }

    @Test("Asking for the user's mechanisms names its auth database, after the client: catches asking admin for a user of another database")
    func handshakeAsksForMechanisms() {
        let command = CommandBuilder.hello(client: Self.client, mechanismsOf: (database: "shop", username: "reader"))
        #expect(command.keys == ["hello", "helloOk", "client", "saslSupportedMechs"])
        #expect(command["saslSupportedMechs"] == .string("shop.reader"))
        #expect(CommandBuilder.hello(client: Self.client, loadBalanced: true)["loadBalanced"] == .bool(true))
    }

    @Test("SASL and X.509 commands carry the mechanism and payload as binary: catches a payload sent as a string")
    func authenticationCommands() {
        let start = CommandBuilder.saslStart(mechanism: "SCRAM-SHA-256", payload: Array("n,,n=a,r=b".utf8))
        #expect(start.keys == ["saslStart", "mechanism", "payload", "autoAuthorize", "options"])
        #expect(start["payload"] == .binary(BSONBinary(subtype: 0, data: Data("n,,n=a,r=b".utf8))))
        #expect(start["options"] == .document(["skipEmptyExchange": .bool(true)]))
        let next = CommandBuilder.saslContinue(conversationID: .int32(1), payload: [])
        #expect(next.keys == ["saslContinue", "conversationId", "payload"])
        #expect(CommandBuilder.authenticateX509(username: nil).keys == ["authenticate", "mechanism"])
        #expect(CommandBuilder.authenticateX509(username: "CN=a")["user"] == .string("CN=a"))
    }

    static let metadataCommands: [NamedCommand] = [
        NamedCommand(name: "listDatabases", command: CommandBuilder.listDatabases()),
        NamedCommand(name: "listCollections", command: CommandBuilder.listCollections()),
        NamedCommand(name: "ping", command: CommandBuilder.ping()),
        NamedCommand(name: "buildInfo", command: CommandBuilder.buildInfo()),
        NamedCommand(name: "killCursors", command: CommandBuilder.killCursors("orders", cursorIDs: [1])),
    ]

    @Test("Metadata commands lead with their name and carry maxTimeMS 15 s and the app's comment: catches a hung sidebar",
          arguments: metadataCommands)
    func metadataCommandsCarryTimeoutAndComment(_ named: NamedCommand) {
        #expect(named.command.keys.first == named.name)
        #expect(named.command["maxTimeMS"] == .int32(15_000))
        #expect(named.command["comment"] == .string("PuggleDB"))
    }
}
