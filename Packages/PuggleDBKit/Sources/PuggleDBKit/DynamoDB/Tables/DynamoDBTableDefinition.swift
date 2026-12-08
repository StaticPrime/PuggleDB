import Foundation

/// A global secondary index to make, with a table (CreateTable) or on a table that has one (UpdateTable): its name, its
/// key (1 to 4 partition key attributes and up to 4 sort key attributes, in order), what it holds besides the keys,
/// and its capacity.
public struct DynamoDBGlobalIndexDefinition: Hashable, Sendable {
    public var name: String
    /// The partition key's attributes, in order: one, or up to four for a multi-attribute key.
    public var partitionKeys: [DynamoDBAttributeDefinition]
    /// The sort key's attributes, in order: none, one, or up to four.
    public var sortKeys: [DynamoDBAttributeDefinition]
    public var projection: DynamoDBProjection
    /// Its provisioned capacity, on a provisioned table (where DynamoDB wants it); ignored on an on-demand one.
    public var capacity: DynamoDBCapacityUnits?
    /// Its on-demand maximum, on an on-demand table.
    public var onDemandMaximum: DynamoDBOnDemandMaximum?
    public var warmThroughput: DynamoDBWarmThroughputUnits?

    public init(name: String, partitionKeys: [DynamoDBAttributeDefinition], sortKeys: [DynamoDBAttributeDefinition] = [],
                projection: DynamoDBProjection = DynamoDBProjection(projectionType: .all), capacity: DynamoDBCapacityUnits? = nil,
                onDemandMaximum: DynamoDBOnDemandMaximum? = nil, warmThroughput: DynamoDBWarmThroughputUnits? = nil) {
        self.name = name
        self.partitionKeys = partitionKeys
        self.sortKeys = sortKeys
        self.projection = projection
        self.capacity = capacity
        self.onDemandMaximum = onDemandMaximum
        self.warmThroughput = warmThroughput
    }

    /// An index with a single partition key attribute and at most one sort key attribute.
    public init(name: String, partitionKey: DynamoDBAttributeDefinition, sortKey: DynamoDBAttributeDefinition? = nil,
                projection: DynamoDBProjection = DynamoDBProjection(projectionType: .all), capacity: DynamoDBCapacityUnits? = nil) {
        self.init(name: name, partitionKeys: [partitionKey], sortKeys: sortKey.map { [$0] } ?? [], projection: projection, capacity: capacity)
    }

    /// Its key attributes: the partition key's, then the sort key's.
    public var keyAttributes: [DynamoDBAttributeDefinition] { partitionKeys + sortKeys }

    var keySchema: [DynamoDBKeyElement] {
        partitionKeys.map { DynamoDBKeyElement(attributeName: $0.attributeName, keyType: .hash) }
            + sortKeys.map { DynamoDBKeyElement(attributeName: $0.attributeName, keyType: .range) }
    }

    /// The index as CreateTable's `GlobalSecondaryIndexes` and UpdateTable's `Create` name it. Capacity goes only to a
    /// provisioned table's index, the on-demand maximum only to an on-demand table's.
    func json(billingMode: DynamoDBBillingMode) -> RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("IndexName", name)
        object.set("KeySchema", DynamoDBTableJSON.keySchema(keySchema))
        object.set("Projection", DynamoDBTableJSON.projection(projection))
        if billingMode == .provisioned { object.set("ProvisionedThroughput", capacity?.json) }
        if billingMode == .onDemand, let maximum = onDemandMaximum, !maximum.isEmpty { object.set("OnDemandThroughput", maximum.json) }
        if let warm = warmThroughput, !warm.isEmpty { object.set("WarmThroughput", warm.json) }
        return object.json
    }
}

/// A local secondary index, made only with its table: the table's partition key with another sort key.
public struct DynamoDBLocalIndexDefinition: Hashable, Sendable {
    public var name: String
    public var sortKey: DynamoDBAttributeDefinition
    public var projection: DynamoDBProjection

    public init(name: String, sortKey: DynamoDBAttributeDefinition, projection: DynamoDBProjection = DynamoDBProjection(projectionType: .all)) {
        self.name = name
        self.sortKey = sortKey
        self.projection = projection
    }

