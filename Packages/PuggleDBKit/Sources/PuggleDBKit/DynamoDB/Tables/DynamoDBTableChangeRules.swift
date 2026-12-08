import Foundation

/// The changes PuggleDB has made to tables, with when, for the limits DynamoDB counts over hours or days that
/// DescribeTable doesn't fully show: switches to on-demand (4 in 24 hours; DescribeTable gives only the last), table
/// class changes (2 in 30 days; it gives only the last), encryption key changes (it gives none), time to live (1 an
/// hour) and resource-based policies (15 seconds apart). Tables are known by their ARN.
public struct DynamoDBTableChangeLog: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case switchToOnDemand
        case tableClass
        case encryption
        case timeToLive
        case resourcePolicy
    }

    public struct Entry: Hashable, Sendable, Codable {
        public var resource: String
        public var kind: Kind
        public var date: Date
    }

    public private(set) var entries: [Entry] = []

    public init() {}

    /// Notes a change DynamoDB took.
    public mutating func record(_ kind: Kind, on resource: String, at date: Date = Date()) {
        entries.append(Entry(resource: resource, kind: kind, date: date))
        // Nothing counts back further than 30 days.
        entries.removeAll { date.timeIntervalSince($0.date) > 31 * 86_400 }
    }

    /// The times of a kind of change to a resource since `start`, oldest first.
    public func dates(of kind: Kind, on resource: String, since start: Date) -> [Date] {
        entries.filter { $0.kind == kind && $0.resource == resource && $0.date >= start }.map(\.date).sorted()
    }
}

/// What DynamoDB would refuse before it's sent, with a sentence naming the rule: a change while the table or an index
/// is busy, one DynamoDB limits in time (research: DynamoDB Developer Guide, "Service, account, and table quotas" and
/// "Constraints"; "Considerations when choosing a table class"; UpdateTable and "Managing global secondary indexes"):
/// - provisioned to on-demand: 4 times in 24 hours (to provisioned: any time);
/// - provisioned capacity decreases: 4 in a UTC day to start with, then one an hour after an hour without one, 27 in all,
///   counted for the table and each global index apart;
/// - table class: 2 changes in 30 days;
/// - the encryption key: 4 changes in 24 hours, then one more after 6 hours without one (the AWS owned key always);
/// - time to live: 1 change an hour;
/// - a resource-based policy: 15 seconds between changes.
///
/// Each returns nil when the change may be sent; DynamoDB still decides, and its refusal is shown in its words.
public enum DynamoDBTableChangeRules {
    /// The table's key in the change log: its ARN, else its name.
    public static func logKey(of table: DynamoDBTableDescription) -> String {
        table.tableARN ?? table.tableName
    }

    // MARK: UpdateTable

    /// Why DynamoDB wouldn't take `change` to `table` now; nil when it would.
    public static func refusal(of change: DynamoDBTableChange, to table: DynamoDBTableDescription, log: DynamoDBTableChangeLog = DynamoDBTableChangeLog(),
                               now: Date = Date()) -> String? {
        if let busy = busyRefusal(table, change: change) { return busy }
        let settings = DynamoDBTableSettings(table)
        let name = table.tableName
        switch change {
        case .capacity(let capacity):
            return capacityRefusal(capacity, table: table, settings: settings, log: log, now: now)
        case .onDemandMaximum, .warmThroughput:
            return nil
        case .createIndex(let index):
            if table.index(named: index.name) != nil { return "“\(name)” already has an index named “\(index.name)”." }
            if let problem = DynamoDBNaming.problem(tableOrIndexName: index.name, what: "index") { return problem }
            return nil
        case .deleteIndex(let index):
            if table.localSecondaryIndexes.contains(where: { $0.indexName == index }) {
                return "“\(index)” is a local secondary index: those stay as long as their table."
            }
            guard table.globalSecondaryIndexes.contains(where: { $0.indexName == index }) else { return "“\(name)” has no index named “\(index)”." }
            return nil
        case .stream(let type):
            let current = settings.streamViewType
            if let type {
                if current == type { return "The stream is already on, with \(type.displayName.lowercased())." }
                if let current {
                    return "The stream is on with \(current.displayName.lowercased()). DynamoDB can’t change a stream’s view type: turn it off, then "
                        + "on again with the new one (that makes a new stream)."
                }
            } else if current == nil {
                return "The stream is already off."
            }
            return nil
        case .encryption(let key):
            return encryptionRefusal(key, table: table, settings: settings, log: log, now: now)
        case .tableClass(let tableClass):
            let current = settings.tableClass ?? .standard
            if current == tableClass { return "The table class is already \(tableClass.displayName)." }
            var changes = log.dates(of: .tableClass, on: logKey(of: table), since: now.addingTimeInterval(-30 * 86_400))
            if let last = settings.tableClassChanged, now.timeIntervalSince(last) < 30 * 86_400, !changes.contains(where: { abs($0.timeIntervalSince(last)) < 300 }) {
                changes.append(last)
                changes.sort()
            }
            if changes.count >= 2 {
                return "DynamoDB allows 2 table class changes in 30 days, and “\(name)” has had \(changes.count). It can change again "
                    + until(changes[changes.count - 2].addingTimeInterval(30 * 86_400), from: now) + "."
            }
            return nil
        case .deletionProtection(let on):
            if table.deletionProtectionEnabled == on { return "Deletion protection is already \(on ? "on" : "off")." }
            return nil
        }
    }

