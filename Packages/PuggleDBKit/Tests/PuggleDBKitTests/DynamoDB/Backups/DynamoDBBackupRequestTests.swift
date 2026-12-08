import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB backups, restores, exports and imports")
struct DynamoDBBackupRequestTests {
    private func body(_ request: some DynamoDBRequest) throws -> NSDictionary {
        try #require(DynamoDBUnitTest.object(try request.body()))
    }

    private func json(_ text: String) throws -> NSDictionary {
        try #require(DynamoDBUnitTest.object(text))
    }

    @Test("Backups: CreateBackup's name and table, ListBackups asking for every type with a time range, and the backup read back from its details: catches ListBackups listing only USER backups")
    func backups() throws {
        #expect(try body(DynamoDBCreateBackupRequest(tableName: "orders", backupName: "orders-1")) == json(#"{"TableName":"orders","BackupName":"orders-1"}"#))
        let list = DynamoDBListBackupsRequest(tableName: "orders", limit: 10, createdAfter: Date(timeIntervalSince1970: 1_700_000_000),
                                              createdBefore: Date(timeIntervalSince1970: 1_700_000_000.5), exclusiveStartBackupARN: "arn:b")
        #expect(try body(list) == json("""
            {"TableName":"orders","Limit":10,"TimeRangeLowerBound":1700000000,"TimeRangeUpperBound":1700000000.5,"BackupType":"ALL",
             "ExclusiveStartBackupArn":"arn:b"}
            """))
        #expect(try body(DynamoDBListBackupsRequest()) == json(#"{"BackupType":"ALL"}"#))
        let created = try DynamoDBCreateBackupRequest.response(from: Data("""
            {"BackupDetails":{"BackupArn":"arn:aws:dynamodb:us-east-1:123456789012:table/orders/backup/01","BackupName":"orders-1",
             "BackupStatus":"CREATING","BackupType":"USER","BackupCreationDateTime":1700000000.123}}
            """.utf8))
        #expect(created.backupName == "orders-1" && created.backupStatus == "CREATING" && !created.isAvailable && created.isDeletable)
        #expect(created.creationDateTime == Date(timeIntervalSince1970: 1_700_000_000.123))
        let page = try DynamoDBListBackupsRequest.response(from: Data("""
            {"BackupSummaries":[{"TableName":"orders","BackupArn":"arn:1","BackupName":"a","BackupStatus":"AVAILABLE","BackupType":"AWS_BACKUP",
             "BackupSizeBytes":2048}],"LastEvaluatedBackupArn":"arn:1"}
            """.utf8))
        #expect(page.backups.count == 1 && page.lastEvaluatedBackupARN == "arn:1")
        #expect(page.backups[0].type == .awsBackup && !page.backups[0].isDeletable && page.backups[0].sizeBytes == 2048)
    }

    @Test("DescribeBackup tells the table as it was: keys, billing, indexes, stream, time to live and encryption")
    func describeBackup() throws {
        let description = try DynamoDBDescribeBackupRequest.response(from: Data("""
            {"BackupDescription":{"BackupDetails":{"BackupArn":"arn:b","BackupName":"nightly","BackupStatus":"AVAILABLE","BackupType":"SYSTEM"},
             "SourceTableDetails":{"TableName":"orders","TableArn":"arn:t","TableId":"id-1","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"}],
              "BillingMode":"PROVISIONED","ProvisionedThroughput":{"ReadCapacityUnits":5,"WriteCapacityUnits":4},"ItemCount":6},
             "SourceTableFeatureDetails":{"GlobalSecondaryIndexes":[{"IndexName":"by-status","KeySchema":[{"AttributeName":"status","KeyType":"HASH"}],
               "Projection":{"ProjectionType":"ALL"}}],"StreamDescription":{"StreamEnabled":true,"StreamViewType":"NEW_IMAGE"},
              "TimeToLiveDescription":{"TimeToLiveStatus":"ENABLED","AttributeName":"expires"},"SSEDescription":{"Status":"ENABLED","SSEType":"KMS"}}}}
            """.utf8))
        #expect(description.backup.tableName == "orders" && description.backup.tableARN == "arn:t" && description.backup.type == .system)
        #expect(description.keySchema.map(\.attributeName) == ["pk"] && description.billingMode == "PROVISIONED")
        #expect(description.provisionedThroughput?.writeCapacityUnits == 4 && description.itemCount == 6)
        #expect(description.globalSecondaryIndexes.map(\.indexName) == ["by-status"])
        #expect(description.streamViewType == "NEW_IMAGE" && description.timeToLiveAttribute == "expires" && description.encryptionType == "KMS")
    }

    @Test("Point-in-time recovery: turned on with a period, off without one, and its window read back: catches a period sent while turning it off, which AWS refuses")
    func pointInTimeRecovery() throws {
        #expect(try body(DynamoDBUpdateContinuousBackupsRequest(tableName: "orders", isEnabled: true, recoveryPeriodInDays: 7)) == json("""
            {"TableName":"orders","PointInTimeRecoverySpecification":{"PointInTimeRecoveryEnabled":true,"RecoveryPeriodInDays":7}}
            """))
        #expect(try body(DynamoDBUpdateContinuousBackupsRequest(tableName: "orders", isEnabled: false, recoveryPeriodInDays: 7)) == json("""
            {"TableName":"orders","PointInTimeRecoverySpecification":{"PointInTimeRecoveryEnabled":false}}
            """))
        let backups = try DynamoDBDescribeContinuousBackupsRequest.response(from: Data("""
            {"ContinuousBackupsDescription":{"ContinuousBackupsStatus":"ENABLED","PointInTimeRecoveryDescription":{"PointInTimeRecoveryStatus":"ENABLED",
             "RecoveryPeriodInDays":7,"EarliestRestorableDateTime":1700000000,"LatestRestorableDateTime":1700003600}}}
            """.utf8))
        #expect(backups.isEnabled && backups.recoveryPeriodInDays == 7)
        #expect(backups.latestRestorableDateTime?.timeIntervalSince(try #require(backups.earliestRestorableDateTime)) == 3600)
        #expect(throws: DynamoDBError.self) { try DynamoDBDescribeContinuousBackupsRequest.response(from: Data("{}".utf8)) }
    }

    @Test("Restores send only the overrides chosen: billing with the table's and each index's capacity, the indexes kept, and the encryption; to a time or the latest, by name or by ARN: catches a provisioned restore with no capacity for an index")
    func restores() throws {
        let gsi = DynamoDBRestoreIndex(indexName: "by-status", keySchema: [DynamoDBKeyElement(attributeName: "status", keyType: .hash)],
                                       projection: DynamoDBProjection(projectionType: .include, nonKeyAttributes: ["total"]))
        let lsi = DynamoDBRestoreIndex(indexName: "by-total", keySchema: [DynamoDBKeyElement(attributeName: "pk", keyType: .hash),
                                                                          DynamoDBKeyElement(attributeName: "total", keyType: .range)],
                                       projection: DynamoDBProjection(projectionType: .keysOnly))
        let overrides = DynamoDBRestoreOverrides(billingMode: "PROVISIONED", provisionedThroughput: DynamoDBProvisionedThroughput(readCapacityUnits: 10,
                                                                                                                                  writeCapacityUnits: 2),
                                                 globalSecondaryIndexes: [gsi], localSecondaryIndexes: [lsi], encryption: .customerManagedKey("alias/pug"))
        #expect(try body(DynamoDBRestoreTableFromBackupRequest(targetTableName: "orders-restored", backupARN: "arn:b", overrides: overrides)) == json("""
            {"TargetTableName":"orders-restored","BackupArn":"arn:b","BillingModeOverride":"PROVISIONED",
             "ProvisionedThroughputOverride":{"ReadCapacityUnits":10,"WriteCapacityUnits":2},
             "GlobalSecondaryIndexOverride":[{"IndexName":"by-status","KeySchema":[{"AttributeName":"status","KeyType":"HASH"}],
               "Projection":{"ProjectionType":"INCLUDE","NonKeyAttributes":["total"]},"ProvisionedThroughput":{"ReadCapacityUnits":5,"WriteCapacityUnits":5}}],
             "LocalSecondaryIndexOverride":[{"IndexName":"by-total","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"total","KeyType":"RANGE"}],
               "Projection":{"ProjectionType":"KEYS_ONLY"}}],
             "SSESpecificationOverride":{"Enabled":true,"SSEType":"KMS","KMSMasterKeyId":"alias/pug"}}
            """))
        #expect(try body(DynamoDBRestoreTableFromBackupRequest(targetTableName: "t", backupARN: "arn:b")) == json(#"{"TargetTableName":"t","BackupArn":"arn:b"}"#))
        #expect(try body(DynamoDBRestoreTableToPointInTimeRequest(sourceTableName: "orders", targetTableName: "t")) == json("""
            {"SourceTableName":"orders","TargetTableName":"t","UseLatestRestorableTime":true}
            """))
        let elsewhere = DynamoDBRestoreTableToPointInTimeRequest(sourceTableARN: "arn:aws:dynamodb:us-east-1:1:table/orders", targetTableName: "t",
                                                                 restoreDateTime: Date(timeIntervalSince1970: 1_700_000_000),
                                                                 overrides: DynamoDBRestoreOverrides(billingMode: "PAY_PER_REQUEST", encryption: .ownedByDynamoDB))
        #expect(try body(elsewhere) == json("""
            {"SourceTableArn":"arn:aws:dynamodb:us-east-1:1:table/orders","TargetTableName":"t","RestoreDateTime":1700000000,
             "BillingModeOverride":"PAY_PER_REQUEST","SSESpecificationOverride":{"Enabled":false}}
            """))
        let table = try DynamoDBRestoreTableFromBackupRequest.response(from: Data("""
            {"TableDescription":{"TableName":"t","TableStatus":"CREATING","RestoreSummary":{"SourceBackupArn":"arn:b","RestoreDateTime":1700000000,
             "RestoreInProgress":true}}}
            """.utf8))
        #expect(table.tableStatus == "CREATING" && DynamoDBRestoreSummary(table)?.isInProgress == true)
        #expect(DynamoDBStatusWaiter.waitingFor(table) == ["the table is CREATING", "the restore is still running"])
    }

    @Test("Exports to Amazon S3: a full export at a time with SSE-KMS, an incremental one with its window and view, the client token every time, and the description read back with its manifest: catches ExportTime sent with an incremental export")
    func exports() throws {
        let full = DynamoDBExportTableRequest(tableARN: "arn:t", settings: DynamoDBExportSettings(
            destination: DynamoDBS3Location(bucket: "pug-exports", key: "nightly/"), bucketOwner: "123456789012", encryption: .kms("alias/pug"),
            exportTime: Date(timeIntervalSince1970: 1_700_000_000)), clientToken: "token-1")
        #expect(try body(full) == json("""
            {"TableArn":"arn:t","ClientToken":"token-1","S3Bucket":"pug-exports","S3BucketOwner":"123456789012","S3Prefix":"nightly/",
             "S3SseAlgorithm":"KMS","S3SseKmsKeyId":"alias/pug","ExportFormat":"DYNAMODB_JSON","ExportType":"FULL_EXPORT","ExportTime":1700000000}
            """))
        let settings = DynamoDBExportSettings(destination: DynamoDBS3Location(bucket: "pug-exports"), encryption: .s3Managed, format: .ion,
                                              type: .incremental, exportTime: Date(), incrementalFrom: Date(timeIntervalSince1970: 1_700_000_000),
                                              incrementalTo: Date(timeIntervalSince1970: 1_700_003_600), incrementalView: "NEW_IMAGE")
        #expect(settings.problem == nil)
        #expect(try body(DynamoDBExportTableRequest(tableARN: "arn:t", settings: settings, clientToken: "token-2")) == json("""
            {"TableArn":"arn:t","ClientToken":"token-2","S3Bucket":"pug-exports","S3SseAlgorithm":"AES256","ExportFormat":"ION",
             "ExportType":"INCREMENTAL_EXPORT","IncrementalExportSpecification":{"ExportFromTime":1700000000,"ExportToTime":1700003600,
             "ExportViewType":"NEW_IMAGE"}}
            """))
        var short = settings
        short.incrementalTo = Date(timeIntervalSince1970: 1_700_000_600)
        #expect(short.problem == "An incremental export covers at least 15 minutes and at most 24 hours.")
        #expect(DynamoDBExportSettings(destination: DynamoDBS3Location(bucket: "Pug_Exports")).problem != nil)
        #expect(UUID(uuidString: DynamoDBExportTableRequest(tableARN: "arn:t", settings: settings).clientToken) != nil)

        let export = try DynamoDBDescribeExportRequest.response(from: Data("""
            {"ExportDescription":{"ExportArn":"arn:aws:dynamodb:us-east-1:1:table/orders/export/01693685827463-2d8752fd","ExportStatus":"COMPLETED",
             "TableArn":"arn:aws:dynamodb:us-east-1:1:table/orders","S3Bucket":"pug-exports","S3Prefix":"nightly",
             "ExportManifest":"nightly/AWSDynamoDB/01693685827463-2d8752fd/manifest-summary.json","ItemCount":6,"ExportType":"FULL_EXPORT"}}
            """.utf8))
        #expect(export.exportID == "01693685827463-2d8752fd" && export.tableName == "orders" && !export.isInProgress && export.itemCount == 6)
        #expect(export.manifestLocation == DynamoDBS3Location(bucket: "pug-exports", key: "nightly/AWSDynamoDB/01693685827463-2d8752fd/manifest-summary.json"))
        var running = export
        running.exportManifest = nil
        #expect(running.manifestLocation?.key == "nightly/AWSDynamoDB/01693685827463-2d8752fd/manifest-summary.json")
        #expect(DynamoDBImportSettings.source(of: export) == DynamoDBS3Location(bucket: "pug-exports", key: "nightly/AWSDynamoDB/01693685827463-2d8752fd/data/"))
        let page = try DynamoDBListExportsRequest.response(from: Data(#"{"ExportSummaries":[{"ExportArn":"arn:e","ExportStatus":"IN_PROGRESS"}],"NextToken":"n"}"#.utf8))
        #expect(page.exports.map(\.isInProgress) == [true] && page.nextToken == "n")
        #expect(try body(DynamoDBListExportsRequest(tableARN: "arn:t")) == json(#"{"TableArn":"arn:t","MaxResults":25}"#))
    }

    @Test("Imports from Amazon S3: the source, format, CSV options and compression, and the new table with its global indexes but never local ones: catches LocalSecondaryIndexes, which ImportTable doesn't take")
    func imports() throws {
        let shape = DynamoDBTableShape(keySchema: [DynamoDBKeyElement(attributeName: "pk", keyType: .hash)],
                                       attributeDefinitions: [DynamoDBAttributeDefinition(attributeName: "pk", attributeType: .string),
                                                              DynamoDBAttributeDefinition(attributeName: "unused", attributeType: .number)])
        let settings = DynamoDBImportSettings(source: DynamoDBS3Location(bucket: "pug-imports", key: "orders/"), format: .csv, compression: "GZIP",
                                              csvDelimiter: ";", csvHeader: ["pk", "total"], tableName: "orders-imported", shape: shape)
        #expect(settings.problem == nil)
        #expect(try body(DynamoDBImportTableRequest(settings: settings, clientToken: "token-3")) == json("""
            {"ClientToken":"token-3","S3BucketSource":{"S3Bucket":"pug-imports","S3KeyPrefix":"orders/"},"InputFormat":"CSV",
             "InputFormatOptions":{"Csv":{"Delimiter":";","HeaderList":["pk","total"]}},"InputCompressionType":"GZIP",
             "TableCreationParameters":{"TableName":"orders-imported","AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"}],
              "KeySchema":[{"AttributeName":"pk","KeyType":"HASH"}],"BillingMode":"PAY_PER_REQUEST"}}
            """))
        let described = try DynamoDBDescribeImportRequest.response(from: Data("""
            {"ImportTableDescription":{"ImportArn":"arn:i","ImportStatus":"COMPLETED","TableArn":"arn:aws:dynamodb:us-east-1:1:table/orders-imported",
             "ProcessedItemCount":6,"ImportedItemCount":5,"ErrorCount":1,"S3BucketSource":{"S3Bucket":"pug-imports","S3KeyPrefix":"orders/"}}}
            """.utf8))
        #expect(described.tableName == "orders-imported" && described.importedItemCount == 5 && described.errorCount == 1 && !described.isInProgress)
        #expect(described.s3Bucket == "pug-imports")
        var bad = settings
        bad.csvDelimiter = "#"
        #expect(bad.problem != nil)

        // A table like one with a local index: the index and its sort key's attribute are left out.
        let withLocal = try DynamoDBDescribeTableRequest.response(from: Data("""
            {"Table":{"TableName":"orders","TableStatus":"ACTIVE","BillingModeSummary":{"BillingMode":"PAY_PER_REQUEST"},
             "KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"sk","KeyType":"RANGE"}],
             "AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"},{"AttributeName":"sk","AttributeType":"S"},{"AttributeName":"total","AttributeType":"N"}],
             "LocalSecondaryIndexes":[{"IndexName":"by-total","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"total","KeyType":"RANGE"}],
              "Projection":{"ProjectionType":"ALL"}}]}}
            """.utf8))
        let like = DynamoDBImportSettings(source: DynamoDBS3Location(bucket: "pug-imports"), tableName: "orders-2", shape: DynamoDBTableShape(withLocal))
        #expect(try body(DynamoDBImportTableRequest(settings: like, clientToken: "token-4")) == json("""
            {"ClientToken":"token-4","S3BucketSource":{"S3Bucket":"pug-imports"},"InputFormat":"DYNAMODB_JSON","InputCompressionType":"NONE",
             "TableCreationParameters":{"TableName":"orders-2","AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"},{"AttributeName":"sk","AttributeType":"S"}],
              "KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"sk","KeyType":"RANGE"}],"BillingMode":"PAY_PER_REQUEST"}}
            """))
    }

    @Test("Backup names: DynamoDB's rules, a name made from the table and the time, and which names are a backup task's own: catches a task deleting a backup someone named")
    func names() {
        #expect(DynamoDBBackupSummary.problem(withName: "ok") != nil)
        #expect(DynamoDBBackupSummary.problem(withName: "orders backup") != nil)
        #expect(DynamoDBBackupSummary.problem(withName: "orders-backup_1.0") == nil)
        let name = DynamoDBBackupSummary.suggestedName(for: "pug orders", at: TaskTest.runTime, calendar: TaskTest.newYork)
        #expect(name == "pug-orders-2026-11-28-0300")
        #expect(DynamoDBBackupSummary.problem(withName: name) == nil)
        #expect(DynamoDBBackupTask.isTaskBackup(name, of: "pug orders"))
        #expect(!DynamoDBBackupTask.isTaskBackup("pug-orders-before-launch", of: "pug orders"))
        #expect(!DynamoDBBackupTask.isTaskBackup("pug-orders-2026-11-28-0300", of: "pug"))
        #expect(DynamoDBS3Location("s3://pug-exports/nightly/a") == DynamoDBS3Location(bucket: "pug-exports", key: "nightly/a"))
        #expect(DynamoDBS3Location("pug-exports") == DynamoDBS3Location(bucket: "pug-exports"))
        #expect(DynamoDBS3Location("s3://") == nil)
        #expect(DynamoDBS3Location(bucket: "b", key: "x").appending("y").key == "x/y")
    }
}
