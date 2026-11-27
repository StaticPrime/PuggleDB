import Foundation
import JavaScriptCore

/// Wire trees, the shell's way of moving BSON values between Swift and JavaScript without either side guessing a type
/// (`ShellPrelude` describes them), written and read with JavaScriptCore's C API.
enum ShellWire {
    static let text = 0
    static let double = 1
    static let document = 3
    static let array = 4
    static let binary = 5
    static let undefined = 6
    static let objectId = 7
    static let date = 9
    static let regex = 11
    static let dbPointer = 12
    static let javascript = 13
    static let symbol = 14
    static let javascriptWithScope = 15
    static let int32 = 16
    static let timestamp = 17
    static let int64 = 18
    static let decimal128 = 19
    static let maxKey = 127
    static let minKey = 255

    /// A Decimal128's bits as 32 hex digits, high half first.
    static func hex(_ decimal: Decimal128) -> String {
        hex(decimal.high) + hex(decimal.low)
    }

    static func decimal(hex text: String) -> Decimal128? {
        guard text.utf8.count == 32, let high = UInt64(text.prefix(16), radix: 16), let low = UInt64(text.suffix(16), radix: 16) else {
            return nil
        }
        return Decimal128(high: high, low: low)
    }

    private static func hex(_ value: UInt64) -> String {
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }
}

/// A wire tree didn't hold what its tag says: the prelude and Swift disagree, which is a bug.
struct ShellWireError: Error, CustomStringConvertible {
    var description: String
}

/// Builds wire trees for BSON values. Each node is attached to its parent as soon as it's made and filled after, so
/// the garbage collector, which can run during any allocation, always finds it.
struct ShellWireWriter {
    let context: JSContextRef

    /// The value's wire tree, protected from the garbage collector until the caller unprotects it.
    func makeProtected(_ value: BSONValue) -> JSValueRef {
        let tree = make(value)
        JSValueProtect(context, tree)
        return tree
    }

    /// The value's wire tree. Strings, booleans and null are themselves; anything else is a new array.
    func make(_ value: BSONValue) -> JSValueRef {
        switch value {
        case .string(let text): return ShellJS.makeValue(text, in: context)
        case .bool(let flag): return JSValueMakeBoolean(context, flag)
        case .null: return JSValueMakeNull(context)
        default:
            let array: JSObjectRef = JSObjectMakeArray(context, 0, nil, nil)
            JSValueProtect(context, array)
            defer { JSValueUnprotect(context, array) }
            fill(array, with: value)
            return array
        }
    }

    /// `[4, …documents]`, the wire tree of an array of documents.
    func makeProtected(documents: [BSONDocument]) -> JSValueRef {
        let array: JSObjectRef = JSObjectMakeArray(context, 0, nil, nil)
        JSValueProtect(context, array)
        var filler = Filler(context: context, array: array)
        filler.push(number: Double(ShellWire.array))
        for document in documents { filler.push(child: .document(document), writer: self) }
        return array
    }

    fileprivate func fill(_ array: JSObjectRef, with value: BSONValue) {
        var filler = Filler(context: context, array: array)
        switch value {
        case .double(let number):
            filler.push(number: Double(ShellWire.double))
            filler.push(number: number)
        case .document(let document):
            filler.push(number: Double(ShellWire.document))
            for element in document {
                filler.push(string: element.key)
                filler.push(child: element.value, writer: self)
            }
        case .array(let elements):
            filler.push(number: Double(ShellWire.array))
            for element in elements { filler.push(child: element, writer: self) }
        case .binary(let binary):
            filler.push(number: Double(ShellWire.binary))
            filler.push(number: Double(binary.subtype))
            filler.push(string: binary.data.base64EncodedString())
        case .undefined:
            filler.push(number: Double(ShellWire.undefined))
        case .objectId(let id):
            filler.push(number: Double(ShellWire.objectId))
            filler.push(string: id.hex)
        case .date(let date):
            filler.push(number: Double(ShellWire.date))
            filler.push(string: String(date.millisecondsSinceEpoch))
        case .regex(let regex):
            filler.push(number: Double(ShellWire.regex))
            filler.push(string: regex.pattern)
            filler.push(string: regex.options)
        case .dbPointer(let namespace, let id):
            filler.push(number: Double(ShellWire.dbPointer))
            filler.push(string: namespace)
            filler.push(string: id.hex)
        case .javascript(let code):
            filler.push(number: Double(ShellWire.javascript))
            filler.push(string: code)
        case .symbol(let symbol):
            filler.push(number: Double(ShellWire.symbol))
            filler.push(string: symbol)
        case .javascriptWithScope(let code, let scope):
            filler.push(number: Double(ShellWire.javascriptWithScope))
            filler.push(string: code)
            filler.push(child: .document(scope), writer: self)
        case .int32(let number):
            filler.push(number: Double(ShellWire.int32))
            filler.push(number: Double(number))
        case .timestamp(let timestamp):
            filler.push(number: Double(ShellWire.timestamp))
            filler.push(number: Double(timestamp.seconds))
            filler.push(number: Double(timestamp.increment))
        case .int64(let number):
            filler.push(number: Double(ShellWire.int64))
            filler.push(string: String(number))
        case .decimal128(let decimal):
            filler.push(number: Double(ShellWire.decimal128))
            filler.push(string: ShellWire.hex(decimal))
        case .minKey:
            filler.push(number: Double(ShellWire.minKey))
        case .maxKey:
            filler.push(number: Double(ShellWire.maxKey))
        case .string, .bool, .null:
            break
        }
    }

