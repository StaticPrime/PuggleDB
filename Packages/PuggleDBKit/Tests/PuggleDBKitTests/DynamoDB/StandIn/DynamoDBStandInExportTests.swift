import CryptoKit
@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
@testable import RedshiftStandIn
import Testing

/// Exports to Amazon S3, played by the local DynamoDB stand-in over a small in-memory DynamoDB local: full exports in
/// DynamoDB JSON and Ion written into the run's S3 store in the export output page's layout, at the time asked for,
/// DescribeExport and ListExports, and the failures and refusals the pages list.
@Suite("DynamoDB stand-in exports", .serialized, .timeLimit(.minutes(1)))
struct DynamoDBStandInExportTests {
    typealias Support = DynamoDBStandInProtectionTestSupport
    static let bucket = RedshiftStandInS3Store.testBucket
    static let music = "arn:aws:dynamodb:us-east-1:123456789012:table/Music"

    /// Turns point-in-time recovery on for `table`.
    static func recover(_ standIn: DynamoDBStandIn, _ table: String = "Music") async throws {
        let reply = try await Support.send(standIn, "UpdateContinuousBackups", ["TableName": .string(table),
                                                                                "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true]])
        precondition(reply.status == 200, reply.text)
    }

    /// The lines of the data files an export's files manifest lists, after checking each file's MD5 and ETag.
    static func dataLines(_ store: RedshiftStandInS3Store, manifest key: String) throws -> [String] {
        let data = try #require(store.object(bucket: bucket, key: key)?.data)
        var lines: [String] = []
        for entry in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let line = try #require(DynamoDBStandInJSON(data: Data(entry.utf8)))
            let file = try #require(store.object(bucket: bucket, key: line["dataFileS3Key"]?.string ?? ""))
            #expect(line["md5Checksum"]?.string == Data(Insecure.MD5.hash(data: file.data)).base64EncodedString())
            #expect("\"" + (line["etag"]?.string ?? "") + "\"" == file.etag)
            let text = String(decoding: try #require(RedshiftStandInGzip.gunzip(file.data)), as: UTF8.self)
            let fileLines = text.split(separator: "\n").map(String.init)
            #expect(fileLines.count == line["itemCount"]?.int)
            lines += fileLines
        }
        return lines
    }

    @Test("A full export is IN_PROGRESS with an ARN in the output page's form and only _started written, then COMPLETED with the data files, the files manifest and the summary manifest and their checksums under <prefix>/AWSDynamoDB/<ExportId>/, every item once in DynamoDB JSON: catches exports a client reads before they're done or whose manifests don't match their files")
    func fullExport() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            let items = try await Support.makeMusic(standIn, count: 3)
            try await Self.recover(standIn)
            let store = standIn.front.objectStore
            let started = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket),
                                                                                       "S3Prefix": "exports/music"])
            #expect(started.status == 200, "\(started.text)")
            let description = started.json["ExportDescription"]
            let arn = try #require(description?["ExportArn"]?.string)
            #expect(arn.wholeMatch(of: /arn:aws:dynamodb:us-east-1:123456789012:table\/Music\/export\/\d{14}-[0-9a-f]{8}/) != nil, "\(arn)")
            let id = String(arn.split(separator: "/").last ?? "")
            #expect(description?["ExportStatus"]?.string == "IN_PROGRESS" && description?["ExportFormat"]?.string == "DYNAMODB_JSON")
            #expect(description?["ExportType"]?.string == "FULL_EXPORT" && description?["ExportTime"]?.double == clock.now.timeIntervalSince1970)
            #expect(description?["ClientToken"]?.string?.isEmpty == false && description?["TableId"]?.string?.count == 36)
            #expect(description?["ItemCount"] == nil && description?["ExportManifest"] == nil && description?["EndTime"] == nil)
            let base = "exports/music/AWSDynamoDB/\(id)/"
            #expect(store.keys(bucket: Self.bucket, prefix: "exports/") == [base + "_started"])
            clock.advance(2)
            let done = try await Support.send(standIn, "DescribeExport", ["ExportArn": .string(arn)])
            let completed = done.json["ExportDescription"]
            #expect(completed?["ExportStatus"]?.string == "COMPLETED" && completed?["ItemCount"]?.int == 3)
            #expect(completed?["BilledSizeBytes"]?.int == items.reduce(0) { $0 + DynamoDBStandInItemSize.size(ofItem: $1) })
            #expect(completed?["ExportManifest"]?.string == base + "manifest-summary.json" && completed?["EndTime"]?.double == clock.now.timeIntervalSince1970)
            let keys = store.keys(bucket: Self.bucket, prefix: base)
            #expect(Set(keys.filter { !$0.contains("/data/") }) == Set(["_started", "manifest-files.json", "manifest-files.checksum", "manifest-summary.json",
                                                                        "manifest-summary.checksum", "manifest-summary.md5"].map { base + $0 }))
            let dataKeys = keys.filter { $0.contains("/data/") }
            #expect(dataKeys.count == 1 && dataKeys.allSatisfy { $0.wholeMatch(of: /.*\/data\/[a-z0-9]{26}\.json\.gz/) != nil }, "\(dataKeys)")
            let summaryData = try #require(store.object(bucket: Self.bucket, key: base + "manifest-summary.json")?.data)
            let summary = try #require(DynamoDBStandInJSON(data: summaryData))
            #expect(summary["version"]?.string == "2020-06-30" && summary["exportArn"]?.string == arn && summary["itemCount"]?.int == 3)
            #expect(summary["outputFormat"]?.string == "DYNAMODB_JSON" && summary["s3Prefix"]?.string == "exports/music" && summary["exportType"] == nil)
            #expect(summary["exportTime"]?.string?.wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z/) != nil)
            #expect(store.object(bucket: Self.bucket, key: base + "manifest-summary.md5")?.data
                == Data(Data(Insecure.MD5.hash(data: summaryData)).base64EncodedString().utf8))
            #expect(store.object(bucket: Self.bucket, key: base + "manifest-summary.checksum")?.data
                == Data(Insecure.MD5.hash(data: summaryData).map { String(format: "%02x", $0) }.joined().utf8))
            let lines = try Self.dataLines(store, manifest: try #require(summary["manifestFilesS3Key"]?.string))
            let exported = Set(lines.compactMap { DynamoDBStandInJSON(data: Data($0.utf8))?["Item"] })
            #expect(exported == Set(items) && lines.count == 3)
        }
    }

    @Test("An Ion export writes $ion_1_0 {Item:{…}} lines with strings, decimals, blobs and annotated sets as the output page shows, and the Ion writer quotes names that aren't identifiers and turns exponents into d: catches Ion a reader takes numbers in as floats")
    func ionExport() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 1)
            try await Self.recover(standIn)
            let started = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket),
                                                                                       "ExportFormat": "ION"])
            let arn = try #require(started.json["ExportDescription"]?["ExportArn"]?.string)
            clock.advance(2)
            let done = try await Support.send(standIn, "DescribeExport", ["ExportArn": .string(arn)])
            let manifest = try #require(done.json["ExportDescription"]?["ExportManifest"]?.string)
            #expect(!manifest.hasPrefix("/") && manifest.hasPrefix("AWSDynamoDB/"))
            let store = standIn.front.objectStore
            let summary = try #require(DynamoDBStandInJSON(data: store.object(bucket: Self.bucket, key: manifest)?.data ?? Data()))
            #expect(summary["outputFormat"]?.string == "ION")
            let lines = try Self.dataLines(store, manifest: try #require(summary["manifestFilesS3Key"]?.string))
            #expect(lines == [#"$ion_1_0 {Item:{Artist:"Artist 0",Cover:{{AAEC}},Genre:"Jazz",Plays:12345678901234567890123456789012345678.,"#
                + #"SongTitle:"Song 0",Tags:$dynamodb_SS::["a","b"],Year:1960.}}"#])
            #expect(store.keys(bucket: Self.bucket).contains { $0.hasSuffix(".ion.gz") })
        }
        #expect(DynamoDBStandInExportFormats.decimal("6E2") == "6d2" && DynamoDBStandInExportFormats.decimal("-0.25") == "-0.25")
        #expect(DynamoDBStandInExportFormats.symbol("my attr") == "'my attr'" && DynamoDBStandInExportFormats.symbol("null") == "'null'")
        #expect(DynamoDBStandInExportFormats.ion(value: ["NS": ["1", "2.5"]]) == "$dynamodb_NS::[1.,2.5]")
        #expect(DynamoDBStandInExportFormats.ion(value: ["L": [["BOOL": true], ["NULL": true], ["M": ["a": ["S": "x\ny\"z"]]]]]) == #"[true,null,{a:"x\ny\"z"}]"#)
        #expect(DynamoDBStandInExportFormats.ion(value: ["BS": ["AAEC"]]) == "$dynamodb_BS::[{{AAEC}}]")
    }

    @Test("An export at an ExportTime gets the table as it was then, and one before the point-in-time window or in the future is refused with InvalidExportTimeException: catches exports that read the table as it is now")
    func exportTime() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 1)
            let start = clock.now.timeIntervalSince1970
            try await Self.recover(standIn)
            clock.advance(10)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": ["Artist": ["S": "Later"], "SongTitle": ["S": "A"]]])
            clock.advance(10)
            let early = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket),
                                                                                     "ExportTime": .number(String(start + 5))])
            let late = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket)])
            #expect(early.json["ExportDescription"]?["ExportTime"]?.double == start + 5)
            await standIn.settle()
            let store = standIn.front.objectStore
            for (reply, count) in [(early, 1), (late, 2)] {
                let arn = try #require(reply.json["ExportDescription"]?["ExportArn"]?.string)
                let described = try await Support.send(standIn, "DescribeExport", ["ExportArn": .string(arn)])
                #expect(described.json["ExportDescription"]?["ItemCount"]?.int == count)
                let manifest = try #require(described.json["ExportDescription"]?["ExportManifest"]?.string)
                let summary = try #require(DynamoDBStandInJSON(data: store.object(bucket: Self.bucket, key: manifest)?.data ?? Data()))
                #expect(try Self.dataLines(store, manifest: summary["manifestFilesS3Key"]?.string ?? "").count == count)
            }
            for time in [start - 1, clock.now.timeIntervalSince1970 + 60] {
                let outside = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket),
                                                                                           "ExportTime": .number(String(time))])
                #expect(outside.code == "InvalidExportTimeException" && outside.message == "The specified ExportTime is outside of the point in time recovery window")
            }
        }
    }

    @Test("An export to a missing bucket or the private one is IN_PROGRESS, then FAILED with its FailureCode and nothing written; a table without point-in-time recovery, a table name for TableArn, another account's table, a bad format and an unknown export are refused; a repeated ClientToken answers the same export, or ExportConflictException for other parameters: catches exports that claim success with nowhere to write")
    func failures() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 1)
            let off = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket)])
            #expect(off.code == "PointInTimeRecoveryUnavailableException" && off.message == "Point in time recovery is not enabled for table 'Music'")
            try await Self.recover(standIn)
            let store = standIn.front.objectStore
            for (bucket, code) in [("no-such-bucket", "S3NoSuchBucket"), (RedshiftStandInS3Store.privateBucket, "S3AccessDenied")] {
                let started = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(bucket)])
                #expect(started.json["ExportDescription"]?["ExportStatus"]?.string == "IN_PROGRESS")
                let arn = try #require(started.json["ExportDescription"]?["ExportArn"]?.string)
                clock.advance(2)
                let failed = try await Support.send(standIn, "DescribeExport", ["ExportArn": .string(arn)])
                let description = failed.json["ExportDescription"]
                #expect(description?["ExportStatus"]?.string == "FAILED" && description?["FailureCode"]?.string == code, "\(bucket)")
                #expect(description?["FailureMessage"]?.string?.isEmpty == false && description?["ExportManifest"] == nil)
            }
            #expect(store.keys(bucket: RedshiftStandInS3Store.privateBucket).isEmpty)
            let name = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": "Music", "S3Bucket": .string(Self.bucket)])
            #expect(name.code == "ValidationException" && name.message == "TableArn must be a DynamoDB table's ARN: Music")
            let otherAccount = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": "arn:aws:dynamodb:us-east-1:210987654321:table/Music",
                                                                                            "S3Bucket": .string(Self.bucket)])
            #expect(otherAccount.message == "This action is only supported by accounts that match the resource owner's account")
            let format = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket),
                                                                                      "ExportFormat": "CSV"])
            #expect(format.type == "com.amazon.coral.validate#ValidationException")
            #expect(format.message?.hasSuffix("Member must satisfy enum value set: [DYNAMODB_JSON, ION]") == true)
            let missingTable = try await Support.send(standIn, "ExportTableToPointInTime", [
                "TableArn": "arn:aws:dynamodb:us-east-1:123456789012:table/Nope", "S3Bucket": .string(Self.bucket)])
            #expect(missingTable.code == "TableNotFoundException")
            let first = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket),
                                                                                     "ClientToken": "token-1"])
            let again = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket),
                                                                                     "ClientToken": "token-1"])
            #expect(first.json["ExportDescription"]?["ExportArn"] == again.json["ExportDescription"]?["ExportArn"])
            #expect(again.json["ExportDescription"]?["ClientToken"]?.string == "token-1")
            let conflict = try await Support.send(standIn, "ExportTableToPointInTime", ["TableArn": .string(Self.music), "S3Bucket": .string(Self.bucket),
                                                                                        "ClientToken": "token-1", "S3Prefix": "elsewhere"])
            #expect(conflict.code == "ExportConflictException")
            let unknown = try await Support.send(standIn, "DescribeExport", ["ExportArn": .string(Self.music + "/export/01765100000000-00000000")])
            #expect(unknown.code == "ExportNotFoundException")
        }
    }

    @Test("ListExports lists the region's exports in reverse order of their ARNs, of one table when asked, paged by MaxResults and NextToken, and a settle completes every export and writes its files: catches lists that lose an export between pages")
    func listing() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 1)
            try await Support.makeMusic(standIn, name: "Other", count: 1)
            try await Self.recover(standIn)
            try await Self.recover(standIn, "Other")
            var arns: [String] = []
            for table in ["Music", "Other", "Music"] {
                let reply = try await Support.send(standIn, "ExportTableToPointInTime", [
                    "TableArn": .string("arn:aws:dynamodb:us-east-1:123456789012:table/" + table), "S3Bucket": .string(Self.bucket)])
                arns.append(try #require(reply.json["ExportDescription"]?["ExportArn"]?.string))
                clock.advance(0.5)
            }
            let all = try await Support.send(standIn, "ListExports")
            let summaries = all.json["ExportSummaries"]?.array ?? []
            #expect(summaries.compactMap { $0["ExportArn"]?.string } == arns.sorted(by: >))
            #expect(summaries.allSatisfy { $0["ExportStatus"]?.string == "IN_PROGRESS" && $0["ExportType"]?.string == "FULL_EXPORT" })
            let music = try await Support.send(standIn, "ListExports", ["TableArn": .string(Self.music)])
            #expect(music.json["ExportSummaries"]?.array?.count == 2)
            let first = try await Support.send(standIn, "ListExports", ["MaxResults": 2])
            let token = try #require(first.json["NextToken"])
            let rest = try await Support.send(standIn, "ListExports", ["MaxResults": 2, "NextToken": token])
            #expect((first.json["ExportSummaries"]?.array ?? []) + (rest.json["ExportSummaries"]?.array ?? []) == summaries)
            #expect(rest.json["NextToken"] == nil)
            let tooMany = try await Support.send(standIn, "ListExports", ["MaxResults": 26])
            #expect(tooMany.type == "com.amazon.coral.validate#ValidationException")
            let otherRegion = try await Support.send(standIn, "ListExports", region: "eu-west-1")
            #expect(otherRegion.json["ExportSummaries"]?.array?.isEmpty == true)
            await standIn.settle()
            let settled = try await Support.send(standIn, "ListExports")
            #expect(settled.json["ExportSummaries"]?.array?.allSatisfy { $0["ExportStatus"]?.string == "COMPLETED" } == true)
            #expect(standIn.front.objectStore.keys(bucket: Self.bucket).filter { $0.hasSuffix("manifest-summary.json") }.count == 3)
            let events = standIn.events.recorded.filter { $0.name == "protection" && $0.text("kind") == "export" }
            #expect(events.filter { $0.text("status") == "COMPLETED" }.count == 3)
        }
    }
}
