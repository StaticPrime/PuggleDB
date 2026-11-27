import Foundation
import Testing
@testable import PuggleDBKit

/// Cursors in the shell, and what a statement's value becomes: a paged find or aggregation the app runs itself, documents,
/// or text.
@Suite("Shell cursors and results", .timeLimit(.minutes(1)))
struct ShellCursorTests {
    private static let namespace = CollectionNamespace(database: "shop", collection: "orders")

    private static func numbered(_ count: Int) throws -> InMemoryMongoServer {
        try ShellTest.server(["orders": (0..<count).map { "{ _id: \($0) }" }])
    }

    private static func ids(_ documents: [BSONDocument]) -> [Int] {
        documents.compactMap { $0["_id"]?.exactInteger }
    }

    // MARK: Unread cursors

    @Test("An unread find is a .find result whose spec carries everything its chain set: catches a sort or limit lost on the way to the app")
    func findSpec() async throws {
        let server = try Self.numbered(3)
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                db.orders.find({ status: "a" }, { total: 1 }).sort({ total: -1, _id: 1 }).skip(5).limit(10).hint("status_1")
                  .collation({ locale: "fr" }).maxTimeMS(500).comment("mine").allowDiskUse().batchSize(7)
                """)
            guard case .find(let namespace, let spec)? = run.results.first else { Issue.record("\(run.events)"); return }
            #expect(namespace == Self.namespace)
            #expect(spec == QuerySpec(
                filter: ["status": .string("a")], projection: ["total": .int32(1)], sort: ["total": .int32(-1), "_id": .int32(1)], skip: 5, limit: 10,
                hint: .indexName("status_1"), collation: ["locale": .string("fr")], allowDiskUse: true, maxTimeMS: 500, comment: "mine"
            ))
            let plain = await ShellTest.run(shell, "db.orders.find()")
            guard case .find(_, let plainSpec)? = plain.results.first else { Issue.record("\(plain.events)"); return }
            #expect(plainSpec == QuerySpec())
            let options = await ShellTest.run(shell, "db.orders.find({}, null, { sort: { a: 1 }, limit: -3, hint: { a: 1 } })")
            guard case .find(_, let optionsSpec)? = options.results.first else { Issue.record("\(options.events)"); return }
            #expect(optionsSpec == QuerySpec(sort: ["a": .int32(1)], limit: 3, hint: .keyPattern(["a": .int32(1)])))
        }
    }

    @Test("An unread aggregation is an .aggregate result with its pipeline and options; one that writes runs at once instead")
    func aggregateSpec() async throws {
        let server = try Self.numbered(3)
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                db.orders.aggregate([{ $match: { _id: { $gt: 0 } } }, { $sort: { _id: -1 } }],
                  { allowDiskUse: true, collation: { locale: "en" }, hint: { _id: 1 }, maxTimeMS: 900, comment: "report", batchSize: 5 })
                """)
            guard case .aggregate(let namespace, let pipeline, let options)? = run.results.first else { Issue.record("\(run.events)"); return }
            #expect(namespace == Self.namespace)
            #expect(pipeline == [["$match": .document(["_id": .document(["$gt": .int32(0)])])], ["$sort": .document(["_id": .int32(-1)])]])
            #expect(options == AggregateOptions(allowDiskUse: true, collation: ["locale": .string("en")], hint: .keyPattern(["_id": .int32(1)]), maxTimeMS: 900, comment: "report"))
            let legacy = await ShellTest.run(shell, "db.orders.aggregate({ $match: {} }, { $limit: 1 })")
            guard case .aggregate(_, let legacyPipeline, let legacyOptions)? = legacy.results.first else { Issue.record("\(legacy.events)"); return }
            #expect(legacyPipeline == [["$match": .document([:])], ["$limit": .int32(1)]])
            #expect(legacyOptions.isDefault)
            // A database's aggregation has no collection to page, so the shell reads it.
            let documents = try await ShellTest.run(shell, "db.aggregate([{ $documents: [{ n: 1 }] }])").documents()
            #expect(documents == [["n": .int32(1)]])
        }
    }

    @Test("A cursor a find's spec can't describe is read by the shell: its first 20 documents, then it continues the same cursor")
    func cursorsTheShellReads() async throws {
        let server = try Self.numbered(45)
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let mapped = await ShellTest.run(shell, "db.orders.find().map(order => ({ n: order._id }))")
            #expect(try mapped.documents().compactMap { $0["n"]?.exactInteger } == Array(0..<20))
            #expect(mapped.outputs == ["Type \"it\" for more"])
            let next = await ShellTest.run(shell, "it")
            #expect(try next.documents().compactMap { $0["n"]?.exactInteger } == Array(20..<40))
            let last = await ShellTest.run(shell, "it")
            #expect(try last.documents().compactMap { $0["n"]?.exactInteger } == Array(40..<45))
            #expect(last.outputs.isEmpty)
            #expect(await ShellTest.run(shell, "it").outputs == ["no cursor"])
            let commented = await ShellTest.run(shell, "db.orders.find().comment({ why: \"audit\" })")
            #expect(try Self.ids(commented.documents()) == Array(0..<20))
        }
    }

    @Test("it after a paged find points to the result's tab, which pages it: catches it repeating documents the tab shows")
    func itAfterFind() async throws {
        let server = try Self.numbered(30)
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let paged = await ShellTest.run(shell, "db.orders.find().sort({ _id: -1 })")
            guard case .find? = paged.results.first else { Issue.record("\(paged.events)"); return }
            let next = await ShellTest.run(shell, "it")
            #expect(next.results.isEmpty)
            #expect(next.outputs == ["The results are in their own tab below: page through them there."])
        }
    }

    // MARK: Reading in JavaScript

    @Test("A cursor lives across statements, reading on from where it was: catches each statement starting the query over")
    func acrossStatements() async throws {
        let server = try Self.numbered(250)
        try await ShellTest.withShell(server) { (shell, session) async throws in
            let first = await ShellTest.run(shell, "var c = db.orders.find().batchSize(50)\nc.next()")
            #expect(try Self.ids(first.documents()) == [0])
            #expect(try await ShellTest.run(shell, "c.next()").documents() == [["_id": .int32(1)]])
            #expect(try await ShellTest.run(shell, "[c.hasNext(), c.objsLeftInBatch()]").value() == "[true, 48]")
            #expect(try await ShellTest.run(shell, "c.toArray().length").value() == "248")
            #expect(try await ShellTest.run(shell, "[c.hasNext(), c.next(), c.isExhausted()]").value() == "[false, null, true]")
            let changed = await ShellTest.run(shell, "c.limit(5)")
            #expect(changed.failure?.message == "The cursor has already been read, so limit() can't change it. Set it before reading from the cursor.")
            let closing = await ShellTest.run(shell, "var d = db.orders.find().batchSize(10); d.next(); d.close(); d.hasNext()")
            #expect(try closing.value() == "false")
            #expect(await server.cursors.isEmpty)
            #expect((session as? MongoClientSession)?.cursors.heldCount == 0)
        }
    }

    @Test("toArray, forEach, map, itcount, count, size, explain and for…of read cursors as the MongoDB shell does")
    func cursorMethods() async throws {
        let server = try Self.numbered(120)
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(try await ShellTest.run(shell, "db.orders.find({ _id: { $lt: 3 } }).toArray()").documents() == [["_id": .int32(0)], ["_id": .int32(1)], ["_id": .int32(2)]])
            #expect(try await ShellTest.run(shell, "var n = 0; db.orders.find().forEach(d => { n += d._id }); n").value() == "7140")
            #expect(try await ShellTest.run(shell, "var seen = 0; db.orders.find().forEach(d => ++seen < 5); seen").value() == "5")
            #expect(try await ShellTest.run(shell, "db.orders.find().skip(110).map(d => d._id * 2).toArray()").value()
                == "[220, 222, 224, 226, 228, 230, 232, 234, 236, 238]")
            #expect(try await ShellTest.run(shell, "db.orders.find({ _id: { $gte: 100 } }).itcount()").value() == "20")
            #expect(try await ShellTest.run(shell, "db.orders.find().skip(10).limit(5).count()").value() == "120")
            #expect(try await ShellTest.run(shell, "db.orders.find().skip(10).limit(5).size()").value() == "5")
            #expect(try await ShellTest.run(shell, "var t = 0; for (const d of db.orders.find().limit(4)) t += d._id; t").value() == "6")
            let explain = try await ShellTest.run(shell, "db.orders.find({ _id: 5 }).explain(\"executionStats\")").documents()
            #expect(explain.first?["executionStats"] != nil)
            let explained = try await ShellTest.run(shell, "db.orders.explain().find({ _id: 5 })").documents()
            #expect(explained.first?["queryPlanner"] != nil)
            #expect(try await ShellTest.run(shell, "db.orders.aggregate([{ $match: { _id: { $lt: 2 } } }]).toArray()").documents() == [["_id": .int32(0)], ["_id": .int32(1)]])
            let aggregateExplain = try await ShellTest.run(shell, "db.orders.aggregate([{ $match: {} }]).explain()").documents()
            #expect(aggregateExplain.count == 1)
            #expect(try await ShellTest.run(shell, "db.orders.findOne({ _id: 7 }, { _id: 1 })").documents() == [["_id": .int32(7)]])
            #expect(try await ShellTest.run(shell, "db.orders.findOne({ _id: -1 })").value() == "null")
        }
    }

    @Test("Finds the shell reads itself carry the shell's time limit and PuggleDB's comment, unless the cursor sets its own")
    func iterationCommands() async throws {
        let server = ScriptedServer()
        await server.state.setDocuments((0..<3).map { ["_id": .int32(Int32($0))] }, in: "shop.orders")
        try await ShellTest.withShell(server) { (shell, _) async throws in
            _ = await ShellTest.run(shell, "db.orders.find().toArray(); db.orders.find().maxTimeMS(5).comment(\"mine\").toArray()")
        }
        try await ShellTest.withShell(server, options: MongoShell.Options(maxTimeMS: 0)) { (shell, _) async throws in
            _ = await ShellTest.run(shell, "db.orders.find().toArray()")
        }
        try await ShellTest.withShell(server, options: MongoShell.Options(maxTimeMS: 1_234)) { (shell, _) async throws in
            _ = await ShellTest.run(shell, "db.orders.aggregate([]).toArray()")
        }
        let finds = await server.state.receivedCommands(named: "find")
        #expect(finds.map { $0["maxTimeMS"] } == [.int32(60_000), .int32(5), nil])
        #expect(finds.map { $0["comment"] } == [.string("PuggleDB"), .string("mine"), .string("PuggleDB")])
        let aggregates = await server.state.receivedCommands(named: "aggregate")
        #expect(aggregates.first?["maxTimeMS"] == .int32(1_234))
        #expect(aggregates.first?["cursor"] == .document([:]))
    }

    // MARK: Results

    @Test("A statement's value is documents when it's a document or an array of them, and shell text otherwise")
    func resultKinds() async throws {
        let server = try Self.numbered(2)
        try await ShellTest.withShell(server) { (shell, _) async throws in
            #expect(try await ShellTest.run(shell, "({ a: 1, b: [NumberLong(2)] })").documents() == [["a": .int32(1), "b": .array([.int64(2)])]])
            #expect(try await ShellTest.run(shell, "[{ a: 1 }, { b: 2 }]").documents() == [["a": .int32(1)], ["b": .int32(2)]])
            #expect(try await ShellTest.run(shell, "[{ a: 1 }, 2]").value() == "[{ a: 1 }, 2]")
            #expect(try await ShellTest.run(shell, "({ f: function () {} })").value() == "{ f: [Function: f] }")
            #expect(try await ShellTest.run(shell, "({ u: undefined })").value() == "{ u: undefined }")
            #expect(try await ShellTest.run(shell, "\"plain text\"").value() == "plain text")
            #expect(try await ShellTest.run(shell, "0.1 + 0.2").value() == "0.30000000000000004")
            #expect(try await ShellTest.run(shell, "3e21").value() == "3e+21")
            #expect(try await ShellTest.run(shell, "null").value() == "null")
            #expect(try await ShellTest.run(shell, "NumberDecimal(\"1.50\")").value() == "NumberDecimal(\"1.50\")")
            #expect(try await ShellTest.run(shell, "[1, \"a\", null]").value() == "[1, \"a\", null]")
            #expect(try await ShellTest.run(shell, "new Set([1, 2])").value() == "[1, 2]")
            #expect(try await ShellTest.run(shell, "Promise.resolve(1)").value() == "Promise")
            #expect(try await ShellTest.run(shell, "db.orders.insertOne({ _id: 9 })").value() == "{ acknowledged: true, insertedId: 9 }")
            #expect(try await ShellTest.run(shell, "db").value() == "shop")
            #expect(try await ShellTest.run(shell, "db.orders").value() == "shop.orders")
            let long = try await ShellTest.run(shell, "Array.from({ length: 30 }, (_, i) => i * 1000)").value()
            #expect(long.hasPrefix("[\n  0,\n  1000,"))
            for quiet in ["var x = 1", "function f() {}", "undefined", "print(\"x\")", "let y = 2", "if (false) 1"] {
                #expect(await ShellTest.run(shell, quiet).results.isEmpty, "\(quiet)")
            }
        }
    }
}
