import Foundation

// MARK: CreateTable

/// CreateTable: makes a table as `definition` says. DynamoDB replies at once with the table CREATING; wait for ACTIVE
/// with `DynamoDBTableWaiter` before reading or writing items. Restores and imports also make tables, through their own
/// operations.
public struct DynamoDBCreateTableRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "CreateTable"

    public var definition: DynamoDBTableDefinition

    public init(_ definition: DynamoDBTableDefinition) {
        self.definition = definition
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        Data(RelationalJSONWriter.bytes(definition.json, pretty: false))
    }

    public static func response(from data: Data) throws -> DynamoDBTableDescription {
        try DynamoDBTableReplies.tableDescription(data, operation: operation)
    }
}

// MARK: DeleteTable

/// DeleteTable: deletes a table with its items and indexes. DynamoDB replies with the table DELETING; it's gone once
/// DescribeTable no longer finds it. A table with deletion protection on can't be deleted, by anyone.
public struct DynamoDBDeleteTableRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DeleteTable"

    /// The table's name or ARN.
    public var tableName: String

    public init(tableName: String) {
        self.tableName = tableName
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBTableDescription {
        try DynamoDBTableReplies.tableDescription(data, operation: operation)
    }
}

// MARK: UpdateTable

/// Billing mode and provisioned capacity for a table and its global secondary indexes, which one UpdateTable may change
/// together. Switching to provisioned needs capacity for the table and every global index.
public struct DynamoDBCapacityChange: Hashable, Sendable {
    public var billingMode: DynamoDBBillingMode
    /// The table's capacity, on a provisioned table.
    public var table: DynamoDBCapacityUnits?
    /// Global indexes' capacity by name, on a provisioned table.
    public var indexes: [String: DynamoDBCapacityUnits]

    public init(billingMode: DynamoDBBillingMode, table: DynamoDBCapacityUnits? = nil, indexes: [String: DynamoDBCapacityUnits] = [:]) {
        self.billingMode = billingMode
        self.table = table
        self.indexes = indexes
    }
}

/// One change UpdateTable makes. DynamoDB takes one kind of change at a time (one index made or deleted, capacity, the
/// stream, the key…), so PuggleDB sends each kind in a request of its own.
public enum DynamoDBTableChange: Hashable, Sendable {
    /// Billing mode and provisioned capacity of the table and its global indexes.
    case capacity(DynamoDBCapacityChange)
    /// On-demand maximums of the table and its global indexes (-1 takes a cap away).
    case onDemandMaximum(table: DynamoDBOnDemandMaximum?, indexes: [String: DynamoDBOnDemandMaximum])
    /// Warm throughput raised for the table and its global indexes.
    case warmThroughput(table: DynamoDBWarmThroughputUnits?, indexes: [String: DynamoDBWarmThroughputUnits])
    /// A global secondary index made; DynamoDB fills it from the table (backfilling) before it's ACTIVE.
    case createIndex(DynamoDBGlobalIndexDefinition)
    /// A global secondary index deleted.
    case deleteIndex(String)
    /// The stream turned on with a view type, or off (nil).
    case stream(DynamoDBStreamViewType?)
    /// Another key for encryption at rest.
    case encryption(DynamoDBEncryptionKey)
    case tableClass(DynamoDBTableClass)
    case deletionProtection(Bool)

    /// What it does, in a few words: "Create the index “by-status”", "Turn on deletion protection".
    public var title: String {
        switch self {
        case .capacity(let change):
            change.billingMode == .onDemand ? "Switch to on-demand capacity" : "Change provisioned capacity"
        case .onDemandMaximum: "Change the on-demand maximum"
        case .warmThroughput: "Raise warm throughput"
        case .createIndex(let index): "Create the index “\(index.name)”"
        case .deleteIndex(let name): "Delete the index “\(name)”"
        case .stream(let type): type.map { "Turn on the stream (\($0.displayName.lowercased()))" } ?? "Turn off the stream"
        case .encryption(let key): "Encrypt with the " + key.displayName
        case .tableClass(let tableClass): "Change the table class to \(tableClass.displayName)"
        case .deletionProtection(let on): on ? "Turn on deletion protection" : "Turn off deletion protection"
        }
    }

