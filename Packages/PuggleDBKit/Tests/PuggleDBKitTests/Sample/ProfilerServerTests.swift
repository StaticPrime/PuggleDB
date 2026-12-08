import Foundation
import Testing
@testable import PuggleDBKit

/// The sample server's profiler, as MongoDB 8.0 has it: `profile`'s replies and errors, what's recorded at each level,
/// the entries' shape, and `system.profile` as a capped collection.
@Suite("Sample server: profiler")
struct ProfilerServerTests {
    private static let orders = [
        #"{ _id: 1, status: "A", qty: 5 }"#, #"{ _id: 2, status: "B", qty: 7 }"#, #"{ _id: 3, status: "A", qty: 1 }"#, #"{ _id: 4, status: "C", qty: 9 }"#,
    ]

    private static func server() throws -> InMemoryMongoServer {
        try SampleTest.server("shop", collections: ["orders": orders, "other": ["{ _id: 1 }"]],
                              indexes: ["orders": [["key": .document(["status": .int32(1)]), "name": .string("status_1")]]])
    }

    private static func run(_ server: InMemoryMongoServer, _ text: String, on database: String = "shop") async throws -> BSONDocument {
        try await SampleTest.run(server, text, on: database)
    }

    /// `system.profile`'s entries, oldest first.
    private static func entries(_ server: InMemoryMongoServer, in database: String = "shop") async -> [BSONDocument] {
        await server.snapshot().first { $0.name == database }?.collections.first { $0.name == "system.profile" }?.documents ?? []
    }

    private static func error(_ reply: BSONDocument) -> String {
        "\(reply["code"]?.exactInteger ?? 0) \(reply["codeName"]?.stringValue ?? "") \(reply["errmsg"]?.stringValue ?? "")"
    }

    // MARK: profile

    @Test("profile answers with the settings as they were, then applies them; slowms and sampleRate are the server's, the level and filter each database's")
    func settings() async throws {
        let server = try Self.server()
        let note = BSONValue.string(InMemoryMongoServer.profilerFilterNote)
        #expect(try await Self.run(server, "{ profile: -1 }") == ["was": .int32(0), "slowms": .int32(100), "sampleRate": .double(1), "ok": .double(1)])
        #expect(try await Self.run(server, "{ profile: 2 }") == ["was": .int32(0), "slowms": .int32(100), "sampleRate": .double(1), "ok": .double(1)])
        #expect(try await Self.run(server, "{ profile: -1 }")["was"] == .int32(2))
        let listed = SampleTest.batch(try await Self.run(server, "{ listCollections: 1, filter: { name: 'system.profile' } }"))
        #expect(listed.first?["options"] == .document(["capped": .bool(true), "size": .int32(1_048_576)]))

        #expect(try await Self.run(server, "{ profile: 1, slowms: 50, sampleRate: 0.5 }")
            == ["was": .int32(2), "slowms": .int32(100), "sampleRate": .double(1), "ok": .double(1)])
        #expect(try await Self.run(server, "{ profile: -1 }") == ["was": .int32(1), "slowms": .int32(50), "sampleRate": .double(0.5), "ok": .double(1)])
        #expect(try await Self.run(server, "{ profile: -1 }", on: "other") == ["was": .int32(0), "slowms": .int32(50), "sampleRate": .double(0.5), "ok": .double(1)])

