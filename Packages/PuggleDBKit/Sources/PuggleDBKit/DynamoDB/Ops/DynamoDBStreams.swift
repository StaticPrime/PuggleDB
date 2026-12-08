import Foundation

/// A table's stream, as ListStreams names it: the current one, or one turned off in the last 24 hours, whose records
/// can still be read.
public struct DynamoDBStreamSummary: Hashable, Sendable, Identifiable {
    public var arn: String
    public var tableName: String
    /// When it was turned on, as the ARN's last part says it: "2026-06-01T09:00:00.000".
    public var label: String

    public init(arn: String, tableName: String, label: String) {
        self.arn = arn
        self.tableName = tableName
        self.label = label
    }

    public var id: String { arn }
}

/// One shard of a stream: a range of sequence numbers holding one partition's changes for a while. A shard with an
/// ending sequence number is closed: its records go on in its children.
public struct DynamoDBStreamShard: Hashable, Sendable, Identifiable {
    public var id: String
    public var parentID: String?
    public var startingSequenceNumber: String?
    /// Nil while the shard is open.
    public var endingSequenceNumber: String?

    public init(id: String, parentID: String? = nil, startingSequenceNumber: String? = nil, endingSequenceNumber: String? = nil) {
        self.id = id
        self.parentID = parentID
        self.startingSequenceNumber = startingSequenceNumber
        self.endingSequenceNumber = endingSequenceNumber
    }

    init(_ json: RelationalJSONValue) {
        let range = json.wireMember("SequenceNumberRange")
        self.init(id: json.wireText("ShardId"), parentID: json.wireMember("ParentShardId")?.wireString,
                  startingSequenceNumber: range?.wireMember("StartingSequenceNumber")?.wireString,
                  endingSequenceNumber: range?.wireMember("EndingSequenceNumber")?.wireString)
    }

    public var isOpen: Bool { endingSequenceNumber == nil }
}

/// A stream's description: its status, what its records hold, and a page of its shards.
public struct DynamoDBStreamDescription: Hashable, Sendable {
    public var arn: String
    public var label: String
    /// "ENABLING", "ENABLED", "DISABLING" or "DISABLED".
    public var status: String
    /// "KEYS_ONLY", "NEW_IMAGE", "OLD_IMAGE" or "NEW_AND_OLD_IMAGES".
    public var viewType: String
    public var tableName: String
    public var created: Date?
    public var shards: [DynamoDBStreamShard]
    /// Where the next page of shards starts; nil on the last page.
    public var lastEvaluatedShardID: String?

    init(_ json: RelationalJSONValue) {
        arn = json.wireText("StreamArn")
        label = json.wireText("StreamLabel")
        status = json.wireText("StreamStatus")
        viewType = json.wireText("StreamViewType")
        tableName = json.wireText("TableName")
        created = json.wireMember("CreationRequestDateTime")?.wireDate
        shards = json.wireObjects("Shards").map(DynamoDBStreamShard.init)
        lastEvaluatedShardID = json.wireMember("LastEvaluatedShardId")?.wireString
    }

    public init(arn: String, label: String, status: String, viewType: String, tableName: String, created: Date? = nil,
                shards: [DynamoDBStreamShard] = [], lastEvaluatedShardID: String? = nil) {
        self.arn = arn
        self.label = label
        self.status = status
        self.viewType = viewType
        self.tableName = tableName
        self.created = created
        self.shards = shards
        self.lastEvaluatedShardID = lastEvaluatedShardID
    }
}

/// Where in a shard reading starts.
public enum DynamoDBShardPosition: Hashable, Sendable {
    /// Its oldest record still kept (records are kept for 24 hours).
    case trimHorizon
    /// After its newest record: only changes made from now on.
    case latest
    /// At the record with this sequence number.
    case atSequenceNumber(String)
    /// Just after the record with this sequence number.
    case afterSequenceNumber(String)

    var type: String {
        switch self {
        case .trimHorizon: "TRIM_HORIZON"
        case .latest: "LATEST"
        case .atSequenceNumber: "AT_SEQUENCE_NUMBER"
        case .afterSequenceNumber: "AFTER_SEQUENCE_NUMBER"
        }
    }

    var sequenceNumber: String? {
        switch self {
        case .trimHorizon, .latest: nil
        case .atSequenceNumber(let number), .afterSequenceNumber(let number): number
        }
    }
}