    /// Appends to one array.
    private struct Filler {
        let context: JSContextRef
        let array: JSObjectRef
        var index: UInt32 = 0

        mutating func push(_ value: JSValueRef) {
            JSObjectSetPropertyAtIndex(context, array, index, value, nil)
            index += 1
        }

        mutating func push(number: Double) {
            push(JSValueMakeNumber(context, number))
        }

        mutating func push(string: String) {
            push(ShellJS.makeValue(string, in: context))
        }

        mutating func push(child: BSONValue, writer: ShellWireWriter) {
            switch child {
            case .string, .bool, .null:
                push(writer.make(child))
            default:
                let nested: JSObjectRef = JSObjectMakeArray(context, 0, nil, nil)
                push(nested)
                writer.fill(nested, with: child)
            }
        }
    }
}

/// A value as `print` shows it: BSON values, plus text for what BSON can't hold (a function, `undefined`).
indirect enum ShellDisplayValue {
    case leaf(BSONValue)
    case document([(key: String, value: ShellDisplayValue)])
    case array([ShellDisplayValue])
    case text(String)

    /// The BSON value, when there's no text anywhere in it.
    var bson: BSONValue? {
        switch self {
        case .leaf(let value):
            return value
        case .text:
            return nil
        case .document(let elements):
            var document = BSONDocument()
            for element in elements {
                guard let value = element.value.bson else { return nil }
                document.append(element.key, value)
            }
            return .document(document)
        case .array(let elements):
            var values: [BSONValue] = []
            values.reserveCapacity(elements.count)
            for element in elements {
                guard let value = element.bson else { return nil }
                values.append(value)
            }
            return .array(values)
        }
    }
}

/// Reads wire trees back into BSON values (or display values, where text is allowed).
final class ShellWireReader {
    let context: JSContextRef
    private let lengthName = ShellJS.makeString("length")

    init(context: JSContextRef) {
        self.context = context
    }

    deinit {
        JSStringRelease(lengthName)
    }

    func bson(_ value: JSValueRef) throws -> BSONValue {
        switch JSValueGetType(context, value) {
        case kJSTypeString: return .string(string(value))
        case kJSTypeBoolean: return .bool(JSValueToBoolean(context, value))
        case kJSTypeNull, kJSTypeUndefined: return .null
        case kJSTypeObject:
            guard let node = JSValueToObject(context, value, nil) else { throw ShellWireError(description: "a wire node isn't an object") }
            let count = length(of: node)
            switch try tag(of: node, count: count) {
            case ShellWire.document:
                var document = BSONDocument()
                var index = 1
                while index + 1 < count {
                    document.append(string(element(index, of: node)), try bson(element(index + 1, of: node)))
                    index += 2
                }
                return .document(document)
            case ShellWire.array:
                var values: [BSONValue] = []
                values.reserveCapacity(max(count - 1, 0))
                for index in 1..<max(count, 1) { values.append(try bson(element(index, of: node))) }
                return .array(values)
            case ShellWire.text:
                throw ShellWireError(description: "a display text node where BSON was needed")
            case let tag:
                return try leaf(tag, node: node, count: count)
            }
        default:
            throw ShellWireError(description: "a wire node of an unexpected type")
        }
    }