    func json(partitionKey: String) -> RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("IndexName", name)
        object.set("KeySchema", DynamoDBTableJSON.keySchema([DynamoDBKeyElement(attributeName: partitionKey, keyType: .hash),
                                                             DynamoDBKeyElement(attributeName: sortKey.attributeName, keyType: .range)]))
        object.set("Projection", DynamoDBTableJSON.projection(projection))
        return object.json
    }
}

/// Everything a new table is made with (CreateTable): its name and keys, how its capacity is paid for, its global and
/// local secondary indexes, its stream, its encryption key, its class, deletion protection, its tags and its
/// resource-based policy. Anything not set is DynamoDB's default.
///
/// ```swift
/// var table = DynamoDBTableDefinition(tableName: "orders",
///                                     partitionKey: DynamoDBAttributeDefinition(attributeName: "customerId", attributeType: .string),
///                                     sortKey: DynamoDBAttributeDefinition(attributeName: "orderDate", attributeType: .string))
/// table.globalIndexes = [DynamoDBGlobalIndexDefinition(name: "by-status",
///                                                       partitionKey: DynamoDBAttributeDefinition(attributeName: "status", attributeType: .string))]
/// guard table.problems.isEmpty else { … }
/// let created = try await client.send(DynamoDBCreateTableRequest(table))   // CREATING
/// ```
///
/// A table copied or restored elsewhere starts from another's description: `DynamoDBTableDefinition(like:named:)`.
public struct DynamoDBTableDefinition: Hashable, Sendable {
    public var tableName: String
    public var partitionKey: DynamoDBAttributeDefinition
    public var sortKey: DynamoDBAttributeDefinition?
    public var billingMode: DynamoDBBillingMode
    /// The table's provisioned capacity: required when it's provisioned, left out when it's on demand.
    public var capacity: DynamoDBCapacityUnits?
    /// An on-demand table's most request units a second.
    public var onDemandMaximum: DynamoDBOnDemandMaximum?
    public var warmThroughput: DynamoDBWarmThroughputUnits?
    public var globalIndexes: [DynamoDBGlobalIndexDefinition]
    public var localIndexes: [DynamoDBLocalIndexDefinition]
    /// The stream's view type; nil for no stream.
    public var stream: DynamoDBStreamViewType?
    public var encryption: DynamoDBEncryptionKey
    public var tableClass: DynamoDBTableClass
    public var deletionProtection: Bool
    public var tags: [DynamoDBTag]
    /// A resource-based policy attached as the table is made (it then applies at once); nil for none.
    public var resourcePolicy: String?

    public init(tableName: String, partitionKey: DynamoDBAttributeDefinition, sortKey: DynamoDBAttributeDefinition? = nil,
                billingMode: DynamoDBBillingMode = .onDemand, capacity: DynamoDBCapacityUnits? = nil, onDemandMaximum: DynamoDBOnDemandMaximum? = nil,
                warmThroughput: DynamoDBWarmThroughputUnits? = nil, globalIndexes: [DynamoDBGlobalIndexDefinition] = [],
                localIndexes: [DynamoDBLocalIndexDefinition] = [], stream: DynamoDBStreamViewType? = nil, encryption: DynamoDBEncryptionKey = .awsOwned,
                tableClass: DynamoDBTableClass = .standard, deletionProtection: Bool = false, tags: [DynamoDBTag] = [], resourcePolicy: String? = nil) {
        self.tableName = tableName
        self.partitionKey = partitionKey
        self.sortKey = sortKey
        self.billingMode = billingMode
        self.capacity = capacity
        self.onDemandMaximum = onDemandMaximum
        self.warmThroughput = warmThroughput
        self.globalIndexes = globalIndexes
        self.localIndexes = localIndexes
        self.stream = stream
        self.encryption = encryption
        self.tableClass = tableClass
        self.deletionProtection = deletionProtection
        self.tags = tags
        self.resourcePolicy = resourcePolicy
    }