    /// The members UpdateTable sends besides `TableName`. `billingMode` is the table's, which decides whether a new
    /// index gets capacity or an on-demand maximum.
    func members(billingMode: DynamoDBBillingMode) -> [RelationalJSONMember] {
        var object = DynamoDBWireObject()
        func indexUpdates(_ updates: [(String, String, RelationalJSONValue)]) -> RelationalJSONValue? {
            guard !updates.isEmpty else { return nil }
            return .array(updates.sorted { $0.0 < $1.0 }.map { name, member, value in
                var update = DynamoDBWireObject()
                update.set("IndexName", name)
                update.set(member, value)
                var wrapper = DynamoDBWireObject()
                wrapper.set("Update", update.json)
                return wrapper.json
            })
        }
        switch self {
        case .capacity(let change):
            object.set("BillingMode", change.billingMode.rawValue)
            if change.billingMode == .provisioned {
                object.set("ProvisionedThroughput", change.table?.json)
                object.set("GlobalSecondaryIndexUpdates", indexUpdates(change.indexes.map { ($0.key, "ProvisionedThroughput", $0.value.json) }))
            }
        case .onDemandMaximum(let table, let indexes):
            if let table, !table.isEmpty { object.set("OnDemandThroughput", table.json) }
            object.set("GlobalSecondaryIndexUpdates", indexUpdates(indexes.filter { !$0.value.isEmpty }.map { ($0.key, "OnDemandThroughput", $0.value.json) }))
        case .warmThroughput(let table, let indexes):
            if let table, !table.isEmpty { object.set("WarmThroughput", table.json) }
            object.set("GlobalSecondaryIndexUpdates", indexUpdates(indexes.filter { !$0.value.isEmpty }.map { ($0.key, "WarmThroughput", $0.value.json) }))
        case .createIndex(let index):
            var seen: Set<String> = []
            object.set("AttributeDefinitions", DynamoDBTableJSON.attributeDefinitions(index.keyAttributes.filter { seen.insert($0.attributeName).inserted }))
            var create = DynamoDBWireObject()
            create.set("Create", index.json(billingMode: billingMode))
            object.set("GlobalSecondaryIndexUpdates", .array([create.json]))
        case .deleteIndex(let name):
            var delete = DynamoDBWireObject()
            delete.set("IndexName", name)
            var wrapper = DynamoDBWireObject()
            wrapper.set("Delete", delete.json)
            object.set("GlobalSecondaryIndexUpdates", .array([wrapper.json]))
        case .stream(let type):
            var specification = DynamoDBWireObject()
            specification.set("StreamEnabled", type != nil)
            specification.set("StreamViewType", type?.rawValue)
            object.set("StreamSpecification", specification.json)
        case .encryption(let key):
            object.set("SSESpecification", key.sseSpecification(forUpdate: true))
        case .tableClass(let tableClass):
            object.set("TableClass", tableClass.rawValue)
        case .deletionProtection(let on):
            object.set("DeletionProtectionEnabled", on)
        }
        return object.members
    }
}

/// UpdateTable: one change to a table (`DynamoDBTableChange`). DynamoDB replies with the table UPDATING (or a new index
/// CREATING); wait for ACTIVE with `DynamoDBTableWaiter`. Check `DynamoDBTableChangeRules` first: DynamoDB refuses a
/// change while another is under way, and limits how often some can be made.
public struct DynamoDBUpdateTableRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "UpdateTable"

    /// The table's name or ARN.
    public var tableName: String
    public var change: DynamoDBTableChange
    /// The table's billing mode now, for a new index's capacity.
    public var billingMode: DynamoDBBillingMode

    public init(tableName: String, change: DynamoDBTableChange, billingMode: DynamoDBBillingMode = .onDemand) {
        self.tableName = tableName
        self.change = change
        self.billingMode = billingMode
    }

    public var isWrite: Bool { true }

    var json: RelationalJSONValue {
        .object([RelationalJSONMember(key: "TableName", value: .string(tableName))] + change.members(billingMode: billingMode))
    }

    public func body() throws -> Data {
        Data(RelationalJSONWriter.bytes(json, pretty: false))
    }

    /// The request as JSON text, to show before it's sent.
    public func requestText(pretty: Bool = true) -> String {
        String(decoding: RelationalJSONWriter.bytes(json, pretty: pretty), as: UTF8.self)
    }

    public static func response(from data: Data) throws -> DynamoDBTableDescription {
        try DynamoDBTableReplies.tableDescription(data, operation: operation)
    }
}

// MARK: Time to live

/// DescribeTimeToLive: whether DynamoDB deletes a table's expired items, and by which attribute.
public struct DynamoDBDescribeTimeToLiveRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DescribeTimeToLive"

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

    public static func response(from data: Data) throws -> DynamoDBTimeToLive {
        let json = try DynamoDBWire.object(data, operation: operation)
        let description = json.wireMember("TimeToLiveDescription")
        return DynamoDBTimeToLive(status: description?.wireMember("TimeToLiveStatus")?.wireString ?? "DISABLED",
                                  attributeName: description?.wireMember("AttributeName")?.wireString)
    }
}