    /// The table or one of its indexes is busy in a way that rules the change out.
    static func busyRefusal(_ table: DynamoDBTableDescription, change: DynamoDBTableChange) -> String? {
        let name = table.tableName
        switch table.tableStatus {
        case "ACTIVE":
            break
        case "CREATING":
            return "DynamoDB is still creating “\(name)” (it’s CREATING); it takes changes once the table is ACTIVE."
        case "UPDATING":
            return "DynamoDB is still making the last change to “\(name)” (it’s UPDATING), and takes one change at a time. Wait for it to be ACTIVE."
        case "DELETING":
            return "“\(name)” is being deleted."
        case "INACCESSIBLE_ENCRYPTION_CREDENTIALS":
            return "DynamoDB can’t use the KMS key that encrypts “\(name)”, so it takes no changes until the key can be used again."
        case "ARCHIVING", "ARCHIVED":
            return "“\(name)” is archived; restore it from its archival backup to use it again."
        default:
            return "“\(name)” is \(table.tableStatus), not ACTIVE, so DynamoDB takes no changes now."
        }
        let indexes = DynamoDBTableSettings(table).indexes
        let allocating = indexes.first { $0.status == "CREATING" && !$0.isBackfilling }
        let backfilling = indexes.first { $0.status == "CREATING" && $0.isBackfilling }
        let deleting = indexes.first { $0.status == "DELETING" }
        let updating = indexes.first { $0.status == "UPDATING" }
        switch change {
        case .createIndex:
            if let busy = allocating ?? backfilling ?? deleting {
                return "DynamoDB makes or deletes one index of a table at a time, and “\(busy.name)” is still being "
                    + (busy.status == "DELETING" ? "deleted" : "made") + "."
            }
        case .deleteIndex(let index):
            if let busy = indexes.first(where: { $0.name == index }) {
                if busy.status == "DELETING" { return "“\(index)” is already being deleted." }
                if busy.status == "CREATING", !busy.isBackfilling {
                    return "DynamoDB is still setting up “\(index)”; it can be deleted once it starts filling from the table."
                }
            }
            if let other = [allocating, backfilling, deleting].compactMap({ $0 }).first(where: { $0.name != index }) {
                return "DynamoDB makes or deletes one index of a table at a time, and “\(other.name)” is still being "
                    + (other.status == "DELETING" ? "deleted" : "made") + "."
            }
        case .capacity, .onDemandMaximum, .warmThroughput:
            if let allocating {
                return "DynamoDB is setting up the index “\(allocating.name)”, and takes no capacity changes until it starts filling from the table."
            }
            if let updating { return "The index “\(updating.name)” is still UPDATING; DynamoDB takes one capacity change at a time." }
        case .stream, .encryption, .tableClass, .deletionProtection:
            break
        }
        return nil
    }

