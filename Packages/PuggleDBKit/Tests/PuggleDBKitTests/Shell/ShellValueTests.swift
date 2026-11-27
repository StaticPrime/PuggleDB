import Foundation
import Testing
@testable import PuggleDBKit

/// Values between BSON and the shell's JavaScript: no type may change on the way through.
@Suite("Shell values", .timeLimit(.minutes(1)))
struct ShellValueTests {
    /// A document holding every BSON type, and the shapes JavaScript objects would lose: integer-like keys out of
    /// order, `__proto__`, whole-number Doubles, -0, NaN, a date JavaScript can't represent, regexes JavaScript can't run.
    static let everyType = """
        { _id: 1, d: 5.0, d2: 2.5, nz: -0.0, nan: NaN, inf: -Infinity, i: 7, l: NumberLong(9), big: NumberLong("9007199254740993"),
          dec: NumberDecimal("2.50"), s: "text", o: { "2": 1, b: 2.0, "1": 3 }, a: [1.0, 2, "x", [3.0]], bin: BinData(3, "AQID"),
          uuid: UUID("73ffd264-44b3-4c69-90e8-e7d1dfc035d4"), oid: ObjectId("66f1c0a2e4b0c9a1d2f3e4a5"), t: true, f: false,
          date: ISODate("2026-09-30T12:00:00.123Z"), farDate: new Date(-62198755200001), hugeDate: new Date(9007199254740993), n: null,
          re: /ab+c/i, re2: BSONRegExp("a(?<x>b)", "x"), re3: RegExp("a/b", "s"), re4: BSONRegExp("(?i)a", ""),
          ptr: DBPointer("shop.x", ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")), code: Code("function () {}"), scoped: Code("x", { y: 1.0 }),
          sym: Symbol("sym"), u: undefined, ts: Timestamp({ t: 1727712000, i: 3 }), min: MinKey(), max: MaxKey(),
          "__proto__": 5, "": "empty", "a.b": 1, "$dollar": { $x: 1 }, "emoji 😀": "é\\u0000x" }
        """

    private static func stored(_ server: InMemoryMongoServer, _ collection: String, database: String = "shop") async -> [BSONDocument] {
        await server.snapshot().first { $0.name == database }?.collections.first { $0.name == collection }?.documents ?? []
    }

