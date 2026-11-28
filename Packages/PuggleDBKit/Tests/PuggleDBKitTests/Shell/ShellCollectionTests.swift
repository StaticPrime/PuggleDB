import Foundation
import Testing
@testable import PuggleDBKit

/// The shell's collection and database methods against the in-memory server: what each returns, and what it changes.
@Suite("Shell collections and databases", .timeLimit(.minutes(1)))
struct ShellCollectionTests {
    private static let orders = [
        "{ _id: 1, status: \"shipped\", total: 30, items: [{ sku: \"a\", qty: 1 }, { sku: \"b\", qty: 5 }] }",
        "{ _id: 2, status: \"open\", total: 10, items: [] }",
        "{ _id: 3, status: \"shipped\", total: 20, items: [] }",
    ]

    private static func stored(_ server: InMemoryMongoServer, _ collection: String, database: String = "shop") async -> [BSONDocument] {
        await server.snapshot().first { $0.name == database }?.collections.first { $0.name == collection }?.documents ?? []
    }

    /// Runs `script` and returns its last result's text, failing the test when the run fails.
    private static func value(_ shell: MongoShell, _ script: String, sourceLocation: SourceLocation = #_sourceLocation) async -> String? {
        let run = await ShellTest.run(shell, script)
        #expect(run.failure == nil, "\(run.failure?.message ?? "")", sourceLocation: sourceLocation)
        guard case .value(let text)? = run.results.last else {
            Issue.record("No value in \(run.results)", sourceLocation: sourceLocation)
            return nil
        }
        return text
    }

    private static func documents(_ shell: MongoShell, _ script: String, sourceLocation: SourceLocation = #_sourceLocation) async -> [BSONDocument]? {
        let run = await ShellTest.run(shell, script)
        #expect(run.failure == nil, "\(run.failure?.message ?? "")", sourceLocation: sourceLocation)
        guard case .documents(let documents)? = run.results.last else {
            Issue.record("No documents in \(run.results)", sourceLocation: sourceLocation)
            return nil
        }
        return documents
    }

    // MARK: Inserts

