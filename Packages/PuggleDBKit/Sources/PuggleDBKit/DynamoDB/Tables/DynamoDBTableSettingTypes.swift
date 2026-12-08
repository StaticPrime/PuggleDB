import Foundation

/// How a table's reads and writes are paid for: on demand, per request, or provisioned capacity units.
public enum DynamoDBBillingMode: String, Hashable, Sendable, Codable, CaseIterable {
    case onDemand = "PAY_PER_REQUEST"
    case provisioned = "PROVISIONED"

    /// "On-demand", "Provisioned".
    public var displayName: String {
        switch self {
        case .onDemand: "On-demand"
        case .provisioned: "Provisioned"
        }
    }
}

/// A table's or global secondary index's provisioned capacity: read and write capacity units, each at least 1.
public struct DynamoDBCapacityUnits: Hashable, Sendable, Codable {
    public var read: Int
    public var write: Int

    public init(read: Int, write: Int) {
        self.read = read
        self.write = write
    }

    var json: RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("ReadCapacityUnits", read)
        object.set("WriteCapacityUnits", write)
        return object.json
    }
}

/// An on-demand table's or index's most request units a second (`OnDemandThroughput`): a cap of 1 or more, or -1 to take
/// a cap away (UpdateTable only); nil leaves that side as it is.
public struct DynamoDBOnDemandMaximum: Hashable, Sendable, Codable {
    public var read: Int?
    public var write: Int?

    public init(read: Int? = nil, write: Int? = nil) {
        self.read = read
        self.write = write
    }

    /// Both caps taken away.
    public static let removed = DynamoDBOnDemandMaximum(read: -1, write: -1)

    /// Whether it says anything (DynamoDB wants at least one side when it's sent).
    public var isEmpty: Bool { read == nil && write == nil }

    var json: RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("MaxReadRequestUnits", read)
        object.set("MaxWriteRequestUnits", write)
        return object.json
    }

    init?(_ json: RelationalJSONValue?) {
        guard let json else { return nil }
        read = json.wireMember("MaxReadRequestUnits")?.wireInt
        write = json.wireMember("MaxWriteRequestUnits")?.wireInt
        if read == nil, write == nil { return nil }
    }
}

/// Warm throughput: the reads and writes a second a table or index can take at once, which DynamoDB raises as it's used
/// and can be raised ahead of a busy time (raising it is charged).
public struct DynamoDBWarmThroughputUnits: Hashable, Sendable, Codable {
    public var read: Int?
    public var write: Int?

    public init(read: Int? = nil, write: Int? = nil) {
        self.read = read
        self.write = write
    }

    public var isEmpty: Bool { read == nil && write == nil }

    var json: RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("ReadUnitsPerSecond", read)
        object.set("WriteUnitsPerSecond", write)
        return object.json
    }
}

/// What a table's stream records for each changed item.
public enum DynamoDBStreamViewType: String, Hashable, Sendable, Codable, CaseIterable {
    case keysOnly = "KEYS_ONLY"
    case newImage = "NEW_IMAGE"
    case oldImage = "OLD_IMAGE"
    case newAndOldImages = "NEW_AND_OLD_IMAGES"

    /// "Keys only", "New and old images".
    public var displayName: String {
        switch self {
        case .keysOnly: "Keys only"
        case .newImage: "New images"
        case .oldImage: "Old images"
        case .newAndOldImages: "New and old images"
        }
    }
}

/// A table's storage class. Its indexes share it.
public enum DynamoDBTableClass: String, Hashable, Sendable, Codable, CaseIterable {
    case standard = "STANDARD"
    case standardInfrequentAccess = "STANDARD_INFREQUENT_ACCESS"

    /// "Standard", "Standard-IA".
    public var displayName: String {
        switch self {
        case .standard: "Standard"
        case .standardInfrequentAccess: "Standard-IA"
        }
    }
}

/// Which AWS KMS key encrypts a table at rest. Every table is encrypted; this only chooses the key.
public enum DynamoDBEncryptionKey: Hashable, Sendable, Codable {
    /// The AWS owned key: free, and not in the account (DynamoDB's default).
    case awsOwned
    /// The account's AWS managed key for DynamoDB, `alias/aws/dynamodb`.
    case awsManaged
    /// A customer managed key in the table's region, by key ID, key ARN, alias name (`alias/…`) or alias ARN. DynamoDB
    /// takes only symmetric encryption keys.
    case customerManaged(String)

    /// "AWS owned key", "AWS managed key (aws/dynamodb)", "KMS key alias/orders".
    public var displayName: String {
        switch self {
        case .awsOwned: "AWS owned key"
        case .awsManaged: "AWS managed key (aws/dynamodb)"
        case .customerManaged(let key): "Customer managed key " + key
        }
    }

    /// `SSESpecification` as CreateTable or UpdateTable sends it; nil for the AWS owned key on CreateTable, where leaving
    /// it out chooses it.
    func sseSpecification(forUpdate: Bool) -> RelationalJSONValue? {
        var object = DynamoDBWireObject()
        switch self {
        case .awsOwned:
            guard forUpdate else { return nil }
            object.set("Enabled", false)
        case .awsManaged:
            object.set("Enabled", true)
            object.set("SSEType", "KMS")
        case .customerManaged(let key):
            object.set("Enabled", true)
            object.set("SSEType", "KMS")
            object.set("KMSMasterKeyId", key.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return object.json
    }
}

/// A tag on a table or a stream: a key of 1 to 128 characters and a value of up to 256.
public struct DynamoDBTag: Hashable, Sendable, Codable {
    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }

    var json: RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("Key", key)
        object.set("Value", value)
        return object.json
    }
}

