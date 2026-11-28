import Foundation
import Testing
@testable import PuggleDBKit

/// Relaxed and canonical Extended JSON as exports write it, compact and pretty, and shell syntax: each reads back as
/// the values written.
@Suite("Extended JSON for exports")
struct ExtendedJSONExportTests {
    private let every = TransferTest.everyType

    @Test("Canonical text, compact or pretty, reads back as exactly the document: catches a type lost on its way out")
    func canonicalRoundTrips() throws {
        for pretty in [false, true] {
            let text = ExtendedJSON.string(every, relaxed: false, pretty: pretty)
            #expect(try ExtendedJSON.parseDocument(text) == every, "pretty: \(pretty)")
        }
    }

    @Test("Compact canonical text is the stored form, byte for byte: catches two canonical writers drifting apart")
    func compactCanonicalIsTheStoredForm() {
        #expect(ExtendedJSON.string(every, relaxed: false, pretty: false) == ExtendedJSON.canonicalString(every))
        for element in every {
            #expect(ExtendedJSON.string(element.value, relaxed: false, pretty: false) == ExtendedJSON.canonicalString(element.value), "\(element.key)")
        }
    }

    @Test("Relaxed text, compact or pretty, reads back as the document, a small Int64 as an Int32: catches a double read back as an integer")
    func relaxedRoundTrips() throws {
        for pretty in [false, true] {
            let text = ExtendedJSON.string(every, relaxed: true, pretty: pretty)
            #expect(try ExtendedJSON.parseDocument(text) == TransferTest.relaxedReading(every), "pretty: \(pretty)")
        }
    }