    /// A table like another one, as DescribeTable describes it, under a new name: the same keys, global and local
    /// secondary indexes (with their projections and capacity), billing mode and capacity, on-demand maximum, stream view
    /// type, table class and encryption key (a KMS key by its ARN). DescribeTable doesn't give tags, the resource-based
    /// policy, time to live or auto scaling, and deletion protection is left off as restores leave it; set those
    /// yourself. Nil when the description has no partition key.
    public init?(like table: DynamoDBTableDescription, named name: String) {
        guard let partition = table.partitionKey, let partitionType = table.type(ofAttribute: partition) else { return nil }
        let settings = DynamoDBTableSettings(table)
        func attribute(_ name: String) -> DynamoDBAttributeDefinition {
            DynamoDBAttributeDefinition(attributeName: name, attributeType: table.type(ofAttribute: name) ?? .string)
        }
        let billing = settings.billingMode
        self.init(tableName: name, partitionKey: DynamoDBAttributeDefinition(attributeName: partition, attributeType: partitionType),
                  sortKey: table.sortKey.map(attribute), billingMode: billing)
        if billing == .provisioned, let throughput = table.provisionedThroughput {
            capacity = DynamoDBCapacityUnits(read: max(1, throughput.readCapacityUnits), write: max(1, throughput.writeCapacityUnits))
        }
        onDemandMaximum = billing == .onDemand ? settings.onDemandMaximum : nil
        globalIndexes = table.globalSecondaryIndexes.map { index in
            var definition = DynamoDBGlobalIndexDefinition(
                name: index.indexName,
                partitionKeys: index.keySchema.filter { $0.keyType == .hash }.map { attribute($0.attributeName) },
                sortKeys: index.keySchema.filter { $0.keyType == .range }.map { attribute($0.attributeName) },
                projection: index.projection ?? DynamoDBProjection(projectionType: .all))
            if billing == .provisioned, let throughput = index.provisionedThroughput {
                definition.capacity = DynamoDBCapacityUnits(read: max(1, throughput.readCapacityUnits), write: max(1, throughput.writeCapacityUnits))
            }
            definition.onDemandMaximum = billing == .onDemand ? settings.index(index.indexName)?.onDemandMaximum : nil
            return definition
        }
        localIndexes = table.localSecondaryIndexes.compactMap { index in
            guard let sort = index.sortKey else { return nil }
            return DynamoDBLocalIndexDefinition(name: index.indexName, sortKey: attribute(sort),
                                                projection: index.projection ?? DynamoDBProjection(projectionType: .all))
        }
        stream = settings.streamViewType
        tableClass = settings.tableClass ?? .standard
        if let key = settings.encryption?.kmsKeyARN { encryption = .customerManaged(key) }
    }

    /// Every key attribute of the table and its indexes once, with its type, as `AttributeDefinitions` must list them
    /// (DynamoDB refuses an attribute no key uses). The first type given wins; `problems` names an attribute given two.
    public var attributeDefinitions: [DynamoDBAttributeDefinition] {
        var seen: Set<String> = []
        var definitions: [DynamoDBAttributeDefinition] = []
        for attribute in allKeyAttributes where seen.insert(attribute.attributeName).inserted {
            definitions.append(attribute)
        }
        return definitions
    }

    private var allKeyAttributes: [DynamoDBAttributeDefinition] {
        [partitionKey] + (sortKey.map { [$0] } ?? []) + globalIndexes.flatMap(\.keyAttributes) + localIndexes.map(\.sortKey)
    }

    // MARK: Checking