    private static func capacityRefusal(_ change: DynamoDBCapacityChange, table: DynamoDBTableDescription, settings: DynamoDBTableSettings,
                                        log: DynamoDBTableChangeLog, now: Date) -> String? {
        let name = table.tableName
        let current = settings.billingMode
        switch change.billingMode {
        case .onDemand:
            guard current == .provisioned else { return "“\(name)” is already on-demand." }
            var switches = log.dates(of: .switchToOnDemand, on: logKey(of: table), since: now.addingTimeInterval(-86_400))
            if let last = settings.lastSwitchToOnDemand, now.timeIntervalSince(last) < 86_400,
               !switches.contains(where: { abs($0.timeIntervalSince(last)) < 300 }) {
                switches.append(last)
                switches.sort()
            }
            if switches.count >= 4 {
                return "DynamoDB allows a table to switch from provisioned to on-demand capacity 4 times in 24 hours, and “\(name)” has switched "
                    + "\(switches.count) times. It can switch again " + until(switches[switches.count - 4].addingTimeInterval(86_400), from: now) + "."
            }
            return nil
        case .provisioned:
            guard let capacity = change.table else { return "Enter the table’s read and write capacity units." }
            if capacity.read < 1 || capacity.write < 1 { return "Provisioned capacity is at least 1 read and 1 write capacity unit." }
            if current == .onDemand {
                // Switching to provisioned: any time, with capacity for every global index.
                let missing = table.globalSecondaryIndexes.map(\.indexName).filter { change.indexes[$0] == nil }
                if let first = missing.first { return "Switching to provisioned capacity needs capacity for every global index, “\(first)” too." }
                return nil
            }
            var parts: [(what: String, throughput: DynamoDBProvisionedThroughput?, new: DynamoDBCapacityUnits)] = [("“\(name)”", table.provisionedThroughput, capacity)]
            for (index, units) in change.indexes.sorted(by: { $0.key < $1.key }) {
                parts.append(("the index “\(index)”", settings.index(index)?.provisionedThroughput, units))
            }
            let unchanged = parts.allSatisfy { part in
                guard let throughput = part.throughput else { return false }
                return throughput.readCapacityUnits == part.new.read && throughput.writeCapacityUnits == part.new.write
            }
            if unchanged { return "That’s the capacity “\(name)” has." }
            for part in parts {
                guard let throughput = part.throughput else { continue }
                let decreases = part.new.read < throughput.readCapacityUnits || part.new.write < throughput.writeCapacityUnits
                if decreases, let refusal = decreaseRefusal(part.what, throughput, now: now) { return refusal }
            }
            return nil
        }
    }

    /// DynamoDB's daily budget of decreases (Developer Guide, "Decreasing provisioned throughput"): up to 4 at the start
    /// of a UTC day, then one more an hour as long as there was none in the hour before, 27 in a day. A table's
    /// `NumberOfDecreasesToday` and `LastDecreaseDateTime` say where it is.
    static func decreaseRefusal(_ what: String, _ throughput: DynamoDBProvisionedThroughput, now: Date) -> String? {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        guard let last = throughput.lastDecreaseDateTime, utc.isDate(last, inSameDayAs: now) else { return nil }
        let count = throughput.numberOfDecreasesToday ?? 0
        let tomorrow = utc.startOfDay(for: now).addingTimeInterval(86_400)
        if count >= 27 {
            return "DynamoDB allows 27 decreases of provisioned capacity a day (UTC), and \(what) has had \(count) today. Decrease it again "
                + until(tomorrow, from: now) + ", or raise it now."
        }
        if count >= 4, now.timeIntervalSince(last) < 3_600 {
            return "After a day’s first 4 decreases of provisioned capacity, DynamoDB allows one an hour, and \(what) was decreased "
                + ago(last, from: now) + ". Decrease it again " + until(last.addingTimeInterval(3_600), from: now) + ", or raise it now."
        }
        return nil
    }

    private static func encryptionRefusal(_ key: DynamoDBEncryptionKey, table: DynamoDBTableDescription, settings: DynamoDBTableSettings,
                                          log: DynamoDBTableChangeLog, now: Date) -> String? {
        let name = table.tableName
        if key == .awsOwned {
            // Switching to the AWS owned key is always allowed.
            return settings.encryption == nil ? "“\(name)” is already encrypted with the AWS owned key." : nil
        }
        if case .customerManaged(let id) = key, let arn = settings.encryption?.kmsKeyARN, id == arn {
            return "“\(name)” is already encrypted with that key."
        }
        let changes = log.dates(of: .encryption, on: logKey(of: table), since: now.addingTimeInterval(-86_400))
        guard let last = changes.last, changes.count >= 4 else { return nil }
        if changes.count < 8, now.timeIntervalSince(last) >= 6 * 3_600 { return nil }
        let next = changes.count >= 8 ? changes[changes.count - 8].addingTimeInterval(86_400) : last.addingTimeInterval(6 * 3_600)
        return "DynamoDB allows 4 encryption key changes to a table in 24 hours, then one more after 6 hours without one, and “\(name)” has had "
            + "\(changes.count), the last \(ago(last, from: now)). It can change keys again \(until(next, from: now)); switching to the AWS owned "
            + "key is allowed at any time."
    }

