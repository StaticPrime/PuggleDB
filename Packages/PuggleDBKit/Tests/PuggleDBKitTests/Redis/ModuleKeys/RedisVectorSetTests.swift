import Foundation
import Testing
@testable import PuggleDBKit

/// Vector sets: VINFO, element pages (VRANGE, or a VRANDMEMBER sample), vectors and attributes, similarity searches in
/// RESP2 and RESP3, adding, removing (and the key going with the last element), making a set, and servers without them.
@Suite("Redis vector sets", .timeLimit(.minutes(1)))
struct RedisVectorSetTests {
    typealias F = RedisModuleKeyFixtures
    let key = RedisKey("vs")

    static func line(_ name: String, _ arguments: RedisArgument...) -> String {
        RedisCommand(name, arguments: arguments).description
    }

    // MARK: Vectors

    @Test("Vectors read from numbers or escaped FP32 bytes, and FP32 bytes read back as numbers: catches a pasted blob sent as text")
    func vectorParsing() throws {
        #expect(try RedisVectorSetVector(parsing: "[0.1, 0.2  0.3]") == .values([0.1, 0.2, 0.3]))
        #expect(try RedisVectorSetVector(parsing: "1,2,3") == .values([1, 2, 3]))
        let blob = try RedisVectorSetVector(parsing: #"\x00\x00\x80?\x00\x00\x00@"#)
        #expect(blob == .fp32(Data([0x00, 0x00, 0x80, 0x3F, 0x00, 0x00, 0x00, 0x40])))
        #expect(blob.values == [1, 2] && blob.dimension == 2)
        #expect(throws: RedisVectorSetError.self) { try RedisVectorSetVector(parsing: #"\x00\x00\x80"#) }
        #expect(throws: RedisVectorSetError.self) { try RedisVectorSetVector(parsing: "1, two, 3") }
        #expect(throws: RedisVectorSetError.self) { try RedisVectorSetVector(parsing: "  ") }
        #expect(throws: RedisVectorSetError.self) { try RedisVectorSetVector(parsing: "1, inf") }
        #expect(RedisVectorSetVector.values([]).problem != nil && RedisVectorSetVector.fp32(Data([1, 2, 3])).problem != nil)
        #expect(RedisVectorSetQuantization(name: "int8") == .int8 && RedisVectorSetQuantization(name: "f32") == RedisVectorSetQuantization.none)
        #expect(RedisVectorSetQuantization.binary.option == "BIN")
    }

    // MARK: The set

    @Test("VINFO reads RESP2 lists and RESP3 maps, and a missing key is nil")
    func info() async throws {
        let session = F.session(replies: [
            "VINFO vs": F.simpleFlat(("quant-type", .simple("int8")), ("hnsw-m", .integer(16)), ("vector-dim", .integer(3)),
                                     ("projection-input-dim", .integer(0)), ("size", .integer(2)), ("max-level", .integer(0)),
                                     ("attributes-count", .integer(1)), ("vset-uid", .integer(0)), ("hnsw-max-node-uid", .integer(2))),
            "VINFO r": F.simpleMap(("quant-type", .simple("f32")), ("vector-dim", .integer(2)), ("projection-input-dim", .integer(4)), ("size", .integer(1))),
            "VINFO gone": .null,
            "VCARD vs": .integer(2),
            "VDIM vs": .integer(3),
        ])
        let sets = RedisVectorSets(session: session, database: 0)
        let a = try #require(try await sets.info(of: key))
        #expect(a.quantization == .int8 && a.dimension == 3 && a.projectionInputDimension == nil && a.hnswM == 16 && a.attributesCount == 1)
        let r = try #require(try await sets.info(of: RedisKey("r")))
        #expect(r.quantization == RedisVectorSetQuantization.none && r.projectionInputDimension == 4 && r.maxLevel == nil)
        #expect(try await sets.info(of: RedisKey("gone")) == nil)
        #expect(try await sets.count(of: key) == 2)
        #expect(try await sets.dimension(of: key) == 3)
    }

    // MARK: Elements

    @Test("Elements page in byte order after an exclusive cursor, with attributes pipelined; binary names round-trip")
    func pages() async throws {
        let raw = Data([0xFF, 0x61])
        let session = F.session { line in
            switch line {
            case "VRANGE vs - + 2": .array([.bulk("a"), .bulk(raw)])
            case Self.line("VRANGE", "vs", RedisArgument(Data("(".utf8) + raw), "+", 2): .array([.bulk("z")])
            case "VGETATTR vs a": .bulk(#"{"color":"red"}"#)
            case Self.line("VGETATTR", "vs", RedisArgument(raw)): .null
            case "VGETATTR vs z": .bulk("not json")
            default: .error(RedisError(message: "ERR not scripted: \(line)"))
            }
        }
        let sets = RedisVectorSets(session: session, database: 0)
        let first = try await sets.elements(of: key, count: 2)
        #expect(first.elements.map(\.name) == [F.bytes("a"), raw] && first.nextCursor == raw && !first.isSample)
        #expect(first.elements[0].attributesJSON == .object([RedisJSONDocumentMember(name: "color", value: .string("red"))]))
        #expect(first.elements[1].attributes == nil)
        let second = try await sets.elements(of: key, after: first.nextCursor, count: 2)
        #expect(second.elements.map(\.attributesText) == ["not json"] && second.elements[0].attributesJSON == nil && second.nextCursor == nil)
    }

    @Test("A server without VRANGE lists a random sample with no next page: catches the element list failing on Redis 8.0")
    func sampleFallback() async throws {
        let session = F.session(version: RedisVersion(8, 0, 2)) { line in
            switch line {
            case let line where line.hasPrefix("VRANGE"): F.unknownCommand("VRANGE")
            case "VRANDMEMBER vs 10": .strings("b", "a")
            case "COMMAND INFO VRANGE": .array([.null])
            default: .null
            }
        }
        let sets = RedisVectorSets(session: session, database: 0)
        let page = try await sets.elements(of: key, withAttributes: false)
        #expect(page.isSample && page.nextCursor == nil && page.elements.count == 2)
        #expect(await !sets.hasRange())
        let modern = F.session(replies: ["COMMAND INFO VRANGE": .array([.array([.bulk("vrange"), .integer(-4)])])])
        #expect(await RedisVectorSets(session: modern, database: 0).hasRange())
        let refused = F.session(version: RedisVersion(8, 4), replies: ["COMMAND INFO VRANGE": .error(RedisError(message: "NOPERM no"))])
        #expect(await RedisVectorSets(session: refused, database: 0).hasRange())
        let refusedOld = F.session(version: RedisVersion(8, 2), replies: ["COMMAND INFO VRANGE": .error(RedisError(message: "NOPERM no"))])
        #expect(await !RedisVectorSets(session: refusedOld, database: 0).hasRange())
    }

    @Test("Vectors, raw vectors and attributes read in both protocols; setting empty attributes removes them")
    func elementDetails() async throws {
        let session = F.session(replies: [
            "VEMB vs a": .array([.bulk("1"), .double(0.5)]),
            "VEMB vs a RAW": .array([.simple("int8"), .bulk(Data([0x7F, 0, 0])), .bulk("1"), .double(1)]),
            "VEMB vs f RAW": .array([.simple("f32"), .bulk(Data([0, 0, 0x80, 0x3F])), .double(2.5)]),
            "VEMB vs nope": .null,
            "VGETATTR vs a": .bulk("{}"),
            "VSETATTR vs a \"{\\\"n\\\":1}\"": .integer(1),
            "VSETATTR vs a \"\"": .integer(1),
            "VSETATTR vs nope {}": .integer(0),
        ])
        let sets = RedisVectorSets(session: session, database: 0)
        #expect(try await sets.vector(of: F.bytes("a"), in: key) == [1, 0.5])
        #expect(try await sets.vector(of: F.bytes("nope"), in: key) == nil)
        #expect(try await sets.rawVector(of: F.bytes("a"), in: key) == RedisVectorSetRawVector(quantization: "int8", data: Data([0x7F, 0, 0]), norm: 1, range: 1))
        #expect(try await sets.rawVector(of: F.bytes("f"), in: key)?.range == nil)
        #expect(try await sets.attributes(of: F.bytes("a"), in: key) == F.bytes("{}"))
        #expect(try await sets.setAttributes(#"{"n":1}"#, of: F.bytes("a"), in: key))
        #expect(try await sets.setAttributes(nil, of: F.bytes("a"), in: key))
        #expect(try await !sets.setAttributes("{}", of: F.bytes("nope"), in: key))
    }

    // MARK: Similarity

    @Test("VSIM writes the target and options, and refuses a count over 1,000 or a filter over 2,048 characters")
    func similarityCommands() throws {
        let query = RedisVectorSetQuery(target: .vector(.values([1, 0])), count: 5, withAttributes: true, filter: " .color == \"red\" ",
                                        explorationFactor: 100, filterExplorationFactor: 50, exact: true, noThread: true)
        #expect(try RedisVectorSets.similarityCommand(key, query, inlineAttributes: true).description
                == #"VSIM vs VALUES 2 1 0 WITHSCORES WITHATTRIBS COUNT 5 EF 100 FILTER ".color == \"red\"" FILTER-EF 50 TRUTH NOTHREAD"#)
        #expect(try RedisVectorSets.similarityCommand(key, RedisVectorSetQuery(target: .element(F.bytes("a")), withScores: false), inlineAttributes: false).description
                == "VSIM vs ELE a COUNT 10")
        let blob = RedisVectorSetQuery(target: .vector(.fp32(Data([0, 0, 0x80, 0x3F]))))
        #expect(try RedisVectorSets.similarityCommand(key, blob, inlineAttributes: false).arguments[3] == Data([0, 0, 0x80, 0x3F]))
        #expect(throws: RedisVectorSetError.self) { try RedisVectorSets.similarityCommand(key, RedisVectorSetQuery(target: .element(F.bytes("a")), count: 1001), inlineAttributes: false) }
        #expect(throws: RedisVectorSetError.self) {
            try RedisVectorSets.similarityCommand(key, RedisVectorSetQuery(target: .element(F.bytes("a")), filter: String(repeating: "x", count: 2049)), inlineAttributes: false)
        }
        #expect(throws: RedisVectorSetError.self) { try RedisVectorSets.similarityCommand(key, RedisVectorSetQuery(target: .vector(.values([]))), inlineAttributes: false) }
    }