    /// Why DynamoDB would refuse it, in sentences, before anything is sent; empty when it looks right. It checks
    /// DynamoDB's fixed rules: names, key attributes and their types, capacity, projections, at most 5 local indexes
    /// (only on a table with a sort key), at most 100 attributes projected across the indexes, tags and the policy's
    /// size. Quotas an account can raise (20 global indexes, capacity limits) are left to DynamoDB.
    public var problems: [String] {
        var problems: [String] = []
        if let problem = DynamoDBNaming.problem(tableOrIndexName: tableName, what: "table") { problems.append(problem) }
        for attribute in allKeyAttributes {
            if let problem = DynamoDBNaming.problem(keyAttribute: attribute.attributeName) {
                problems.append(problem)
                break
            }
        }
        for attribute in allKeyAttributes where ![.string, .number, .binary].contains(attribute.attributeType) {
            problems.append("The key attribute “\(attribute.attributeName)” is a \(attribute.attributeType.displayName); keys are Strings, Numbers or Binary.")
            break
        }
        if let sortKey, sortKey.attributeName == partitionKey.attributeName {
            problems.append("The partition key and the sort key are both “\(sortKey.attributeName)”; choose another sort key.")
        }
        var types: [String: DynamoDBValueType] = [:]
        for attribute in allKeyAttributes {
            if let type = types[attribute.attributeName], type != attribute.attributeType {
                problems.append("“\(attribute.attributeName)” is a \(type.displayName) in one key and a \(attribute.attributeType.displayName) in another; "
                    + "an attribute has one type in every key.")
                break
            }
            types[attribute.attributeName] = attribute.attributeType
        }
        problems += capacityProblems
        problems += indexProblems
        problems += DynamoDBNaming.problems(tags: tags)
        if let policy = resourcePolicy, let problem = DynamoDBNaming.problem(policy: policy) { problems.append(problem) }
        if case .customerManaged(let key) = encryption, key.trimmingCharacters(in: .whitespaces).isEmpty {
            problems.append("Choose the customer managed KMS key, or enter its ARN, ID or alias.")
        }
        return problems
    }

    private var capacityProblems: [String] {
        var problems: [String] = []
        switch billingMode {
        case .provisioned:
            if let capacity {
                if capacity.read < 1 || capacity.write < 1 { problems.append("A provisioned table needs at least 1 read and 1 write capacity unit.") }
            } else {
                problems.append("A provisioned table needs its read and write capacity units.")
            }
            for index in globalIndexes {
                guard let capacity = index.capacity else {
                    problems.append("On a provisioned table, the index “\(index.name)” needs its read and write capacity units.")
                    continue
                }
                if capacity.read < 1 || capacity.write < 1 { problems.append("The index “\(index.name)” needs at least 1 read and 1 write capacity unit.") }
            }
        case .onDemand:
            for maximum in [onDemandMaximum] + globalIndexes.map(\.onDemandMaximum) {
                guard let maximum else { continue }
                if [maximum.read, maximum.write].contains(where: { ($0 ?? 1) < 1 }) {
                    problems.append("An on-demand maximum is at least 1 request unit a second.")
                    break
                }
            }
        }
        return problems
    }

    private var indexProblems: [String] {
        var problems: [String] = []
        var names: Set<String> = []
        for name in globalIndexes.map(\.name) + localIndexes.map(\.name) {
            if let problem = DynamoDBNaming.problem(tableOrIndexName: name, what: "index") {
                problems.append(problem)
            } else if !names.insert(name).inserted {
                problems.append("Two indexes are named “\(name)”.")
            }
        }
        for index in globalIndexes {
            if !(1...4).contains(index.partitionKeys.count) {
                problems.append("The index “\(index.name)” needs a partition key of 1 to 4 attributes.")
            }
            if index.sortKeys.count > 4 { problems.append("The index “\(index.name)” has a sort key of more than 4 attributes.") }
            let keyNames = index.keyAttributes.map(\.attributeName)
            if Set(keyNames).count != keyNames.count { problems.append("The index “\(index.name)” names an attribute twice in its key.") }
            problems += Self.projectionProblems(index.projection, index: index.name)
        }
        if !localIndexes.isEmpty {
            if sortKey == nil { problems.append("Local secondary indexes need a table with a sort key.") }
            if localIndexes.count > 5 { problems.append("A table has at most 5 local secondary indexes, and there are \(localIndexes.count).") }
            for index in localIndexes {
                if index.sortKey.attributeName == partitionKey.attributeName {
                    problems.append("The local index “\(index.name)” sorts by the partition key; choose another attribute.")
                }
                problems += Self.projectionProblems(index.projection, index: index.name)
            }
        }
        let projected = (globalIndexes.map(\.projection) + localIndexes.map(\.projection))
            .filter { $0.projectionType == .include }.reduce(0) { $0 + $1.nonKeyAttributes.count }
        if projected > 100 {
            problems.append("The indexes project \(projected) attributes by name; DynamoDB allows 100 across a table’s indexes.")
        }
        return problems
    }

