#if DEBUG
import CryptoKit
import Foundation
import PuggleDBKit

/// What the made-up account answers for the Data area, as DynamoDB and Amazon S3 would:
/// - on-demand backups (CreateBackup, DescribeBackup, ListBackups, DeleteBackup), CREATING until they're first read,
///   then AVAILABLE, each keeping the table's description and items as they were;
/// - restores (RestoreTableFromBackup, RestoreTableToPointInTime) into a new table that's CREATING, with its restore in
///   progress, until DescribeTable first reads it; point-in-time recovery (DescribeContinuousBackups,
///   UpdateContinuousBackups), on for `orders` from the start;
/// - exports to Amazon S3 (ExportTableToPointInTime, DescribeExport, ListExports), IN_PROGRESS until they're first
///   read, then COMPLETED with their data files and manifests written where AWS writes them in the bucket
///   `exportBucket`; imports from Amazon S3 (ImportTable, DescribeImport, ListImports) the same way;
/// - Amazon S3's GetObject and ListObjectsV2 on what the exports wrote (`DynamoDBS3Reader.exchangeTarget` names the
///   object).
///
/// The Tables area answers CreateTable, the Items area Scan, BatchWriteItem and PutItem, and the Console area
/// ExecuteStatement, which exports, imports and copies use too.
///
/// What it keeps is in `state.areaState` under keys starting "data.", as JSON.
nonisolated extension SampleDynamoDB {
    /// The bucket the made-up account's exports go to.
    static let exportBucket = "pug-shop-exports"

    /// The answer to one of the area's requests (see `SampleDynamoDB.answer`), or nil for a request that isn't its.
    static func dataAnswer(service: DynamoDBService, target: String, body: Data, state: inout SampleDynamoDBState) -> Data? {
        if service == .s3 { return SampleDynamoDBData.s3(target, state: &state) }
        guard service == .dynamoDB else { return nil }
        var data = SampleDynamoDBData(state: state)
        defer { data.save(into: &state) }
        let request = json(body)
        switch operation(target) {
        case "DescribeTable":
            data.settleTable(request["TableName"] as? String, state: &state)
            return nil
        case "CreateBackup": return data.createBackup(request, state: state)
        case "DescribeBackup": return data.describeBackup(request)
        case "ListBackups": return data.listBackups(request)
        case "DeleteBackup": return data.deleteBackup(request)
        case "RestoreTableFromBackup": return data.restoreFromBackup(request, state: &state)
        case "RestoreTableToPointInTime": return data.restoreToPointInTime(request, state: &state)
        case "DescribeContinuousBackups": return data.continuousBackups(request, state: state, change: nil)
        case "UpdateContinuousBackups": return data.continuousBackups(request, state: state, change: request["PointInTimeRecoverySpecification"] as? [String: Any])
        case "ExportTableToPointInTime": return data.export(request, state: state)
        case "DescribeExport": return data.describeExport(request, state: state)
        case "ListExports": return data.listExports(request)
        case "ImportTable": return data.importTable(request, state: &state)
        case "DescribeImport": return data.describeImport(request, state: &state)
        case "ListImports": return data.listImports(request)
        default: return nil
        }
    }
}

