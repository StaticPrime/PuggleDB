import Foundation
import Testing
@testable import PuggleDBKit

/// Schema analysis: every field and its types, with their probabilities and statistics, for nested documents and
/// arrays; the CSV and the `$jsonSchema`; and reading the sample through the sample server.
@Suite("Schema analysis")
struct SchemaAnalysisTests {
    private static let people = [
        #"{ _id: 1, name: "Ada", age: 36, address: { city: "London", zip: "N1" } }"#,
        #"{ _id: 2, name: "Bob", age: NumberLong(40), address: { city: "Paris" } }"#,
        #"{ _id: 3, name: null, address: "unknown" }"#,
        #"{ _id: 4, name: "Cy", age: 2.5 }"#,
    ]

    private static let carts = [
        #"{ _id: 1, tags: ["a", "b"], items: [{ sku: "x", qty: 1 }, { sku: "y" }] }"#,
        #"{ _id: 2, tags: [], items: [{ sku: "z", qty: 2 }] }"#,
        #"{ _id: 3, tags: "solo" }"#,
    ]

    private func describe(_ texts: [String], omittingArrayElements: Bool = true) throws -> SchemaAnalysis {
        SchemaAnalysis.describe(try AnalysisTest.documents(texts), namespace: AnalysisTest.namespace,
                                options: SchemaAnalysisOptions(omitsArrayElements: omittingArrayElements))
    }

    /// One field's values, each a document `{ value: … }`.
    private func values(_ values: [String]) throws -> SchemaAnalysis {
        try describe(values.map { "{ value: \($0) }" })
    }

    // MARK: Fields and types

    @Test("Every field is described, nested ones too, with counts against the documents analyzed and types against the field's values")
    func fieldsAndTypes() throws {
        let analysis = try describe(Self.people)
        #expect(analysis.documentCount == 4)
        #expect(analysis.fields.map(\.path) == ["_id", "name", "age", "address"])
        #expect(analysis.allFields.map(\.path) == ["_id", "name", "age", "address", "address.city", "address.zip"])

        let name = try #require(AnalysisTest.field("name", in: analysis))
        #expect(name.count == 4 && name.probability == 1)
        #expect(name.types.map(\.type) == [.string, .null])
        #expect(name.types.map(\.count) == [3, 1])
        #expect(name.types.map(\.probability) == [0.75, 0.25])
        #expect(!name.hasMixedTypes)

        let age = try #require(AnalysisTest.field("age", in: analysis))
        #expect(age.count == 3 && age.probability == 0.75)
        // Types seen as often keep the order they were first seen in.
        #expect(age.types.map(\.type) == [.int32, .int64, .double])
        #expect(age.types.allSatisfy { $0.count == 1 && abs($0.probability - 1.0 / 3) < 1e-12 })
        #expect(age.hasMixedTypes)

        let address = try #require(AnalysisTest.field("address", in: analysis))
        #expect(address.count == 3 && address.occurrences == 3)
        #expect(address.types.map(\.type) == [.document, .string])
        #expect(address.children.map(\.name) == ["city", "zip"])
        let city = try #require(AnalysisTest.field("address.city", in: analysis))
        #expect(city.count == 2 && city.probability == 0.5 && city.occurrences == 2)
        #expect(AnalysisTest.field("address.zip", in: analysis)?.probability == 0.25)
    }

