import CryptoKit
import Foundation
import RedshiftStandIn

/// Exports to Amazon S3: ExportTableToPointInTime, DescribeExport and ListExports, which DynamoDB local lacks.
///
/// An export reads the table's point-in-time snapshot at `ExportTime` and writes it into the run's in-memory S3 store
/// (the one the embedded fake AWS serves) in the export output page's layout: `_started` at once, then, when the export
/// is COMPLETED after the configuration's `exportSeconds`, the data files (GZIP, up to 1,000 items each), the files
/// manifest and the summary manifest with their checksums, under `<S3Prefix>/AWSDynamoDB/<ExportId>/`. A bucket the
/// store doesn't have, or the private bucket, makes the export FAILED instead, with nothing written.
package enum DynamoDBStandInExports {
    /// One file an export writes when it completes.
    package struct File: Sendable {
        package var key: String
        package var data: Data
    }

    /// One export as the stand-in keeps it.
    package struct Export: Sendable {
        package var id: String
        package var arn: String
        package var table: DynamoDBStandInProtection.TableKey
        package var tableID: String
        package var clientToken: String
        /// The request's members that make it this export, for a repeat of its ClientToken.
        package var parameters: DynamoDBStandInJSON
        package var bucket: String
        package var bucketOwner: String?
        package var prefix: String?
        package var sseAlgorithm: String?
        package var kmsKey: String?
        package var format: String
        package var type: String
        /// The time the data is from: the export time of a full export.
        package var exportTime: Date
        /// An incremental export's `IncrementalExportSpecification`, as its description shows it.
        package var incremental: DynamoDBStandInJSON? = nil
        package var started: Date
        /// When it's COMPLETED or FAILED.
        package var readyAt: Date
        package var failureCode: String? = nil
        package var failureMessage: String? = nil
        package var itemCount: Int
        package var billedSizeBytes: Int
        /// The key of `manifest-summary.json`.
        package var manifestKey: String
        /// What's written when it completes; emptied once it's written.
        package var files: [File]

        /// IN_PROGRESS until `readyAt`, then FAILED when it failed, COMPLETED otherwise.
        package func status(at date: Date) -> String {
            date < readyAt ? "IN_PROGRESS" : failureCode == nil ? "COMPLETED" : "FAILED"
        }
    }

    /// How many exports an account may have in progress at once [quotas].
    package static let concurrentLimit = 300
    /// The most items one data file holds.
    package static let itemsPerFile = 1000
    /// How long a ClientToken names its export [export].
    static let tokenSeconds: Double = 8 * 3600
    /// How long DescribeExport and ListExports know an export [export-request].
    static let keptSeconds: Double = 90 * 86_400

    /// The operations this file answers.
    static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".ExportTableToPointInTime": { call in try await exportTable(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeExport": { call in try describeExport(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".ListExports": { call in try listExports(call) },
    ]

    // MARK: Operations

    /// ExportTableToPointInTime: the table as it was at `ExportTime` (now when it's left out), written to S3 [export].
    static func exportTable(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let body = call.body
        let tableArn = try DynamoDBStandInProtection.required("TableArn", in: body, as: "tableArn")
        let bucket = try DynamoDBStandInProtection.required("S3Bucket", in: body, as: "s3Bucket")
        let format = try member("ExportFormat", in: body, as: "exportFormat", among: ["DYNAMODB_JSON", "ION"]) ?? "DYNAMODB_JSON"
        let type = try member("ExportType", in: body, as: "exportType", among: ["FULL_EXPORT", "INCREMENTAL_EXPORT"]) ?? "FULL_EXPORT"
        let sseAlgorithm = try member("S3SseAlgorithm", in: body, as: "s3SseAlgorithm", among: ["AES256", "KMS"])
        let window: (from: Date, to: Date?, view: String)?
        if type == "INCREMENTAL_EXPORT" {
            guard let specification = body["IncrementalExportSpecification"],
                  let from = DynamoDBStandInProtection.date(specification["ExportFromTime"]) else { throw incrementalMissing.error() }
            let view = try member("ExportViewType", in: specification, as: "incrementalExportSpecification.exportViewType",
                                  among: ["NEW_IMAGE", "NEW_AND_OLD_IMAGES"]) ?? "NEW_AND_OLD_IMAGES"
            window = (from, DynamoDBStandInProtection.date(specification["ExportToTime"]), view)
        } else {
            window = nil
        }
        let key = try table(tableArn, call: call)
        let front = call.front
        let state = front.protection
        let parameters = DynamoDBStandInJSON.object((body.object ?? [:]).filter { $0.key != "ClientToken" })
        if let token = body["ClientToken"]?.string, let earlier = try repeated(token, parameters: parameters, call: call) {
            return .json(["ExportDescription": description(earlier, at: state.now)])
        }
        guard try await DynamoDBStandInProtection.exists(key, front: front) else {
            throw DynamoDBStandInRules.protectionTableNotFound.error(["table": tableArn])
        }
        guard state.withStorage({ $0.pointInTime[key] != nil }) else { throw pointInTimeOff.error(["table": key.table]) }
        await DynamoDBStandInPointInTime.flush(key, front: front)
        let now = state.now
        let time = window.map { $0.to ?? now } ?? DynamoDBStandInProtection.date(body["ExportTime"]) ?? now
        if let window {
            let seconds = time.timeIntervalSince(window.from)
            if seconds < front.configuration.incrementalExportMinimumSeconds || seconds > 86_400 { throw incrementalPeriod.error() }
        }
        let recovery = try state.withStorage { storage -> DynamoDBStandInPointInTime.Recovery in
            storage.pointInTime[key]?.advance(to: now)
            guard let recovery = storage.pointInTime[key], (window?.from ?? time) >= recovery.windowStart, time <= now, !recovery.snapshots.isEmpty else {
                throw invalidTime.error()
            }
            let running = storage.exports.values.filter { $0.table.account == key.account && $0.status(at: now) == "IN_PROGRESS" }.count
            if running >= concurrentLimit { throw tooMany.error(["limit": String(concurrentLimit)]) }
            return recovery
        }
        let snapshot = recovery.snapshots.last { $0.taken <= time } ?? recovery.snapshots[0]
        var lines: [String]
        var billed: Int
        if let window {
            let changes = DynamoDBStandInIncrementalExport.changes(in: recovery.snapshots, from: window.from, to: time)
            lines = changes.map { DynamoDBStandInIncrementalExport.line($0, format: format, view: window.view) }
            billed = changes.reduce(0) { total, change in
                total + [change.oldImage, change.newImage].compactMap { $0 }.reduce(0) { $0 + DynamoDBStandInItemSize.size(ofItem: $1) }
            }
        } else {
            lines = snapshot.items.map { DynamoDBStandInExportFormats.line(item: $0, format: format) }
            billed = snapshot.sizeBytes
        }
        let id = DynamoDBStandInProtection.resourceID(at: now)
        let prefix = body["S3Prefix"]?.string
        let base = folder(prefix) + "AWSDynamoDB/" + id + "/"
        var export = Export(id: id, arn: key.arn + "/export/" + id, table: key, tableID: state.tableID(of: key, description: snapshot.description),
                            clientToken: body["ClientToken"]?.string ?? UUID().uuidString.lowercased(), parameters: parameters, bucket: bucket,
                            bucketOwner: body["S3BucketOwner"]?.string, prefix: prefix, sseAlgorithm: sseAlgorithm, kmsKey: body["S3SseKmsKeyId"]?.string,
                            format: format, type: type, exportTime: time, started: now, readyAt: now.addingTimeInterval(front.configuration.exportSeconds),
                            itemCount: lines.count, billedSizeBytes: billed, manifestKey: base + "manifest-summary.json", files: [])
        if let window {
            export.incremental = ["ExportFromTime": DynamoDBStandInProtection.epoch(window.from), "ExportToTime": DynamoDBStandInProtection.epoch(time),
                                  "ExportViewType": .string(window.view)]
        }
        if let failure = failure(bucket: bucket, store: front.objectStore) {
            export.failureCode = failure.code
            export.failureMessage = failure.message
        } else {
            front.objectStore.put(Data(), bucket: bucket, key: base + "_started", at: now)
            let dataFolder = window == nil ? base + "data/" : folder(prefix) + "AWSDynamoDB/data/"
            export.files = files(of: export, lines: lines, base: base, dataFolder: dataFolder)
        }
        let recorded = export
        state.withStorage { $0.exports[recorded.arn] = recorded }
        record(export, front: front)
        return .json(["ExportDescription": description(export, at: now)])
    }

    /// DescribeExport: the export, by its ARN in the caller's account and region [describe-export].
    static func describeExport(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInReply {
        let arn = try DynamoDBStandInProtection.required("ExportArn", in: call.body, as: "exportArn")
        let state = call.front.protection
        let now = state.now
        guard let export = state.withStorage({ $0.exports[arn] }), export.table.account == call.account, export.table.region == call.region,
              now.timeIntervalSince(export.started) < keptSeconds else {
            throw notFound.error(["arn": arn])
        }
        complete(export.arn, front: call.front)
        return .json(["ExportDescription": description(export, at: now)])
    }

    /// ListExports: the caller's exports in the region, of one table or all, in reverse order of their ARNs, paged by
    /// `MaxResults` (1 to 25) and `NextToken` [list-exports].
    static func listExports(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInReply {
        let body = call.body
        let limit = body["MaxResults"]?.int ?? 25
        if !(1...25).contains(limit) {
            throw DynamoDBStandInRules.protectionValidation.error(["value": String(limit), "member": "maxResults",
                                                                   "constraint": limit < 1 ? "Member must have value greater than or equal to 1"
                                                                       : "Member must have value less than or equal to 25"])
        }
        var table: DynamoDBStandInProtection.TableKey?
        if let text = body["TableArn"]?.string { table = try self.table(text, call: call) }
        let after = body["NextToken"]?.string.flatMap { Data(base64Encoded: $0) }.flatMap { String(data: $0, encoding: .utf8) }
        let state = call.front.protection
        let now = state.now
        var exports = state.withStorage { Array($0.exports.values) }.filter { export in
            export.table.account == call.account && export.table.region == call.region && table.map { $0 == export.table } ?? true
                && now.timeIntervalSince(export.started) < keptSeconds && after.map { export.arn < $0 } ?? true
        }.sorted { $0.arn > $1.arn }
        var reply: [String: DynamoDBStandInJSON] = [:]
        if exports.count > limit {
            exports = Array(exports.prefix(limit))
            reply["NextToken"] = exports.last.map { .string(Data($0.arn.utf8).base64EncodedString()) }
        }
        for export in exports {
            complete(export.arn, front: call.front)
        }
        reply["ExportSummaries"] = .array(exports.map { export in
            ["ExportArn": .string(export.arn), "ExportStatus": .string(export.status(at: now)), "ExportType": .string(export.type)]
        })
        return .json(.object(reply))
    }

    // MARK: Writing

    /// The data files (`lines`, up to `itemsPerFile` to a file, in `dataFolder`), the files manifest and the summary
    /// manifest of `export`, with their checksums.
    static func files(of export: Export, lines: [String], base: String, dataFolder: String) -> [File] {
        var files: [File] = []
        var manifest: [String] = []
        let chunks = stride(from: 0, to: max(lines.count, 1), by: itemsPerFile).map { Array(lines[$0..<min($0 + itemsPerFile, lines.count)]) }
        let fileExtension = DynamoDBStandInExportFormats.extensions[export.format] ?? "json"
        for chunk in chunks {
            let text = chunk.map { $0 + "\n" }.joined()
            let data = RedshiftStandInGzip.gzip(Data(text.utf8))
            let key = dataFolder + randomName() + "." + fileExtension + ".gz"
            files.append(File(key: key, data: data))
            let line: DynamoDBStandInJSON = ["itemCount": .number(String(chunk.count)), "md5Checksum": .string(md5Base64(data)),
                                             "etag": .string(RedshiftStandInS3Store.Object(data: data).etag.trimmingCharacters(in: ["\""])),
                                             "dataFileS3Key": .string(key)]
            manifest.append(line.text)
        }
        let filesManifest = Data((manifest.joined(separator: "\n") + "\n").utf8)
        files.append(File(key: base + "manifest-files.json", data: filesManifest))
        files.append(File(key: base + "manifest-files.checksum", data: Data(md5Hex(filesManifest).utf8)))
        var summary: [String: DynamoDBStandInJSON] = [
            "version": "2020-06-30", "exportArn": .string(export.arn), "startTime": .string(iso(export.started)),
            "endTime": .string(iso(export.readyAt)), "tableArn": .string(export.table.arn), "tableId": .string(export.tableID),
            "exportTime": .string(iso(export.exportTime)), "s3Bucket": .string(export.bucket), "s3Prefix": export.prefix.map { .string($0) } ?? .null,
            "s3SseAlgorithm": export.sseAlgorithm.map { .string($0) } ?? .null, "s3SseKmsKeyId": export.kmsKey.map { .string($0) } ?? .null,
            "manifestFilesS3Key": .string(base + "manifest-files.json"), "billedSizeBytes": .number(String(export.billedSizeBytes)),
            "itemCount": .number(String(export.itemCount)), "outputFormat": .string(export.format),
        ]
        if let incremental = export.incremental {
            summary["version"] = "2023-08-01"
            summary["exportType"] = "INCREMENTAL_EXPORT"
            summary["exportTime"] = nil
            summary["exportFromTime"] = DynamoDBStandInProtection.date(incremental["ExportFromTime"]).map { .string(iso($0)) }
            summary["exportToTime"] = .string(iso(export.exportTime))
            summary["outputView"] = incremental["ExportViewType"]
        }
        let summaryData = DynamoDBStandInJSON.object(summary).data
        files.append(File(key: base + "manifest-summary.json", data: summaryData))
        files.append(File(key: base + "manifest-summary.checksum", data: Data(md5Hex(summaryData).utf8)))
        files.append(File(key: base + "manifest-summary.md5", data: Data(md5Base64(summaryData).utf8)))
        return files
    }

    /// Writes a COMPLETED export's files, once: when its time comes, when it's read after that, or at a settle.
    package static func complete(_ arn: String, front: DynamoDBStandInFront) {
        let state = front.protection
        let now = state.now
        guard let export = state.withStorage({ storage -> Export? in
            guard let export = storage.exports[arn], export.status(at: now) == "COMPLETED", !export.files.isEmpty else { return nil }
            storage.exports[arn]?.files = []
            return export
        }) else { return }
        for file in export.files {
            front.objectStore.put(file.data, bucket: export.bucket, key: file.key, at: export.readyAt)
        }
    }

    /// Writes the files of every COMPLETED export of the tables `scope` names, for a settle.
    package static func completeAll(_ front: DynamoDBStandInFront, scope: DynamoDBStandInScope = .everything) {
        for arn in front.protection.withStorage({ storage in storage.exports.filter { !$0.value.files.isEmpty }.map(\.key) }) where scope.contains(arn: arn) {
            complete(arn, front: front)
        }
    }

    /// Records the export's start and has its end recorded and its files written when its time comes.
    static func record(_ export: Export, front: DynamoDBStandInFront) {
        let state = front.protection
        let seconds = export.readyAt.timeIntervalSince(export.started)
        front.events.record(.protection("export", resource: export.arn, status: "IN_PROGRESS"))
        state.announce(.protection("export", resource: export.arn, status: export.failureCode == nil ? "COMPLETED" : "FAILED"),
                       about: "export " + export.arn, in: seconds, events: front.events)
        Task { [weak front] in
            try? await Task.sleep(for: .seconds(max(0, seconds)))
            if let front { complete(export.arn, front: front) }
        }
    }

    // MARK: Shapes

    /// `ExportDescription` [model]: the end, manifest, counts and failure once it's no longer IN_PROGRESS.
    package static func description(_ export: Export, at date: Date) -> DynamoDBStandInJSON {
        let status = export.status(at: date)
        var description: [String: DynamoDBStandInJSON] = [
            "ExportArn": .string(export.arn), "ExportStatus": .string(status), "StartTime": DynamoDBStandInProtection.epoch(export.started),
            "TableArn": .string(export.table.arn), "TableId": .string(export.tableID), "ClientToken": .string(export.clientToken),
            "S3Bucket": .string(export.bucket), "ExportFormat": .string(export.format), "ExportType": .string(export.type),
        ]
        if export.incremental == nil { description["ExportTime"] = DynamoDBStandInProtection.epoch(export.exportTime) }
        description["IncrementalExportSpecification"] = export.incremental
        description["S3BucketOwner"] = export.bucketOwner.map { .string($0) }
        description["S3Prefix"] = export.prefix.map { .string($0) }
        description["S3SseAlgorithm"] = export.sseAlgorithm.map { .string($0) }
        description["S3SseKmsKeyId"] = export.kmsKey.map { .string($0) }
        if status != "IN_PROGRESS" { description["EndTime"] = DynamoDBStandInProtection.epoch(export.readyAt) }
        if status == "COMPLETED" {
            description["ExportManifest"] = .string(export.manifestKey)
            description["ItemCount"] = .number(String(export.itemCount))
            description["BilledSizeBytes"] = .number(String(export.billedSizeBytes))
        }
        if status == "FAILED" {
            description["FailureCode"] = export.failureCode.map { .string($0) }
            description["FailureMessage"] = export.failureMessage.map { .string($0) }
        }
        return .object(description)
    }

    // MARK: Requests

    /// The table a `TableArn` names: an ARN of the caller's account, in the request's region.
    static func table(_ text: String, call: DynamoDBStandInCall) throws(DynamoDBStandInError) -> DynamoDBStandInProtection.TableKey {
        guard let arn = DynamoDBStandInRewrite.ARN(text), let name = arn.table, arn.resource == "table/" + name else {
            throw tableArn.error(["value": text])
        }
        guard arn.account == call.account else { throw otherAccount.error() }
        guard arn.region == call.region else { throw DynamoDBStandInRules.protectionTableNotFound.error(["table": text]) }
        return DynamoDBStandInProtection.TableKey(account: arn.account, region: arn.region, table: name)
    }

    /// An enumeration member's value when the request has it, refused in the validation words when it isn't one of
    /// `values`.
    static func member(_ name: String, in body: DynamoDBStandInJSON, as member: String, among values: [String]) throws(DynamoDBStandInError) -> String? {
        guard let value = body[name]?.string else { return nil }
        guard values.contains(value) else {
            throw DynamoDBStandInRules.protectionValidation.error(["value": value, "member": member,
                                                                   "constraint": "Member must satisfy enum value set: [" + values.joined(separator: ", ") + "]"])
        }
        return value
    }

    /// The export a repeated ClientToken names: the same export for the same parameters within eight hours, refused
    /// for others.
    static func repeated(_ token: String, parameters: DynamoDBStandInJSON, call: DynamoDBStandInCall) throws(DynamoDBStandInError) -> Export? {
        let state = call.front.protection
        let now = state.now
        guard let earlier = state.withStorage({ storage in
            storage.exports.values.first { $0.clientToken == token && $0.table.account == call.account && now.timeIntervalSince($0.started) < tokenSeconds }
        }) else { return nil }
        guard earlier.parameters == parameters else { throw conflict.error() }
        return earlier
    }

    /// Why an export to `bucket` fails, as its FailureCode and FailureMessage; nil when the store has the bucket and
    /// lets DynamoDB write to it.
    static func failure(bucket: String, store: RedshiftStandInS3Store) -> (code: String, message: String)? {
        if bucket == RedshiftStandInS3Store.privateBucket { return ("S3AccessDenied", "Access Denied") }
        if !store.hasBucket(bucket) { return ("S3NoSuchBucket", "The specified bucket does not exist") }
        return nil
    }

    /// The folder `S3Prefix` names, ending in "/"; empty without one.
    static func folder(_ prefix: String?) -> String {
        guard let prefix, !prefix.isEmpty else { return "" }
        return prefix.hasSuffix("/") ? prefix : prefix + "/"
    }

    /// A data file's name: 26 lower-case letters and digits.
    static func randomName() -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<26).map { _ in characters[Int(generator.next(upperBound: UInt64(characters.count)))] })
    }

    /// A time as the manifests write it: ISO 8601 in UTC, to the millisecond.
    static func iso(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    static func md5Hex(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func md5Base64(_ data: Data) -> String {
        Data(Insecure.MD5.hash(data: data)).base64EncodedString()
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [layout, progress, failed, incremental, pointInTimeOff, invalidTime, incrementalPeriod, incrementalMissing,
                                               conflict, notFound, tooMany, tableArn, otherAccount]

    static let exportPage = DynamoDBStandInRules.apiPage("ExportTableToPointInTime")
    static let outputPage = DynamoDBStandInRules.guidePage("S3DataExport.Output")
    static let requestPage = DynamoDBStandInRules.guidePage("S3DataExport_Requesting")

    /// What an export writes, and where.
    static let layout = DynamoDBStandInRule(
        "export.layout", sources: [outputPage, DynamoDBStandInRules.apiPage("ExportDescription")],
        summary: "An export writes <S3Prefix>/AWSDynamoDB/<ExportId>/ with _started, data/<26 letters and digits>.json.gz (or .ion.gz) of up to "
            + "1,000 items each (one empty file for an empty table), manifest-files.json (a line per data file: itemCount, md5Checksum in "
            + "base64, etag, dataFileS3Key with the prefix), manifest-files.checksum, and manifest-summary.json (version 2020-06-30, times in "
            + "ISO 8601) with manifest-summary.checksum and manifest-summary.md5. The .checksum files hold the MD5 in hex and the .md5 file in "
            + "base64, which the page doesn't say. ExportManifest is the summary manifest's key.", runSheet: "q16")

    /// IN_PROGRESS, then COMPLETED.
    static let progress = DynamoDBStandInRule(
        "export.progress", sources: [exportPage, DynamoDBStandInRules.guidePage("S3DataExport.HowItWorks")],
        summary: "An export is IN_PROGRESS for the configuration's exportSeconds (--export-seconds, 2) with _started written, then COMPLETED with "
            + "its files, EndTime, ExportManifest, ItemCount and BilledSizeBytes (the items' sizes). ExportTime defaults to now and must be "
            + "inside the point-in-time window; AWS gives no completion time.", runSheet: "q16")

    /// A bucket that isn't there or can't be written.
    static let failed = DynamoDBStandInRule(
        "export.failed", sources: [exportPage, requestPage],
        summary: "An export to a bucket the run's S3 store doesn't have ends FAILED with FailureCode S3NoSuchBucket, and one to the private "
            + "bucket with S3AccessDenied, writing nothing; the codes and messages are the stand-in's.", runSheet: "q16")

    /// What an incremental export holds.
    static let incremental = DynamoDBStandInRule(
        "export.incremental", sources: [outputPage, requestPage],
        summary: "An incremental export holds one record per item that differs between the table just before ExportFromTime and just before "
            + "ExportToTime (now when it's left out): an item put has Keys and NewImage, one changed Keys, NewImage and (for NEW_AND_OLD_IMAGES, "
            + "the default) OldImage, one deleted Keys and OldImage, and one put and deleted in the window nothing; its data files go in the "
            + "prefix's shared AWSDynamoDB/data/ and its summary manifest is version 2023-08-01 with exportFromTime, exportToTime, outputView "
            + "and exportType. Deviation: an item changed and changed back in the window has no record, and WriteTimestampMicros is the time of "
            + "the snapshot in which it last changed (to the second), since the stand-in keeps snapshots, not every write.", runSheet: "q16")

    /// A window shorter than 15 minutes or longer than 24 hours.
    static let incrementalPeriod = DynamoDBStandInRule(
        "export.incremental-period", sources: [requestPage, DynamoDBStandInRules.guidePage("ServiceQuotas")],
        summary: "An incremental export's window must be from 15 minutes (the configuration's incrementalExportMinimumSeconds, 900) to 24 hours "
            + "long, as the guide says; others are refused with ValidationException in the stand-in's words.",
        code: "ValidationException", message: "An incremental export's window must be at least 15 minutes and at most 24 hours long.", runSheet: "q16")

    /// An incremental export without its window.
    static let incrementalMissing = DynamoDBStandInRule(
        "export.incremental-missing", sources: [exportPage],
        summary: "INCREMENTAL_EXPORT needs IncrementalExportSpecification with ExportFromTime; without it the request is refused with "
            + "ValidationException in the stand-in's words.",
        code: "ValidationException", message: "An incremental export needs IncrementalExportSpecification with ExportFromTime.", runSheet: "q16")

    /// Point-in-time recovery is off.
    static let pointInTimeOff = DynamoDBStandInRule(
        "export.point-in-time-off", sources: [requestPage, exportPage],
        summary: "An export of a table without point-in-time recovery is refused with PointInTimeRecoveryUnavailableException in the guide's "
            + "words.", code: "PointInTimeRecoveryUnavailableException", message: "Point in time recovery is not enabled for table '{table}'",
        isDocumentedText: true)

    /// A time outside the window.
    static let invalidTime = DynamoDBStandInRule(
        "export.invalid-time", sources: [exportPage],
        summary: "An ExportTime before the point-in-time window or in the future is refused with InvalidExportTimeException; the words are the "
            + "page's description of the error.",
        code: "InvalidExportTimeException", message: "The specified ExportTime is outside of the point in time recovery window", runSheet: "q16")

    /// A ClientToken used with other parameters.
    static let conflict = DynamoDBStandInRule(
        "export.conflict", sources: [exportPage],
        summary: "A ClientToken repeated within eight hours with the same parameters answers the first export again; with other parameters "
            + "it's refused with ExportConflictException, in the page's description of the error.",
        code: "ExportConflictException", message: "There was a conflict when writing to the specified S3 bucket.", runSheet: "q16")

    /// No such export.
    static let notFound = DynamoDBStandInRule(
        "export.not-found", sources: [DynamoDBStandInRules.apiPage("DescribeExport")],
        summary: "DescribeExport of an export the caller's account doesn't have in the region (or older than 90 days) is refused with "
            + "ExportNotFoundException; the words are the stand-in's.", code: "ExportNotFoundException", message: "Export not found: {arn}",
        runSheet: "q16")

    /// Too many exports at once.
    static let tooMany = DynamoDBStandInRule(
        "export.limit", sources: [exportPage, DynamoDBStandInRules.guidePage("ServiceQuotas")],
        summary: "A 301st export while 300 of the account's are IN_PROGRESS is refused with LimitExceededException; the words are the "
            + "stand-in's.", code: "LimitExceededException", message: "Up to {limit} exports may be in progress at once in an account.",
        runSheet: "q16")

    /// A table name where an ARN goes.
    static let tableArn = DynamoDBStandInRule(
        "export.table-arn", sources: [exportPage],
        summary: "ExportTableToPointInTime takes the table's ARN, not its name; anything else is refused with ValidationException in the "
            + "stand-in's words.", code: "ValidationException", message: "TableArn must be a DynamoDB table's ARN: {value}", runSheet: "q16")

    /// Another account's table.
    static let otherAccount = DynamoDBStandInRule(
        "export.other-account", sources: [requestPage],
        summary: "An export of another account's table is refused with ValidationException in the guide's words.",
        code: "ValidationException", message: "This action is only supported by accounts that match the resource owner's account",
        isDocumentedText: true)
}
