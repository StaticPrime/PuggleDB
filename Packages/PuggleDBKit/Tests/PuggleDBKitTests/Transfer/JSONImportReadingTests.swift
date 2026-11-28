import Foundation
import Testing
@testable import PuggleDBKit

/// Reading JSON and shell-syntax text a chunk at a time: arrays, JSON Lines, pretty documents one after another, and
/// what goes wrong in them.
@Suite("JSON import reading")
struct JSONImportReadingTests {
    /// Everything the reader finds in `text`, read `chunkSize` bytes at a time.
    private func read(_ text: String, chunkSize: Int = 3) throws -> (documents: [BSONDocument], issues: [TransferIssue], summary: String) {
        try read(bytes: Array(text.utf8), chunkSize: chunkSize)
    }

    private func read(bytes: [UInt8], chunkSize: Int = 3) throws -> (documents: [BSONDocument], issues: [TransferIssue], summary: String) {
        var reader = JSONDocumentReader(TextChunkSource(MemoryChunkSource(bytes, chunkSize: chunkSize)))
        var documents: [BSONDocument] = []
        var issues: [TransferIssue] = []
        while let item = try reader.next() {
            switch item {
            case .document(let document, _): documents.append(document)
            case .failure(let issue): issues.append(issue)
            }
        }
        return (documents, issues, reader.summary)
    }

    private func ids(_ documents: [BSONDocument]) -> [BSONValue?] { documents.map { $0["_id"] } }

    @Test("An array of documents is read item by item, whatever the chunk size: catches an array read whole into memory")
    func arrays() throws {
        let text = #"[ {"_id": 1, "s": "a,]}\"["}, {"_id": 2, "n": [1, {"x": "}"}]}, {"_id": 3} ]"#
        for chunkSize in [1, 2, 3, 7, 1 << 20] {
            let result = try read(text, chunkSize: chunkSize)
            #expect(ids(result.documents) == [.int32(1), .int32(2), .int32(3)], "chunk size \(chunkSize)")
            #expect(result.documents.first?["s"] == .string("a,]}\"["))
            #expect(result.issues.isEmpty)
            #expect(result.summary == "JSON array of Extended JSON")
        }
        #expect(try read("[]").documents.isEmpty)
        #expect(try read("[\n]\n").issues.isEmpty)
    }

    @Test("JSON Lines, pretty documents one after another, and documents with commas between them all read: catches a pretty document cut at its first line")
    func documentsOneAfterAnother() throws {
        let lines = try read("{\"_id\": 1}\n{\"_id\": 2}\r\n{\"_id\": 3}")
        #expect(ids(lines.documents) == [.int32(1), .int32(2), .int32(3)])
        #expect(lines.summary == "JSON Lines")

        let pretty = try read("{\n  \"_id\": 1,\n  \"a\": {\n    \"b\": [\n      1\n    ]\n  }\n}\n{\n  \"_id\": 2\n}\n")
        #expect(ids(pretty.documents) == [.int32(1), .int32(2)])
        #expect(pretty.documents.first?["a"] == .document(["b": .array([.int32(1)])]))
        #expect(pretty.summary == "Extended JSON documents")

        let commas = try read("{\"_id\": 1},\n{\"_id\": 2}, {\"_id\": 3},")
        #expect(ids(commas.documents) == [.int32(1), .int32(2), .int32(3)])
        #expect(commas.issues.isEmpty)
    }