    // MARK: Time to live

    /// Why DynamoDB wouldn't turn time to live on (with `attribute`) or off now; nil when it would.
    public static func refusalOfTimeToLive(enable: Bool, attribute: String, table: DynamoDBTableDescription, current: DynamoDBTimeToLive?,
                                           log: DynamoDBTableChangeLog = DynamoDBTableChangeLog(), now: Date = Date()) -> String? {
        let name = table.tableName
        if attribute.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the attribute that holds each item’s expiry." }
        if let current {
            if current.status == "ENABLING" { return "DynamoDB is still turning time to live on for “\(name)”; that can take up to an hour." }
            if current.status == "DISABLING" { return "DynamoDB is still turning time to live off for “\(name)”; that can take up to an hour." }
            if enable, current.status == "ENABLED" {
                return current.attributeName == attribute ? "Time to live is already on, with “\(attribute)”."
                    : "Time to live is on with “\(current.attributeName ?? "")”. To use another attribute, turn it off, then on again an hour later."
            }
            if !enable, current.status == "DISABLED" { return "Time to live is already off." }
        }
        if let last = log.dates(of: .timeToLive, on: logKey(of: table), since: now.addingTimeInterval(-3_600)).last {
            return "DynamoDB allows one time to live change to a table an hour, and “\(name)” changed \(ago(last, from: now)). It can change again "
                + until(last.addingTimeInterval(3_600), from: now) + "."
        }
        return nil
    }

    // MARK: Resource-based policies

    /// Why DynamoDB wouldn't take another change to a resource's policy now: 15 seconds after the last one.
    public static func refusalOfPolicyChange(on resource: String, log: DynamoDBTableChangeLog = DynamoDBTableChangeLog(), now: Date = Date()) -> String? {
        guard let last = log.dates(of: .resourcePolicy, on: resource, since: now.addingTimeInterval(-15)).last else { return nil }
        let wait = max(1, Int((15 - now.timeIntervalSince(last)).rounded(.up)))
        return "DynamoDB takes another change to a resource-based policy 15 seconds after the last one. Try again in \(wait) "
            + (wait == 1 ? "second." : "seconds.")
    }

    // MARK: DeleteTable

    /// Why DynamoDB wouldn't delete the table now: deletion protection, or the table or an index being made or changed.
    public static func refusalOfDelete(_ table: DynamoDBTableDescription) -> String? {
        let name = table.tableName
        if table.deletionProtectionEnabled {
            return "Deletion protection is on for “\(name)”, so DynamoDB won’t delete it, whoever asks. Turn deletion protection off first."
        }
        switch table.tableStatus {
        case "ACTIVE", "INACCESSIBLE_ENCRYPTION_CREDENTIALS", "ARCHIVED": break
        case "DELETING": return "“\(name)” is already being deleted."
        case "CREATING": return "DynamoDB is still creating “\(name)” (it’s CREATING); it can be deleted once it’s ACTIVE."
        case "UPDATING": return "DynamoDB is still changing “\(name)” (it’s UPDATING); it can be deleted once it’s ACTIVE."
        default: return "“\(name)” is \(table.tableStatus); DynamoDB deletes a table once it’s ACTIVE."
        }
        if let index = table.globalSecondaryIndexes.first(where: { $0.indexStatus == "CREATING" }) {
            return "DynamoDB is still making the index “\(index.indexName)”, and doesn’t delete a table meanwhile."
        }
        return nil
    }

    // MARK: Words

    /// "in about 3 hours", "in about 12 minutes", "in about 4 days", "now".
    static func until(_ date: Date, from now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return "now" }
        return "in about " + span(seconds)
    }

    /// "12 minutes ago", "3 hours ago", "a moment ago".
    static func ago(_ date: Date, from now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        guard seconds >= 60 else { return "a moment ago" }
        return span(seconds) + " ago"
    }

    private static func span(_ seconds: TimeInterval) -> String {
        func unit(_ count: Int, _ name: String) -> String { "\(count) \(name)" + (count == 1 ? "" : "s") }
        if seconds < 90 { return unit(max(1, Int(seconds.rounded())), "second") }
        if seconds < 90 * 60 { return unit(Int((seconds / 60).rounded()), "minute") }
        if seconds < 36 * 3_600 { return unit(Int((seconds / 3_600).rounded()), "hour") }
        return unit(Int((seconds / 86_400).rounded()), "day")
    }
}
