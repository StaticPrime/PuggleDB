@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// Tables made, changed, waited out and deleted with PuggleDB's own requests: on the local DynamoDB stand-in, whose
/// tables take their time as on AWS (in the shared run a new table is CREATING for 1 s, a change UPDATING for 1 s, a new
/// global index set up and filled for 2 s, a deleted table DELETING for 1 s), so the waiter sees each status go by; and
/// on DynamoDB local itself, which takes the same requests and settles them at once.
enum DynamoDBTablesLive {
    /// A client on the stand-in's front for the run's account, as a connection to AWS signs (`DynamoDBStandInClientLiveTests.client`).
    static func client() throws -> DynamoDBClient {
        try DynamoDBStandInClientLiveTests.client(DynamoDBProfile(deployment: .aws, region: DynamoDBLive.region), keys: try #require(DynamoDBLive.credentials))
    }

    /// A waiter that reads every 200 ms, so short statuses aren't missed.
    static func waiter(_ client: DynamoDBClient) -> DynamoDBTableWaiter {
        var waiter = DynamoDBTableWaiter(client: client)
        waiter.intervals = [.milliseconds(200)]
        return waiter
    }

    /// Waits for `goal`, returning the table as last read and every progress report on the way.
    @discardableResult
    static func wait(_ client: DynamoDBClient, for table: String, until goal: DynamoDBTableGoal) async throws
        -> (table: DynamoDBTableDescription?, reports: [DynamoDBTableProgress]) {
        let reports = LockedValue<[DynamoDBTableProgress]>([])
        let last = try await waiter(client).wait(for: table, until: goal) { report in reports.withLock { $0.append(report) } }
        return (last, reports.value)
    }

    /// Everything the reports waited for, in the order first seen.
    static func seen(_ reports: [DynamoDBTableProgress]) -> [String] {
        var seen: [String] = []
        for words in reports.flatMap(\.waitingFor) where !seen.contains(words) { seen.append(words) }
        return seen
    }

    /// Deletes `table` if it's there, turning deletion protection off first, and waits until it's gone; for cleaning up
    /// after a test however it ends.
    static func remove(_ table: String, client: DynamoDBClient) async {
        guard let described = try? await client.send(DynamoDBDescribeTableRequest(tableName: table)) else { return }
        if described.tableStatus != "ACTIVE" { _ = try? await wait(client, for: table, until: .active) }
        if described.deletionProtectionEnabled == true {
            _ = try? await client.send(DynamoDBUpdateTableRequest(tableName: table, change: .deletionProtection(false)))
            _ = try? await wait(client, for: table, until: .active)
        }
        _ = try? await client.send(DynamoDBDeleteTableRequest(tableName: table))
        _ = try? await wait(client, for: table, until: .gone)
    }

    /// Runs `body`, then deletes `table` however `body` ended.
    static func cleaning(_ table: String, _ client: DynamoDBClient, _ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            await remove(table, client: client)
            throw error
        }
        await remove(table, client: client)
    }

    /// A client on `standIn`'s front for its first account, as `client()` is on the run's.
    static func client(on standIn: DynamoDBStandIn) throws -> DynamoDBClient {
        let account = DynamoDBStandInConfiguration.Account.main
        return try DynamoDBStandInClientLiveTests.client(DynamoDBProfile(deployment: .aws, region: DynamoDBLive.region), keys: account.credentials,
                                                         account: account.id, front: standIn.awsURL)
    }