    @Test("Extended JSON and shell syntax mix, each document read as Extended JSON first: catches a legacy $regex pair read as a document")
    func mixedSyntax() throws {
        let text = """
        {"_id": {"$oid": "66f1c0a2e4b0c9a1d2f3e4a5"}, "at": {"$date": "2024-03-01T12:00:00Z"}, "n": {"$numberLong": "5"}}
        { _id: ObjectId("66f1c0a2e4b0c9a1d2f3e4a6"), name: 'Ada', at: ISODate("2024-03-01T12:00:00Z"), re: /a"b/i } // a note
        {"r": {"$regex": "^a", "$options": "i"}, "bin": {"$binary": "AQI=", "$type": "00"}}
        """
        let result = try read(text)
        #expect(result.issues.isEmpty)
        #expect(result.documents.count == 3)
        #expect(result.documents[0]["n"] == .int64(5))
        #expect(result.documents[1]["name"] == .string("Ada"))
        #expect(result.documents[1]["re"] == .regex(BSONRegex(pattern: "a\"b", options: "i")))
        #expect(result.documents[2]["r"] == .regex(BSONRegex(pattern: "^a", options: "i")))
        #expect(result.documents[2]["bin"] == .binary(BSONBinary(subtype: 0, data: Data([1, 2]))))
        #expect(result.summary == "Shell syntax, one document per line")
    }

    @Test("Strings and escapes cut by chunk boundaries read whole: catches a quote after a backslash ending the string")
    func chunkBoundaries() throws {
        let text = #"{"a": "x\\", "b": "\"}{\"", "c": "é🐶", "d": "{[(", "名": "🐶 é"}"# + "\n" + #"{"_id": 2}"#
        for chunkSize in 1...9 {
            let result = try read(text, chunkSize: chunkSize)
            #expect(result.issues.isEmpty, "chunk size \(chunkSize): \(result.issues)")
            #expect(result.documents.first?["a"] == .string("x\\"))
            #expect(result.documents.first?["b"] == .string("\"}{\""))
            #expect(result.documents.first?["c"] == .string("é🐶"))
            #expect(result.documents.first?["名"] == .string("🐶 é"))
            #expect(result.documents.count == 2)
        }
    }

    @Test("A document that doesn't read is an issue at its line and column, and the rest read: catches line numbers off by the lines before")
    func badDocumentsInLines() throws {
        let text = "{\"_id\": 1}\n{\"_id\": 2, \"a\": nope}\n\n{\"_id\": 3}\n42\n{\"_id\": 4, \"s\": \"open}\n{\"_id\": 5}\n"
        let result = try read(text)
        #expect(ids(result.documents) == [.int32(1), .int32(3), .int32(5)])
        #expect(result.issues.map(\.location) == ["line 2", "line 5", "line 6"])
        #expect(result.issues[0].message == "Column 17: string values need quotes, like \"nope\".")
        #expect(result.issues[1].message == "Found “42” where a document should be.")
        #expect(result.issues[2].message.contains("missing its closing quote"))
    }

    @Test("In an array, a document that doesn't read is an issue by its number, with its line: catches a broken item swallowing the next ones")
    func badDocumentsInArrays() throws {
        let text = "[\n  {\"_id\": 1},\n  {\"_id\": 2, \"a\": [1,, 2]},\n  \"text\",\n  {\"_id\": 4}\n]"
        let result = try read(text)
        #expect(ids(result.documents) == [.int32(1), .int32(4)])
        #expect(result.issues.map(\.location) == ["document 2", "document 3"])
        #expect(result.issues[0].message.hasPrefix("Line 3, column 22:"))
        #expect(result.issues[1].message == "Found “\"text\"” where a document should be.")
    }

    @Test("A document that never closes ends where the next one starts at its indentation: catches one missing brace losing the rest of the file")
    func unclosedDocuments() throws {
        let lines = try read("{\"_id\": 1, \"a\": {\"b\": 2}\n{\"_id\": 2}\n{\"_id\": 3}\n")
        #expect(ids(lines.documents) == [.int32(2), .int32(3)])
        #expect(lines.issues.map(\.location) == ["line 1"])

        let pretty = try read("{\n  \"_id\": 1,\n  \"a\": {\n    \"b\": 2\n}\n{\n  \"_id\": 2\n}\n")
        #expect(ids(pretty.documents) == [.int32(2)])
        #expect(pretty.issues.count == 1)

        let array = try read("[\n  {\n    \"_id\": 1,\n    \"x\": [\n  },\n  {\n    \"_id\": 2\n  }\n]")
        #expect(ids(array.documents) == [.int32(2)])
        #expect(array.issues.map(\.location) == ["document 1"])
    }

