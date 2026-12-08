import Foundation

/// Why a value's text doesn't read as a DynamoDB value, in a sentence that says where.
public struct DynamoDBValueError: LocalizedError, Hashable, Sendable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// DynamoDB JSON, the form DynamoDB itself sends and takes: each value an object of one type tag and its contents
/// (`{"S":"Pug"}`, `{"N":"12.5"}`, `{"M":{"age":{"N":"3"}}}`), an item an object of such values. Numbers are kept as
/// their text both ways, and attributes keep their order.
public enum DynamoDBJSON {
    /// The item in DynamoDB JSON text: `{"id":{"S":"p1"},"age":{"N":"3"}}`.
    public static func item(from text: String) throws(DynamoDBValueError) -> DynamoDBItem {
        try item(from: Data(text.utf8))
    }

    /// The item in DynamoDB JSON bytes.
    public static func item(from data: Data) throws(DynamoDBValueError) -> DynamoDBItem {
        try item(parse(data), path: "")
    }

    /// The value in DynamoDB JSON text: `{"SS":["a","b"]}`.
    public static func value(from text: String) throws(DynamoDBValueError) -> DynamoDBValue {
        try value(parse(Data(text.utf8)), path: "")
    }

    /// The item as DynamoDB JSON text, compact or with two spaces per level.
    public static func text(_ item: DynamoDBItem, pretty: Bool = false) -> String {
        String(decoding: RelationalJSONWriter.bytes(json(item), pretty: pretty), as: UTF8.self)
    }

    /// The value as DynamoDB JSON text.
    public static func text(_ value: DynamoDBValue, pretty: Bool = false) -> String {
        String(decoding: RelationalJSONWriter.bytes(json(value), pretty: pretty), as: UTF8.self)
    }

    // MARK: Wire values

    /// JSON text read strictly; a sentence saying where it goes wrong otherwise.
    static func parse(_ data: Data) throws(DynamoDBValueError) -> RelationalJSONValue {
        do {
            return try RelationalJSONParser.parse(Array(data))
        } catch {
            throw DynamoDBValueError("The JSON doesn’t read: \(error.message) (line \(error.line), column \(error.column)).")
        }
    }

    /// An item from a JSON object of DynamoDB JSON values. `path` names where it is, for errors ("" at the top).
    static func item(_ json: RelationalJSONValue, path: String) throws(DynamoDBValueError) -> DynamoDBItem {
        guard case .object(let members) = json else {
            throw DynamoDBValueError("\(place(path, "An item")) must be a JSON object of attributes.")
        }
        var attributes: [DynamoDBAttribute] = []
        attributes.reserveCapacity(members.count)
        for member in members {
            attributes.append(DynamoDBAttribute(name: member.key, value: try value(member.value, path: join(path, member.key))))
        }
        return DynamoDBItem(attributes)
    }