    @Test("Arrays, with their elements omitted, are one field whose items are described under [], documents in them as fields of their own")
    func arraysOmittingElements() throws {
        let analysis = try describe(Self.carts)
        #expect(analysis.allFields.map(\.path) == ["_id", "tags", "tags.[]", "items", "items.[]", "items.[].sku", "items.[].qty"])

        let tags = try #require(AnalysisTest.field("tags", in: analysis))
        #expect(tags.types.map(\.type) == [.array, .string])
        let arrays = try #require(tags.types.first?.statistics)
        #expect(arrays.minimumItems == 0 && arrays.maximumItems == 2 && arrays.averageItems == 1)
        // The items: in one document (the other's array is empty), two strings.
        let items = try #require(AnalysisTest.field("tags.[]", in: analysis))
        #expect(items.name == "[]" && items.count == 1 && items.occurrences == 0)
        #expect(items.types.map(\.type) == [.string] && items.types.first?.count == 2)
        #expect(items.types.first?.statistics.topValues.map(\.value) == [.string("a"), .string("b")])

        // A field inside an array counts documents, but its occurrences count items.
        #expect(AnalysisTest.type(.document, of: "items.[]", in: analysis)?.count == 3)
        let sku = try #require(AnalysisTest.field("items.[].sku", in: analysis))
        #expect(sku.count == 2 && sku.probability == 2.0 / 3 && sku.occurrences == 3)
        #expect(sku.types.first?.count == 3)
        let quantity = try #require(AnalysisTest.field("items.[].qty", in: analysis))
        #expect(quantity.count == 2 && quantity.occurrences == 2)
        #expect(AnalysisTest.type(.array, of: "items", in: analysis)?.statistics.averageItems == 1.5)
    }