    @Test("VSIM replies read in every shape: RESP2 flat lists by stride, RESP3 lists and maps")
    func similarityReplies() throws {
        let resp2 = try RedisVectorSets.matches(.strings("a", "0.99", "{}", "b", "0.5", ""), scores: true, attributes: true)
        #expect(resp2 == [RedisVectorSetMatch(element: F.bytes("a"), score: 0.99, attributes: F.bytes("{}")),
                          RedisVectorSetMatch(element: F.bytes("b"), score: 0.5, attributes: Data())])
        #expect(try RedisVectorSets.matches(.strings("a", "0.9"), scores: true, attributes: false).first?.score == 0.9)
        #expect(try RedisVectorSets.matches(.array([.bulk("a"), .null]), scores: false, attributes: true).first?.attributes == nil)
        #expect(try RedisVectorSets.matches(.strings("a", "b"), scores: false, attributes: false).map(\.element) == [F.bytes("a"), F.bytes("b")])
        let both = RedisValue.map([RedisPair(key: .bulk("a"), value: .array([.double(0.99), .bulk("{\"n\":1}")]))])
        #expect(try RedisVectorSets.matches(both, scores: true, attributes: true) == [RedisVectorSetMatch(element: F.bytes("a"), score: 0.99, attributes: F.bytes("{\"n\":1}"))])
        let scores = RedisValue.map([RedisPair(key: .bulk("a"), value: .double(0.7))])
        #expect(try RedisVectorSets.matches(scores, scores: true, attributes: false).first?.score == 0.7)
        let attributes = RedisValue.map([RedisPair(key: .bulk("a"), value: .bulk("x"))])
        #expect(try RedisVectorSets.matches(attributes, scores: false, attributes: true).first?.attributes == F.bytes("x"))
        #expect(throws: DatabaseError.self) { try RedisVectorSets.matches(.strings("a", "0.9", "b"), scores: true, attributes: false) }
    }

    @Test("Before 8.0.3 attributes come from VGETATTR instead of WITHATTRIBS: catches searches refused on early Redis 8")
    func earlyAttributes() async throws {
        let session = F.session(version: RedisVersion(8, 0, 2), replies: [
            "VSIM vs ELE a WITHSCORES COUNT 10": .strings("a", "1", "b", "0.5"),
            "VGETATTR vs a": .bulk("{}"),
            "VGETATTR vs b": .null,
        ])
        let matches = try await RedisVectorSets(session: session, database: 0).similar(in: key, RedisVectorSetQuery(target: .element(F.bytes("a")), withAttributes: true))
        #expect(matches.map(\.attributes) == [F.bytes("{}"), nil])
        #expect(!session.sentLines.contains { $0.contains("WITHATTRIBS") })
        let newer = F.session(version: RedisVersion(8, 0, 3), replies: ["VSIM vs ELE a WITHSCORES WITHATTRIBS COUNT 10": .strings("a", "1", "{}")])
        #expect(try await RedisVectorSets(session: newer, database: 0).similar(in: key, RedisVectorSetQuery(target: .element(F.bytes("a")), withAttributes: true)).count == 1)
    }

    // MARK: Adding and removing

    @Test("VADD writes every option in the order the server reads them, repeats an existing set's own options, and refuses wrong dimensions before sending: catches adding to a NOQUANT set refused")
    func adding() async throws {
        let options = RedisVectorSetAddOptions(reduceTo: 2, checkAndSet: true, quantization: RedisVectorSetQuantization.none, explorationFactor: 200, maxLinks: 8)
        let commands = try RedisVectorSets.addCommands(key, [RedisVectorSetNewElement(name: F.bytes("x"), vector: .values([1, 2, 3, 4]), attributes: "{}")], options: options)
        #expect(commands.map(\.description) == ["VADD vs REDUCE 2 VALUES 4 1 2 3 4 x CAS NOQUANT EF 200 SETATTR {} M 8"])
        #expect(throws: RedisVectorSetError.dimensionMismatch(expected: 2, found: 3)) {
            try RedisVectorSets.addCommands(key, [RedisVectorSetNewElement(name: F.bytes("a"), vector: .values([1, 2])),
                                                  RedisVectorSetNewElement(name: F.bytes("b"), vector: .values([1, 2, 3]))], options: RedisVectorSetAddOptions())
        }
        #expect(throws: RedisVectorSetError.self) {
            try RedisVectorSets.addCommands(key, [RedisVectorSetNewElement(name: F.bytes("a"), vector: .values([1, 2]))], options: RedisVectorSetAddOptions(reduceTo: 2))
        }
        let session = F.session(protocolVersion: .resp3, replies: [
            "VINFO new": .null,
            "VADD new VALUES 2 1 2 a": .boolean(true), "VADD new VALUES 2 3 4 b": .boolean(false),
            "VADD new VALUES 2 5 6 c": .error(RedisError(message: "ERR element refused")),
            "VINFO vs": F.simpleMap(("quant-type", .simple("f32")), ("hnsw-m", .integer(8)), ("vector-dim", .integer(2)), ("projection-input-dim", .integer(4))),
            "VADD vs REDUCE 2 VALUES 4 1 2 3 4 d NOQUANT M 8": .boolean(true),
        ])
        let sets = RedisVectorSets(session: session, database: 0)
        let new = RedisKey("new")
        #expect(try await sets.add([RedisVectorSetNewElement(name: F.bytes("a"), vector: .values([1, 2])),
                                    RedisVectorSetNewElement(name: F.bytes("b"), vector: .values([3, 4]))], to: new) == [true, false])
        await #expect(throws: RedisError.self) { try await sets.add(RedisVectorSetNewElement(name: F.bytes("c"), vector: .values([5, 6])), to: new) }
        #expect(try await sets.add(RedisVectorSetNewElement(name: F.bytes("d"), vector: .values([1, 2, 3, 4])), to: key))
        await #expect(throws: RedisVectorSetError.dimensionMismatch(expected: 4, found: 2)) {
            try await sets.add(RedisVectorSetNewElement(name: F.bytes("e"), vector: .values([1, 2])), to: key)
        }
    }

    @Test("Removing the last elements reports the key gone: catches a deleted vector set left in the key list")
    func removing() async throws {
        let session = F.session(replies: ["VREM vs a": .integer(1), "VREM vs b": .integer(0), "EXISTS vs": .integer(0),
                                          "VREM other a": .boolean(true), "EXISTS other": .integer(1)])
        let sets = RedisVectorSets(session: session, database: 0)
        #expect(try await sets.remove([F.bytes("a"), F.bytes("b")], from: key) == RedisVectorSetRemoval(removed: 1, keyDeleted: true))
        #expect(try await sets.remove([F.bytes("a")], from: RedisKey("other")) == RedisVectorSetRemoval(removed: 1, keyDeleted: false))
        #expect(session.sentLines.prefix(3) == ["VREM vs a", "VREM vs b", "EXISTS vs"])
    }

    @Test("Making a set checks the name and vectors first, adds the elements, then sets the TTL")
    func creating() async throws {
        let session = F.session(replies: ["EXISTS vs": .integer(0), "VADD vs VALUES 2 1 0 a Q8 SETATTR {}": .integer(1), "VADD vs VALUES 2 0 1 b Q8": .integer(1),
                                          "EXPIRE vs 60": .integer(1), "EXISTS taken": .integer(1)])
        let sets = RedisVectorSets(session: session, database: 0)
        let elements = [RedisVectorSetNewElement(name: F.bytes("a"), vector: .values([1, 0]), attributes: "{}"),
                        RedisVectorSetNewElement(name: F.bytes("b"), vector: .values([0, 1]))]
        #expect(try await sets.create(key, elements: elements, options: RedisVectorSetAddOptions(quantization: .int8), ttl: 60) == RedisVectorSetCreation(added: 2))
        await #expect(throws: RedisVectorSetError.keyExists(RedisKey("taken"))) { try await sets.create(RedisKey("taken"), elements: elements) }
        await #expect(throws: RedisVectorSetError.noElements) { try await sets.create(key, elements: []) }
        await #expect(throws: RedisVectorSetError.self) {
            try await sets.create(RedisKey("bad"), elements: [RedisVectorSetNewElement(name: F.bytes("a"), vector: .values([1])),
                                                              RedisVectorSetNewElement(name: F.bytes("b"), vector: .values([1, 2]))])
        }
        #expect(!session.sentLines.contains("EXISTS bad"))
    }

    @Test("A server without vector sets says so: catches 'unknown command' on Redis 7")
    func unavailable() async throws {
        let session = F.session(version: RedisVersion(7, 2, 4)) { line in line.hasPrefix("EXISTS") ? .integer(0) : F.unknownCommand(String(line.prefix { $0 != " " })) }
        let sets = RedisVectorSets(session: session, database: 0)
        await #expect(throws: RedisVectorSetError.unavailable) { try await sets.info(of: key) }
        await #expect(throws: RedisVectorSetError.unavailable) { try await sets.elements(of: key) }
        await #expect(throws: RedisVectorSetError.unavailable) { try await sets.remove([F.bytes("a")], from: key) }
        await #expect(throws: RedisVectorSetError.unavailable) {
            try await sets.create(key, elements: [RedisVectorSetNewElement(name: F.bytes("a"), vector: .values([1]))])
        }
    }
}
