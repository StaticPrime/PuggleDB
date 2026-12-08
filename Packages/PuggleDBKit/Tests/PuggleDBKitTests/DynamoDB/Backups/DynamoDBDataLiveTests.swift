@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// The Data area's Kit against the local DynamoDB stand-in as a live run runs it (the README's Tests), through PuggleDB's own client with
/// AWS's hosts sent to the stand-in's front: on-demand backups, restores to a new table with overrides and the
/// checklist of what they don't carry, point-in-time recovery and a restore to its latest time, exports to Amazon S3 read
/// back through the manifest with `DynamoDBS3Reader`, imports from Amazon S3, and the copy, export and import jobs. Each
/// wait goes through `DynamoDBStatusWaiter`, as the run makes tables, restores and imports CREATING for a second.
@Suite("Live: DynamoDB backups, restores, Amazon S3 and transfers through the stand-in", .enabled(if: DynamoDBLive.isAvailable), .serialized,
       .timeLimit(.minutes(3)))
struct DynamoDBDataLiveTests {
    typealias Support = DynamoDBStandInTestSupport

    /// Runs `body` with a session on the run's account, its AWS hosts (DynamoDB's and Amazon S3's) going to the front.
    static func withSession<T>(_ body: (DynamoDBSession) async throws -> T) async throws -> T {
        let front = try #require(DynamoDBLive.awsURL.flatMap(URL.init(string:)))
        let keys = try #require(DynamoDBLive.credentials)
        return try await AWSTestHooks.withShared(aws: front, hosts: [:]) {
            var connector = DynamoDBConnector()
            connector.credentialsProvider = { _ in AWSStaticCredentialsProvider(keys, accountID: DynamoDBLive.account) }
            let profile = DynamoDBProfile(name: "Data live", deployment: .aws, region: DynamoDBLive.region, maxAttempts: 3)
            let session = try await connector.connect(profile: profile, secrets: ConnectionSecrets())
            do {
                let result = try await body(session)
                await session.close()
                return result
            } catch {
                await session.close()
                throw error
            }
        }
    }

    /// A waiter that reads often: the run's statuses change after a second.
    static func waiter(_ session: DynamoDBSession) -> DynamoDBStatusWaiter {
        var waiter = DynamoDBStatusWaiter(client: session.client)
        waiter.intervals = [.milliseconds(250)]
        return waiter
    }

    /// Deletes the tables, however the test ended.
    static func delete(_ tables: [String]) async {
        guard let url = DynamoDBLive.awsURL, let keys = DynamoDBLive.credentials else { return }
        for table in tables {
            _ = try? await Support.send(url, "DeleteTable", ["TableName": .string(table)], credentials: keys)
        }
    }