    /// Runs `body`, then settles `standIn`, so a table it still keeps CREATING needn't be waited out, deletes `table` and
    /// stops `standIn`, however `body` ended.
    static func cleaning(_ table: String, _ client: DynamoDBClient, settling standIn: DynamoDBStandIn, _ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            await standIn.settle()
            await remove(table, client: client)
            await standIn.stop()
            throw error
        }
        await standIn.settle()
        await remove(table, client: client)
        await standIn.stop()
    }

    /// Sends `change` to `table` on DynamoDB local itself. DynamoDB local takes about five tables' index changes at a
    /// time in one database, and other suites change indexes on it side by side: past that it refuses one with a 500
    /// InternalFailure or LimitExceededException without making it. On a busy Mac it fails capacity and stream changes
    /// with a 500 too. A change it refuses so, and whose table shows it unmade, is sent again a second later, up to five
    /// times; any other error, a 400 for a body DynamoDB's engine refuses among them, is thrown at once, and so is a
    /// 500 for a change the table shows made.
    static func changeOnLocal(_ table: String, _ change: DynamoDBTableChange, billingMode: DynamoDBBillingMode, client: DynamoDBClient) async throws {
        let before = reading(change, of: try await client.send(DynamoDBDescribeTableRequest(tableName: table)))
        var attempt = 1
        while true {
            do {
                _ = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: change, billingMode: billingMode))
                return
            } catch let error as DynamoDBError where attempt < 5 && (error.isServerFault || error.code == "LimitExceededException") {
                let described = try await client.send(DynamoDBDescribeTableRequest(tableName: table))
                let unmade = switch change {
                case .createIndex(let index): described.index(named: index.name) == nil
                case .deleteIndex(let name): described.index(named: name)?.indexStatus == "ACTIVE"
                default: before != nil && reading(change, of: described) == before
                }
                guard unmade else { throw error }
            }
            attempt += 1
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// What a capacity or stream change sets, as `table`'s description has it: the billing mode with the table's and
    /// every global index's capacity, or the stream's view type; nil for other changes. Every such change the tests
    /// send changes it, so a reading that's the same after a 500 as before shows the change wasn't made.
    static func reading(_ change: DynamoDBTableChange, of table: DynamoDBTableDescription) -> String? {
        let settings = DynamoDBTableSettings(table)
        func units(_ throughput: DynamoDBProvisionedThroughput?) -> String {
            throughput.map { "\($0.readCapacityUnits)/\($0.writeCapacityUnits)" } ?? "-"
        }
        switch change {
        case .capacity:
            let indexes = settings.indexes.map { "\($0.name) \(units($0.provisionedThroughput))" }.sorted()
            return (["\(settings.billingMode)", units(settings.provisionedThroughput)] + indexes).joined(separator: ", ")
        case .stream:
            return settings.streamViewType.map { "\($0)" } ?? "off"
        default:
            return nil
        }
    }

    /// The error `body` throws, as DynamoDB's.
    static func error(_ body: () async throws -> Void) async -> DynamoDBError? {
        do {
            try await body()
            return nil
        } catch {
            return error as? DynamoDBError
        }
    }

    /// Plays Application Auto Scaling's alarms for `table`'s targets that `body` names (`ResourceId`,
    /// `ScalableDimension`), setting `Capacity` when it's given: the stand-in's control endpoint's `POST autoscale`.
    static func autoscale(_ table: String, _ body: DynamoDBStandInJSON) async throws -> DynamoDBStandInTestSupport.Reply {
        try await DynamoDBLive.control("POST autoscale", tables: [table], body: body.data)
    }

    static let pk = DynamoDBAttributeDefinition(attributeName: "pk", attributeType: .string)
    static let sk = DynamoDBAttributeDefinition(attributeName: "sk", attributeType: .number)
}

@Suite("Live: DynamoDB tables on the stand-in", .enabled(if: DynamoDBLive.isAvailable), .serialized, .timeLimit(.minutes(3)))
struct DynamoDBTablesLiveTests {
    typealias Live = DynamoDBTablesLive