/// A table's time to live: the Number attribute holding each item's expiry (in seconds since 1970) and whether
/// DynamoDB deletes expired items.
public struct DynamoDBTimeToLive: Hashable, Sendable {
    /// "ENABLED", "ENABLING", "DISABLED", "DISABLING".
    public var status: String
    /// The attribute, when it's on (or being turned on or off).
    public var attributeName: String?

    public init(status: String, attributeName: String? = nil) {
        self.status = status
        self.attributeName = attributeName
    }

    public var isOn: Bool { status == "ENABLED" || status == "ENABLING" }

    /// Whether DynamoDB is still turning it on or off.
    public var isChanging: Bool { status == "ENABLING" || status == "DISABLING" }

    /// "On (expiresAt)", "Turning on (expiresAt)", "Off".
    public var words: String {
        let attribute = attributeName.map { " (" + $0 + ")" } ?? ""
        switch status {
        case "ENABLED": return "On" + attribute
        case "ENABLING": return "Turning on" + attribute
        case "DISABLING": return "Turning off" + attribute
        default: return "Off"
        }
    }
}

// MARK: Names and limits

/// DynamoDB's rules for names, tags and policies, with its words for them.
public enum DynamoDBNaming {
    /// A table's or index's name: 3 to 255 letters, digits, underscores, hyphens and dots.
    public static func problem(tableOrIndexName name: String, what: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.")
        if name.isEmpty { return "Enter the \(what)’s name." }
        guard (3...255).contains(name.count), name.allSatisfy(allowed.contains) else {
            let article = "aeiou".contains(what.prefix(1)) ? "an" : "a"
            return "“\(name)” can’t be \(article) \(what)’s name: DynamoDB takes 3 to 255 letters, digits, underscores (_), hyphens (-) and dots (.)."
        }
        return nil
    }

    /// A key attribute's name: 1 to 255 bytes of UTF-8.
    public static func problem(keyAttribute name: String) -> String? {
        if name.isEmpty { return "Enter every key attribute’s name." }
        if name.utf8.count > 255 { return "The key attribute “\(name.prefix(40))…” is longer than DynamoDB’s 255 bytes for a key attribute’s name." }
        return nil
    }

    /// The most tags DynamoDB keeps on a table or stream.
    public static let maxTags = 50
    /// The largest resource-based policy DynamoDB takes, in bytes of UTF-8, white space included.
    public static let maxPolicyBytes = 20 * 1024

    /// Why DynamoDB would refuse tags: more than 50, a key that's empty, too long, repeated, starts `aws:` or has other
    /// characters than letters, digits, white space and `+ - = . _ : /` (DynamoDB's own list), or a value over 256 characters.
    public static func problems(tags: [DynamoDBTag]) -> [String] {
        var problems: [String] = []
        if tags.count > maxTags { problems.append("DynamoDB keeps at most \(maxTags) tags on a table, and there are \(tags.count).") }
        var seen: Set<String> = []
        for tag in tags {
            if tag.key.isEmpty {
                problems.append("Every tag needs a key.")
                continue
            }
            if tag.key.count > 128 { problems.append("The tag key “\(tag.key.prefix(30))…” is longer than DynamoDB’s 128 characters.") }
            if tag.value.count > 256 { problems.append("The value of the tag “\(tag.key)” is longer than DynamoDB’s 256 characters.") }
            if tag.key.lowercased().hasPrefix("aws:") { problems.append("Tag keys starting “aws:” are AWS’s own, so “\(tag.key)” can’t be used.") }
            if !seen.insert(tag.key).inserted { problems.append("The tag key “\(tag.key)” is there twice; a key has one value.") }
            for text in [tag.key, tag.value] where !text.allSatisfy(isTagCharacter) {
                problems.append("“\(text)” has characters tags can’t: use letters, digits, spaces and + - = . _ : /.")
                break
            }
        }
        return problems
    }

    private static func isTagCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character.isWhitespace || "+-=._:/".contains(character)
    }

    /// Why DynamoDB would refuse a resource-based policy: empty, not a JSON object, or over 20 KB as it would be sent.
    public static func problem(policy text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "The policy is empty." }
        guard case .object? = try? RelationalJSONParser.parse(trimmed) else { return "The policy isn’t a JSON object." }
        let bytes = trimmed.utf8.count
        if bytes > maxPolicyBytes {
            return "The policy is \(bytes.formatted()) bytes, over DynamoDB’s 20 KB (\(maxPolicyBytes.formatted()) bytes, white space included)."
        }
        return nil
    }

    /// A policy with the white space DynamoDB counts taken out (its members in the same order), or nil when it isn't JSON.
    public static func minified(policy text: String) -> String? {
        guard let json = try? RelationalJSONParser.parse(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return String(decoding: RelationalJSONWriter.bytes(json, pretty: false), as: UTF8.self)
    }

    /// The policy laid out with two spaces a level, or the text as it is when it isn't JSON.
    public static func pretty(policy text: String) -> String {
        guard let json = try? RelationalJSONParser.parse(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return text }
        return String(decoding: RelationalJSONWriter.bytes(json, pretty: true), as: UTF8.self)
    }
}