/// One change to one item, as its stream records it.
public struct DynamoDBStreamRecord: Hashable, Sendable, Identifiable {
    /// "INSERT", "MODIFY" or "REMOVE".
    public var eventName: String
    public var eventID: String
    public var eventVersion: String?
    public var region: String?
    /// When the change was made, to the second (or as precise as the stream gives).
    public var approximateCreation: Date?
    public var keys: DynamoDBItem
    /// The item after the change (NEW_IMAGE, NEW_AND_OLD_IMAGES).
    public var newImage: DynamoDBItem?
    /// The item before the change (OLD_IMAGE, NEW_AND_OLD_IMAGES).
    public var oldImage: DynamoDBItem?
    public var sequenceNumber: String
    public var sizeBytes: Int?
    public var viewType: String?
    /// "Service" with "dynamodb.amazonaws.com" when time to live deleted the item (`userIdentity`'s `type` and
    /// `principalId`).
    public var principalType: String?
    public var principalID: String?
    /// The shard it was read from; the reader fills it in.
    public var shardID: String

    public init(eventName: String, eventID: String, eventVersion: String? = nil, region: String? = nil, approximateCreation: Date? = nil,
                keys: DynamoDBItem, newImage: DynamoDBItem? = nil, oldImage: DynamoDBItem? = nil, sequenceNumber: String, sizeBytes: Int? = nil,
                viewType: String? = nil, principalType: String? = nil, principalID: String? = nil, shardID: String = "") {
        self.eventName = eventName
        self.eventID = eventID
        self.eventVersion = eventVersion
        self.region = region
        self.approximateCreation = approximateCreation
        self.keys = keys
        self.newImage = newImage
        self.oldImage = oldImage
        self.sequenceNumber = sequenceNumber
        self.sizeBytes = sizeBytes
        self.viewType = viewType
        self.principalType = principalType
        self.principalID = principalID
        self.shardID = shardID
    }

    init(_ json: RelationalJSONValue, operation: String) throws {
        let change = json.wireMember("dynamodb")
        let identity = json.wireMember("userIdentity")
        self.init(eventName: json.wireText("eventName"), eventID: json.wireText("eventID"), eventVersion: json.wireMember("eventVersion")?.wireString,
                  region: json.wireMember("awsRegion")?.wireString, approximateCreation: change?.wireMember("ApproximateCreationDateTime")?.wireDate,
                  keys: try DynamoDBWire.item(change?.wireMember("Keys"), operation: operation) ?? [:],
                  newImage: try DynamoDBWire.item(change?.wireMember("NewImage"), operation: operation),
                  oldImage: try DynamoDBWire.item(change?.wireMember("OldImage"), operation: operation),
                  sequenceNumber: change?.wireText("SequenceNumber") ?? "", sizeBytes: change?.wireMember("SizeBytes")?.wireInt,
                  viewType: change?.wireMember("StreamViewType")?.wireString,
                  principalType: (identity?.wireMember("type") ?? identity?.wireMember("Type"))?.wireString,
                  principalID: (identity?.wireMember("principalId") ?? identity?.wireMember("PrincipalId"))?.wireString)
    }

    public var id: String { shardID + "/" + sequenceNumber }

    /// Whether time to live deleted the item, rather than a request.
    public var isTimeToLiveDeletion: Bool {
        eventName == "REMOVE" && principalType == "Service" && principalID == "dynamodb.amazonaws.com"
    }

    public var eventWords: String {
        switch eventName {
        case "INSERT": "Insert"
        case "MODIFY": "Modify"
        case "REMOVE": isTimeToLiveDeletion ? "Deleted by TTL" : "Remove"
        default: eventName
        }
    }

    /// The attributes the change touched: added, removed or changed between the old and new images. Empty when the
    /// stream doesn't keep both.
    public var changedAttributes: [String] {
        guard let oldImage, let newImage else { return [] }
        let names = Set(oldImage.names).union(newImage.names)
        return names.filter { oldImage[$0] != newImage[$0] }.sorted()
    }
}

/// Sequence numbers: decimal numbers up to 40 digits, compared as numbers.
public enum DynamoDBSequenceNumber {
    /// Whether `a` comes before `b`.
    public static func precedes(_ a: String, _ b: String) -> Bool {
        let a = trimmed(a), b = trimmed(b)
        return a.count != b.count ? a.count < b.count : a < b
    }