    /// A value from its DynamoDB JSON object.
    static func value(_ json: RelationalJSONValue, path: String) throws(DynamoDBValueError) -> DynamoDBValue {
        guard case .object(let members) = json, members.count == 1, let member = members.first else {
            throw DynamoDBValueError("\(place(path, "A value")) must be an object with one type, such as {\"S\": \"text\"} or {\"N\": \"12\"}.")
        }
        guard let type = DynamoDBValueType(rawValue: member.key) else {
            throw DynamoDBValueError("\(place(path, "A value")) has the type “\(member.key)”, which DynamoDB doesn’t have. The types are S, N, B, "
                + "SS, NS, BS, M, L, NULL and BOOL.")
        }
        let contents = member.value
        switch type {
        case .string:
            guard case .string(let text) = contents else { throw typeError(path, "S", "a string") }
            return .string(text)
        case .number:
            return .number(try number(contents, path: path))
        case .binary:
            return .binary(try binary(contents, path: path))
        case .stringSet:
            guard case .array(let items) = contents else { throw typeError(path, "SS", "a list of strings") }
            var texts: [String] = []
            for item in items {
                guard case .string(let text) = item else { throw typeError(path, "SS", "a list of strings") }
                texts.append(text)
            }
            return .stringSet(texts)
        case .numberSet:
            guard case .array(let items) = contents else { throw typeError(path, "NS", "a list of numbers in strings") }
            var numbers: [DynamoDBNumber] = []
            for item in items { numbers.append(try number(item, path: path)) }
            return .numberSet(numbers)
        case .binarySet:
            guard case .array(let items) = contents else { throw typeError(path, "BS", "a list of base64 strings") }
            var datas: [Data] = []
            for item in items { datas.append(try binary(item, path: path)) }
            return .binarySet(datas)
        case .map:
            return .map(try item(contents, path: path))
        case .list:
            guard case .array(let items) = contents else { throw typeError(path, "L", "a list of values") }
            var values: [DynamoDBValue] = []
            values.reserveCapacity(items.count)
            for (index, item) in items.enumerated() { values.append(try value(item, path: path + "[\(index)]")) }
            return .list(values)
        case .null:
            guard case .bool(true) = contents else { throw typeError(path, "NULL", "true") }
            return .null
        case .bool:
            guard case .bool(let flag) = contents else { throw typeError(path, "BOOL", "true or false") }
            return .bool(flag)
        }
    }

    /// The JSON object of an item's DynamoDB JSON values.
    static func json(_ item: DynamoDBItem) -> RelationalJSONValue {
        .object(item.attributes.map { RelationalJSONMember(key: $0.name, value: json($0.value)) })
    }

    /// A value's DynamoDB JSON object.
    static func json(_ value: DynamoDBValue) -> RelationalJSONValue {
        let contents: RelationalJSONValue
        switch value {
        case .string(let text): contents = .string(text)
        case .number(let number): contents = .string(number.text)
        case .binary(let data): contents = .string(data.base64EncodedString())
        case .stringSet(let texts): contents = .array(texts.map { .string($0) })
        case .numberSet(let numbers): contents = .array(numbers.map { .string($0.text) })
        case .binarySet(let items): contents = .array(items.map { .string($0.base64EncodedString()) })
        case .map(let map): contents = json(map)
        case .list(let list): contents = .array(list.map { json($0) })
        case .null: contents = .bool(true)
        case .bool(let flag): contents = .bool(flag)
        }
        return .object([RelationalJSONMember(key: value.type.rawValue, value: contents)])
    }

    // MARK: Pieces

    private static func number(_ json: RelationalJSONValue, path: String) throws(DynamoDBValueError) -> DynamoDBNumber {
        let text: String
        switch json {
        case .string(let string): text = string
        // DynamoDB sends numbers in strings; a bare JSON number is read too, keeping its text.
        case .number(let string): text = string
        default: throw typeError(path, "N", "a number in a string")
        }
        guard let number = DynamoDBNumber(text) else {
            throw DynamoDBValueError("\(place(path, "A number")) “\(text)” isn’t a number.")
        }
        return number
    }

    private static func binary(_ json: RelationalJSONValue, path: String) throws(DynamoDBValueError) -> Data {
        guard case .string(let text) = json else { throw typeError(path, "B", "base64 text") }
        guard let data = Data(base64Encoded: text) else {
            throw DynamoDBValueError("\(place(path, "A binary value")) isn’t base64 text.")
        }
        return data
    }

    private static func typeError(_ path: String, _ tag: String, _ expected: String) -> DynamoDBValueError {
        DynamoDBValueError("\(place(path, "A value")) of type \(tag) must hold \(expected).")
    }

    /// "The attribute “a.b[2]”" for a path, else the fallback.
    static func place(_ path: String, _ fallback: String) -> String {
        path.isEmpty ? fallback : "The attribute “\(path)”"
    }

    /// A path one level down: "address.city".
    static func join(_ path: String, _ name: String) -> String {
        path.isEmpty ? name : path + "." + name
    }
}