    /// Runs `body`, then deletes the tables, however `body` ended.
    static func cleaning(_ tables: [String], _ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            await delete(tables)
            throw error
        }
        await delete(tables)
    }

    /// Writes `count` items ("pug#1"…) into a table keyed by `pk`, with the import job.
    static func fill(_ table: String, count: Int, session: DynamoDBSession) async throws {
        let lines = (1...count).map { #"{"pk":"pug#\#($0)","n":\#($0),"tags":["a","b"]}"# }.joined(separator: "\n")
        let report = try await DynamoDBImportJob(input: .text(lines), tableName: table, format: .plainJSON).run(on: session)
        #expect(report.documents == count && report.failed == 0, "\(report)")
    }

    /// How many items a table has, read with the export job.
    static func count(_ table: String, session: DynamoDBSession) async throws -> Int {
        try await DynamoDBExportJob(source: .table(table), destination: .text).run(on: session).documents
    }

    @Test("Back up a table, wait until the backup is AVAILABLE, list and describe it, restore it to a new table on provisioned capacity, wait until the restore is done, read what the restore doesn't carry and set point-in-time recovery again: catches a restore read before it's ACTIVE")
    func backupAndRestore() async throws {
        let source = try await DynamoDBLive.makeTable("data-backup")
        let restored = DynamoDBLive.tableName("data-restored")
        try await Self.cleaning([source, restored]) {
            try await Self.withSession { session in
                let client = session.client
                let waiter = Self.waiter(session)
                try await Self.fill(source, count: 5, session: session)
                _ = try await client.send(DynamoDBUpdateContinuousBackupsRequest(tableName: source, isEnabled: true, recoveryPeriodInDays: 7))
                _ = try await waiter.pointInTimeRecovery(of: source, enabled: true)

                let made = try await client.send(DynamoDBCreateBackupRequest(tableName: source, backupName: "dd-data-live"))
                let available = try await waiter.backupAvailable(made.backupARN)
                #expect(available.backup.backupStatus == "AVAILABLE" && available.keySchema.first?.attributeName == "pk", "\(available)")
                let listed = try await client.send(DynamoDBListBackupsRequest(tableName: source))
                #expect(listed.backups.contains { $0.backupARN == made.backupARN }, "\(listed.backups.map(\.backupName))")

                let capacity = DynamoDBProvisionedThroughput(readCapacityUnits: 3, writeCapacityUnits: 2)
                let overrides = DynamoDBRestoreOverrides(billingMode: "PROVISIONED", provisionedThroughput: capacity)
                let started = try await client.send(DynamoDBRestoreTableFromBackupRequest(targetTableName: restored, backupARN: made.backupARN, overrides: overrides))
                #expect(started.tableStatus == "CREATING" || DynamoDBRestoreSummary(started)?.isInProgress == true, "\(started.tableStatus)")
                let ready = try await waiter.tableReady(restored)
                // A provisioned table's description may leave BillingModeSummary out, as AWS does.
                #expect(ready.tableStatus == "ACTIVE" && (ready.billingMode ?? "PROVISIONED") == "PROVISIONED"
                            && ready.provisionedThroughput?.readCapacityUnits == 3 && ready.provisionedThroughput?.writeCapacityUnits == 2,
                        "\(ready.tableStatus) \(String(describing: ready.billingMode)) \(String(describing: ready.provisionedThroughput))")
                #expect(DynamoDBRestoreSummary(ready)?.sourceBackupARN == made.backupARN)
                #expect(try await Self.count(restored, session: session) == 5)

                let sourceTable = try await client.send(DynamoDBDescribeTableRequest(tableName: source))
                let checklist = await DynamoDBRestoreChecklist.read(sourceTable: source, table: sourceTable, backup: available, client: client)
                #expect(checklist.entries.map(\.setting) == DynamoDBRestoreChecklist.Setting.allCases, "\(checklist.entries.map(\.setting))")
                let recovery = checklist.entries.first { $0.setting == .pointInTimeRecovery }
                #expect(recovery?.needsAttention == true && recovery?.canReapply == true, "\(String(describing: recovery))")
                let results = await checklist.reapply([.pointInTimeRecovery], to: restored, client: client, waiter: waiter)
                #expect(results[.pointInTimeRecovery] == .some(nil), "\(results)")
                let after = try await client.send(DynamoDBDescribeContinuousBackupsRequest(tableName: restored))
                #expect(after.isEnabled && after.recoveryPeriodInDays == 7, "\(after)")

                let taken = await #expect(throws: DynamoDBError.self) {
                    try await client.send(DynamoDBRestoreTableFromBackupRequest(targetTableName: restored, backupARN: made.backupARN))
                }
                #expect(taken?.code == "TableAlreadyExistsException", "\(String(describing: taken))")
                _ = try await client.send(DynamoDBDeleteBackupRequest(backupARN: made.backupARN))
            }
        }
    }

    @Test("Turn on point-in-time recovery, read its window, restore to the latest restorable time and wait for the new table: catches the window or the restore's time read wrong")
    func pointInTime() async throws {
        let source = try await DynamoDBLive.makeTable("data-pitr")
        let restored = DynamoDBLive.tableName("data-pitr-restored")
        try await Self.cleaning([source, restored]) {
            try await Self.withSession { session in
                let client = session.client
                let waiter = Self.waiter(session)
                try await Self.fill(source, count: 3, session: session)
                let off = try await client.send(DynamoDBDescribeContinuousBackupsRequest(tableName: source))
                #expect(!off.isEnabled)
                _ = try await client.send(DynamoDBUpdateContinuousBackupsRequest(tableName: source, isEnabled: true, recoveryPeriodInDays: 35))
                let on = try await waiter.pointInTimeRecovery(of: source, enabled: true)
                let earliest = try #require(on.earliestRestorableDateTime)
                let latest = try #require(on.latestRestorableDateTime)
                #expect(on.recoveryPeriodInDays == 35 && earliest <= latest, "\(on)")

                _ = try await client.send(DynamoDBRestoreTableToPointInTimeRequest(sourceTableName: source, targetTableName: restored))
                let ready = try await waiter.tableReady(restored)
                #expect(ready.tableStatus == "ACTIVE" && DynamoDBRestoreSummary(ready)?.sourceTableARN != nil)
                #expect(try await Self.count(restored, session: session) == 3)

                let outside = await #expect(throws: DynamoDBError.self) {
                    try await client.send(DynamoDBRestoreTableToPointInTimeRequest(sourceTableName: source, targetTableName: restored + "-x",
                                                                                   restoreDateTime: earliest.addingTimeInterval(-86_400)))
                }
                #expect(outside?.code == "InvalidRestoreTimeException", "\(String(describing: outside))")
            }
        }
    }

    @Test("Export a table to Amazon S3, wait until it's COMPLETED, read its manifests and a data file back with DynamoDBS3Reader, then import the export into a new table and wait until it's ACTIVE: catches the manifest, the data files or the import's source read wrong")
    func s3ExportAndImport() async throws {
        let base = try #require(DynamoDBLive.s3Location.flatMap(DynamoDBS3Location.init))
        let source = try await DynamoDBLive.makeTable("data-s3")
        let imported = DynamoDBLive.tableName("data-s3-imported")
        try await Self.cleaning([source, imported]) {
            try await Self.withSession { session in
                let client = session.client
                let waiter = Self.waiter(session)
                try await Self.fill(source, count: 4, session: session)
                let described = try await client.send(DynamoDBDescribeTableRequest(tableName: source))
                let tableARN = try #require(described.tableARN)

                let refused = await #expect(throws: DynamoDBError.self) {
                    try await client.send(DynamoDBExportTableRequest(tableARN: tableARN, settings: DynamoDBExportSettings(destination: base)))
                }
                #expect(refused?.code == "PointInTimeRecoveryUnavailableException", "\(String(describing: refused))")
                _ = try await client.send(DynamoDBUpdateContinuousBackupsRequest(tableName: source, isEnabled: true))
                _ = try await waiter.pointInTimeRecovery(of: source, enabled: true)

                let destination = base.appending("dd-data-\(UUID().uuidString.prefix(8).lowercased())/")
                let started = try await client.send(DynamoDBExportTableRequest(tableARN: tableARN, settings: DynamoDBExportSettings(destination: destination)))
                let ended = try await waiter.exportDone(started.exportARN)
                #expect(ended.exportStatus == "COMPLETED" && ended.itemCount == 4, "\(ended)")
                let listed = try await client.send(DynamoDBListExportsRequest(tableARN: tableARN))
                #expect(listed.exports.contains { $0.exportARN == started.exportARN })

                let reader = DynamoDBS3Reader(client: client)
                let manifest = try await DynamoDBExportManifest.read(try #require(ended.manifestLocation), with: reader)
                #expect(manifest.itemCount == 4 && manifest.exportARN == started.exportARN && manifest.files.reduce(0) { $0 + $1.itemCount } == 4,
                        "\(manifest)")
                var records: [DynamoDBExportRecord] = []
                for file in manifest.files {
                    let data = try await reader.object(DynamoDBS3Location(bucket: destination.bucket, key: file.dataFileS3Key))
                    records += try DynamoDBExportData.records(in: data, name: file.name)
                }
                #expect(Set(records.compactMap { $0.item?["pk"] }) == Set((1...4).map { DynamoDBValue.string("pug#\($0)") }), "\(records.count)")
                let objects = try await reader.listAll(destination)
                #expect(objects.contains { $0.key.hasSuffix("manifest-summary.json") } && objects.contains { $0.key.hasSuffix(".json.gz") },
                        "\(objects.map(\.key))")
                let missing = await #expect(throws: DynamoDBError.self) {
                    try await reader.object(destination.appending("not-there.json"))
                }
                #expect(missing?.code == "NoSuchKey", "\(String(describing: missing))")

                let importSource = try #require(DynamoDBImportSettings.source(of: ended))
                let settings = DynamoDBImportSettings(source: importSource, compression: "GZIP", tableName: imported, shape: DynamoDBTableShape(described))
                let importing = try await client.send(DynamoDBImportTableRequest(settings: settings))
                let done = try await waiter.importDone(importing.importARN)
                #expect(done.importStatus == "COMPLETED" && done.importedItemCount == 4 && (done.errorCount ?? 0) == 0, "\(done)")
                _ = try await waiter.tableReady(imported)
                #expect(try await Self.count(imported, session: session) == 4)
                let imports = try await client.send(DynamoDBListImportsRequest())
                #expect(imports.imports.contains { $0.importARN == importing.importARN })
            }
        }
    }

    @Test("Copy a table into a new table of the same account, which the copy makes with its keys and waits for, then export it as CSV and import the CSV into another table with its key typed: catches a copy written before its table is ACTIVE")
    func copyExportImport() async throws {
        let source = try await DynamoDBLive.makeTable("data-copy")
        let copied = DynamoDBLive.tableName("data-copied")
        let fromCSV = try await DynamoDBLive.makeTable("data-csv")
        try await Self.cleaning([source, copied, fromCSV]) {
            try await Self.withSession { session in
                try await Self.fill(source, count: 30, session: session)
                let job = DynamoDBCopyJob(tables: [DynamoDBCopyJob.Table(source: source, target: copied)])
                let report = try await job.run(from: session, to: session, waiter: Self.waiter(session))
                #expect(report.documents == 30 && report.failed == 0 && report.parts.first?.problem == nil, "\(report)")
                #expect(try await Self.count(copied, session: session) == 30)

                let csv = try await DynamoDBExportJob(source: .table(copied), options: DynamoDBFileOptions(format: .csv), destination: .text).run(on: session)
                let text = try #require(csv.text)
                #expect(text.hasPrefix("pk,") && text.split(separator: "\n").count == 31, "\(text.prefix(80))")
                let imported = try await DynamoDBImportJob(input: .text(text), tableName: fromCSV, format: .csv).run(on: session)
                #expect(imported.documents == 30 && imported.failed == 0, "\(imported)")
                #expect(try await Self.count(fromCSV, session: session) == 30)
            }
        }
    }
}