    /// Whether the text is a sequence number: digits only, at most 40 of them.
    public static func isValid(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 40 && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func trimmed(_ text: String) -> Substring {
        let digits = text.drop { $0 == "0" }
        return digits.isEmpty ? "0" : digits
    }
}

// MARK: Requests

/// ListStreams: a table's streams (or every table's), the current one and those turned off in the last 24 hours.
public struct DynamoDBListStreamsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.streams
    public static let operation = "ListStreams"

    public var tableName: String?
    public var exclusiveStartStreamARN: String?
    /// At most 100.
    public var limit: Int?

    public init(tableName: String? = nil, exclusiveStartStreamARN: String? = nil, limit: Int? = nil) {
        self.tableName = tableName
        self.exclusiveStartStreamARN = exclusiveStartStreamARN
        self.limit = limit
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("ExclusiveStartStreamArn", exclusiveStartStreamARN)
        object.set("Limit", limit)
        return object.data
    }

    public static func response(from data: Data) throws -> (streams: [DynamoDBStreamSummary], lastEvaluatedStreamARN: String?) {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        let streams = json.wireObjects("Streams").map {
            DynamoDBStreamSummary(arn: $0.wireText("StreamArn"), tableName: $0.wireText("TableName"), label: $0.wireText("StreamLabel"))
        }
        return (streams, json.wireMember("LastEvaluatedStreamArn")?.wireString)
    }
}

/// DescribeStream: a stream's status and a page of its shards, or only a shard's children (`childrenOf`).
public struct DynamoDBDescribeStreamRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.streams
    public static let operation = "DescribeStream"

    public var streamARN: String
    public var exclusiveStartShardID: String?
    /// At most 100.
    public var limit: Int?
    /// Only this shard's children (ShardFilter CHILD_SHARDS).
    public var childrenOf: String?

    public init(streamARN: String, exclusiveStartShardID: String? = nil, limit: Int? = nil, childrenOf: String? = nil) {
        self.streamARN = streamARN
        self.exclusiveStartShardID = exclusiveStartShardID
        self.limit = limit
        self.childrenOf = childrenOf
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("StreamArn", streamARN)
        object.set("ExclusiveStartShardId", exclusiveStartShardID)
        object.set("Limit", limit)
        if let childrenOf {
            object.set("ShardFilter", RelationalJSONValue.members([("Type", .string("CHILD_SHARDS")), ("ShardId", .string(childrenOf))]))
        }
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBStreamDescription {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        guard let description = json.wireMember("StreamDescription") else {
            throw DynamoDBError.unreadableReply(service: service, operation: operation, region: nil, status: 200, detail: "it has no stream.")
        }
        return DynamoDBStreamDescription(description)
    }
}

/// GetShardIterator: where reading a shard starts. An iterator lasts 15 minutes.
public struct DynamoDBGetShardIteratorRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.streams
    public static let operation = "GetShardIterator"

    public var streamARN: String
    public var shardID: String
    public var position: DynamoDBShardPosition

    public init(streamARN: String, shardID: String, position: DynamoDBShardPosition) {
        self.streamARN = streamARN
        self.shardID = shardID
        self.position = position
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("StreamArn", streamARN)
        object.set("ShardId", shardID)
        object.set("ShardIteratorType", position.type)
        object.set("SequenceNumber", position.sequenceNumber)
        return object.data
    }

    /// Nil when the shard is closed and has nothing after the position.
    public static func response(from data: Data) throws -> String? {
        try DynamoDBWire.object(data, operation: operation, service: service).wireMember("ShardIterator")?.wireString
    }
}

/// GetRecords: the records at an iterator, and the iterator after them (nil once a closed shard is read to its end).
public struct DynamoDBGetStreamRecordsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.streams
    public static let operation = "GetRecords"

    public var shardIterator: String
    /// At most 1,000.
    public var limit: Int?

    public init(shardIterator: String, limit: Int? = nil) {
        self.shardIterator = shardIterator
        self.limit = limit
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ShardIterator", shardIterator)
        object.set("Limit", limit.map { min(max($0, 1), 1000) })
        return object.data
    }

    public static func response(from data: Data) throws -> (records: [DynamoDBStreamRecord], nextShardIterator: String?) {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        let records = try json.wireObjects("Records").map { try DynamoDBStreamRecord($0, operation: operation) }
        return (records, json.wireMember("NextShardIterator")?.wireString)
    }
}
