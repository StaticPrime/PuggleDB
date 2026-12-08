@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// Point-in-time recovery, played by the local DynamoDB stand-in over a small in-memory DynamoDB local: recovery turned
/// on and off with its window, restores to any second of the window that get the table as it was then, the refusals
/// the pages list, and the SYSTEM backup a deleted table leaves.
@Suite("DynamoDB stand-in point-in-time recovery", .serialized, .timeLimit(.minutes(1)))
struct DynamoDBStandInPointInTimeTests {
    typealias Support = DynamoDBStandInProtectionTestSupport

    /// The items of a table in the mini DynamoDB local, by song title.
    static func titles(_ local: DynamoDBStandInMiniLocal, _ table: String) -> [String] {
        local.items(table).compactMap { $0["SongTitle"]?["S"]?.string }.sorted()
    }

    @Test("DescribeContinuousBackups says ENABLED with recovery DISABLED for a new table; turning recovery on shows period 35 and a window from that moment whose latest point stays the lag behind now, a shorter period moves the earliest point forward at once and a longer one doesn't move it back, and turning it off drops it: catches windows that start before recovery was on or grow backwards")
    func statusAndWindow() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 1)
            let start = clock.now.timeIntervalSince1970
            let off = try await Support.send(standIn, "DescribeContinuousBackups", ["TableName": "Music"])
            #expect(off.json["ContinuousBackupsDescription"] == ["ContinuousBackupsStatus": "ENABLED",
                                                                  "PointInTimeRecoveryDescription": ["PointInTimeRecoveryStatus": "DISABLED"]])
            let on = try await Support.send(standIn, "UpdateContinuousBackups", ["TableName": "Music",
                                                                                 "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true]])
            let recovery = on.json["ContinuousBackupsDescription"]?["PointInTimeRecoveryDescription"]
            #expect(on.json["ContinuousBackupsDescription"]?["ContinuousBackupsStatus"]?.string == "ENABLED")
            #expect(recovery?["PointInTimeRecoveryStatus"]?.string == "ENABLED" && recovery?["RecoveryPeriodInDays"]?.int == 35)
            #expect(recovery?["EarliestRestorableDateTime"]?.double == start && recovery?["LatestRestorableDateTime"]?.double == start)
            clock.advance(1000)
            let later = try await Support.send(standIn, "DescribeContinuousBackups", ["TableName": "arn:aws:dynamodb:us-east-1:123456789012:table/Music"])
            let window = later.json["ContinuousBackupsDescription"]?["PointInTimeRecoveryDescription"]
            #expect(window?["EarliestRestorableDateTime"]?.double == start && window?["LatestRestorableDateTime"]?.double == start + 700)
            clock.advance(8 * 86_400)
            let shorter = try await Support.send(standIn, "UpdateContinuousBackups", [
                "TableName": "Music", "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true, "RecoveryPeriodInDays": 7]])
            let shortened = shorter.json["ContinuousBackupsDescription"]?["PointInTimeRecoveryDescription"]
            let earliest = clock.now.timeIntervalSince1970 - 7 * 86_400
            #expect(shortened?["RecoveryPeriodInDays"]?.int == 7 && shortened?["EarliestRestorableDateTime"]?.double == earliest)
            let longer = try await Support.send(standIn, "UpdateContinuousBackups", [
                "TableName": "Music", "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true, "RecoveryPeriodInDays": 35]])
            #expect(longer.json["ContinuousBackupsDescription"]?["PointInTimeRecoveryDescription"]?["EarliestRestorableDateTime"]?.double == earliest)
            let disabled = try await Support.send(standIn, "UpdateContinuousBackups", ["TableName": "Music",
                                                                                       "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": false]])
            #expect(disabled.json["ContinuousBackupsDescription"]?["PointInTimeRecoveryDescription"] == ["PointInTimeRecoveryStatus": "DISABLED"])
            let tooLong = try await Support.send(standIn, "UpdateContinuousBackups", [
                "TableName": "Music", "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true, "RecoveryPeriodInDays": 36]])
            #expect(tooLong.type == "com.amazon.coral.validate#ValidationException")
            #expect(tooLong.message == "1 validation error detected: Value '36' at 'pointInTimeRecoverySpecification.recoveryPeriodInDays' failed to "
                + "satisfy constraint: Member must have value less than or equal to 35")
            let noSpecification = try await Support.send(standIn, "UpdateContinuousBackups", ["TableName": "Music"])
            #expect(noSpecification.message?.contains("'pointInTimeRecoverySpecification'") == true)
            let missing = try await Support.send(standIn, "DescribeContinuousBackups", ["TableName": "Nope"])
            #expect(missing.code == "TableNotFoundException" && missing.message == "Table not found: Nope")
            let missingUpdate = try await Support.send(standIn, "UpdateContinuousBackups", [
                "TableName": "Nope", "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true]])
            #expect(missingUpdate.code == "TableNotFoundException")
        }
    }

    @Test("RestoreTableToPointInTime makes a new table with the items the source had at the second asked for, or at the latest restorable time, through PutItem, BatchWriteItem and DeleteItem in different seconds, and shows RestoreSummary with the time and no backup: catches restores that miss a write or take one from after the time")
    func restoreToSecond() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock, configure: { $0.pitrLagSeconds = 0 }) { standIn, local in
            try await Support.makeMusic(standIn, count: 2)
            let start = clock.now.timeIntervalSince1970
            _ = try await Support.send(standIn, "UpdateContinuousBackups", ["TableName": "Music",
                                                                            "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true]])
            clock.advance(10)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": ["Artist": ["S": "Later"], "SongTitle": ["S": "A"]]])
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": ["Artist": ["S": "Later"], "SongTitle": ["S": "B"]]])
            clock.advance(10)
            let batch = try await Support.send(standIn, "BatchWriteItem", ["RequestItems": ["Music": [
                ["PutRequest": ["Item": ["Artist": ["S": "Later"], "SongTitle": ["S": "C"]]]],
                ["DeleteRequest": ["Key": ["Artist": ["S": "Artist 0"], "SongTitle": ["S": "Song 0"]]]],
            ]]])
            #expect(batch.status == 200, "\(batch.text)")
            clock.advance(10)
            _ = try await Support.send(standIn, "DeleteItem", ["TableName": "Music", "Key": ["Artist": ["S": "Later"], "SongTitle": ["S": "A"]]])
            clock.advance(10)
            let cases: [(String, Double, [String])] = [("AtStart", start, ["Song 0", "Song 1"]), ("AtFive", start + 5, ["Song 0", "Song 1"]),
                                                       ("AtTen", start + 10, ["A", "B", "Song 0", "Song 1"]),
                                                       ("AtTwentyFive", start + 25, ["A", "B", "C", "Song 1"]),
                                                       ("AtThirty", start + 30, ["B", "C", "Song 1"])]
            for (target, time, expected) in cases {
                let reply = try await Support.send(standIn, "RestoreTableToPointInTime", ["SourceTableName": "Music", "TargetTableName": .string(target),
                                                                                          "RestoreDateTime": .number(String(time))])
                #expect(reply.status == 200, "\(reply.text)")
                #expect(Self.titles(local, target) == expected, "\(target)")
            }
            let restored = try await Support.send(standIn, "DescribeTable", ["TableName": "AtTen"])
            let summary = restored.json["Table"]?["RestoreSummary"]
            #expect(restored.json["Table"]?["TableStatus"]?.string == "CREATING")
            #expect(summary?["SourceTableArn"]?.string == "arn:aws:dynamodb:us-east-1:123456789012:table/Music" && summary?["SourceBackupArn"] == nil)
            #expect(summary?["RestoreDateTime"]?.double == start + 10 && summary?["RestoreInProgress"]?.bool == true)
            let latest = try await Support.send(standIn, "RestoreTableToPointInTime", [
                "SourceTableArn": "arn:aws:dynamodb:us-east-1:123456789012:table/Music", "TargetTableName": "Latest", "UseLatestRestorableTime": true])
            #expect(latest.json["TableDescription"]?["RestoreSummary"]?["RestoreDateTime"]?.double == clock.now.timeIntervalSince1970)
            #expect(Self.titles(local, "Latest") == ["B", "C", "Song 1"])
            clock.advance(5)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": ["Artist": ["S": "Later"], "SongTitle": ["S": "D"]]])
            _ = try await Support.send(standIn, "RestoreTableToPointInTime", ["SourceTableName": "Music", "TargetTableName": "Newest",
                                                                              "UseLatestRestorableTime": true])
            #expect(Self.titles(local, "Newest") == ["B", "C", "D", "Song 1"])
        }
    }

    @Test("RestoreTableToPointInTime refuses a source without recovery, a time outside the window, neither or both of the time members, no source, a missing source, a taken target name and another region's source without SSESpecificationOverride; the latest point stays the lag behind now: catches restores from times AWS can't restore")
    func refusals() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 1)
            try await Support.makeMusic(standIn, name: "Taken", count: 0)
            let off = try await Support.send(standIn, "RestoreTableToPointInTime", ["SourceTableName": "Music", "TargetTableName": "Copy",
                                                                                    "UseLatestRestorableTime": true])
            #expect(off.code == "PointInTimeRecoveryUnavailableException")
            #expect(off.message == "Point in time recovery has not yet been enabled for this source table.")
            let start = clock.now.timeIntervalSince1970
            _ = try await Support.send(standIn, "UpdateContinuousBackups", ["TableName": "Music",
                                                                            "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true]])
            clock.advance(400)
            for time in [start - 1, start + 101] {
                let outside = try await Support.send(standIn, "RestoreTableToPointInTime", ["SourceTableName": "Music", "TargetTableName": "Copy",
                                                                                            "RestoreDateTime": .number(String(time))])
                #expect(outside.code == "InvalidRestoreTimeException", "\(time - start)")
            }
            let inside = try await Support.send(standIn, "RestoreTableToPointInTime", ["SourceTableName": "Music", "TargetTableName": "Copy",
                                                                                       "RestoreDateTime": .number(String(start + 100))])
            #expect(inside.status == 200, "\(inside.text)")
            let neither = try await Support.send(standIn, "RestoreTableToPointInTime", ["SourceTableName": "Music", "TargetTableName": "Copy2"])
            #expect(neither.code == "ValidationException" && neither.message == "Give either RestoreDateTime or UseLatestRestorableTime, not both.")
            let both = try await Support.send(standIn, "RestoreTableToPointInTime", ["SourceTableName": "Music", "TargetTableName": "Copy2",
                                                                                    "UseLatestRestorableTime": true, "RestoreDateTime": .number(String(start))])
            #expect(both.code == "ValidationException")
            let noSource = try await Support.send(standIn, "RestoreTableToPointInTime", ["TargetTableName": "Copy2", "UseLatestRestorableTime": true])
            #expect(noSource.message == "Either SourceTableArn or SourceTableName must be given.")
            let missing = try await Support.send(standIn, "RestoreTableToPointInTime", ["SourceTableName": "Nope", "TargetTableName": "Copy2",
                                                                                        "UseLatestRestorableTime": true])
            #expect(missing.code == "TableNotFoundException")
            let taken = try await Support.send(standIn, "RestoreTableToPointInTime", ["SourceTableName": "Music", "TargetTableName": "Taken",
                                                                                      "UseLatestRestorableTime": true])
            #expect(taken.code == "TableAlreadyExistsException")
            let crossRegion = try await Support.send(standIn, "RestoreTableToPointInTime", [
                "SourceTableArn": "arn:aws:dynamodb:us-east-1:123456789012:table/Music", "TargetTableName": "Copy2", "UseLatestRestorableTime": true,
            ], region: "eu-west-1")
            #expect(crossRegion.code == "ValidationException" && crossRegion.message == "A restore into another region needs SSESpecificationOverride.")
            let withEncryption = try await Support.send(standIn, "RestoreTableToPointInTime", [
                "SourceTableArn": "arn:aws:dynamodb:us-east-1:123456789012:table/Music", "TargetTableName": "Copy2", "UseLatestRestorableTime": true,
                "SSESpecificationOverride": ["Enabled": true, "SSEType": "KMS"],
            ], region: "eu-west-1")
            #expect(withEncryption.status == 200, "\(withEncryption.text)")
            #expect(withEncryption.json["TableDescription"]?["TableArn"]?.string == "arn:aws:dynamodb:eu-west-1:123456789012:table/Copy2")
        }
    }

    @Test("Deleting a table with recovery on leaves a SYSTEM backup named <table>$DeletedTableBackup that expires in 35 days and restores the table as it was; ListBackups shows it only for SYSTEM or ALL; a table without recovery leaves none, and a table made again under the name starts with recovery off: catches deleted tables that lose their last chance at a restore")
    func deletedTableBackup() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            try await Support.makeMusic(standIn, count: 3)
            try await Support.makeMusic(standIn, name: "Plain", count: 1)
            _ = try await Support.send(standIn, "UpdateContinuousBackups", ["TableName": "Music",
                                                                            "PointInTimeRecoverySpecification": ["PointInTimeRecoveryEnabled": true]])
            clock.advance(60)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": ["Artist": ["S": "Last"], "SongTitle": ["S": "Words"]]])
            let deleted = try await Support.send(standIn, "DeleteTable", ["TableName": "Music"])
            #expect(deleted.status == 200, "\(deleted.text)")
            _ = try await Support.send(standIn, "DeleteTable", ["TableName": "Plain"])
            let user = try await Support.send(standIn, "ListBackups")
            #expect(user.json["BackupSummaries"]?.array?.isEmpty == true)
            let system = try await Support.send(standIn, "ListBackups", ["BackupType": "ALL"])
            let summaries = system.json["BackupSummaries"]?.array ?? []
            #expect(summaries.count == 1)
            let summary = try #require(summaries.first)
            #expect(summary["BackupName"]?.string == "Music$DeletedTableBackup" && summary["BackupType"]?.string == "SYSTEM")
            #expect(summary["BackupExpiryDateTime"]?.double == clock.now.timeIntervalSince1970 + 35 * 86_400)
            let gone = try await Support.send(standIn, "DescribeContinuousBackups", ["TableName": "Music"])
            #expect(gone.code == "TableNotFoundException")
            clock.advance(1)
            let restored = try await Support.send(standIn, "RestoreTableFromBackup", ["BackupArn": summary["BackupArn"] ?? .null, "TargetTableName": "Music"])
            #expect(restored.status == 200, "\(restored.text)")
            #expect(Self.titles(local, "Music") == ["Song 0", "Song 1", "Song 2", "Words"])
            let again = try await Support.send(standIn, "DescribeContinuousBackups", ["TableName": "Music"])
            #expect(again.json["ContinuousBackupsDescription"]?["PointInTimeRecoveryDescription"]?["PointInTimeRecoveryStatus"]?.string == "DISABLED")
            clock.advance(35 * 86_400)
            let expired = try await Support.send(standIn, "ListBackups", ["BackupType": "SYSTEM"])
            #expect(expired.json["BackupSummaries"]?.array?.isEmpty == true)
        }
    }

    @Test("A table keeps at most 256 snapshots, dropping the most closely spaced first and keeping the first and last, and the window's start drops the snapshots before it but the one the table was as of then: catches recovery that grows without end or loses its ends")
    func thinning() {
        let key = DynamoDBStandInProtection.TableKey(account: "123456789012", region: "us-east-1", table: "Music")
        let start = Date(timeIntervalSince1970: 1_765_100_000)
        func snapshot(_ seconds: Double) -> DynamoDBStandInTableSnapshot {
            DynamoDBStandInTableSnapshot(key: key, description: [:], timeToLive: nil, items: [], taken: start.addingTimeInterval(seconds))
        }
        var recovery = DynamoDBStandInPointInTime.Recovery(period: 1, enabledAt: start, windowStart: start, snapshots: [])
        recovery.snapshots = (0..<300).map { snapshot($0 < 100 ? Double($0) : Double($0) * 10) }
        recovery.thin()
        #expect(recovery.snapshots.count == 256)
        #expect(recovery.snapshots.first?.taken == start && recovery.snapshots.last?.taken == start.addingTimeInterval(2990))
        #expect(recovery.snapshots.filter { $0.taken >= start.addingTimeInterval(1000) }.count == 200)
        recovery.advance(to: start.addingTimeInterval(86_400 + 1005))
        #expect(recovery.windowStart == start.addingTimeInterval(1005))
        #expect(recovery.snapshots.first?.taken == start.addingTimeInterval(1000))
        #expect(DynamoDBStandInPointInTime.isWrite("  update \"Music\" SET Plays = 1") && !DynamoDBStandInPointInTime.isWrite("select * from Music"))
    }
}