    @Test("Arrays with their elements kept have a field for each position too, after []: catches positions mixed into the items")
    func arraysKeepingElements() throws {
        let analysis = try describe(Self.carts, omittingArrayElements: false)
        #expect(analysis.allFields.map(\.path) == [
            "_id", "tags", "tags.[]", "tags.0", "tags.1", "items", "items.[]", "items.[].sku", "items.[].qty", "items.0", "items.0.sku", "items.0.qty",
            "items.1", "items.1.sku",
        ])
        #expect(AnalysisTest.field("tags.1", in: analysis)?.types.first?.statistics.topValues.first?.value == .string("b"))
        #expect(AnalysisTest.field("items.0.sku", in: analysis)?.count == 2)
        // Positions are no keys: the schema is the same either way.
        #expect(analysis.jsonSchema() == (try describe(Self.carts)).jsonSchema())
    }

    // MARK: Statistics

    @Test("Top values are the 10 most common, ties in the order first seen, with a distinct count: catches a sort that reorders ties")
    func topValues() throws {
        let statuses = try values([#""A""#, #""B""#, #""A""#, #""C""#, #""B""#, #""A""#])
        let statistics = try #require(statuses.fields.last?.types.first?.statistics)
        #expect(statistics.topValues.map(\.value) == [.string("A"), .string("B"), .string("C")])
        #expect(statistics.topValues.map(\.count) == [3, 2, 1])
        #expect(statistics.distinctCount == 3 && !statistics.distinctIsCapped)

        let numbers = try values((1...12).map(String.init))
        let twelve = try #require(numbers.fields.last?.types.first?.statistics)
        #expect(twelve.topValues.map(\.value) == (1...10).map { BSONValue.int32(Int32($0)) })
        #expect(twelve.distinctCount == 12)
        #expect(try values(["null", "null"]).fields.last?.types.first?.statistics.topValues.first?.count == 2)
    }

    @Test("Past 10,000 different values, no more are kept and the count says it's capped: catches a field of unique values filling the memory")
    func distinctCap() {
        let documents: [BSONDocument] = (0...10_000).map { ["unique": .string("value \($0)"), "few": .int32(Int32($0 % 3))] }
        let analysis = SchemaAnalysis.describe(documents, namespace: AnalysisTest.namespace)
        let unique = analysis.fields[0].types[0].statistics
        #expect(unique.distinctCount == 10_000 && unique.distinctIsCapped)
        let few = analysis.fields[1].types[0].statistics
        #expect(few.distinctCount == 3 && !few.distinctIsCapped && few.topValues.map(\.count) == [3_334, 3_334, 3_333])
    }

    @Test("Numbers get their minimum, maximum, average and 10 round-edged buckets: catches edges of 0.30000000000000004")
    func numbers() throws {
        let integers = try values((0...100).map(String.init))
        let counted = try #require(integers.fields.last?.types.first?.statistics)
        #expect(counted.minimum == 0 && counted.maximum == 100 && counted.average == 50)
        #expect(counted.histogram.map(\.lower) == stride(from: 0.0, through: 90, by: 10).map { $0 })
        #expect(counted.histogram.map(\.upper) == stride(from: 10.0, through: 100, by: 10).map { $0 })
        // The last bucket holds its upper edge.
        #expect(counted.histogram.map(\.count) == [10, 10, 10, 10, 10, 10, 10, 10, 10, 11])

        let tenths = try values((1...9).map { String(Double($0) / 10) })
        let fractions = try #require(tenths.fields.last?.types.first?.statistics)
        #expect(fractions.histogram.map(\.lower) == [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8])
        #expect(fractions.histogram.last?.upper == 0.9)
        #expect(fractions.histogram.map(\.count) == [1, 1, 1, 1, 1, 1, 1, 2])

        // Ten integers or fewer get a bucket each.
        let small = try values((1...5).map { "NumberLong(\($0))" })
        let few = try #require(small.fields.last?.types.first)
        #expect(few.type == .int64)
        #expect(few.statistics.histogram.map(\.lower) == [1, 2, 3, 4, 5] && few.statistics.histogram.map(\.count) == [1, 1, 1, 1, 1])

        let same = try values(["7", "7", "7"]).fields.last?.types.first?.statistics.histogram
        #expect(same == [ValueStatistics.Bucket(lower: 7, upper: 7, count: 3)])

        let decimals = try #require(try values([#"NumberDecimal("1.5")"#, #"NumberDecimal("2.5")"#]).fields.last?.types.first?.statistics)
        #expect(decimals.minimum == 1.5 && decimals.maximum == 2.5 && decimals.average == 2)
        #expect(decimals.histogram.count == 10 && decimals.histogram.first?.count == 1 && decimals.histogram.last?.count == 1)
        #expect(decimals.histogram.first?.lower == 1.5 && decimals.histogram.last?.upper == 2.5)

        // NaN is a value, but not a number to measure.
        let withNaN = try #require(try values(["1.0", "NaN", "3.0"]).fields.last?.types.first?.statistics)
        #expect(withNaN.minimum == 1 && withNaN.maximum == 3 && withNaN.average == 2 && withNaN.distinctCount == 3)
        #expect(withNaN.histogram.map(\.count).reduce(0, +) == 2)
    }

    @Test("Past 100,000 values, the histogram is estimated from a sample and still adds up, and the minimum, maximum and average stay exact")
    func sampledHistogram() {
        let documents: [BSONDocument] = (0..<150_000).map { ["n": .double(Double($0 % 1000))] }
        let statistics = SchemaAnalysis.describe(documents, namespace: AnalysisTest.namespace).fields[0].types[0].statistics
        #expect(statistics.minimum == 0 && statistics.maximum == 999 && statistics.average == 499.5)
        #expect(statistics.histogram.count == 10 && statistics.histogram.map(\.count).reduce(0, +) == 150_000)
        // Uniform values: each bucket near a tenth.
        #expect(statistics.histogram.allSatisfy { abs($0.count - 15_000) < 1_500 })
    }

    @Test("Strings measure their length in characters, not bytes")
    func strings() throws {
        let statistics = try #require(try values([#""é""#, #""🐶🐶""#, #""abc""#]).fields.last?.types.first?.statistics)
        #expect(statistics.minimumLength == 1 && statistics.maximumLength == 3 && statistics.averageLength == 2)
        #expect(statistics.minimum == nil && statistics.histogram.isEmpty && statistics.byHour.isEmpty)
    }

    @Test("Dates and ObjectIds fall in UTC hours, weekdays (Sunday first), months and years: catches the Mac's time zone creeping in")
    func times() throws {
        let analysis = try values([
            #"ISODate("2024-03-01T12:00:00Z")"#, #"ISODate("2024-03-02T23:30:00Z")"#, #"ISODate("2023-12-31T00:15:00Z")"#, #"ISODate("1969-12-31T23:00:00Z")"#,
        ])
        let statistics = try #require(analysis.fields.last?.types.first?.statistics)
        #expect(statistics.earliest == AnalysisTest.date("1969-12-31T23:00:00Z"))
        #expect(statistics.latest == AnalysisTest.date("2024-03-02T23:30:00Z"))
        var hours = Array(repeating: 0, count: 24)
        hours[0] = 1
        hours[12] = 1
        hours[23] = 2
        #expect(statistics.byHour == hours)
        #expect(statistics.byWeekday == [1, 0, 0, 1, 0, 1, 1])
        #expect(statistics.byMonth == [0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 2])
        #expect(statistics.byYear.map(\.year) == [1969, 2023, 2024] && statistics.byYear.map(\.count) == [1, 1, 2])

        // 0x65e1c340 seconds: 2024-03-01T12:00:00Z, a Friday.
        let ids = try #require(try values([#"ObjectId("65e1c3400000000000000000")"#]).fields.last?.types.first?.statistics)
        #expect(ids.earliest == AnalysisTest.date("2024-03-01T12:00:00Z") && ids.byHour[12] == 1 && ids.byWeekday[5] == 1 && ids.byMonth[2] == 1)
        #expect(ids.byYear.map(\.year) == [2024] && ids.topValues.count == 1)
    }

    @Test("Booleans count trues and falses")
    func booleans() throws {
        let statistics = try #require(try values(["true", "false", "true"]).fields.last?.types.first?.statistics)
        #expect(statistics.trueCount == 2 && statistics.falseCount == 1 && statistics.distinctCount == 2)
    }

    // MARK: Output

    @Test("The CSV has a row per field and type: probability, type share and the type's statistics, quoted where needed")
    func csv() throws {
        let analysis = try describe([#"{ _id: 1, name: "Ada", ok: true }"#, #"{ _id: 2, name: "Bob, Jr.", ok: false }"#])
        let lines = analysis.csv().split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines == [
            "path,type,count,probability,type count,type share,distinct values,top values,minimum,maximum,average,shortest,longest,average length,"
                + "earliest,latest,true,false,fewest items,most items,average items",
            "_id,Int32,2,1.0,2,1.0,2,1 (1); 2 (1),1.0,2.0,1.5,,,,,,,,,,",
            #"name,String,2,1.0,2,1.0,2,"""Ada"" (1); ""Bob, Jr."" (1)",,,,3,8,5.5,,,,,,,"#,
            "ok,Boolean,2,1.0,2,1.0,2,true (1); false (1),,,,,,,,,1,1,,,",
            "",
        ])
        let dated = try describe([#"{ at: ISODate("2024-03-01T12:00:00Z"), tags: [1, 2] }"#])
        let row = try #require(dated.csv().split(separator: "\n").first { $0.hasPrefix("at,") })
        #expect(row.hasPrefix(#"at,Date,1,1.0,1,1.0,1,"{""$date"":""2024-03-01T12:00:00.000Z""} (1)","#))
        #expect(row.contains(",2024-03-01T12:00:00.000Z,2024-03-01T12:00:00.000Z,"))
        #expect(dated.csv().contains("\ntags,Array,1,1.0,1,1.0,,,,,,,,,,,,,2,2,2.0\n"))
    }

    @Test("The JSON schema accepts every document analyzed, requires what every document (and every item's document) has, and no more")
    func jsonSchema() async throws {
        let texts = [
            #"{ _id: 1, name: "Ada", tags: ["a"], items: [{ sku: "x", qty: 1 }], address: { city: "London" } }"#,
            #"{ _id: 2, name: null, tags: [], items: [{ sku: "y" }, { sku: "z", qty: NumberLong(2) }], address: { city: "Paris", zip: "75" } }"#,
            #"{ _id: 3, name: "Cy", tags: "solo", items: [], address: "unknown", extra: 1.5 }"#,
        ]
        let analysis = try describe(texts)
        let schema = analysis.jsonSchema()
        #expect(schema == (try SampleTest.document("""
            { $jsonSchema: { bsonType: "object", required: ["_id", "name", "tags", "items", "address"], properties: {
                _id: { bsonType: "int" },
                name: { bsonType: ["string", "null"] },
                tags: { bsonType: ["array", "string"], items: { bsonType: "string" } },
                items: { bsonType: "array", items: { bsonType: "object", required: ["sku"], properties: {
                    sku: { bsonType: "string" }, qty: { bsonType: ["int", "long"] } } } },
                address: { bsonType: ["object", "string"], required: ["city"], properties: { city: { bsonType: "string" }, zip: { bsonType: "string" } } },
                extra: { bsonType: "double" }
            } } }
            """)))
        let session = try await TransferTest.session(AnalysisTest.server(try AnalysisTest.documents(texts + [
            #"{ _id: 4, tags: [], items: [], address: { city: "Rome" } }"#,
            #"{ _id: 5, name: "Di", tags: [], items: [{ qty: 3 }], address: { city: "Oslo" } }"#,
            #"{ _id: 6, name: 7, tags: [], items: [], address: { city: "Nice" } }"#,
        ])))
        // The sample passes; a document without a name, an item without a sku, or a name of another type doesn't.
        #expect(try await AnalysisTest.count(schema, on: session) == 3)
        #expect(try await AnalysisTest.count(["$nor": .array([.document(schema)])], on: session) == 3)
    }

    // MARK: Fields as queries

    @Test("A field's queries drop the [] marker and find the documents the analysis counted: catches a query for a field named []")
    func fieldFilters() async throws {
        let analysis = try describe(Self.carts)
        let session = try await TransferTest.session(AnalysisTest.server(try AnalysisTest.documents(Self.carts)))
        let quantity = try #require(AnalysisTest.field("items.[].qty", in: analysis))
        #expect(quantity.filter(present: true) == ["items.qty": .document(["$exists": .bool(true)])])
        #expect(try await AnalysisTest.count(quantity.filter(present: true), on: session) == quantity.count)
        #expect(try await AnalysisTest.count(quantity.filter(present: false), on: session) == analysis.documentCount - quantity.count)

        let tagItems = try #require(AnalysisTest.field("tags.[]", in: analysis))
        #expect(tagItems.filter(present: true) == ["tags.0": .document(["$exists": .bool(true)])])
        #expect(try await AnalysisTest.count(tagItems.filter(present: true), on: session) == tagItems.count)
        #expect(tagItems.filter(type: .string) == ["tags": .document(["$elemMatch": .document(["$type": .string("string")])])])
        #expect(try await AnalysisTest.count(tagItems.filter(type: .string), on: session) == 1)

        let tags = try #require(AnalysisTest.field("tags", in: analysis))
        #expect(tags.filter(type: .array) == ["tags": .document(["$type": .string("array")])])
        #expect(try await AnalysisTest.count(tags.filter(type: .array), on: session) == 2)
        // As MongoDB matches $type, the array of strings matches too.
        #expect(try await AnalysisTest.count(tags.filter(type: .string), on: session) == 2)
        let sku = try #require(AnalysisTest.field("items.[].sku", in: analysis))
        #expect(try await AnalysisTest.count(sku.filter(type: .string), on: session) == sku.count)
        #expect(FieldSummary(path: "address.city", name: "city", count: 1, probability: 1, types: [], children: []).filter(type: .int64)
            == ["address.city": .document(["$type": .string("long")])])
    }

    // MARK: Reading the sample

    private func numberedServer() -> RecordingHandler {
        let documents: [BSONDocument] = (1...100).map { ["_id": .int32(Int32($0)), "even": .bool($0 % 2 == 0)] }
        return RecordingHandler(server: AnalysisTest.server(documents))
    }

    @Test("A random sample is $sample after a $match for the filter; the first and last are finds sorted by $natural with a limit")
    func sampling() async throws {
        let recorder = numberedServer()
        let session = try await TransferTest.session(recorder)

        let first = try await SchemaAnalysis.run(AnalysisTest.namespace, options: SchemaAnalysisOptions(sample: .first(3)), session: session)
        #expect(first.documentCount == 3)
        #expect(AnalysisTest.type(.int32, of: "_id", in: first)?.statistics.maximum == 3)
        let firstFind = try #require(recorder.sent("find").last)
        #expect(firstFind["sort"] == .document(["$natural": .int32(1)]) && firstFind["limit"] == .int32(3))

        let last = try await SchemaAnalysis.run(AnalysisTest.namespace, options: SchemaAnalysisOptions(sample: .last(3)), session: session)
        #expect(AnalysisTest.type(.int32, of: "_id", in: last)?.statistics.minimum == 98)
        #expect(recorder.sent("find").last?["sort"] == .document(["$natural": .int32(-1)]))

        let random = try await SchemaAnalysis.run(AnalysisTest.namespace, options: SchemaAnalysisOptions(sample: .random(10), filter: ["even": .bool(true)]),
                                                  session: session)
        #expect(random.documentCount == 10)
        #expect(AnalysisTest.type(.bool, of: "even", in: random)?.statistics.trueCount == 10)
        let aggregate = try #require(recorder.sent("aggregate").last)
        #expect(aggregate["pipeline"] == .array([.document(["$match": .document(["even": .bool(true)])]), .document(["$sample": .document(["size": .int32(10)])])]))

        let finds = recorder.sent("find").count
        let none = try await SchemaAnalysis.run(AnalysisTest.namespace, options: SchemaAnalysisOptions(sample: .first(0)), session: session)
        #expect(none.documentCount == 0 && none.fields.isEmpty && recorder.sent("find").count == finds)
    }

    @Test("All the documents are read through a cursor a batch at a time, with progress against the count")
    func everything() async throws {
        let recorder = numberedServer()
        let session = try await TransferTest.session(recorder)
        let log = ProgressLog()
        let analysis = try await SchemaAnalysis.run(AnalysisTest.namespace, options: SchemaAnalysisOptions(sample: .all, filter: ["even": .bool(false)]),
                                                    session: session, batchSize: 7, progress: log.callback)
        #expect(analysis.documentCount == 50 && !analysis.wasStopped)
        #expect(recorder.sent("getMore").count == 7)
        #expect(recorder.sent("getMore").allSatisfy { $0["batchSize"] == .int32(7) })
        #expect(log.all.first?.expectedDocuments == 50 && log.all.first?.documents == 0)
        #expect(log.last?.documents == 50)
        #expect(analysis.namespace == AnalysisTest.namespace && analysis.options.sample == .all)
    }

    @Test("Stopping ends the analysis between batches, describing what was read and closing the cursor: catches a stop that throws the sample away")
    func stopping() async throws {
        let recorder = numberedServer()
        let session = try await TransferTest.session(recorder)
        let stop = TransferStopSignal()
        stop.stop()
        let analysis = try await SchemaAnalysis.run(AnalysisTest.namespace, options: SchemaAnalysisOptions(sample: .all), session: session, stop: stop, batchSize: 10)
        #expect(analysis.wasStopped && analysis.documentCount == 10)
        #expect(AnalysisTest.field("_id", in: analysis)?.count == 10)
        #expect(recorder.sent("getMore").isEmpty && recorder.sent("killCursors").count == 1)
    }

    // MARK: Performance

    @Test("100,000 small documents are described in a few seconds: catches work that grows with the square of the documents")
    func hundredThousandDocuments() {
        let documents = (0..<100_000).map { index -> BSONDocument in
            var document: BSONDocument = ["_id": .int32(Int32(index)), "name": .string("item \(index)")]
            document.append("price", .double(Double(index % 1000) / 4))
            document.append("flag", .bool(index % 3 == 0))
            document.append("at", .date(BSONDate(millisecondsSinceEpoch: 1_700_000_000_000 + Int64(index) * 60_000)))
            document.append("tags", .array([.string("a"), .string(index % 2 == 0 ? "even" : "odd")]))
            document.append("address", .document(["city": .string("City \(index % 50)")]))
            return document
        }
        let clock = ContinuousClock()
        let began = clock.now
        let analysis = SchemaAnalysis.describe(documents, namespace: AnalysisTest.namespace)
        let took = began.duration(to: clock.now)
        #expect(analysis.documentCount == 100_000 && analysis.allFields.count == 9)
        // Room for a debug build on a busy Mac; work that grows with the square of 100,000 documents takes hours.
        #expect(took < .seconds(60), "describing took \(took)")
    }
}