/// Plain JSON, as people write data and as exports offer it: strings, numbers, true and false, null, arrays and
/// objects, read into DynamoDB values and written from them.
///
/// Reading: a string is S, a number N (its text kept exactly), true and false BOOL, null NULL, an array L and an
/// object M. Writing: S, N (as a JSON number, its text exact), BOOL, NULL, L and M as themselves; B as base64 text; the
/// sets as arrays (of strings, numbers or base64 text). Sets and binary data don't come back as themselves, so plain
/// JSON is for reading and writing data, and DynamoDB JSON for keeping every type.
public enum DynamoDBPlainJSON {
    /// The item in plain JSON text: `{"id":"p1","age":3}`.
    public static func item(from text: String) throws(DynamoDBValueError) -> DynamoDBItem {
        let json = try DynamoDBJSON.parse(Data(text.utf8))
        guard case .object = json, case .map(let item) = value(json) else {
            throw DynamoDBValueError("An item must be a JSON object.")
        }
        return item
    }

    /// The value in plain JSON text.
    public static func value(from text: String) throws(DynamoDBValueError) -> DynamoDBValue {
        value(try DynamoDBJSON.parse(Data(text.utf8)))
    }

    /// The item as plain JSON text, compact or with two spaces per level.
    public static func text(_ item: DynamoDBItem, pretty: Bool = false) -> String {
        String(decoding: RelationalJSONWriter.bytes(json(.map(item)), pretty: pretty), as: UTF8.self)
    }

    /// The value as plain JSON text.
    public static func text(_ value: DynamoDBValue, pretty: Bool = false) -> String {
        String(decoding: RelationalJSONWriter.bytes(json(value), pretty: pretty), as: UTF8.self)
    }

    /// A plain JSON value as a DynamoDB value.
    static func value(_ json: RelationalJSONValue) -> DynamoDBValue {
        switch json {
        case .null: .null
        case .bool(let flag): .bool(flag)
        // JSON's number grammar is a subset of DynamoDB's, so its text always reads as a number.
        case .number(let text): DynamoDBNumber(text).map { .number($0) } ?? .string(text)
        case .string(let text): .string(text)
        case .array(let items): .list(items.map { value($0) })
        case .object(let members): .map(DynamoDBItem(members.map { DynamoDBAttribute(name: $0.key, value: value($0.value)) }))
        }
    }

    /// A DynamoDB value as plain JSON.
    static func json(_ value: DynamoDBValue) -> RelationalJSONValue {
        switch value {
        case .string(let text): .string(text)
        case .number(let number): .number(number.text)
        case .binary(let data): .string(data.base64EncodedString())
        case .stringSet(let texts): .array(texts.map { .string($0) })
        case .numberSet(let numbers): .array(numbers.map { .number($0.text) })
        case .binarySet(let items): .array(items.map { .string($0.base64EncodedString()) })
        case .map(let map): .object(map.attributes.map { RelationalJSONMember(key: $0.name, value: json($0.value)) })
        case .list(let list): .array(list.map { json($0) })
        case .null: .null
        case .bool(let flag): .bool(flag)
        }
    }
}

extension DynamoDBItem {
    /// The item in DynamoDB JSON text.
    public init(dynamoDBJSON text: String) throws(DynamoDBValueError) {
        self = try DynamoDBJSON.item(from: text)
    }

    /// The item as DynamoDB JSON text.
    public func dynamoDBJSON(pretty: Bool = false) -> String {
        DynamoDBJSON.text(self, pretty: pretty)
    }
}

extension DynamoDBValue {
    /// The value in DynamoDB JSON text.
    public init(dynamoDBJSON text: String) throws(DynamoDBValueError) {
        self = try DynamoDBJSON.value(from: text)
    }

    /// The value as DynamoDB JSON text.
    public func dynamoDBJSON(pretty: Bool = false) -> String {
        DynamoDBJSON.text(self, pretty: pretty)
    }
}