        #expect(try await Self.run(server, #"{ profile: 1, filter: { op: "query", millis: { $gt: 5 } } }"#)
            == ["was": .int32(1), "slowms": .int32(50), "sampleRate": .double(0.5), "note": note, "ok": .double(1)])
        let parsed = try SampleTest.document(#"{ $and: [{ op: { $eq: "query" } }, { millis: { $gt: 5 } }] }"#)
        #expect(try await Self.run(server, "{ profile: -1 }")
            == ["was": .int32(1), "slowms": .int32(50), "sampleRate": .double(0.5), "filter": .document(parsed), "note": note, "ok": .double(1)])
        #expect(try await Self.run(server, "{ profile: -1 }", on: "other")["filter"] == nil)
        #expect(try await Self.run(server, #"{ profile: 1, filter: "unset" }"#)
            == ["was": .int32(1), "slowms": .int32(50), "sampleRate": .double(0.5), "filter": .document(parsed), "note": note, "ok": .double(1)])
        let unset = try await Self.run(server, "{ profile: -1 }")
        #expect(unset["filter"] == nil && unset["note"] == nil)

        // A level outside 0…2 only reads, though slowms still changes; a fraction is cut to its whole part.
        #expect(try await Self.run(server, "{ profile: 3, slowms: 7 }")["was"] == .int32(1))
        #expect(try await Self.run(server, "{ profile: -1 }")["slowms"] == .int32(7))
        _ = try await Self.run(server, "{ profile: 0.9 }")
        #expect(try await Self.run(server, "{ profile: -1 }")["was"] == .int32(0))
        // slowms is a 32-bit integer on 8.0.
        _ = try await Self.run(server, "{ profile: 0, slowms: 2147483648 }")
        #expect(try await Self.run(server, "{ profile: -1 }")["slowms"] == .int32(-2_147_483_648))
    }

    @Test("profile's errors are 8.0's, and leave the settings as they were")
    func errors() async throws {
        let server = try Self.server()
        let cases = [
            (#"{ profile: "x" }"#, "14 TypeMismatch BSON field 'profile.profile' is the wrong type 'string', expected types '[double, int, long, decimal']"),
            ("{ profile: null }", "40414 IDLFailedToParse BSON field 'profile.profile' is missing but a required field"),
            ("{ profile: 2, sampleRate: 2 }", "2 BadValue 'sampleRate' must be between 0.0 and 1.0 inclusive"),
            ("{ profile: 2, filter: 5 }", "2 BadValue Expected an object, or the string 'unset'."),
            ("{ profile: 2, filter: { $bad: 1 } }",
             "2 BadValue unknown top level operator: $bad. If you have a field name that starts with a '$' symbol, consider using $getField or $setField."),
            ("{ profile: 2, filter: { a: { $bad: 1 } } }", "2 BadValue unknown operator: $bad"),
            ("{ profile: 2, unknownField: 1 }", "40415 IDLUnknownField BSON field 'profile.unknownField' is an unknown field."),
            ("{ profile: 2, slowms: true }", "14 TypeMismatch BSON field 'profile.slowms' is the wrong type 'bool', expected types '[double, int, long, decimal']"),
        ]
        for (command, expected) in cases {
            #expect(Self.error(try await Self.run(server, command)) == expected, "\(command)")
        }
        #expect(try await Self.run(server, "{ profile: -1, comment: 'checking', maxTimeMS: 5 }") == ["was": .int32(0), "slowms": .int32(100), "sampleRate": .double(1), "ok": .double(1)])
        #expect(await server.snapshot().first { $0.name == "shop" }?.collections.contains { $0.name == "system.profile" } == false)
    }

    // MARK: Recording

    @Test("At level 2 every operation gets an entry with 8.0's fields, in 8.0's order: catches a getMore without the command that opened its cursor")
    func entryShapes() async throws {
        let server = try Self.server()
        _ = try await Self.run(server, "{ profile: 2 }")
        _ = try await Self.run(server, #"{ find: "orders", filter: { status: "A" }, sort: { qty: -1 }, limit: 5 }"#)
        let opened = try await Self.run(server, #"{ find: "orders", filter: { qty: { $gt: 2 } }, batchSize: 2 }"#)
        let cursor = try #require(SampleTest.cursorID(opened))
        _ = await SampleTest.run(server, ["getMore": .int64(cursor), "collection": .string("orders"), "batchSize": .int32(2)], on: "shop")
        _ = try await Self.run(server, #"{ aggregate: "orders", pipeline: [{ $match: { status: "A" } }, { $group: { _id: "$status", total: { $sum: "$qty" } } }], cursor: {} }"#)
        _ = try await Self.run(server, #"{ insert: "orders", documents: [{ _id: 5, status: "D", qty: 2 }] }"#)
        _ = try await Self.run(server, #"{ update: "orders", updates: [{ q: { status: "A" }, u: { $inc: { qty: 1 } }, multi: true }, { q: { _id: 2 }, u: { $inc: { status: 1 } } }] }"#)
        _ = try await Self.run(server, #"{ delete: "orders", deletes: [{ q: { _id: 5 }, limit: 1 }] }"#)
        _ = try await Self.run(server, #"{ find: "orders", filter: { qty: { $bad: 1 } } }"#)
        _ = try await Self.run(server, #"{ count: "orders", query: { status: "B" } }"#)
        _ = try await Self.run(server, #"{ findAndModify: "orders", query: { _id: 1 }, update: { $set: { status: "Z" } } }"#)
        _ = try await Self.run(server, #"{ createIndexes: "orders", indexes: [{ key: { qty: 1 }, name: "qty_1" }] }"#)
        // None of these is profiled.
        for command in ["{ ping: 1 }", "{ listCollections: 1 }", "{ profile: -1 }", "{ drop: 'nothing' }", "{ buildInfo: 1 }"] {
            _ = try await Self.run(server, command)
        }
        _ = try await Self.run(server, "{ drop: 'other' }")

        let entries = await Self.entries(server)
        #expect(entries.map { "\($0["op"]?.stringValue ?? "") \($0["command"]?.documentValue?.keys.first ?? "")" } == [
            "query find", "query find", "getmore getMore", "command aggregate", "insert insert", "update q", "update q", "remove q", "query find",
            "command count", "command findAndModify", "command createIndexes", "command drop",
        ])

        let find = entries[0]
        #expect(find.keys == [
            "op", "ns", "command", "keysExamined", "docsExamined", "hasSortStage", "nBatches", "cursorExhausted", "numYield", "nreturned",
            "planCacheShapeHash", "queryHash", "planCacheKey", "queryShapeHash", "responseLength", "protocol", "millis", "planSummary", "ts", "client",
            "allUsers", "user",
        ])
        #expect(find["ns"] == .string("shop.orders") && find["keysExamined"] == .int32(2) && find["docsExamined"] == .int32(2) && find["nreturned"] == .int32(2))
        #expect(find["planSummary"] == .string("IXSCAN { status: 1 }") && find["protocol"] == .string("op_msg"))
        // How long the find took, as a 32-bit integer: 0 on a quiet Mac, more on a busy one.
        if case .int32(let millis)? = find["millis"] { #expect(millis >= 0) } else { Issue.record("millis is \(String(describing: find["millis"]))") }
        #expect(find["ts"] == .date(BSONDate(SampleTest.fixedDate)) && find["client"] == .string("127.0.0.1") && find["user"] == .string(""))
        #expect(find["command"]?.documentValue?["$db"] == .string("shop"))
        // The plan cache hashes are explain's.
        let explained = try await Self.run(server, #"{ explain: { find: "orders", filter: { status: "A" } }, verbosity: "queryPlanner" }"#)
        #expect(find["planCacheShapeHash"] == explained["queryPlanner"]?.documentValue?["planCacheShapeHash"])
        #expect(find["queryShapeHash"] == explained["queryShapeHash"])

        let batched = entries[1]
        #expect(batched["cursorid"] == .int64(cursor) && batched["cursorExhausted"] == nil && batched["docsExamined"] == .int32(4))
        #expect(batched["planSummary"] == .string("COLLSCAN"))
        let getMore = entries[2]
        #expect(getMore.keys.prefix(10) == ["op", "ns", "command", "originatingCommand", "cursorid", "keysExamined", "docsExamined", "nBatches", "cursorExhausted", "numYield"])
        #expect(getMore["originatingCommand"]?.documentValue?["filter"] == .document(["qty": .document(["$gt": .int32(2)])]))
        #expect(getMore["nreturned"] == .int32(1) && getMore["planSummary"] == .string("COLLSCAN"))

        #expect(entries[3]["ns"] == .string("shop.orders") && entries[3]["nreturned"] == .int32(1) && entries[3]["keysExamined"] == .int32(2))
        #expect(entries[4]["ninserted"] == .int32(1) && entries[4]["command"]?.documentValue?["documents"] != nil)

        let update = entries[5]
        #expect(update["command"] == .document(try SampleTest.document(#"{ q: { status: "A" }, u: { $inc: { qty: 1 } }, multi: true, upsert: false }"#)))
        #expect(update["nMatched"] == .int32(2) && update["nModified"] == .int32(2) && update["nUpserted"] == .int32(0))
        #expect(update["planSummary"] == .string("IXSCAN { status: 1 }") && update["responseLength"] == nil)
        let refused = entries[6]
        #expect(refused["ok"] == .int32(0) && refused["errName"] == .string("TypeMismatch") && refused["errCode"] == .int32(14) && refused["nMatched"] == nil)
        let removal = entries[7]
        #expect(removal["command"] == .document(["q": .document(["_id": .int32(5)]), "limit": .int32(1)]))
        #expect(removal["ndeleted"] == .int32(1) && removal["planSummary"] == .string("IXSCAN { _id: 1 }"))

        let failed = entries[8]
        #expect(failed.keys == [
            "op", "ns", "command", "numYield", "ok", "errMsg", "errName", "errCode", "responseLength", "protocol", "millis", "ts", "client", "allUsers", "user",
        ])
        #expect(failed["errMsg"] == .string("unknown operator: $bad") && failed["errCode"] == .int32(2))
        #expect(entries[9]["keysExamined"] == .int32(1) && entries[9]["planSummary"] == .string("IXSCAN { status: 1 }"))
        #expect(entries[10]["nMatched"] == .int32(1) && entries[10]["nUpserted"] == .int32(0))
        #expect(entries[12]["ns"] == .string("shop.other"))
    }

    @Test("At level 1, slowms decides (0 records everything, as on 8.0), or the filter instead; sampleRate samples; level 0 records nothing")
    func levels() async throws {
        let server = try Self.server()
        func finds(_ count: Int) async throws {
            for _ in 0..<count { _ = try await Self.run(server, #"{ find: "orders", filter: { status: "A" } }"#) }
        }
        _ = try await Self.run(server, "{ profile: 1 }")
        try await finds(5)
        #expect(await Self.entries(server).isEmpty)
        _ = try await Self.run(server, "{ profile: 1, slowms: 0 }")
        try await finds(5)
        #expect(await Self.entries(server).count == 5)
        _ = try await Self.run(server, #"{ profile: 1, filter: { op: "insert" } }"#)
        try await finds(3)
        _ = try await Self.run(server, #"{ insert: "orders", documents: [{ _id: 10 }] }"#)
        #expect(await Self.entries(server).map { $0["op"]?.stringValue } == Array(repeating: "query", count: 5) + ["insert"])
        _ = try await Self.run(server, #"{ profile: 1, filter: "unset", sampleRate: 0 }"#)
        try await finds(5)
        #expect(await Self.entries(server).count == 6)
        _ = try await Self.run(server, "{ profile: 1, sampleRate: 0.5 }")
        try await finds(200)
        let sampled = await Self.entries(server).count - 6
        #expect(sampled > 50 && sampled < 150, "\(sampled) of 200")
        _ = try await Self.run(server, "{ profile: 0 }")
        try await finds(5)
        #expect(await Self.entries(server).count == 6 + sampled)
    }

    @Test("Only the profiler writes to system.profile, which can't be dropped while profiling; reads of it are profiled: catches entries anyone could change")
    func profileCollection() async throws {
        let server = try Self.server()
        _ = try await Self.run(server, "{ profile: 2 }")
        for command in [
            #"{ insert: "system.profile", documents: [{ op: "made up" }] }"#, #"{ update: "system.profile", updates: [{ q: {}, u: { $set: { a: 1 } } }] }"#,
            #"{ delete: "system.profile", deletes: [{ q: {}, limit: 0 }] }"#, #"{ findAndModify: "system.profile", query: {}, remove: true }"#,
            #"{ createIndexes: "system.profile", indexes: [{ key: { ts: 1 }, name: "ts_1" }] }"#,
        ] {
            #expect(Self.error(try await Self.run(server, command)) == "73 InvalidNamespace cannot write to shop.system.profile", "\(command)")
        }
        #expect(Self.error(try await Self.run(server, "{ drop: 'system.profile' }")) == "20 IllegalOperation turn off profiling before dropping system.profile collection")
        _ = try await Self.run(server, #"{ find: "system.profile" }"#)
        let entries = await Self.entries(server)
        #expect(entries.map { $0["ns"]?.stringValue } == ["shop.system.profile"])

        _ = try await Self.run(server, "{ profile: 0 }")
        #expect(SampleTest.isOK(try await Self.run(server, "{ drop: 'system.profile' }")))
        _ = try await Self.run(server, "{ profile: 1, slowms: 0 }")
        _ = try await Self.run(server, #"{ count: "orders" }"#)
        #expect(await Self.entries(server).map { $0["op"]?.stringValue } == ["command"])
        let listed = SampleTest.batch(try await Self.run(server, "{ listCollections: 1, filter: { name: 'system.profile' } }"))
        #expect(listed.first?["options"]?.documentValue?["size"] == .int32(1_048_576))
    }

    @Test("system.profile keeps within its size and document limit, dropping the oldest entries: catches a profiler that fills the memory")
    func cappedSize() async throws {
        let server = try Self.server()
        _ = try await Self.run(server, "{ create: 'system.profile', capped: true, size: 3000 }")
        _ = try await Self.run(server, "{ profile: 2 }")
        for qty in 0..<40 { _ = try await Self.run(server, "{ find: 'orders', filter: { qty: \(qty) } }") }
        let entries = await Self.entries(server)
        #expect(entries.reduce(0) { $0 + BSONSize.of($1) } <= 3000)
        #expect(entries.count > 1 && entries.count < 40)
        #expect(entries.last?["command"]?.documentValue?["filter"] == .document(["qty": .int32(39)]))
        let qtys = entries.compactMap { $0["command"]?.documentValue?["filter"]?.documentValue?["qty"]?.exactInteger }
        #expect(qtys == Array((40 - qtys.count)..<40))

        let limited = try Self.server()
        _ = try await Self.run(limited, "{ create: 'system.profile', capped: true, size: 100000, max: 3 }")
        _ = try await Self.run(limited, "{ profile: 2 }")
        for qty in 0..<10 { _ = try await Self.run(limited, "{ find: 'orders', filter: { qty: \(qty) } }") }
        #expect(await Self.entries(limited).count == 3)
    }
}
