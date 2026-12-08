import Foundation

/// A table's key as a DAX node reports it (`defineKeySchema`): the partition key, then the sort key if there is one.
struct DAXKeySchema: Hashable, Sendable {
    struct Attribute: Hashable, Sendable {
        var name: String
        /// S, N or B.
        var type: DynamoDBValueType
    }

    var partition: Attribute
    var sort: Attribute?

    init(partition: Attribute, sort: Attribute? = nil) {
        self.partition = partition
        self.sort = sort
    }

    /// The schema from `defineKeySchema`'s reply: a map of name to type, the partition key first.
    init(_ item: DAXCBORItem) throws(DAXAttributeValues.Unreadable) {
        guard let pairs = item.map, (1...2).contains(pairs.count) else {
            throw DAXAttributeValues.Unreadable(detail: "a key schema that isn't a map of one or two attributes")
        }
        var attributes: [Attribute] = []
        for pair in pairs {
            guard let name = pair.key.text, let typeName = pair.value.text, let type = DynamoDBValueType(rawValue: typeName), type.isKeyType else {
                throw DAXAttributeValues.Unreadable(detail: "a key schema with an attribute that isn't a name and S, N or B")
            }
            attributes.append(Attribute(name: name, type: type))
        }
        partition = attributes[0]
        sort = attributes.count > 1 ? attributes[1] : nil
    }

    /// The key attributes' names, the partition key's first.
    var names: [String] {
        [partition.name] + (sort.map { [$0.name] } ?? [])
    }

    /// Whether `name` is one of the key's attributes.
    func contains(_ name: String) -> Bool {
        name == partition.name || name == sort?.name
    }
}

/// A key or an item that doesn't fit the table's key, in DynamoDB's words (a `ValidationException`).
struct DAXKeyProblem: Error, Hashable, Sendable {
    var message: String

    /// DynamoDB's message for a key with attributes missing, extra or of the wrong type.
    static let schemaMismatch = DAXKeyProblem(message: "The provided key element does not match the schema")
}

/// How DAX writes a key: one byte string from the table's key schema.
///
/// - A partition key alone is its value's bytes: a string's UTF-8, binary as it is, or a number's CBOR.
/// - With a sort key, the partition key is a CBOR item (text, number or byte string), followed by the sort key's bytes:
///   a string's UTF-8, binary as it is, or a number in DAX's order-preserving decimal encoding.
enum DAXKeys {
    /// The key bytes of `key`, which must hold exactly the key's attributes with the key's types.
    static func encode(_ key: DynamoDBItem, schema: DAXKeySchema) throws(DAXKeyProblem) -> [UInt8] {
        guard key.count == schema.names.count else { throw .schemaMismatch }
        return try encodeKey(of: key, schema: schema, inItem: false)
    }

    /// The key bytes of an item's key attributes (a PutItem's item), with DynamoDB's messages for a key attribute
    /// that's missing or of the wrong type.
    static func encode(keyOf item: DynamoDBItem, schema: DAXKeySchema) throws(DAXKeyProblem) -> [UInt8] {
        try encodeKey(of: item, schema: schema, inItem: true)
    }

    private static func encodeKey(of item: DynamoDBItem, schema: DAXKeySchema, inItem: Bool) throws(DAXKeyProblem) -> [UInt8] {
        let partition = try keyValue(schema.partition, in: item, inItem: inItem)
        guard let sortAttribute = schema.sort else {
            switch partition {
            case .string(let text): return Array(text.utf8)
            case .binary(let data): return Array(data)
            case .number(let number): return DAXAttributeValues.encoded(.number(number))
            default: throw .schemaMismatch
            }
        }
        let sort = try keyValue(sortAttribute, in: item, inItem: inItem)
        var bytes = DAXAttributeValues.encoded(partition)
        switch sort {
        case .string(let text): bytes += Array(text.utf8)
        case .binary(let data): bytes += Array(data)
        case .number(let number): bytes += DAXLexDecimal.encode(number)
        default: throw .schemaMismatch
        }
        return bytes
    }

    /// The value of one key attribute, checked as DynamoDB checks it.
    private static func keyValue(_ attribute: DAXKeySchema.Attribute, in item: DynamoDBItem, inItem: Bool) throws(DAXKeyProblem) -> DynamoDBValue {
        guard let value = item[attribute.name] else {
            if inItem {
                throw DAXKeyProblem(message: "One or more parameter values were invalid: Missing the key \(attribute.name) in the item")
            }
            throw .schemaMismatch
        }
        guard value.type == attribute.type else {
            if inItem {
                throw DAXKeyProblem(message: "One or more parameter values were invalid: Type mismatch for key \(attribute.name) expected: "
                    + "\(attribute.type.rawValue) actual: \(value.type.rawValue)")
            }
            throw .schemaMismatch
        }
        let isEmpty = switch value {
        case .string(let text): text.isEmpty
        case .binary(let data): data.isEmpty
        default: false
        }
        if isEmpty {
            throw DAXKeyProblem(message: "One or more parameter values are not valid. The AttributeValue for a key attribute cannot contain an "
                + "empty \(value.type == .string ? "string" : "binary") value. Key: \(attribute.name)")
        }
        return value
    }