/// UpdateTimeToLive: turns time to live on with an attribute, or off. DynamoDB takes one change an hour per table, and
/// refuses turning it on when it's on (even with another attribute).
public struct DynamoDBUpdateTimeToLiveRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "UpdateTimeToLive"

    public var tableName: String
    public var isEnabled: Bool
    /// The Number attribute with each item's expiry, in seconds since 1970. DynamoDB wants it when turning it off too.
    public var attributeName: String

    public init(tableName: String, isEnabled: Bool, attributeName: String) {
        self.tableName = tableName
        self.isEnabled = isEnabled
        self.attributeName = attributeName
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var specification = DynamoDBWireObject()
        specification.set("Enabled", isEnabled)
        specification.set("AttributeName", attributeName)
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("TimeToLiveSpecification", specification.json)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBTimeToLive {
        let json = try DynamoDBWire.object(data, operation: operation)
        let specification = json.wireMember("TimeToLiveSpecification")
        let enabled = specification?.wireMember("Enabled")?.wireBool ?? false
        return DynamoDBTimeToLive(status: enabled ? "ENABLING" : "DISABLING", attributeName: specification?.wireMember("AttributeName")?.wireString)
    }
}

// MARK: Tags

/// ListTagsOfResource: a table's (or stream's) tags, a page at a time.
public struct DynamoDBListTagsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "ListTagsOfResource"

    /// The table's or stream's ARN.
    public var resourceARN: String
    public var nextToken: String?

    public init(resourceARN: String, nextToken: String? = nil) {
        self.resourceARN = resourceARN
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ResourceArn", resourceARN)
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBTagPage {
        let json = try DynamoDBWire.object(data, operation: operation)
        let tags = (json.wireMember("Tags")?.wireArray ?? []).compactMap { tag -> DynamoDBTag? in
            guard let key = tag.wireMember("Key")?.wireString else { return nil }
            return DynamoDBTag(key: key, value: tag.wireMember("Value")?.wireString ?? "")
        }
        return DynamoDBTagPage(tags: tags, nextToken: json.wireMember("NextToken")?.wireString)
    }

    /// Every tag, following `NextToken` to the last page.
    public static func all(resourceARN: String, client: DynamoDBClient) async throws -> [DynamoDBTag] {
        var tags: [DynamoDBTag] = []
        var token: String?
        repeat {
            let page = try await client.send(DynamoDBListTagsRequest(resourceARN: resourceARN, nextToken: token))
            tags += page.tags
            token = page.nextToken
        } while token != nil
        return tags
    }
}

/// One page of ListTagsOfResource.
public struct DynamoDBTagPage: Hashable, Sendable {
    public var tags: [DynamoDBTag]
    /// Where the next page starts; nil on the last.
    public var nextToken: String?
}

/// TagResource: adds tags to a table or stream, or gives keys it has new values. Tags change a moment after DynamoDB
/// replies.
public struct DynamoDBTagResourceRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "TagResource"

    public var resourceARN: String
    public var tags: [DynamoDBTag]

    public init(resourceARN: String, tags: [DynamoDBTag]) {
        self.resourceARN = resourceARN
        self.tags = tags
    }

    public var isWrite: Bool { true }
    /// Tagging twice with the same tags leaves the same tags.
    public var isIdempotent: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ResourceArn", resourceARN)
        object.set("Tags", .array(tags.map(\.json)))
        return object.data
    }

    public static func response(from data: Data) throws {}
}

/// UntagResource: takes tags off a table or stream by key.
public struct DynamoDBUntagResourceRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "UntagResource"

    public var resourceARN: String
    public var tagKeys: [String]

    public init(resourceARN: String, tagKeys: [String]) {
        self.resourceARN = resourceARN
        self.tagKeys = tagKeys
    }

    public var isWrite: Bool { true }
    public var isIdempotent: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ResourceArn", resourceARN)
        object.set("TagKeys", .array(tagKeys.map { .string($0) }))
        return object.data
    }

    public static func response(from data: Data) throws {}
}

// MARK: Resource-based policies

/// A table's or stream's resource-based policy, and its revision.
public struct DynamoDBResourcePolicy: Hashable, Sendable {
    /// The policy document, as JSON text.
    public var policy: String
    /// Its revision, compared as opaque text: saving with it fails when someone changed the policy meanwhile.
    public var revisionID: String

    public init(policy: String, revisionID: String) {
        self.policy = policy
        self.revisionID = revisionID
    }
}

