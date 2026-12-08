import Foundation

/// How precise the change times in a Kinesis data stream's records are.
public enum DynamoDBKinesisTimePrecision: String, CaseIterable, Hashable, Sendable {
    case millisecond = "MILLISECOND"
    case microsecond = "MICROSECOND"

    public var title: String {
        switch self {
        case .millisecond: "Milliseconds"
        case .microsecond: "Microseconds"
        }
    }
}

/// A Kinesis data stream a table's changes are written to.
public struct DynamoDBKinesisDestination: Hashable, Sendable, Identifiable {
    public var streamARN: String
    /// "ENABLING", "ACTIVE", "DISABLING", "DISABLED", "ENABLE_FAILED" or "UPDATING".
    public var status: String
    public var statusDescription: String?
    public var precision: DynamoDBKinesisTimePrecision?

    public init(streamARN: String, status: String, statusDescription: String? = nil, precision: DynamoDBKinesisTimePrecision? = nil) {
        self.streamARN = streamARN
        self.status = status
        self.statusDescription = statusDescription
        self.precision = precision
    }

    init(_ json: RelationalJSONValue) {
        self.init(streamARN: json.wireText("StreamArn"), status: json.wireText("DestinationStatus"),
                  statusDescription: json.wireMember("DestinationStatusDescription")?.wireString,
                  precision: json.wireMember("ApproximateCreationDateTimePrecision")?.wireString.flatMap(DynamoDBKinesisTimePrecision.init(rawValue:)))
    }

    public var id: String { streamARN }

    /// The stream's name, the last part of its ARN.
    public var streamName: String {
        streamARN.components(separatedBy: "/").last ?? streamARN
    }

    /// Being turned on, off or changed: DynamoDB takes no other change to it meanwhile.
    public var isChanging: Bool { ["ENABLING", "DISABLING", "UPDATING"].contains(status) }

    /// Writing changes to the stream (or about to): it can be turned off or changed.
    public var isOn: Bool { status == "ACTIVE" || status == "ENABLING" || status == "UPDATING" }

    public var statusWords: String {
        switch status {
        case "ACTIVE": "Active"
        case "ENABLING": "Turning on"
        case "DISABLING": "Turning off"
        case "DISABLED": "Off"
        case "ENABLE_FAILED": "Failed to turn on"
        case "UPDATING": "Updating"
        default: status
        }
    }
}

/// A Kinesis data stream of the account, as Kinesis lists it.
public struct DynamoDBKinesisStream: Hashable, Sendable, Identifiable {
    public var name: String
    public var arn: String
    /// "CREATING", "DELETING", "ACTIVE" or "UPDATING".
    public var status: String
    /// "PROVISIONED" or "ON_DEMAND".
    public var mode: String?
    public var created: Date?

    public init(name: String, arn: String, status: String, mode: String? = nil, created: Date? = nil) {
        self.name = name
        self.arn = arn
        self.status = status
        self.mode = mode
        self.created = created
    }

    public var id: String { arn }

    public var modeWords: String {
        switch mode {
        case "ON_DEMAND": "On-demand"
        case "PROVISIONED": "Provisioned"
        default: mode ?? ""
        }
    }
}

/// A Kinesis data stream's summary, from DescribeStreamSummary.
public struct DynamoDBKinesisStreamSummary: Hashable, Sendable {
    public var stream: DynamoDBKinesisStream
    public var retentionHours: Int?
    public var openShardCount: Int?
    public var consumerCount: Int?
    /// "NONE" or "KMS".
    public var encryptionType: String?
}

// MARK: Requests

/// DescribeKinesisStreamingDestination: the Kinesis data streams a table writes its changes to.
public struct DynamoDBDescribeKinesisDestinationsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeKinesisStreamingDestination"

    public var tableName: String

    public init(tableName: String) {
        self.tableName = tableName
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        return object.data
    }

    public static func response(from data: Data) throws -> [DynamoDBKinesisDestination] {
        try DynamoDBWire.object(data, operation: operation).wireObjects("KinesisDataStreamDestinations").map(DynamoDBKinesisDestination.init)
    }
}

/// EnableKinesisStreamingDestination: starts writing a table's changes to a Kinesis data stream. The destination is
/// ENABLING after the reply, until DescribeKinesisStreamingDestination says ACTIVE.
public struct DynamoDBEnableKinesisDestinationRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "EnableKinesisStreamingDestination"

    public var tableName: String
    public var streamARN: String
    public var precision: DynamoDBKinesisTimePrecision?

    public init(tableName: String, streamARN: String, precision: DynamoDBKinesisTimePrecision? = nil) {
        self.tableName = tableName
        self.streamARN = streamARN
        self.precision = precision
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("StreamArn", streamARN)
        if let precision {
            object.set("EnableKinesisStreamingConfiguration", RelationalJSONValue.members([("ApproximateCreationDateTimePrecision", .string(precision.rawValue))]))
        }
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBKinesisDestination {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBKinesisDestination(streamARN: json.wireText("StreamArn"), status: json.wireText("DestinationStatus"))
    }
}

/// DisableKinesisStreamingDestination: stops writing a table's changes to a Kinesis data stream.
public struct DynamoDBDisableKinesisDestinationRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DisableKinesisStreamingDestination"

    public var tableName: String
    public var streamARN: String

    public init(tableName: String, streamARN: String) {
        self.tableName = tableName
        self.streamARN = streamARN
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("StreamArn", streamARN)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBKinesisDestination {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBKinesisDestination(streamARN: json.wireText("StreamArn"), status: json.wireText("DestinationStatus"))
    }
}

