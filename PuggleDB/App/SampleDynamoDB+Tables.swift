#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers for the Tables area, as DynamoDB, Application Auto Scaling and AWS KMS would:
/// - CreateTable (CREATING), UpdateTable (UPDATING, a new global index CREATING, then filling, then ACTIVE; one being
///   deleted DELETING, then gone) and DeleteTable (DELETING, then gone). A change settles over `settleSeconds`, a new
///   index filling after `setUpSeconds`, so waits have something to show however often the window reads the table. DeleteTable refuses a table with deletion protection, and changes to a table
///   that isn't ACTIVE get ResourceInUseException, as DynamoDB's do. Capacity decreases are counted as DynamoDB counts them.
/// - DescribeTimeToLive and UpdateTimeToLive (ENABLING in UpdateTimeToLive's reply, ENABLED from the next read; a second
///   change within the hour refused).
/// - Tags (ListTagsOfResource, TagResource, UntagResource) and resource-based policies (GetResourcePolicy,
///   PutResourcePolicy with its revision check, DeleteResourcePolicy).
/// - Application Auto Scaling's scalable targets and target tracking policies, and a global table's across its replicas'
///   regions (DescribeTableReplicaAutoScaling, UpdateTableReplicaAutoScaling: writes everywhere, reads in each region).
/// - AWS KMS: the AWS managed key (alias/aws/dynamodb), an enabled customer managed key (alias/pug-shop), a disabled one
///   (alias/pug-old) and an alias of AWS's whose key doesn't exist yet (alias/aws/s3). DescribeKey on an AWS alias is
///   noted in `tables.kms.awsAliasDescribed`, which the self-test checks never happens.
///
/// What it keeps is in `state.areaState` under keys starting "tables.".
nonisolated extension SampleDynamoDB {
    /// The answer to one of the area's requests (see `SampleDynamoDB.answer`), or nil for a request that isn't its.
    static func tablesAnswer(service: DynamoDBService, target: String, body: Data, state: inout SampleDynamoDBState) -> Data? {
        let request = json(body)
        switch service {
        case .dynamoDB: return SampleDynamoDBTablesAnswers.dynamoDB(operation(target), request, &state)
        case .applicationAutoScaling: return SampleDynamoDBTablesAnswers.autoScaling(operation(target), request, &state)
        case .kms: return SampleDynamoDBTablesAnswers.kms(operation(target), request, &state)
        default: return nil
        }
    }
}

