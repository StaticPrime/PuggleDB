import Foundation

/// A table as it was at one moment: its description, its time-to-live setting and every item, read from DynamoDB local
/// with consistent reads. Backups keep one, point-in-time recovery keeps one per change, and restores and exports read
/// from them. Items stay as the JSON DynamoDB sent (numbers as their text), so nothing is lost on the way back in.
package struct DynamoDBStandInTableSnapshot: Sendable {
    package var key: DynamoDBStandInProtection.TableKey
    /// The `Table` member of DescribeTable.
    package var description: DynamoDBStandInJSON
    /// The `TimeToLiveDescription` member of DescribeTimeToLive; nil when DynamoDB local had none.
    package var timeToLive: DynamoDBStandInJSON?
    /// Each item, an object of attribute values, in the order Scan gave them.
    package var items: [DynamoDBStandInJSON]
    /// When it was read.
    package var taken: Date

    package init(key: DynamoDBStandInProtection.TableKey, description: DynamoDBStandInJSON, timeToLive: DynamoDBStandInJSON? = nil,
                 items: [DynamoDBStandInJSON], taken: Date) {
        self.key = key
        self.description = description
        self.timeToLive = timeToLive
        self.items = items
        self.taken = taken
    }

    /// Reads `key`'s table from DynamoDB local: DescribeTable, DescribeTimeToLive, then every item by a paged
    /// consistent Scan. Throws `notFound` when the table isn't there.
    package static func take(_ key: DynamoDBStandInProtection.TableKey, front: DynamoDBStandInFront, at date: Date,
                             notFound: DynamoDBStandInRule = DynamoDBStandInRules.protectionTableNotFound) async throws(DynamoDBStandInError) -> Self {
        let description = try await DynamoDBStandInProtection.describe(key, front: front, notFound: notFound)
        let timeToLive = try? await front.local("DescribeTimeToLive", ["TableName": .string(key.table)], account: key.account, region: key.region)
        var items: [DynamoDBStandInJSON] = []
        var start: DynamoDBStandInJSON?
        repeat {
            var request: [String: DynamoDBStandInJSON] = ["TableName": .string(key.table), "ConsistentRead": true]
            if let start { request["ExclusiveStartKey"] = start }
            let page = try await front.local("Scan", .object(request), account: key.account, region: key.region)
            items += page["Items"]?.array ?? []
            start = page["LastEvaluatedKey"].flatMap { $0.object?.isEmpty == false ? $0 : nil }
        } while start != nil
        return DynamoDBStandInTableSnapshot(key: key, description: description, timeToLive: timeToLive?["TimeToLiveDescription"], items: items,
                                            taken: date)
    }

    /// The items' size in bytes, by DynamoDB's arithmetic.
    package var sizeBytes: Int {
        items.reduce(0) { $0 + DynamoDBStandInItemSize.size(ofItem: $1) }
    }

    /// The table's key schema: its partition key's name, then its sort key's when it has one.
    package var keyNames: [String] {
        Self.keyNames(of: description)
    }

    /// The attribute names of a description's key schema, partition key first.
    package static func keyNames(of description: DynamoDBStandInJSON) -> [String] {
        let schema = description["KeySchema"]?.array ?? []
        let hash = schema.filter { $0["KeyType"]?.string == "HASH" }.compactMap { $0["AttributeName"]?.string }
        let range = schema.filter { $0["KeyType"]?.string == "RANGE" }.compactMap { $0["AttributeName"]?.string }
        return hash + range
    }

    /// An item's primary key: its key attributes only.
    package func key(of item: DynamoDBStandInJSON) -> DynamoDBStandInJSON {
        var key: [String: DynamoDBStandInJSON] = [:]
        for name in keyNames {
            if let value = item[name] { key[name] = value }
        }
        return .object(key)
    }
}

/// An item's size the way DynamoDB counts it for backups, exports and imports: each attribute's name in UTF-8 plus its
/// value, a string by its UTF-8 bytes, a number by about one byte per two significant digits plus one, a binary by its
/// bytes, a Boolean or null as one byte, and a list or map as three bytes plus one per element [sizes].
/// [sizes] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/CapacityUnitCalculations.html
package enum DynamoDBStandInItemSize {
    /// An item's size in bytes.
    package static func size(ofItem item: DynamoDBStandInJSON) -> Int {
        (item.object ?? [:]).reduce(0) { $0 + $1.key.utf8.count + size(of: $1.value) }
    }

    /// One attribute value's size in bytes.
    package static func size(of value: DynamoDBStandInJSON) -> Int {
        guard let (type, content) = value.object?.first else { return 0 }
        switch type {
        case "S": return content.string?.utf8.count ?? 0
        case "N": return number(content.string ?? "")
        case "B": return binary(content.string ?? "")
        case "BOOL", "NULL": return 1
        case "SS": return (content.array ?? []).reduce(0) { $0 + ($1.string?.utf8.count ?? 0) }
        case "NS": return (content.array ?? []).reduce(0) { $0 + number($1.string ?? "") }
        case "BS": return (content.array ?? []).reduce(0) { $0 + binary($1.string ?? "") }
        case "L": return 3 + (content.array ?? []).reduce(0) { $0 + size(of: $1) + 1 }
        case "M": return 3 + (content.object ?? [:]).reduce(0) { $0 + $1.key.utf8.count + size(of: $1.value) + 1 }
        default: return 0
        }
    }

    /// A number's size: its significant digits, two to a byte, plus one.
    static func number(_ text: String) -> Int {
        let mantissa = text.prefix { $0 != "e" && $0 != "E" }
        let digits = mantissa.filter(\.isNumber).drop { $0 == "0" }
        let significant = digits.reversed().drop { $0 == "0" }.count
        return max(1, (significant + 1) / 2) + 1
    }

    /// A binary value's size: the bytes its base64 text decodes to.
    static func binary(_ text: String) -> Int {
        Data(base64Encoded: text)?.count ?? text.utf8.count
    }
}