/// The Data area's part of the made-up account: what it keeps, read from `areaState` and saved back after each request.
nonisolated struct SampleDynamoDBData {
    /// Each backup: its details, the table's description and its items as they were.
    var backups: [[String: Any]]
    /// Point-in-time recovery by table: `enabled`, `days`, `since` (seconds since 1970).
    var recovery: [String: [String: Any]]
    var exports: [[String: Any]]
    var imports: [[String: Any]]
    /// Amazon S3's objects, "bucket/key" to base64.
    var objects: [String: String]
    /// Tables a restore or an import is making: ACTIVE once DescribeTable reads them.
    var making: [String]

    static let backupsKey = "data.backups", recoveryKey = "data.recovery", exportsKey = "data.exports", importsKey = "data.imports"
    static let objectsKey = "data.objects", makingKey = "data.making"

    init(state: SampleDynamoDBState) {
        func read<T>(_ key: String, _ empty: T) -> T {
            guard let text = state.areaState[key], let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? T else { return empty }
            return value
        }
        backups = read(Self.backupsKey, [])
        recovery = read(Self.recoveryKey, ["orders": ["enabled": true, "days": 35, "since": SampleDynamoDBTables.created]])
        exports = read(Self.exportsKey, [])
        imports = read(Self.importsKey, [])
        objects = read(Self.objectsKey, [:])
        making = read(Self.makingKey, [])
    }

    func save(into state: inout SampleDynamoDBState) {
        func write(_ key: String, _ value: Any) {
            if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
                state.areaState[key] = String(decoding: data, as: UTF8.self)
            }
        }
        write(Self.backupsKey, backups)
        write(Self.recoveryKey, recovery)
        write(Self.exportsKey, exports)
        write(Self.importsKey, imports)
        write(Self.objectsKey, objects)
        write(Self.makingKey, making)
    }

    static func now() -> Double { Date().timeIntervalSince1970.rounded(.down) }

    /// "01780304400000-1a2b3c4d", as DynamoDB names backups, exports and imports.
    static func newID() -> String {
        String(format: "%014lld", Int64(Date().timeIntervalSince1970 * 1000)) + "-" + UUID().uuidString.prefix(8).lowercased()
    }

    static func error(_ code: String, _ message: String) -> Data { SampleDynamoDB.error(code, message) }
    static func reply(_ object: [String: Any]) -> Data { SampleDynamoDB.reply(object) }

    // MARK: Tables (while the Tables area's answers don't)

    /// A table an import makes, ACTIVE at once (`settleTable` sets the import's CREATING): the keys, attributes, billing
    /// and indexes asked for.
    mutating func createTable(_ request: [String: Any], state: inout SampleDynamoDBState) -> Data {
        guard let name = request["TableName"] as? String, !name.isEmpty else { return SampleDynamoDB.validation("TableName is required") }
        guard state.tables[name] == nil else { return Self.error("ResourceInUseException", "Table already exists: \(name)") }
        var description = SampleDynamoDBTables.table(name, keys: request["KeySchema"] as? [[String: Any]] ?? [],
                                                     attributes: request["AttributeDefinitions"] as? [[String: Any]] ?? [],
                                                     billing: request["BillingMode"] as? String ?? "PROVISIONED",
                                                     read: (request["ProvisionedThroughput"] as? [String: Any])?["ReadCapacityUnits"] as? Int ?? 0,
                                                     write: (request["ProvisionedThroughput"] as? [String: Any])?["WriteCapacityUnits"] as? Int ?? 0)
        description["TableId"] = UUID().uuidString.lowercased()
        description["CreationDateTime"] = Self.now()
        description["GlobalSecondaryIndexes"] = Self.indexes(request["GlobalSecondaryIndexes"], table: name, global: true)
        description["LocalSecondaryIndexes"] = Self.indexes(request["LocalSecondaryIndexes"], table: name, global: false)
        state.tables[name] = SampleDynamoDBTable(description: description, items: [])
        return Self.reply(["TableDescription": state.tables[name]?.describe() ?? [:]])
    }

    /// Indexes as DescribeTable describes them: ACTIVE, with their ARNs.
    static func indexes(_ value: Any?, table: String, global: Bool) -> [[String: Any]]? {
        guard let indexes = value as? [[String: Any]], !indexes.isEmpty else { return nil }
        return indexes.map { index in
            var index = index
            let name = index["IndexName"] as? String ?? ""
            index["IndexArn"] = SampleDynamoDB.tableARN(table) + "/index/" + name
            if global {
                index["IndexStatus"] = "ACTIVE"
                var throughput = index["ProvisionedThroughput"] as? [String: Any] ?? ["ReadCapacityUnits": 0, "WriteCapacityUnits": 0]
                throughput["NumberOfDecreasesToday"] = 0
                index["ProvisionedThroughput"] = throughput
            }
            return index
        }
    }

    /// A table a restore or an import made becomes ACTIVE as DescribeTable reads it, its restore done.
    mutating func settleTable(_ name: String?, state: inout SampleDynamoDBState) {
        guard let name, let index = making.firstIndex(of: name), var table = state.tables[name] else { return }
        table.description["TableStatus"] = "ACTIVE"
        if var summary = table.description["RestoreSummary"] as? [String: Any] {
            summary["RestoreInProgress"] = false
            table.description["RestoreSummary"] = summary
        }
        state.tables[name] = table
        making.remove(at: index)
    }

    // MARK: Item keys

    /// The key attributes' names of a table: partition, then sort.
    static func keyNames(_ table: SampleDynamoDBTable) -> [String] {
        let schema = table.description["KeySchema"] as? [[String: Any]] ?? []
        return schema.sorted { ($0["KeyType"] as? String) == "HASH" && ($1["KeyType"] as? String) != "HASH" }
            .compactMap { $0["AttributeName"] as? String }
    }

    static func key(of item: [String: Any], names: [String]) -> [String: Any] {
        var key: [String: Any] = [:]
        for name in names { key[name] = item[name] }
        return key
    }

    static func same(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        NSDictionary(dictionary: a).isEqual(to: b)
    }

    /// Puts an item in place of the one with its keys, or adds it. Nil, or why not.
    static func store(_ item: [String: Any], in name: String, state: inout SampleDynamoDBState) -> Data? {
        guard var table = state.tables[name] else { return error("ResourceNotFoundException", "Requested resource not found") }
        let names = keyNames(table)
        guard names.allSatisfy({ item[$0] != nil }) else {
            return SampleDynamoDB.validation("One of the required keys was not given a value")
        }
        let key = key(of: item, names: names)
        if let index = table.items.firstIndex(where: { same(Self.key(of: $0, names: names), key) }) {
            table.items[index] = item
        } else {
            table.items.append(item)
        }
        state.tables[name] = table
        return nil
    }

    // MARK: Backups

    static func backupDetails(_ backup: [String: Any]) -> [String: Any] {
        ["BackupArn": backup["BackupArn"] ?? "", "BackupName": backup["BackupName"] ?? "", "BackupSizeBytes": backup["BackupSizeBytes"] ?? 0,
         "BackupStatus": backup["BackupStatus"] ?? "", "BackupType": backup["BackupType"] ?? "USER",
         "BackupCreationDateTime": backup["BackupCreationDateTime"] ?? 0]
    }

    /// DescribeBackup's description: the backup, the table as it was and its features.
    static func backupDescription(_ backup: [String: Any]) -> [String: Any] {
        let table = backup["Table"] as? [String: Any] ?? [:]
        let billing = (table["BillingModeSummary"] as? [String: Any])?["BillingMode"] as? String ?? "PROVISIONED"
        var source: [String: Any] = [
            "TableName": table["TableName"] ?? "", "TableId": table["TableId"] ?? "", "TableArn": table["TableArn"] ?? "",
            "TableSizeBytes": table["TableSizeBytes"] ?? 0, "KeySchema": table["KeySchema"] ?? [], "TableCreationDateTime": table["CreationDateTime"] ?? 0,
            "ItemCount": table["ItemCount"] ?? 0, "BillingMode": billing,
        ]
        if let throughput = table["ProvisionedThroughput"] as? [String: Any] {
            source["ProvisionedThroughput"] = ["ReadCapacityUnits": throughput["ReadCapacityUnits"] ?? 0, "WriteCapacityUnits": throughput["WriteCapacityUnits"] ?? 0]
        }
        var features: [String: Any] = ["SSEDescription": ["Status": "ENABLED", "SSEType": "AES256"]]
        if let globals = table["GlobalSecondaryIndexes"] { features["GlobalSecondaryIndexes"] = globals }
        if let locals = table["LocalSecondaryIndexes"] { features["LocalSecondaryIndexes"] = locals }
        if let stream = table["StreamSpecification"] { features["StreamDescription"] = stream }
        if let ttl = backup["TimeToLive"] { features["TimeToLiveDescription"] = ttl }
        return ["BackupDetails": backupDetails(backup), "SourceTableDetails": source, "SourceTableFeatureDetails": features]
    }

    /// CreateBackup: the table as it is now, CREATING until the backup is first read.
    mutating func createBackup(_ request: [String: Any], state: SampleDynamoDBState) -> Data {
        let name = request["TableName"] as? String ?? ""
        guard let table = state.tables[name] else { return Self.error("TableNotFoundException", "Table not found: \(name)") }
        let backupName = request["BackupName"] as? String ?? ""
        guard (3...255).contains(backupName.count), backupName.allSatisfy({ $0.isLetter && $0.isASCII || $0.isNumber || "_.-".contains($0) }) else {
            return SampleDynamoDB.validation("1 validation error detected: Value '\(backupName)' at 'backupName' failed to satisfy constraint: "
                + "Member must satisfy regular expression pattern: [a-zA-Z0-9_.-]+")
        }
        let described = table.describe()
        let backup: [String: Any] = [
            "BackupArn": SampleDynamoDB.tableARN(name) + "/backup/" + Self.newID(), "BackupName": backupName,
            "BackupSizeBytes": described["TableSizeBytes"] ?? 0, "BackupStatus": "CREATING", "BackupType": "USER",
            "BackupCreationDateTime": Self.now(), "Table": described, "Items": table.items,
        ]
        backups.append(backup)
        return Self.reply(["BackupDetails": Self.backupDetails(backup)])
    }

    /// The backup with an ARN, AVAILABLE now that it's read.
    private mutating func backup(_ arn: String?) -> Int? {
        guard let index = backups.firstIndex(where: { ($0["BackupArn"] as? String) == arn }) else { return nil }
        if (backups[index]["BackupStatus"] as? String) == "CREATING" { backups[index]["BackupStatus"] = "AVAILABLE" }
        return index
    }

    mutating func describeBackup(_ request: [String: Any]) -> Data {
        let arn = request["BackupArn"] as? String ?? ""
        guard let index = backup(arn) else { return Self.error("BackupNotFoundException", "Backup not found: \(arn)") }
        return Self.reply(["BackupDescription": Self.backupDescription(backups[index])])
    }

    /// ListBackups: a table's or every table's, oldest first, of a type and in a time range, a page at a time.
    mutating func listBackups(_ request: [String: Any]) -> Data {
        for index in backups.indices where (backups[index]["BackupStatus"] as? String) == "CREATING" { backups[index]["BackupStatus"] = "AVAILABLE" }
        var listed = backups.filter { backup in
            let table = backup["Table"] as? [String: Any] ?? [:]
            if let name = request["TableName"] as? String, (table["TableName"] as? String) != name { return false }
            let type = request["BackupType"] as? String ?? "USER"
            if type != "ALL", (backup["BackupType"] as? String) != type { return false }
            let created = backup["BackupCreationDateTime"] as? Double ?? 0
            if let lower = request["TimeRangeLowerBound"] as? Double, created < lower { return false }
            if let upper = request["TimeRangeUpperBound"] as? Double, created >= upper { return false }
            return true
        }
        if let start = request["ExclusiveStartBackupArn"] as? String, let index = listed.firstIndex(where: { ($0["BackupArn"] as? String) == start }) {
            listed = Array(listed[(index + 1)...])
        }
        let limit = request["Limit"] as? Int ?? 100
        let page = listed.prefix(limit)
        var reply: [String: Any] = ["BackupSummaries": page.map { backup -> [String: Any] in
            let table = backup["Table"] as? [String: Any] ?? [:]
            var summary = Self.backupDetails(backup)
            summary["TableName"] = table["TableName"] ?? ""
            summary["TableArn"] = table["TableArn"] ?? ""
            summary["TableId"] = table["TableId"] ?? ""
            return summary
        }]
        if listed.count > limit, let last = page.last { reply["LastEvaluatedBackupArn"] = last["BackupArn"] }
        return Self.reply(reply)
    }

    mutating func deleteBackup(_ request: [String: Any]) -> Data {
        let arn = request["BackupArn"] as? String ?? ""
        guard let index = backups.firstIndex(where: { ($0["BackupArn"] as? String) == arn }) else {
            return Self.error("BackupNotFoundException", "Backup not found: \(arn)")
        }
        guard (backups[index]["BackupStatus"] as? String) != "CREATING" else {
            return Self.error("BackupInUseException", "Backup is being created: \(arn)")
        }
        var removed = backups.remove(at: index)
        removed["BackupStatus"] = "DELETED"
        return Self.reply(["BackupDescription": Self.backupDescription(removed)])
    }

    // MARK: Restores

    /// A table made by a restore: the source's description with the overrides asked for, without what a restore doesn't
    /// carry (its stream, deletion protection), CREATING with its restore in progress until DescribeTable reads it.
    mutating func restore(_ source: [String: Any], items: [[String: Any]], into name: String, summary: [String: Any], request: [String: Any],
                          state: inout SampleDynamoDBState) -> Data {
        guard state.tables[name] == nil else { return Self.error("TableAlreadyExistsException", "Table already exists: \(name)") }
        var table = source
        table["TableName"] = name
        table["TableArn"] = SampleDynamoDB.tableARN(name)
        table["TableId"] = UUID().uuidString.lowercased()
        table["TableStatus"] = "CREATING"
        table["CreationDateTime"] = Self.now()
        table["DeletionProtectionEnabled"] = false
        for field in ["StreamSpecification", "LatestStreamArn", "LatestStreamLabel", "ItemCount", "TableSizeBytes"] { table[field] = nil }
        if let billing = request["BillingModeOverride"] as? String { table["BillingModeSummary"] = ["BillingMode": billing] }
        if let throughput = request["ProvisionedThroughputOverride"] as? [String: Any] {
            table["ProvisionedThroughput"] = ["ReadCapacityUnits": throughput["ReadCapacityUnits"] ?? 0, "WriteCapacityUnits": throughput["WriteCapacityUnits"] ?? 0,
                                              "NumberOfDecreasesToday": 0]
        }
        if let globals = request["GlobalSecondaryIndexOverride"] { table["GlobalSecondaryIndexes"] = Self.indexes(globals, table: name, global: true) }
        if let locals = request["LocalSecondaryIndexOverride"] { table["LocalSecondaryIndexes"] = Self.indexes(locals, table: name, global: false) }
        if let sse = request["SSESpecificationOverride"] as? [String: Any], sse["Enabled"] as? Bool == true {
            table["SSEDescription"] = ["Status": "ENABLED", "SSEType": sse["SSEType"] ?? "KMS",
                                       "KMSMasterKeyArn": sse["KMSMasterKeyId"] ?? "arn:aws:kms:\(SampleDynamoDB.region):\(SampleDynamoDB.accountID):key/aws-dynamodb"]
        }
        var restoring = summary
        restoring["RestoreInProgress"] = true
        table["RestoreSummary"] = restoring
        state.tables[name] = SampleDynamoDBTable(description: table, items: items)
        making.append(name)
        return Self.reply(["TableDescription": state.tables[name]?.describe() ?? [:]])
    }

    mutating func restoreFromBackup(_ request: [String: Any], state: inout SampleDynamoDBState) -> Data {
        let arn = request["BackupArn"] as? String ?? ""
        guard let index = backup(arn) else { return Self.error("BackupNotFoundException", "Backup not found: \(arn)") }
        let found = backups[index]
        let source = found["Table"] as? [String: Any] ?? [:]
        let summary: [String: Any] = ["SourceBackupArn": arn, "SourceTableArn": source["TableArn"] ?? "",
                                      "RestoreDateTime": found["BackupCreationDateTime"] ?? Self.now()]
        return restore(source, items: found["Items"] as? [[String: Any]] ?? [], into: request["TargetTableName"] as? String ?? "", summary: summary,
                       request: request, state: &state)
    }

    /// The window a table can be restored to: from when recovery was turned on (no further back than its period) to five
    /// minutes ago.
    func window(of name: String) -> (earliest: Double, latest: Double)? {
        guard let settings = recovery[name], settings["enabled"] as? Bool == true else { return nil }
        let days = Double(settings["days"] as? Int ?? 35)
        let now = Self.now()
        let earliest = max(settings["since"] as? Double ?? now, now - days * 86_400)
        return (earliest, max(earliest, now - 300))
    }

    mutating func restoreToPointInTime(_ request: [String: Any], state: inout SampleDynamoDBState) -> Data {
        let name = (request["SourceTableName"] as? String) ?? (request["SourceTableArn"] as? String).map { String($0.split(separator: "/").last ?? "") } ?? ""
        guard let table = state.tables[name] else { return Self.error("TableNotFoundException", "Table not found: \(name)") }
        guard let window = window(of: name) else {
            return Self.error("PointInTimeRecoveryUnavailableException", "Point in time recovery is not enabled for table '\(name)'")
        }
        let time = request["UseLatestRestorableTime"] as? Bool == true ? window.latest : request["RestoreDateTime"] as? Double ?? window.latest
        guard time >= window.earliest, time <= window.latest else {
            return Self.error("InvalidRestoreTimeException", "RestoreDateTime must be between EarliestRestorableDateTime and LatestRestorableDateTime")
        }
        let summary: [String: Any] = ["SourceTableArn": SampleDynamoDB.tableARN(name), "RestoreDateTime": time]
        return restore(table.describe(), items: table.items, into: request["TargetTableName"] as? String ?? "", summary: summary, request: request,
                       state: &state)
    }

    /// DescribeContinuousBackups, and UpdateContinuousBackups with `change`.
    mutating func continuousBackups(_ request: [String: Any], state: SampleDynamoDBState, change: [String: Any]?) -> Data {
        let name = request["TableName"] as? String ?? ""
        guard state.tables[name] != nil else { return Self.error("TableNotFoundException", "Table not found: \(name)") }
        if let change {
            let enabled = change["PointInTimeRecoveryEnabled"] as? Bool ?? false
            let days = change["RecoveryPeriodInDays"] as? Int ?? 35
            guard (1...35).contains(days) else {
                return SampleDynamoDB.validation("1 validation error detected: Value '\(days)' at 'pointInTimeRecoverySpecification.recoveryPeriodInDays' "
                    + "failed to satisfy constraint: Member must have value between 1 and 35")
            }
            recovery[name] = enabled ? ["enabled": true, "days": days, "since": Self.now()] : ["enabled": false]
        }
        var description: [String: Any] = ["PointInTimeRecoveryStatus": "DISABLED"]
        if let window = window(of: name) {
            description = ["PointInTimeRecoveryStatus": "ENABLED", "RecoveryPeriodInDays": recovery[name]?["days"] ?? 35,
                           "EarliestRestorableDateTime": window.earliest, "LatestRestorableDateTime": window.latest]
        }
        return Self.reply(["ContinuousBackupsDescription": ["ContinuousBackupsStatus": "ENABLED", "PointInTimeRecoveryDescription": description]])
    }

    // MARK: Exports

    /// ExportTableToPointInTime: IN_PROGRESS until it's first read. A repeated client token answers the same export.
    mutating func export(_ request: [String: Any], state: SampleDynamoDBState) -> Data {
        let arn = request["TableArn"] as? String ?? ""
        let name = String(arn.split(separator: "/").last ?? "")
        guard arn == SampleDynamoDB.tableARN(name), let table = state.tables[name] else { return Self.error("TableNotFoundException", "Table not found: \(arn)") }
        if let token = request["ClientToken"] as? String, let same = exports.first(where: { ($0["ClientToken"] as? String) == token }) {
            return Self.reply(["ExportDescription": Self.public(same)])
        }
        guard window(of: name) != nil else {
            return Self.error("PointInTimeRecoveryUnavailableException", "Point in time recovery is not enabled for table '\(name)'")
        }
        let id = Self.newID()
        var export: [String: Any] = [
            "ExportArn": arn + "/export/" + id, "ExportStatus": "IN_PROGRESS", "StartTime": Self.now(), "TableArn": arn,
            "TableId": table.description["TableId"] ?? "", "S3Bucket": request["S3Bucket"] ?? "", "S3Prefix": request["S3Prefix"] ?? "",
            "S3SseAlgorithm": request["S3SseAlgorithm"] ?? "AES256", "ExportFormat": request["ExportFormat"] ?? "DYNAMODB_JSON",
            "ExportType": request["ExportType"] ?? "FULL_EXPORT", "ExportTime": request["ExportTime"] ?? Self.now(),
            "ClientToken": request["ClientToken"] ?? UUID().uuidString, "_items": table.items,
        ]
        if let owner = request["S3BucketOwner"] { export["S3BucketOwner"] = owner }
        if let key = request["S3SseKmsKeyId"] { export["S3SseKmsKeyId"] = key }
        if let incremental = request["IncrementalExportSpecification"] { export["IncrementalExportSpecification"] = incremental }
        exports.append(export)
        return Self.reply(["ExportDescription": Self.public(export)])
    }

    /// An export as DynamoDB describes it, without what the account keeps for itself.
    static func `public`(_ record: [String: Any]) -> [String: Any] {
        record.filter { !$0.key.hasPrefix("_") }
    }

    /// The export, COMPLETED now that it's read: its files written in the bucket, or FAILED for another bucket.
    private mutating func finish(_ index: Int, state: SampleDynamoDBState) {
        guard (exports[index]["ExportStatus"] as? String) == "IN_PROGRESS" else { return }
        var export = exports[index]
        let bucket = export["S3Bucket"] as? String ?? ""
        export["EndTime"] = Self.now()
        guard bucket == SampleDynamoDB.exportBucket else {
            export["ExportStatus"] = "FAILED"
            export["FailureCode"] = "S3NoSuchBucket"
            export["FailureMessage"] = "The specified bucket does not exist"
            exports[index] = export
            return
        }
        let items = export["_items"] as? [[String: Any]] ?? []
        let prefix = export["S3Prefix"] as? String ?? ""
        let id = String((export["ExportArn"] as? String ?? "").split(separator: "/").last ?? "")
        let folder = (prefix.isEmpty ? "" : (prefix.hasSuffix("/") ? prefix : prefix + "/")) + "AWSDynamoDB/" + id
        let isIon = (export["ExportFormat"] as? String) == "ION"
        let isIncremental = (export["ExportType"] as? String) == "INCREMENTAL_EXPORT"
        let names = state.tables[String((export["TableArn"] as? String ?? "").split(separator: "/").last ?? "")].map(Self.keyNames) ?? []
        let lines = items.map { item -> String in
            if isIon { return SampleDynamoDBIon.line(item) }
            let record: [String: Any] = isIncremental
                ? ["Metadata": ["WriteTimestampMicros": ["N": String(Int64(Self.now() * 1_000_000))]], "Keys": Self.key(of: item, names: names), "NewImage": item]
                : ["Item": item]
            return String(decoding: Self.reply(record), as: UTF8.self)
        }
        let plain = Data((lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")).utf8)
        let data = SampleDynamoDBGzip.stored(plain)
        let dataKey = folder + "/data/" + UUID().uuidString.prefix(26).lowercased().replacingOccurrences(of: "-", with: "") + (isIon ? ".ion.gz" : ".json.gz")
        let md5 = Data(Insecure.MD5.hash(data: data))
        let etag = md5.map { String(format: "%02x", $0) }.joined()
        let filesKey = folder + "/manifest-files.json"
        let file: [String: Any] = ["itemCount": items.count, "md5Checksum": md5.base64EncodedString(), "etag": etag, "dataFileS3Key": dataKey]
        var summary: [String: Any] = [
            "version": "2020-06-30", "exportArn": export["ExportArn"] ?? "", "startTime": Self.iso(export["StartTime"] as? Double),
            "endTime": Self.iso(export["EndTime"] as? Double), "tableArn": export["TableArn"] ?? "", "tableId": export["TableId"] ?? "",
            "exportTime": Self.iso(export["ExportTime"] as? Double), "s3Bucket": bucket, "s3Prefix": prefix,
            "s3SseAlgorithm": export["S3SseAlgorithm"] ?? "AES256", "manifestFilesS3Key": filesKey, "billedSizeBytes": data.count,
            "itemCount": items.count, "outputFormat": export["ExportFormat"] ?? "DYNAMODB_JSON", "exportType": export["ExportType"] ?? "FULL_EXPORT",
        ]
        if isIncremental {
            let spec = export["IncrementalExportSpecification"] as? [String: Any] ?? [:]
            summary["outputView"] = spec["ExportViewType"] ?? "NEW_AND_OLD_IMAGES"
            summary["exportFromTime"] = Self.iso(spec["ExportFromTime"] as? Double)
            summary["exportToTime"] = Self.iso(spec["ExportToTime"] as? Double)
        }
        objects[bucket + "/" + folder + "/_started"] = ""
        objects[bucket + "/" + dataKey] = data.base64EncodedString()
        objects[bucket + "/" + filesKey] = Self.reply(file).base64EncodedString()
        objects[bucket + "/" + folder + "/manifest-summary.json"] = Self.reply(summary).base64EncodedString()
        export["ExportStatus"] = "COMPLETED"
        export["ExportManifest"] = folder + "/manifest-summary.json"
        export["ItemCount"] = items.count
        export["BilledSizeBytes"] = data.count
        export["_items"] = nil
        exports[index] = export
    }

    static func iso(_ seconds: Double?) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date(timeIntervalSince1970: seconds ?? now()))
    }

    mutating func describeExport(_ request: [String: Any], state: SampleDynamoDBState) -> Data {
        let arn = request["ExportArn"] as? String ?? ""
        guard let index = exports.firstIndex(where: { ($0["ExportArn"] as? String) == arn }) else {
            return Self.error("ExportNotFoundException", "Export not found: \(arn)")
        }
        finish(index, state: state)
        return Self.reply(["ExportDescription": Self.public(exports[index])])
    }

    func listExports(_ request: [String: Any]) -> Data {
        let listed = exports.filter { request["TableArn"] == nil || ($0["TableArn"] as? String) == request["TableArn"] as? String }
        let start = (request["NextToken"] as? String).flatMap(Int.init) ?? 0
        let limit = request["MaxResults"] as? Int ?? 25
        let page = listed.dropFirst(start).prefix(limit)
        var reply: [String: Any] = ["ExportSummaries": page.map { ["ExportArn": $0["ExportArn"] ?? "", "ExportStatus": $0["ExportStatus"] ?? "",
                                                                    "ExportType": $0["ExportType"] ?? "FULL_EXPORT"] }]
        if start + page.count < listed.count { reply["NextToken"] = String(start + page.count) }
        return Self.reply(reply)
    }

    // MARK: Imports

    /// ImportTable: the table is made at once (CREATING), and filled from the bucket's objects under the prefix as the
    /// import is first read.
    mutating func importTable(_ request: [String: Any], state: inout SampleDynamoDBState) -> Data {
        let parameters = request["TableCreationParameters"] as? [String: Any] ?? [:]
        let name = parameters["TableName"] as? String ?? ""
        guard state.tables[name] == nil else { return Self.error("ResourceInUseException", "Table already exists: \(name)") }
        if let token = request["ClientToken"] as? String, let same = imports.first(where: { ($0["ClientToken"] as? String) == token }) {
            return Self.reply(["ImportTableDescription": Self.public(same)])
        }
        var created = state
        _ = createTable(parameters, state: &created)
        guard var table = created.tables[name] else { return SampleDynamoDB.validation("TableCreationParameters are required") }
        table.description["TableStatus"] = "CREATING"
        state.tables[name] = table
        making.append(name)
        let id = Self.newID()
        let record: [String: Any] = [
            "ImportArn": SampleDynamoDB.tableARN(name) + "/import/" + id, "ImportStatus": "IN_PROGRESS", "TableArn": SampleDynamoDB.tableARN(name),
            "TableId": table.description["TableId"] ?? "", "ClientToken": request["ClientToken"] ?? UUID().uuidString,
            "S3BucketSource": request["S3BucketSource"] ?? [:], "InputFormat": request["InputFormat"] ?? "DYNAMODB_JSON",
            "InputCompressionType": request["InputCompressionType"] ?? "NONE", "InputFormatOptions": request["InputFormatOptions"] ?? [:],
            "TableCreationParameters": parameters, "StartTime": Self.now(),
            "CloudWatchLogGroupArn": "arn:aws:logs:\(SampleDynamoDB.region):\(SampleDynamoDB.accountID):log-group:/aws-dynamodb/imports:*",
        ]
        imports.append(record)
        return Self.reply(["ImportTableDescription": record])
    }

    /// The import, done now that it's read: every object under the prefix read into the table.
    private mutating func finishImport(_ index: Int, state: inout SampleDynamoDBState) {
        guard (imports[index]["ImportStatus"] as? String) == "IN_PROGRESS" else { return }
        var record = imports[index]
        let source = record["S3BucketSource"] as? [String: Any] ?? [:]
        let bucket = source["S3Bucket"] as? String ?? ""
        let prefix = source["S3KeyPrefix"] as? String ?? ""
        let name = String((record["TableArn"] as? String ?? "").split(separator: "/").last ?? "")
        let format = record["InputFormat"] as? String ?? "DYNAMODB_JSON"
        let csv = (record["InputFormatOptions"] as? [String: Any])?["Csv"] as? [String: Any] ?? [:]
        var processed = 0, imported = 0, errors = 0, size = 0
        let keys = objects.keys.filter { $0.hasPrefix(bucket + "/" + prefix) }.sorted()
        for key in keys {
            guard let data = objects[key].flatMap({ Data(base64Encoded: $0) }), !data.isEmpty else { continue }
            size += data.count
            var items: [[String: Any]] = []
            if format == "CSV" {
                let (parsed, bad) = Self.csvItems(data, options: csv, table: state.tables[name])
                items = parsed
                errors += bad
                processed += parsed.count + bad
            } else if let records = try? DynamoDBExportData.records(in: data, name: key) {
                processed += records.count
                for item in records.compactMap(\.currentItem) {
                    if let object = try? JSONSerialization.jsonObject(with: Data(DynamoDBJSON.text(item).utf8)) as? [String: Any] { items.append(object) }
                }
                errors += records.count - items.count
            } else {
                // A file that isn't DynamoDB JSON (Amazon Ion here): its lines are errors in the import's log.
                let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").count
                processed += lines
                errors += lines
            }
            for item in items where Self.store(item, in: name, state: &state) == nil { imported += 1 }
        }
        record["ImportStatus"] = "COMPLETED"
        record["EndTime"] = Self.now()
        record["ProcessedItemCount"] = processed
        record["ImportedItemCount"] = imported
        record["ErrorCount"] = errors
        record["ProcessedSizeBytes"] = size
        imports[index] = record
    }

    /// A CSV file's items: the header (or the columns named) names the attributes, every value a string but the keys,
    /// typed as the table says. Returns them and how many rows didn't read.
    static func csvItems(_ data: Data, options: [String: Any], table: SampleDynamoDBTable?) -> ([[String: Any]], Int) {
        let delimiter = (options["Delimiter"] as? String).flatMap(\.first) ?? ","
        var rows = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map { $0.split(separator: delimiter, omittingEmptySubsequences: false).map(String.init) }
        var header = options["HeaderList"] as? [String] ?? []
        if header.isEmpty, !rows.isEmpty { header = rows.removeFirst() }
        let types = Dictionary((table?.description["AttributeDefinitions"] as? [[String: Any]] ?? []).compactMap { definition -> (String, String)? in
            guard let name = definition["AttributeName"] as? String, let type = definition["AttributeType"] as? String else { return nil }
            return (name, type)
        }, uniquingKeysWith: { first, _ in first })
        var items: [[String: Any]] = []
        var bad = 0
        for row in rows {
            guard row.count == header.count else { bad += 1; continue }
            var item: [String: Any] = [:]
            for (name, value) in zip(header, row) where !value.isEmpty {
                item[name] = [types[name] ?? "S": value]
            }
            items.append(item)
        }
        return (items, bad)
    }

    mutating func describeImport(_ request: [String: Any], state: inout SampleDynamoDBState) -> Data {
        let arn = request["ImportArn"] as? String ?? ""
        guard let index = imports.firstIndex(where: { ($0["ImportArn"] as? String) == arn }) else {
            return Self.error("ImportNotFoundException", "Import not found: \(arn)")
        }
        finishImport(index, state: &state)
        return Self.reply(["ImportTableDescription": imports[index]])
    }

    func listImports(_ request: [String: Any]) -> Data {
        let listed = imports.filter { request["TableArn"] == nil || ($0["TableArn"] as? String) == request["TableArn"] as? String }
        let start = (request["NextToken"] as? String).flatMap(Int.init) ?? 0
        let limit = request["PageSize"] as? Int ?? 25
        let page = listed.dropFirst(start).prefix(limit)
        var reply: [String: Any] = ["ImportSummaryList": page.map { record -> [String: Any] in
            var summary: [String: Any] = [:]
            for field in ["ImportArn", "ImportStatus", "TableArn", "S3BucketSource", "CloudWatchLogGroupArn", "InputFormat", "StartTime", "EndTime"] {
                summary[field] = record[field]
            }
            return summary
        }]
        if start + page.count < listed.count { reply["NextToken"] = String(start + page.count) }
        return Self.reply(reply)
    }

    // MARK: Amazon S3

    /// GetObject and ListObjectsV2 on the objects the exports wrote. The target is
    /// `DynamoDBS3Reader.exchangeTarget`'s: "GetObject bucket/key", "ListObjectsV2 bucket/?list-type=2&prefix=…".
    static func s3(_ target: String, state: inout SampleDynamoDBState) -> Data? {
        let objects = SampleDynamoDBData(state: state).objects
        let parts = target.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let path = parts[1]
        let pathPart = path.split(separator: "?", maxSplits: 1).map(String.init)
        let location = pathPart.first ?? ""
        switch parts[0] {
        case DynamoDBS3Reader.getObject:
            return objects[location].flatMap { Data(base64Encoded: $0) } ?? Data()
        case DynamoDBS3Reader.listObjectsV2:
            let bucket = String(location.split(separator: "/").first ?? "")
            var components = URLComponents()
            components.percentEncodedQuery = pathPart.count > 1 ? pathPart[1] : nil
            let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
            let prefix = query["prefix"] ?? ""
            let keys = objects.keys.filter { $0.hasPrefix(bucket + "/" + prefix) }.map { String($0.dropFirst(bucket.count + 1)) }.sorted()
            var contents: [String] = []
            var common: Set<String> = []
            for key in keys {
                if let delimiter = query["delimiter"], !delimiter.isEmpty, let range = key.dropFirst(prefix.count).range(of: delimiter) {
                    common.insert(String(key[..<range.upperBound]))
                    continue
                }
                let size = objects[bucket + "/" + key].flatMap { Data(base64Encoded: $0)?.count } ?? 0
                contents.append("<Contents><Key>\(xml(key))</Key><LastModified>\(iso(now()))</LastModified><ETag>&quot;\(size)&quot;</ETag>"
                    + "<Size>\(size)</Size><StorageClass>STANDARD</StorageClass></Contents>")
            }
            let prefixes = common.sorted().map { "<CommonPrefixes><Prefix>\(xml($0))</Prefix></CommonPrefixes>" }
            let text = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">"
                + "<Name>\(xml(bucket))</Name><Prefix>\(xml(prefix))</Prefix><KeyCount>\(contents.count + prefixes.count)</KeyCount>"
                + "<MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated>" + contents.joined() + prefixes.joined() + "</ListBucketResult>"
            return Data(text.utf8)
        default:
            return nil
        }
    }

    static func xml(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}