    @Test("insertOne and insertMany answer like the MongoDB shell; a new _id goes first and onto the document itself")
    func inserts() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await Self.value(shell, "db.people.insertOne({ _id: 1, name: \"Ada\" })") == "{ acknowledged: true, insertedId: 1 }")
            #expect(await Self.value(shell, "db.people.insertMany([{ _id: 2 }, { _id: \"g\" }])") == "{ acknowledged: true, insertedIds: { \"0\": 2, \"1\": \"g\" } }")
            #expect(await Self.value(shell, "var p = { name: \"Grace\" }; db.people.insertOne(p); p._id instanceof ObjectId") == "true")
        }
        let people = await Self.stored(server, "people")
        #expect(people.count == 4)
        #expect(people.last?.keys == ["_id", "name"])
        if case .objectId? = people.last?["_id"] {} else { Issue.record("The new _id isn't an ObjectId: \(String(describing: people.last))") }
    }

    @Test("Duplicate keys fail with the server's E11000 error; an ordered insertMany stops there, an unordered one goes on")
    func insertErrors() async throws {
        let server = try ShellTest.server(["people": ["{ _id: 1 }"]])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let one = await ShellTest.run(shell, "db.people.insertOne({ _id: 1 })")
            #expect(one.failure?.kind == .server)
            #expect(one.failure?.message == "E11000 duplicate key error collection: shop.people index: _id_ dup key: { _id: 1 }")
            let ordered = await ShellTest.run(shell, "db.people.insertMany([{ _id: 2 }, { _id: 1 }, { _id: 3 }])")
            #expect(ordered.failure?.kind == .server)
            let unordered = await ShellTest.run(shell, """
                try { db.people.insertMany([{ _id: 4 }, { _id: 1 }, { _id: 5 }], { ordered: false }) }
                catch (e) { print(e.name, e.code, e.writeErrors.length, e.writeErrors[0].index, e.result.insertedCount, Object.keys(e.result.insertedIds).join(",")) }
                """)
            #expect(unordered.outputs == ["MongoBulkWriteError 11000 1 1 2 0,2"])
        }
        #expect(await Self.stored(server, "people").compactMap { $0["_id"]?.exactInteger } == [1, 2, 4, 5])
    }

    // MARK: Updates and deletes

    @Test("updateOne, updateMany and replaceOne report matched, modified and upserted counts as the MongoDB shell does")
    func updates() async throws {
        let server = try ShellTest.server(["orders": Self.orders])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await Self.value(shell, "db.orders.updateOne({ _id: 1 }, { $set: { status: \"done\" } })")
                == "{\n  acknowledged: true,\n  insertedId: null,\n  matchedCount: 1,\n  modifiedCount: 1,\n  upsertedCount: 0\n}")
            #expect(await Self.value(shell, "var r = db.orders.updateMany({ status: \"shipped\" }, { $inc: { total: 1 } }); [r.matchedCount, r.modifiedCount]") == "[1, 1]")
            #expect(await Self.value(shell, "var r = db.orders.updateOne({ _id: 9 }, { $set: { x: 1 } }, { upsert: true }); [r.insertedId, r.upsertedCount]") == "[9, 1]")
            #expect(await Self.value(shell, "db.orders.updateOne({ _id: 1 }, [{ $set: { doubled: { $multiply: [\"$total\", 2] } } }]).modifiedCount") == "1")
            #expect(await Self.value(shell, """
                db.orders.updateOne({ _id: 1 }, { $set: { "items.$[big].big": true } }, { arrayFilters: [{ "big.qty": { $gt: 2 } }] }).modifiedCount
                """) == "1")
            #expect(await Self.value(shell, "db.orders.replaceOne({ _id: 2 }, { status: \"replaced\" }).modifiedCount") == "1")
        }
        let orders = await Self.stored(server, "orders")
        #expect(orders.first { $0["_id"] == .int32(1) }?["doubled"] == .int32(60))
        #expect(orders.first { $0["_id"] == .int32(1) }?["items"] == .array([
            .document(["sku": .string("a"), "qty": .int32(1)]), .document(["sku": .string("b"), "qty": .int32(5), "big": .bool(true)]),
        ]))
        #expect(orders.first { $0["_id"] == .int32(2) } == ["_id": .int32(2), "status": .string("replaced")])
        #expect(orders.first { $0["_id"] == .int32(9) } == ["_id": .int32(9), "x": .int32(1)])
    }

    @Test("Updates without operators and replacements with them are refused before sending: catches a whole document replaced by accident")
    func updateMistakes() async throws {
        let server = try ShellTest.server(["orders": Self.orders])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let plain = await ShellTest.run(shell, "db.orders.updateOne({ _id: 1 }, { status: \"x\" })")
            #expect(plain.failure?.message == "updateOne()'s update must use operators such as $set, not the field “status”; to replace the whole document, use replaceOne()")
            let operators = await ShellTest.run(shell, "db.orders.replaceOne({ _id: 1 }, { $set: { a: 1 } })")
            #expect(operators.failure?.message == "replaceOne()'s replacement can't use update operators such as $set; use updateOne() for them")
            let noFilter = await ShellTest.run(shell, "db.orders.deleteMany()")
            #expect(noFilter.failure?.message == "deleteMany() needs a filter document, like { _id: 1 }; use {} for every document")
        }
        #expect(await Self.stored(server, "orders").count == 3)
    }

    @Test("deleteOne and deleteMany report how many documents they deleted")
    func deletes() async throws {
        let server = try ShellTest.server(["orders": Self.orders])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await Self.value(shell, "db.orders.deleteOne({ status: \"shipped\" })") == "{ acknowledged: true, deletedCount: 1 }")
            #expect(await Self.value(shell, "db.orders.deleteMany({})") == "{ acknowledged: true, deletedCount: 2 }")
        }
        #expect(await Self.stored(server, "orders").isEmpty)
    }

    @Test("findOneAndUpdate, findOneAndReplace and findOneAndDelete return the document before or after, with sort and projection")
    func findAndModify() async throws {
        let server = try ShellTest.server(["orders": Self.orders])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await Self.documents(shell, "db.orders.findOneAndUpdate({ status: \"shipped\" }, { $set: { seen: true } }, { sort: { total: 1 }, projection: { total: 1 } })")
                == [["_id": .int32(3), "total": .int32(20)]])
            #expect(await Self.documents(shell, "db.orders.findOneAndUpdate({ _id: 3 }, { $inc: { total: 1 } }, { returnDocument: \"after\", projection: { _id: 0, total: 1 } })")
                == [["total": .int32(21)]])
            #expect(await Self.documents(shell, "db.orders.findOneAndUpdate({ _id: 3 }, { $inc: { total: 1 } }, { returnNewDocument: true, projection: { total: 1 } })")
                == [["_id": .int32(3), "total": .int32(22)]])
            #expect(await Self.documents(shell, "db.orders.findOneAndReplace({ _id: 2 }, { status: \"new\" }, { returnDocument: \"after\" })")
                == [["_id": .int32(2), "status": .string("new")]])
            #expect(await Self.documents(shell, "db.orders.findOneAndDelete({ _id: 2 })") == [["_id": .int32(2), "status": .string("new")]])
            #expect(await Self.value(shell, "db.orders.findOneAndDelete({ _id: 2 })") == "null")
            #expect(await Self.documents(shell, "db.orders.findOneAndUpdate({ _id: 8 }, { $set: { a: 1 } }, { upsert: true, returnDocument: \"after\" })")
                == [["_id": .int32(8), "a": .int32(1)]])
        }
    }

    @Test("bulkWrite runs its operations in order and totals them like the MongoDB shell; a failure reports what was done")
    func bulkWrite() async throws {
        let server = try ShellTest.server(["orders": Self.orders])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let result = await Self.value(shell, """
                db.orders.bulkWrite([
                  { insertOne: { document: { _id: 4 } } },
                  { updateOne: { filter: { _id: 1 }, update: { $set: { a: 1 } } } },
                  { updateMany: { filter: { status: "shipped" }, update: { $set: { b: 1 } } } },
                  { replaceOne: { filter: { _id: 7 }, replacement: { c: 1 }, upsert: true } },
                  { deleteOne: { filter: { _id: 2 } } },
                  { insertOne: { document: { _id: 5 } } },
                ])
                """)
            #expect(result == """
                {
                  acknowledged: true,
                  insertedCount: 2,
                  insertedIds: {
                    "0": 4,
                    "5": 5
                  },
                  matchedCount: 3,
                  modifiedCount: 3,
                  deletedCount: 1,
                  upsertedCount: 1,
                  upsertedIds: {
                    "3": 7
                  }
                }
                """)
            let failure = await ShellTest.run(shell, """
                try { db.orders.bulkWrite([{ insertOne: { document: { _id: 6 } } }, { insertOne: { document: { _id: 6 } } }, { deleteMany: { filter: {} } }]) }
                catch (e) { print(e.name, e.writeErrors[0].index, e.result.insertedCount, e.result.deletedCount) }
                """)
            #expect(failure.outputs == ["MongoBulkWriteError 1 1 0"])
        }
        #expect(await Self.stored(server, "orders").compactMap { $0["_id"]?.exactInteger }.sorted() == [1, 3, 4, 5, 6, 7])
    }

    // MARK: Counting

    @Test("countDocuments, estimatedDocumentCount, count and distinct")
    func counting() async throws {
        let server = try ShellTest.server(["orders": Self.orders])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await Self.value(shell, "db.orders.countDocuments({ status: \"shipped\" })") == "2")
            #expect(await Self.value(shell, "db.orders.countDocuments({}, { skip: 1, limit: 1 })") == "1")
            #expect(await Self.value(shell, "db.empty.countDocuments()") == "0")
            #expect(await Self.value(shell, "db.orders.estimatedDocumentCount()") == "3")
            #expect(await Self.value(shell, "db.orders.count({ total: { $gt: 15 } })") == "2")
            #expect(await Self.value(shell, "db.orders.distinct(\"status\")") == "[\"open\", \"shipped\"]")
            #expect(await Self.value(shell, "db.orders.distinct(\"total\", { status: \"shipped\" })") == "[20, 30]")
            #expect(await Self.documents(shell, "db.orders.distinct(\"items\")")
                == [["sku": .string("a"), "qty": .int32(1)], ["sku": .string("b"), "qty": .int32(5)]])
        }
    }

    // MARK: Indexes and collections

    @Test("createIndex returns the index's name, as MongoDB names it; getIndexes, dropIndex and dropIndexes work on them")
    func indexes() async throws {
        let server = try ShellTest.server(["orders": Self.orders])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await Self.value(shell, "db.orders.createIndex({ status: 1, total: -1 })") == "status_1_total_-1")
            #expect(await Self.value(shell, "db.orders.createIndex({ total: 1 }, { unique: true, name: \"by_total\" })") == "by_total")
            #expect(await Self.value(shell, "db.orders.createIndexes([{ a: 1 }, { b: \"text\" }])") == "[\"a_1\", \"b_text\"]")
            let indexes = await Self.documents(shell, "db.orders.getIndexes()")
            #expect(indexes?.compactMap { $0["name"]?.stringValue } == ["_id_", "status_1_total_-1", "by_total", "a_1", "b_text"])
            #expect(indexes?.first { $0["name"] == .string("by_total") }?["unique"] == .bool(true))
            #expect(await Self.documents(shell, "db.orders.dropIndex(\"a_1\")") == [["nIndexesWas": .int32(5), "ok": .double(1)]])
            #expect(await Self.documents(shell, "db.orders.dropIndex({ status: 1, total: -1 })")?.first?["nIndexesWas"] == .int32(4))
            let missing = await ShellTest.run(shell, "db.orders.dropIndex(\"nope\")")
            #expect(missing.failure?.kind == .server)
            #expect(missing.failure?.message.hasPrefix("(27) ") == true)
            #expect(await Self.documents(shell, "db.orders.dropIndexes()")?.first?["nIndexesWas"] == .int32(3))
            #expect(await Self.documents(shell, "db.orders.getIndexKeys()") == [["_id": .int32(1)]])
            #expect(await Self.documents(shell, "db.missing.getIndexes()") == [])
        }
    }

    @Test("drop says whether it dropped; renameCollection and stats reply as the server does")
    func collectionCommands() async throws {
        let server = try ShellTest.server(["orders": Self.orders])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await Self.documents(shell, "db.orders.stats()")?.first?["count"] == .int32(3))
            #expect(await Self.documents(shell, "db.orders.renameCollection(\"archive\")") == [["ok": .double(1)]])
            #expect(await Self.value(shell, "db.archive.drop()") == "true")
            // MongoDB 7.0 and later drop a missing collection without complaint.
            #expect(await Self.value(shell, "db.archive.drop()") == "true")
            // An empty array is an empty list of documents.
            #expect(await Self.documents(shell, "db.getCollectionNames()") == [])
        }
    }

    // MARK: Databases

    @Test("Collections by property, by name, by index and as sub-collections all name the same thing")
    func collectionNames() async throws {
        let server = try ShellTest.server(["orders": Self.orders, "logs.archive": ["{ _id: 1 }"], "my-orders": ["{ _id: 1 }"]])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await Self.value(shell, "[db.orders.getFullName(), db[\"my-orders\"].getName(), db.getCollection(\"stats\").getName(), db.logs.archive.getFullName()]")
                == "[\"shop.orders\", \"my-orders\", \"stats\", \"shop.logs.archive\"]")
            #expect(await Self.value(shell, "db.logs.archive.countDocuments() + db[\"my-orders\"].countDocuments()") == "2")
            #expect(await Self.value(shell, "db.orders.getDB().getName() + ' ' + db.getSiblingDB(\"other\").orders.getFullName()") == "shop other.orders")
            #expect(await Self.value(shell, "typeof db.stats") == "function")
        }
    }

    @Test("Database helpers: collection names and infos, create, views, stats, commands, version and the server's own documents")
    func databaseHelpers() async throws {
        let server = try ShellTest.server(["orders": Self.orders])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(await Self.documents(shell, "db.createCollection(\"logs\", { capped: true, size: 4096 })") == [["ok": .double(1)]])
            #expect(await Self.documents(shell, "db.createView(\"big\", \"orders\", [{ $match: { total: { $gt: 15 } } }])") == [["ok": .double(1)]])
            #expect(await Self.value(shell, "db.getCollectionNames()") == "[\"big\", \"logs\", \"orders\", \"system.views\"]")
            #expect(await Self.documents(shell, "db.getCollectionInfos({ type: \"view\" })")?.map { $0["name"] } == [.string("big")])
            #expect(await Self.value(shell, "db.big.countDocuments()") == "2")
            #expect(await Self.value(shell, "db.version()") == "8.0.4")
            #expect(await Self.documents(shell, "db.stats()")?.first?["db"] == .string("shop"))
            #expect(await Self.documents(shell, "db.runCommand({ ping: 1 })") == [["ok": .double(1)]])
            #expect(await Self.documents(shell, "db.runCommand(\"ping\")") == [["ok": .double(1)]])
            #expect(await Self.documents(shell, "db.adminCommand({ listDatabases: 1, nameOnly: true })")?.first?["databases"] == .array([.document(["name": .string("shop")])]))
            #expect(await Self.documents(shell, "db.hello()")?.first?["isWritablePrimary"] == .bool(true))
            #expect(await Self.documents(shell, "db.isMaster()")?.first?["ismaster"] == .bool(true))
            #expect(await Self.documents(shell, "db.serverStatus()")?.first?["version"] == .string("8.0.4"))
            #expect(await Self.documents(shell, "db.aggregate([{ $documents: [{ a: 1 }, { a: 2 }] }, { $match: { a: 2 } }]).toArray()") == [["a": .int32(2)]])
            #expect(await Self.value(shell, "db.getMongo().getDBNames()") == "[\"shop\"]")
            let replicaSet = await ShellTest.run(shell, "rs.status()")
            #expect(replicaSet.failure?.kind == .server)
            #expect(await Self.documents(shell, "db.dropDatabase()") == [["ok": .double(1)]])
            #expect(await Self.documents(shell, "db.getCollectionNames()") == [])
        }
    }

    // MARK: Shell commands

    @Test("use switches db and reports it; db = db.getSiblingDB(…) does too; a bad name is refused")
    func use() async throws {
        let server = try ShellTest.server(["orders": Self.orders])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, "use reports\ndb.getName()\nuse reports")
            #expect(run.outputs == ["switched to db reports", "already on db reports"])
            #expect(run.databaseChanges == ["reports"])
            let name = try run.value()
            #expect(name == "reports")
            #expect(shell.database == "reports")
            let assigned = await ShellTest.run(shell, "db = db.getSiblingDB(\"shop\"); db.orders.countDocuments()")
            #expect(assigned.databaseChanges == ["shop"])
            let count = try assigned.value()
            #expect(count == "3")
            #expect(shell.database == "shop")
            let bad = await ShellTest.run(shell, "use my.db")
            #expect(bad.failure?.message == "“my.db” isn't a valid database name: it can't contain .")
            #expect(shell.database == "shop")
        }
    }

    @Test("show dbs prints names and sizes; show collections marks views; show users and roles are the statement's documents")
    func show() async throws {
        let server = try ShellTest.server(["orders": Self.orders, "customers": ["{ _id: 1 }"]])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            _ = await ShellTest.run(shell, "db.createView(\"big\", \"orders\", [])")
            let databases = await ShellTest.run(shell, "show dbs")
            #expect(databases.outputs.count == 1)
            #expect(databases.outputs.first?.hasPrefix("shop  ") == true)
            #expect(databases.outputs.first?.hasSuffix(" KiB") == true)
            #expect(databases.results.isEmpty)
            // Views are kept in system.views, which is listed like any collection.
            #expect(await ShellTest.run(shell, "show collections").outputs == ["big           [view]\ncustomers\norders\nsystem.views"])
            #expect(await ShellTest.run(shell, "show tables").outputs == ["big           [view]\ncustomers\norders\nsystem.views"])
            let users = try await ShellTest.run(shell, "show users").documents()
            #expect(users.isEmpty)
            let roles = try await ShellTest.run(shell, "show roles").documents()
            // MongoDB 8.0's built-in roles of every database, enableSharding among them.
            #expect(roles.compactMap { $0["role"]?.stringValue } == ["dbAdmin", "dbOwner", "enableSharding", "read", "readWrite", "userAdmin"])
            let unknown = await ShellTest.run(shell, "show things")
            #expect(unknown.failure?.message == "“things” isn't something show knows; try show dbs, show collections, show users, show roles or show profile")
            #expect(await ShellTest.run(shell, "help").outputs.first?.hasPrefix("Shell commands") == true)
            #expect(await ShellTest.run(shell, "db.help()").outputs.first?.hasPrefix("Database methods") == true)
        }
    }

    @Test("show users lists the database's users without their credentials")
    func showUsers() async throws {
        let server = InMemoryMongoServer(users: [SampleUser(username: "ada", password: "pw", database: "admin")], configuration: SampleTest.configuration())
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: StaticDNSResolver(), appVersion: "1")
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(try ConnectionString.parse("mongodb://ada@localhost/admin"))
        let session = try await connector.connect(ConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: "pw")))
        let shell = MongoShell(session: session, database: "admin")
        let users = try await ShellTest.run(shell, "show users").documents()
        #expect(users.map { $0.keys } == [["_id", "userId", "user", "db", "roles", "mechanisms"]])
        #expect(users.first?["user"] == .string("ada"))
        #expect(users.first?["mechanisms"] == .array([.string("SCRAM-SHA-1"), .string("SCRAM-SHA-256")]))
        let named = try await ShellTest.run(shell, "db.getUser(\"ada\")").documents()
        #expect(named.first?["_id"] == .string("admin.ada"))
        #expect(try await ShellTest.run(shell, "use shop\nshow users").documents().isEmpty)
        await shell.close()
        await session.disconnect()
    }
}