    /// The key that key bytes hold.
    static func decode(_ bytes: [UInt8], schema: DAXKeySchema) throws(DAXAttributeValues.Unreadable) -> DynamoDBItem {
        guard let sortAttribute = schema.sort else {
            return [schema.partition.name: try rawValue(bytes[...], type: schema.partition.type, sortKey: false)]
        }
        var reader = DAXCBORReader(bytes)
        let partition: DynamoDBValue
        do {
            partition = try DAXAttributeValues.value(try reader.read())
        } catch let error as DAXAttributeValues.Unreadable {
            throw error
        } catch {
            throw DAXAttributeValues.Unreadable(detail: "a key whose partition key can't be read")
        }
        guard partition.type == schema.partition.type else {
            throw DAXAttributeValues.Unreadable(detail: "a key whose partition key isn't of the table's type")
        }
        let sort = try rawValue(bytes[reader.position...], type: sortAttribute.type, sortKey: true)
        return [schema.partition.name: partition, sortAttribute.name: sort]
    }

    /// A key value written without a CBOR head.
    private static func rawValue(_ bytes: ArraySlice<UInt8>, type: DynamoDBValueType, sortKey: Bool) throws(DAXAttributeValues.Unreadable)
        -> DynamoDBValue {
        switch type {
        case .string:
            guard let text = String(bytes: bytes, encoding: .utf8) else { throw DAXAttributeValues.Unreadable(detail: "a key string that isn't UTF-8") }
            return .string(text)
        case .binary:
            return .binary(Data(bytes))
        case .number:
            if sortKey {
                guard let number = DAXLexDecimal.decode(bytes) else { throw DAXAttributeValues.Unreadable(detail: "a sort key number that can't be read") }
                return .number(number)
            }
            var reader = DAXCBORReader(Array(bytes))
            do {
                return .number(try DAXAttributeValues.number(try reader.read()))
            } catch let error as DAXAttributeValues.Unreadable {
                throw error
            } catch {
                throw DAXAttributeValues.Unreadable(detail: "a partition key number that can't be read")
            }
        default:
            throw DAXAttributeValues.Unreadable(detail: "a key of type \(type.rawValue)")
        }
    }

    // MARK: Index keys

    /// An index's start or last key: a byte string holding a map of each key attribute (the table's and the index's) to
    /// its value, written as an indefinite map.
    static func encodeCompound(_ key: DynamoDBItem) -> [UInt8] {
        var writer = DAXCBORWriter()
        writer.indefiniteMapStart()
        for attribute in key.attributes {
            writer.text(attribute.name)
            DAXAttributeValues.write(attribute.value, to: &writer)
        }
        writer.end()
        return writer.bytes
    }

    /// The key a compound key's bytes hold.
    static func decodeCompound(_ bytes: [UInt8]) throws(DAXAttributeValues.Unreadable) -> DynamoDBItem {
        var reader = DAXCBORReader(bytes)
        let item: DAXCBORItem
        do {
            item = try reader.read()
        } catch {
            throw DAXAttributeValues.Unreadable(detail: "an index key that can't be read")
        }
        guard case .map(let item) = try DAXAttributeValues.value(item) else {
            throw DAXAttributeValues.Unreadable(detail: "an index key that isn't a map")
        }
        return item
    }

    // MARK: Attributes besides the key

    /// The names of an item's attributes besides the key, in the order DAX lists them: by Unicode code point, which is
    /// UTF-8 byte order.
    static func nonKeyNames(of item: DynamoDBItem, schema: DAXKeySchema) -> [String] {
        item.names.filter { !schema.contains($0) }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// The bytes of an item's attributes besides the key: the ID of their names' list, then each value in the list's
    /// order.
    static func encodeValues(_ item: DynamoDBItem, names: [String], listID: Int) -> [UInt8] {
        var writer = DAXCBORWriter()
        writer.int(listID)
        for name in names {
            // Every name comes from the item.
            DAXAttributeValues.write(item[name] ?? .null, to: &writer)
        }
        return writer.bytes
    }

    /// The ID of the names' list and the values, from the bytes of an item's attributes besides the key.
    static func decodeValues(_ bytes: [UInt8]) throws(DAXAttributeValues.Unreadable) -> (listID: Int, values: [DynamoDBValue]) {
        var reader = DAXCBORReader(bytes)
        do {
            guard let listID = try reader.read().int else { throw DAXAttributeValues.Unreadable(detail: "an item without its attribute list") }
            var values: [DynamoDBValue] = []
            while !reader.isAtEnd {
                values.append(try DAXAttributeValues.value(try reader.read()))
            }
            return (listID, values)
        } catch let error as DAXAttributeValues.Unreadable {
            throw error
        } catch {
            throw DAXAttributeValues.Unreadable(detail: "an item's values that can't be read")
        }
    }
}
