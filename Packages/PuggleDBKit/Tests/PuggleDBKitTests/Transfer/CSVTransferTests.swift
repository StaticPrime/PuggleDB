import Foundation
import Testing
@testable import PuggleDBKit

/// CSV read for imports and written by exports: records, delimiters, columns and their types, and cells.
@Suite("CSV import and export")
struct CSVTransferTests {
    private func records(_ text: String, delimiter: String = ",", qualifier: String = "\"", chunkSize: Int = 2) throws -> [CSVRecord] {
        var reader = CSVRecordReader(TextChunkSource(MemoryChunkSource(Array(text.utf8), chunkSize: chunkSize)), delimiter: delimiter, qualifier: qualifier)
        var records: [CSVRecord] = []
        while let record = try reader.next() { records.append(record) }
        return records
    }

    private func analyze(_ text: String, _ options: CSVImportOptions = CSVImportOptions(), limit: Int = 1000) throws -> CSVAnalysis {
        try CSVAnalyzer.analyze(.text(text), options: options, limit: limit, chunkSize: 3)
    }

    // MARK: Reading

    @Test("Quoted cells keep delimiters, doubled quotes and line breaks; CRLF, LF and CR all end a row: catches a quoted line break splitting a row")
    func quoting() throws {
        let text = "a,\"b,1\",\"say \"\"hi\"\"\"\r\n\"two\nlines\",,x\r\"end\"\"\",\"\",\n"
        for chunkSize in [1, 2, 5, 1024] {
            let rows = try records(text, chunkSize: chunkSize)
            #expect(rows.map(\.cells) == [["a", "b,1", "say \"hi\""], ["two\nlines", "", "x"], ["end\"", "", ""]], "chunk size \(chunkSize)")
            #expect(rows.map(\.row) == [1, 2, 3])
        }
    }

    @Test("Delimiters and qualifiers may be any text, and a quote inside an unquoted cell is kept as it is")
    func otherDelimiters() throws {
        #expect(try records("a||'b||c'||d\n", delimiter: "||", qualifier: "'").map(\.cells) == [["a", "b||c", "d"]])
        #expect(try records("5\" screen,ok\n").map(\.cells) == [["5\" screen", "ok"]])
        #expect(try records("\"a\"b,c\n").map(\.cells) == [["ab", "c"]])
        #expect(try records("a,\"b\n", qualifier: "").map(\.cells) == [["a", "\"b"]])
    }

    @Test("A quote that never closes is an issue for its row, not a crash: catches the rest of a file read as one cell silently")
    func unclosedQuote() throws {
        let analysis = try analyze("name,note\nAda,\"open\nGrace,fine\n")
        #expect(analysis.documents.isEmpty)
        #expect(analysis.issues.map(\.location) == ["row 2"])
        #expect(analysis.issues.first?.message == "A quoted cell never closes, so this row runs to the end of the text.")
    }

    @Test("The delimiter is found from the first lines: the one that splits them all alike, and tab for a .tsv file",
          arguments: [
              ("a,b,c\n1,2,3\n4,5,6\n", ","),
              ("a;b;c\n1,5;2;3\n4;5,5;6\n", ";"),
              ("a\tb\n1\t2\n", "\t"),
              ("a|b|c\n\"x|y\"|2|3\n", "|"),
              ("name, age; city\nAda, 36; London\n", ","),
              ("single column\nno delimiters\n", ","),
          ])
    func delimiterDetection(text: String, expected: String) throws {
        #expect(try analyze(text).delimiter == expected)
    }

