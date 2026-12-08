import AuroraStandIn
import Foundation
import os

/// The table settings DynamoDB local doesn't keep [sse][class][warm]: encryption at rest (`SSESpecification`, shown as
/// `SSEDescription`), the table class (`TableClass`, shown as `TableClassSummary`), warm throughput (`WarmThroughput`,
/// the table's and each global secondary index's), and CreateTable's `Tags` (kept by `DynamoDBStandInTags`).
///
/// CreateTable and UpdateTable have these members checked (a KMS key must be one of the fake AWS KMS's, and enabled) and
/// taken off before DynamoDB local sees them; an UpdateTable that asks for nothing else is answered here. A change makes
/// the table UPDATING for `updateSeconds` in the registry, as any UpdateTable does (so another change, or deleting it,
/// is refused meanwhile), with its encryption or warm throughput UPDATING too; the control endpoint's settle ends it
/// sooner. Deleting a table forgets its settings and tags.
///
/// [sse] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/encryption.howitworks.html
/// [class] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/HowItWorks.TableClasses.html
/// [warm] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/warm-throughput.html
package final class DynamoDBStandInTableSettings: DynamoDBStandInAreaState {
    /// Warm throughput asked for; nil keeps the default.
    package struct Warm: Sendable, Hashable {
        package var read: Int?
        package var write: Int?

        package init(read: Int? = nil, write: Int? = nil) {
            self.read = read
            self.write = write
        }
    }

    /// One table's settings.
    package struct Settings: Sendable, Hashable {
        /// The KMS key the table is encrypted with; nil for the AWS owned key.
        package var keyARN: String?
        package var tableClass = "STANDARD"
        /// When the table class last changed.
        package var classChanged: Date?
        package var warm = Warm()
        package var indexWarm: [String: Warm] = [:]
        /// Until when the last change keeps the table UPDATING, and what it changed ("encryption", "warm", "class").
        package var changeUntil: Date?
        package var changing: Set<String> = []

        package init() {}
    }

    package typealias Key = DynamoDBStandInTags.Key

    private let storage = OSAllocatedUnfairLock<[Key: Settings]>(initialState: [:])

    package init() {}

    /// A table's settings (the defaults for one the stand-in has none for).
    package func settings(of key: Key) -> Settings {
        storage.withLock { $0[key] ?? Settings() }
    }

    func put(_ settings: Settings?, for key: Key) {
        storage.withLock { $0[key] = settings }
    }

    func stored(_ key: Key) -> Settings? {
        storage.withLock { $0[key] }
    }

    /// What the table's last change of these settings changed, while it still runs (by the registry's clock).
    package func changing(_ key: Key, at now: Date) -> Set<String> {
        storage.withLock { storage in
            guard let settings = storage[key], let until = settings.changeUntil, now < until else { return [] }
            return settings.changing
        }
    }

    /// Ends every change of the tables `scope` names (every table's by default) now.
    package func settle(_ scope: DynamoDBStandInScope = .everything) {
        storage.withLock { storage in
            for key in storage.keys where scope.contains(account: key.account, table: key.table) { storage[key]?.changeUntil = nil }
        }
    }

    /// A new table's warm throughput when it asks for none: what an on-demand table starts with, and the least a
    /// provisioned one has [warm].
    static let defaultWarmRead = 12_000
    static let defaultWarmWrite = 4_000
    /// The table classes.
    static let tableClasses = ["STANDARD", "STANDARD_INFREQUENT_ACCESS"]

    // MARK: Hooks

    /// The request filter for CreateTable and UpdateTable.
    package static let filter: DynamoDBStandInRequestFilter = { call in
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix, ["CreateTable", "UpdateTable"].contains(call.operation),
              let table = DynamoDBStandInRewrite.table(in: call.body) else { return nil }
        let owned = (call.operation == "CreateTable" ? ["Tags"] : []) + ["SSESpecification", "TableClass", "WarmThroughput"]
        let indexWarm = (call.body["GlobalSecondaryIndexes"]?.array ?? []).contains { $0["WarmThroughput"] != nil }
            || (call.body["GlobalSecondaryIndexUpdates"]?.array ?? []).contains { $0["Create"]?["WarmThroughput"] != nil || $0["Update"]?["WarmThroughput"] != nil }
        guard owned.contains(where: { call.body[$0] != nil }) || indexWarm else { return nil }
        let key = Key(account: call.account, region: call.region, table: table)
        return call.operation == "CreateTable" ? try await create(&call, key: key) : try await update(&call, key: key)
    }

    /// The decorator: the table's encryption, class and warm throughput, UPDATING while a change of them runs.
    package static let decorate: DynamoDBStandInDecorator = { front, account, region, table, description in
        let state = front.state(DynamoDBStandInTableSettings.self)
        let key = Key(account: account, region: region, table: table)
        // A table made in DynamoDB local by another area (a replica, a restore) keeps what DynamoDB local says.
        let stored = state.stored(key)
        let settings = stored ?? Settings()
        let changing = state.changing(key, at: front.registry.now)
        if let keyARN = settings.keyARN {
            description["SSEDescription"] = .object(["Status": .string(changing.contains("encryption") ? "UPDATING" : "ENABLED"),
                                                     "SSEType": "KMS", "KMSMasterKeyArn": .string(keyARN)])
        } else if stored != nil {
            description["SSEDescription"] = nil
        }
        if stored != nil || description["TableClassSummary"] == nil {
            var summary: [String: DynamoDBStandInJSON] = ["TableClass": .string(settings.tableClass)]
            if let changed = settings.classChanged { summary["LastUpdateDateTime"] = .number(DynamoDBStandInTableSettings.seconds(changed)) }
            description["TableClassSummary"] = .object(summary)
        }
        let onDemand = description["BillingModeSummary"]?["BillingMode"]?.string == "PAY_PER_REQUEST"
        let warmChanging = changing.contains("warm")
        description["WarmThroughput"] = warmThroughput(settings.warm, provisioned: onDemand ? nil : description["ProvisionedThroughput"],
                                                       status: warmChanging ? "UPDATING" : "ACTIVE")
        if var indexes = description["GlobalSecondaryIndexes"]?.array {
            for (position, index) in indexes.enumerated() {
                let name = index["IndexName"]?.string ?? ""
                let status = index["IndexStatus"]?.string == "ACTIVE" ? (warmChanging ? "UPDATING" : "ACTIVE") : index["IndexStatus"]?.string ?? "ACTIVE"
                indexes[position]["WarmThroughput"] = warmThroughput(settings.indexWarm[name] ?? Warm(),
                                                                     provisioned: onDemand ? nil : index["ProvisionedThroughput"], status: status)
            }
            description["GlobalSecondaryIndexes"] = .array(indexes)
        }
    }

    /// The observer: a deleted table's settings and tags are forgotten.
    package static let observe: DynamoDBStandInObserver = { call, status, _ in
        guard status == 200, call.prefix == DynamoDBStandInRouter.dynamoDBPrefix, call.operation == "DeleteTable",
              let table = DynamoDBStandInRewrite.table(in: call.body) else { return }
        let key = Key(account: call.account, region: call.region, table: table)
        call.front.state(DynamoDBStandInTableSettings.self).put(nil, for: key)
        call.front.state(DynamoDBStandInTags.self).forget(key)
    }

    /// The settler: every change ends now.
    package static let settle: DynamoDBStandInSettler = { front, scope in
        front.state(DynamoDBStandInTableSettings.self).settle(scope)
    }

    /// `WarmThroughput` for a table or index: what was asked for, else the defaults, never below its provisioned
    /// capacity.
    static func warmThroughput(_ warm: Warm, provisioned: DynamoDBStandInJSON?, status: String) -> DynamoDBStandInJSON {
        let read = max(warm.read ?? defaultWarmRead, provisioned?["ReadCapacityUnits"]?.int ?? 0)
        let write = max(warm.write ?? defaultWarmWrite, provisioned?["WriteCapacityUnits"]?.int ?? 0)
        return .object(["ReadUnitsPerSecond": .number(String(read)), "WriteUnitsPerSecond": .number(String(write)), "Status": .string(status)])
    }

    static func seconds(_ date: Date) -> String {
        String(format: "%.3f", date.timeIntervalSince1970)
    }

    // MARK: CreateTable and UpdateTable

    /// The owned members a request asks for, checked.
    struct Asked {
        var tags: [DynamoDBStandInTags.Tag]?
        /// Set when SSESpecification was given: the key's ARN, or nil for the AWS owned key.
        var encryption: String??
        var tableClass: String?
        var warm: Warm?
        var indexWarm: [String: Warm] = [:]
    }

    /// Reads and checks the owned members of `call`'s body and takes them off it.
    static func take(_ call: inout DynamoDBStandInCall) throws(DynamoDBStandInError) -> Asked {
        var body = call.body
        var asked = Asked()
        if call.operation == "CreateTable", let tags = body["Tags"] {
            guard let list = tags.array else { throw DynamoDBStandInRules.tagInvalid.error(["reason": "Tags is a list of tags"]) }
            var taken: [DynamoDBStandInTags.Tag] = []
            for entry in list {
                let tag = try DynamoDBStandInTags.tag(entry)
                taken.removeAll { $0.key == tag.key }
                taken.append(tag)
            }
            try DynamoDBStandInTags.checkTotals(taken)
            asked.tags = taken
            body["Tags"] = nil
        }
        if let specification = body["SSESpecification"] {
            asked.encryption = .some(try encryption(specification, call: call))
            body["SSESpecification"] = nil
        }
        if let tableClass = body["TableClass"] {
            guard let name = tableClass.string, tableClasses.contains(name) else {
                throw DynamoDBStandInRules.tableClassInvalid.error(["value": tableClass.string ?? tableClass.text])
            }
            asked.tableClass = name
            body["TableClass"] = nil
        }
        if let warm = body["WarmThroughput"] {
            asked.warm = try self.warm(warm)
            body["WarmThroughput"] = nil
        }
        if var indexes = body["GlobalSecondaryIndexes"]?.array {
            for (position, index) in indexes.enumerated() {
                guard let warm = index["WarmThroughput"], let name = index["IndexName"]?.string else { continue }
                asked.indexWarm[name] = try self.warm(warm)
                indexes[position]["WarmThroughput"] = nil
            }
            body["GlobalSecondaryIndexes"] = .array(indexes)
        }
        if var updates = body["GlobalSecondaryIndexUpdates"]?.array {
            for (position, update) in updates.enumerated() {
                for action in ["Create", "Update"] {
                    guard var change = update[action], let warm = change["WarmThroughput"], let name = change["IndexName"]?.string else { continue }
                    asked.indexWarm[name] = try self.warm(warm)
                    change["WarmThroughput"] = nil
                    updates[position][action] = change
                }
            }
            // An index update that asked for warm throughput alone has nothing left for DynamoDB local.
            updates.removeAll { $0["Update"]?.object.map { Set($0.keys) == ["IndexName"] } == true && $0.object?.count == 1 }
            body["GlobalSecondaryIndexUpdates"] = updates.isEmpty ? nil : .array(updates)
        }
        call.body = body
        return asked
    }

    /// The KMS key an `SSESpecification` asks for: its ARN, or nil for the AWS owned key.
    static func encryption(_ specification: DynamoDBStandInJSON, call: DynamoDBStandInCall) throws(DynamoDBStandInError) -> String? {
        let enabled = specification["Enabled"]?.bool
        let type = specification["SSEType"]?.string
        let keyID = specification["KMSMasterKeyId"]?.string
        if let type, type != "KMS" {
            throw DynamoDBStandInRules.sseTypeInvalid.error(["type": type])
        }
        if enabled == false {
            if keyID != nil { throw DynamoDBStandInRules.sseKeyWithoutEncryption.error() }
            return nil
        }
        guard enabled == true || type != nil || keyID != nil else { return nil }
        let kms = call.front.state(DynamoDBStandInKMS.self)
        guard let keyID else { return kms.managedKey(account: call.account, region: call.region).arn }
        guard let key = kms.key(keyID, account: call.account, region: call.region) else {
            throw DynamoDBStandInRules.sseKeyNotFound.error(["key": keyID])
        }
        guard key.isEnabled else { throw DynamoDBStandInRules.sseKeyDisabled.error(["key": key.arn]) }
        return key.arn
    }

    /// `{"ReadUnitsPerSecond": n, "WriteUnitsPerSecond": n}`, either may be left out, each 1 or more.
    static func warm(_ json: DynamoDBStandInJSON) throws(DynamoDBStandInError) -> Warm {
        func units(_ name: String) throws(DynamoDBStandInError) -> Int? {
            guard let value = json[name], value != .null else { return nil }
            guard let units = value.int, units > 0 else { throw DynamoDBStandInRules.warmInvalid.error(["member": name]) }
            return units
        }
        let warm = Warm(read: try units("ReadUnitsPerSecond"), write: try units("WriteUnitsPerSecond"))
        guard warm.read != nil || warm.write != nil else { throw DynamoDBStandInRules.warmInvalid.error(["member": "ReadUnitsPerSecond"]) }
        return warm
    }

    /// CreateTable: the settings are in place while DynamoDB local makes the table (so its reply shows them), and put
    /// back as they were when it fails.
    static func create(_ call: inout DynamoDBStandInCall, key: Key) async throws -> DynamoDBStandInReply {
        let asked = try take(&call)
        let state = call.front.state(DynamoDBStandInTableSettings.self)
        let tags = call.front.state(DynamoDBStandInTags.self)
        let previous = state.stored(key)
        let previousTags = tags.tags(of: key)
        var settings = Settings()
        settings.keyARN = asked.encryption ?? nil
        settings.tableClass = asked.tableClass ?? "STANDARD"
        settings.warm = asked.warm ?? Warm()
        settings.indexWarm = asked.indexWarm
        state.put(settings, for: key)
        tags.replace(asked.tags ?? [], for: key)
        do {
            let reply = try await call.front.passThrough(call)
            if reply.status != 200 {
                state.put(previous, for: key)
                tags.replace(previousTags, for: key)
            }
            return reply
        } catch {
            state.put(previous, for: key)
            tags.replace(previousTags, for: key)
            throw error
        }
    }

    /// UpdateTable (which the table statuses' filter refused while another change runs): the change starts now; what's
    /// left goes to DynamoDB local, or when nothing is, the change is recorded as DynamoDB local's would be and the
    /// table's description is the reply.
    static func update(_ call: inout DynamoDBStandInCall, key: Key) async throws -> DynamoDBStandInReply {
        let state = call.front.state(DynamoDBStandInTableSettings.self)
        let now = call.front.registry.now
        let asked = try take(&call)
        let described = try await call.front.local("DescribeTable", ["TableName": .string(key.table)], account: call.account, region: call.region)
        var settings = state.settings(of: key)
        var changing: Set<String> = []
        if let encryption = asked.encryption, encryption != settings.keyARN {
            settings.keyARN = encryption
            changing.insert("encryption")
        }
        if let tableClass = asked.tableClass, tableClass != settings.tableClass {
            settings.tableClass = tableClass
            settings.classChanged = now
            changing.insert("class")
        }
        if let warm = asked.warm {
            let current = warmThroughput(settings.warm, provisioned: described["Table"]?["ProvisionedThroughput"], status: "")
            if let read = warm.read, read < current["ReadUnitsPerSecond"]?.int ?? 0 { throw DynamoDBStandInRules.warmDecrease.error() }
            if let write = warm.write, write < current["WriteUnitsPerSecond"]?.int ?? 0 { throw DynamoDBStandInRules.warmDecrease.error() }
            settings.warm = Warm(read: warm.read ?? settings.warm.read, write: warm.write ?? settings.warm.write)
            changing.insert("warm")
        }
        for (index, warm) in asked.indexWarm {
            settings.indexWarm[index] = warm
            changing.insert("warm")
        }
        if !changing.isEmpty {
            settings.changing = changing
            settings.changeUntil = now.addingTimeInterval(call.front.configuration.updateSeconds)
        }
        let rest = (call.body.object ?? [:]).keys.filter { $0 != "TableName" }
        guard rest.isEmpty else {
            let previous = state.stored(key)
            state.put(settings, for: key)
            do {
                return try await call.front.passThrough(call)
            } catch {
                state.put(previous, for: key)
                throw error
            }
        }
        state.put(settings, for: key)
        var reply = DynamoDBStandInJSON.object(["TableDescription": described["Table"] ?? .object([:])]).data
        if !changing.isEmpty { reply = DynamoDBStandInTableStatus.record(call, reply: reply) }
        return DynamoDBStandInReply(body: await DynamoDBStandInOverlay.decorate(reply, operation: "UpdateTable", account: call.account, region: call.region,
                                                                                front: call.front))
    }
}