/// The Tables area's answers, by service.
nonisolated enum SampleDynamoDBTablesAnswers {
    typealias S = SampleDynamoDB

    /// How long a change takes to settle: CREATING, UPDATING or DELETING, and a new index set up and filled.
    static let settleSeconds = 2.5
    /// How long a new index is set up before it fills from the table.
    static let setUpSeconds = 0.5

    /// Starts `name`'s settling now.
    static func startSettling(_ name: String, _ state: inout SampleDynamoDBState) {
        state.areaState["tables.settle." + name] = String(now)
    }

    static var now: Double { Date().timeIntervalSince1970 }

    static func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }

    // MARK: DynamoDB

    static func dynamoDB(_ operation: String, _ request: [String: Any], _ state: inout SampleDynamoDBState) -> Data? {
        let name = request["TableName"] as? String ?? ""
        // Tags and policies of streams, backups and the like are other areas'.
        if resourceOperations.contains(operation), !isTableARN(request["ResourceArn"] as? String ?? "") { return nil }
        switch operation {
        case "DescribeTable":
            settle(name, &state)
            return nil
        case "CreateTable":
            return createTable(request, &state)
        case "DeleteTable":
            guard var table = state.tables[name] else { return notFound(name) }
            if table.description["DeletionProtectionEnabled"] as? Bool == true {
                return S.validation("Resource cannot be deleted as it is currently protected against deletion. Disable deletion protection first.")
            }
            guard table.description["TableStatus"] as? String == "ACTIVE" else { return inUse(name, table) }
            table.description["TableStatus"] = "DELETING"
            state.tables[name] = table
            startSettling(name, &state)
            return S.reply(["TableDescription": table.describe()])
        case "UpdateTable":
            // Replicas and witnesses are the Ops area's (SampleDynamoDB+Ops.swift).
            guard request["ReplicaUpdates"] == nil, request["GlobalTableWitnessUpdates"] == nil else { return nil }
            return updateTable(request, &state)
        case "DescribeTimeToLive":
            guard state.tables[name] != nil else { return notFound(name) }
            let key = "tables.ttl." + name
            let parts = (state.areaState[key] ?? "DISABLED|").split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            // ENABLING and DISABLING have settled by the next read.
            let status = parts[0] == "ENABLING" ? "ENABLED" : parts[0] == "DISABLING" ? "DISABLED" : parts[0]
            let attribute = status == "DISABLED" ? "" : parts.count > 1 ? parts[1] : ""
            state.areaState[key] = status + "|" + attribute
            var description: [String: Any] = ["TimeToLiveStatus": status]
            if !attribute.isEmpty { description["AttributeName"] = attribute }
            return S.reply(["TimeToLiveDescription": description])
        case "DescribeTableReplicaAutoScaling":
            guard state.tables[name] != nil else { return notFound(name) }
            return S.reply(["TableAutoScalingDescription": replicaAutoScaling(name, state)])
        case "UpdateTableReplicaAutoScaling":
            return updateReplicaAutoScaling(name, request, &state)
        case "UpdateTimeToLive":
            guard state.tables[name] != nil else { return notFound(name) }
            let specification = request["TimeToLiveSpecification"] as? [String: Any] ?? [:]
            let enabled = specification["Enabled"] as? Bool ?? false
            let attribute = specification["AttributeName"] as? String ?? ""
            if let last = Double(state.areaState["tables.ttlChanged." + name] ?? ""), now - last < 3_600 {
                return S.validation("Time to live has been modified multiple times within a fixed interval")
            }
            state.areaState["tables.ttl." + name] = (enabled ? "ENABLING|" : "DISABLING|") + attribute
            state.areaState["tables.ttlChanged." + name] = String(now)
            return S.reply(["TimeToLiveSpecification": ["Enabled": enabled, "AttributeName": attribute]])
        case "ListTagsOfResource":
            guard let arn = request["ResourceArn"] as? String, table(of: arn, state) != nil else { return notFound(request["ResourceArn"] as? String ?? "") }
            return S.reply(["Tags": tags(arn, state).map { ["Key": $0.key, "Value": $0.value] }])
        case "TagResource":
            guard let arn = request["ResourceArn"] as? String, table(of: arn, state) != nil else { return notFound(request["ResourceArn"] as? String ?? "") }
            var current = tags(arn, state)
            for tag in request["Tags"] as? [[String: Any]] ?? [] {
                guard let key = tag["Key"] as? String else { continue }
                current.removeAll { $0.key == key }
                current.append(DynamoDBTag(key: key, value: tag["Value"] as? String ?? ""))
            }
            if current.count > DynamoDBNaming.maxTags { return S.error("LimitExceededException", "Too many tags on the resource") }
            setTags(current, arn, &state)
            return S.reply([:])
        case "UntagResource":
            guard let arn = request["ResourceArn"] as? String, table(of: arn, state) != nil else { return notFound(request["ResourceArn"] as? String ?? "") }
            let keys = Set(request["TagKeys"] as? [String] ?? [])
            setTags(tags(arn, state).filter { !keys.contains($0.key) }, arn, &state)
            return S.reply([:])
        case "GetResourcePolicy":
            guard let arn = request["ResourceArn"] as? String, table(of: arn, state) != nil else { return notFound(request["ResourceArn"] as? String ?? "") }
            guard let policy = policy(arn, state) else { return noPolicy() }
            return S.reply(["Policy": policy.policy, "RevisionId": policy.revision])
        case "PutResourcePolicy":
            guard let arn = request["ResourceArn"] as? String, table(of: arn, state) != nil else { return notFound(request["ResourceArn"] as? String ?? "") }
            let expected = request["ExpectedRevisionId"] as? String
            let current = policy(arn, state)
            if let expected {
                if expected == "NO_POLICY" ? current != nil : current?.revision != expected { return noPolicy() }
            }
            guard let text = request["Policy"] as? String, (try? JSONSerialization.jsonObject(with: Data(text.utf8))) is [String: Any] else {
                return S.validation("Invalid policy document")
            }
            let revision = String(Int(now * 1000))
            state.areaState["tables.policy." + arn] = revision + "\n" + text
            return S.reply(["RevisionId": revision])
        case "DeleteResourcePolicy":
            guard let arn = request["ResourceArn"] as? String, table(of: arn, state) != nil else { return notFound(request["ResourceArn"] as? String ?? "") }
            guard let current = policy(arn, state) else { return noPolicy() }
            if let expected = request["ExpectedRevisionId"] as? String, expected != current.revision { return noPolicy() }
            state.areaState["tables.policy." + arn] = nil
            return S.reply(["RevisionId": current.revision])
        default:
            return nil
        }
    }

    private static func notFound(_ name: String) -> Data {
        S.error("ResourceNotFoundException", "Requested resource not found: Table: \(name) not found")
    }

    private static func inUse(_ name: String, _ table: SampleDynamoDBTable) -> Data {
        S.error("ResourceInUseException", "Attempt to change a resource which is still in use: Table is being "
            + ((table.description["TableStatus"] as? String) == "CREATING" ? "created" : "updated") + ": \(name)")
    }

    private static func noPolicy() -> Data {
        S.error("PolicyNotFoundException", "Resource-based policy not found for the provided ResourceArn.")
    }

    /// The operations on a resource by its ARN that the area answers for tables.
    private static let resourceOperations: Set<String> = ["ListTagsOfResource", "TagResource", "UntagResource", "GetResourcePolicy",
                                                           "PutResourcePolicy", "DeleteResourcePolicy"]

    /// Whether an ARN is a table's ("arn:aws:dynamodb:<region>:<account>:table/<name>"), not its stream's, a backup's or an index's.
    private static func isTableARN(_ arn: String) -> Bool {
        guard let range = arn.range(of: ":table/") else { return false }
        return !arn[range.upperBound...].contains("/")
    }

    private static func table(of arn: String, _ state: SampleDynamoDBState) -> SampleDynamoDBTable? {
        state.tables.values.first { $0.description["TableArn"] as? String == arn }
    }

    static func tags(_ arn: String, _ state: SampleDynamoDBState) -> [DynamoDBTag] {
        guard let text = state.areaState["tables.tags." + arn],
              let list = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [[String]] else { return [] }
        return list.compactMap { $0.count == 2 ? DynamoDBTag(key: $0[0], value: $0[1]) : nil }
    }

    private static func setTags(_ tags: [DynamoDBTag], _ arn: String, _ state: inout SampleDynamoDBState) {
        let data = (try? JSONSerialization.data(withJSONObject: tags.map { [$0.key, $0.value] })) ?? Data("[]".utf8)
        state.areaState["tables.tags." + arn] = String(decoding: data, as: UTF8.self)
    }

    static func policy(_ arn: String, _ state: SampleDynamoDBState) -> (revision: String, policy: String)? {
        guard let stored = state.areaState["tables.policy." + arn], let newline = stored.firstIndex(of: "\n") else { return nil }
        return (String(stored[..<newline]), String(stored[stored.index(after: newline)...]))
    }

    /// A read of a table that's settling: CREATING or UPDATING turn ACTIVE, a new index fills then turns ACTIVE, an
    /// index being deleted goes, and a table being deleted goes, each when its time has come.
    private static func settle(_ name: String, _ state: inout SampleDynamoDBState) {
        let key = "tables.settle." + name
        guard let started = Double(state.areaState[key] ?? ""), var table = state.tables[name] else { return }
        let elapsed = now - started
        var indexes = table.description["GlobalSecondaryIndexes"] as? [[String: Any]] ?? []
        if elapsed < setUpSeconds {
            return
        } else if elapsed < settleSeconds {
            // A new index has been set up and is filling from the table, which is ACTIVE again meanwhile.
            var filling = false
            for index in indexes.indices where indexes[index]["IndexStatus"] as? String == "CREATING" {
                indexes[index]["Backfilling"] = true
                filling = true
            }
            if filling, table.description["TableStatus"] as? String == "UPDATING" { table.description["TableStatus"] = "ACTIVE" }
        } else {
            state.areaState[key] = nil
            if table.description["TableStatus"] as? String == "DELETING" {
                state.tables[name] = nil
                return
            }
            indexes.removeAll { $0["IndexStatus"] as? String == "DELETING" }
            for index in indexes.indices {
                indexes[index]["IndexStatus"] = "ACTIVE"
                indexes[index]["Backfilling"] = nil
            }
            table.description["TableStatus"] = "ACTIVE"
        }
        if !indexes.isEmpty || table.description["GlobalSecondaryIndexes"] != nil {
            table.description["GlobalSecondaryIndexes"] = indexes.isEmpty ? nil : indexes
        }
        state.tables[name] = table
    }

    private static func throughput(_ value: Any?, onDemand: Bool) -> [String: Any] {
        let request = value as? [String: Any] ?? [:]
        return ["NumberOfDecreasesToday": 0, "ReadCapacityUnits": onDemand ? 0 : int(request["ReadCapacityUnits"]) ?? 0,
                "WriteCapacityUnits": onDemand ? 0 : int(request["WriteCapacityUnits"]) ?? 0]
    }

    private static func createTable(_ request: [String: Any], _ state: inout SampleDynamoDBState) -> Data {
        guard let name = request["TableName"] as? String, !name.isEmpty else { return S.validation("TableName is required") }
        if state.tables[name] != nil { return S.error("ResourceInUseException", "Table already exists: \(name)") }
        let onDemand = request["BillingMode"] as? String == "PAY_PER_REQUEST"
        var description: [String: Any] = [
            "TableName": name, "TableArn": S.tableARN(name), "TableId": UUID().uuidString.lowercased(), "TableStatus": "CREATING",
            "CreationDateTime": now, "KeySchema": request["KeySchema"] ?? [], "AttributeDefinitions": request["AttributeDefinitions"] ?? [],
            "ProvisionedThroughput": throughput(request["ProvisionedThroughput"], onDemand: onDemand),
            "BillingModeSummary": ["BillingMode": onDemand ? "PAY_PER_REQUEST" : "PROVISIONED"],
            "DeletionProtectionEnabled": request["DeletionProtectionEnabled"] as? Bool ?? false,
        ]
        if let indexes = request["GlobalSecondaryIndexes"] as? [[String: Any]] {
            description["GlobalSecondaryIndexes"] = indexes.map { index -> [String: Any] in
                var made = index
                made["IndexStatus"] = "CREATING"
                made["IndexArn"] = S.tableARN(name) + "/index/" + (index["IndexName"] as? String ?? "")
                made["ProvisionedThroughput"] = throughput(index["ProvisionedThroughput"], onDemand: onDemand)
                return made
            }
        }
        if let indexes = request["LocalSecondaryIndexes"] as? [[String: Any]] {
            description["LocalSecondaryIndexes"] = indexes.map { index -> [String: Any] in
                var made = index
                made["IndexArn"] = S.tableARN(name) + "/index/" + (index["IndexName"] as? String ?? "")
                return made
            }
        }
        if let maximum = request["OnDemandThroughput"] { description["OnDemandThroughput"] = maximum }
        if let stream = request["StreamSpecification"] as? [String: Any], stream["StreamEnabled"] as? Bool == true {
            description["StreamSpecification"] = stream
            let label = ISO8601DateFormatter().string(from: Date())
            description["LatestStreamLabel"] = label
            description["LatestStreamArn"] = S.tableARN(name) + "/stream/" + label
        }
        if let sse = request["SSESpecification"] as? [String: Any], sse["Enabled"] as? Bool == true {
            guard let arn = keyARN(reference: sse["KMSMasterKeyId"] as? String) else {
                return S.validation("KMSMasterKeyId \(sse["KMSMasterKeyId"] as? String ?? "") was not found or isn't enabled")
            }
            description["SSEDescription"] = ["Status": "ENABLED", "SSEType": "KMS", "KMSMasterKeyArn": arn]
        }
        if let tableClass = request["TableClass"] as? String { description["TableClassSummary"] = ["TableClass": tableClass] }
        state.tables[name] = SampleDynamoDBTable(description: description, items: [])
        startSettling(name, &state)
        if let tags = request["Tags"] as? [[String: Any]] {
            setTags(tags.compactMap { tag in (tag["Key"] as? String).map { DynamoDBTag(key: $0, value: tag["Value"] as? String ?? "") } },
                    S.tableARN(name), &state)
        }
        if let policy = request["ResourcePolicy"] as? String {
            state.areaState["tables.policy." + S.tableARN(name)] = String(Int(now * 1000)) + "\n" + policy
        }
        return S.reply(["TableDescription": state.tables[name]?.describe() ?? description])
    }

    private static func updateTable(_ request: [String: Any], _ state: inout SampleDynamoDBState) -> Data {
        let name = request["TableName"] as? String ?? ""
        guard var table = state.tables[name] else { return notFound(name) }
        guard table.description["TableStatus"] as? String == "ACTIVE" else { return inUse(name, table) }
        var description = table.description
        var indexes = description["GlobalSecondaryIndexes"] as? [[String: Any]] ?? []
        if let billing = request["BillingMode"] as? String {
            var summary: [String: Any] = ["BillingMode": billing]
            if billing == "PAY_PER_REQUEST" {
                summary["LastUpdateToPayPerRequestDateTime"] = now
                description["ProvisionedThroughput"] = throughput(nil, onDemand: true)
                for index in indexes.indices { indexes[index]["ProvisionedThroughput"] = throughput(nil, onDemand: true) }
            }
            description["BillingModeSummary"] = summary
        }
        if let units = request["ProvisionedThroughput"] as? [String: Any] {
            description["ProvisionedThroughput"] = changed(description["ProvisionedThroughput"], to: units)
        }
        if let maximum = request["OnDemandThroughput"] { description["OnDemandThroughput"] = maximum }
        for update in request["GlobalSecondaryIndexUpdates"] as? [[String: Any]] ?? [] {
            if var create = update["Create"] as? [String: Any] {
                let indexName = create["IndexName"] as? String ?? ""
                if indexes.contains(where: { $0["IndexName"] as? String == indexName }) {
                    return S.validation("One or more parameter values were invalid: Index \(indexName) already exists")
                }
                create["IndexStatus"] = "CREATING"
                create["Backfilling"] = false
                create["IndexArn"] = S.tableARN(name) + "/index/" + indexName
                create["ProvisionedThroughput"] = throughput(create["ProvisionedThroughput"],
                                                             onDemand: (description["BillingModeSummary"] as? [String: Any])?["BillingMode"] as? String != "PROVISIONED")
                indexes.append(create)
                var definitions = description["AttributeDefinitions"] as? [[String: Any]] ?? []
                for definition in request["AttributeDefinitions"] as? [[String: Any]] ?? []
                where !definitions.contains(where: { $0["AttributeName"] as? String == definition["AttributeName"] as? String }) {
                    definitions.append(definition)
                }
                description["AttributeDefinitions"] = definitions
            } else if let delete = update["Delete"] as? [String: Any] {
                guard let position = indexes.firstIndex(where: { $0["IndexName"] as? String == delete["IndexName"] as? String }) else {
                    return S.error("ResourceNotFoundException", "Requested resource not found: Index: \(delete["IndexName"] as? String ?? "") not found")
                }
                indexes[position]["IndexStatus"] = "DELETING"
            } else if let change = update["Update"] as? [String: Any],
                      let position = indexes.firstIndex(where: { $0["IndexName"] as? String == change["IndexName"] as? String }) {
                if let units = change["ProvisionedThroughput"] as? [String: Any] {
                    indexes[position]["ProvisionedThroughput"] = changed(indexes[position]["ProvisionedThroughput"], to: units)
                }
                if let maximum = change["OnDemandThroughput"] { indexes[position]["OnDemandThroughput"] = maximum }
            }
        }
        if !indexes.isEmpty || description["GlobalSecondaryIndexes"] != nil { description["GlobalSecondaryIndexes"] = indexes }
        if let stream = request["StreamSpecification"] as? [String: Any] {
            if stream["StreamEnabled"] as? Bool == true {
                description["StreamSpecification"] = stream
                let label = ISO8601DateFormatter().string(from: Date())
                description["LatestStreamLabel"] = label
                description["LatestStreamArn"] = S.tableARN(name) + "/stream/" + label
            } else {
                description["StreamSpecification"] = nil
            }
        }
        if let sse = request["SSESpecification"] as? [String: Any] {
            if sse["Enabled"] as? Bool == true {
                guard let arn = keyARN(reference: sse["KMSMasterKeyId"] as? String) else {
                    return S.validation("KMSMasterKeyId \(sse["KMSMasterKeyId"] as? String ?? "") was not found or isn't enabled")
                }
                description["SSEDescription"] = ["Status": "ENABLED", "SSEType": "KMS", "KMSMasterKeyArn": arn]
            } else {
                description["SSEDescription"] = nil
            }
        }
        if let tableClass = request["TableClass"] as? String {
            description["TableClassSummary"] = ["TableClass": tableClass, "LastUpdateDateTime": now]
        }
        if let protection = request["DeletionProtectionEnabled"] as? Bool { description["DeletionProtectionEnabled"] = protection }
        description["TableStatus"] = "UPDATING"
        table.description = description
        state.tables[name] = table
        startSettling(name, &state)
        return S.reply(["TableDescription": table.describe()])
    }

    /// Provisioned capacity changed, with a decrease counted as DynamoDB counts it.
    private static func changed(_ current: Any?, to units: [String: Any]) -> [String: Any] {
        var throughput = current as? [String: Any] ?? [:]
        let read = int(units["ReadCapacityUnits"]) ?? 0
        let write = int(units["WriteCapacityUnits"]) ?? 0
        let oldRead = int(throughput["ReadCapacityUnits"]) ?? 0
        let oldWrite = int(throughput["WriteCapacityUnits"]) ?? 0
        if read < oldRead || write < oldWrite {
            throughput["NumberOfDecreasesToday"] = (int(throughput["NumberOfDecreasesToday"]) ?? 0) + 1
            throughput["LastDecreaseDateTime"] = now
        }
        if read > oldRead || write > oldWrite { throughput["LastIncreaseDateTime"] = now }
        throughput["ReadCapacityUnits"] = read
        throughput["WriteCapacityUnits"] = write
        return throughput
    }

    // MARK: AWS KMS

    /// The made-up keys: ID, manager, state, spec, aliases.
    static let keys: [(id: String, manager: String, state: String, spec: String, aliases: [String], description: String)] = [
        ("0b5a7e11-aaaa-4000-8000-000000000001", "AWS", "Enabled", "SYMMETRIC_DEFAULT", ["alias/aws/dynamodb"], "Default key that protects my DynamoDB data"),
        ("1c6b8f22-bbbb-4000-8000-000000000002", "CUSTOMER", "Enabled", "SYMMETRIC_DEFAULT", ["alias/pug-shop"], "Pug Shop tables"),
        ("2d7c9033-cccc-4000-8000-000000000003", "CUSTOMER", "Disabled", "SYMMETRIC_DEFAULT", ["alias/pug-old"], "Retired"),
    ]

    static func keyARN(_ id: String) -> String { "arn:aws:kms:\(S.region):\(S.accountID):key/\(id)" }

    /// The ARN of the enabled key a key ID, ARN or alias names; the AWS managed key for none.
    static func keyARN(reference: String?) -> String? {
        guard let reference, !reference.isEmpty else { return keyARN(keys[0].id) }
        let key = keys.first { key in
            key.id == reference || keyARN(key.id) == reference || key.aliases.contains(reference)
                || key.aliases.contains { "arn:aws:kms:\(S.region):\(S.accountID):\($0)" == reference }
        }
        guard let key, key.state == "Enabled" else { return nil }
        return keyARN(key.id)
    }

    static func kms(_ operation: String, _ request: [String: Any], _ state: inout SampleDynamoDBState) -> Data? {
        switch operation {
        case "ListAliases":
            var aliases: [[String: Any]] = keys.flatMap { key in
                key.aliases.map { ["AliasName": $0, "AliasArn": "arn:aws:kms:\(S.region):\(S.accountID):\($0)", "TargetKeyId": key.id] }
            }
            aliases.append(["AliasName": "alias/aws/s3", "AliasArn": "arn:aws:kms:\(S.region):\(S.accountID):alias/aws/s3"])
            return S.reply(["Aliases": aliases, "Truncated": false])
        case "ListKeys":
            return S.reply(["Keys": keys.map { ["KeyId": $0.id, "KeyArn": keyARN($0.id)] }, "Truncated": false])
        case "DescribeKey":
            let reference = request["KeyId"] as? String ?? ""
            if reference.hasPrefix("alias/aws/") || reference.contains(":alias/aws/") { state.areaState["tables.kms.awsAliasDescribed"] = reference }
            guard let key = keys.first(where: { $0.id == reference || keyARN($0.id) == reference || $0.aliases.contains(reference) }) else {
                return S.reply(["__type": "NotFoundException", "message": "Key '\(reference)' does not exist"])
            }
            return S.reply(["KeyMetadata": [
                "KeyId": key.id, "Arn": keyARN(key.id), "AWSAccountId": S.accountID, "Description": key.description, "KeyManager": key.manager,
                "KeyState": key.state, "Enabled": key.state == "Enabled", "KeySpec": key.spec, "KeyUsage": "ENCRYPT_DECRYPT", "MultiRegion": false,
            ]])
        default:
            return nil
        }
    }

    // MARK: Replica auto scaling

    /// The regions of a table's replicas; a table without replicas is its own one replica.
    private static func replicaRegions(_ table: SampleDynamoDBTable) -> [String] {
        let regions = (table.description["Replicas"] as? [[String: Any]] ?? []).compactMap { $0["RegionName"] as? String }
        return regions.isEmpty ? [S.region] : regions
    }

    /// A TableAutoScalingDescription from the targets in each replica's region.
    private static func replicaAutoScaling(_ name: String, _ state: SampleDynamoDBState) -> [String: Any] {
        guard let table = state.tables[name] else { return [:] }
        let indexes = (table.description["GlobalSecondaryIndexes"] as? [[String: Any]] ?? []).compactMap { $0["IndexName"] as? String }
        let statuses = Dictionary((table.description["Replicas"] as? [[String: Any]] ?? []).compactMap { replica -> (String, String)? in
            guard let region = replica["RegionName"] as? String else { return nil }
            return (region, replica["ReplicaStatus"] as? String ?? "ACTIVE")
        }, uniquingKeysWith: { first, _ in first })
        let replicas: [[String: Any]] = replicaRegions(table).map { region in
            let targets = scaling(state, region: region)
            func settings(_ index: String?, read: Bool) -> [String: Any] {
                let key = "table/\(name)" + (index.map { "/index/" + $0 } ?? "") + "|dynamodb:\(index == nil ? "table" : "index"):\(read ? "Read" : "Write")CapacityUnits"
                guard let target = targets[key] else { return ["AutoScalingDisabled": true] }
                var described: [String: Any] = ["MinimumUnits": target["MinCapacity"] ?? 1, "MaximumUnits": target["MaxCapacity"] ?? 1, "AutoScalingDisabled": false]
                if let policy = target["Policy"] as? [String: Any] {
                    var configuration = policy["Configuration"] as? [String: Any] ?? [:]
                    configuration["PredefinedMetricSpecification"] = nil
                    described["ScalingPolicies"] = [["PolicyName": policy["PolicyName"] ?? "", "TargetTrackingScalingPolicyConfiguration": configuration]]
                }
                return described
            }
            return ["RegionName": region, "ReplicaStatus": statuses[region] ?? "ACTIVE",
                    "ReplicaProvisionedReadCapacityAutoScalingSettings": settings(nil, read: true),
                    "ReplicaProvisionedWriteCapacityAutoScalingSettings": settings(nil, read: false),
                    "GlobalSecondaryIndexes": indexes.map { index in
                        ["IndexName": index, "IndexStatus": "ACTIVE", "ProvisionedReadCapacityAutoScalingSettings": settings(index, read: true),
                         "ProvisionedWriteCapacityAutoScalingSettings": settings(index, read: false)]
                    }]
        }
        return ["TableName": name, "TableStatus": table.description["TableStatus"] ?? "ACTIVE", "Replicas": replicas]
    }

    /// UpdateTableReplicaAutoScaling: writes to every replica's region, reads to the replica's own; every change checked
    /// before any is made.
    private static func updateReplicaAutoScaling(_ name: String, _ request: [String: Any], _ state: inout SampleDynamoDBState) -> Data {
        guard let table = state.tables[name] else { return notFound(name) }
        let regions = replicaRegions(table)
        let indexes = Set((table.description["GlobalSecondaryIndexes"] as? [[String: Any]] ?? []).compactMap { $0["IndexName"] as? String })
        var changes: [(region: String, key: String, metric: String, update: [String: Any])] = []
        func add(_ region: String, _ index: String?, read: Bool, _ update: Any?) {
            guard let update = update as? [String: Any] else { return }
            let resource = "table/\(name)" + (index.map { "/index/" + $0 } ?? "")
            changes.append((region, resource + "|dynamodb:\(index == nil ? "table" : "index"):\(read ? "Read" : "Write")CapacityUnits",
                            read ? "DynamoDBReadCapacityUtilization" : "DynamoDBWriteCapacityUtilization", update))
        }
        for region in regions { add(region, nil, read: false, request["ProvisionedWriteCapacityAutoScalingUpdate"]) }
        for entry in request["GlobalSecondaryIndexUpdates"] as? [[String: Any]] ?? [] {
            guard let index = entry["IndexName"] as? String, indexes.contains(index) else {
                return S.validation("The table \(name) has no global secondary index \(entry["IndexName"] as? String ?? "").")
            }
            for region in regions { add(region, index, read: false, entry["ProvisionedWriteCapacityAutoScalingUpdate"]) }
        }
        for replica in request["ReplicaUpdates"] as? [[String: Any]] ?? [] {
            guard let region = replica["RegionName"] as? String, regions.contains(region) else {
                return S.validation("The table \(name) has no replica in \(replica["RegionName"] as? String ?? "").")
            }
            add(region, nil, read: true, replica["ReplicaProvisionedReadCapacityAutoScalingUpdate"])
            for entry in replica["ReplicaGlobalSecondaryIndexUpdates"] as? [[String: Any]] ?? [] {
                guard let index = entry["IndexName"] as? String, indexes.contains(index) else {
                    return S.validation("The table \(name) has no global secondary index \(entry["IndexName"] as? String ?? "").")
                }
                add(region, index, read: true, entry["ProvisionedReadCapacityAutoScalingUpdate"])
            }
        }
        for change in changes where change.update["AutoScalingDisabled"] as? Bool != true {
            let existing = scaling(state, region: change.region)[change.key]
            let minimum = int(change.update["MinimumUnits"]) ?? int(existing?["MinCapacity"])
            let maximum = int(change.update["MaximumUnits"]) ?? int(existing?["MaxCapacity"])
            guard let minimum, let maximum, minimum >= 1, maximum >= minimum else {
                return S.validation("MinimumUnits must be at least 1 and at most MaximumUnits.")
            }
            let configuration = (change.update["ScalingPolicyUpdate"] as? [String: Any])?["TargetTrackingScalingPolicyConfiguration"] as? [String: Any]
            if let configuration, !(20...90).contains((configuration["TargetValue"] as? NSNumber)?.doubleValue ?? 0) {
                return S.validation("The target value for DynamoDB must be between 20 and 90")
            }
        }
        for change in changes {
            var targets = scaling(state, region: change.region)
            if change.update["AutoScalingDisabled"] as? Bool == true {
                targets[change.key] = nil
            } else {
                var target = targets[change.key] ?? [:]
                if let minimum = int(change.update["MinimumUnits"]) { target["MinCapacity"] = minimum }
                if let maximum = int(change.update["MaximumUnits"]) { target["MaxCapacity"] = maximum }
                if let policy = change.update["ScalingPolicyUpdate"] as? [String: Any] {
                    var configuration = policy["TargetTrackingScalingPolicyConfiguration"] as? [String: Any] ?? [:]
                    configuration["PredefinedMetricSpecification"] = ["PredefinedMetricType": change.metric]
                    let resource = String(change.key.split(separator: "|")[0])
                    target["Policy"] = ["PolicyName": policy["PolicyName"] as? String ?? change.metric + ":" + resource, "Configuration": configuration]
                }
                targets[change.key] = target
            }
            setScaling(targets, region: change.region, &state)
        }
        return S.reply(["TableAutoScalingDescription": replicaAutoScaling(name, state)])
    }

    // MARK: Application Auto Scaling

    /// The scalable targets in `region` (the account's own by default), by "resourceID|dimension": the range and the
    /// policy. Other regions' are a global table's replicas'.
    static func scaling(_ state: SampleDynamoDBState, region: String = S.region) -> [String: [String: Any]] {
        guard let text = state.areaState[scalingKey(region)] else { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: [String: Any]] ?? [:]
    }

    private static func setScaling(_ targets: [String: [String: Any]], region: String = S.region, _ state: inout SampleDynamoDBState) {
        let data = (try? JSONSerialization.data(withJSONObject: targets, options: [.sortedKeys])) ?? Data("{}".utf8)
        state.areaState[scalingKey(region)] = String(decoding: data, as: UTF8.self)
    }

    private static func scalingKey(_ region: String) -> String {
        region == S.region ? "tables.scaling" : "tables.scaling." + region
    }

    private static func scalingError(_ code: String, _ message: String) -> Data {
        S.reply(["__type": code, "Message": message])
    }

    static func autoScaling(_ operation: String, _ request: [String: Any], _ state: inout SampleDynamoDBState) -> Data? {
        guard request["ServiceNamespace"] as? String == "dynamodb" else {
            return scalingError("ValidationException", "Unsupported service namespace")
        }
        let resource = request["ResourceId"] as? String ?? ""
        let dimension = request["ScalableDimension"] as? String ?? ""
        let key = resource + "|" + dimension
        var targets = scaling(state)
        let missing = "No scalable target registered for service namespace: dynamodb, resource ID: \(resource), scalable dimension: \(dimension)"
        switch operation {
        case "RegisterScalableTarget":
            let minimum = int(request["MinCapacity"]) ?? 1
            let maximum = int(request["MaxCapacity"]) ?? minimum
            guard minimum <= maximum else { return scalingError("ValidationException", "Minimum capacity cannot be greater than maximum capacity") }
            var target = targets[key] ?? [:]
            target["MinCapacity"] = minimum
            target["MaxCapacity"] = maximum
            targets[key] = target
            setScaling(targets, &state)
            return S.reply(["ScalableTargetARN": "arn:aws:application-autoscaling:\(S.region):\(S.accountID):scalable-target/\(UUID().uuidString.lowercased())"])
        case "PutScalingPolicy":
            guard var target = targets[key] else { return scalingError("ObjectNotFoundException", missing) }
            let configuration = request["TargetTrackingScalingPolicyConfiguration"] as? [String: Any] ?? [:]
            let value = (configuration["TargetValue"] as? NSNumber)?.doubleValue ?? 0
            guard (20...90).contains(value) else {
                return scalingError("ValidationException", "The target value for DynamoDB must be between 20 and 90")
            }
            target["Policy"] = ["PolicyName": request["PolicyName"] as? String ?? "", "Configuration": configuration]
            targets[key] = target
            setScaling(targets, &state)
            return S.reply(["PolicyARN": "arn:aws:autoscaling:\(S.region):\(S.accountID):scalingPolicy:policy/\(request["PolicyName"] as? String ?? "")",
                            "Alarms": [["AlarmName": "TargetTracking-\(resource)-AlarmHigh"], ["AlarmName": "TargetTracking-\(resource)-AlarmLow"]]])
        case "DeregisterScalableTarget":
            guard targets[key] != nil else { return scalingError("ObjectNotFoundException", missing) }
            targets[key] = nil
            setScaling(targets, &state)
            return S.reply([:])
        case "DescribeScalableTargets":
            let wanted = Set(request["ResourceIds"] as? [String] ?? [])
            let list = targets.keys.sorted().compactMap { key -> [String: Any]? in
                let parts = key.split(separator: "|").map(String.init)
                guard parts.count == 2, wanted.isEmpty || wanted.contains(parts[0]), let target = targets[key] else { return nil }
                return ["ServiceNamespace": "dynamodb", "ResourceId": parts[0], "ScalableDimension": parts[1],
                        "MinCapacity": target["MinCapacity"] ?? 1, "MaxCapacity": target["MaxCapacity"] ?? 1]
            }
            return S.reply(["ScalableTargets": list])
        case "DescribeScalingPolicies":
            let list = targets.keys.sorted().compactMap { key -> [String: Any]? in
                let parts = key.split(separator: "|").map(String.init)
                guard parts.count == 2, resource.isEmpty || parts[0] == resource, let policy = targets[key]?["Policy"] as? [String: Any] else { return nil }
                return ["PolicyName": policy["PolicyName"] ?? "", "ServiceNamespace": "dynamodb", "ResourceId": parts[0], "ScalableDimension": parts[1],
                        "PolicyType": "TargetTrackingScaling", "TargetTrackingScalingPolicyConfiguration": policy["Configuration"] ?? [:]]
            }
            return S.reply(["ScalingPolicies": list])
        case "DescribeScalingActivities":
            return S.reply(["ScalingActivities": []])
        default:
            return nil
        }
    }
}
#endif
