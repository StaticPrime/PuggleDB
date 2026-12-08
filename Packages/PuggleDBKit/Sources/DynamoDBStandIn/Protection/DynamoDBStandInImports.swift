import Foundation
import PuggleDBKit
import RedshiftStandIn

/// Imports from Amazon S3: ImportTable, DescribeImport and ListImports, which DynamoDB local lacks.
///
/// An import reads every object under `S3KeyPrefix` in the run's in-memory S3 store, decompresses it (GZIP, ZSTD or
/// none), reads its items (DynamoDB JSON lines, Ion text, or CSV), makes the new table in DynamoDB local from
/// `TableCreationParameters` and writes the items that have the table's keys, all before it answers. The import is
/// IN_PROGRESS, and its table CREATING, for the configuration's `importSeconds`; then it's COMPLETED, or FAILED with
/// ItemValidationError when some items were left out. A bucket the store doesn't have (or the private bucket), or a
/// prefix with no objects, makes the import FAILED with no table made.
package enum DynamoDBStandInImports {
    /// One import as the stand-in keeps it.
    package struct Import: Sendable {
        package var id: String
        package var arn: String
        package var table: DynamoDBStandInProtection.TableKey
        package var tableID: String?
        package var clientToken: String
        /// The request's members that make it this import, for a repeat of its ClientToken.
        package var parameters: DynamoDBStandInJSON
        package var source: DynamoDBStandInJSON
        package var format: String
        package var formatOptions: DynamoDBStandInJSON?
        package var compression: String
        package var creation: DynamoDBStandInJSON
        package var started: Date
        /// When it's COMPLETED or FAILED, and its table ACTIVE.
        package var readyAt: Date
        package var errorCount: Int = 0
        package var processedSizeBytes: Int = 0
        package var processedItemCount: Int = 0
        package var importedItemCount: Int = 0
        package var failureCode: String?
        package var failureMessage: String?
        /// The error log's events, as CloudWatch Logs would hold them in the `<ImportId>/error` stream.
        package var errors: [DynamoDBStandInJSON] = []

        /// IN_PROGRESS until `readyAt`, then FAILED when it failed, COMPLETED otherwise.
        package func status(at date: Date) -> String {
            date < readyAt ? "IN_PROGRESS" : failureCode == nil ? "COMPLETED" : "FAILED"
        }

        /// The log group an import's errors go to: "arn:aws:logs:us-east-1:123456789012:log-group:/aws-dynamodb/imports:*".
        package var logGroupArn: String {
            "arn:\(DynamoDBStandInHosts.partition(ofRegion: table.region)):logs:\(table.region):\(table.account):log-group:/aws-dynamodb/imports:*"
        }
    }

    /// How many imports an account may run at once [import].
    package static let concurrentLimit = 50
    /// The most a source object may decompress to: the stand-in keeps everything in memory.
    static let sizeLimit = 256 << 20
    /// How long a ClientToken names its import [import].
    static let tokenSeconds: Double = 8 * 3600
    /// How long DescribeImport and ListImports know an import [import-request].
    static let keptSeconds: Double = 90 * 86_400
    /// The FailureMessage of an import that left items out, in the guide's words.
    package static let itemValidationMessage = "Some of the items failed validation checks and were not imported. Please check CloudWatch error logs "
        + "for more details."

    /// The operations this file answers.
    static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".ImportTable": { call in try await importTable(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeImport": { call in try describeImport(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".ListImports": { call in try listImports(call) },
    ]

    // MARK: Operations

    /// ImportTable: a new table from the objects under a prefix [import].
    static func importTable(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let body = call.body
        guard let source = body["S3BucketSource"] else { throw missing("s3BucketSource") }
        guard let bucket = source["S3Bucket"]?.string else { throw missing("s3BucketSource.s3Bucket") }
        guard let format = body["InputFormat"]?.string else { throw missing("inputFormat") }
        _ = try DynamoDBStandInExports.member("InputFormat", in: body, as: "inputFormat", among: ["DYNAMODB_JSON", "ION", "CSV"])
        let compression = try DynamoDBStandInExports.member("InputCompressionType", in: body, as: "inputCompressionType",
                                                            among: ["GZIP", "ZSTD", "NONE"]) ?? "NONE"
        guard let creation = body["TableCreationParameters"] else { throw missing("tableCreationParameters") }
        let name = try DynamoDBStandInProtection.required("TableName", in: creation, as: "tableCreationParameters.tableName")
        try DynamoDBStandInProtection.checkName(name, member: "tableCreationParameters.tableName")
        if creation["KeySchema"] == nil { throw missing("tableCreationParameters.keySchema") }
        if creation["AttributeDefinitions"] == nil { throw missing("tableCreationParameters.attributeDefinitions") }
        let csv = body["InputFormatOptions"]?["Csv"]
        if let delimiter = csv?["Delimiter"]?.string, delimiter.count != 1 || !",;:|\t ".contains(delimiter) {
            throw DynamoDBStandInRules.protectionValidation.error(["value": delimiter, "member": "inputFormatOptions.csv.delimiter",
                                                                   "constraint": "Member must satisfy regular expression pattern: [,;:|\\t ]"])
        }
        if let headers = csv?["HeaderList"]?.array, !(1...255).contains(headers.count) {
            throw DynamoDBStandInRules.protectionValidation.error(["value": String(headers.count), "member": "inputFormatOptions.csv.headerList",
                                                                   "constraint": headers.isEmpty ? "Member must have length greater than or equal to 1"
                                                                       : "Member must have length less than or equal to 255"])
        }
        let front = call.front
        let state = front.protection
        let now = state.now
        let key = DynamoDBStandInProtection.TableKey(account: call.account, region: call.region, table: name)
        let parameters = DynamoDBStandInJSON.object((body.object ?? [:]).filter { $0.key != "ClientToken" })
        if let token = body["ClientToken"]?.string {
            let earlier = state.withStorage { storage in
                storage.imports.values.first { $0.clientToken == token && $0.table.account == call.account && now.timeIntervalSince($0.started) < tokenSeconds }
            }
            if let earlier {
                guard earlier.parameters == parameters else { throw conflict.error() }
                return .json(["ImportTableDescription": description(earlier, at: now)])
            }
        }
        let running = state.withStorage { storage in
            storage.imports.values.filter { $0.table.account == call.account && $0.status(at: now) == "IN_PROGRESS" }.count
        }
        if running >= concurrentLimit { throw tooMany.error(["limit": String(concurrentLimit)]) }
        if try await DynamoDBStandInProtection.exists(key, front: front) { throw tableExists.error(["table": name]) }
        let id = DynamoDBStandInProtection.resourceID(at: now)
        var record = Import(id: id, arn: key.arn + "/import/" + id, table: key, tableID: nil, clientToken: body["ClientToken"]?.string ?? UUID().uuidString.lowercased(),
                            parameters: parameters, source: source, format: format, formatOptions: body["InputFormatOptions"], compression: compression,
                            creation: creation, started: now, readyAt: now.addingTimeInterval(front.configuration.importSeconds))
        let prefix = source["S3KeyPrefix"]?.string ?? ""
        let store = front.objectStore
        let keys = store.keys(bucket: bucket, prefix: prefix).filter { !$0.hasSuffix("/") }
        if let failure = DynamoDBStandInExports.failure(bucket: bucket, store: store) {
            record.failureCode = failure.code
            record.failureMessage = failure.message
        } else if keys.isEmpty {
            record.failureCode = "S3NoSuchKey"
            record.failureMessage = "No objects were found under the S3KeyPrefix \(prefix.isEmpty ? "(none)" : prefix) in \(bucket)."
        } else {
            let created = try await front.local("CreateTable", createRequest(creation), account: key.account, region: key.region)
            record.tableID = created["TableDescription"]?["TableId"]?.string
            DynamoDBStandInProtection.mark(key, status: DynamoDBStandInRegistry.creating, until: record.readyAt, description: created["TableDescription"],
                                           front: front)
            let table = DynamoDBStandInTableDefinition(creation)
            var items: [String: DynamoDBStandInJSON] = [:]
            var order: [String] = []
            for objectKey in keys {
                guard let data = store.object(bucket: bucket, key: objectKey)?.data else { continue }
                let contents = read(data, key: objectKey, bucket: bucket, record: record, table: table)
                record.processedSizeBytes += contents.size
                record.processedItemCount += contents.items.count + contents.errors.count
                record.errorCount += contents.errors.count
                record.errors += contents.errors
                for item in contents.items {
                    let text = table.keyText(of: item)
                    if items[text] == nil { order.append(text) }
                    items[text] = item
                    record.importedItemCount += 1
                }
            }
            try await DynamoDBStandInRestore.write(order.compactMap { items[$0] }, into: key, front: front)
            if record.errorCount > 0 {
                record.failureCode = "ItemValidationError"
                record.failureMessage = itemValidationMessage
            }
        }
        if record.tableID == nil, record.failureCode != "S3NoSuchBucket", record.failureCode != "S3AccessDenied", record.failureCode != "S3NoSuchKey" {
            record.tableID = state.tableID(of: key, description: [:])
        }
        let recorded = record
        state.withStorage { $0.imports[recorded.arn] = recorded }
        front.events.record(.protection("import", resource: record.arn, status: "IN_PROGRESS"))
        state.announce(.protection("import", resource: record.arn, status: record.failureCode == nil ? "COMPLETED" : "FAILED"),
                       about: "import " + record.arn, in: front.configuration.importSeconds, events: front.events)
        return .json(["ImportTableDescription": description(record, at: now)])
    }

    /// DescribeImport: the import, by its ARN in the caller's account and region [describe-import].
    static func describeImport(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInReply {
        let arn = try DynamoDBStandInProtection.required("ImportArn", in: call.body, as: "importArn")
        let state = call.front.protection
        let now = state.now
        guard let record = state.withStorage({ $0.imports[arn] }), record.table.account == call.account, record.table.region == call.region,
              now.timeIntervalSince(record.started) < keptSeconds else {
            throw notFound.error(["arn": arn])
        }
        return .json(["ImportTableDescription": description(record, at: now)])
    }

    /// ListImports: the caller's imports in the region, of one table or all, newest first, paged by `PageSize` (1 to
    /// 25) and `NextToken` [list-imports].
    static func listImports(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInReply {
        let body = call.body
        let limit = body["PageSize"]?.int ?? 25
        if !(1...25).contains(limit) {
            throw DynamoDBStandInRules.protectionValidation.error(["value": String(limit), "member": "pageSize",
                                                                   "constraint": limit < 1 ? "Member must have value greater than or equal to 1"
                                                                       : "Member must have value less than or equal to 25"])
        }
        var table: DynamoDBStandInProtection.TableKey?
        if let text = body["TableArn"]?.string { table = try DynamoDBStandInProtection.table(text, call: call) }
        let after = body["NextToken"]?.string.flatMap(unhex)
        let state = call.front.protection
        let now = state.now
        var records = state.withStorage { Array($0.imports.values) }.filter { record in
            record.table.account == call.account && record.table.region == call.region && table.map { $0 == record.table } ?? true
                && now.timeIntervalSince(record.started) < keptSeconds
        }.sorted { ($0.started, $0.arn) > ($1.started, $1.arn) }
        if let after, let index = records.firstIndex(where: { $0.arn == after }) { records.removeFirst(index + 1) }
        var reply: [String: DynamoDBStandInJSON] = [:]
        if records.count > limit {
            records = Array(records.prefix(limit))
            reply["NextToken"] = records.last.map { .string(hex($0.arn)) }
        }
        reply["ImportSummaryList"] = .array(records.map { record in
            var summary: [String: DynamoDBStandInJSON] = [
                "ImportArn": .string(record.arn), "ImportStatus": .string(record.status(at: now)), "TableArn": .string(record.table.arn),
                "S3BucketSource": record.source, "CloudWatchLogGroupArn": .string(record.logGroupArn), "InputFormat": .string(record.format),
                "StartTime": DynamoDBStandInProtection.epoch(record.started),
            ]
            if record.status(at: now) != "IN_PROGRESS" { summary["EndTime"] = DynamoDBStandInProtection.epoch(record.readyAt) }
            return .object(summary)
        })
        return .json(.object(reply))
    }

    // MARK: Reading

    /// What one source object held: its items, its error log events, and its size once decompressed.
    struct Read {
        var items: [DynamoDBStandInJSON] = []
        var errors: [DynamoDBStandInJSON] = []
        var size = 0
    }

    /// Reads one source object: decompressed, split into items in the import's format, each checked against the table's
    /// keys. An object that can't be decompressed or read further counts one error for the rest of it.
    static func read(_ data: Data, key: String, bucket: String, record: Import, table: DynamoDBStandInTableDefinition) -> Read {
        var read = Read()
        func fail(_ index: Int, _ message: String) {
            read.errors.append(["itemS3Pointer": ["bucket": .string(bucket), "key": .string(key), "itemIndex": .number(String(index))],
                                "importArn": .string(record.arn), "errorMessages": [.string(message)]])
        }
        guard let plain = decompress(data, as: record.compression) else {
            fail(0, "The object could not be decompressed as \(record.compression).")
            return read
        }
        read.size = plain.count
        let text = String(decoding: plain, as: UTF8.self)
        var parsed: [(index: Int, item: DynamoDBStandInJSON?)] = []
        switch record.format {
        case "ION":
            var reader = DynamoDBStandInIonReader(text)
            do throws(DynamoDBStandInIonReader.Problem) {
                for (index, value) in try reader.values().enumerated() {
                    parsed.append((index, try? DynamoDBStandInIonReader.item(value)))
                }
            } catch {
                fail(parsed.count, "The Ion text could not be read: \(error.message).")
            }
        case "CSV":
            let csv = record.formatOptions?["Csv"]
            let rows = DynamoDBStandInCSV.rows(text, delimiter: csv?["Delimiter"]?.string?.unicodeScalars.first ?? ",")
            let headers = csv?["HeaderList"]?.array?.compactMap(\.string) ?? rows.first ?? []
            for (index, row) in rows.dropFirst(csv?["HeaderList"] == nil ? 1 : 0).enumerated() {
                parsed.append((index, table.item(csv: row, headers: headers)))
            }
        default:
            for (index, line) in text.split(whereSeparator: \.isNewline).enumerated() where !line.allSatisfy(\.isWhitespace) {
                parsed.append((index, DynamoDBStandInJSON(data: Data(line.utf8))?["Item"]))
            }
        }
        for (index, item) in parsed {
            guard let item, item.object != nil else {
                fail(index, "The line is not an item in \(record.format).")
                continue
            }
            if let problem = table.problem(with: item) {
                fail(index, problem)
            } else {
                read.items.append(item)
            }
        }
        return read
    }

    /// An object's bytes decompressed as `compression` says; nil when they aren't.
    static func decompress(_ data: Data, as compression: String) -> Data? {
        switch compression {
        case "GZIP": try? RedisDecompressDeflate.gunzip(Array(data), limit: sizeLimit)
        case "ZSTD": try? RedisDecompressZstd.decompress(Array(data), limit: sizeLimit)
        default: data
        }
    }

    /// The CreateTable request for the import's table: `TableCreationParameters` but its encryption, which the
    /// security area shows.
    static func createRequest(_ creation: DynamoDBStandInJSON) -> DynamoDBStandInJSON {
        .object((creation.object ?? [:]).filter { $0.key != "SSESpecification" })
    }

    // MARK: Shapes

    /// `ImportTableDescription` [model]: the end, counts and failure once it's no longer IN_PROGRESS.
    package static func description(_ record: Import, at date: Date) -> DynamoDBStandInJSON {
        let status = record.status(at: date)
        var description: [String: DynamoDBStandInJSON] = [
            "ImportArn": .string(record.arn), "ImportStatus": .string(status), "TableArn": .string(record.table.arn),
            "ClientToken": .string(record.clientToken), "S3BucketSource": record.source, "CloudWatchLogGroupArn": .string(record.logGroupArn),
            "InputFormat": .string(record.format), "InputCompressionType": .string(record.compression), "TableCreationParameters": record.creation,
            "StartTime": DynamoDBStandInProtection.epoch(record.started),
        ]
        description["TableId"] = record.tableID.map { .string($0) }
        description["InputFormatOptions"] = record.formatOptions
        if status != "IN_PROGRESS" {
            description["EndTime"] = DynamoDBStandInProtection.epoch(record.readyAt)
            description["ErrorCount"] = .number(String(record.errorCount))
            description["ProcessedSizeBytes"] = .number(String(record.processedSizeBytes))
            description["ProcessedItemCount"] = .number(String(record.processedItemCount))
            description["ImportedItemCount"] = .number(String(record.importedItemCount))
        }
        if status == "FAILED" {
            description["FailureCode"] = record.failureCode.map { .string($0) }
            description["FailureMessage"] = record.failureMessage.map { .string($0) }
        }
        return .object(description)
    }

    /// The import a table is being made by, while it's IN_PROGRESS.
    package static func running(for key: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) -> Import? {
        let now = front.protection.now
        return front.protection.withStorage { storage in
            storage.imports.values.first { $0.table == key && $0.status(at: now) == "IN_PROGRESS" && $0.tableID != nil }
        }
    }

    /// A table description as an imported table shows it: CREATING while its import runs.
    package static func decorate(_ description: inout DynamoDBStandInJSON, key: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront) {
        guard running(for: key, front: front) != nil, description.object != nil else { return }
        description["TableStatus"] = "CREATING"
    }

    static func missing(_ member: String) -> DynamoDBStandInError {
        DynamoDBStandInRules.protectionValidation.error(["value": "null", "member": member, "constraint": "Member must not be null"])
    }

    static func hex(_ text: String) -> String {
        Data(text.utf8).map { String(format: "%02x", $0) }.joined()
    }

    static func unhex(_ text: String) -> String? {
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [progress, formats, validation, configuration, tableExists, conflict, notFound, tooMany]

    static let importPage = DynamoDBStandInRules.apiPage("ImportTable")
    static let formatPage = DynamoDBStandInRules.guidePage("S3DataImport.Format")
    static let validationPage = DynamoDBStandInRules.guidePage("S3DataImport.Validation")

    /// IN_PROGRESS, then COMPLETED.
    static let progress = DynamoDBStandInRule(
        "import.progress", sources: [importPage, DynamoDBStandInRules.guidePage("S3DataImport.Requesting")],
        summary: "An import makes its table and writes its items before it answers, then stays IN_PROGRESS with the table CREATING for the "
            + "configuration's importSeconds (--import-seconds, 2), then COMPLETED with EndTime, ProcessedSizeBytes (decompressed), "
            + "ProcessedItemCount, ImportedItemCount (a repeated key counts each time and the last one stays) and ErrorCount. While it's CREATING "
            + "the table refuses reads and writes, as any CREATING table does. CloudWatchLogGroupArn is the guide's /aws-dynamodb/imports group.",
        runSheet: "q17")

    /// The three input formats.
    static let formats = DynamoDBStandInRule(
        "import.formats", sources: [formatPage, DynamoDBStandInRules.guidePage("S3DataExport.Output")],
        summary: "Every object under S3KeyPrefix is read (GZIP, ZSTD or uncompressed, whatever its name): DynamoDB JSON as {\"Item\":{…}} lines; "
            + "Ion text as an export writes it ({Item:{…}} after $ion_1_0) or the item's own struct; CSV with the delimiter asked for (comma "
            + "by default) and RFC 4180 quotes, its header from HeaderList (then the first line is data) or the first line, the table's and "
            + "its indexes' key columns typed by AttributeDefinitions, every other column a string, and empty columns left out.",
        runSheet: "q17")

    /// Items left out.
    static let validation = DynamoDBStandInRule(
        "import.item-validation", sources: [validationPage],
        summary: "A line that isn't an item, or an item without the table's keys or with a key of the wrong type, is left out and logged; the "
            + "rest are imported, and the import ends FAILED with ItemValidationError and the guide's message.", isDocumentedText: true)

    /// A source that can't be read.
    static let configuration = DynamoDBStandInRule(
        "import.configuration", sources: [validationPage],
        summary: "A bucket the run's S3 store doesn't have ends the import FAILED with S3NoSuchBucket, the private bucket with S3AccessDenied, "
            + "and a prefix with no objects with S3NoSuchKey, each with no table made; the messages are the stand-in's.", runSheet: "q17")

    /// The table exists.
    static let tableExists = DynamoDBStandInRule(
        "import.table-exists", sources: [validationPage, importPage],
        summary: "An import always makes a new table; a name that's taken is refused with ResourceInUseException in the guide's example words.",
        code: "ResourceInUseException", message: "Table already exists: {table}", isDocumentedText: true)

    /// A ClientToken used with other parameters.
    static let conflict = DynamoDBStandInRule(
        "import.conflict", sources: [importPage],
        summary: "A ClientToken repeated within eight hours with the same parameters answers the first import again; with other parameters "
            + "it's refused with ImportConflictException, in the model's description of the error.",
        code: "ImportConflictException", message: "There was a conflict when importing from the specified S3 source. This can occur when the current "
            + "import conflicts with a previous import request that had the same client token.", runSheet: "q17")

    /// No such import.
    static let notFound = DynamoDBStandInRule(
        "import.not-found", sources: [DynamoDBStandInRules.apiPage("DescribeImport")],
        summary: "DescribeImport of an import the caller's account doesn't have in the region (or older than 90 days) is refused with "
            + "ImportNotFoundException; the words are the stand-in's.", code: "ImportNotFoundException", message: "Import not found: {arn}",
        runSheet: "q17")

    /// Too many imports at once.
    static let tooMany = DynamoDBStandInRule(
        "import.limit", sources: [DynamoDBStandInRules.apiPage("CreateTable"), importPage],
        summary: "A 51st import while 50 of the account's are IN_PROGRESS is refused with LimitExceededException; the words are the stand-in's.",
        code: "LimitExceededException", message: "Up to {limit} imports may run at once in an account.", runSheet: "q17")
}