    static func projectionProblems(_ projection: DynamoDBProjection, index: String) -> [String] {
        switch projection.projectionType {
        case .include:
            if projection.nonKeyAttributes.isEmpty { return ["The index “\(index)” includes chosen attributes: name at least one."] }
            if projection.nonKeyAttributes.count > 20 { return ["The index “\(index)” includes more than 20 attributes by name."] }
            if projection.nonKeyAttributes.contains(where: \.isEmpty) { return ["The index “\(index)” includes an attribute without a name."] }
            return []
        case .all, .keysOnly:
            return []
        }
    }

    // MARK: The request

    /// CreateTable's body.
    var json: RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("AttributeDefinitions", DynamoDBTableJSON.attributeDefinitions(attributeDefinitions))
        var keys = [DynamoDBKeyElement(attributeName: partitionKey.attributeName, keyType: .hash)]
        if let sortKey { keys.append(DynamoDBKeyElement(attributeName: sortKey.attributeName, keyType: .range)) }
        object.set("KeySchema", DynamoDBTableJSON.keySchema(keys))
        object.set("BillingMode", billingMode.rawValue)
        if billingMode == .provisioned { object.set("ProvisionedThroughput", capacity?.json) }
        if billingMode == .onDemand, let maximum = onDemandMaximum, !maximum.isEmpty { object.set("OnDemandThroughput", maximum.json) }
        if let warm = warmThroughput, !warm.isEmpty { object.set("WarmThroughput", warm.json) }
        if !globalIndexes.isEmpty { object.set("GlobalSecondaryIndexes", .array(globalIndexes.map { $0.json(billingMode: billingMode) })) }
        if !localIndexes.isEmpty { object.set("LocalSecondaryIndexes", .array(localIndexes.map { $0.json(partitionKey: partitionKey.attributeName) })) }
        if let stream {
            var specification = DynamoDBWireObject()
            specification.set("StreamEnabled", true)
            specification.set("StreamViewType", stream.rawValue)
            object.set("StreamSpecification", specification.json)
        }
        object.set("SSESpecification", encryption.sseSpecification(forUpdate: false))
        if tableClass != .standard { object.set("TableClass", tableClass.rawValue) }
        if deletionProtection { object.set("DeletionProtectionEnabled", true) }
        if !tags.isEmpty { object.set("Tags", .array(tags.map(\.json))) }
        if let policy = resourcePolicy?.trimmingCharacters(in: .whitespacesAndNewlines), !policy.isEmpty { object.set("ResourcePolicy", policy) }
        return object.json
    }

    /// The CreateTable request PuggleDB sends, as JSON text (laid out to read when `pretty`).
    public func requestText(pretty: Bool = true) -> String {
        String(decoding: RelationalJSONWriter.bytes(json, pretty: pretty), as: UTF8.self)
    }
}

/// The JSON pieces table requests share.
enum DynamoDBTableJSON {
    static func keySchema(_ elements: [DynamoDBKeyElement]) -> RelationalJSONValue {
        .array(elements.map { element in
            var object = DynamoDBWireObject()
            object.set("AttributeName", element.attributeName)
            object.set("KeyType", element.keyType.rawValue)
            return object.json
        })
    }

    static func attributeDefinitions(_ definitions: [DynamoDBAttributeDefinition]) -> RelationalJSONValue {
        .array(definitions.map { definition in
            var object = DynamoDBWireObject()
            object.set("AttributeName", definition.attributeName)
            object.set("AttributeType", definition.attributeType.rawValue)
            return object.json
        })
    }

    static func projection(_ projection: DynamoDBProjection) -> RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("ProjectionType", projection.projectionType.rawValue)
        if projection.projectionType == .include {
            object.set("NonKeyAttributes", .array(projection.nonKeyAttributes.map { .string($0) }))
        }
        return object.json
    }
}
