import Foundation
import Testing
@testable import PuggleDBKit

/// The sample server answers commands with MongoDB 8.0's replies and errors.
@Suite("Sample server: commands")
struct InMemoryServerTests {
    private static func error(_ reply: BSONDocument) -> String {
        "\(reply["code"]?.exactInteger ?? 0) \(reply["codeName"]?.stringValue ?? "") \(reply["errmsg"]?.stringValue ?? "")"
    }

    // MARK: Handshake and status

    @Test("hello describes a writable standalone; isMaster answers with the legacy field")
    func hello() async throws {
        let server = try SampleTest.server()
        let reply = try await SampleTest.run(server, "{ hello: 1, helloOk: true }", on: "admin")
        #expect(reply.keys == [
            "helloOk", "isWritablePrimary", "topologyVersion", "maxBsonObjectSize", "maxMessageSizeBytes", "maxWriteBatchSize",
            "localTime", "logicalSessionTimeoutMinutes", "connectionId", "minWireVersion", "maxWireVersion", "readOnly", "ok",
        ])
        #expect(reply["isWritablePrimary"] == .bool(true))
        #expect(reply["maxWireVersion"] == .int32(25))
        #expect(reply["maxBsonObjectSize"] == .int32(16_777_216))
        #expect(reply["maxMessageSizeBytes"] == .int32(48_000_000))
        #expect(reply["maxWriteBatchSize"] == .int32(100_000))
        #expect(reply["localTime"] == .date(BSONDate(SampleTest.fixedDate)))
        #expect(reply["ok"] == .double(1))
        let legacy = try await SampleTest.run(server, "{ isMaster: 1 }", on: "admin")
        #expect(legacy["ismaster"] == .bool(true))
        #expect(legacy["isWritablePrimary"] == nil)
        #expect(legacy["helloOk"] == nil)
    }

    @Test("buildInfo reports 8.0.4; ping, currentOp and killOp answer; unknown commands are CommandNotFound")
    func statusCommands() async throws {
        let server = try SampleTest.server()
        let build = try await SampleTest.run(server, "{ buildInfo: 1 }", on: "admin")
        #expect(build["version"] == .string("8.0.4"))
        #expect(build["versionArray"] == .array([.int32(8), .int32(0), .int32(4), .int32(0)]))
        #expect(try await SampleTest.run(server, "{ ping: 1 }") == ["ok": .double(1)])
        let inprog = try await SampleTest.run(server, "{ currentOp: 1 }", on: "admin")["inprog"]?.arrayValue
        #expect(inprog?.compactMap { $0.documentValue?["command"]?.documentValue?["currentOp"] } == [.int32(1)])
        #expect(try await SampleTest.run(server, "{ killOp: 1, op: 12 }", on: "admin")["info"] == .string("attempting to kill op"))
        let unknown = try await SampleTest.run(server, "{ fooBar: 1 }")
        #expect(unknown == ["ok": .double(0), "errmsg": .string("no such command: 'fooBar'"), "code": .int32(59), "codeName": .string("CommandNotFound")])
        let noDatabase = await server.handle(["ping": .int32(1)])
        #expect(Self.error(noDatabase) == "40571 Location40571 OP_MSG requests require a $db argument")
        // Fields drivers add are accepted and ignored.
        let decorated = try await SampleTest.run(server, #"""
            { ping: 1, lsid: { id: UUID("2b1e5f5c-0d5b-4d39-9a8e-6f1c2a3b4c5d") }, $readPreference: { mode: "primaryPreferred" },
              comment: "hi", maxTimeMS: 5000, apiVersion: "1", $clusterTime: { clusterTime: Timestamp(1, 1) } }
            """#)
        #expect(SampleTest.isOK(decorated))
        let transaction = try await SampleTest.run(server, "{ find: \"c\", txnNumber: NumberLong(1), autocommit: false }")
        #expect(Self.error(transaction) == "20 IllegalOperation Transaction numbers are only allowed on a replica set member or mongos")
    }

    @Test("serverStatus counts operations")
    func serverStatus() async throws {
        let server = try SampleTest.server(collections: ["c": ["{ _id: 1 }"]])
        _ = try await SampleTest.run(server, #"{ find: "c" }"#)
        _ = try await SampleTest.run(server, #"{ insert: "c", documents: [{ _id: 2 }, { _id: 3 }] }"#)
        _ = try await SampleTest.run(server, #"{ update: "c", updates: [{ q: {}, u: { $set: { a: 1 } } }] }"#)
        _ = try await SampleTest.run(server, #"{ delete: "c", deletes: [{ q: { _id: 3 }, limit: 1 }] }"#)
        let status = try await SampleTest.run(server, "{ serverStatus: 1 }", on: "admin")
        #expect(status["version"] == .string("8.0.4"))
        #expect(status["process"] == .string("mongod"))
        let counters = try #require(status["opcounters"]?.documentValue)
        #expect(counters["insert"] == .int64(2))
        #expect(counters["query"] == .int64(1))
        #expect(counters["update"] == .int64(1))
        #expect(counters["delete"] == .int64(1))
        #expect(status["connections"]?.documentValue?["current"] == .int32(1))
        #expect(status["mem"]?.documentValue?["bits"] == .int32(64))
    }

    // MARK: Catalog

    @Test("listDatabases runs on admin only, sorted by name, with sizes unless nameOnly")
    func listDatabases() async throws {
        let server = InMemoryMongoServer(databases: [
            SampleDatabase(name: "zoo", collections: [SampleCollection(name: "c", documents: [["_id": .int32(1)]])]),
            SampleDatabase(name: "app", collections: [SampleCollection(name: "c")]),
        ], configuration: SampleTest.configuration())
        let reply = try await SampleTest.run(server, "{ listDatabases: 1 }", on: "admin")
        let databasesValues = reply["databases"]?.arrayValue?.compactMap(\.documentValue)
        let databases = try #require(databasesValues)
        #expect(databases.map { $0["name"] } == [.string("app"), .string("zoo")])
        #expect(databases.allSatisfy { if case .int64(let size)? = $0["sizeOnDisk"] { size > 0 } else { false } })
        #expect(reply["totalSize"] != nil)
        let names = try await SampleTest.run(server, "{ listDatabases: 1, nameOnly: true, authorizedDatabases: true }", on: "admin")
        #expect(names == ["databases": .array([.document(["name": .string("app")]), .document(["name": .string("zoo")])]), "ok": .double(1)])
        let filtered = try await SampleTest.run(server, #"{ listDatabases: 1, filter: { name: /^z/ } }"#, on: "admin")
        #expect(filtered["databases"]?.arrayValue?.count == 1)
        let elsewhere = try await SampleTest.run(server, "{ listDatabases: 1 }")
        #expect(Self.error(elsewhere) == "13 Unauthorized listDatabases may only be run against the admin database.")
    }

    @Test("listCollections lists collections then views, with types, options and info; filters on any of it")
    func listCollections() async throws {
        let server = try SampleTest.server(collections: ["orders": ["{ _id: 1 }"]])
        _ = try await SampleTest.run(server, #"{ create: "big", viewOn: "orders", pipeline: [{ $match: { total: { $gt: 10 } } }] }"#)
        _ = try await SampleTest.run(server, #"{ create: "readings", timeseries: { timeField: "at", metaField: "sensor" } }"#)
        _ = try await SampleTest.run(server, #"{ create: "log", capped: true, size: 4096 }"#)
        let reply = try await SampleTest.run(server, "{ listCollections: 1, cursor: {} }")
        #expect(SampleTest.cursorID(reply) == 0)
        #expect(reply["cursor"]?.documentValue?["ns"] == .string("test.$cmd.listCollections"))
        let entries = SampleTest.batch(reply)
        #expect(entries.map { $0["name"] } == [.string("log"), .string("orders"), .string("readings"), .string("system.views"), .string("big")])
        #expect(entries.map { $0["type"] } == [.string("collection"), .string("collection"), .string("timeseries"), .string("collection"), .string("view")])
        let view = entries[4]
        #expect(view["options"] == .document(try SampleTest.document(#"{ viewOn: "orders", pipeline: [{ $match: { total: { $gt: 10 } } }] }"#)))
        #expect(view["info"] == .document(["readOnly": .bool(true)]))
        #expect(entries[1]["idIndex"] == .document(InMemoryMongoServer.idIndex))
        #expect(entries[1]["info"]?.documentValue?["uuid"]?.type == .binary)
        #expect(entries[0]["options"] == .document(["capped": .bool(true), "size": .int32(4096)]))
        #expect(entries[2]["options"] == .document(try SampleTest.document(
            #"{ timeseries: { timeField: "at", metaField: "sensor", granularity: "seconds", bucketMaxSpanSeconds: 3600 } }"#)))
        let named = try await SampleTest.run(server, #"{ listCollections: 1, nameOnly: true, filter: { type: "view" } }"#)
        #expect(SampleTest.batch(named) == [["name": .string("big"), "type": .string("view")]])
        let system = try await SampleTest.run(server, #"{ find: "system.views" }"#)
        #expect(SampleTest.batch(system) == [try SampleTest.document(#"{ _id: "test.big", viewOn: "orders", pipeline: [{ $match: { total: { $gt: 10 } } }] }"#)])
    }

    @Test("create, drop, dropDatabase and renameCollection, with MongoDB's errors")
    func createDropRename() async throws {
        let server = try SampleTest.server(collections: ["a": ["{ _id: 1 }"], "b": ["{ _id: 2 }"]])
        #expect(SampleTest.isOK(try await SampleTest.run(server, #"{ create: "a" }"#)))
        let different = try await SampleTest.run(server, #"{ create: "a", capped: true, size: 1000 }"#)
        #expect(different["code"] == .int32(48))
        #expect(different["errmsg"]?.stringValue?.hasPrefix("namespace test.a already exists, but with different options:") == true)
        let noSize = try await SampleTest.run(server, #"{ create: "c", capped: true }"#)
        #expect(Self.error(noSize) == "72 InvalidOptions the 'size' field is required when 'capped' is true")
        let badName = try await SampleTest.run(server, #"{ create: "a$b" }"#)
        #expect(badName["code"] == .int32(73))

        let renamedOutsideAdmin = try await SampleTest.run(server, #"{ renameCollection: "test.a", to: "test.c" }"#)
        #expect(Self.error(renamedOutsideAdmin) == "13 Unauthorized renameCollection may only be run against the admin database.")
        let exists = try await SampleTest.run(server, #"{ renameCollection: "test.a", to: "test.b" }"#, on: "admin")
        #expect(Self.error(exists) == "48 NamespaceExists target namespace exists")
        let missing = try await SampleTest.run(server, #"{ renameCollection: "test.nope", to: "test.c" }"#, on: "admin")
        #expect(Self.error(missing) == "26 NamespaceNotFound Source collection test.nope does not exist")
        #expect(SampleTest.isOK(try await SampleTest.run(server, #"{ renameCollection: "test.a", to: "test.b", dropTarget: true }"#, on: "admin")))
        #expect(SampleTest.batch(try await SampleTest.run(server, #"{ find: "b" }"#)) == [["_id": .int32(1)]])
        #expect(SampleTest.isOK(try await SampleTest.run(server, #"{ renameCollection: "test.b", to: "other.moved" }"#, on: "admin")))
        #expect(SampleTest.batch(try await SampleTest.run(server, #"{ find: "moved" }"#, on: "other")) == [["_id": .int32(1)]])

        let dropped = try await SampleTest.run(server, #"{ drop: "moved" }"#, on: "other")
        #expect(dropped == ["nIndexesWas": .int32(1), "ns": .string("other.moved"), "ok": .double(1)])
        // MongoDB 7.0 and later drop a missing collection without complaint.
        #expect(try await SampleTest.run(server, #"{ drop: "moved" }"#, on: "other") == ["ok": .double(1)])
        let databases = try await SampleTest.run(server, "{ listDatabases: 1, nameOnly: true }", on: "admin")
        #expect(databases["databases"] == .array([]))
        _ = try await SampleTest.run(server, #"{ insert: "x", documents: [{}] }"#, on: "scratch")
        #expect(try await SampleTest.run(server, "{ dropDatabase: 1 }", on: "scratch") == ["ok": .double(1)])
        #expect(try await SampleTest.run(server, "{ dropDatabase: 1 }", on: "scratch") == ["ok": .double(1)])
    }

    @Test("createIndexes, listIndexes and dropIndexes, with MongoDB's conflicts and errors")
    func indexes() async throws {
        let server = try SampleTest.server(collections: ["c": ["{ _id: 1, a: 1 }", "{ _id: 2, a: 1 }"]])
        let created = try await SampleTest.run(server, #"{ createIndexes: "c", indexes: [{ key: { a: 1, b: -1 }, name: "a_1_b_-1" }] }"#)
        #expect(created == ["numIndexesBefore": .int32(1), "numIndexesAfter": .int32(2), "createdCollectionAutomatically": .bool(false), "ok": .double(1)])
        let again = try await SampleTest.run(server, #"{ createIndexes: "c", indexes: [{ key: { a: 1, b: -1 }, name: "a_1_b_-1" }] }"#)
        #expect(again["note"] == .string("all indexes already exist"))
        let sameName = try await SampleTest.run(server, #"{ createIndexes: "c", indexes: [{ key: { z: 1 }, name: "a_1_b_-1" }] }"#)
        #expect(sameName["code"] == .int32(86))
        let sameKey = try await SampleTest.run(server, #"{ createIndexes: "c", indexes: [{ key: { a: 1, b: -1 }, name: "other" }] }"#)
        #expect(Self.error(sameKey) == "85 IndexOptionsConflict Index already exists with a different name: a_1_b_-1")
        let duplicates = try await SampleTest.run(server, #"{ createIndexes: "c", indexes: [{ key: { a: 1 }, name: "a_1", unique: true }] }"#)
        #expect(duplicates["code"] == .int32(11000))
        #expect(duplicates["errmsg"]?.stringValue?.hasSuffix("E11000 duplicate key error collection: test.c index: a_1 dup key: { a: 1 }") == true)
        let automatic = try await SampleTest.run(server, #"{ createIndexes: "fresh", indexes: [{ key: { when: -1 }, name: "when_-1" }] }"#)
        #expect(automatic["createdCollectionAutomatically"] == .bool(true))

        let listed = try await SampleTest.run(server, #"{ listIndexes: "c", cursor: {} }"#)
        #expect(SampleTest.batch(listed) == [
            ["v": .int32(2), "key": .document(["_id": .int32(1)]), "name": .string("_id_")],
            ["v": .int32(2), "key": .document(["a": .int32(1), "b": .int32(-1)]), "name": .string("a_1_b_-1")],
        ])
        #expect(Self.error(try await SampleTest.run(server, #"{ listIndexes: "nope" }"#)) == "26 NamespaceNotFound ns does not exist: test.nope")
        #expect(Self.error(try await SampleTest.run(server, #"{ dropIndexes: "c", index: "zzz" }"#)) == "27 IndexNotFound index not found with name [zzz]")
        #expect(Self.error(try await SampleTest.run(server, #"{ dropIndexes: "c", index: "_id_" }"#)) == "72 InvalidOptions cannot drop _id index")
        #expect(try await SampleTest.run(server, #"{ dropIndexes: "c", index: "a_1_b_-1" }"#) == ["nIndexesWas": .int32(2), "ok": .double(1)])
        _ = try await SampleTest.run(server, #"{ createIndexes: "c", indexes: [{ key: { x: 1 }, name: "x_1" }, { key: { y: 1 }, name: "y_1" }] }"#)
        let all = try await SampleTest.run(server, #"{ dropIndexes: "c", index: "*" }"#)
        #expect(all == ["nIndexesWas": .int32(3), "msg": .string("non-_id indexes dropped for collection"), "ok": .double(1)])
    }

    // MARK: Cursors

    @Test("find pages through results with getMore until the cursor is exhausted; killCursors closes one early")
    func cursorPaging() async throws {
        let server = try SampleTest.server(collections: ["n": (1...250).map { "{ _id: \($0), even: \($0 % 2 == 0) }" }])
        let first = try await SampleTest.run(server, #"{ find: "n", filter: { even: true }, sort: { _id: -1 }, batchSize: 50 }"#)
        var ids = SampleTest.batch(first).compactMap { $0["_id"]?.exactInteger }
        let cursor = try #require(SampleTest.cursorID(first))
        #expect(cursor != 0)
        #expect(ids.count == 50)
        var next = cursor
        var rounds = 0
        while next != 0 {
            let reply = await SampleTest.run(server, ["getMore": .int64(next), "collection": .string("n"), "batchSize": .int32(30)])
            #expect(reply["cursor"]?.documentValue?["ns"] == .string("test.n"))
            ids += SampleTest.batch(reply).compactMap { $0["_id"]?.exactInteger }
            next = try #require(SampleTest.cursorID(reply))
            rounds += 1
        }
        #expect(ids == Array(stride(from: 250, through: 2, by: -2)))
        #expect(rounds == 3)
        let gone = await SampleTest.run(server, ["getMore": .int64(cursor), "collection": .string("n")])
        #expect(Self.error(gone) == "43 CursorNotFound cursor id \(cursor) not found")

        // The results fit the first batch: no cursor.
        let small = try await SampleTest.run(server, #"{ find: "n", filter: { _id: { $lte: 3 } }, limit: 3, batchSize: 4 }"#)
        #expect(SampleTest.cursorID(small) == 0)
        #expect(SampleTest.batch(small).count == 3)
        // The default first batch is 101 documents.
        let defaults = try await SampleTest.run(server, #"{ find: "n" }"#)
        #expect(SampleTest.batch(defaults).count == 101)
        let open = try #require(SampleTest.cursorID(defaults))
        let wrongNamespace = await SampleTest.run(server, ["getMore": .int64(open), "collection": .string("other")])
        #expect(Self.error(wrongNamespace) == "13 Unauthorized Requested getMore on namespace 'test.other', but cursor belongs to a different namespace test.n")
        let int32ID = await SampleTest.run(server, ["getMore": .int32(1), "collection": .string("n")])
        #expect(Self.error(int32ID) == "14 TypeMismatch BSON field 'getMore.getMore' is the wrong type 'int', expected type 'long'")
        let killed = await SampleTest.run(server, ["killCursors": .string("n"), "cursors": .array([.int64(open), .int64(42)])])
        #expect(killed == [
            "cursorsKilled": .array([.int64(open)]), "cursorsNotFound": .array([.int64(42)]), "cursorsAlive": .array([]),
            "cursorsUnknown": .array([]), "ok": .double(1),
        ])
        // singleBatch closes the cursor after the first batch.
        let single = try await SampleTest.run(server, #"{ find: "n", batchSize: 5, singleBatch: true }"#)
        #expect(SampleTest.cursorID(single) == 0)
        #expect(SampleTest.batch(single).count == 5)
    }

    @Test("find applies filter, sort, skip, limit and projection; refuses negative counts and unknown hints")
    func find() async throws {
        let server = try SampleTest.server(collections: ["pets": [
            #"{ _id: 1, name: "Biscuit", kg: 7.5, tags: ["pug", "snorer"] }"#, #"{ _id: 2, name: "Waffles", kg: 9.1, tags: ["pug"] }"#,
            #"{ _id: 3, name: "Noodle", kg: 4.2, tags: ["beagle"] }"#, #"{ _id: 4, name: "Mochi", kg: 6.0 }"#,
        ]])
        let reply = try await SampleTest.run(server, #"{ find: "pets", filter: { kg: { $gt: 5 } }, sort: { kg: -1 }, skip: 1, limit: 2, projection: { _id: 0, name: 1 } }"#)
        #expect(SampleTest.batch(reply) == [["name": .string("Biscuit")], ["name": .string("Mochi")]])
        let positional = try await SampleTest.run(server, #"{ find: "pets", filter: { tags: "snorer" }, projection: { "tags.$": 1 } }"#)
        #expect(SampleTest.batch(positional) == [try SampleTest.document(#"{ _id: 1, tags: ["snorer"] }"#)])
        let natural = try await SampleTest.run(server, #"{ find: "pets", sort: { $natural: -1 }, projection: { _id: 1 } }"#)
        #expect(SampleTest.batch(natural).compactMap { $0["_id"]?.exactInteger } == [4, 3, 2, 1])
        #expect(Self.error(try await SampleTest.run(server, #"{ find: "pets", limit: -2 }"#)) == "2 BadValue BSON field 'limit' value must be >= 0, actual value '-2'")
        #expect(Self.error(try await SampleTest.run(server, #"{ find: "pets", filter: 1 }"#)) == "14 TypeMismatch BSON field 'find.filter' is the wrong type 'int', expected type 'object'")
        let hint = try await SampleTest.run(server, #"{ find: "pets", hint: "nope_1" }"#)
        #expect(hint["code"] == .int32(2))
        let missingPosition = try await SampleTest.run(server, #"{ find: "pets", projection: { "tags.$": 1 } }"#)
        #expect(Self.error(missingPosition) == "51246 Location51246 Executor error during find command: test.pets :: caused by :: positional operator '.$' couldn't find a matching element in the array")
        let nothing = try await SampleTest.run(server, #"{ find: "missing" }"#)
        #expect(SampleTest.batch(nothing).isEmpty && SampleTest.cursorID(nothing) == 0)
        let invalidFilter = try await SampleTest.run(server, #"{ find: "pets", filter: { $where: "1" } }"#)
        #expect(Self.error(invalidFilter) == "2 BadValue PuggleDB's sample server can't run $where")
    }

    @Test("count and distinct")
    func countAndDistinct() async throws {
        let server = try SampleTest.server(collections: ["d": [
            #"{ a: "b" }"#, "{ a: 3 }", #"{ a: [2, "a", [1]] }"#, "{ a: null }", "{ a: 1.0 }", "{}", "{ a: { x: 1 } }", "{ a: NumberLong(3) }",
        ]])
        #expect(try await SampleTest.run(server, #"{ count: "d", query: {} }"#) == ["n": .int32(8), "ok": .double(1)])
        #expect(try await SampleTest.run(server, #"{ count: "d", query: { a: { $type: "number" } }, skip: 1, limit: -1 }"#)["n"] == .int32(1))
        #expect(try await SampleTest.run(server, #"{ count: "nope" }"#)["n"] == .int32(0))
        // As mongo:8.0 answered: array elements count separately, missing is left out, values come sorted.
        let distinct = try await SampleTest.run(server, #"{ distinct: "d", key: "a" }"#)
        #expect(distinct == ["values": try SampleTest.value(#"[null, 1.0, 2, 3, "a", "b", { x: 1 }, [1]]"#), "ok": .double(1)])
    }

    @Test("aggregate returns a cursor; needs the cursor option; runs on views and with $collStats")
    func aggregate() async throws {
        let server = try SampleTest.server(collections: ["o": ["{ _id: 1, c: \"a\", t: 5 }", "{ _id: 2, c: \"b\", t: 7 }", "{ _id: 3, c: \"a\", t: 1 }"]])
        let reply = try await SampleTest.run(server, #"{ aggregate: "o", pipeline: [{ $group: { _id: "$c", total: { $sum: "$t" } } }, { $sort: { total: -1 } }], cursor: { batchSize: 1 } }"#)
        #expect(SampleTest.batch(reply) == [["_id": .string("b"), "total": .int32(7)]])
        let cursor = try #require(SampleTest.cursorID(reply))
        let rest = await SampleTest.run(server, ["getMore": .int64(cursor), "collection": .string("o")])
        #expect(SampleTest.batch(rest) == [["_id": .string("a"), "total": .int32(6)]])
        #expect(SampleTest.cursorID(rest) == 0)
        let noCursor = try await SampleTest.run(server, #"{ aggregate: "o", pipeline: [] }"#)
        #expect(Self.error(noCursor) == "9 FailedToParse The 'cursor' option is required, except for aggregate with the explain argument")
        let runtime = try await SampleTest.run(server, #"{ aggregate: "o", pipeline: [{ $project: { x: { $divide: [1, "$c"] } } }], cursor: {} }"#)
        #expect(Self.error(runtime) == "14 TypeMismatch PlanExecutor error during aggregation :: caused by :: $divide only supports numeric types, not int and string")
        let stats = try await SampleTest.run(server, #"{ aggregate: "o", pipeline: [{ $collStats: { storageStats: {}, count: {} } }], cursor: {} }"#)
        let statistics = try #require(SampleTest.batch(stats).first)
        #expect(statistics["ns"] == .string("test.o"))
        #expect(statistics["count"] == .int32(3))
        #expect(statistics["storageStats"]?.documentValue?["count"] == .int32(3))
        let documents = try await SampleTest.run(server, #"{ aggregate: 1, pipeline: [{ $documents: [{ a: 1 }] }], cursor: {} }"#)
        #expect(SampleTest.batch(documents) == [["a": .int32(1)]])
        #expect(documents["cursor"]?.documentValue?["ns"] == .string("test.$cmd.aggregate"))
    }

    // MARK: Writes

    @Test("insert puts a new ObjectId first, moves _id to the front, and reports duplicates per document")
    func insert() async throws {
        let server = try SampleTest.server(collections: ["w": ["{ _id: 1 }"]])
        let reply = try await SampleTest.run(server, #"{ insert: "w", documents: [{ name: "Doug" }, { name: "Frank", _id: 7 }] }"#)
        #expect(reply == ["n": .int32(2), "ok": .double(1)])
        let stored = SampleTest.batch(try await SampleTest.run(server, #"{ find: "w", filter: { name: { $exists: true } } }"#))
        #expect(stored.map(\.keys) == [["_id", "name"], ["_id", "name"]])
        guard case .objectId(let generated)? = stored[0]["_id"] else {
            Issue.record("Expected a generated ObjectId")
            return
        }
        #expect(generated.creationDate == SampleTest.fixedDate)
        #expect(generated.hex == String(format: "%08x", 1_793_620_800) + "507567676c0a0000")

        let unordered = try await SampleTest.run(server, #"""
            { insert: "w", ordered: false, documents: [{ _id: 1 }, { _id: 2 }, { _id: 2.0 }, { _id: NumberLong(7) }, { _id: [1] }] }
            """#)
        #expect(unordered["n"] == .int32(1))
        let errorsValues = unordered["writeErrors"]?.arrayValue?.compactMap(\.documentValue)
        let errors = try #require(errorsValues)
        #expect(errors.map { $0["index"] } == [.int32(0), .int32(2), .int32(3), .int32(4)])
        #expect(errors[0] == [
            "index": .int32(0), "code": .int32(11000),
            "errmsg": .string("E11000 duplicate key error collection: test.w index: _id_ dup key: { _id: 1 }"),
            "keyPattern": .document(["_id": .int32(1)]), "keyValue": .document(["_id": .int32(1)]),
        ])
        #expect(errors[1]["errmsg"] == .string("E11000 duplicate key error collection: test.w index: _id_ dup key: { _id: 2.0 }"))
        #expect(errors[3] == ["index": .int32(4), "code": .int32(53), "errmsg": .string("The '_id' value cannot be of type array")])

        let ordered = try await SampleTest.run(server, #"{ insert: "w", documents: [{ _id: 10 }, { _id: 1 }, { _id: 11 }] }"#)
        #expect(ordered["n"] == .int32(1))
        #expect(ordered["writeErrors"]?.arrayValue?.count == 1)
        #expect(try await SampleTest.run(server, #"{ count: "w", query: { _id: 11 } }"#)["n"] == .int32(0))
    }

    @Test("Unique secondary indexes refuse duplicates on insert, update and upsert; sparse and partial ones skip documents")
    func uniqueIndexes() async throws {
        let server = try SampleTest.server(collections: ["u": [#"{ _id: 1, email: "ava@example.com" }"#, #"{ _id: 2, email: "liam@example.com" }"#]],
                                           indexes: ["u": [["key": .document(["email": .int32(1)]), "name": .string("email_1"), "unique": .bool(true)]]])
        let duplicate = try await SampleTest.run(server, #"{ insert: "u", documents: [{ _id: 3, email: "ava@example.com" }] }"#)
        let error = try #require(duplicate["writeErrors"]?.arrayValue?.first?.documentValue)
        #expect(error["errmsg"] == .string(#"E11000 duplicate key error collection: test.u index: email_1 dup key: { email: "ava@example.com" }"#))
        #expect(error["keyPattern"] == .document(["email": .int32(1)]))
        let update = try await SampleTest.run(server, #"{ update: "u", updates: [{ q: { _id: 2 }, u: { $set: { email: "ava@example.com" } } }] }"#)
        #expect(update["writeErrors"]?.arrayValue?.first?.documentValue?["code"] == .int32(11000))
        #expect(update["nModified"] == .int32(0))
        let findAndModify = try await SampleTest.run(server, #"{ findAndModify: "u", query: { _id: 2 }, update: { $set: { email: "ava@example.com" } } }"#)
        #expect(findAndModify["code"] == .int32(11000))
        #expect(findAndModify["codeName"] == .string("DuplicateKey"))
        #expect(findAndModify["keyValue"] == .document(["email": .string("ava@example.com")]))
        // Missing emails are null keys: only one document may lack one.
        #expect(try await SampleTest.run(server, #"{ insert: "u", documents: [{ _id: 4 }] }"#)["n"] == .int32(1))
        #expect(try await SampleTest.run(server, #"{ insert: "u", documents: [{ _id: 5 }] }"#)["writeErrors"] != nil)

        _ = try await SampleTest.run(server, #"{ createIndexes: "s", indexes: [{ key: { chip: 1 }, name: "chip_1", unique: true, sparse: true }] }"#)
        #expect(try await SampleTest.run(server, #"{ insert: "s", documents: [{ _id: 1 }, { _id: 2 }, { _id: 3, chip: "x" }] }"#)["n"] == .int32(3))
        _ = try await SampleTest.run(server, #"{ createIndexes: "p", indexes: [{ key: { chip: 1 }, name: "chip_1", unique: true, partialFilterExpression: { chip: { $type: "string" } } }] }"#)
        #expect(try await SampleTest.run(server, #"{ insert: "p", documents: [{ _id: 1, chip: null }, { _id: 2, chip: null }] }"#)["n"] == .int32(2))
    }

    @Test("update reports n, nModified, upserted and writeErrors; changes made before a failure stay")
    func update() async throws {
        let server = try SampleTest.server(collections: ["u": ["{ _id: 1, a: 1 }", #"{ _id: 2, a: "x" }"#, "{ _id: 3, a: 2 }"]])
        let reply = try await SampleTest.run(server, #"""
            { update: "u", updates: [
                { q: { _id: 1 }, u: { $set: { a: 1 } } },
                { q: { _id: 3 }, u: { $inc: { a: 1 } } },
                { q: { _id: 9 }, u: { $set: { b: 1 } }, upsert: true },
                { q: { _id: 1 }, u: { b: 2 } } ] }
            """#)
        #expect(reply == [
            "n": .int32(4), "upserted": .array([.document(["index": .int32(2), "_id": .int32(9)])]), "nModified": .int32(2), "ok": .double(1),
        ])
        #expect(SampleTest.batch(try await SampleTest.run(server, #"{ find: "u", filter: { _id: { $in: [1, 9] } } }"#)) == [
            ["_id": .int32(1), "b": .int32(2)], ["_id": .int32(9), "b": .int32(1)],
        ])
        // As on a real server: the first document stays incremented, the statement reports nothing.
        let failing = try await SampleTest.run(server, #"{ update: "u", updates: [{ q: { _id: { $lte: 3 } }, u: { $inc: { a: 10 } }, multi: true }] }"#)
        #expect(failing == [
            "n": .int32(0),
            "writeErrors": .array([.document([
                "index": .int32(0), "code": .int32(14),
                "errmsg": .string("Cannot apply $inc to a value of non-numeric type. {_id: 2} has the field 'a' of non-numeric type string"),
            ])]),
            "nModified": .int32(0), "ok": .double(1),
        ])
        #expect(SampleTest.batch(try await SampleTest.run(server, #"{ find: "u", filter: { _id: 1 } }"#)) == [["_id": .int32(1), "b": .int32(2), "a": .int32(10)]])
        let multiReplacement = try await SampleTest.run(server, #"{ update: "u", updates: [{ q: {}, u: { a: 1 }, multi: true }] }"#)
        #expect(multiReplacement["writeErrors"]?.arrayValue?.first?.documentValue?["errmsg"] == .string("multi update is not supported for replacement-style update"))
        let upsertedID = try await SampleTest.run(server, #"{ update: "u", updates: [{ q: { name: "new" }, u: { $set: { x: 1 } }, upsert: true }] }"#)
        let upserted = try #require(upsertedID["upserted"]?.arrayValue?.first?.documentValue?["_id"])
        #expect(upserted.type == .objectId)
        let found = SampleTest.batch(try await SampleTest.run(server, #"{ find: "u", filter: { name: "new" } }"#))
        #expect(found == [["_id": upserted, "name": .string("new"), "x": .int32(1)]])
    }

    @Test("delete removes one or every match; a limit other than 0 or 1 is refused")
    func delete() async throws {
        let server = try SampleTest.server(collections: ["d": (1...6).map { "{ _id: \($0), big: \($0 > 3) }" }])
        #expect(try await SampleTest.run(server, #"{ delete: "d", deletes: [{ q: { big: true }, limit: 1 }] }"#) == ["n": .int32(1), "ok": .double(1)])
        #expect(try await SampleTest.run(server, #"{ delete: "d", deletes: [{ q: { big: true }, limit: 0 }] }"#) == ["n": .int32(2), "ok": .double(1)])
        #expect(try await SampleTest.run(server, #"{ count: "d" }"#)["n"] == .int32(3))
        let invalid = try await SampleTest.run(server, #"{ delete: "d", deletes: [{ q: {}, limit: 2 }] }"#)
        #expect(Self.error(invalid) == "9 FailedToParse The limit field in delete objects must be 0 or 1. Got 2")
    }

    @Test("findAndModify updates, upserts and removes, returning the old or new document")
    func findAndModify() async throws {
        let server = try SampleTest.server(collections: ["f": ["{ _id: 1, n: 1 }", "{ _id: 2, n: 5 }"]])
        let updated = try await SampleTest.run(server, #"{ findAndModify: "f", query: {}, sort: { n: -1 }, update: { $inc: { n: 1 } }, new: true, fields: { n: 1, _id: 0 } }"#)
        #expect(updated == ["lastErrorObject": .document(["n": .int32(1), "updatedExisting": .bool(true)]), "value": .document(["n": .int32(6)]), "ok": .double(1)])
        let old = try await SampleTest.run(server, #"{ findAndModify: "f", query: { _id: 1 }, update: { $set: { n: 0 } } }"#)
        #expect(old["value"] == .document(["_id": .int32(1), "n": .int32(1)]))
        let upsert = try await SampleTest.run(server, #"{ findAndModify: "f", query: { _id: 99 }, update: { $set: { n: 9 } }, upsert: true }"#)
        #expect(upsert == ["lastErrorObject": .document(["n": .int32(1), "updatedExisting": .bool(false), "upserted": .int32(99)]), "value": .null, "ok": .double(1)])
        let none = try await SampleTest.run(server, #"{ findAndModify: "f", query: { _id: 1000 }, update: { $set: { n: 1 } } }"#)
        #expect(none == ["lastErrorObject": .document(["n": .int32(0), "updatedExisting": .bool(false)]), "value": .null, "ok": .double(1)])
        let removed = try await SampleTest.run(server, #"{ findAndModify: "f", query: { _id: 99 }, remove: true }"#)
        #expect(removed == ["lastErrorObject": .document(["n": .int32(1)]), "value": .document(["_id": .int32(99), "n": .int32(9)]), "ok": .double(1)])
        #expect(Self.error(try await SampleTest.run(server, #"{ findAndModify: "f", query: {}, remove: true, update: { $set: { a: 1 } } }"#))
            == "9 FailedToParse Cannot specify both an update and remove=true")
        #expect(Self.error(try await SampleTest.run(server, #"{ findAndModify: "f", query: {} }"#))
            == "9 FailedToParse Either an update or remove=true must be specified")
    }

    // MARK: Views

    @Test("Views run their pipeline before find, count, distinct and aggregate, and refuse writes")
    func views() async throws {
        let server = try SampleTest.server(collections: ["l1": ["{ _id: 1, k: 1 }", "{ _id: 2 }", "{ _id: 3, k: null }", "{ _id: 4, k: [1, 2] }"]])
        _ = try await SampleTest.run(server, #"{ create: "vw", viewOn: "l1", pipeline: [{ $match: { k: { $exists: true } } }, { $project: { k: 1, extra: "yes" } }] }"#)
        // As mongo:8.0 answered.
        let found = try await SampleTest.run(server, #"{ find: "vw", filter: { k: 1 }, projection: { extra: 1 }, sort: { _id: -1 } }"#)
        #expect(SampleTest.batch(found) == [["_id": .int32(4), "extra": .string("yes")], ["_id": .int32(1), "extra": .string("yes")]])
        #expect(found["cursor"]?.documentValue?["ns"] == .string("test.vw"))
        #expect(try await SampleTest.run(server, #"{ count: "vw", query: {} }"#)["n"] == .int32(3))
        #expect(try await SampleTest.run(server, #"{ distinct: "vw", key: "k" }"#)["values"] == .array([.null, .int32(1), .int32(2)]))
        _ = try await SampleTest.run(server, #"{ create: "vw2", viewOn: "vw", pipeline: [{ $match: { k: null } }] }"#)
        #expect(SampleTest.batch(try await SampleTest.run(server, #"{ find: "vw2" }"#)) == [["_id": .int32(3), "k": .null, "extra": .string("yes")]])

        let insert = try await SampleTest.run(server, #"{ insert: "vw", documents: [{ a: 1 }] }"#)
        #expect(insert == [
            "n": .int32(0),
            "writeErrors": .array([.document(["index": .int32(0), "code": .int32(166), "errmsg": .string("Namespace test.vw is a view, not a collection")])]),
            "ok": .double(1),
        ])
        let update = try await SampleTest.run(server, #"{ update: "vw", updates: [{ q: {}, u: { $set: { a: 1 } } }] }"#)
        #expect(update["nModified"] == .int32(0))
        #expect(update["writeErrors"]?.arrayValue?.first?.documentValue?["code"] == .int32(166))
        #expect(Self.error(try await SampleTest.run(server, #"{ collStats: "vw" }"#)) == "166 CommandNotSupportedOnView Namespace test.vw is a view, not a collection")
        #expect(Self.error(try await SampleTest.run(server, #"{ listIndexes: "vw" }"#)) == "166 CommandNotSupportedOnView Namespace test.vw is a view, not a collection")
        #expect(try await SampleTest.run(server, #"{ drop: "vw2" }"#) == ["ns": .string("test.vw2"), "ok": .double(1)])
        #expect(SampleTest.batch(try await SampleTest.run(server, #"{ find: "system.views" }"#)).count == 1)
    }

    // MARK: Explain

    @Test("explain shows a COLLSCAN, or a FETCH over an IXSCAN when an index's first field is in the filter")
    func explain() async throws {
        let server = try SampleTest.server(collections: ["ag": (1...20).map { "{ _id: \($0), g: \"\($0 % 2 == 0 ? "a" : "b")\", v: \($0) }" }],
                                           indexes: ["ag": [["key": .document(["g": .int32(1), "v": .int32(-1)]), "name": .string("g_1_v_-1")]]])
        let scan = try await SampleTest.run(server, #"{ explain: { find: "ag", filter: { v: { $gt: 15 } }, sort: { v: -1 }, skip: 1, limit: 2, projection: { v: 1 } }, verbosity: "executionStats" }"#)
        #expect(scan["explainVersion"] == .string("1"))
        let planner = try #require(scan["queryPlanner"]?.documentValue)
        #expect(planner["namespace"] == .string("test.ag"))
        #expect(planner["parsedQuery"] == .document(try SampleTest.document("{ v: { $gt: 15 } }")))
        let winning = try #require(planner["winningPlan"]?.documentValue)
        #expect(winning["isCached"] == .bool(false))
        #expect(winning["stage"] == .string("PROJECTION_SIMPLE"))
        let skip = try #require(winning["inputStage"]?.documentValue)
        #expect(skip["stage"] == .string("SKIP"))
        let sort = try #require(skip["inputStage"]?.documentValue)
        #expect(sort["stage"] == .string("SORT"))
        #expect(sort["limitAmount"] == .int32(3))
        #expect(sort["inputStage"]?.documentValue?["stage"] == .string("COLLSCAN"))
        let stats = try #require(scan["executionStats"]?.documentValue)
        #expect(stats["executionSuccess"] == .bool(true))
        #expect(stats["nReturned"] == .int32(2))
        #expect(stats["totalDocsExamined"] == .int32(20))
        #expect(stats["totalKeysExamined"] == .int32(0))
        #expect(stats["executionTimeMillis"]?.type == .int32)
        #expect(stats["executionStages"]?.documentValue?["stage"] == .string("PROJECTION_SIMPLE"))
        #expect(scan["serverInfo"]?.documentValue?["version"] == .string("8.0.4"))
        #expect(scan["command"]?.documentValue?["$db"] == .string("test"))

        let indexed = try await SampleTest.run(server, #"{ explain: { find: "ag", filter: { g: "a", v: { $gt: 0 } } }, verbosity: "queryPlanner" }"#)
        #expect(indexed["executionStats"] == nil)
        let fetch = try #require(indexed["queryPlanner"]?.documentValue?["winningPlan"]?.documentValue)
        #expect(fetch["stage"] == .string("FETCH"))
        let ixscan = try #require(fetch["inputStage"]?.documentValue)
        #expect(ixscan["stage"] == .string("IXSCAN"))
        #expect(ixscan["indexName"] == .string("g_1_v_-1"))
        #expect(ixscan["keyPattern"] == .document(["g": .int32(1), "v": .int32(-1)]))
        // As mongo:8.0 printed them.
        #expect(ixscan["indexBounds"] == .document(["g": .array([.string(#"["a", "a"]"#)]), "v": .array([.string("[inf.0, 0)")])]))
        #expect(indexed["queryPlanner"]?.documentValue?["parsedQuery"] == .document(try SampleTest.document(#"{ $and: [{ g: { $eq: "a" } }, { v: { $gt: 0 } }] }"#)))

        let aggregate = try await SampleTest.run(server, #"{ explain: { aggregate: "ag", pipeline: [{ $match: { g: "a" } }, { $group: { _id: "$g", n: { $sum: 1 } } }], cursor: {} }, verbosity: "executionStats" }"#)
        let stagesValues = aggregate["stages"]?.arrayValue?.compactMap(\.documentValue)
        let stages = try #require(stagesValues)
        #expect(stages.count == 2)
        #expect(stages[0]["$cursor"]?.documentValue?["queryPlanner"] != nil)
        #expect(stages[0]["nReturned"] == .int32(10))
        #expect(stages[1]["$group"] != nil)
        #expect(stages[1]["nReturned"] == .int32(1))

        let count = try await SampleTest.run(server, #"{ explain: { count: "ag", query: {} }, verbosity: "queryPlanner" }"#)
        #expect(count["queryPlanner"]?.documentValue?["winningPlan"]?.documentValue?["stage"] == .string("RECORD_STORE_FAST_COUNT"))
        let hinted = try await SampleTest.run(server, #"{ explain: { find: "ag", filter: { v: 3 }, hint: { $natural: 1 } }, verbosity: "queryPlanner" }"#)
        #expect(hinted["queryPlanner"]?.documentValue?["winningPlan"]?.documentValue?["stage"] == .string("COLLSCAN"))
        let byHint = try await SampleTest.run(server, #"{ explain: { find: "ag", filter: { v: 3 }, hint: "g_1_v_-1" }, verbosity: "queryPlanner" }"#)
        let hintedScan = byHint["queryPlanner"]?.documentValue?["winningPlan"]?.documentValue?["inputStage"]?.documentValue
        #expect(hintedScan?["indexBounds"] == .document(["g": .array([.string("[MinKey, MaxKey]")]), "v": .array([.string("[3, 3]")])]))
    }

    // MARK: Statistics

    @Test("collStats and dbStats estimate sizes from the documents' BSON sizes")
    func statistics() async throws {
        let server = try SampleTest.server(collections: ["s": (1...10).map { "{ _id: \($0), text: \"pug number \($0)\" }" }])
        let stats = try await SampleTest.run(server, #"{ collStats: "s" }"#)
        let size = try #require(stats["size"]?.exactInteger)
        #expect(size == (1...10).reduce(0) { $0 + BSONSize.of(["_id": .int32(Int32($1)), "text": .string("pug number \($1)")]) })
        #expect(stats["count"] == .int32(10))
        #expect(stats["avgObjSize"]?.exactInteger == size / 10)
        #expect(stats["nindexes"] == .int32(1))
        #expect(stats["capped"] == .bool(false))
        #expect(stats["indexSizes"]?.documentValue?.keys == ["_id_"])
        #expect(stats["storageSize"]?.exactInteger.map { $0 % 4096 == 0 } == true)
        let missing = try await SampleTest.run(server, #"{ collStats: "nope" }"#)
        #expect(missing["count"] == .int32(0))
        #expect(SampleTest.isOK(missing))
        let database = try await SampleTest.run(server, "{ dbStats: 1 }")
        #expect(database["db"] == .string("test"))
        #expect(database["collections"] == .int64(1))
        #expect(database["objects"] == .int64(10))
        #expect(database["dataSize"]?.exactInteger == size)
        #expect(database["indexes"] == .int64(1))
    }

    @Test("Capped collections keep their newest documents within max; time-series collections need their time field")
    func cappedAndTimeSeries() async throws {
        let server = try SampleTest.server()
        _ = try await SampleTest.run(server, #"{ create: "cap", capped: true, size: 100000, max: 3 }"#)
        for number in 1...5 { _ = await SampleTest.run(server, ["insert": .string("cap"), "documents": .array([.document(["_id": .int32(Int32(number))])])]) }
        #expect(SampleTest.batch(try await SampleTest.run(server, #"{ find: "cap" }"#)).compactMap { $0["_id"]?.exactInteger } == [3, 4, 5])
        _ = try await SampleTest.run(server, #"{ create: "ts", timeseries: { timeField: "at" } }"#)
        let missingTime = try await SampleTest.run(server, #"{ insert: "ts", documents: [{ v: 1 }] }"#)
        #expect(missingTime["writeErrors"]?.arrayValue?.first?.documentValue?["errmsg"] == .string("'at' must be present and contain a valid BSON UTC datetime value"))
        #expect(try await SampleTest.run(server, #"{ insert: "ts", documents: [{ at: ISODate("2026-11-02T00:00:00Z"), v: 1 }] }"#)["n"] == .int32(1))
        let noTimeField = try await SampleTest.run(server, #"{ create: "ts2", timeseries: { metaField: "m" } }"#)
        #expect(noTimeField["code"] == .int32(40414))
    }
}
