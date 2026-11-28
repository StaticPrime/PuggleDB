import Foundation
import Testing
@testable import PuggleDBKit

/// Comparing collections on two in-memory servers (two deployments): every kind of difference, the options, match
/// fields that repeat, keys of mixed types in the server's order, batches, progress, stopping, the CSV and a large
/// comparison.
@Suite("Data compare")
struct DataCompareTests {
    static let source = [
        #"{ _id: 1, name: "a", qty: 1 }"#,
        #"{ _id: 2, name: "b", qty: 2, tags: ["x", "y"] }"#,
        #"{ _id: 3, name: "c" }"#,
        #"{ _id: 4, address: { city: "Paris", zip: "75" } }"#,
        #"{ _id: 5, n: 1, items: [{ price: 2 }] }"#,
    ]
    static let target = [
        #"{ _id: 1, name: "a", qty: 1 }"#,
        #"{ _id: 2, name: "B", qty: 2, tags: ["x"] }"#,
        #"{ _id: 4, address: { city: "Lyon" }, extra: true }"#,
        #"{ _id: 5, n: 1.0, items: [{ price: NumberLong(2) }] }"#,
        #"{ _id: 7, name: "g" }"#,
    ]

    /// Sessions on two servers holding `shop.orders`.
    static func sessions(_ source: [String], _ target: [String]) async throws -> (source: any MongoSession, target: any MongoSession) {
        (try await TransferTest.session(AnalysisTest.server(try AnalysisTest.documents(source)), host: "source.test"),
         try await TransferTest.session(AnalysisTest.server(try AnalysisTest.documents(target)), host: "target.test"))
    }

    static func compare(_ source: [String], _ target: [String], options: CompareOptions = CompareOptions()) async throws -> CompareResult {
        let (from, to) = try await sessions(source, target)
        return try await DataCompare.run(source: AnalysisTest.namespace, in: from, target: AnalysisTest.namespace, in: to, options: options)
    }

    private func value(_ text: String) throws -> BSONValue {
        try SampleTest.value(text)
    }

