@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// On-demand backups and restores from them, played by the local DynamoDB stand-in over a small in-memory DynamoDB
/// local: backups made, described, listed, deleted and refused the way AWS's pages say, and restores that make a new
/// table with the overrides asked for and every item.
@Suite("DynamoDB stand-in backups and restores", .serialized, .timeLimit(.minutes(1)))
struct DynamoDBStandInBackupTests {
    typealias Support = DynamoDBStandInProtectionTestSupport

    @Test("A backup is CREATING with an ARN in the tutorial's form, then AVAILABLE, and DescribeBackup shows the table's keys, indexes, billing mode and item count from the moment it was made: catches backups that read the table later or lose its features")
    func lifecycle() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            let items = try await Support.makeMusic(standIn)
            let created = try await Support.send(standIn, "CreateBackup", ["TableName": "Music", "BackupName": "nightly-1"])
            #expect(created.status == 200, "\(created.text)")
            let details = created.json["BackupDetails"]
            let arn = try #require(details?["BackupArn"]?.string)
            #expect(arn.wholeMatch(of: /arn:aws:dynamodb:us-east-1:123456789012:table\/Music\/backup\/\d{14}-[0-9a-f]{8}/) != nil, "\(arn)")
            #expect(details?["BackupStatus"]?.string == "CREATING" && details?["BackupType"]?.string == "USER")
            #expect(details?["BackupName"]?.string == "nightly-1" && details?["BackupCreationDateTime"]?.string == nil)
            let size = items.reduce(0) { $0 + DynamoDBStandInItemSize.size(ofItem: $1) }
            #expect(details?["BackupSizeBytes"]?.int == size)
            _ = try await Support.send(standIn, "PutItem", ["TableName": "Music", "Item": ["Artist": ["S": "Later"], "SongTitle": ["S": "After"]]])
            clock.advance(1)
            let described = try await Support.send(standIn, "DescribeBackup", ["BackupArn": .string(arn)])
            let description = described.json["BackupDescription"]
            #expect(description?["BackupDetails"]?["BackupStatus"]?.string == "AVAILABLE")
            let source = description?["SourceTableDetails"]
            #expect(source?["TableName"]?.string == "Music" && source?["TableArn"]?.string == "arn:aws:dynamodb:us-east-1:123456789012:table/Music")
            #expect(source?["ItemCount"]?.int == 5 && source?["BillingMode"]?.string == "PAY_PER_REQUEST")
            #expect(source?["KeySchema"]?.array?.count == 2 && source?["TableId"]?.string?.count == 36)
            let features = description?["SourceTableFeatureDetails"]
            #expect(features?["GlobalSecondaryIndexes"]?.array?.first?["IndexName"]?.string == "GenreIndex")
            #expect(features?["LocalSecondaryIndexes"]?.array?.first?["IndexName"]?.string == "ByYear")
            #expect(features?["TimeToLiveDescription"]?["TimeToLiveStatus"]?.string == "DISABLED")
            #expect(local.received.contains { $0.operation == "Scan" && $0.body["ConsistentRead"]?.bool == true && $0.body["ExclusiveStartKey"] != nil })
        }
    }

    @Test("ListBackups lists USER backups unless asked for ALL, filters by table and time, pages with Limit and LastEvaluatedBackupArn, and keeps a deleted table's backups; DeleteBackup answers DELETED and the backup is gone: catches lists that lose or repeat a backup between pages")
    func listAndDelete() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 1)
            try await Support.makeMusic(standIn, name: "Other", count: 1)
            var arns: [String] = []
            for (table, name) in [("Music", "one"), ("Other", "two"), ("Music", "three")] {
                let reply = try await Support.send(standIn, "CreateBackup", ["TableName": .string(table), "BackupName": .string(name)])
                arns.append(try #require(reply.json["BackupDetails"]?["BackupArn"]?.string))
                clock.advance(10)
            }
            let all = try await Support.send(standIn, "ListBackups")
            #expect(all.json["BackupSummaries"]?.array?.compactMap { $0["BackupArn"]?.string } == arns)
            #expect(all.json["LastEvaluatedBackupArn"] == nil)
            let music = try await Support.send(standIn, "ListBackups", ["TableName": "arn:aws:dynamodb:us-east-1:123456789012:table/Music"])
            #expect(music.json["BackupSummaries"]?.array?.compactMap { $0["BackupName"]?.string } == ["one", "three"])
            let first = try await Support.send(standIn, "ListBackups", ["Limit": 2])
            #expect(first.json["BackupSummaries"]?.array?.count == 2 && first.json["LastEvaluatedBackupArn"]?.string == arns[1])
            let rest = try await Support.send(standIn, "ListBackups", ["Limit": 2, "ExclusiveStartBackupArn": .string(arns[1])])
            #expect(rest.json["BackupSummaries"]?.array?.compactMap { $0["BackupArn"]?.string } == [arns[2]])
            let start = Support.TestClock().now.timeIntervalSince1970
            let timed = try await Support.send(standIn, "ListBackups", ["TimeRangeLowerBound": .number(String(start + 10)),
                                                                        "TimeRangeUpperBound": .number(String(start + 20))])
            #expect(timed.json["BackupSummaries"]?.array?.compactMap { $0["BackupName"]?.string } == ["two"])
            let system = try await Support.send(standIn, "ListBackups", ["BackupType": "SYSTEM"])
            #expect(system.json["BackupSummaries"]?.array?.isEmpty == true)
            let badType = try await Support.send(standIn, "ListBackups", ["BackupType": "NIGHTLY"])
            #expect(badType.type == "com.amazon.coral.validate#ValidationException")
            let otherRegion = try await Support.send(standIn, "ListBackups", region: "eu-west-1")
            #expect(otherRegion.json["BackupSummaries"]?.array?.isEmpty == true)
            _ = try await Support.send(standIn, "DeleteTable", ["TableName": "Other"])
            let kept = try await Support.send(standIn, "ListBackups", ["TableName": "Other"])
            #expect(kept.json["BackupSummaries"]?.array?.count == 1)
            let deleted = try await Support.send(standIn, "DeleteBackup", ["BackupArn": .string(arns[0])])
            #expect(deleted.json["BackupDescription"]?["BackupDetails"]?["BackupStatus"]?.string == "DELETED")
            let gone = try await Support.send(standIn, "DescribeBackup", ["BackupArn": .string(arns[0])])
            #expect(gone.status == 400 && gone.code == "BackupNotFoundException")
            let again = try await Support.send(standIn, "DeleteBackup", ["BackupArn": .string(arns[0])])
            #expect(again.code == "BackupNotFoundException")
        }
    }

    @Test("CreateBackup refuses a bad backup name in AWS's validation words, a missing table with TableNotFoundException, another account's table ARN with AccessDeniedException, and a second backup while one is CREATING with BackupInUseException; a CREATING backup can't be deleted: catches backups made of the wrong table or twice at once")
    func refusals() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 1)
            let badName = try await Support.send(standIn, "CreateBackup", ["TableName": "Music", "BackupName": "no spaces"])
            #expect(badName.type == "com.amazon.coral.validate#ValidationException")
            #expect(badName.message == "1 validation error detected: Value 'no spaces' at 'backupName' failed to satisfy constraint: Member must satisfy "
                + "regular expression pattern: [a-zA-Z0-9_.-]+")
            let short = try await Support.send(standIn, "CreateBackup", ["TableName": "Music", "BackupName": "ab"])
            #expect(short.message?.hasSuffix("Member must have length greater than or equal to 3") == true)
            let missing = try await Support.send(standIn, "CreateBackup", ["TableName": "Nope", "BackupName": "nope"])
            #expect(missing.code == "TableNotFoundException" && missing.message == "Table not found: Nope")
            let otherAccount = try await Support.send(standIn, "CreateBackup", ["TableName": "arn:aws:dynamodb:us-east-1:210987654321:table/Music",
                                                                                "BackupName": "theirs"])
            #expect(otherAccount.code == "AccessDeniedException")
            let first = try await Support.send(standIn, "CreateBackup", ["TableName": "Music", "BackupName": "first"])
            let arn = try #require(first.json["BackupDetails"]?["BackupArn"]?.string)
            let second = try await Support.send(standIn, "CreateBackup", ["TableName": "Music", "BackupName": "second"])
            #expect(second.code == "BackupInUseException")
            let delete = try await Support.send(standIn, "DeleteBackup", ["BackupArn": .string(arn)])
            #expect(delete.code == "BackupInUseException")
            let restore = try await Support.send(standIn, "RestoreTableFromBackup", ["BackupArn": .string(arn), "TargetTableName": "MusicCopy"])
            #expect(restore.code == "BackupInUseException")
            clock.advance(1)
            let third = try await Support.send(standIn, "CreateBackup", ["TableName": "Music", "BackupName": "third"])
            #expect(third.status == 200)
        }
    }

    @Test("A restore makes a new table with the kept indexes, the overridden billing mode and capacity, only the attribute definitions its keys use and every item written back exactly; it's CREATING with RestoreInProgress, then ACTIVE with its RestoreSummary, and the backup can't be deleted meanwhile: catches restores that drop items, keep unused definitions DynamoDB local refuses, or add indexes")
    func restoreWithOverrides() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            let items = try await Support.makeMusic(standIn)
            let backup = try await Support.send(standIn, "CreateBackup", ["TableName": "Music", "BackupName": "before"])
            let arn = try #require(backup.json["BackupDetails"]?["BackupArn"]?.string)
            clock.advance(1)
            let exists = try await Support.send(standIn, "RestoreTableFromBackup", ["BackupArn": .string(arn), "TargetTableName": "Music"])
            #expect(exists.code == "TableAlreadyExistsException" && exists.message == "Table already exists: Music")
            let unknown = try await Support.send(standIn, "RestoreTableFromBackup", [
                "BackupArn": .string(arn), "TargetTableName": "Restored",
                "GlobalSecondaryIndexOverride": [["IndexName": "NoSuchIndex", "KeySchema": [["AttributeName": "Genre", "KeyType": "HASH"]],
                                                  "Projection": ["ProjectionType": "ALL"]]],
            ])
            #expect(unknown.code == "ValidationException" && local.hasTable("Restored") == false)
            let restored = try await Support.send(standIn, "RestoreTableFromBackup", [
                "BackupArn": .string(arn), "TargetTableName": "Restored", "BillingModeOverride": "PROVISIONED",
                "ProvisionedThroughputOverride": ["ReadCapacityUnits": 7, "WriteCapacityUnits": 3], "GlobalSecondaryIndexOverride": [],
            ])
            #expect(restored.status == 200, "\(restored.text)")
            let description = restored.json["TableDescription"]
            #expect(description?["TableStatus"]?.string == "CREATING" && description?["TableArn"]?.string == "arn:aws:dynamodb:us-east-1:123456789012:table/Restored")
            #expect(description?["RestoreSummary"]?["RestoreInProgress"]?.bool == true)
            #expect(description?["RestoreSummary"]?["SourceBackupArn"]?.string == arn)
            #expect(description?["RestoreSummary"]?["SourceTableArn"]?.string == "arn:aws:dynamodb:us-east-1:123456789012:table/Music")
            let create = try #require(local.received.last { $0.operation == "CreateTable" }?.body)
            #expect(create["BillingMode"]?.string == "PROVISIONED" && create["ProvisionedThroughput"]?["ReadCapacityUnits"]?.int == 7)
            #expect(create["GlobalSecondaryIndexes"] == nil && create["LocalSecondaryIndexes"]?.array?.count == 1)
            #expect(Set(create["AttributeDefinitions"]?.array?.compactMap { $0["AttributeName"]?.string } ?? []) == ["Artist", "SongTitle", "Year"])
            #expect(create["StreamSpecification"] == nil)
            #expect(local.items("Restored") == items)
            let deleteBackup = try await Support.send(standIn, "DeleteBackup", ["BackupArn": .string(arn)])
            #expect(deleteBackup.code == "BackupInUseException")
            let again = try await Support.send(standIn, "RestoreTableFromBackup", ["BackupArn": .string(arn), "TargetTableName": "Restored"])
            #expect(again.code == "TableInUseException")
            var shown = DynamoDBStandInJSON.object(["TableName": "Restored", "TableStatus": "ACTIVE"])
            let key = DynamoDBStandInProtection.TableKey(account: "123456789012", region: "us-east-1", table: "Restored")
            DynamoDBStandInRestore.decorate(&shown, key: key, front: standIn.front)
            #expect(shown["TableStatus"]?.string == "CREATING")
            let registryKey = DynamoDBStandInRegistry.Key(account: "123456789012", region: "us-east-1", table: "Restored")
            #expect(standIn.front.registry.status(of: registryKey, at: clock.now) == DynamoDBStandInRegistry.creating)
            let early = try await Support.send(standIn, "GetItem", ["TableName": "Restored", "Key": ["Artist": ["S": "Artist 0"], "SongTitle": ["S": "Song 0"]]])
            #expect(early.code == "ResourceNotFoundException", "\(early.text)")
            clock.advance(2)
            #expect(standIn.front.registry.status(of: registryKey, at: clock.now) == nil)
            let ready = try await Support.send(standIn, "GetItem", ["TableName": "Restored", "Key": ["Artist": ["S": "Artist 0"], "SongTitle": ["S": "Song 0"]]])
            #expect(ready.status == 200 && ready.json["Item"] != nil, "\(ready.text)")
            shown = ["TableName": "Restored", "TableStatus": "ACTIVE"]
            DynamoDBStandInRestore.decorate(&shown, key: key, front: standIn.front)
            #expect(shown["TableStatus"]?.string == "ACTIVE" && shown["RestoreSummary"]?["RestoreInProgress"]?.bool == false)
            let deleted = try await Support.send(standIn, "DeleteBackup", ["BackupArn": .string(arn)])
            #expect(deleted.status == 200)
        }
    }

    @Test("A restore into another region needs SSESpecificationOverride and then lands in that region's partition; a provisioned table's indexes keep their own capacity: catches cross-region restores written into the backup's region")
    func crossRegion() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            let items = try await Support.makeMusic(standIn, count: 3, billing: "PROVISIONED")
            let backup = try await Support.send(standIn, "CreateBackup", ["TableName": "Music", "BackupName": "west"])
            let arn = try #require(backup.json["BackupDetails"]?["BackupArn"]?.string)
            clock.advance(1)
            let listed = try await Support.send(standIn, "DescribeBackup", ["BackupArn": .string(arn)], region: "eu-west-1")
            #expect(listed.code == "BackupNotFoundException")
            let plain = try await Support.send(standIn, "RestoreTableFromBackup", ["BackupArn": .string(arn), "TargetTableName": "Music"], region: "eu-west-1")
            #expect(plain.code == "ValidationException" && plain.message == "A restore into another region needs SSESpecificationOverride.")
            let restored = try await Support.send(standIn, "RestoreTableFromBackup", [
                "BackupArn": .string(arn), "TargetTableName": "Music", "SSESpecificationOverride": ["Enabled": true, "SSEType": "KMS"],
            ], region: "eu-west-1")
            #expect(restored.status == 200, "\(restored.text)")
            #expect(restored.json["TableDescription"]?["TableArn"]?.string == "arn:aws:dynamodb:eu-west-1:123456789012:table/Music")
            #expect(local.items("Music", region: "eu-west-1") == items)
            let create = try #require(local.received.last { $0.operation == "CreateTable" })
            #expect(create.region == "eu-west-1" && create.accessKeyID == "P123456789012")
            #expect(create.body["GlobalSecondaryIndexes"]?.array?.first?["ProvisionedThroughput"]?["ReadCapacityUnits"]?.int == 3)
            #expect(create.body["ProvisionedThroughput"]?["WriteCapacityUnits"]?.int == 4)
        }
    }

    @Test("Item sizes follow DynamoDB's arithmetic: names and strings by UTF-8 bytes, numbers by significant digits, binaries by decoded bytes, lists and maps with their overhead: catches backup sizes that count base64 text or number text")
    func itemSizes() {
        typealias Size = DynamoDBStandInItemSize
        #expect(Size.size(ofItem: ["id": ["S": "héllo"]]) == 2 + 6)
        #expect(Size.size(of: ["N": "123"]) == 3 && Size.size(of: ["N": "-0.0012300"]) == 3 && Size.size(of: ["N": "1E+30"]) == 2)
        #expect(Size.size(of: ["B": "AAECAw=="]) == 4 && Size.size(of: ["BOOL": true]) == 1 && Size.size(of: ["NULL": true]) == 1)
        #expect(Size.size(of: ["L": [["S": "ab"], ["BOOL": false]]]) == 3 + (2 + 1) + (1 + 1))
        #expect(Size.size(of: ["M": ["k": ["S": "v"]]]) == 3 + (1 + 1 + 1))
        #expect(Size.size(of: ["SS": ["a", "bc"]]) == 3)
    }

    @Test("Every protection rule names its AWS pages and what it does, IDs are unique, every error has its code and words, and every rule whose words or timing aren't AWS's own names the live round's question: catches rules the run sheet can't find")
    func rules() {
        let rules = DynamoDBStandInRules.protectionRules
        #expect(Set(rules.map(\.id)).count == rules.count)
        #expect(Set(DynamoDBStandInRules.table.map(\.id)).count == DynamoDBStandInRules.table.count)
        for rule in rules {
            #expect(!rule.sources.isEmpty && rule.sources.allSatisfy { $0.hasPrefix("https://docs.aws.amazon.com/") }, "\(rule.id)")
            #expect(!rule.summary.isEmpty, "\(rule.id)")
            if rule.code != nil { #expect(rule.message != nil, "\(rule.id)") }
            if !rule.isDocumentedText { #expect(rule.runSheet != nil, "\(rule.id)") }
        }
    }
}
