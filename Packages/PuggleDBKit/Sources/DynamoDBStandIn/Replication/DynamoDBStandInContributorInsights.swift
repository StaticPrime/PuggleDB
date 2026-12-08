import Foundation

/// CloudWatch Contributor Insights for DynamoDB: UpdateContributorInsights, DescribeContributorInsights and
/// ListContributorInsights, which DynamoDB local lacks, and the rules' reports, which CloudWatch's GetInsightRuleReport
/// and DescribeInsightRules read.
///
/// Turning insights on for a table or global secondary index makes its rules (most accessed and most throttled
/// partition keys, and partition and sort keys when it has a sort key; throttled ones only in THROTTLED_KEYS mode);
/// it's ENABLING for a second, then ENABLED. While it's ENABLED, the observer counts each item a request reads or
/// writes: ConsumedThroughputUnits (three times the write units plus the read units) for the accessed rules, and one
/// for each throttled request for the throttled rules.
package enum DynamoDBStandInContributorInsights {
    /// How long ENABLING and DISABLING last.
    static let seconds: Double = 1
    /// The most contributors a report of DynamoDB's rules gives.
    static let contributorLimit = 25
    /// The errors that count as throttles.
    static let throttles: Set<String> = ["ProvisionedThroughputExceededException", "ThrottlingException", "RequestLimitExceeded"]
    /// The operations whose keys are counted.
    static let counted: Set<String> = ["GetItem", "PutItem", "UpdateItem", "DeleteItem", "BatchGetItem", "BatchWriteItem", "TransactGetItems",
                                       "TransactWriteItems", "Query"]

    /// A table, or one of its global secondary indexes.
    package struct Key: Sendable, Hashable, Comparable {
        package var account: String
        package var region: String
        package var table: String
        package var index: String?

        package static func < (lhs: Key, rhs: Key) -> Bool {
            (lhs.table, lhs.index ?? "") < (rhs.table, rhs.index ?? "")
        }

        /// The resource's name in its rules' names: the table's, or the table's and the index's.
        var resource: String { index.map { table + "-" + $0 } ?? table }
    }

    /// One of the rules insights make.
    package struct Rule: Sendable, Hashable {
        package var name: String
        /// Whether it counts partition and sort keys, not only partition keys.
        package var bySortKey: Bool
        /// Whether it counts throttled requests, not accessed items.
        package var throttled: Bool
    }

    /// Insights for a table or index.
    package struct Insight: Sendable {
        package var status: String
        package var until: Date
        package var mode: String
        package var lastUpdate: Date
        /// The key attributes: the partition key's, then the sort key's when there is one.
        package var keyNames: [String]
        package var rules: [Rule]

        var isCounting: Bool { status == "ENABLED" }
    }

    /// The operations, by X-Amz-Target.
    static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".UpdateContributorInsights": { call in try await update(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeContributorInsights": { call in try await describe(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".ListContributorInsights": { call in try await list(call) },
    ]

    // MARK: Operations

    /// The table or index a request names, with the table's description; the index must be one of its global
    /// secondary indexes.
    static func resource(_ call: DynamoDBStandInCall) async throws(DynamoDBStandInError) -> (key: Key, keyNames: [String]) {
        let text = try DynamoDBStandInProtection.required("TableName", in: call.body, as: "tableName")
        let table = try DynamoDBStandInProtection.table(text, call: call)
        let described = try await DynamoDBStandInProtection.describe(table, front: call.front)
        let key = Key(account: table.account, region: table.region, table: table.table, index: call.body["IndexName"]?.string)
        guard let index = key.index else { return (key, DynamoDBStandInTableSnapshot.keyNames(of: described)) }
        guard let found = (described["GlobalSecondaryIndexes"]?.array ?? []).first(where: { $0["IndexName"]?.string == index }) else {
            throw indexNotFound.error(["table": table.table, "index": index])
        }
        return (key, DynamoDBStandInTableSnapshot.keyNames(of: found))
    }

    /// The rules insights in `mode` make for a resource, named for `created`.
    static func ruleSet(for key: Key, mode: String, hasSortKey: Bool, created: Date) -> [Rule] {
        let stamp = String(Int64(created.timeIntervalSince1970 * 1000))
        func rule(_ kind: String) -> Rule {
            Rule(name: "DynamoDBContributorInsights-\(kind)-\(key.resource)-\(stamp)", bySortKey: kind.hasPrefix("SK"), throttled: kind.hasSuffix("T"))
        }
        var kinds = mode == "THROTTLED_KEYS" ? ["PKT"] : ["PKC", "PKT"]
        if hasSortKey { kinds += mode == "THROTTLED_KEYS" ? ["SKT"] : ["SKC", "SKT"] }
        return kinds.map(rule)
    }

    /// The insight of `key`, moved on to now; nil when insights were never turned on for it.
    static func lookup(_ key: Key, front: DynamoDBStandInFront) -> Insight? {
        let now = front.replication.now
        return front.replication.withStorage { storage in
            guard var insight = storage.insights[key] else { return nil }
            if insight.until <= now, insight.status == "ENABLING" || insight.status == "DISABLING" {
                insight.status = insight.status == "ENABLING" ? "ENABLED" : "DISABLED"
                insight.lastUpdate = insight.until
                if insight.status == "DISABLED" { insight.rules = [] }
                storage.insights[key] = insight
            }
            return insight
        }
    }

    /// UpdateContributorInsights: ENABLE or DISABLE, and the mode [ci-up].
    static func update(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let (key, keyNames) = try await resource(call)
        let action = try DynamoDBStandInProtection.required("ContributorInsightsAction", in: call.body, as: "contributorInsightsAction")
        guard action == "ENABLE" || action == "DISABLE" else {
            throw DynamoDBStandInRules.protectionValidation.error(["value": action, "member": "contributorInsightsAction",
                                                                   "constraint": "Member must satisfy enum value set: [ENABLE, DISABLE]"])
        }
        let requested = call.body["ContributorInsightsMode"]?.string
        if let requested, requested != "ACCESSED_AND_THROTTLED_KEYS", requested != "THROTTLED_KEYS" {
            throw DynamoDBStandInRules.protectionValidation.error(["value": requested, "member": "contributorInsightsMode",
                                                                   "constraint": "Member must satisfy enum value set: [ACCESSED_AND_THROTTLED_KEYS, THROTTLED_KEYS]"])
        }
        let current = lookup(key, front: call.front)
        if let current, current.status == "ENABLING" || current.status == "DISABLING" {
            throw inProgress.error(["resource": key.index.map { "the index \($0) of \(key.table)" } ?? "the table \(key.table)", "status": current.status])
        }
        let now = call.front.replication.now
        let mode = requested ?? current?.mode ?? "ACCESSED_AND_THROTTLED_KEYS"
        var next = current ?? Insight(status: "DISABLED", until: now, mode: mode, lastUpdate: now, keyNames: keyNames, rules: [])
        if action == "ENABLE" {
            if next.status != "ENABLED" || next.mode != mode {
                let kept = next.rules.filter(\.throttled)
                let made = ruleSet(for: key, mode: mode, hasSortKey: keyNames.count > 1, created: now)
                next.rules = made.map { rule in kept.first { $0.bySortKey == rule.bySortKey && $0.throttled == rule.throttled } ?? rule }
                next.status = "ENABLING"
                next.until = now.addingTimeInterval(seconds)
                next.lastUpdate = now
            }
            next.mode = mode
            next.keyNames = keyNames
        } else if next.status != "DISABLED" {
            next.status = "DISABLING"
            next.until = now.addingTimeInterval(seconds)
            next.lastUpdate = now
        }
        let saved = next
        call.front.replication.withStorage { $0.insights[key] = saved }
        var reply: [String: DynamoDBStandInJSON] = ["TableName": .string(key.table), "ContributorInsightsStatus": .string(saved.status),
                                                     "ContributorInsightsMode": .string(saved.mode)]
        reply["IndexName"] = key.index.map(DynamoDBStandInJSON.string)
        return .json(.object(reply))
    }

    /// DescribeContributorInsights [ci-de].
    static func describe(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let (key, _) = try await resource(call)
        var reply: [String: DynamoDBStandInJSON] = ["TableName": .string(key.table)]
        reply["IndexName"] = key.index.map(DynamoDBStandInJSON.string)
        guard let insight = lookup(key, front: call.front) else {
            reply["ContributorInsightsStatus"] = "DISABLED"
            return .json(.object(reply))
        }
        reply["ContributorInsightsStatus"] = .string(insight.status)
        reply["ContributorInsightsMode"] = .string(insight.mode)
        reply["LastUpdateDateTime"] = DynamoDBStandInProtection.epoch(insight.lastUpdate)
        if !insight.rules.isEmpty { reply["ContributorInsightsRuleList"] = .array(insight.rules.map { .string($0.name) }) }
        return .json(.object(reply))
    }

    /// ListContributorInsights: a table and its global secondary indexes, or every table and index of the account in
    /// the region that has had insights turned on; MaxResults 1 to 100, paged with NextToken [ci-list].
    static func list(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let limit = call.body["MaxResults"]?.int ?? 100
        guard (1...100).contains(limit) else {
            throw DynamoDBStandInRules.protectionValidation.error(["value": String(limit), "member": "maxResults",
                                                                   "constraint": "Member must have value less than or equal to 100"])
        }
        var keys: [Key]
        if let text = call.body["TableName"]?.string {
            let table = try DynamoDBStandInProtection.table(text, call: call)
            let described = try await DynamoDBStandInProtection.describe(table, front: call.front)
            keys = [Key(account: table.account, region: table.region, table: table.table, index: nil)]
            keys += (described["GlobalSecondaryIndexes"]?.array ?? []).compactMap { $0["IndexName"]?.string }.sorted().map {
                Key(account: table.account, region: table.region, table: table.table, index: $0)
            }
        } else {
            keys = call.front.replication.withStorage { storage in
                storage.insights.keys.filter { $0.account == call.account && $0.region == call.region }
            }.sorted()
        }
        let start = call.body["NextToken"]?.string.flatMap(Int.init) ?? 0
        let page = keys.dropFirst(start).prefix(limit)
        let summaries: [DynamoDBStandInJSON] = page.map { key in
            let insight = lookup(key, front: call.front)
            var summary: [String: DynamoDBStandInJSON] = ["TableName": .string(key.table), "ContributorInsightsStatus": .string(insight?.status ?? "DISABLED")]
            summary["IndexName"] = key.index.map(DynamoDBStandInJSON.string)
            summary["ContributorInsightsMode"] = insight.map { .string($0.mode) }
            return .object(summary)
        }
        var reply: [String: DynamoDBStandInJSON] = ["ContributorInsightsSummaries": .array(summaries)]
        if start + page.count < keys.count { reply["NextToken"] = .string(String(start + page.count)) }
        return .json(.object(reply))
    }

    // MARK: Settling and counting

    /// The settler's part: every ENABLING and DISABLING of the tables `scope` names ends now.
    static func settle(_ front: DynamoDBStandInFront, scope: DynamoDBStandInScope = .everything) {
        let now = front.replication.now
        let keys = front.replication.withStorage { storage in
            let named = storage.insights.keys.filter { scope.contains(account: $0.account, table: $0.table) }
            for key in named where storage.insights[key]?.until ?? now > now { storage.insights[key]?.until = now }
            return named
        }
        for key in keys {
            _ = lookup(key, front: front)
        }
    }

    /// The observer's part: the items a request read or wrote (or was throttled on), counted for the rules of the table
    /// and index insights are on for; a deleted table's insights go with it.
    static func count(_ call: DynamoDBStandInCall, status: Int, body: Data) {
        guard call.prefix == DynamoDBStandInRouter.dynamoDBPrefix else { return }
        let front = call.front
        if call.operation == "DeleteTable", status == 200, let name = call.body["TableName"]?.string {
            let table = DynamoDBStandInRewrite.ARN(name)?.table ?? name
            front.replication.withStorage { storage in
                for key in storage.insights.keys where key.account == call.account && key.region == call.region && key.table == table {
                    storage.insights[key] = nil
                }
            }
            return
        }
        guard counted.contains(call.operation), !front.replication.withStorage({ $0.insights.isEmpty }) else { return }
        let reply = DynamoDBStandInJSON(data: body)
        let throttled: Bool
        if status == 200 {
            throttled = false
        } else if let type = reply?["__type"]?.string, throttles.contains(String(type.split(separator: "#").last ?? "")) {
            throttled = true
        } else {
            return
        }
        let minute = Int64(front.replication.now.timeIntervalSince1970 / 60) * 60
        for (table, index, items, units) in accesses(call, reply: reply) {
            let key = Key(account: call.account, region: call.region, table: table, index: index)
            guard let insight = lookup(key, front: front), insight.isCounting else { continue }
            for item in items {
                let values = insight.keyNames.map { item[$0].map(text) }
                guard let partition = values.first ?? nil else { continue }
                for rule in insight.rules where rule.throttled == throttled {
                    var contributor = [partition]
                    if rule.bySortKey {
                        guard values.count > 1, let sort = values[1] else { continue }
                        contributor.append(sort)
                    }
                    let value = throttled ? 1 : units
                    let ruleKey = RuleKey(account: call.account, region: call.region, rule: rule.name)
                    let keys = contributor
                    front.replication.withStorage { storage in
                        storage.insightCounts[ruleKey, default: [:]][minute, default: [:]][keys, default: DynamoDBStandInMetrics.Stats()].add(value)
                    }
                }
            }
        }
    }

    /// A rule of an account in a region.
    package struct RuleKey: Sendable, Hashable {
        package var account: String
        package var region: String
        package var rule: String
    }

    /// A key attribute's value as a contributor's key shows it: a string's or number's text, a binary's base64.
    static func text(_ value: DynamoDBStandInJSON) -> String {
        value["S"]?.string ?? value["N"]?.string ?? value["B"]?.string ?? value.text
    }

    /// What a request read or wrote: each table (or index) with the items or keys it names and the
    /// ConsumedThroughputUnits each one used.
    static func accesses(_ call: DynamoDBStandInCall, reply: DynamoDBStandInJSON?) -> [(table: String, index: String?, items: [DynamoDBStandInJSON], units: Double)] {
        let body = call.body
        let isWrite = ["PutItem", "UpdateItem", "DeleteItem", "BatchWriteItem", "TransactWriteItems"].contains(call.operation)
        /// The units a table's (or index's) share of the reply's ConsumedCapacity comes to, as ConsumedThroughputUnits.
        func units(_ table: String, index: String?, write: Bool) -> Double {
            let all = reply?["ConsumedCapacity"].map { $0.array ?? [$0] } ?? []
            guard let consumed = all.first(where: { $0["TableName"]?.string == table }) else { return write ? 3 : 1 }
            let share = index.map { consumed["GlobalSecondaryIndexes"]?[$0] } ?? consumed["Table"] ?? consumed
            let read = DynamoDBStandInMetrics.number(share?["ReadCapacityUnits"]) ?? 0
            let written = DynamoDBStandInMetrics.number(share?["WriteCapacityUnits"]) ?? 0
            if read == 0, written == 0, let total = DynamoDBStandInMetrics.number(share?["CapacityUnits"]) { return write ? 3 * total : total }
            return 3 * written + read
        }
        func name(_ text: String) -> String { DynamoDBStandInRewrite.ARN(text)?.table ?? text }
        var found: [(table: String, index: String?, items: [DynamoDBStandInJSON], units: Double)] = []
        switch call.operation {
        case "GetItem", "UpdateItem", "DeleteItem":
            if let table = body["TableName"]?.string, let key = body["Key"] { found.append((name(table), nil, [key], units(name(table), index: nil, write: isWrite))) }
        case "PutItem":
            guard let table = body["TableName"]?.string, let item = body["Item"] else { break }
            found.append((name(table), nil, [item], units(name(table), index: nil, write: true)))
            for index in (reply?["ConsumedCapacity"]?["GlobalSecondaryIndexes"]?.object ?? [:]).keys.sorted() {
                found.append((name(table), index, [item], units(name(table), index: index, write: true)))
            }
        case "Query":
            guard let table = body["TableName"]?.string, let key = queryKey(body) else { break }
            let index = body["IndexName"]?.string
            found.append((name(table), index, [key], units(name(table), index: index, write: false)))
        default:
            var tables: [String: [DynamoDBStandInJSON]] = [:]
            for (table, requests) in body["RequestItems"]?.object ?? [:] {
                if call.operation == "BatchGetItem" {
                    tables[name(table), default: []] += requests["Keys"]?.array ?? []
                } else {
                    tables[name(table), default: []] += (requests.array ?? []).compactMap { $0["PutRequest"]?["Item"] ?? $0["DeleteRequest"]?["Key"] }
                }
            }
            for action in body["TransactItems"]?.array ?? [] {
                for (kind, member) in action.object ?? [:] where kind != "ConditionCheck" {
                    if let table = member["TableName"]?.string, let item = member["Item"] ?? member["Key"] { tables[name(table), default: []].append(item) }
                }
            }
            for (table, items) in tables.sorted(by: { $0.key < $1.key }) where !items.isEmpty {
                found.append((table, nil, items, units(table, index: nil, write: isWrite) / Double(items.count)))
            }
        }
        return found
    }

    /// The key a Query names with equality conditions: each `name = :value` of KeyConditionExpression (or EQ in the
    /// older KeyConditions), as attribute values by name.
    static func queryKey(_ body: DynamoDBStandInJSON) -> DynamoDBStandInJSON? {
        var key: [String: DynamoDBStandInJSON] = [:]
        if let expression = body["KeyConditionExpression"]?.string {
            let names = body["ExpressionAttributeNames"]?.object ?? [:]
            let values = body["ExpressionAttributeValues"]?.object ?? [:]
            for match in expression.matches(of: /([#A-Za-z0-9_]+)\s*=\s*(:[A-Za-z0-9_]+)/) {
                let written = String(match.output.1)
                let attribute = written.hasPrefix("#") ? names[written]?.string ?? written : written
                if let value = values[String(match.output.2)] { key[attribute] = value }
            }
        }
        for (attribute, condition) in body["KeyConditions"]?.object ?? [:] where condition["ComparisonOperator"]?.string == "EQ" {
            key[attribute] = condition["AttributeValueList"]?.array?.first
        }
        return key.isEmpty ? nil : .object(key)
    }

    // MARK: CloudWatch

    /// The rule of the account in the region named `name`, with the insight it belongs to.
    static func rule(named name: String, account: String, region: String, front: DynamoDBStandInFront) -> (rule: Rule, insight: Insight)? {
        let keys = front.replication.withStorage { storage in
            storage.insights.keys.filter { $0.account == account && $0.region == region }
        }
        for key in keys {
            guard let insight = lookup(key, front: front), let rule = insight.rules.first(where: { $0.name == name }) else { continue }
            return (rule, insight)
        }
        return nil
    }

    /// CloudWatch's GetInsightRuleReport for a DynamoDB rule [girr].
    static func report(_ request: DynamoDBStandInJSON, call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        guard let name = request["RuleName"]?.string, !name.isEmpty else { throw DynamoDBStandInCloudWatch.missing("RuleName") }
        guard let start = DynamoDBStandInCloudWatch.time(request["StartTime"]) else { throw DynamoDBStandInCloudWatch.missing("StartTime") }
        guard let end = DynamoDBStandInCloudWatch.time(request["EndTime"]) else { throw DynamoDBStandInCloudWatch.missing("EndTime") }
        guard let period = request["Period"]?.int else { throw DynamoDBStandInCloudWatch.missing("Period") }
        guard period >= 1 else { throw DynamoDBStandInCloudWatch.invalid("The parameter Period must be greater than or equal to 1.") }
        if end <= start { throw DynamoDBStandInCloudWatch.invalid("The parameter StartTime must be less than the parameter EndTime.") }
        let most = request["MaxContributorCount"]?.int ?? 10
        guard (1...100).contains(most) else { throw DynamoDBStandInCloudWatch.invalid("The parameter MaxContributorCount must be from 1 to 100.") }
        let metrics = request["Metrics"]?.array?.compactMap(\.string) ?? []
        let known: Set<String> = ["UniqueContributors", "MaxContributorValue", "SampleCount", "Sum", "Minimum", "Maximum", "Average"]
        if let unknown = metrics.first(where: { !known.contains($0) }) {
            throw DynamoDBStandInCloudWatch.invalid("The value \(unknown) for parameter Metrics is not valid.")
        }
        let order = request["OrderBy"]?.string ?? "Sum"
        guard order == "Sum" || order == "Maximum" else { throw DynamoDBStandInCloudWatch.invalid("The parameter OrderBy must be Sum or Maximum.") }
        guard let found = rule(named: name, account: call.account, region: call.region, front: call.front) else {
            throw DynamoDBStandInServiceRefusal(code: "ResourceNotFoundException", message: "The rule \(name) doesn't exist.", status: 404)
        }
        if most > contributorLimit {
            throw DynamoDBStandInCloudWatch.invalid("Contributor Insights rules DynamoDB makes give at most \(contributorLimit) contributors; MaxContributorCount is \(most).")
        }
        let step = Int64(max(60, (period + 59) / 60 * 60))
        let counts = call.front.replication.withStorage { $0.insightCounts[RuleKey(account: call.account, region: call.region, rule: name)] ?? [:] }
        let from = Int64(start.timeIntervalSince1970), to = Int64(end.timeIntervalSince1970)
        // Each contributor's stats in each period, by the period's start.
        var periods: [Int64: [[String]: DynamoDBStandInMetrics.Stats]] = [:]
        for (minute, contributors) in counts where minute >= from - from % 60 && minute < to {
            let slot = minute - minute % step
            for (contributor, stats) in contributors {
                periods[slot, default: [:]][contributor, default: DynamoDBStandInMetrics.Stats()].merge(stats)
            }
        }
        var totals: [[String]: (sum: Double, maximum: Double)] = [:]
        for contributors in periods.values {
            for (contributor, stats) in contributors {
                let known = totals[contributor] ?? (0, 0)
                totals[contributor] = (known.sum + stats.sum, max(known.maximum, stats.sum))
            }
        }
        let ranked = totals.sorted { lhs, rhs in
            let left = order == "Sum" ? lhs.value.sum : lhs.value.maximum
            let right = order == "Sum" ? rhs.value.sum : rhs.value.maximum
            return left != right ? left > right : lhs.key.lexicographicallyPrecedes(rhs.key)
        }.prefix(most)
        let slots = periods.keys.sorted()
        let contributors: [DynamoDBStandInJSON] = ranked.map { contributor, total in
            ["Keys": .array(contributor.map(DynamoDBStandInJSON.string)),
             "ApproximateAggregateValue": .number(DynamoDBStandInCloudWatch.text(order == "Sum" ? total.sum : total.maximum)),
             "Datapoints": .array(slots.compactMap { slot in
                 periods[slot]?[contributor].map { stats -> DynamoDBStandInJSON in
                     ["Timestamp": .number(String(slot)), "ApproximateValue": .number(DynamoDBStandInCloudWatch.text(stats.sum))]
                 }
             })]
        }
        var reply: [String: DynamoDBStandInJSON] = [
            "KeyLabels": .array((found.rule.bySortKey ? found.insight.keyNames : Array(found.insight.keyNames.prefix(1))).map(DynamoDBStandInJSON.string)),
            "AggregationStatistic": "Sum", "AggregateValue": .number(DynamoDBStandInCloudWatch.text(totals.values.reduce(0) { $0 + $1.sum })),
            "ApproximateUniqueCount": .number(String(totals.count)), "Contributors": .array(contributors),
        ]
        if !metrics.isEmpty {
            reply["MetricDatapoints"] = .array(slots.map { slot in
                let contributors = periods[slot] ?? [:]
                var all = DynamoDBStandInMetrics.Stats()
                for stats in contributors.values { all.merge(stats) }
                var point: [String: DynamoDBStandInJSON] = ["Timestamp": .number(String(slot))]
                for metric in metrics {
                    switch metric {
                    case "UniqueContributors": point[metric] = .number(String(contributors.count))
                    case "MaxContributorValue": point[metric] = .number(DynamoDBStandInCloudWatch.text(contributors.values.map(\.sum).max() ?? 0))
                    default: point[metric] = .number(DynamoDBStandInCloudWatch.text(all.value(of: metric) ?? 0))
                    }
                }
                return .object(point)
            })
        }
        return .object(reply)
    }

    /// CloudWatch's DescribeInsightRules: the account's DynamoDB rules in the region, as managed rules [dir].
    static func describeRules(_ request: DynamoDBStandInJSON, call: DynamoDBStandInCall) -> DynamoDBStandInJSON {
        let keys = call.front.replication.withStorage { storage in
            storage.insights.keys.filter { $0.account == call.account && $0.region == call.region }
        }.sorted()
        var rules: [DynamoDBStandInJSON] = []
        for key in keys {
            guard let insight = lookup(key, front: call.front), insight.status == "ENABLED" else { continue }
            for rule in insight.rules {
                let labels = rule.bySortKey ? insight.keyNames : Array(insight.keyNames.prefix(1))
                let definition: DynamoDBStandInJSON = [
                    "Schema": ["Name": "CloudWatchLogRule", "Version": 1], "AggregateOn": "Sum",
                    "Contribution": ["Keys": .array(labels.map(DynamoDBStandInJSON.string)),
                                     "ValueOf": rule.throttled ? "ThrottleCount" : "ConsumedThroughputUnits"],
                ]
                rules.append(["Name": .string(rule.name), "State": "ENABLED", "Schema": "CloudWatchLogRule/1", "Definition": .string(definition.text),
                              "ManagedRule": true])
            }
        }
        let limit = max(1, request["MaxResults"]?.int ?? 500)
        let start = request["NextToken"]?.string.flatMap(Int.init) ?? 0
        var reply: [String: DynamoDBStandInJSON] = ["InsightRules": .array(Array(rules.dropFirst(start).prefix(limit)))]
        if start + limit < rules.count { reply["NextToken"] = .string(String(start + limit)) }
        return .object(reply)
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [lifecycle, names, counting, reportRule, indexNotFound, inProgress]

    static let howItWorks = DynamoDBStandInRules.guidePage("contributorinsights_HowItWorks")
    static let reportPage = "https://docs.aws.amazon.com/AmazonCloudWatch/latest/APIReference/API_GetInsightRuleReport.html"

    /// Statuses and modes.
    static let lifecycle = DynamoDBStandInRule(
        "insights.lifecycle", sources: [DynamoDBStandInRules.apiPage("UpdateContributorInsights"), DynamoDBStandInRules.apiPage("DescribeContributorInsights"),
                                        DynamoDBStandInRules.apiPage("ListContributorInsights")],
        summary: "UpdateContributorInsights ENABLE answers ENABLING, then ENABLED a second later; DISABLE answers DISABLING, then DISABLED with "
            + "its rules gone. ContributorInsightsMode is ACCESSED_AND_THROTTLED_KEYS unless the request says THROTTLED_KEYS; switching keeps "
            + "the throttled rules. DescribeContributorInsights of a table or index never turned on is DISABLED with no mode; "
            + "ListContributorInsights with a TableName lists the table and its global secondary indexes, and without one every table and "
            + "index that has had insights turned on. A change while one is ENABLING or DISABLING is refused. AWS's timings differ.",
        runSheet: "q13")

    /// Rule names.
    static let names = DynamoDBStandInRule(
        "insights.rules", sources: [howItWorks],
        summary: "The rules are DynamoDBContributorInsights-PKC-, -PKT-, and with a sort key -SKC- and -SKT-, then the table's name (an index's is "
            + "<table>-<index>) and the time they were made in milliseconds; THROTTLED_KEYS mode makes only the -PKT- and -SKT- ones. The "
            + "order of the list and an index's resource name are the stand-in's.", runSheet: "q13")

    /// What's counted.
    static let counting = DynamoDBStandInRule(
        "insights.counting", sources: [howItWorks],
        summary: "While insights are ENABLED, each item GetItem, PutItem, UpdateItem, DeleteItem, BatchGetItem, BatchWriteItem, "
            + "TransactGetItems and TransactWriteItems name, and the key of each Query's equality conditions, adds its "
            + "ConsumedThroughputUnits (3 x write units + read units, from the reply's consumed capacity, shared evenly in batches and "
            + "transactions) to the accessed rules; each one refused with ProvisionedThroughputExceededException, ThrottlingException or "
            + "RequestLimitExceeded adds 1 to the throttled rules. An index counts its Queries and the items PutItem writes to it. PartiQL "
            + "isn't counted, as on AWS. Keys show strings and numbers as their text and binaries in base64.", runSheet: "q13")

    /// GetInsightRuleReport and DescribeInsightRules.
    static let reportRule = DynamoDBStandInRule(
        "insights.report", sources: [reportPage, howItWorks],
        summary: "CloudWatch's GetInsightRuleReport gives a DynamoDB rule's top contributors (OrderBy Sum or Maximum, MaxContributorCount 1 to "
            + "25; more is refused, as DynamoDB's rules allow 25) with a datapoint per Period (from 60 seconds), KeyLabels (the key attributes' "
            + "names), AggregationStatistic Sum, AggregateValue, ApproximateUniqueCount and the asked-for MetricDatapoints; an unknown rule "
            + "is ResourceNotFoundException (404). DescribeInsightRules lists the ENABLED rules as managed rules with the stand-in's own "
            + "Definition.", runSheet: "q13")

    /// An index the table doesn't have.
    static let indexNotFound = DynamoDBStandInRule(
        "insights.index-not-found", sources: [DynamoDBStandInRules.apiPage("UpdateContributorInsights")],
        summary: "An IndexName the table has no global secondary index of is refused with ResourceNotFoundException in the stand-in's words.",
        code: "ResourceNotFoundException", message: "The table {table} has no global secondary index {index}.", runSheet: "q13")

    /// A change while one is under way.
    static let inProgress = DynamoDBStandInRule(
        "insights.in-progress", sources: [DynamoDBStandInRules.apiPage("UpdateContributorInsights")],
        summary: "UpdateContributorInsights while insights are ENABLING or DISABLING is refused with ResourceInUseException in the stand-in's words.",
        code: "ResourceInUseException", message: "Contributor Insights for {resource} are {status}; wait until that's done.", runSheet: "q13")
}
