@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
@testable import RedshiftStandIn
import Testing

/// Incremental exports and imports from Amazon S3, played by the local DynamoDB stand-in over a small in-memory
/// DynamoDB local: what changed in a window as the export output page shows it, imports in every format and
/// compression into a new table, their failures and refusals, and an export imported back.
@Suite("DynamoDB stand-in incremental exports and imports", .serialized, .timeLimit(.minutes(1)))
struct DynamoDBStandInImportTests {
    typealias Support = DynamoDBStandInProtectionTestSupport
    static let bucket = RedshiftStandInS3Store.testBucket
    static let music = "arn:aws:dynamodb:us-east-1:123456789012:table/Music"

    /// `data` as a Zstandard frame of one raw block, as a compressor writes data that doesn't compress.
    static func zstd(_ data: Data) -> Data {
        var frame = Data([0x28, 0xB5, 0x2F, 0xFD])
        if data.count < 256 {
            frame += [0x20, UInt8(data.count)]
        } else {
            let size = data.count - 256
            frame += [0x60, UInt8(size & 0xFF), UInt8(size >> 8)]
        }
        let header = UInt32(data.count) << 3 | 1
        frame += [UInt8(header & 0xFF), UInt8((header >> 8) & 0xFF), UInt8((header >> 16) & 0xFF)]
        return frame + data
    }

    /// `text` compressed as `compression` names.
    static func compressed(_ text: String, _ compression: String) -> Data {
        switch compression {
        case "GZIP": RedshiftStandInGzip.gzip(Data(text.utf8))
        case "ZSTD": zstd(Data(text.utf8))
        default: Data(text.utf8)
        }
    }

    /// The table parameters for an import of Artist and SongTitle keys, with a global index on the number Plays.
    static func parameters(_ name: String) -> DynamoDBStandInJSON {
        ["TableName": .string(name), "BillingMode": "PAY_PER_REQUEST",
         "AttributeDefinitions": [["AttributeName": "Artist", "AttributeType": "S"], ["AttributeName": "SongTitle", "AttributeType": "S"],
                                  ["AttributeName": "Plays", "AttributeType": "N"]],
         "KeySchema": [["AttributeName": "Artist", "KeyType": "HASH"], ["AttributeName": "SongTitle", "KeyType": "RANGE"]],
         "GlobalSecondaryIndexes": [["IndexName": "ByPlays", "KeySchema": [["AttributeName": "Plays", "KeyType": "HASH"]],
                                     "Projection": ["ProjectionType": "ALL"]]]]
    }

