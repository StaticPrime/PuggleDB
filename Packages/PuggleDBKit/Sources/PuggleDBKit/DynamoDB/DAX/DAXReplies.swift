import Foundation

/// What encoding a request and reading its reply need from the node it goes to: the tables' key schemas and the
/// attribute lists, which DAX numbers per node.
protocol DAXLookups: Sendable {
    /// The table's key schema (`defineKeySchema`).
    func keySchema(_ table: String) async throws -> DAXKeySchema
    /// The number of a list of attribute names, sorted as DAX sorts them (`defineAttributeListId`); 1 for no names.
    func attributeListID(_ names: [String]) async throws -> Int
    /// The names a list's number stands for (`defineAttributeList`); none for 1.
    func attributeNames(_ listID: Int) async throws -> [String]
}

/// A reply DAX sent that PuggleDB can't read.
struct DAXUnreadableReply: Error, Hashable, Sendable {
    var detail: String

    init(_ detail: String) {
        self.detail = detail
    }

    init(_ error: any Error) {
        detail = (error as? DAXAttributeValues.Unreadable)?.detail ?? (error as? DAXUnreadableReply)?.detail ?? String(describing: error)
    }
}

/// Reads the parts of DAX's replies: items, projected items, capacity and item collection sizes.
enum DAXReplies {
    /// An item from the bytes of its attributes besides the key, with the key it was asked for put back first.
    static func item(values bytes: [UInt8], key: DynamoDBItem, lookups: any DAXLookups) async throws -> DynamoDBItem {
        let decoded: (listID: Int, values: [DynamoDBValue])
        do {
            decoded = try DAXKeys.decodeValues(bytes)
        } catch {
            throw DAXUnreadableReply(error)
        }
        let names = decoded.listID == 1 ? [] : try await lookups.attributeNames(decoded.listID)
        guard names.count == decoded.values.count else {
            throw DAXUnreadableReply("an item with \(decoded.values.count) values for \(names.count) attribute names")
        }
        var attributes = key.attributes
        for (name, value) in zip(names, decoded.values) {
            attributes.append(DynamoDBAttribute(name: name, value: value))
        }
        return DynamoDBItem(attributes)
    }

    /// An item from a projection's reply, `{ordinal: value}`, where each ordinal is a projected path's place in the
    /// projection: maps and lists are rebuilt from the paths, list elements kept in their indexes' order.
    static func projected(_ item: DAXCBORItem, paths: [DynamoDBAttributePath]) throws -> DynamoDBItem {
        guard let pairs = item.map else { throw DAXUnreadableReply("a projected item that isn't a map") }
        var root = DAXProjectedNode.map([])
        for pair in pairs {
            guard let ordinal = pair.key.int, paths.indices.contains(ordinal) else {
                throw DAXUnreadableReply("a projected value for a path that wasn't asked for")
            }
            let value: DynamoDBValue
            do {
                value = try DAXAttributeValues.value(pair.value)
            } catch {
                throw DAXUnreadableReply(error)
            }
            root.insert(value, at: paths[ordinal].elements[...])
        }
        guard case .map(let item) = root.value else { return [:] }
        return item
    }

    /// An UPDATED_OLD or UPDATED_NEW reply's attributes: the number of a list of names, then a map of a place in that
    /// list to a value.
    static func updatedAttributes(_ bytes: [UInt8], lookups: any DAXLookups) async throws -> DynamoDBItem {
        var reader = DAXCBORReader(bytes)
        let listItem: DAXCBORItem
        let mapItem: DAXCBORItem
        do {
            listItem = try reader.read()
            mapItem = try reader.read()
        } catch {
            throw DAXUnreadableReply("updated attributes that can't be read")
        }
        guard let listID = listItem.int, let pairs = mapItem.map else { throw DAXUnreadableReply("updated attributes that aren't a list and a map") }
        let names = listID == 1 ? [] : try await lookups.attributeNames(listID)
        var attributes: [DynamoDBAttribute] = []
        for pair in pairs {
            guard let ordinal = pair.key.int, names.indices.contains(ordinal) else {
                throw DAXUnreadableReply("an updated attribute that isn't in its list")
            }
            do {
                attributes.append(DynamoDBAttribute(name: names[ordinal], value: try DAXAttributeValues.value(pair.value)))
            } catch {
                throw DAXUnreadableReply(error)
            }
        }
        return DynamoDBItem(attributes)
    }

    // MARK: Capacity

    /// The capacity of a request other than a transaction: a byte string holding the table's name, the units in
    /// all, the table's units, and maps of each global and local secondary index's units.
    static func simpleCapacity(_ item: DAXCBORItem) throws -> DynamoDBConsumedCapacity? {
        if item.isNull { return nil }
        guard let bytes = item.bytes else { throw DAXUnreadableReply("capacity that isn't a byte string") }
        var reader = DAXCBORReader(bytes)
        var parts: [DAXCBORItem] = []
        do {
            while !reader.isAtEnd, parts.count < 5 { parts.append(try reader.read()) }
        } catch {
            throw DAXUnreadableReply("capacity that can't be read")
        }
        guard let name = parts.first?.text else { throw DAXUnreadableReply("capacity without its table's name") }
        func units(_ index: Int) -> Double? { parts.count > index ? parts[index].double : nil }
        func indexes(_ index: Int) -> [String: DynamoDBCapacity] {
            guard parts.count > index, let pairs = parts[index].map else { return [:] }
            var result: [String: DynamoDBCapacity] = [:]
            for pair in pairs {
                if let indexName = pair.key.text { result[indexName] = DynamoDBCapacity(capacityUnits: pair.value.double) }
            }
            return result
        }
        return DynamoDBConsumedCapacity(tableName: name, total: DynamoDBCapacity(capacityUnits: units(1)),
                                        table: units(2).map { DynamoDBCapacity(capacityUnits: $0) },
                                        localSecondaryIndexes: indexes(4), globalSecondaryIndexes: indexes(3))
    }

