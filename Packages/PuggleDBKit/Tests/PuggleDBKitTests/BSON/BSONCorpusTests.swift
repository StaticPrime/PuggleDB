import Foundation
import Testing
@testable import PuggleDBKit

/// The BSON corpus, run through every codec PuggleDB owns. A failure here
/// means some value would change type or bytes on its way through the app.
@Suite("BSON corpus", .enabled(if: Corpus.isAvailable, "The corpus isn't downloaded: run Tools/fetch-bson-corpus.sh"))
struct BSONCorpusTests {
    @Test("The corpus fixtures load; an empty corpus would make every other test here pass vacuously")
    func corpusLoads() throws {
        let contents = try Corpus.load()
        #expect(contents.valid.count > 300)
        #expect(contents.decodeErrors.count > 50)
        #expect(contents.parseErrors.count > 100)
    }

    @Test("BSON bytes round-trip exactly: catches reader/writer drift, lost types and reordered keys",
          arguments: Corpus.contents.valid)
    func canonicalBSONRoundTrips(_ testCase: Corpus.ValidCase) throws {
        let document = try BSONDocument(bsonBytes: testCase.canonicalBSON)
        #expect(try document.bsonBytes() == testCase.canonicalBSON)
    }

    @Test("BSON → canonical Extended JSON matches the corpus: catches wrong type wrappers in exports",
          arguments: Corpus.contents.valid)
    func canonicalExtendedJSONIsWritten(_ testCase: Corpus.ValidCase) throws {
        let document = try BSONDocument(bsonBytes: testCase.canonicalBSON)
        let written = ExtendedJSON.canonicalString(document)
        #expect(try ExtendedJSONComparison.areEquivalent(written, testCase.canonicalExtJSON), "wrote \(written)")
    }

    @Test("Canonical Extended JSON → BSON matches the corpus: catches imports that change types",
          arguments: Corpus.contents.valid)
    func canonicalExtendedJSONIsRead(_ testCase: Corpus.ValidCase) throws {
        let document = try ExtendedJSON.parseDocument(testCase.canonicalExtJSON)
        #expect(try ExtendedJSONComparison.areEquivalent(ExtendedJSON.canonicalString(document), testCase.canonicalExtJSON))
        if !testCase.lossy {
            #expect(try document.bsonBytes() == testCase.canonicalBSON)
        }
    }

    @Test("The stored-form reader reads back everything the writer writes: catches a saved query losing a type",
          arguments: Corpus.contents.valid.filter { !$0.lossy })
    func storedExtendedJSONRoundTrips(_ testCase: Corpus.ValidCase) throws {
        let document = try BSONDocument(bsonBytes: testCase.canonicalBSON)
        let written = ExtendedJSON.canonicalString(document)
        #expect(try ExtendedJSON.parseStoredDocument(written) == document, "wrote \(written)")
    }

    @Test("Degenerate BSON reads back as canonical: catches unsorted regex options and stale array keys",
          arguments: Corpus.contents.valid.filter { $0.degenerateBSON != nil })
    func degenerateBSONIsCanonicalized(_ testCase: Corpus.ValidCase) throws {
        let degenerate = try #require(testCase.degenerateBSON)
        let document = try BSONDocument(bsonBytes: degenerate)
        #expect(try document.bsonBytes() == testCase.canonicalBSON)
        #expect(try ExtendedJSONComparison.areEquivalent(ExtendedJSON.canonicalString(document), testCase.canonicalExtJSON))
    }

    @Test("Degenerate Extended JSON reads as canonical: catches rejected legacy forms like $regex/$options",
          arguments: Corpus.contents.valid.filter { $0.degenerateExtJSON != nil })
    func degenerateExtendedJSONIsCanonicalized(_ testCase: Corpus.ValidCase) throws {
        let degenerate = try #require(testCase.degenerateExtJSON)
        let document = try ExtendedJSON.parseDocument(degenerate)
        #expect(try ExtendedJSONComparison.areEquivalent(ExtendedJSON.canonicalString(document), testCase.canonicalExtJSON))
        if !testCase.lossy {
            #expect(try document.bsonBytes() == testCase.canonicalBSON)
        }
    }

    @Test("Relaxed Extended JSON parses: catches rejecting what other tools export",
          arguments: Corpus.contents.valid.filter { $0.relaxedExtJSON != nil })
    func relaxedExtendedJSONParses(_ testCase: Corpus.ValidCase) throws {
        let relaxed = try #require(testCase.relaxedExtJSON)
        _ = try ExtendedJSON.parseDocument(relaxed)
    }

    @Test("Shell syntax round-trips every value exactly: catches an Int64 read back as Int32, and the like",
          arguments: Corpus.contents.valid.filter { !$0.lossy })
    func shellSyntaxRoundTrips(_ testCase: Corpus.ValidCase) throws {
        let document = try BSONDocument(bsonBytes: testCase.canonicalBSON)
        let pretty = ShellSyntax.formatPretty(document)
        let reparsed = try ShellSyntax.parseDocument(pretty)
        #expect(reparsed == document, "formatted as \(pretty)")
        for element in document {
            let inline = ShellSyntax.format(element.value)
            #expect(try ShellSyntax.parseValue(inline) == element.value, "\(element.key) formatted as \(inline)")
        }
    }

    @Test("Invalid BSON is rejected: catches reading past a lying length into a sibling's bytes",
          arguments: Corpus.contents.decodeErrors)
    func invalidBSONIsRejected(_ testCase: Corpus.DecodeErrorCase) {
        #expect(throws: BSONDecodingError.self) { try BSONDocument(bsonBytes: testCase.bson) }
    }

    @Test("Invalid Extended JSON and Decimal128 strings are rejected: catches silently wrong imports",
          arguments: Corpus.contents.parseErrors)
    func invalidInputIsRejected(_ testCase: Corpus.ParseErrorCase) throws {
        if testCase.bsonType == "0x13" {
            #expect(throws: Decimal128.ParseError.self) { try Decimal128(parsing: testCase.string) }
        } else {
            // The input must be valid JSON, so the failure is about Extended JSON itself.
            _ = try JSONSerialization.jsonObject(with: Data(testCase.string.utf8))
            #expect(throws: ShellSyntaxError.self) { try ExtendedJSON.parseDocument(testCase.string) }
        }
    }
}
