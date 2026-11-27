/// The exact size of a value's BSON encoding, computed without encoding it: for the sample server's batch limits and
/// its size statistics (`collStats`, `dbStats`, `listDatabases`).
enum BSONSize {
    static func of(_ document: BSONDocument) -> Int {
        var size = 4 + 1
        for element in document {
            size += 1 + element.key.utf8.count + 1 + of(element.value)
        }
        return size
    }

    /// A value's bytes after its type byte and field name.
    static func of(_ value: BSONValue) -> Int {
        switch value {
        case .double, .date, .timestamp, .int64: 8
        case .string(let string), .javascript(let string), .symbol(let string): 4 + string.utf8.count + 1
        case .document(let document): of(document)
        case .array(let elements):
            elements.enumerated().reduce(4 + 1) { size, element in
                size + 1 + String(element.offset).utf8.count + 1 + of(element.element)
            }
        case .binary(let binary): 4 + 1 + binary.data.count + (binary.subtype == BSONBinary.oldBinarySubtype ? 4 : 0)
        case .undefined, .null, .minKey, .maxKey: 0
        case .objectId: 12
        case .bool: 1
        case .regex(let regex): regex.pattern.utf8.count + 1 + regex.options.utf8.count + 1
        case .dbPointer(let namespace, _): 4 + namespace.utf8.count + 1 + 12
        case .javascriptWithScope(let code, let scope): 4 + 4 + code.utf8.count + 1 + of(scope)
        case .int32: 4
        case .decimal128: 16
        }
    }
}