/// UpdateKinesisStreamingDestination: changes how precise the change times in a destination's records are.
public struct DynamoDBUpdateKinesisDestinationRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "UpdateKinesisStreamingDestination"

    public var tableName: String
    public var streamARN: String
    public var precision: DynamoDBKinesisTimePrecision

    public init(tableName: String, streamARN: String, precision: DynamoDBKinesisTimePrecision) {
        self.tableName = tableName
        self.streamARN = streamARN
        self.precision = precision
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("StreamArn", streamARN)
        object.set("UpdateKinesisStreamingConfiguration", RelationalJSONValue.members([("ApproximateCreationDateTimePrecision", .string(precision.rawValue))]))
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBKinesisDestination {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBKinesisDestination(streamARN: json.wireText("StreamArn"), status: json.wireText("DestinationStatus"))
    }
}

/// Kinesis's ListStreams: the account's data streams in the region, a page at a time.
public struct DynamoDBListKinesisStreamsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.kinesis
    public static let operation = "ListStreams"

    public var nextToken: String?
    /// At most 10,000.
    public var limit: Int?

    public init(nextToken: String? = nil, limit: Int? = nil) {
        self.nextToken = nextToken
        self.limit = limit
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("NextToken", nextToken)
        object.set("Limit", limit)
        return object.data
    }

    public static func response(from data: Data) throws -> (streams: [DynamoDBKinesisStream], nextToken: String?) {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        let summaries = json.wireObjects("StreamSummaries").map {
            DynamoDBKinesisStream(name: $0.wireText("StreamName"), arn: $0.wireText("StreamARN"), status: $0.wireText("StreamStatus"),
                                  mode: $0.wireMember("StreamModeDetails")?.wireMember("StreamMode")?.wireString,
                                  created: $0.wireMember("StreamCreationTimestamp")?.wireDate)
        }
        let more = json.wireMember("HasMoreStreams")?.wireBool ?? false
        return (summaries, more ? json.wireMember("NextToken")?.wireString : nil)
    }
}

/// Kinesis's DescribeStreamSummary: a data stream's status, mode, retention and shards.
public struct DynamoDBDescribeKinesisStreamRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.kinesis
    public static let operation = "DescribeStreamSummary"

    public var streamARN: String

    public init(streamARN: String) {
        self.streamARN = streamARN
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("StreamARN", streamARN)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBKinesisStreamSummary {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        guard let summary = json.wireMember("StreamDescriptionSummary") else {
            throw DynamoDBError.unreadableReply(service: service, operation: operation, region: nil, status: 200, detail: "it has no stream.")
        }
        let stream = DynamoDBKinesisStream(name: summary.wireText("StreamName"), arn: summary.wireText("StreamARN"), status: summary.wireText("StreamStatus"),
                                           mode: summary.wireMember("StreamModeDetails")?.wireMember("StreamMode")?.wireString,
                                           created: summary.wireMember("StreamCreationTimestamp")?.wireDate)
        return DynamoDBKinesisStreamSummary(stream: stream, retentionHours: summary.wireMember("RetentionPeriodHours")?.wireInt,
                                            openShardCount: summary.wireMember("OpenShardCount")?.wireInt,
                                            consumerCount: summary.wireMember("ConsumerCount")?.wireInt,
                                            encryptionType: summary.wireMember("EncryptionType")?.wireString)
    }
}

// MARK: Reading

/// A table's Kinesis data stream destinations
/// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/kds.html).
public enum DynamoDBKinesisDestinations {
    /// What writing to Kinesis does, before it's turned on.
    public static let explanation = "DynamoDB writes each change to an item to the Kinesis data stream, in the same account and region, as a "
        + "record with the item’s new and old images. Unlike DynamoDB Streams, records can come more than once and out of order (each has the "
        + "change’s time to sort by), and they’re kept for as long as the data stream keeps records."

    /// Why Kinesis destinations can't be used on this connection; nil when they can.
    public static func connectionRefusal(_ profile: DynamoDBProfile) -> String? {
        switch profile.deployment {
        case .local: "DynamoDB local doesn’t write changes to Kinesis Data Streams."
        case .aws, .customEndpoint, .dax: nil
        }
    }

    /// The account's Kinesis data streams in the connection's region, by name.
    public static func streams(client: DynamoDBClient, maxPages: Int = 20) async throws -> [DynamoDBKinesisStream] {
        var streams: [DynamoDBKinesisStream] = []
        var token: String?
        var pages = 0
        repeat {
            let page = try await client.send(DynamoDBListKinesisStreamsRequest(nextToken: token, limit: 1000))
            streams += page.streams
            token = page.nextToken
            pages += 1
        } while token != nil && pages < maxPages
        return streams.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Reads the destinations again until none is turning on, off or changing, at most `timeout` seconds.
    public static func waitUntilSettled(table: String, client: DynamoDBClient, timeout: TimeInterval = 600) async throws -> [DynamoDBKinesisDestination] {
        let deadline = Date().addingTimeInterval(timeout)
        var wait: Duration = .milliseconds(500)
        while true {
            try Task.checkCancellation()
            let destinations = try await client.send(DynamoDBDescribeKinesisDestinationsRequest(tableName: table))
            if !destinations.contains(where: \.isChanging) || Date() > deadline { return destinations }
            try await client.sleep(wait)
            wait = min(wait * 2, .seconds(5))
        }
    }
}