/// Gzip as the made-up account's exports write it: the data stored in deflate's uncompressed blocks, which any gzip
/// reader reads.
nonisolated enum SampleDynamoDBGzip {
    static func stored(_ data: Data) -> Data {
        var out = Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF])
        let bytes = [UInt8](data)
        var offset = 0
        repeat {
            let count = min(65_535, bytes.count - offset)
            let isLast = offset + count >= bytes.count
            out.append(isLast ? 1 : 0)
            out.append(contentsOf: [UInt8(count & 0xFF), UInt8(count >> 8), UInt8(~count & 0xFF), UInt8((~count >> 8) & 0xFF)])
            out.append(contentsOf: bytes[offset..<(offset + count)])
            offset += count
        } while offset < bytes.count
        let crc = SampleDynamoDBCRC32.checksum(data)
        let size = UInt32(truncatingIfNeeded: bytes.count)
        for value in [crc, size] {
            out.append(contentsOf: [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)])
        }
        return out
    }
}

/// An item as a line of an Amazon Ion export: `$ion_1_0 {Item:{…}}`, sets annotated as DynamoDB writes them.
nonisolated enum SampleDynamoDBIon {
    static func line(_ item: [String: Any]) -> String {
        "$ion_1_0 {Item:" + map(item) + "}"
    }

    static func map(_ item: [String: Any]) -> String {
        "{" + item.keys.sorted().map { quoted($0) + ":" + value(item[$0]) }.joined(separator: ",") + "}"
    }

    static func quoted(_ text: String) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: [text], options: [.fragmentsAllowed])) ?? Data(), as: UTF8.self)
            .dropFirst().dropLast().description
    }

    static func value(_ value: Any?) -> String {
        guard let typed = value as? [String: Any], let (type, inner) = typed.first else { return "null" }
        switch type {
        case "S": return quoted(inner as? String ?? "")
        case "N": return (inner as? String).map { $0.contains(".") ? $0 : $0 + "." } ?? "0."
        case "B": return "{{" + (inner as? String ?? "") + "}}"
        case "BOOL": return (inner as? Bool) == true ? "true" : "false"
        case "NULL": return "null"
        case "SS": return "$dynamodb_SS::[" + (inner as? [String] ?? []).map(quoted).joined(separator: ",") + "]"
        case "NS": return "$dynamodb_NS::[" + (inner as? [String] ?? []).map { $0.contains(".") ? $0 : $0 + "." }.joined(separator: ",") + "]"
        case "BS": return "$dynamodb_BS::[" + (inner as? [String] ?? []).map { "{{" + $0 + "}}" }.joined(separator: ",") + "]"
        case "L": return "[" + (inner as? [Any] ?? []).map(Self.value).joined(separator: ",") + "]"
        case "M": return map(inner as? [String: Any] ?? [:])
        default: return "null"
        }
    }
}
#endif
