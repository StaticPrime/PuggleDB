import Foundation

/// A JSON object written for a request, its members in the order they're added. Members given nil are left out, as
/// DynamoDB wants parameters that aren't set left out rather than sent empty.
struct DynamoDBWireObject {
    private(set) var members: [RelationalJSONMember] = []

    init() {}

    mutating func set(_ key: String, _ value: RelationalJSONValue?) {
        guard let value else { return }
        members.append(RelationalJSONMember(key: key, value: value))
    }

    mutating func set(_ key: String, _ text: String?) {
        set(key, text.map { RelationalJSONValue.string($0) })
    }

    mutating func set(_ key: String, _ flag: Bool?) {
        set(key, flag.map { RelationalJSONValue.bool($0) })
    }

    mutating func set(_ key: String, _ number: Int?) {
        set(key, number.map { RelationalJSONValue.number(String($0)) })
    }

    /// An item, a key or a map of attributes, in DynamoDB JSON.
    mutating func set(_ key: String, _ item: DynamoDBItem?) {
        set(key, item.map { DynamoDBJSON.json($0) })
    }

    /// `ExpressionAttributeNames`: left out when empty, as DynamoDB refuses an empty map.
    mutating func set(_ key: String, names: [String: String]) {
        guard !names.isEmpty else { return }
        set(key, RelationalJSONValue.object(names.sorted { $0.key < $1.key }.map { RelationalJSONMember(key: $0.key, value: .string($0.value)) }))
    }

    /// `ExpressionAttributeValues`: left out when empty, as DynamoDB refuses an empty map.
    mutating func set(_ key: String, values: [String: DynamoDBValue]) {
        guard !values.isEmpty else { return }
        set(key, RelationalJSONValue.object(values.sorted { $0.key < $1.key }.map { RelationalJSONMember(key: $0.key, value: DynamoDBJSON.json($0.value)) }))
    }

    var json: RelationalJSONValue { .object(members) }

    /// The request's body.
    var data: Data { Data(RelationalJSONWriter.bytes(json, pretty: false)) }
}

// MARK: Reading replies

extension RelationalJSONValue {
    /// The value of an object's member; nil for a missing key, a JSON null, or a value that isn't an object.
    func wireMember(_ key: String) -> RelationalJSONValue? {
        guard case .object(let members) = self, let value = members.first(where: { $0.key == key })?.value else { return nil }
        if case .null = value { return nil }
        return value
    }

    /// A string's text; nil for anything else.
    var wireString: String? {
        if case .string(let text) = self { text } else { nil }
    }

    /// An array's items; nil for anything else.
    var wireArray: [RelationalJSONValue]? {
        if case .array(let items) = self { items } else { nil }
    }

    /// An object's members; nil for anything else.
    var wireMembers: [RelationalJSONMember]? {
        if case .object(let members) = self { members } else { nil }
    }

    /// A number (or a number in a string) as a `Double`: capacity units, sizes, times in seconds.
    var wireDouble: Double? {
        switch self {
        case .number(let text), .string(let text): Double(text)
        default: nil
        }
    }

    /// A whole number (or one in a string); nil for anything else or one too large.
    var wireInt: Int? {
        switch self {
        case .number(let text), .string(let text): Int(text) ?? Double(text).flatMap { $0.isFinite && abs($0) < 9e18 ? Int($0) : nil }
        default: nil
        }
    }

    /// A Boolean; nil for anything else.
    var wireBool: Bool? {
        if case .bool(let flag) = self { flag } else { nil }
    }

    /// Seconds since 1970 as a date.
    var wireDate: Date? {
        wireDouble.map { Date(timeIntervalSince1970: $0) }
    }

    /// An array of strings, the strings only.
    var wireStrings: [String] {
        (wireArray ?? []).compactMap(\.wireString)
    }
}

/// Reading a reply's members as DynamoDB values, with errors that name the operation.
enum DynamoDBWire {
    /// The reply's JSON object. An empty body reads as `{}`, as AWS's JSON protocol allows.
    static func object(_ data: Data, operation: String, service: DynamoDBService = .dynamoDB) throws -> RelationalJSONValue {
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return .object([]) }
        do {
            let json = try DynamoDBJSON.parse(data)
            guard case .object = json else {
                throw DynamoDBError.unreadableReply(service: service, operation: operation, region: nil, status: 200, detail: "it isn’t a JSON object.")
            }
            return json
        } catch let error as DynamoDBValueError {
            throw DynamoDBError.unreadableReply(service: service, operation: operation, region: nil, status: 200, detail: error.message)
        }
    }

    /// An item in a reply; nil when the member is missing.
    static func item(_ json: RelationalJSONValue?, operation: String) throws -> DynamoDBItem? {
        guard let json else { return nil }
        do {
            return try DynamoDBJSON.item(json, path: "")
        } catch {
            throw DynamoDBError.unreadableReply(service: .dynamoDB, operation: operation, region: nil, status: 200, detail: error.message)
        }
    }

    /// A list of items in a reply; empty when the member is missing.
    static func items(_ json: RelationalJSONValue?, operation: String) throws -> [DynamoDBItem] {
        var items: [DynamoDBItem] = []
        for entry in json?.wireArray ?? [] {
            if let item = try item(entry, operation: operation) { items.append(item) }
        }
        return items
    }

    /// A value in a reply.
    static func value(_ json: RelationalJSONValue, operation: String) throws -> DynamoDBValue {
        do {
            return try DynamoDBJSON.value(json, path: "")
        } catch {
            throw DynamoDBError.unreadableReply(service: .dynamoDB, operation: operation, region: nil, status: 200, detail: error.message)
        }
    }
}