    @Test("Create Table sends keys, a global and a local index, provisioned capacity and a stream; the table is CREATING, UpdateTable and DeleteTable are refused meanwhile by PuggleDB's rules and by DynamoDB, and the waiter reads it until it's ACTIVE: catches a wait that ends before the table can be used")
    func create() async throws {
        // A stand-in of the test's own, over the run's DynamoDB local, keeps the new table CREATING until the test settles
        // it, so the refusals and the waiter's reads meet CREATING however long they take on a busy Mac; the run's own
        // stand-in keeps a table CREATING for only a second.
        let standIn = try #require(try await DynamoDBLive.startStandIn { configuration in
            configuration.region = DynamoDBLive.region
            configuration.createSeconds = 600
            configuration.runsTLS = false
            configuration.runsProxy = false
        }, "the run gives DynamoDB local's address")
        let client = try Live.client(on: standIn)
        let table = DynamoDBLive.tableName("tables")
        let definition = DynamoDBTableDefinition(
            tableName: table, partitionKey: Live.pk, sortKey: Live.sk, billingMode: .provisioned, capacity: DynamoDBCapacityUnits(read: 5, write: 3),
            globalIndexes: [DynamoDBGlobalIndexDefinition(name: "by-status", partitionKey: .init(attributeName: "status", attributeType: .string),
                                                          projection: DynamoDBProjection(projectionType: .keysOnly), capacity: DynamoDBCapacityUnits(read: 2, write: 2))],
            localIndexes: [DynamoDBLocalIndexDefinition(name: "by-total", sortKey: .init(attributeName: "total", attributeType: .number))],
            stream: .newAndOldImages)
        #expect(definition.problems.isEmpty)
        let created: DynamoDBTableDescription
        do {
            created = try await client.send(DynamoDBCreateTableRequest(definition))
        } catch {
            await standIn.stop()
            throw error
        }
        try await Live.cleaning(table, client, settling: standIn) {
            #expect(created.tableName == table && created.tableStatus == "CREATING")

            let change = DynamoDBTableChange.capacity(DynamoDBCapacityChange(billingMode: .provisioned, table: DynamoDBCapacityUnits(read: 6, write: 3)))
            #expect(DynamoDBTableChangeRules.refusal(of: change, to: created)?.contains("CREATING") == true)
            #expect(DynamoDBTableChangeRules.refusalOfDelete(created)?.contains("CREATING") == true)
            let update = await Live.error { _ = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: change, billingMode: .provisioned)) }
            let delete = await Live.error { _ = try await client.send(DynamoDBDeleteTableRequest(tableName: table)) }
            #expect(update?.code == "ResourceInUseException" && delete?.code == "ResourceInUseException", "\(String(describing: update)) \(String(describing: delete))")

            // The waiter reads CREATING twice, going on after each, and once the stand-in settles the table it reads ACTIVE
            // and stops.
            let progress = LockedValue<[DynamoDBTableProgress]>([])
            let (creating, readCreating) = AsyncStream<Void>.makeStream()
            let waiting = Task {
                defer { readCreating.finish() }
                return try await Live.waiter(client).wait(for: table, until: .active) { report in
                    progress.withLock { $0.append(report) }
                    if report.reads >= 2 && report.waitingFor.contains("the table is CREATING") { readCreating.yield() }
                }
            }
            for await _ in creating { break }
            #expect(progress.value.prefix(2).allSatisfy { $0.waitingFor.contains("the table is CREATING") && !$0.isDone }, "\(progress.value.map(\.summary))")
            await standIn.settle()
            let described = try #require(try await waiting.value)
            #expect(described.tableStatus == "ACTIVE" && described.isActive)
            let reports = progress.value
            #expect(Live.seen(reports).first == "the table is CREATING", "\(Live.seen(reports))")
            #expect(reports.last?.isDone == true && reports.last?.summary.hasPrefix("Done after") == true)
            #expect(described.partitionKey == "pk" && described.sortKey == "sk" && described.type(ofAttribute: "sk") == .number)
            #expect(described.index(named: "by-status") != nil && described.localSecondaryIndexes.map(\.indexName) == ["by-total"])
            let settings = DynamoDBTableSettings(described)
            #expect(settings.billingMode == .provisioned && settings.provisionedThroughput?.readCapacityUnits == 5)
            #expect(settings.streamViewType == .newAndOldImages && settings.latestStreamARN != nil)
            #expect(DynamoDBTableDefinition(like: described, named: table + "-copy")?.localIndexes.map(\.name) == ["by-total"])
        }
    }

    @Test("A new global index is set up and filled before it's ACTIVE, and a second one meanwhile is refused by PuggleDB's rules and by DynamoDB; a deleted one is waited out until it's gone: catches a wait that ends while the index is still filling")
    func indexes() async throws {
        let client = try Live.client()
        let table = DynamoDBLive.tableName("tables")
        _ = try await client.send(DynamoDBCreateTableRequest(DynamoDBTableDefinition(tableName: table, partitionKey: Live.pk)))
        try await Live.cleaning(table, client) {
            try await Live.wait(client, for: table, until: .active)

            let index = DynamoDBGlobalIndexDefinition(name: "by-name", partitionKey: .init(attributeName: "name", attributeType: .string))
            let updating = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: .createIndex(index)))
            #expect(updating.index(named: "by-name")?.indexStatus == "CREATING")
            let second = DynamoDBTableChange.createIndex(DynamoDBGlobalIndexDefinition(name: "by-gift", partitionKey: .init(attributeName: "gift", attributeType: .string)))
            // While the table is UPDATING PuggleDB says so; once it's ACTIVE and the index fills, that it's one index at a time.
        #expect(DynamoDBTableChangeRules.refusal(of: second, to: updating) != nil)
            let refused = await Live.error { _ = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: second)) }
            #expect(["ResourceInUseException", "LimitExceededException"].contains(refused?.code ?? ""), "\(String(describing: refused))")

            // Once the table is ACTIVE again while the index fills, a second index is still one too many.
            var filling = updating
            for _ in 0..<20 where filling.tableStatus != "ACTIVE" {
                try await Task.sleep(for: .milliseconds(100))
                filling = try await client.send(DynamoDBDescribeTableRequest(tableName: table))
            }
            if filling.tableStatus == "ACTIVE", filling.index(named: "by-name")?.indexStatus == "CREATING" {
                #expect(DynamoDBTableChangeRules.refusal(of: second, to: filling)?.contains("one index of a table at a time") == true)
                let limited = await Live.error { _ = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: second)) }
                #expect(limited?.code == "LimitExceededException", "\(String(describing: limited))")
            }

            let (active, reports) = try await Live.wait(client, for: table, until: .active)
            let seen = Live.seen(reports)
            #expect(seen.contains("the index “by-name” is filling from the table") || seen.contains("the index “by-name” is being set up"), "\(seen)")
            #expect(active?.index(named: "by-name")?.indexStatus == "ACTIVE" && active?.index(named: "by-gift") == nil)

            let deleting = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: .deleteIndex("by-name")))
            #expect(deleting.index(named: "by-name")?.indexStatus == "DELETING" || deleting.tableStatus == "UPDATING")
            let (gone, _) = try await Live.wait(client, for: table, until: .active)
            #expect(gone?.index(named: "by-name") == nil && gone?.tableStatus == "ACTIVE")
        }
    }

    @Test("Deletion protection refuses DeleteTable in AWS's words, PuggleDB's rules refuse it first; turned off, the table is DELETING and the waiter reads it until it's gone: catches a delete taken as done while the table is still there")
    func delete() async throws {
        let client = try Live.client()
        let table = DynamoDBLive.tableName("tables")
        _ = try await client.send(DynamoDBCreateTableRequest(DynamoDBTableDefinition(tableName: table, partitionKey: Live.pk, deletionProtection: true)))
        try await Live.cleaning(table, client) {
            let active = try #require(try await Live.wait(client, for: table, until: .active).table)
            #expect(active.deletionProtectionEnabled == true)
            #expect(DynamoDBTableChangeRules.refusalOfDelete(active)?.contains("Deletion protection is on") == true)
            let protected = await Live.error { _ = try await client.send(DynamoDBDeleteTableRequest(tableName: table)) }
            #expect(protected?.code == "ValidationException" && protected?.message.contains("deletion protection") == true, "\(String(describing: protected))")

            _ = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: .deletionProtection(false)))
            let unprotected = try await Live.wait(client, for: table, until: .active).table
            #expect(unprotected?.deletionProtectionEnabled == false && unprotected.map(DynamoDBTableChangeRules.refusalOfDelete) == .some(nil))

            let deleting = try await client.send(DynamoDBDeleteTableRequest(tableName: table))
            #expect(deleting.tableStatus == "DELETING")
            let (last, reports) = try await Live.wait(client, for: table, until: .gone)
            #expect(last == nil && reports.last?.isDone == true)
            #expect(reports.dropLast().allSatisfy { $0.waitingFor == ["the table is DELETING"] }, "\(Live.seen(reports))")
            let missing = await Live.error { _ = try await client.send(DynamoDBDescribeTableRequest(tableName: table)) }
            #expect(missing?.isNotFound == true)
        }
    }

    @Test("Capacity is raised and the table switched to on demand and back with every index's capacity; the stream is turned off; each change is UPDATING until the waiter sees it ACTIVE")
    func capacityAndStream() async throws {
        let client = try Live.client()
        let table = DynamoDBLive.tableName("tables")
        let definition = DynamoDBTableDefinition(
            tableName: table, partitionKey: Live.pk, billingMode: .provisioned, capacity: DynamoDBCapacityUnits(read: 2, write: 2),
            globalIndexes: [DynamoDBGlobalIndexDefinition(name: "by-status", partitionKey: .init(attributeName: "status", attributeType: .string),
                                                          capacity: DynamoDBCapacityUnits(read: 1, write: 1))],
            stream: .keysOnly)
        _ = try await client.send(DynamoDBCreateTableRequest(definition))
        try await Live.cleaning(table, client) {
            try await Live.wait(client, for: table, until: .active)

            let raise = DynamoDBCapacityChange(billingMode: .provisioned, table: DynamoDBCapacityUnits(read: 8, write: 4), indexes: ["by-status": DynamoDBCapacityUnits(read: 3, write: 1)])
            let updating = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: .capacity(raise), billingMode: .provisioned))
            #expect(updating.tableStatus == "UPDATING")
            let (raised, reports) = try await Live.wait(client, for: table, until: .active)
            #expect(Live.seen(reports).first == "the table is UPDATING", "\(Live.seen(reports))")
            #expect(raised?.provisionedThroughput?.readCapacityUnits == 8 && raised?.index(named: "by-status")?.provisionedThroughput?.readCapacityUnits == 3)

            _ = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: .capacity(DynamoDBCapacityChange(billingMode: .onDemand)), billingMode: .provisioned))
            let onDemand = try #require(try await Live.wait(client, for: table, until: .active).table)
            #expect(DynamoDBTableSettings(onDemand).billingMode == .onDemand)
            let back = DynamoDBTableChange.capacity(DynamoDBCapacityChange(billingMode: .provisioned, table: DynamoDBCapacityUnits(read: 2, write: 2)))
            #expect(DynamoDBTableChangeRules.refusal(of: back, to: onDemand)?.contains("by-status") == true)
            let withIndex = DynamoDBTableChange.capacity(DynamoDBCapacityChange(billingMode: .provisioned, table: DynamoDBCapacityUnits(read: 2, write: 2),
                                                                                indexes: ["by-status": DynamoDBCapacityUnits(read: 1, write: 1)]))
            #expect(DynamoDBTableChangeRules.refusal(of: withIndex, to: onDemand) == nil)
            _ = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: withIndex, billingMode: .onDemand))
            let provisioned = try #require(try await Live.wait(client, for: table, until: .active).table)
            #expect(DynamoDBTableSettings(provisioned).billingMode == .provisioned && provisioned.provisionedThroughput?.writeCapacityUnits == 2)

            _ = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: .stream(nil), billingMode: .provisioned))
            let streamless = try #require(try await Live.wait(client, for: table, until: .active).table)
            #expect(DynamoDBTableSettings(streamless).streamViewType == nil)
        }
    }

    @Test("Time to live is turned on for an attribute and read back; PuggleDB refuses another change within the hour before sending it")
    func timeToLive() async throws {
        let client = try Live.client()
        let table = DynamoDBLive.tableName("tables")
        _ = try await client.send(DynamoDBCreateTableRequest(DynamoDBTableDefinition(tableName: table, partitionKey: Live.pk)))
        try await Live.cleaning(table, client) {
            let active = try #require(try await Live.wait(client, for: table, until: .active).table)
            let before = try await client.send(DynamoDBDescribeTimeToLiveRequest(tableName: table))
            #expect(before.status == "DISABLED" && !before.isOn)
            let turning = try await client.send(DynamoDBUpdateTimeToLiveRequest(tableName: table, isEnabled: true, attributeName: "expiresAt"))
            #expect(turning.attributeName == "expiresAt" && turning.isOn)
            let after = try await client.send(DynamoDBDescribeTimeToLiveRequest(tableName: table))
            #expect(["ENABLING", "ENABLED"].contains(after.status) && after.attributeName == "expiresAt", "\(after)")
            var log = DynamoDBTableChangeLog()
            log.record(.timeToLive, on: DynamoDBTableChangeRules.logKey(of: active))
            #expect(DynamoDBTableChangeRules.refusalOfTimeToLive(enable: false, attribute: "expiresAt", table: active, current: after, log: log) != nil)
        }
    }

    @Test("Tags given to CreateTable are read back by the table's ARN; tags are added, changed and taken away; a tag of AWS's own prefix is refused by PuggleDB and by DynamoDB")
    func tags() async throws {
        let client = try Live.client()
        let table = DynamoDBLive.tableName("tables")
        let created = try await client.send(DynamoDBCreateTableRequest(DynamoDBTableDefinition(tableName: table, partitionKey: Live.pk,
                                                                                              tags: [DynamoDBTag(key: "team", value: "pugs")])))
        try await Live.cleaning(table, client) {
            let arn = try #require(created.tableARN)
            try await Live.wait(client, for: table, until: .active)
            #expect(try await DynamoDBListTagsRequest.all(resourceARN: arn, client: client) == [DynamoDBTag(key: "team", value: "pugs")])
            try await client.send(DynamoDBTagResourceRequest(resourceARN: arn, tags: [DynamoDBTag(key: "team", value: "shop"), DynamoDBTag(key: "env", value: "test")]))
            try await client.send(DynamoDBUntagResourceRequest(resourceARN: arn, tagKeys: ["env"]))
            #expect(try await DynamoDBListTagsRequest.all(resourceARN: arn, client: client) == [DynamoDBTag(key: "team", value: "shop")])
        let reserved = [DynamoDBTag(key: "aws:owner", value: "pugs")]
        #expect(DynamoDBNaming.problems(tags: reserved).first?.contains("aws:") == true)
        let refused = await Live.error { try await client.send(DynamoDBTagResourceRequest(resourceARN: arn, tags: reserved)) }
        #expect(refused?.code == "ValidationException", "\(String(describing: refused))")
        }
    }

    @Test("A resource-based policy is put as the first revision; a change within 15 seconds is refused as in use; a stale revision is refused; it's replaced by its revision and deleted by it: catches a save that overwrites someone else's change")
    func policy() async throws {
        let client = try Live.client()
        let table = DynamoDBLive.tableName("tables")
        let created = try await client.send(DynamoDBCreateTableRequest(DynamoDBTableDefinition(tableName: table, partitionKey: Live.pk)))
        try await Live.cleaning(table, client) {
            let arn = try #require(created.tableARN)
            try await Live.wait(client, for: table, until: .active)
            let account = try #require(DynamoDBLive.account)
            func policy(_ action: String) -> String {
                #"{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::\#(account):root"},"Action":"dynamodb:\#(action)","Resource":"\#(arn)"}]}"#
            }
            #expect(try await DynamoDBGetResourcePolicyRequest.policy(of: arn, client: client) == nil)
            let first = try await client.send(DynamoDBPutResourcePolicyRequest(resourceARN: arn, policy: policy("GetItem"), expectedRevisionID: DynamoDBPutResourcePolicyRequest.noPolicy))
            #expect(try await DynamoDBGetResourcePolicyRequest.policy(of: arn, client: client) == DynamoDBResourcePolicy(policy: policy("GetItem"), revisionID: first))

            let busy = await Live.error {
                _ = try await client.send(DynamoDBPutResourcePolicyRequest(resourceARN: arn, policy: policy("Query"), expectedRevisionID: first))
            }
            #expect(busy?.code == "ResourceInUseException", "\(String(describing: busy))")
            #expect(try await DynamoDBLive.control("POST settle", tables: [table]).status == 200)

            let stale = await Live.error {
                _ = try await client.send(DynamoDBPutResourcePolicyRequest(resourceARN: arn, policy: policy("Query"), expectedRevisionID: DynamoDBPutResourcePolicyRequest.noPolicy))
            }
            #expect(stale?.code == "PolicyNotFoundException", "\(String(describing: stale))")
            let second = try await client.send(DynamoDBPutResourcePolicyRequest(resourceARN: arn, policy: policy("Query"), expectedRevisionID: first))
            #expect(second != first)
            #expect(try await DynamoDBGetResourcePolicyRequest.policy(of: arn, client: client) == DynamoDBResourcePolicy(policy: policy("Query"), revisionID: second))

            let staleDelete = await Live.error { try await client.send(DynamoDBDeleteResourcePolicyRequest(resourceARN: arn, expectedRevisionID: first)) }
            #expect(staleDelete?.code == "PolicyNotFoundException", "\(String(describing: staleDelete))")
            try await client.send(DynamoDBDeleteResourcePolicyRequest(resourceARN: arn, expectedRevisionID: second))
            #expect(try await DynamoDBGetResourcePolicyRequest.policy(of: arn, client: client) == nil)
        }
    }

    @Test("Auto scaling registers a table's reads and an index's writes with Application Auto Scaling and puts target tracking policies; reading them back pairs each range with its policy; scaling changes the table's capacity and leaves an activity; turning it off deregisters the targets: catches a policy read back for the wrong target")
    func autoScaling() async throws {
        let client = try Live.client()
        let table = DynamoDBLive.tableName("tables")
        let definition = DynamoDBTableDefinition(
            tableName: table, partitionKey: Live.pk, billingMode: .provisioned, capacity: DynamoDBCapacityUnits(read: 5, write: 5),
            globalIndexes: [DynamoDBGlobalIndexDefinition(name: "by-status", partitionKey: .init(attributeName: "status", attributeType: .string),
                                                          capacity: DynamoDBCapacityUnits(read: 2, write: 2))])
        _ = try await client.send(DynamoDBCreateTableRequest(definition))
        try await Live.cleaning(table, client) {
            try await Live.wait(client, for: table, until: .active)
            let reads = DynamoDBScalingTarget(table: table, isRead: true)
            let indexWrites = DynamoDBScalingTarget(table: table, index: "by-status", isRead: false)
            try await DynamoDBAutoScaling.apply(DynamoDBAutoScalingSetting(minimum: 5, maximum: 40, targetUtilization: 60), to: reads, client: client)
            try await DynamoDBAutoScaling.apply(DynamoDBAutoScalingSetting(minimum: 2, maximum: 10, targetUtilization: 80, disablesScaleIn: true),
                                                to: indexWrites, client: client)
            let read = try await DynamoDBAutoScaling.read(table: table, indexes: ["by-status"], client: client)
            #expect(Set(read.keys) == [reads, indexWrites])
            #expect(read[reads]?.minimum == 5 && read[reads]?.maximum == 40 && read[reads]?.targetUtilization == 60 && read[reads]?.disablesScaleIn == false)
            #expect(read[reads]?.policyName == reads.policyName)
            #expect(read[indexWrites]?.maximum == 10 && read[indexWrites]?.targetUtilization == 80 && read[indexWrites]?.disablesScaleIn == true)

            // What the alarms would set off: the table's reads scaled to 12.
            let scaled = try await Live.autoscale(table, ["ResourceId": .string(reads.resourceID), "ScalableDimension": .string(reads.scalableDimension), "Capacity": 12])
            #expect(scaled.status == 200, "\(scaled.text)")
            let changed = try #require(try await Live.wait(client, for: table, until: .active).table)
            #expect(changed.provisionedThroughput?.readCapacityUnits == 12)
            let activities = try await client.send(DynamoDBDescribeScalingActivitiesRequest(resourceID: reads.resourceID, maxResults: 10))
            #expect(!activities.isEmpty, "\(activities)")

            try await DynamoDBAutoScaling.remove(reads, client: client)
            try await DynamoDBAutoScaling.remove(indexWrites, client: client)
            try await DynamoDBAutoScaling.remove(indexWrites, client: client)
            #expect(try await DynamoDBAutoScaling.read(table: table, indexes: ["by-status"], client: client).isEmpty)
        }
    }

    @Test("A global table's auto scaling across its replicas: alone, the table is its own one replica; its writes and an index's set once reach a new replica's region too; one replica's reads are its own; Application Auto Scaling in the table's region has the same targets; a region without a replica is refused; writes turned off go everywhere: catches reads changed in every region")
    func replicaAutoScaling() async throws {
        let client = try Live.client()
        let home = DynamoDBLive.region
        let other = try #require(DynamoDBLive.replicaRegions.first { $0 != home })
        let table = DynamoDBLive.tableName("tables")
        let definition = DynamoDBTableDefinition(
            tableName: table, partitionKey: Live.pk, billingMode: .provisioned, capacity: DynamoDBCapacityUnits(read: 5, write: 5),
            globalIndexes: [DynamoDBGlobalIndexDefinition(name: "by-status", partitionKey: .init(attributeName: "status", attributeType: .string),
                                                          capacity: DynamoDBCapacityUnits(read: 2, write: 2))])
        _ = try await client.send(DynamoDBCreateTableRequest(definition))
        try await Live.cleaning(table, client) {
            try await Live.wait(client, for: table, until: .active)
            let alone = try await client.send(DynamoDBDescribeTableReplicaAutoScalingRequest(tableName: table))
            #expect(alone.replicas.map(\.region) == [home] && alone.write == nil && alone.replicas.first?.index(named: "by-status") != nil)

            // A provisioned table's first replica needs write auto scaling, which this sets.
            _ = try await client.send(DynamoDBUpdateTableReplicaAutoScalingRequest(
                tableName: table, writes: .on(DynamoDBAutoScalingSetting(minimum: 5, maximum: 40)),
                indexWrites: ["by-status": .on(DynamoDBAutoScalingSetting(minimum: 2, maximum: 10, targetUtilization: 50))]))
            _ = try await client.send(DynamoDBReplicaUpdatesRequest(tableName: table, changes: [.create(DynamoDBReplicaSettings(regionName: other))]))
            let (global, reports) = try await Live.wait(client, for: table, until: .active)
            #expect(Live.seen(reports).contains { $0.hasPrefix("the replica in \(other) is CREATING") }, "\(Live.seen(reports))")
            #expect(global.map { DynamoDBTableSettings($0).replicas.contains { $0.region == other && $0.status == "ACTIVE" } } == true,
                    "\(global.map { DynamoDBTableSettings($0).replicas } ?? [])")

            let both = try await client.send(DynamoDBDescribeTableReplicaAutoScalingRequest(tableName: table))
            #expect(Set(both.replicas.map(\.region)) == [home, other])
            #expect(both.replicas.allSatisfy { $0.write?.maximum == 40 && $0.index(named: "by-status")?.write?.targetUtilization == 50 }, "\(both)")
            #expect(both.regionsWithOtherWrites.isEmpty)

            let reads = try await client.send(DynamoDBUpdateTableReplicaAutoScalingRequest(
                tableName: table, reads: [other: .on(DynamoDBAutoScalingSetting(minimum: 3, maximum: 30, disablesScaleIn: true))],
                indexReads: [other: ["by-status": .on(DynamoDBAutoScalingSetting(minimum: 1, maximum: 5))]]))
            #expect(reads.replica(in: other)?.read?.maximum == 30 && reads.replica(in: other)?.read?.disablesScaleIn == true)
            #expect(reads.replica(in: other)?.index(named: "by-status")?.read?.maximum == 5 && reads.replica(in: home)?.read == nil)
            let own = try await DynamoDBAutoScaling.read(table: table, indexes: ["by-status"], client: client)
            #expect(own[DynamoDBScalingTarget(table: table, isRead: false)]?.maximum == 40 && own[DynamoDBScalingTarget(table: table, isRead: true)] == nil)

            let nowhere = await Live.error {
                _ = try await client.send(DynamoDBUpdateTableReplicaAutoScalingRequest(tableName: table, reads: ["ap-south-1": .on(DynamoDBAutoScalingSetting(minimum: 1, maximum: 2))]))
            }
            #expect(nowhere?.code == "ValidationException", "\(String(describing: nowhere))")

            let off = try await client.send(DynamoDBUpdateTableReplicaAutoScalingRequest(tableName: table, writes: .off))
            #expect(off.replicas.allSatisfy { $0.write == nil } && off.replica(in: other)?.read != nil)

            _ = try await client.send(DynamoDBReplicaUpdatesRequest(tableName: table, changes: [.delete(region: other)]))
            try await Live.wait(client, for: table, until: .active)
        }
    }

    @Test("The KMS key picker lists the account's enabled customer managed key by its alias, not the disabled one, and finds the AWS managed key without describing its alias; a table made with the customer key names its ARN; switching to the AWS managed key and the Standard-IA class is UPDATING until the waiter sees it ACTIVE: catches a key picker that offers a key DynamoDB refuses")
    func kmsKeysAndClass() async throws {
        let client = try Live.client()
        let choices = try await DynamoDBKMSKeys.choices(client: client)
        #expect(choices.refusal == nil)
        #expect(choices.customerKeys.map(\.displayName).contains("puggledb-test") && !choices.customerKeys.map(\.displayName).contains("puggledb-disabled"),
                "\(choices.customerKeys.map(\.displayName))")
        let key = try #require(choices.customerKeys.first { $0.displayName == "puggledb-test" })
        let table = DynamoDBLive.tableName("tables")
        let definition = DynamoDBTableDefinition(tableName: table, partitionKey: Live.pk, encryption: .customerManaged(key.arn))
        _ = try await client.send(DynamoDBCreateTableRequest(definition))
        try await Live.cleaning(table, client) {
            let active = try #require(try await Live.wait(client, for: table, until: .active).table)
            #expect(DynamoDBTableSettings(active).encryption?.kmsKeyARN == key.arn)
            #expect(try await DynamoDBKMSKeys.keyManager(ofKeyARN: key.arn, client: client) == "CUSTOMER")

            let disabled = await Live.error {
                _ = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: .encryption(.customerManaged("alias/puggledb-disabled"))))
            }
            #expect(disabled?.code == "ValidationException", "\(String(describing: disabled))")

            let switching = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: .encryption(.awsManaged)))
            #expect(switching.tableStatus == "UPDATING")
            let managed = try #require(try await Live.wait(client, for: table, until: .active).table)
            let managedARN = try #require(DynamoDBTableSettings(managed).encryption?.kmsKeyARN)
            #expect(managedARN != key.arn)
            #expect(try await DynamoDBKMSKeys.keyManager(ofKeyARN: managedARN, client: client) == "AWS")

            let classed = try await client.send(DynamoDBUpdateTableRequest(tableName: table, change: .tableClass(.standardInfrequentAccess)))
            #expect(classed.tableStatus == "UPDATING")
            let infrequent = try #require(try await Live.wait(client, for: table, until: .active).table)
            let settings = DynamoDBTableSettings(infrequent)
            #expect(settings.tableClass == .standardInfrequentAccess)
            var log = DynamoDBTableChangeLog()
            log.record(.tableClass, on: DynamoDBTableChangeRules.logKey(of: infrequent))
            log.record(.tableClass, on: DynamoDBTableChangeRules.logKey(of: infrequent))
            #expect(DynamoDBTableChangeRules.refusal(of: .tableClass(.standard), to: infrequent, log: log)?.contains("2 table class changes in 30 days") == true)

            let afterwards = try await DynamoDBKMSKeys.choices(client: client)
            #expect(afterwards.awsManagedKeyARN == managedARN)
        }
    }
}