    /// A list of simple capacities (batches).
    static func simpleCapacities(_ item: DAXCBORItem?) throws -> [DynamoDBConsumedCapacity] {
        guard let item, let entries = item.array else { return [] }
        var result: [DynamoDBConsumedCapacity] = []
        for entry in entries {
            if let capacity = try simpleCapacity(entry) { result.append(capacity) }
        }
        return result
    }

    /// A transaction's capacities: maps of 1 units, 2 read units, 3 write units, 4 the table's name, 5 the table's
    /// share, 6 and 7 each global and local secondary index's share.
    static func extendedCapacities(_ item: DAXCBORItem?) -> [DynamoDBConsumedCapacity] {
        guard let item, let entries = item.array else { return [] }
        func capacity(_ map: DAXCBORItem?) -> DynamoDBCapacity? {
            guard let map, map.map != nil else { return nil }
            return DynamoDBCapacity(capacityUnits: map.member(1)?.double, readCapacityUnits: map.member(2)?.double, writeCapacityUnits: map.member(3)?.double)
        }
        func indexes(_ map: DAXCBORItem?) -> [String: DynamoDBCapacity] {
            var result: [String: DynamoDBCapacity] = [:]
            for pair in map?.map ?? [] {
                if let name = pair.key.text, let share = capacity(pair.value) { result[name] = share }
            }
            return result
        }
        return entries.compactMap { entry in
            guard entry.map != nil else { return nil }
            return DynamoDBConsumedCapacity(tableName: entry.member(4)?.text ?? "", total: capacity(entry) ?? DynamoDBCapacity(), table: capacity(entry.member(5)),
                                            localSecondaryIndexes: indexes(entry.member(7)), globalSecondaryIndexes: indexes(entry.member(6)))
        }
    }

    // MARK: Item collections

    /// An item collection's size: a byte string holding the partition key's value and the low and high estimates
    /// in GB.
    static func itemCollectionMetrics(_ item: DAXCBORItem?, partitionKey: String) throws -> DynamoDBItemCollectionMetrics? {
        guard let item, !item.isNull else { return nil }
        guard let bytes = item.bytes else { throw DAXUnreadableReply("an item collection's size that isn't a byte string") }
        var reader = DAXCBORReader(bytes)
        do {
            let key = try DAXAttributeValues.value(try reader.read())
            var range: [Double] = []
            while !reader.isAtEnd, range.count < 2 {
                if let number = try reader.read().double { range.append(number) }
            }
            return DynamoDBItemCollectionMetrics(itemCollectionKey: [partitionKey: key], sizeEstimateRangeGB: range)
        } catch {
            throw DAXUnreadableReply("an item collection's size that can't be read")
        }
    }

    /// Item collection sizes by table: `{table: [size…]}`.
    static func itemCollectionMetricsByTable(_ item: DAXCBORItem?, lookups: any DAXLookups) async throws -> [String: [DynamoDBItemCollectionMetrics]] {
        var result: [String: [DynamoDBItemCollectionMetrics]] = [:]
        for pair in item?.map ?? [] {
            guard let table = pair.key.text else { continue }
            let partitionKey = try await lookups.keySchema(table).partition.name
            var sizes: [DynamoDBItemCollectionMetrics] = []
            for entry in pair.value.array ?? [] {
                if let size = try itemCollectionMetrics(entry, partitionKey: partitionKey) { sizes.append(size) }
            }
            result[table] = sizes
        }
        return result
    }
}

/// A projected item being rebuilt from its paths.
private indirect enum DAXProjectedNode {
    case leaf(DynamoDBValue)
    case map([(name: String, node: DAXProjectedNode)])
    case list([(index: Int, node: DAXProjectedNode)])

    /// Puts `value` at `path` under this node, making maps and lists on the way.
    mutating func insert(_ value: DynamoDBValue, at path: ArraySlice<DynamoDBAttributePath.Element>) {
        guard let first = path.first else {
            self = .leaf(value)
            return
        }
        let rest = path.dropFirst()
        switch first {
        case .name(let name):
            var entries: [(name: String, node: DAXProjectedNode)] = []
            if case .map(let existing) = self { entries = existing }
            if let index = entries.firstIndex(where: { $0.name == name }) {
                entries[index].node.insert(value, at: rest)
            } else {
                var node = DAXProjectedNode.map([])
                node.insert(value, at: rest)
                entries.append((name, node))
            }
            self = .map(entries)
        case .index(let position):
            var entries: [(index: Int, node: DAXProjectedNode)] = []
            if case .list(let existing) = self { entries = existing }
            if let index = entries.firstIndex(where: { $0.index == position }) {
                entries[index].node.insert(value, at: rest)
            } else {
                var node = DAXProjectedNode.map([])
                node.insert(value, at: rest)
                entries.append((position, node))
            }
            self = .list(entries)
        }
    }

    var value: DynamoDBValue {
        switch self {
        case .leaf(let value): value
        case .map(let entries): .map(DynamoDBItem(entries.map { DynamoDBAttribute(name: $0.name, value: $0.node.value) }))
        case .list(let entries): .list(entries.sorted { $0.index < $1.index }.map(\.node.value))
        }
    }
}