    func display(_ value: JSValueRef) throws -> ShellDisplayValue {
        guard JSValueGetType(context, value) == kJSTypeObject, let node = JSValueToObject(context, value, nil) else {
            return .leaf(try bson(value))
        }
        let count = length(of: node)
        switch try tag(of: node, count: count) {
        case ShellWire.text:
            return .text(string(element(1, of: node)))
        case ShellWire.document:
            var elements: [(key: String, value: ShellDisplayValue)] = []
            var index = 1
            while index + 1 < count {
                elements.append((string(element(index, of: node)), try display(element(index + 1, of: node))))
                index += 2
            }
            return .document(elements)
        case ShellWire.array:
            var values: [ShellDisplayValue] = []
            for index in 1..<max(count, 1) { values.append(try display(element(index, of: node))) }
            return .array(values)
        case let tag:
            return .leaf(try leaf(tag, node: node, count: count))
        }
    }

    // MARK: Leaves

    private func leaf(_ tag: Int, node: JSObjectRef, count: Int) throws -> BSONValue {
        func number(_ index: Int) throws -> Double {
            guard index < count, let value = ShellJS.number(element(index, of: node), in: context) else {
                throw ShellWireError(description: "a wire node is missing a number")
            }
            return value
        }
        func text(_ index: Int) throws -> String {
            guard index < count else { throw ShellWireError(description: "a wire node is missing text") }
            return string(element(index, of: node))
        }
        func failure(_ what: String) -> ShellWireError { ShellWireError(description: "a wire node holds an invalid \(what)") }

        switch tag {
        case ShellWire.double:
            return .double(try number(1))
        case ShellWire.int32:
            guard let value = Int32(exactly: try number(1)) else { throw failure("Int32") }
            return .int32(value)
        case ShellWire.int64:
            guard let value = Int64(try text(1)) else { throw failure("Int64") }
            return .int64(value)
        case ShellWire.binary:
            guard let subtype = UInt8(exactly: try number(1)), let data = Data(base64Encoded: try text(2)) else { throw failure("binary") }
            return .binary(BSONBinary(subtype: subtype, data: data))
        case ShellWire.undefined:
            return .undefined
        case ShellWire.objectId:
            guard let id = ObjectId(hex: try text(1)) else { throw failure("ObjectId") }
            return .objectId(id)
        case ShellWire.date:
            guard let milliseconds = Int64(try text(1)) else { throw failure("date") }
            return .date(BSONDate(millisecondsSinceEpoch: milliseconds))
        case ShellWire.regex:
            return .regex(BSONRegex(pattern: try text(1), options: try text(2)))
        case ShellWire.dbPointer:
            guard let id = ObjectId(hex: try text(2)) else { throw failure("DBPointer") }
            return .dbPointer(namespace: try text(1), id: id)
        case ShellWire.javascript:
            return .javascript(try text(1))
        case ShellWire.symbol:
            return .symbol(try text(1))
        case ShellWire.javascriptWithScope:
            guard count > 2, case .document(let scope) = try bson(element(2, of: node)) else { throw failure("Code scope") }
            return .javascriptWithScope(code: try text(1), scope: scope)
        case ShellWire.timestamp:
            guard let seconds = UInt32(exactly: try number(1)), let increment = UInt32(exactly: try number(2)) else { throw failure("Timestamp") }
            return .timestamp(BSONTimestamp(seconds: seconds, increment: increment))
        case ShellWire.decimal128:
            guard let decimal = ShellWire.decimal(hex: try text(1)) else { throw failure("Decimal128") }
            return .decimal128(decimal)
        case ShellWire.minKey:
            return .minKey
        case ShellWire.maxKey:
            return .maxKey
        default:
            throw ShellWireError(description: "a wire node has the unknown tag \(tag)")
        }
    }

    // MARK: Access

    private func tag(of node: JSObjectRef, count: Int) throws -> Int {
        guard count >= 1, let tag = ShellJS.number(element(0, of: node), in: context), let value = Int(exactly: tag) else {
            throw ShellWireError(description: "a wire node has no tag")
        }
        return value
    }

    private func length(of node: JSObjectRef) -> Int {
        let value = JSObjectGetProperty(context, node, lengthName, nil)
        return value.flatMap { ShellJS.number($0, in: context) }.flatMap { Int(exactly: $0) } ?? 0
    }

    private func element(_ index: Int, of node: JSObjectRef) -> JSValueRef {
        JSObjectGetPropertyAtIndex(context, node, UInt32(index), nil)
    }

    private func string(_ value: JSValueRef) -> String {
        ShellJS.string(value, in: context) ?? ""
    }
}
