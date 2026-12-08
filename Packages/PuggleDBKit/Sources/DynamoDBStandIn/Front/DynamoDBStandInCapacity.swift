import AuroraStandIn
import Foundation
import os

/// Capacity enforcement (`--enforce-capacity`, off by default) and what throttling sends.
///
/// Each provisioned table and global secondary index has a read and a write bucket that fills at its capacity units a
/// second and keeps up to 300 seconds' worth (`burstCapacity`); an on-demand one with `OnDemandThroughput` maxima fills
/// at the maximum and keeps one second's worth (`onDemandMaximum`). A request whose table or index has an empty bucket
/// (one holding less than the least such a request costs) is throttled before it reaches DynamoDB local; an answered
/// request's ConsumedCapacity (which the front asks for, by index) comes off the buckets, which may go below empty, as
/// AWS lets a request finish and throttles the next.
///
/// DynamoDB local's descriptions give the capacities; they're kept for two seconds, and forgotten when the table is
/// created, changed or deleted. Writes aren't held to their global secondary indexes' write capacity, since DynamoDB
/// local doesn't say what an index's share of a write is; PartiQL batches and transactions aren't enforced.
package final class DynamoDBStandInCapacity: DynamoDBStandInAreaState {
    /// A read or a write, as throttling reasons name them.
    package enum Kind: String, Sendable, Hashable {
        case read = "Read"
        case write = "Write"
    }

    /// A table, or one of its indexes, that a request reads or writes.
    package struct Target: Sendable, Hashable {
        package var table: String
        package var index: String?

        /// "Table" or "Index", as throttling reasons start.
        package var resourceType: String { index == nil ? "Table" : "Index" }

        /// Its ARN after `prefix` ("arn:aws:dynamodb:us-east-1:123456789012:").
        package func arn(prefix: String) -> String {
            prefix + "table/" + table + (index.map { "/index/" + $0 } ?? "")
        }
    }

    /// What a table's description says about its capacity: per-second rates and how many seconds a bucket keeps, for the
    /// table and each global secondary index; nil rates aren't limited.
    struct Limits: Sendable {
        struct Rates: Sendable {
            var read: Double?
            var write: Double?
            var burstSeconds: Double
            var isOnDemand: Bool

            func rate(_ kind: Kind) -> Double? { kind == .read ? read : write }
        }

        var table: Rates
        var indexes: [String: Rates]
        var fetched: Date
    }

    private struct BucketKey: Hashable {
        var account: String
        var region: String
        var table: String
        var index: String
        var kind: Kind
    }

    private struct Bucket {
        var tokens: Double
        var updated: Date
    }

    private struct TableKey: Hashable {
        var account: String
        var region: String
        var table: String
    }

    private struct Storage {
        var limits: [TableKey: Limits] = [:]
        var buckets: [BucketKey: Bucket] = [:]
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())
    private let clock = OSAllocatedUnfairLock<@Sendable () -> Date>(initialState: { Date() })

    package init() {}

    /// How many seconds of unused provisioned capacity a bucket keeps [burst].
    static let burstSeconds: Double = 300
    /// How long a table's capacities are kept before they're read again.
    static let limitsLifetime: TimeInterval = 2

    /// The time now, unless a test set another clock.
    package var now: Date { clock.withLock { $0 }() }

    /// Sets the clock tests use instead of the time now.
    package func setClock(_ now: @escaping @Sendable () -> Date) {
        clock.withLock { $0 = now }
    }

    // MARK: Hooks

    /// The request filter: throttles a read or write whose table or index has nothing left, when the run enforces
    /// capacity.
    package static let filter: DynamoDBStandInRequestFilter = { call in
        guard call.front.configuration.enforcesCapacity, call.prefix == DynamoDBStandInRouter.dynamoDBPrefix, let kind = kind(of: call) else {
            return nil
        }
        let capacity = call.front.state(DynamoDBStandInCapacity.self)
        for target in targets(of: call) {
            guard let limits = await capacity.limits(of: target.table, call: call) else { continue }
            let isIndex = target.index.map { limits.indexes[$0] != nil } ?? false
            let rates = isIndex ? limits.indexes[target.index ?? ""] : limits.table
            guard let rates, let rate = rates.rate(kind) else { continue }
            let key = BucketKey(account: call.account, region: call.region, table: target.table, index: isIndex ? target.index ?? "" : "", kind: kind)
            guard capacity.tokens(key, rate: rate, burstSeconds: rates.burstSeconds) < least(kind, call: call) else { continue }
            let throttled = Target(table: target.table, index: isIndex ? target.index : nil)
            let limit = rates.isOnDemand ? "MaxOnDemandThroughputExceeded" : "ProvisionedThroughputExceeded"
            let reason = throttlingReason(throttled.resourceType + kind.rawValue + limit, resource: throttled.arn(prefix: call.arnPrefix))
            throw throttle(code: rates.isOnDemand ? "ThrottlingException" : "ProvisionedThroughputExceededException", reasons: [reason])
        }
        return nil
    }

    /// The observer: what an answered request consumed comes off its buckets, and a table that was created, changed or
    /// deleted has its capacities read again.
    package static let observe: DynamoDBStandInObserver = { call, status, body in
        guard call.front.configuration.enforcesCapacity, call.prefix == DynamoDBStandInRouter.dynamoDBPrefix, status == 200 else { return }
        let capacity = call.front.state(DynamoDBStandInCapacity.self)
        if ["CreateTable", "UpdateTable", "DeleteTable"].contains(call.operation), let table = DynamoDBStandInRewrite.table(in: call.body) {
            capacity.forget(TableKey(account: call.account, region: call.region, table: table))
            return
        }
        guard let kind = kind(of: call), let reply = DynamoDBStandInJSON(data: body) else { return }
        let consumed = reply["ConsumedCapacity"].map { $0.array ?? [$0] } ?? []
        let asked = call.body["IndexName"]?.string
        for entry in consumed {
            guard let name = entry["TableName"]?.string else { continue }
            let table = DynamoDBStandInRewrite.ARN(name)?.table ?? name
            let tableKey = TableKey(account: call.account, region: call.region, table: table)
            let indexes = Set(capacity.storage.withLock { $0.limits[tableKey]?.indexes.keys.map { $0 } ?? [] })
            var spent: [String: Double] = [:]
            if let share = entry["Table"] {
                spent[""] = units(share, kind)
                for (_, local) in entry["LocalSecondaryIndexes"]?.object ?? [:] { spent["", default: 0] += units(local, kind) }
                for (index, global) in entry["GlobalSecondaryIndexes"]?.object ?? [:] { spent[index, default: 0] += units(global, kind) }
            } else if let asked, indexes.contains(asked) {
                spent[asked] = units(entry, kind)
            } else {
                spent[""] = units(entry, kind)
            }
            for (index, units) in spent where units > 0 {
                capacity.spend(units, key: BucketKey(account: call.account, region: call.region, table: table, index: index, kind: kind))
            }
        }
    }

    /// The least a request of `kind` can cost, which its bucket must hold for it to be taken: a transaction's two units,
    /// a write's or a strongly consistent read's one, an eventually consistent read's half.
    static func least(_ kind: Kind, call: DynamoDBStandInCall) -> Double {
        if ["TransactGetItems", "TransactWriteItems"].contains(call.operation) { return 2 }
        if kind == .write || call.body["ConsistentRead"] == .bool(true) { return 1 }
        return 0.5
    }

    /// A capacity member's units of `kind`: its ReadCapacityUnits or WriteCapacityUnits, else its CapacityUnits.
    private static func units(_ json: DynamoDBStandInJSON, _ kind: Kind) -> Double {
        func number(_ name: String) -> Double? {
            if case .number(let text) = json[name] { return Double(text) }
            return nil
        }
        return number(kind == .read ? "ReadCapacityUnits" : "WriteCapacityUnits") ?? number("CapacityUnits") ?? 0
    }

    // MARK: Buckets

    /// What's left in a bucket now, filled for the time since it was last used; a new bucket starts with one second's
    /// worth.
    private func tokens(_ key: BucketKey, rate: Double, burstSeconds: Double) -> Double {
        let now = now
        return storage.withLock { storage in
            var bucket = storage.buckets[key] ?? Bucket(tokens: rate, updated: now)
            bucket.tokens = min(rate * burstSeconds, bucket.tokens + rate * max(now.timeIntervalSince(bucket.updated), 0))
            bucket.updated = now
            storage.buckets[key] = bucket
            return bucket.tokens
        }
    }

    /// Takes `units` off a bucket that exists (a table nobody limits has none).
    private func spend(_ units: Double, key: BucketKey) {
        storage.withLock { storage in
            storage.buckets[key]?.tokens -= units
        }
    }

    private func forget(_ table: TableKey) {
        storage.withLock { storage in
            storage.limits[table] = nil
            storage.buckets = storage.buckets.filter { $0.key.account != table.account || $0.key.region != table.region || $0.key.table != table.table }
        }
    }

    /// A table's capacities, read from DynamoDB local's description when they're older than two seconds; nil when
    /// DynamoDB local doesn't describe it.
    private func limits(of table: String, call: DynamoDBStandInCall) async -> Limits? {
        let key = TableKey(account: call.account, region: call.region, table: table)
        let now = now
        if let kept = storage.withLock({ $0.limits[key] }), now.timeIntervalSince(kept.fetched) < Self.limitsLifetime {
            return kept
        }
        guard let described = try? await call.front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: call.region),
              let description = described["Table"] else { return nil }
        let limits = Self.limits(from: description, at: now)
        storage.withLock { $0.limits[key] = limits }
        return limits
    }

    /// The capacities a table description gives.
    static func limits(from description: DynamoDBStandInJSON, at date: Date) -> Limits {
        let onDemand = description["BillingModeSummary"]?["BillingMode"]?.string == "PAY_PER_REQUEST"
        func number(_ json: DynamoDBStandInJSON?, _ name: String) -> Double? {
            if case .number(let text) = json?[name], let value = Double(text), value > 0 { return value }
            return nil
        }
        func rates(_ json: DynamoDBStandInJSON) -> Limits.Rates {
            if onDemand {
                let maxima = json["OnDemandThroughput"]
                return Limits.Rates(read: number(maxima, "MaxReadRequestUnits"), write: number(maxima, "MaxWriteRequestUnits"), burstSeconds: 1,
                                    isOnDemand: true)
            }
            let provisioned = json["ProvisionedThroughput"]
            return Limits.Rates(read: number(provisioned, "ReadCapacityUnits"), write: number(provisioned, "WriteCapacityUnits"),
                                burstSeconds: burstSeconds, isOnDemand: false)
        }
        var indexes: [String: Limits.Rates] = [:]
        for index in description["GlobalSecondaryIndexes"]?.array ?? [] {
            if let name = index["IndexName"]?.string { indexes[name] = rates(index) }
        }
        return Limits(table: rates(description), indexes: indexes, fetched: date)
    }

    // MARK: Requests

    /// Whether a DynamoDB request reads or writes items; nil for the others (and for PartiQL batches and transactions).
    package static func kind(of call: DynamoDBStandInCall) -> Kind? {
        switch call.operation {
        case "GetItem", "BatchGetItem", "Query", "Scan", "TransactGetItems": .read
        case "PutItem", "UpdateItem", "DeleteItem", "BatchWriteItem", "TransactWriteItems": .write
        case "ExecuteStatement":
            call.body["Statement"]?.string.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("SELECT") ? .read : .write }
        default: nil
        }
    }

    /// The tables (and the index, for Query and Scan) a DynamoDB request reads or writes, in its order.
    package static func targets(of call: DynamoDBStandInCall) -> [Target] {
        func name(_ text: String?) -> String? {
            guard let text else { return nil }
            return DynamoDBStandInRewrite.ARN(text)?.table ?? text
        }
        let body = call.body
        switch call.operation {
        case "BatchGetItem", "BatchWriteItem":
            return (body["RequestItems"]?.object?.keys.sorted() ?? []).compactMap { name($0).map { Target(table: $0) } }
        case "TransactGetItems", "TransactWriteItems":
            var seen: [Target] = []
            for item in body["TransactItems"]?.array ?? [] {
                for action in ["Get", "Put", "Update", "Delete", "ConditionCheck"] {
                    if let table = name(item[action]?["TableName"]?.string), !seen.contains(Target(table: table)) { seen.append(Target(table: table)) }
                }
            }
            return seen
        case "ExecuteStatement":
            return body["Statement"]?.string.flatMap(statementTarget).map { [$0] } ?? []
        default:
            guard let table = name(body["TableName"]?.string) else { return [] }
            return [Target(table: table, index: ["Query", "Scan"].contains(call.operation) ? body["IndexName"]?.string : nil)]
        }
    }

    /// The table (and index) a PartiQL statement names after FROM, INTO or UPDATE: `"Music"."ByArtist"`, or a bare name.
    static func statementTarget(_ statement: String) -> Target? {
        let scanner = Scanner(string: statement)
        scanner.charactersToBeSkipped = .whitespacesAndNewlines
        scanner.caseSensitive = false
        while !scanner.isAtEnd {
            guard let word = scanner.scanCharacters(from: .alphanumerics.union(CharacterSet(charactersIn: "_"))) else {
                _ = scanner.scanCharacter()
                continue
            }
            guard ["FROM", "INTO", "UPDATE"].contains(word.uppercased()) else { continue }
            func identifier() -> String? {
                if scanner.scanString("\"") != nil {
                    let text = scanner.scanUpToString("\"")
                    _ = scanner.scanString("\"")
                    return text
                }
                return scanner.scanCharacters(from: .alphanumerics.union(CharacterSet(charactersIn: "_-.")))
            }
            guard let first = identifier() else { return nil }
            if scanner.scanString(".") != nil, let index = identifier() { return Target(table: first, index: index) }
            return Target(table: first)
        }
        return nil
    }

    // MARK: Replies

    /// One throttling reason: `{"reason": …, "resource": <ARN>}`.
    package static func throttlingReason(_ reason: String, resource: String) -> DynamoDBStandInJSON {
        .object(["reason": .string(reason), "resource": .string(resource)])
    }

    /// The throttling error `code` sends with `reasons` (ThrottlingReasons, or throttlingReasons for ThrottlingException),
    /// in `message`'s words or the rule's.
    package static func throttle(code: String, reasons: [DynamoDBStandInJSON], message: String? = nil) -> DynamoDBStandInError {
        let rule = switch code {
        case "RequestLimitExceeded": DynamoDBStandInRules.requestLimitExceeded
        case "ThrottlingException": DynamoDBStandInRules.throttling
        default: DynamoDBStandInRules.provisionedThroughputExceeded
        }
        let member = code == "ThrottlingException" ? "throttlingReasons" : "ThrottlingReasons"
        var error = rule.error(members: reasons.isEmpty ? [:] : [member: .array(reasons)])
        if let message { error.message = message }
        return error
    }
}