    @Test("Each kind of difference, field by field: changed, only on one side, nested paths and array positions, in the order of the keys")
    func kinds() async throws {
        let result = try await Self.compare(Self.source, Self.target)
        #expect(result.sourceCount == 5 && result.targetCount == 5)
        #expect(result.identical == 1 && result.different == 3 && result.onlyInSource == 1 && result.onlyInTarget == 1)
        #expect(result.differences.map(\.key) == [2, 3, 4, 5, 7].map { ["_id": .int32($0)] })
        #expect(result.differences.map(\.kind) == [.different, .onlyInSource, .different, .different, .onlyInTarget])
        #expect(!result.wasStopped && result.multipleMatches.isEmpty)

        let second = result.differences[0]
        #expect(second.fields == [
            FieldDifference(path: "name", kind: .changed, source: .string("b"), target: .string("B")),
            FieldDifference(path: "tags.1", kind: .onlyInSource, source: .string("y"), target: nil),
        ])
        let (sourceDocuments, targetDocuments) = (try AnalysisTest.documents(Self.source), try AnalysisTest.documents(Self.target))
        #expect(second.source == sourceDocuments[1] && second.target == targetDocuments[1])
        #expect(result.differences[1].source == sourceDocuments[2] && result.differences[1].target == nil)
        // The source's fields in its order, then the target's own.
        #expect(result.differences[2].fields == [
            FieldDifference(path: "address.city", kind: .changed, source: .string("Paris"), target: .string("Lyon")),
            FieldDifference(path: "address.zip", kind: .onlyInSource, source: .string("75"), target: nil),
            FieldDifference(path: "extra", kind: .onlyInTarget, source: nil, target: .bool(true)),
        ])
        #expect(result.differences[3].fields == [
            FieldDifference(path: "n", kind: .changed, source: .int32(1), target: .double(1)),
            FieldDifference(path: "items.0.price", kind: .changed, source: .int32(2), target: .int64(2)),
        ])
        #expect(result.differences[4].target == targetDocuments[4])
    }

    @Test("numbersAsEqual makes Int32, Int64, Double and Decimal128 of one value the same, at any depth: catches numbers compared by type")
    func numbersAsEqual() async throws {
        let result = try await Self.compare(Self.source, Self.target, options: CompareOptions(numbersAsEqual: true))
        #expect(result.identical == 2 && result.different == 2)
        #expect(!result.differences.contains { $0.key == ["_id": .int32(5)] })

        let decimals = try await Self.compare([#"{ _id: 1, a: [1, { b: NumberDecimal("2.50") }] }"#], [#"{ _id: 1, a: [NumberLong(1), { b: 2.5 }] }"#],
                                              options: CompareOptions(numbersAsEqual: true))
        #expect(decimals.identical == 1)
        let strict = try await Self.compare([#"{ _id: 1, a: 1 }"#], [#"{ _id: 1, a: "1" }"#], options: CompareOptions(numbersAsEqual: true))
        #expect(strict.different == 1)
    }

    @Test("Ignored fields and what's in them are left out, and an ignored path inside arrays leaves out that field of every item")
    func ignoredFields() async throws {
        let result = try await Self.compare(Self.source, Self.target, options: CompareOptions(ignoredFields: ["address.zip", "extra", "items.price"]))
        let fourth = try #require(result.differences.first { $0.key == ["_id": .int32(4)] })
        #expect(fourth.fields.map(\.path) == ["address.city"])
        #expect(result.differences.first { $0.key == ["_id": .int32(5)] }?.fields.map(\.path) == ["n"])

        let whole = try await Self.compare(Self.source, Self.target, options: CompareOptions(ignoredFields: ["address", "extra", "n", "items", "name", "tags"]))
        #expect(whole.identical == 4 && whole.different == 0)
    }

    @Test("Matching on other fields: repeated values are multiple matches with how many on each side, never paired; the rest pair whatever their _id")
    func otherMatchFields() async throws {
        let source = [
            #"{ _id: 1, sku: "A", v: 1 }"#, #"{ _id: 2, sku: "B", v: 2 }"#, #"{ _id: 3, sku: "B", v: 3 }"#, #"{ _id: 4, sku: "C", v: 4 }"#, #"{ _id: 5, v: 5 }"#,
        ]
        let target = [
            #"{ _id: 11, sku: "A", v: 1 }"#, #"{ _id: 12, sku: "B", v: 2 }"#, #"{ _id: 14, sku: "C", v: 40 }"#,
            #"{ _id: 15, sku: "D", v: 5 }"#, #"{ _id: 16, sku: "D", v: 6 }"#, #"{ _id: 17, sku: "D", v: 7 }"#,
        ]
        let result = try await Self.compare(source, target, options: CompareOptions(matchFields: ["sku"], ignoredFields: ["_id"]))
        #expect(result.sourceCount == 5 && result.targetCount == 6)
        #expect(result.identical == 1 && result.different == 1 && result.onlyInSource == 1 && result.onlyInTarget == 0)
        #expect(result.multipleMatches.map(\.key) == [["sku": .string("B")], ["sku": .string("D")]])
        #expect(result.multipleMatches.map(\.source) == [2, 0] && result.multipleMatches.map(\.target) == [1, 3])
        #expect(result.multipleMatchCount == 2)
        // A document without the match field sorts first, as a null, and its key leaves the field out.
        #expect(result.differences.map(\.key) == [[:], ["sku": .string("C")]])
        #expect(result.differences[1].fields == [FieldDifference(path: "v", kind: .changed, source: .int32(4), target: .int32(40))])

        // Without _id left out, the paired documents differ in it.
        let withIDs = try await Self.compare(source, target, options: CompareOptions(matchFields: ["sku"]))
        #expect(withIDs.identical == 0 && withIDs.different == 2)
        #expect(withIDs.differences.map { $0.fields.map(\.path) } == [[], ["_id"], ["_id", "v"]])
    }

    @Test("Keys of every type merge in MongoDB's order, and numbers equal across types pair: catches a merge that sorts differently from the server")
    func mixedKeyTypes() async throws {
        let sourceIDs = [
            "MinKey", "null", "1", "2.5", "NumberLong(3)", #""a""#, #""b""#, "{ x: 1 }", #"ObjectId("65e1c3400000000000000001")"#, "false", "true",
            #"ISODate("2024-01-01T00:00:00Z")"#, "Timestamp(1, 1)", "MaxKey",
        ]
        let targetIDs = [
            "null", "1.0", "NumberLong(3)", "10", #""a""#, #""c""#, "{ x: 1 }", #"ObjectId("65e1c3400000000000000001")"#, "true",
            #"ISODate("2024-01-01T00:00:00Z")"#, "MaxKey",
        ]
        // Shuffled, so the server's sort puts them in order.
        let result = try await Self.compare(sourceIDs.reversed().map { "{ _id: \($0), v: 1 }" }, targetIDs.shuffled().map { "{ _id: \($0), v: 1 }" },
                                            options: CompareOptions(batchSize: 2))
        #expect(result.identical == 9 && result.different == 0)
        #expect(result.onlyInSource == 5 && result.onlyInTarget == 2)
        #expect(try result.differences.map { $0.key["_id"] } == ["MinKey", "2.5", "10", #""b""#, #""c""#, "false", "Timestamp(1, 1)"].map(value))
        #expect(result.differences.map(\.kind) == [.onlyInSource, .onlyInSource, .onlyInTarget, .onlyInSource, .onlyInTarget, .onlyInSource, .onlyInSource])
    }

    @Test("Arrays in match fields merge by their smallest item, as the server sorts them, and pair by the whole array: catches arrays paired by one item")
    func arrayMatchValues() async throws {
        let result = try await Self.compare([#"{ _id: 1, tags: [1, 5] }"#, #"{ _id: 2, tags: [1, 7] }"#, #"{ _id: 3, tags: [0, 9] }"#],
                                            [#"{ _id: 11, tags: [1, 5] }"#, #"{ _id: 12, tags: [2] }"#],
                                            options: CompareOptions(matchFields: ["tags"], ignoredFields: ["_id"]))
        #expect(result.identical == 1 && result.onlyInSource == 2 && result.onlyInTarget == 1 && result.multipleMatches.isEmpty)
        #expect(try result.differences.map { $0.key["tags"] } == ["[0, 9]", "[1, 7]", "[2]"].map(value))
    }

    @Test("Any batch size gives the same result, runs of equal keys read across batches: catches a run cut at a batch boundary")
    func batches() async throws {
        let source = (1...30).map { #"{ _id: \#($0), k: \#($0 / 3), v: \#($0 % 4) }"# }
        let target = (1...30).filter { $0 % 5 != 0 }.map { #"{ _id: \#($0 + 100), k: \#($0 / 3), v: \#($0 % 3) }"# }
        let options = CompareOptions(matchFields: ["k"], ignoredFields: ["_id"], batchSize: 1000)
        let reference = try await Self.compare(source, target, options: options)
        #expect(reference.multipleMatchCount > 0)
        for size in [1, 2, 3, 7] {
            var small = options
            small.batchSize = size
            let result = try await Self.compare(source, target, options: small)
            #expect(result.differences == reference.differences, "batch size \(size)")
            #expect(result.multipleMatches.map(\.key) == reference.multipleMatches.map(\.key))
            #expect(result.identical == reference.identical && result.sourceCount == 30 && result.targetCount == 24)
        }
    }

    @Test("The filter applies to both sides")
    func filter() async throws {
        let result = try await Self.compare(Self.source, Self.target, options: CompareOptions(filter: ["_id": .document(["$in": .array([1, 2, 3, 7].map { .int32($0) })])]))
        #expect(result.sourceCount == 3 && result.targetCount == 3)
        #expect(result.identical == 1 && result.different == 1 && result.onlyInSource == 1 && result.onlyInTarget == 1)
    }

    @Test("Progress counts the documents compared on the side further along, against the larger side's count")
    func progress() async throws {
        let (from, to) = try await Self.sessions(Self.source, Self.target + [#"{ _id: 8 }"#])
        let log = ProgressLog()
        let result = try await DataCompare.run(source: AnalysisTest.namespace, in: from, target: AnalysisTest.namespace, in: to,
                                               options: CompareOptions(batchSize: 2), progress: log.callback)
        #expect(log.all.first?.expectedDocuments == 6 && log.all.first?.documents == 0)
        #expect(log.last?.documents == 6 && result.targetCount == 6)
    }

    @Test("Stopping ends the comparison with what was compared and closes both cursors: catches cursors left open on the servers")
    func stopping() async throws {
        let sourceServer = RecordingHandler(server: AnalysisTest.server(try AnalysisTest.documents(Self.source)))
        let targetServer = RecordingHandler(server: AnalysisTest.server(try AnalysisTest.documents(Self.target)))
        let stop = TransferStopSignal()
        stop.stop()
        let result = try await DataCompare.run(source: AnalysisTest.namespace, in: try await TransferTest.session(sourceServer, host: "source.test"),
                                               target: AnalysisTest.namespace, in: try await TransferTest.session(targetServer, host: "target.test"),
                                               options: CompareOptions(batchSize: 2), stop: stop)
        #expect(result.wasStopped && result.sourceCount == 0 && result.differences.isEmpty)
        #expect(sourceServer.sent("killCursors").count == 1 && targetServer.sent("killCursors").count == 1)
        // Each side was read sorted by the match fields, in byte order.
        let find = try #require(sourceServer.sent("find").first)
        #expect(find["sort"] == .document(["_id": .int32(1)]) && find["collation"] == .document(["locale": .string("simple")]))
        #expect(find["batchSize"] == .int32(2) && find["allowDiskUse"] == .bool(true))
    }

    @Test("The CSV has a row per document difference: kind, key, then path, source and target for each field, in compact relaxed Extended JSON")
    func csv() async throws {
        let result = try await Self.compare(Self.source, Self.target)
        let lines = result.csv().split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines == [
            "kind,key,path,source,target,path 2,source 2,target 2,path 3,source 3,target 3",
            #"different,"{""_id"":2}",name,"""b""","""B""",tags.1,"""y""",,,,"#,
            #"only in source,"{""_id"":3}",,"{""_id"":3,""name"":""c""}",,,,,,,"#,
            #"different,"{""_id"":4}",address.city,"""Paris""","""Lyon""",address.zip,"""75""",,extra,,true"#,
            #"different,"{""_id"":5}",n,1,1.0,items.0.price,2,2,,,"#,
            #"only in target,"{""_id"":7}",,,"{""_id"":7,""name"":""g""}",,,,,,"#,
            "",
        ])
        #expect(CompareResult(source: AnalysisTest.namespace, target: AnalysisTest.namespace, options: CompareOptions()).csv() == "kind,key,path,source,target\n")
    }

    @Test("20,000 documents a side compare in a few seconds, keeping the first 10,000 differences and counting them all: catches a quadratic merge")
    func twentyThousandDocuments() async throws {
        func item(_ index: Int, name: String) -> BSONDocument {
            ["_id": .int32(Int32(index)), "name": .string(name), "n": .int32(Int32(index))]
        }
        let source = (1...20_000).map { item($0, name: "item \($0)") }
        var target = (1...20_000).filter { $0 % 4 != 0 }.map { item($0, name: $0 % 2 == 0 ? "changed \($0)" : "item \($0)") }
        target += (20_001...21_000).map { item($0, name: "new") }
        let from = try await TransferTest.session(AnalysisTest.server(source), host: "source.test")
        let to = try await TransferTest.session(AnalysisTest.server(target), host: "target.test")
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await DataCompare.run(source: AnalysisTest.namespace, in: from, target: AnalysisTest.namespace, in: to)
        let took = start.duration(to: clock.now)
        #expect(result.identical == 10_000 && result.different == 5_000 && result.onlyInSource == 5_000 && result.onlyInTarget == 1_000)
        #expect(result.differences.count == CompareResult.maxKept)
        #expect(result.sourceCount == 20_000 && result.targetCount == 16_000)
        // Room for a debug build on a busy Mac; a quadratic merge of 20,000 by 16,000 documents takes minutes.
        #expect(took < .seconds(30), "comparing took \(took)")
    }
}