@Suite("Live: DynamoDB tables on DynamoDB local", .enabled(if: DynamoDBLive.hasLocal), .serialized, .timeLimit(.minutes(2)))
struct DynamoDBTablesLocalLiveTests {
    typealias Live = DynamoDBTablesLive

    @Test("DynamoDB local takes PuggleDB's CreateTable with every setting it knows, its UpdateTable changes and DeleteTable, settling each at once; the waiter returns after one read: catches a request body DynamoDB's own engine refuses")
    func everything() async throws {
        let session = try await DynamoDBLocalTables.session()
        let client = session.client
        let table = DynamoDBLive.tableName("tables")
        let definition = DynamoDBTableDefinition(
            tableName: table, partitionKey: Live.pk, sortKey: Live.sk, billingMode: .provisioned, capacity: DynamoDBCapacityUnits(read: 5, write: 5),
            globalIndexes: [DynamoDBGlobalIndexDefinition(name: "by-status", partitionKey: .init(attributeName: "status", attributeType: .string),
                                                          sortKey: .init(attributeName: "sk", attributeType: .number),
                                                          projection: DynamoDBProjection(projectionType: .include, nonKeyAttributes: ["total"]),
                                                          capacity: DynamoDBCapacityUnits(read: 1, write: 1))],
            localIndexes: [DynamoDBLocalIndexDefinition(name: "by-total", sortKey: .init(attributeName: "total", attributeType: .number),
                                                        projection: DynamoDBProjection(projectionType: .keysOnly))],
            stream: .newImage)
        let created = try await DynamoDBLocalTables.create(DynamoDBCreateTableRequest(definition), table: table, client: client)
        try await Live.cleaning(table, client) {
            #expect(created.tableName == table)
            let (active, reports) = try await Live.wait(client, for: table, until: .active)
            #expect(active?.isActive == true && reports.count == 1)
            #expect(active?.index(named: "by-status") != nil && active?.localSecondaryIndexes.first?.indexName == "by-total")

            for change: DynamoDBTableChange in [
                .createIndex(DynamoDBGlobalIndexDefinition(name: "by-name", partitionKey: .init(attributeName: "name", attributeType: .string),
                                                           capacity: DynamoDBCapacityUnits(read: 1, write: 1))),
                .deleteIndex("by-status"),
                .capacity(DynamoDBCapacityChange(billingMode: .provisioned, table: DynamoDBCapacityUnits(read: 7, write: 5), indexes: ["by-name": DynamoDBCapacityUnits(read: 2, write: 1)])),
                .stream(nil),
                .stream(.keysOnly),
                .capacity(DynamoDBCapacityChange(billingMode: .onDemand)),
            ] {
                let current = try await client.send(DynamoDBDescribeTableRequest(tableName: table))
                try await Live.changeOnLocal(table, change, billingMode: DynamoDBTableSettings(current).billingMode, client: client)
                try await Live.wait(client, for: table, until: .active)
            }
            let changed = try await client.send(DynamoDBDescribeTableRequest(tableName: table))
            let settings = DynamoDBTableSettings(changed)
            #expect(changed.index(named: "by-name") != nil && changed.index(named: "by-status") == nil)
            #expect(settings.streamViewType == .keysOnly && settings.billingMode == .onDemand)

            let ttl = try await client.send(DynamoDBUpdateTimeToLiveRequest(tableName: table, isEnabled: true, attributeName: "expiresAt"))
            #expect(ttl.isOn)
            #expect(try await client.send(DynamoDBDescribeTimeToLiveRequest(tableName: table)).attributeName == "expiresAt")

            _ = try await client.send(DynamoDBDeleteTableRequest(tableName: table))
            let (gone, _) = try await Live.wait(client, for: table, until: .gone)
            #expect(gone == nil)
        }
        await session.close()
    }
}