    @Test("A document read with find and inserted back is the same document, byte for byte: catches any type or order changing in JavaScript")
    func everyTypeRoundTrips() async throws {
        let original = try ShellTest.document(Self.everyType)
        // A literal `{ $oid: … }` subdocument, which MongoDB 5.0+ stores and shell syntax can't type.
        var ambiguous = original
        ambiguous["_id"] = .int32(2)
        ambiguous.append("literal", .document(["$oid": .string("not an id"), "$numberLong": .int32(5)]))
        let server = InMemoryMongoServer(
            databases: [SampleDatabase(name: "shop", collections: [SampleCollection(name: "every", documents: [original, ambiguous])])],
            configuration: SampleTest.configuration()
        )
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                db.every.find().forEach(document => db.copies.insertOne(document))
                db.every.find().toArray()
                """)
            #expect(run.failure == nil, "\(run.failure?.message ?? "")")
            let read = try run.documents()
            #expect(read == [original, ambiguous])
        }
        let copies = await Self.stored(server, "copies")
        #expect(copies == [original, ambiguous])
        #expect(try copies.map { Array(try EncodedDocument($0).bytes) } == [original, ambiguous].map { Array(try EncodedDocument($0).bytes) })
    }

    @Test("replaceOne and insertMany write documents read earlier back unchanged too")
    func otherWritesRoundTrip() async throws {
        // A replacement can't have a $-prefixed field at its top level: servers would read it as an update operator.
        let text = Self.everyType.replacingOccurrences(of: #""$dollar": { $x: 1 }"#, with: #"nested: { "$dollar": { $x: 1 } }"#)
        let original = try ShellTest.document(text)
        let server = try ShellTest.server(["every": [text]])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                var all = db.every.find().toArray()
                db.many.insertMany(all)
                var one = db.every.findOne()
                db.every.replaceOne({ _id: 1 }, one)
                """)
            #expect(run.failure == nil, "\(run.failure?.message ?? "")")
        }
        #expect(await Self.stored(server, "many") == [original])
        #expect(await Self.stored(server, "every") == [original])
    }

    @Test("Numbers written in JavaScript follow the MongoDB shell: whole numbers in Int32's range are Int32, every other number a Double")
    func numberTypes() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                db.numbers.insertOne({ _id: 0, a: 1, b: 1.5, c: 3000000000, d: -0, e: 2147483647, f: -2147483648, g: 2147483648,
                  h: 1e300, i: NaN, j: -Infinity, k: 10 / 4, l: 4 / 2, m: 2n ** 40n })
                """)
            #expect(run.failure == nil, "\(run.failure?.message ?? "")")
        }
        let stored = try #require(await Self.stored(server, "numbers").first)
        #expect(stored == [
            "_id": .int32(0), "a": .int32(1), "b": .double(1.5), "c": .double(3_000_000_000), "d": .double(-0.0), "e": .int32(.max),
            "f": .int32(.min), "g": .double(2_147_483_648), "h": .double(1e300), "i": .double(.nan), "j": .double(-.infinity),
            "k": .double(2.5), "l": .int32(2), "m": .int64(1 << 40),
        ])
    }

    @Test("A whole-number Double read from the server stays a Double until the program gives the field a new value")
    func doublesKeepTheirType() async throws {
        let server = try ShellTest.server(["prices": ["{ _id: 1, price: 10.0, tags: [1.0, 2.0], nested: { qty: 3.0 } }"]])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                var item = db.prices.findOne()
                item.price === 10 && item.price + 1 === 11
                item.nested.qty = item.nested.qty + 1
                item.tags.push(3)
                item._id = 2
                db.prices.insertOne(item)
                """)
            #expect(run.failure == nil, "\(run.failure?.message ?? "")")
            #expect(run.results.first.map { if case .value("true") = $0 { true } else { false } } == true)
        }
        let copy = try #require(await Self.stored(server, "prices").last)
        #expect(copy == ["_id": .int32(2), "price": .double(10), "tags": .array([.double(1), .double(2), .int32(3)]), "nested": .document(["qty": .int32(4)])])
    }

    @Test("Values from the server are the shell's types: Long, Decimal128, Date, RegExp, ObjectId, Timestamp, BinData")
    func readTypes() async throws {
        let server = try ShellTest.server(["values": [Self.everyType]])
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                var v = db.values.findOne()
                print(v.l instanceof Long, v.l + 1, v.big.toString(), typeof v.big)
                print(v.dec instanceof Decimal128, v.dec.toString())
                print(v.date instanceof Date, v.date.getTime(), v.re instanceof RegExp, v.re.flags, v.re2 instanceof BSONRegExp)
                print(v.oid instanceof ObjectId, v.oid.str, v.oid.getTimestamp().toISOString(), v.oid.equals(ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")))
                print(v.ts.t, v.ts.i, v.bin.subtype(), v.bin.hex(), v.bin.length(), v.uuid.toString())
                print(v.u === undefined, String(v.u), v.sym.toString(), v.code.code, v.scoped.scope.y, v.min instanceof MinKey)
                print(Object.keys(v.o).join(","), typeof v.i, v.i + 1)
                """)
            #expect(run.failure == nil, "\(run.failure?.message ?? "")")
            #expect(run.outputs == [
                "true 10 9007199254740993 object",
                "true 2.50",
                "true 1790769600123 true i true",
                "true 66f1c0a2e4b0c9a1d2f3e4a5 2024-09-23T19:25:22.000Z true",
                "1727712000 3 3 010203 3 73ffd264-44b3-4c69-90e8-e7d1dfc035d4",
                "false undefined sym function () {} 1 true",
                "1,2,b number 8",
            ])
        }
    }

    @Test("Constructors make exact values, with or without new, as the MongoDB shell's do")
    func constructors() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                db.made.insertOne({ _id: 1, int: NumberInt(5), intText: NumberInt("-12"), long: NumberLong(42), longText: new NumberLong("-9223372036854775808"),
                  longFromBits: Long.fromBits(1, 1), dec: NumberDecimal("1.10"), decNumber: Decimal128(0.5), dbl: Double(5), date: ISODate("2026-09-30T12:00:00"),
                  dateZone: ISODate("2026-09-30T14:00:00+02:00"), oid: ObjectId("66F1C0A2E4B0C9A1D2F3E4A5"), hex: HexData(0, "0a0b"), bin: BinData(128, "AQID"),
                  uuid: UUID("73ffd26444b34c6990e8e7d1dfc035d4"), ts: Timestamp(5, 6), ts2: new Timestamp({ t: 7, i: 8 }), min: MinKey, max: MaxKey(),
                  code: Code(function () { return 1 }), sym: BSONSymbol("s"), re: /x/gim, bre: BSONRegExp("y", "xl"), ref: DBRef("orders", 5, "shop"),
                  ptr: DBPointer("shop.orders", ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")) })
                """)
            #expect(run.failure == nil, "\(run.failure?.message ?? "")")
        }
        let made = try #require(await Self.stored(server, "made").first)
        let id = try #require(ObjectId(hex: "66f1c0a2e4b0c9a1d2f3e4a5"))
        #expect(made == [
            "_id": .int32(1), "int": .int32(5), "intText": .int32(-12), "long": .int64(42), "longText": .int64(.min),
            "longFromBits": .int64(1 << 32 | 1), "dec": .decimal128(try #require(Decimal128("1.10"))), "decNumber": .decimal128(try #require(Decimal128("0.5"))),
            "dbl": .double(5), "date": .date(try #require(BSONDate(iso8601: "2026-09-30T12:00:00Z"))),
            "dateZone": .date(try #require(BSONDate(iso8601: "2026-09-30T12:00:00Z"))), "oid": .objectId(id),
            "hex": .binary(BSONBinary(subtype: 0, data: Data([10, 11]))), "bin": .binary(BSONBinary(subtype: 128, data: Data([1, 2, 3]))),
            "uuid": .binary(BSONBinary(uuid: try #require(UUID(uuidString: "73ffd264-44b3-4c69-90e8-e7d1dfc035d4")))),
            "ts": .timestamp(BSONTimestamp(seconds: 5, increment: 6)), "ts2": .timestamp(BSONTimestamp(seconds: 7, increment: 8)), "min": .minKey,
            "max": .maxKey, "code": .javascript("function () { return 1 }"), "sym": .symbol("s"), "re": .regex(BSONRegex(pattern: "x", options: "im")),
            "bre": .regex(BSONRegex(pattern: "y", options: "lx")), "ref": .document(["$ref": .string("orders"), "$id": .int32(5), "$db": .string("shop")]),
            "ptr": .dbPointer(namespace: "shop.orders", id: id),
        ])
    }

    @Test("New ObjectIds and UUIDs are fresh and well formed; ObjectId() gets its time from now")
    func newIdentifiers() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                var a = ObjectId(), b = new ObjectId()
                print(a.str.length, a.equals(b), Math.abs(a.getTimestamp().getTime() - Date.now()) < 5000, ObjectId.isValid(a.str))
                var u = UUID()
                print(u.subtype(), u.length(), /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(u.toString()), u.toString() === UUID().toString())
                """)
            #expect(run.outputs == ["24 false true true", "4 16 true false"])
        }
    }

    @Test("Constructors refuse values they can't hold, with the reason: catches NumberInt(3000000000) wrapping around")
    func constructorErrors() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let cases = [
                ("NumberInt(3000000000)", "NumberInt needs a whole number between -2,147,483,648 and 2,147,483,647"),
                ("NumberLong(\"9223372036854775808\")", "NumberLong needs a whole number that fits in 64 bits"),
                ("NumberLong(\"12abc\")", "NumberLong needs a whole number, like NumberLong(\"42\")"),
                ("NumberDecimal(\"1.2.3\")", "NumberDecimal(\"1.2.3\") isn't a number"),
                ("ObjectId(\"xyz\")", "ObjectId needs 24 hex digits, like ObjectId(\"66f1c0a2e4b0c9a1d2f3e4a5\")"),
                ("ISODate(\"yesterday\")", "ISODate needs a date like \"2026-09-30T12:00:00Z\", not \"yesterday\""),
                ("UUID(\"123\")", "UUID needs 32 hex digits, like UUID(\"73ffd264-44b3-4c69-90e8-e7d1dfc035d4\")"),
                ("BinData(0, \"not base64!\")", "BinData needs base64 text, like BinData(0, \"AQID\")"),
                ("Timestamp(-1, 0)", "Timestamp needs seconds and an increment, like Timestamp({ t: 1727712000, i: 1 })"),
            ]
            for (script, message) in cases {
                let run = await ShellTest.run(shell, script)
                #expect(run.failure == ShellError(kind: .runtime, message: message, line: 1, column: run.failure?.column), "\(script)")
            }
        }
    }

    @Test("JavaScript's undefined is stored as null and functions are left out, as the MongoDB shell stores them")
    func undefinedAndFunctions() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, "db.loose.insertOne({ _id: 1, u: undefined, f: function () {}, list: [undefined, () => 1, 2] })")
            #expect(run.failure == nil)
        }
        #expect(await Self.stored(server, "loose") == [["_id": .int32(1), "u": .null, "list": .array([.null, .null, .int32(2)])]])
    }

    @Test("A value that contains itself is refused rather than looping forever")
    func circularValue() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, "var a = { x: 1 }; a.self = a; db.loop.insertOne(a)")
            #expect(run.failure?.message == "A value that contains itself can't be converted to BSON")
            let shown = await ShellTest.run(shell, "a")
            let text = try shown.value()
            #expect(text == "{ x: 1, self: [Circular] }")
        }
    }

    @Test("print writes strings as they are and the rest in shell syntax; printjson pretty-prints; console.log prints")
    func printing() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                print("a", 1, 2.5, -0, true, null, undefined, [1, "b"], { k: NumberLong(5) })
                printjson({ a: 1, b: [Double(2)], c: {} })
                printjson("text")
                console.log(new Date(0), /r/i, ObjectId("66f1c0a2e4b0c9a1d2f3e4a5"))
                print(function named() {}, Symbol("s"), 10n)
                """)
            #expect(run.outputs == [
                "a 1 2.5 -0 true null undefined [1, \"b\"] { k: NumberLong(5) }",
                "{\n  a: 1,\n  b: [\n    2.0\n  ],\n  c: {}\n}",
                "\"text\"",
                "ISODate(\"1970-01-01T00:00:00.000Z\") /r/i ObjectId(\"66f1c0a2e4b0c9a1d2f3e4a5\")",
                "[Function: named] Symbol(s) 10n",
            ])
        }
    }

    @Test("EJSON writes relaxed Extended JSON by default and canonical on request, indented like JSON.stringify, and parses either")
    func extendedJSON() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                print(EJSON.stringify({ i: 1, d: Double(2), l: NumberLong(3), at: new Date(0), old: new Date(-1), id: ObjectId("66f1c0a2e4b0c9a1d2f3e4a5") }))
                print(EJSON.stringify({ i: 1, d: Double(2), l: NumberLong(3), at: new Date(0) }, { relaxed: false }))
                print(EJSON.stringify({ a: [1, { b: "x" }], e: {} }, null, 2))
                var parsed = EJSON.parse('{"n": {"$numberLong": "7"}, "d": {"$date": "2026-09-30T12:00:00Z"}, "r": {"$regularExpression": {"pattern": "a", "options": "i"}}}')
                print(parsed.n instanceof Long, parsed.d instanceof Date, parsed.r.flags)
                """)
            #expect(run.failure == nil, "\(run.failure?.message ?? "")")
            #expect(run.outputs == [
                #"{"i":1,"d":2.0,"l":3,"at":{"$date":"1970-01-01T00:00:00.000Z"},"old":{"$date":{"$numberLong":"-1"}},"id":{"$oid":"66f1c0a2e4b0c9a1d2f3e4a5"}}"#,
                #"{"i":{"$numberInt":"1"},"d":{"$numberDouble":"2.0"},"l":{"$numberLong":"3"},"at":{"$date":{"$numberLong":"0"}}}"#,
                "{\n  \"a\": [\n    1,\n    {\n      \"b\": \"x\"\n    }\n  ],\n  \"e\": {}\n}",
                "true true i",
            ])
        }
    }

    @Test("Long and Decimal128 keep every digit; Long's arithmetic stays 64-bit")
    func exactNumbers() async throws {
        let server = try ShellTest.server()
        try await ShellTest.withShell(server) { (shell, _) async throws in
            let run = await ShellTest.run(shell, """
                var big = NumberLong("9223372036854775807")
                print(big.toString(), big.add(1).toString(), big.equals("9223372036854775807"), Long.MIN_VALUE.toString())
                print(NumberDecimal("0.1000000000000000000000000000000001").toString(), NumberDecimal("-0").toString(), NumberDecimal("1E+400").toString())
                """)
            #expect(run.outputs == [
                "9223372036854775807 -9223372036854775808 true -9223372036854775808",
                "0.1000000000000000000000000000000001 -0 1E+400",
            ])
        }
    }
}