    @Test("Documents written with line breaks but no indentation read whole: catches a nested document cut out as one of its own")
    func unindentedDocuments() throws {
        let text = "[\n{\n\"_id\": 1,\n\"items\": [\n{\n\"x\": 1\n}\n]\n},\n{\n\"_id\": 2,\n\"d\": {\n\"e\": 1\n}\n}\n]\n"
        let array = try read(text)
        #expect(array.issues.isEmpty, "\(array.issues)")
        #expect(array.documents == [["_id": .int32(1), "items": .array([.document(["x": .int32(1)])])], ["_id": .int32(2), "d": .document(["e": .int32(1)])]])
        let sequence = try read("{\n\"a\": {\n\"b\": 1\n}\n}\n{\n\"a\": 2\n}\n")
        #expect(sequence.issues.isEmpty && sequence.documents.count == 2)
    }

    @Test("Comments and regex literals with braces and quotes don't count as brackets: catches /a{/ opening a document")
    func commentsAndRegexes() throws {
        let text = """
        // exported documents
        /* { not a document } */
        { _id: 1, re: /[/}"]{2}\\//, note: "x" /* } */ }
        { _id: 2 } // { trailing
        """
        let result = try read(text)
        #expect(result.issues.isEmpty, "\(result.issues)")
        #expect(ids(result.documents) == [.int32(1), .int32(2)])
        #expect(result.documents.first?["re"] == .regex(BSONRegex(pattern: "[/}\"]{2}\\/")))
    }

    @Test("A UTF-8 byte-order mark is skipped, and UTF-16 with one is read as text: catches a BOM read as stray text")
    func byteOrderMarks() throws {
        let text = "[{\"name\": \"Zoë 🐶\"}]"
        let utf8 = try read(bytes: [0xEF, 0xBB, 0xBF] + Array(text.utf8), chunkSize: 1)
        #expect(utf8.documents == [["name": .string("Zoë 🐶")]])
        let littleEndian: [UInt8] = [0xFF, 0xFE] + text.utf16.flatMap { unit -> [UInt8] in [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
        let bigEndian: [UInt8] = [0xFE, 0xFF] + text.utf16.flatMap { unit -> [UInt8] in [UInt8(unit >> 8), UInt8(unit & 0xFF)] }
        for bytes in [littleEndian, bigEndian] {
            for chunkSize in [1, 3, 1024] {
                let result = try read(bytes: bytes, chunkSize: chunkSize)
                #expect(result.documents == [["name": .string("Zoë 🐶")]], "chunk size \(chunkSize)")
                #expect(result.issues.isEmpty)
            }
        }
    }

    @Test("Text that isn't UTF-8 is an issue, not a document with replacement characters: catches Latin-1 text changed on import")
    func invalidUTF8() throws {
        let bytes = Array("{\"a\": \"caf".utf8) + [0xE9] + Array("\"}\n{\"a\": 2}".utf8)
        let result = try read(bytes: bytes)
        #expect(result.documents == [["a": .int32(2)]])
        #expect(result.issues == [TransferIssue(location: "line 1", message: "The text isn’t valid UTF-8.")])
    }

    @Test("Pretty shell syntax reads as shell syntax, and empty text as nothing")
    func summaries() throws {
        #expect(try read("{\n  a: 1\n}\n").summary == "Shell syntax")
        #expect(try read("[{ a: 1 }]").summary == "JSON array of shell syntax")
        let empty = try ImportPreview.read(.text("  \n"), format: .json)
        #expect(empty.documents.isEmpty && empty.issues.isEmpty && empty.summary == "No documents")
    }
}