    @Test("A .tsv file is read with tabs whatever its first lines hold")
    func tabSeparatedFiles() throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("people.tsv")
        try Data("a,b\tc\n1,2\t3\n".utf8).write(to: file)
        let analysis = try CSVImport.analyze(.file(file), options: CSVImportOptions())
        #expect(analysis.delimiter == "\t")
        #expect(analysis.columns.map(\.name) == ["a,b", "c"])
    }

    @Test("Headers: duplicate names get _2 and _3, an empty one is field_<index>, and without a header every column is field_<index>")
    func headers() throws {
        let analysis = try analyze("name,name, ,name\n1,2,3,4\n")
        #expect(analysis.columns.map(\.name) == ["name", "name_2", "field_2", "name_3"])
        #expect(analysis.documents == [["name": .int32(1), "name_2": .int32(2), "field_2": .int32(3), "name_3": .int32(4)]])
        let headerless = try analyze("1,2\n3,4,5\n", CSVImportOptions(hasHeader: false))
        #expect(headerless.columns.map(\.name) == ["field_0", "field_1", "field_2"])
        #expect(headerless.documents.last == ["field_0": .int32(3), "field_1": .int32(4), "field_2": .int32(5)])
    }

    @Test("Skipped lines come before the header, and rows count them: catches row numbers that don't match a spreadsheet's")
    func skippedLines() throws {
        let analysis = try analyze("Exported 2024\nby \"Ada\n\nid,price\n1,abc\n", CSVImportOptions(skippedLines: 3, columns: [CSVColumn(index: 1, name: "price", type: .double)]))
        #expect(analysis.columns.map(\.name) == ["id", "price"])
        #expect(analysis.issues == [TransferIssue(location: "row 5", message: "“abc” in price isn’t a Double.")])
    }

    @Test("A row with more cells than the header is an issue; one with fewer has empty cells")
    func cellCounts() throws {
        let analysis = try analyze("a,b\n1,2,3\n4\n")
        #expect(analysis.issues == [TransferIssue(location: "row 2", message: "This row has 3 cells, more than the 2 columns.")])
        #expect(analysis.documents == [["a": .int32(4)]])
    }

    // MARK: Names

    @Test("Dotted names make embedded documents and numbered names arrays; without nesting the dots become underscores: catches tags.0 imported as a field")
    func nesting() throws {
        let text = "_id,address.city,address.zip,tags.0,tags.1,items.0.sku,items.1.sku,gap.0,gap.2\n1,Paris,75001,a,b,X,Y,p,q\n"
        let nested = try analyze(text)
        #expect(nested.documents.first == [
            "_id": .int32(1),
            "address": .document(["city": .string("Paris"), "zip": .int32(75001)]),
            "tags": .array([.string("a"), .string("b")]),
            "items": .array([.document(["sku": .string("X")]), .document(["sku": .string("Y")])]),
            "gap": .document(["0": .string("p"), "2": .string("q")]),
        ])
        let documentsOnly = try analyze(text, CSVImportOptions(makesArrays: false))
        #expect(documentsOnly.documents.first?["tags"] == .document(["0": .string("a"), "1": .string("b")]))
        let flat = try analyze("a.b,a_b\n1,2\n", CSVImportOptions(nestsDottedNames: false))
        #expect(flat.documents.first == ["a_b": .int32(1), "a_b_2": .int32(2)])
    }

    @Test("An array keeps its places when a cell before its last value is left out; trailing ones shorten it")
    func arrayGaps() throws {
        let analysis = try analyze("tags.0,tags.1,tags.2\na,,c\nx,,\n,,\n")
        #expect(analysis.documents.map { $0["tags"] } == [.array([.string("a"), .null, .string("c")]), .array([.string("x")]), nil])
    }

    @Test("A field that's both a value and a document fails its row, unless one of the two cells is empty: catches a and a.b crashing the import")
    func clashingPaths() throws {
        let analysis = try analyze("a,a.b\n1,2\n3,\n,4\n", CSVImportOptions(emptyCells: .null))
        #expect(analysis.issues == [TransferIssue(location: "row 2", message: "a and a.b both have a value, but a can’t be both a value and a document.")])
        #expect(analysis.documents == [["a": .int32(3)], ["a": .document(["b": .int32(4)])]])
    }

    // MARK: Cells

    @Test("Empty cells are left out, null or an empty string; trimming comes first",
          arguments: [
              (CSVImportOptions.EmptyCells.omit, ["a": .string("x")] as BSONDocument),
              (.null, ["a": .string("x"), "b": .null] as BSONDocument),
              (.emptyString, ["a": .string("x"), "b": .string("")] as BSONDocument),
          ])
    func emptyCells(mode: CSVImportOptions.EmptyCells, expected: BSONDocument) throws {
        let analysis = try analyze("a,b\n x ,  \n", CSVImportOptions(emptyCells: mode, trimming: .both))
        #expect(analysis.documents == [expected])
    }

    @Test("Trimming takes spaces from the start, the end or both", arguments: [
        (CSVImportOptions.Trimming.none, " x "), (.leading, "x "), (.trailing, " x"), (.both, "x"),
    ])
    func trimming(trimming: CSVImportOptions.Trimming, expected: String) throws {
        #expect(try analyze("a\n x \n", CSVImportOptions(trimming: trimming)).documents.first?["a"] == .string(expected))
    }

    @Test("A column's type is the narrowest every cell reads as without losing anything: catches 007 and big integers losing digits",
          arguments: [
              (["1", "-2", "2147483647"], CSVValueType.int32),
              (["1", "2147483648"], .int64),
              (["1", "2.5", "-0.125"], .double),
              (["0.1", "100.0"], .double),
              (["007", "8"], .string),
              (["1", "99999999999999999999"], .string),
              (["0.10000000000000001"], .string),
              (["1e5"], .string),
              (["TRUE", "false", "False"], .bool),
              (["yes", "no"], .string),
              (["1", "0"], .int32),
              (["66f1c0a2e4b0c9a1d2f3e4a5", "66F1C0A2E4B0C9A1D2F3E4A6"], .objectId),
              (["66f1c0a2e4b0c9a1d2f3e4a5", "nope"], .string),
              (["2024-03-01", "2024-03-01T14:05:09.123Z", "2024-03-01 14:05:00+01:00"], .date(.iso8601)),
              (["03/01/2024", "12/31/2024 2:05 PM"], .date(.monthDayYear)),
              (["31/01/2024", "01.02.2024"], .date(.dayMonthYear)),
              (["2024/03/01", "2024.3.1 14:05"], .date(.yearMonthDay)),
              (["2024-03-01T12:00:00.1234Z"], .string),
              (["2024-02-30"], .string),
              (["{\"a\": 1}"], .string),
              (["", ""], .string),
          ])
    func typeDetection(cells: [String], expected: CSVValueType) throws {
        let text = "value\n" + cells.map { $0.contains(",") ? "\"\($0)\"" : $0 }.joined(separator: "\n") + "\n"
        #expect(try analyze(text).columns.first?.type == expected)
    }

    @Test("Dates read in each format, in UTC unless they carry an offset, with times in 24 or 12 hours",
          arguments: [
              ("2024-03-01", CSVDateFormat.iso8601, "2024-03-01T00:00:00.000Z"),
              ("2024-03-01T14:05:09.5+01:30", .iso8601, "2024-03-01T12:35:09.500Z"),
              ("03/01/2024 2:05 PM", .monthDayYear, "2024-03-01T14:05:00.000Z"),
              ("3-1-2024 12:00 am", .monthDayYear, "2024-03-01T00:00:00.000Z"),
              ("01.03.2024 23:59:59", .dayMonthYear, "2024-03-01T23:59:59.000Z"),
              ("2024/3/1 07:00 Z", .yearMonthDay, "2024-03-01T07:00:00.000Z"),
          ])
    func dates(text: String, format: CSVDateFormat, expected: String) {
        #expect(CSVCells.value(text, as: .date(format)) == .date(BSONDate(iso8601: expected)!))
    }

    @Test("Columns the person set keep their name, type and inclusion; new columns are found: catches a chosen type overwritten by detection")
    func chosenColumns() throws {
        let options = CSVImportOptions(columns: [CSVColumn(index: 0, name: "code", type: .string), CSVColumn(index: 2, name: "skip", type: .int32, isIncluded: false)])
        let analysis = try analyze("id,price,secret\n007,9.5,x\n", options)
        #expect(analysis.columns == [
            CSVColumn(index: 0, name: "code", type: .string), CSVColumn(index: 1, name: "price", type: .double),
            CSVColumn(index: 2, name: "skip", type: .int32, isIncluded: false),
        ])
        #expect(analysis.documents == [["code": .string("007"), "price": .double(9.5)]])
    }

    @Test("A cell that doesn't read as its chosen type fails the row, saying which cell and type", arguments: [
        (CSVValueType.int32, "abc", "“abc” in v isn’t an Int32."),
        (.int64, "1.5", "“1.5” in v isn’t an Int64."),
        (.decimal, "1.2.3", "“1.2.3” in v isn’t a Decimal128."),
        (.bool, "maybe", "“maybe” in v isn’t a Boolean."),
        (.objectId, "123", "“123” in v isn’t an ObjectId."),
        (.date(.monthDayYear), "31/01/2024", "“31/01/2024” in v isn’t a date (MM/DD/YYYY)."),
        (.json, "{a:", "“{a:” in v isn’t JSON or shell syntax."),
        (.int32, "007", "“007” in v isn’t an Int32."),
        (.double, "007.5", "“007.5” in v isn’t a Double."),
        (.double, "0.10000000000000001", "“0.10000000000000001” in v has more digits than a Double holds. Choose Decimal128 to keep them all."),
    ])
    func conversionFailures(type: CSVValueType, cell: String, message: String) throws {
        let analysis = try analyze("v\n\(cell)\n", CSVImportOptions(columns: [CSVColumn(index: 0, name: "v", type: type)]))
        #expect(analysis.issues == [TransferIssue(location: "row 2", message: message)])
    }

    @Test("Chosen types read leniently: padded numbers, +7 and 7.0, yes/no and 1/0, and JSON or shell syntax", arguments: [
        (CSVValueType.int32, " +7 ", BSONValue.int32(7)),
        (.int64, "7.0", .int64(7)),
        (.double, "1e3", .double(1000)),
        (.double, "NaN", .double(.nan)),
        (.decimal, "1.10", .decimal128(Decimal128("1.10")!)),
        (.bool, "Yes", .bool(true)),
        (.bool, "0", .bool(false)),
        (.objectId, "66F1C0A2E4B0C9A1D2F3E4A5", .objectId(TransferTest.objectId)),
        (.json, "{\"a\": [1, {\"$oid\": \"66f1c0a2e4b0c9a1d2f3e4a5\"}]}", .document(["a": .array([.int32(1), .objectId(TransferTest.objectId)])])),
        (.json, "{ a: NumberLong(5) }", .document(["a": .int64(5)])),
        (.json, "[1, 2]", .array([.int32(1), .int32(2)])),
    ])
    func lenientConversions(type: CSVValueType, cell: String, expected: BSONValue) {
        #expect(CSVCells.value(cell, as: type) == expected)
    }

    @Test("A name of thousands of dotted parts, or a number of a million zeros, reads without crashing or stalling: catches a header that brings the app down",
          .timeLimit(.minutes(1)))
    func hostileCells() throws {
        let deep = Array(repeating: "a", count: 5_000).joined(separator: ".")
        let analysis = try analyze(deep + ",n\nx,0." + String(repeating: "0", count: 1_000_000) + "1\n")
        let document = try #require(analysis.documents.first)
        _ = try document.bsonBytes(maxLevels: BSONNesting.maxLevels)
        // No Double holds 10^-1,000,001, so it stays text.
        #expect(analysis.columns.last?.type == .string)
    }

    // MARK: Writing

    @Test("Each type's cell: text as it is, digits, ISO dates, hex, UUID strings, base64, JSON for documents and shell syntax for the rest",
          arguments: [
              (BSONValue.string("plain"), "plain"),
              (.int32(-5), "-5"),
              (.int64(9_000_000_000), "9000000000"),
              (.double(2.5), "2.5"),
              (.double(3), "3.0"),
              (.decimal128(Decimal128("9.990")!), "9.990"),
              (.bool(false), "false"),
              (.date(BSONDate(millisecondsSinceEpoch: 1_709_294_400_123)), "2024-03-01T12:00:00.123Z"),
              (.date(BSONDate(millisecondsSinceEpoch: 253_402_300_800_000)), "new Date(253402300800000)"),
              (.objectId(TransferTest.objectId), "66f1c0a2e4b0c9a1d2f3e4a5"),
              (.binary(BSONBinary(uuid: UUID(uuidString: "73FFD264-44B3-4C69-90E8-E7D1DFC035D4")!)), "73ffd264-44b3-4c69-90e8-e7d1dfc035d4"),
              (.binary(BSONBinary(subtype: 0, data: Data([1, 2, 3]))), "AQID"),
              (.document(["a": .int64(1), "at": .date(BSONDate(millisecondsSinceEpoch: 0))]), #"{"a":1,"at":{"$date":"1970-01-01T00:00:00.000Z"}}"#),
              (.array([.int32(1), .string("x")]), #"[1,"x"]"#),
              (.regex(BSONRegex(pattern: "^a", options: "i")), "/^a/i"),
              (.timestamp(BSONTimestamp(seconds: 1, increment: 2)), "Timestamp({ t: 1, i: 2 })"),
              (.minKey, "MinKey()"),
          ])
    func cells(value: BSONValue, expected: String) {
        #expect(CSVRowWriter.cell(value, nullStyle: .empty) == expected)
    }

    @Test("Null and missing fields follow the null style")
    func nullCells() {
        #expect(CSVRowWriter.cell(nil, nullStyle: .empty) == "")
        #expect(CSVRowWriter.cell(.null, nullStyle: .text) == "null")
        #expect(CSVRowWriter.cell(nil, nullStyle: .text) == "null")
    }

    @Test("Cells holding the delimiter, a quote, a line break or edge spaces are quoted with quotes doubled: catches a comma splitting a cell")
    func quotingOnExport() {
        let document: BSONDocument = ["a": .string("x,y"), "b": .string("say \"hi\""), "c": .string("two\nlines"), "d": .string(" pad"), "e": .string("plain"), "f": .string("cr\r")]
        let options = CSVExportOptions(fields: ["a", "b", "c", "d", "e", "f"], lineEnding: .crlf)
        let text = ExportPreview.text(for: [document], format: .csv(options))
        #expect(text == "a,b,c,d,e,f\r\n\"x,y\",\"say \"\"hi\"\"\",\"two\nlines\",\" pad\",plain,\"cr\r\"\r\n")
        let semicolons = ExportPreview.text(for: [document], format: .csv(CSVExportOptions(fields: ["a", "e"], delimiter: ";", includesHeader: false)))
        #expect(semicolons == "x,y;plain\n")
    }

    @Test("Columns reach into embedded documents and array items, and a dotted field name; without fields they come from the documents")
    func exportColumns() {
        let documents: [BSONDocument] = [
            ["_id": .int32(1), "address": .document(["city": .string("Paris")]), "tags": .array([.string("a"), .string("b")]), "dot.ted": .bool(true)],
            ["_id": .int32(2), "extra": .null],
        ]
        let chosen = ExportPreview.text(for: documents, format: .csv(CSVExportOptions(fields: ["_id", "address.city", "tags.1", "dot.ted", "missing"], nullStyle: .text)))
        #expect(chosen == "_id,address.city,tags.1,dot.ted,missing\n1,Paris,b,true,null\n2,null,null,null,null\n")
        #expect(ExportPreview.text(for: [], format: .csv(CSVExportOptions())) == "")
        let scanned = ExportPreview.text(for: documents, format: .csv(CSVExportOptions()))
        #expect(scanned == "_id,address.city,tags,dot.ted,extra\n1,Paris,\"[\"\"a\"\",\"\"b\"\"]\",true,\n2,,,,\n")
    }

    @Test("A CSV export reads back through the importer as the values it wrote, types found again")
    func csvRoundTrip() throws {
        let documents: [BSONDocument] = [
            ["_id": .objectId(TransferTest.objectId), "name": .string("Ada, \"Countess\""), "age": .int32(36), "score": .double(9.5),
             "joined": .date(BSONDate(millisecondsSinceEpoch: 1_709_294_400_123)), "active": .bool(true), "address": .document(["city": .string("London")])],
        ]
        let text = ExportPreview.text(for: documents, format: .csv(CSVExportOptions()))
        let analysis = try analyze(text)
        #expect(analysis.issues.isEmpty)
        #expect(analysis.documents == documents)
    }
}

/// Field paths for CSV columns and index fields.
@Suite("Field scan")
struct FieldScanTests {
    @Test("Paths come in the order first seen, nested ones as a.b, arrays as one field or, expanded, by item: catches columns sorted or lost")
    func paths() {
        let documents: [BSONDocument] = [
            ["_id": .int32(1), "b": .document(["x": .int32(1), "y": .document(["z": .int32(2)])]), "tags": .array([.string("a"), .document(["k": .int32(1)])])],
            ["a": .int32(1), "b": .document(["w": .int32(1)]), "tags": .array([.string("a"), .string("b"), .string("c")]), "empty": .document([:]), "none": .array([])],
        ]
        #expect(FieldScan.paths(in: documents) == ["_id", "b.x", "b.y.z", "tags", "a", "b.w", "empty", "none"])
        #expect(FieldScan.paths(in: documents, expandingArrays: true) == ["_id", "b.x", "b.y.z", "tags.0", "tags.1", "a", "b.w", "tags.2", "empty", "none"])
    }

    @Test("A scan reads the first documents of a source, a query's or every collection's: catches a scan that reads the whole collection")
    func scans() async throws {
        let documents: [BSONDocument] = (1...5).map { ["_id": .int32(Int32($0)), "f\($0)": .bool(true)] }
        let server = TransferTest.server("shop", [SampleCollection(name: "a", documents: documents), SampleCollection(name: "b", documents: [["_id": .int32(1), "other": .null]])])
        let session = try await TransferTest.session(server)
        let a = CollectionNamespace(database: "shop", collection: "a")
        #expect(try await FieldScan.scan(.collection(a), session: session, limit: 2) == ["_id", "f1", "f2"])
        #expect(try await FieldScan.scan(.collection(a), session: session, limit: nil).count == 6)
        #expect(try await FieldScan.scan(.query(a, QuerySpec(filter: ["_id": .document(["$gt": .int32(3)])])), session: session) == ["_id", "f4", "f5"])
        #expect(try await FieldScan.scan(.aggregation(a, pipeline: [["$match": .document(["_id": .int32(5)])]], options: AggregateOptions()), session: session) == ["_id", "f5"])
        #expect(try await FieldScan.scan(.collections([a, CollectionNamespace(database: "shop", collection: "b")]), session: session, limit: 1) == ["_id", "f1", "other"])
        #expect(try await FieldScan.scan(.documents(documents, name: "x"), session: session, limit: 1) == ["_id", "f1"])
        await #expect(throws: TransferError.self) {
            _ = try await FieldScan.scan(.aggregation(a, pipeline: [["$out": .string("x")]], options: AggregateOptions()), session: session)
        }
    }
}