    @Test("Relaxed text writes plain numbers and ISO dates, and wraps the rest as canonical text does: catches $numberInt in a relaxed export",
          arguments: [
              (BSONValue.int32(7), "7"),
              (.int64(-9_000_000_000), "-9000000000"),
              (.double(1), "1.0"),
              (.double(-0.0), "-0.0"),
              (.double(1.5e300), "1.5E+300"),
              (.double(.nan), #"{"$numberDouble":"NaN"}"#),
              (.double(-.infinity), #"{"$numberDouble":"-Infinity"}"#),
              (.date(BSONDate(millisecondsSinceEpoch: 1_709_294_400_000)), #"{"$date":"2024-03-01T12:00:00.000Z"}"#),
              (.date(BSONDate(millisecondsSinceEpoch: 0)), #"{"$date":"1970-01-01T00:00:00.000Z"}"#),
              (.date(BSONDate(millisecondsSinceEpoch: -1)), #"{"$date":{"$numberLong":"-1"}}"#),
              (.date(BSONDate(millisecondsSinceEpoch: 253_402_300_800_000)), #"{"$date":{"$numberLong":"253402300800000"}}"#),
              (.decimal128(Decimal128("1.10")!), #"{"$numberDecimal":"1.10"}"#),
              (.objectId(TransferTest.objectId), #"{"$oid":"66f1c0a2e4b0c9a1d2f3e4a5"}"#),
              (.timestamp(BSONTimestamp(seconds: 1, increment: 2)), #"{"$timestamp":{"t":1,"i":2}}"#),
              (.string("a\"b\\c\u{7}"), #""a\"b\\c\u0007""#),
          ])
    func relaxedValueText(value: BSONValue, expected: String) {
        #expect(ExtendedJSON.string(value, relaxed: true, pretty: false) == expected)
    }

    @Test("Pretty text puts each field on its own line, two spaces in, and keeps type wrappers on one line")
    func prettyText() {
        let document: BSONDocument = [
            "_id": .objectId(TransferTest.objectId), "tags": .array([.string("a"), .int32(2)]), "empty": .document([:]), "none": .array([]),
            "at": .date(BSONDate(millisecondsSinceEpoch: 0)), "scope": .javascriptWithScope(code: "x", scope: ["x": .int32(1), "y": .array([.int32(2)])]),
        ]
        #expect(ExtendedJSON.string(document, relaxed: true, pretty: true) == """
        {
          "_id": {"$oid": "66f1c0a2e4b0c9a1d2f3e4a5"},
          "tags": [
            "a",
            2
          ],
          "empty": {},
          "none": [],
          "at": {"$date": "1970-01-01T00:00:00.000Z"},
          "scope": {"$code": "x", "$scope": {"x": 1, "y": [2]}}
        }
        """)
        #expect(ExtendedJSON.string(["n": .int32(1)], relaxed: false, pretty: true) == "{\n  \"n\": {\"$numberInt\": \"1\"}\n}")
    }

    @Test("Shell syntax, compact or pretty, reads back as exactly the document: catches an export the JSON view couldn't read back")
    func shellRoundTrips() throws {
        #expect(try ShellSyntax.parseDocument(ShellSyntax.format(.document(every))) == every)
        #expect(try ShellSyntax.parseDocument(ShellSyntax.formatPretty(every)) == every)
    }

    @Test("Every layout and flavor of a JSON export reads back through the importer as the documents written")
    func exportLayoutsReadBack() throws {
        let documents = [every, ["_id": .int32(2), "n": .int64(3)], ["_id": .int32(3)]]
        for flavor in JSONExportFlavor.allCases {
            for layout in JSONExportLayout.allCases {
                for pretty in [false, true] {
                    let text = ExportPreview.text(for: documents, format: .json(JSONExportOptions(flavor: flavor, layout: layout, pretty: pretty)))
                    let preview = try ImportPreview.read(.text(text), format: .json, limit: 10)
                    let expected = flavor == .relaxed ? documents.map(TransferTest.relaxedReading) : documents
                    #expect(preview.issues.isEmpty, "\(flavor) \(layout) pretty: \(pretty): \(preview.issues)")
                    #expect(preview.documents == expected, "\(flavor) \(layout) pretty: \(pretty)")
                }
            }
        }
    }

    @Test("JSON layouts: lines, pretty documents one after another, and an array, compact or indented")
    func layouts() {
        let documents: [BSONDocument] = [["a": .int32(1)], ["a": .int32(2)]]
        func text(_ layout: JSONExportLayout, pretty: Bool, flavor: JSONExportFlavor = .relaxed) -> String {
            ExportPreview.text(for: documents, format: .json(JSONExportOptions(flavor: flavor, layout: layout, pretty: pretty)))
        }
        #expect(text(.documents, pretty: false) == "{\"a\":1}\n{\"a\":2}\n")
        #expect(text(.documents, pretty: true) == "{\n  \"a\": 1\n}\n{\n  \"a\": 2\n}\n")
        #expect(text(.array, pretty: false) == "[{\"a\":1},{\"a\":2}]\n")
        #expect(text(.array, pretty: true) == "[\n  {\n    \"a\": 1\n  },\n  {\n    \"a\": 2\n  }\n]\n")
        #expect(text(.array, pretty: true, flavor: .shell) == "[\n  {\n    a: 1\n  },\n  {\n    a: 2\n  }\n]\n")
        #expect(text(.documents, pretty: false, flavor: .shell) == "{ a: 1 }\n{ a: 2 }\n")
        #expect(ExportPreview.text(for: [], format: .json(JSONExportOptions(layout: .array, pretty: true))) == "[]\n")
    }
}

/// The corpus's relaxed Extended JSON against the relaxed writer.
@Suite("BSON corpus: relaxed Extended JSON", .enabled(if: Corpus.isAvailable, "The corpus isn't downloaded: run Tools/fetch-bson-corpus.sh"))
struct RelaxedCorpusTests {
    @Test("Relaxed text reads back as the corpus's relaxed text does: catches a relaxed export other tools read as another value",
          arguments: Corpus.contents.valid.filter { $0.relaxedExtJSON != nil })
    func relaxedMatchesTheCorpus(_ testCase: Corpus.ValidCase) throws {
        let document = try BSONDocument(bsonBytes: testCase.canonicalBSON)
        let written = ExtendedJSON.string(document, relaxed: true, pretty: false)
        let expected = try ExtendedJSON.parseDocument(try #require(testCase.relaxedExtJSON))
        #expect(try ExtendedJSON.parseDocument(written) == expected, "wrote \(written)")
        #expect(try ExtendedJSON.parseDocument(ExtendedJSON.string(document, relaxed: true, pretty: true)) == expected)
    }

    @Test("Canonical text, compact or pretty, reads back as the corpus's document", arguments: Corpus.contents.valid.filter { !$0.lossy })
    func canonicalMatchesTheCorpus(_ testCase: Corpus.ValidCase) throws {
        let document = try BSONDocument(bsonBytes: testCase.canonicalBSON)
        #expect(ExtendedJSON.string(document, relaxed: false, pretty: false) == ExtendedJSON.canonicalString(document))
        #expect(try ExtendedJSON.parseStoredDocument(ExtendedJSON.string(document, relaxed: false, pretty: true)) == document)
    }
}