/// GetResourcePolicy: the policy and its revision; nil when the resource has none (DynamoDB's
/// PolicyNotFoundException).
public struct DynamoDBGetResourcePolicyRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "GetResourcePolicy"

    public var resourceARN: String

    public init(resourceARN: String) {
        self.resourceARN = resourceARN
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ResourceArn", resourceARN)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBResourcePolicy? {
        let json = try DynamoDBWire.object(data, operation: operation)
        guard let policy = json.wireMember("Policy")?.wireString else { return nil }
        return DynamoDBResourcePolicy(policy: policy, revisionID: json.wireMember("RevisionId")?.wireString ?? "")
    }

    /// The policy, or nil when there's none: PolicyNotFoundException isn't an error here.
    public static func policy(of resourceARN: String, client: DynamoDBClient) async throws -> DynamoDBResourcePolicy? {
        do {
            return try await client.send(DynamoDBGetResourcePolicyRequest(resourceARN: resourceARN))
        } catch let error as DynamoDBError where error.code == "PolicyNotFoundException" {
            return nil
        }
    }
}

/// PutResourcePolicy: attaches a policy to a table or stream, or replaces its policy. With `expectedRevisionID` (the
/// revision read, or `noPolicy` when there was none) DynamoDB refuses it when someone changed the policy meanwhile,
/// rather than overwrite their change. Returns the new revision.
public struct DynamoDBPutResourcePolicyRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "PutResourcePolicy"
    /// `ExpectedRevisionId` for a resource that has no policy yet.
    public static let noPolicy = "NO_POLICY"

    public var resourceARN: String
    public var policy: String
    public var expectedRevisionID: String?
    /// Needed to save a policy that takes away the caller's own right to change the policy.
    public var confirmRemoveSelfResourceAccess: Bool

    public init(resourceARN: String, policy: String, expectedRevisionID: String?, confirmRemoveSelfResourceAccess: Bool = false) {
        self.resourceARN = resourceARN
        self.policy = policy
        self.expectedRevisionID = expectedRevisionID
        self.confirmRemoveSelfResourceAccess = confirmRemoveSelfResourceAccess
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ResourceArn", resourceARN)
        object.set("Policy", policy)
        object.set("ExpectedRevisionId", expectedRevisionID)
        if confirmRemoveSelfResourceAccess { object.set("ConfirmRemoveSelfResourceAccess", true) }
        return object.data
    }

    public static func response(from data: Data) throws -> String {
        try DynamoDBWire.object(data, operation: operation).wireMember("RevisionId")?.wireString ?? ""
    }
}

/// DeleteResourcePolicy: takes a table's or stream's policy away.
public struct DynamoDBDeleteResourcePolicyRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DeleteResourcePolicy"

    public var resourceARN: String
    public var expectedRevisionID: String?

    public init(resourceARN: String, expectedRevisionID: String? = nil) {
        self.resourceARN = resourceARN
        self.expectedRevisionID = expectedRevisionID
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ResourceArn", resourceARN)
        object.set("ExpectedRevisionId", expectedRevisionID)
        return object.data
    }

    public static func response(from data: Data) throws {}
}

// MARK: Replies

enum DynamoDBTableReplies {
    /// CreateTable's, UpdateTable's and DeleteTable's `TableDescription`.
    static func tableDescription(_ data: Data, operation: String) throws -> DynamoDBTableDescription {
        let json = try DynamoDBWire.object(data, operation: operation)
        guard let table = json.wireMember("TableDescription") ?? json.wireMember("Table") else {
            throw DynamoDBError.unreadableReply(service: .dynamoDB, operation: operation, region: nil, status: 200, detail: "it has no table.")
        }
        return DynamoDBTableDescription(table)
    }
}

// MARK: Showing a request

/// A request as PuggleDB shows it before sending a change: its operation and its JSON body, laid out to read.
public enum DynamoDBRequestText {
    /// The body as JSON text (laid out to read when `pretty`), its members in the order they're sent; the body as it is
    /// when it isn't JSON.
    public static func body<Request: DynamoDBRequest>(of request: Request, pretty: Bool = true) -> String {
        guard let data = try? request.body() else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        guard let json = try? RelationalJSONParser.parse(text) else { return text }
        return String(decoding: RelationalJSONWriter.bytes(json, pretty: pretty), as: UTF8.self)
    }

    /// The target ("DynamoDB_20120810.UpdateTimeToLive") on a line, then the body.
    public static func text<Request: DynamoDBRequest>(of request: Request) -> String {
        Request.service.target(Request.operation) + "\n" + body(of: request)
    }
}