    @Test("An incremental export writes one record per item changed in the window, put, changed or deleted, with the images its view asks for and the time it last changed, into the shared data folder, with a 2023-08-01 summary; windows under 15 minutes or over 24 hours and times outside recovery are refused: catches incremental exports that repeat unchanged items or miss deletions")
    func incrementalExport() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 3)
            let start = clock.now.timeIntervalSince1970
            _ = try await Support.send(standIn, "UpdateContinuousBackups", ["TableName": "Music",
                                                                            "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true]])
            clock.advance(100)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": ["Artist": ["S": "New"], "SongTitle": ["S": "A"]]])
            clock.advance(100)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": ["Artist": ["S": "Artist 1"], "SongTitle": ["S": "Song 1"],
                                                                                           "Genre": ["S": "Blues"]]])
            clock.advance(100)
            _ = try await Support.send(standIn, "DeleteItem", ["TableName": "Music", "Key": ["Artist": ["S": "Artist 0"], "SongTitle": ["S": "Song 2"]]])
            clock.advance(10)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": ["Artist": ["S": "Brief"], "SongTitle": ["S": "B"]]])
            clock.advance(10)
            _ = try await Support.send(standIn, "DeleteItem", ["TableName": "Music", "Key": ["Artist": ["S": "Brief"], "SongTitle": ["S": "B"]]])
            clock.advance(680)
            let window: DynamoDBStandInJSON = ["ExportFromTime": .number(String(start)), "ExportToTime": .number(String(start + 1000))]
            let started = try await Support.send(standIn, "ExportTableToPointInTime", [
                "TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket), "S3Prefix": "changes", "ExportType": "INCREMENTAL_EXPORT",
                "IncrementalExportSpecification": window])
            #expect(started.status == 200, "\(started.text)")
            let description = started.json["ExportDescription"]
            #expect(description?["ExportTime"] == nil && description?["ExportType"]?.string == "INCREMENTAL_EXPORT")
            #expect(description?["IncrementalExportSpecification"]?["ExportViewType"]?.string == "NEW_AND_OLD_IMAGES")
            #expect(description?["IncrementalExportSpecification"]?["ExportFromTime"]?.double == start)
            let arn = try #require(description?["ExportArn"]?.string)
            await standIn.settle()
            let done = try await Support.send(standIn, "DescribeExport", ["ExportArn": .string(arn)])
            #expect(done.json["ExportDescription"]?["ItemCount"]?.int == 3)
            let store = standIn.front.objectStore
            let manifest = try #require(done.json["ExportDescription"]?["ExportManifest"]?.string)
            let summary = try #require(DynamoDBStandInJSON(data: store.object(bucket: Self.bucket, key: manifest)?.data ?? Data()))
            #expect(summary["version"]?.string == "2023-08-01" && summary["exportType"]?.string == "INCREMENTAL_EXPORT")
            #expect(summary["outputView"]?.string == "NEW_AND_OLD_IMAGES" && summary["exportTime"] == nil && summary["exportFromTime"]?.string != nil)
            let lines = try DynamoDBStandInExportTests.dataLines(store, manifest: summary["manifestFilesS3Key"]?.string ?? "")
            #expect(store.keys(bucket: Self.bucket, prefix: "changes/AWSDynamoDB/data/").count == 1)
            let records = lines.compactMap { DynamoDBStandInJSON(data: Data($0.utf8)) }
            let byTitle = Dictionary(uniqueKeysWithValues: records.map { ($0["Keys"]?["SongTitle"]?["S"]?.string ?? "", $0) })
            #expect(Set(byTitle.keys) == ["A", "Song 1", "Song 2"])
            #expect(byTitle["A"]?["NewImage"] != nil && byTitle["A"]?["OldImage"] == nil)
            #expect(byTitle["A"]?["Metadata"]?["WriteTimestampMicros"]?["N"]?.string == String(Int64((start + 100) * 1_000_000)))
            #expect(byTitle["Song 1"]?["NewImage"]?["Genre"]?["S"]?.string == "Blues" && byTitle["Song 1"]?["OldImage"]?["Genre"]?["S"]?.string == "Jazz")
            #expect(byTitle["Song 2"]?["NewImage"] == nil && byTitle["Song 2"]?["OldImage"] != nil)
            let ion = try await Support.send(standIn, "ExportTableToPointInTime", [
                "TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket), "S3Prefix": "changes", "ExportType": "INCREMENTAL_EXPORT",
                "ExportFormat": "ION", "IncrementalExportSpecification": ["ExportFromTime": .number(String(start)), "ExportToTime": .number(String(start + 1000)),
                                                                          "ExportViewType": "NEW_IMAGE"]])
            await standIn.settle()
            let ionArn = try #require(ion.json["ExportDescription"]?["ExportArn"]?.string)
            let ionDone = try await Support.send(standIn, "DescribeExport", ["ExportArn": .string(ionArn)])
            let ionSummary = try #require(DynamoDBStandInJSON(data: store.object(bucket: Self.bucket,
                                                                                  key: ionDone.json["ExportDescription"]?["ExportManifest"]?.string ?? "")?.data ?? Data()))
            let ionLines = try DynamoDBStandInExportTests.dataLines(store, manifest: ionSummary["manifestFilesS3Key"]?.string ?? "")
            #expect(ionLines.contains(#"$ion_1_0 {Record:{Keys:{Artist:"Artist 0",SongTitle:"Song 2"},Metadata:{WriteTimestampMicros:"#
                + String(Int64((start + 300) * 1_000_000)) + ".}}}"))
            #expect(ionLines.allSatisfy { !$0.contains("OldImage") } && store.keys(bucket: Self.bucket, prefix: "changes/AWSDynamoDB/data/").count == 2)
            for (from, to) in [(start, start + 899), (start, start + 86_401)] {
                let refused = try await Support.send(standIn, "ExportTableToPointInTime", [
                    "TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket), "ExportType": "INCREMENTAL_EXPORT",
                    "IncrementalExportSpecification": ["ExportFromTime": .number(String(from)), "ExportToTime": .number(String(to))]])
                #expect(refused.code == "ValidationException", "\(to - from)")
            }
            let early = try await Support.send(standIn, "ExportTableToPointInTime", [
                "TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket), "ExportType": "INCREMENTAL_EXPORT",
                "IncrementalExportSpecification": ["ExportFromTime": .number(String(start - 100)), "ExportToTime": .number(String(start + 900))]])
            #expect(early.code == "InvalidExportTimeException")
            let missing = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket),
                                                                                       "ExportType": "INCREMENTAL_EXPORT"])
            #expect(missing.code == "ValidationException")
        }
    }

    @Test("ImportTable reads DynamoDB JSON, Ion and CSV, each GZIP, ZSTD or uncompressed, into a new table that's CREATING while the import is IN_PROGRESS and then COMPLETED with its counts; CSV keys get their defined types, other columns are strings and empty ones are left out: catches imports that mistype keys or drop quoted fields")
    func formats() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            let store = standIn.front.objectStore
            let inputs: [String: String] = [
                "DYNAMODB_JSON": #"{"Item":{"Artist":{"S":"A"},"SongTitle":{"S":"One"},"Plays":{"N":"5"},"Tags":{"SS":["x","y"]}}}"# + "\n"
                    + #"{"Item":{"Artist":{"S":"A"},"SongTitle":{"S":"Two, too"},"Cover":{"B":"AAEC"}}}"# + "\n",
                "ION": "$ion_1_0 {Item:{Artist:\"A\",SongTitle:\"One\",Plays:5.,Tags:$dynamodb_SS::[\"x\",\"y\"]}}\n"
                    + "$ion_1_0 // a comment\n{Artist:'''A''',SongTitle:\"Two, too\",Cover:{{AAEC}}}\n",
                "CSV": "Artist,SongTitle,Plays,Note\nA,One,5,\nA,\"Two, too\",,\"said \"\"hi\"\"\"\n",
            ]
            var number = 0
            for format in ["DYNAMODB_JSON", "ION", "CSV"] {
                for compression in ["GZIP", "ZSTD", "NONE"] {
                    number += 1
                    let name = "Imported\(number)"
                    store.put(Self.compressed(inputs[format] ?? "", compression), bucket: Self.bucket, key: "imports/\(number)/part-1")
                    let started = try await Support.send(standIn, "ImportTable", [
                        "S3BucketSource": ["S3Bucket": .string(Self.bucket), "S3KeyPrefix": .string("imports/\(number)/")],
                        "InputFormat": .string(format), "InputCompressionType": .string(compression), "TableCreationParameters": Self.parameters(name)])
                    #expect(started.status == 200, "\(format) \(compression): \(started.text)")
                    let description = started.json["ImportTableDescription"]
                    let arn = try #require(description?["ImportArn"]?.string)
                    #expect(arn.wholeMatch(of: /arn:aws:dynamodb:us-east-1:123456789012:table\/Imported\d\/import\/\d{14}-[0-9a-f]{8}/) != nil, "\(arn)")
                    #expect(description?["ImportStatus"]?.string == "IN_PROGRESS" && description?["ImportedItemCount"] == nil)
                    #expect(description?["CloudWatchLogGroupArn"]?.string == "arn:aws:logs:us-east-1:123456789012:log-group:/aws-dynamodb/imports:*")
                    let creating = try await Support.send(standIn, "DescribeTable", ["TableName": .string(name)])
                    #expect(creating.json["Table"]?["TableStatus"]?.string == "CREATING", "\(format) \(compression)")
                    let early = try await Support.send(standIn, "Scan", ["TableName": .string(name)])
                    #expect(early.code == "ResourceNotFoundException", "\(format) \(compression): \(early.text)")
                    clock.advance(2)
                    let ready = try await Support.send(standIn, "Scan", ["TableName": .string(name)])
                    #expect(ready.status == 200, "\(format) \(compression): \(ready.text)")
                    let done = try await Support.send(standIn, "DescribeImport", ["ImportArn": .string(arn)])
                    let completed = done.json["ImportTableDescription"]
                    #expect(completed?["ImportStatus"]?.string == "COMPLETED" && completed?["ImportedItemCount"]?.int == 2, "\(format) \(compression)")
                    #expect(completed?["ErrorCount"]?.int == 0 && completed?["ProcessedItemCount"]?.int == 2)
                    #expect(completed?["ProcessedSizeBytes"]?.int == inputs[format]?.utf8.count)
                    let items = local.items(name)
                    let one = items.first { $0["SongTitle"]?["S"]?.string == "One" }
                    let two = items.first { $0["SongTitle"]?["S"]?.string == "Two, too" }
                    #expect(one?["Plays"] == ["N": "5"] && two != nil, "\(format) \(compression): \(items)")
                    if format == "CSV" {
                        #expect(one?["Note"] == nil && two?["Note"] == ["S": "said \"hi\""] && two?["Plays"] == nil)
                    } else {
                        #expect(one?["Tags"] == ["SS": ["x", "y"]] && two?["Cover"] == ["B": "AAEC"], "\(format)")
                    }
                }
            }
            store.put(Data("Artist;SongTitle\n".utf8), bucket: Self.bucket, key: "headers/one")
            store.put(Data("B;Three\n".utf8), bucket: Self.bucket, key: "headers/two")
            let headerList = try await Support.send(standIn, "ImportTable", [
                "S3BucketSource": ["S3Bucket": .string(Self.bucket), "S3KeyPrefix": "headers/two"], "InputFormat": "CSV",
                "InputFormatOptions": ["Csv": ["Delimiter": ";", "HeaderList": ["Artist", "SongTitle"]]], "TableCreationParameters": Self.parameters("Headers")])
            #expect(headerList.status == 200, "\(headerList.text)")
            #expect(local.items("Headers") == [["Artist": ["S": "B"], "SongTitle": ["S": "Three"]]])
        }
    }

    @Test("Items without the table's keys or with a key of the wrong type are left out and the import ends FAILED with ItemValidationError in the guide's words, keeping the rest; a missing bucket, the private bucket and an empty prefix end FAILED with no table; a taken table name, a repeated ClientToken with other parameters, a bad delimiter and an unknown import are refused; ListImports lists newest first and pages: catches imports that hide bad items")
    func failures() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            let store = standIn.front.objectStore
            let lines: [String] = [#"{"Item":{"Artist":{"S":"A"},"SongTitle":{"S":"Good"}}}"#, #"{"Item":{"Artist":{"S":"A"}}}"#,
                                   #"{"Item":{"Artist":{"N":"1"},"SongTitle":{"S":"Typed"}}}"#, "not json"]
            store.put(Data((lines.joined(separator: "\n") + "\n").utf8), bucket: Self.bucket, key: "bad/items.json")
            let started = try await Support.send(standIn, "ImportTable", [
                "S3BucketSource": ["S3Bucket": .string(Self.bucket), "S3KeyPrefix": "bad/"], "InputFormat": "DYNAMODB_JSON",
                "TableCreationParameters": Self.parameters("Partial"), "ClientToken": "import-1"])
            let arn = try #require(started.json["ImportTableDescription"]?["ImportArn"]?.string)
            clock.advance(2)
            let failed = try await Support.send(standIn, "DescribeImport", ["ImportArn": .string(arn)])
            let description = failed.json["ImportTableDescription"]
            #expect(description?["ImportStatus"]?.string == "FAILED" && description?["FailureCode"]?.string == "ItemValidationError")
            #expect(description?["FailureMessage"]?.string == DynamoDBStandInImports.itemValidationMessage)
            #expect(description?["ErrorCount"]?.int == 3 && description?["ImportedItemCount"]?.int == 1 && description?["ProcessedItemCount"]?.int == 4)
            #expect(local.items("Partial").count == 1)
            let errors = standIn.front.protection.withStorage { $0.imports[arn]?.errors ?? [] }
            #expect(errors.first?["errorMessages"]?.array?.first?.string == "One or more parameter values were invalid: Missing the key SongTitle in the item")
            #expect(errors.first?["itemS3Pointer"]?["itemIndex"]?.int == 1)
            for (bucket, prefix, code) in [("no-such-bucket", "x/", "S3NoSuchBucket"), (RedshiftStandInS3Store.privateBucket, "x/", "S3AccessDenied"),
                                           (Self.bucket, "nothing-here/", "S3NoSuchKey")] {
                let reply = try await Support.send(standIn, "ImportTable", [
                    "S3BucketSource": ["S3Bucket": .string(bucket), "S3KeyPrefix": .string(prefix)], "InputFormat": "DYNAMODB_JSON",
                    "TableCreationParameters": Self.parameters("Never")])
                let importArn = try #require(reply.json["ImportTableDescription"]?["ImportArn"]?.string)
                clock.advance(2)
                let described = try await Support.send(standIn, "DescribeImport", ["ImportArn": .string(importArn)])
                #expect(described.json["ImportTableDescription"]?["FailureCode"]?.string == code)
                #expect(!local.hasTable("Never"), "\(code)")
            }
            let taken = try await Support.send(standIn, "ImportTable", [
                "S3BucketSource": ["S3Bucket": .string(Self.bucket), "S3KeyPrefix": "bad/"], "InputFormat": "DYNAMODB_JSON",
                "TableCreationParameters": Self.parameters("Partial")])
            #expect(taken.code == "ResourceInUseException" && taken.message == "Table already exists: Partial")
            let repeated = try await Support.send(standIn, "ImportTable", [
                "S3BucketSource": ["S3Bucket": .string(Self.bucket), "S3KeyPrefix": "bad/"], "InputFormat": "DYNAMODB_JSON",
                "TableCreationParameters": Self.parameters("Partial"), "ClientToken": "import-1"])
            #expect(repeated.json["ImportTableDescription"]?["ImportArn"]?.string == arn)
            let conflict = try await Support.send(standIn, "ImportTable", [
                "S3BucketSource": ["S3Bucket": .string(Self.bucket), "S3KeyPrefix": "other/"], "InputFormat": "DYNAMODB_JSON",
                "TableCreationParameters": Self.parameters("Partial"), "ClientToken": "import-1"])
            #expect(conflict.code == "ImportConflictException")
            let delimiter = try await Support.send(standIn, "ImportTable", [
                "S3BucketSource": ["S3Bucket": .string(Self.bucket)], "InputFormat": "CSV", "InputFormatOptions": ["Csv": ["Delimiter": "#"]],
                "TableCreationParameters": Self.parameters("Csv")])
            #expect(delimiter.type == "com.amazon.coral.validate#ValidationException")
            let unknown = try await Support.send(standIn, "DescribeImport", ["ImportArn": .string(Self.music + "/import/01765100000000-00000000")])
            #expect(unknown.code == "ImportNotFoundException")
            let list = try await Support.send(standIn, "ListImports")
            let summaries = list.json["ImportSummaryList"]?.array ?? []
            #expect(summaries.count == 4 && summaries.first?["ImportStatus"]?.string == "FAILED" && summaries.last?["ImportArn"]?.string == arn)
            let first = try await Support.send(standIn, "ListImports", ["PageSize": 3])
            let token = try #require(first.json["NextToken"]?.string)
            #expect(token.count >= 112 && token.allSatisfy(\.isHexDigit))
            let rest = try await Support.send(standIn, "ListImports", ["PageSize": 3, "NextToken": .string(token)])
            #expect((first.json["ImportSummaryList"]?.array ?? []) + (rest.json["ImportSummaryList"]?.array ?? []) == summaries)
            let partial = try await Support.send(standIn, "ListImports", ["TableArn": "arn:aws:dynamodb:us-east-1:123456789012:table/Partial"])
            #expect(partial.json["ImportSummaryList"]?.array?.count == 1)
        }
    }

    @Test("A full export's data folder imports back into a new table with every item as it was, in DynamoDB JSON and in Ion: catches exports and imports that disagree on the format")
    func roundTrip() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            let items = try await Support.makeMusic(standIn, count: 5)
            _ = try await Support.send(standIn, "UpdateContinuousBackups", ["TableName": "Music",
                                                                            "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true]])
            for format in ["DYNAMODB_JSON", "ION"] {
                let export = try await Support.send(standIn, "ExportTableToPointInTime", [
                    "TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket), "S3Prefix": "round", "ExportFormat": .string(format)])
                let arn = try #require(export.json["ExportDescription"]?["ExportArn"]?.string)
                await standIn.settle()
                let id = String(arn.split(separator: "/").last ?? "")
                let target = "Back" + (format == "ION" ? "Ion" : "Json")
                let imported = try await Support.send(standIn, "ImportTable", [
                    "S3BucketSource": ["S3Bucket": .string(Self.bucket), "S3KeyPrefix": .string("round/AWSDynamoDB/\(id)/data/")],
                    "InputFormat": .string(format), "InputCompressionType": "GZIP",
                    "TableCreationParameters": [
                        "TableName": .string(target), "BillingMode": "PAY_PER_REQUEST",
                        "AttributeDefinitions": [["AttributeName": "Artist", "AttributeType": "S"], ["AttributeName": "SongTitle", "AttributeType": "S"]],
                        "KeySchema": [["AttributeName": "Artist", "KeyType": "HASH"], ["AttributeName": "SongTitle", "KeyType": "RANGE"]]]])
                #expect(imported.status == 200, "\(imported.text)")
                #expect(Set(local.items(target)) == Set(items), "\(format)")
            }
        }
    }

    @Test("The Ion reader takes comments, long and quoted strings, quoted symbols, decimals with d exponents, integers with underscores, clobs, nulls of a type and plain structs, and the CSV reader takes quoted fields across lines, CRLF and blank lines: catches imports that refuse Ion or CSV another tool wrote")
    func readers() throws {
        var reader = DynamoDBStandInIonReader("""
        $ion_1_0 /* block */ {Item:{'odd name':'''long ''' '''string''',n:6d2,i:1_000,f:1.5e3,c:{{"clob"}},z:null.string,l:[true,null,{s:sym}]}}
        {Artist:"x\\ty\\u00e9",ns:$dynamodb_NS::[1.,2.50],bs:$dynamodb_BS::[{{AAEC}}]}
        """)
        let values = try reader.values()
        #expect(values.count == 2)
        let first = try #require(try DynamoDBStandInIonReader.item(values[0]))
        #expect(first["odd name"] == ["S": "long string"] && first["n"] == ["N": "6E2"] && first["i"] == ["N": "1000"] && first["f"] == ["N": "1.5e3"])
        #expect(first["c"] == ["B": .string(Data("clob".utf8).base64EncodedString())] && first["z"] == ["NULL": true])
        #expect(first["l"] == ["L": [["BOOL": true], ["NULL": true], ["M": ["s": ["S": "sym"]]]]])
        let second = try #require(try DynamoDBStandInIonReader.item(values[1]))
        #expect(second["Artist"] == ["S": "x\ty\u{e9}"] && second["ns"] == ["NS": ["1", "2.50"]] && second["bs"] == ["BS": ["AAEC"]])
        #expect(throws: DynamoDBStandInIonReader.Problem.self) {
            var broken = DynamoDBStandInIonReader("{a:\"open")
            _ = try broken.values()
        }
        #expect(DynamoDBStandInCSV.rows("a,\"b\nc\",d\r\n\r\ne,f") == [["a", "b\nc", "d"], ["e", "f"]])
        #expect(DynamoDBStandInCSV.rows("x\ty", delimiter: "\t") == [["x", "y"]])
        #expect(DynamoDBStandInCSV.rows("\"\",z\n") == [["", "z"]])
    }
}
