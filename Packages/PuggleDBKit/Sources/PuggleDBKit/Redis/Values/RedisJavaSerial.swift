import Foundation

/// Java’s object serialization stream, read into trees without loading or running any class.
///
/// The stream’s grammar is read in full: objects with their class descriptions (proxies too), strings, arrays,
/// enum constants, class objects, block data, references, resets and exceptions. An object shows as
/// `{"@class": name, …fields}` with every serializable class’s fields from the topmost superclass down, and what a
/// class’s own `writeObject` wrote as `"@data"`. Common classes show as what they hold: boxed primitives, strings,
/// `BigInteger` and `BigDecimal` as numbers, `Date`, `Timestamp` and the `java.time` types as ISO 8601 text, `UUID`
/// as text, and the usual lists, sets and maps (and their unmodifiable, synchronized, singleton and empty forms) as
/// arrays and objects.
enum RedisJavaSerial {
    /// At most this many values come out of one stream, so shared references can’t explode.
    static let nodeLimit = 1_000_000

    /// The stream’s contents: its one object, or an array when it holds several.
    static func decode(_ bytes: [UInt8]) throws(RedisFormatProblem) -> RedisJSONNode {
        guard bytes.count >= 4, bytes[0] == 0xAC, bytes[1] == 0xED else {
            throw RedisFormatProblem("it doesn’t start with the Java serialization magic number (AC ED)")
        }
        let version = Int(bytes[2]) << 8 | Int(bytes[3])
        guard version == 5 else { throw RedisFormatProblem("it’s version \(version) of Java serialization, not 5") }
        return try RedisFormatStack.decode { (limit) throws(RedisFormatProblem) in
            var reader = Reader(input: RedisFormatBytes(bytes, from: 4), limit: limit)
            var contents: [Content] = []
            while !reader.input.isAtEnd { contents.append(try reader.content(depth: 0)) }
            guard !contents.isEmpty else { throw RedisFormatProblem("the stream is empty") }
            var converter = Converter(limit: limit)
            if contents.count == 1 { return try converter.node(contents[0], depth: 0) }
            var elements: [RedisJSONNode] = []
            for content in contents { elements.append(try converter.node(content, depth: 0)) }
            return .array(elements)
        }
    }

    // MARK: Model

    static let serializable: UInt8 = 0x02
    static let writeMethod: UInt8 = 0x01
    static let externalizable: UInt8 = 0x04
    static let blockDataMode: UInt8 = 0x08

    final class ClassDescription {
        var name: String
        var flags: UInt8 = 0
        var fields: [Field] = []
        var superclass: ClassDescription?

        init(name: String) { self.name = name }
    }

    struct Field {
        var type: UInt8
        var name: String
    }

    /// The data one class in an object’s hierarchy wrote: its fields, and its `writeObject` or external contents.
    struct ClassData {
        var className: String
        var values: [(name: String, value: Content)]
        var annotations: [Content]
    }

    final class JavaObject {
        let description: ClassDescription
        var classData: [ClassData] = []

        init(description: ClassDescription) { self.description = description }
    }

    final class JavaArray {
        let description: ClassDescription
        var elements: [Content] = []

        init(description: ClassDescription) { self.description = description }
    }

    indirect enum Content {
        case null
        case primitive(RedisJSONNode)
        case string(String)
        case object(JavaObject)
        case array(JavaArray)
        case enumConstant(String)
        case classReference(ClassDescription)
        case classDescription(ClassDescription)
        case bytes([UInt8])
        case blockData([UInt8])
        case exception(Content)
    }

    // MARK: Reading

    private struct Reader {
        var input: RedisFormatBytes
        /// How deep this reader may go.
        let limit: Int
        var handles: [Content] = []

        mutating func content(depth: Int) throws(RedisFormatProblem) -> Content {
            try RedisFormatProblem.check(depth: depth, limit: limit)
            let offset = input.index
            let tag = try input.byte()
            switch tag {
            case 0x70: return .null
            case 0x71: return try reference(at: offset)
            case 0x72, 0x7D: return .classDescription(try newClassDescription(tag, depth: depth))
            case 0x73: return try object(depth: depth)
            case 0x74, 0x7C:
                let text = try utf(width: tag == 0x74 ? 2 : 8)
                handles.append(.string(text))
                return .string(text)
            case 0x75: return try array(depth: depth)
            case 0x76:
                guard let description = try classDescription(depth: depth) else { throw RedisFormatProblem("a class object at offset \(offset) has no class") }
                handles.append(.classReference(description))
                return .classReference(description)
            case 0x7E:
                guard try classDescription(depth: depth) != nil else { throw RedisFormatProblem("an enum constant at offset \(offset) has no class") }
                let handle = handles.count
                handles.append(.null)
                guard case .string(let name) = try content(depth: depth + 1) else {
                    throw RedisFormatProblem("an enum constant at offset \(offset) has no name")
                }
                handles[handle] = .enumConstant(name)
                return .enumConstant(name)
            case 0x77: return .blockData(Array(try input.take(Int(try input.byte()))))
            case 0x7A:
                let size = Int(Int32(truncatingIfNeeded: try input.bigEndian(4)))
                guard size >= 0 else { throw RedisFormatProblem("block data at offset \(offset) has a negative size") }
                return .blockData(Array(try input.take(size)))
            case 0x79:
                handles.removeAll()
                guard !input.isAtEnd else { return .null }
                return try content(depth: depth)
            case 0x7B:
                handles.removeAll()
                let thrown = try content(depth: depth + 1)
                handles.removeAll()
                return .exception(thrown)
            case 0x78: throw RedisFormatProblem("block data ends at offset \(offset) where none started")
            default:
                throw RedisFormatProblem("byte 0x\(RedisTextEscaping.hexPair(tag)) at offset \(offset) isn’t part of a Java serialization stream")
            }
        }

        /// The object a reference’s handle (just read past its tag) points to.
        private mutating func reference(at offset: Int) throws(RedisFormatProblem) -> Content {
            let handle = Int(try input.bigEndian(4)) - 0x7E_0000
            guard handles.indices.contains(handle) else { throw RedisFormatProblem("a reference at offset \(offset) points to nothing") }
            return handles[handle]
        }

        /// A class description where one belongs: a new one, a reference to one, or null.
        private mutating func classDescription(depth: Int) throws(RedisFormatProblem) -> ClassDescription? {
            let offset = input.index
            let tag = try input.byte()
            switch tag {
            case 0x70: return nil
            case 0x71:
                let handle = Int(try input.bigEndian(4)) - 0x7E_0000
                guard handles.indices.contains(handle), case .classDescription(let description) = handles[handle] else {
                    throw RedisFormatProblem("a class reference at offset \(offset) doesn’t point to a class")
                }
                return description
            case 0x72, 0x7D: return try newClassDescription(tag, depth: depth)
            default: throw RedisFormatProblem("a class description should come at offset \(offset)")
            }
        }

        private mutating func newClassDescription(_ tag: UInt8, depth: Int) throws(RedisFormatProblem) -> ClassDescription {
            try RedisFormatProblem.check(depth: depth, limit: limit)
            if tag == 0x7D {
                let description = ClassDescription(name: "proxy")
                handles.append(.classDescription(description))
                let count = Int(Int32(truncatingIfNeeded: try input.bigEndian(4)))
                guard count >= 0, count <= input.remaining else { throw RedisFormatProblem("a proxy class has a bad interface count") }
                var interfaces: [String] = []
                for _ in 0..<count { interfaces.append(try utf(width: 2)) }
                description.name = "proxy(" + interfaces.joined(separator: ", ") + ")"
                _ = try annotations(depth: depth)
                description.superclass = try classDescription(depth: depth + 1)
                return description
            }
            let description = ClassDescription(name: try utf(width: 2))
            _ = try input.take(8) // serialVersionUID
            handles.append(.classDescription(description))
            description.flags = try input.byte()
            let count = Int(Int16(truncatingIfNeeded: try input.bigEndian(2)))
            guard count >= 0, count <= input.remaining else { throw RedisFormatProblem("class \(description.name) has a bad field count") }
            for _ in 0..<count {
                let type = try input.byte()
                let name = try utf(width: 2)
                if type == UInt8(ascii: "L") || type == UInt8(ascii: "[") {
                    guard case .string = try content(depth: depth + 1) else {
                        throw RedisFormatProblem("field \(name) of class \(description.name) has no type name")
                    }
                }
                description.fields.append(Field(type: type, name: name))
            }
            _ = try annotations(depth: depth)
            description.superclass = try classDescription(depth: depth + 1)
            return description
        }

        /// Contents up to TC_ENDBLOCKDATA.
        private mutating func annotations(depth: Int) throws(RedisFormatProblem) -> [Content] {
            var items: [Content] = []
            while true {
                if try input.peek() == 0x78 {
                    input.index += 1
                    return items
                }
                items.append(try content(depth: depth + 1))
            }
        }

        private mutating func object(depth: Int) throws(RedisFormatProblem) -> Content {
            let offset = input.index
            guard let description = try classDescription(depth: depth) else { throw RedisFormatProblem("an object at offset \(offset) has no class") }
            let object = JavaObject(description: description)
            handles.append(.object(object))
            var chain: [ClassDescription] = []
            var next: ClassDescription? = description
            while let current = next {
                chain.append(current)
                guard chain.count <= RedisJSONNode.maxDepth else { throw RedisFormatProblem("class \(description.name) has too many superclasses") }
                next = current.superclass
            }
            for level in chain.reversed() {
                if level.flags & RedisJavaSerial.serializable != 0 {
                    var values: [(name: String, value: Content)] = []
                    for field in level.fields { values.append((field.name, try value(field, depth: depth))) }
                    let annotations = level.flags & RedisJavaSerial.writeMethod != 0 ? try self.annotations(depth: depth) : []
                    object.classData.append(ClassData(className: level.name, values: values, annotations: annotations))
                } else if level.flags & RedisJavaSerial.externalizable != 0 {
                    guard level.flags & RedisJavaSerial.blockDataMode != 0 else {
                        throw RedisFormatProblem("class \(level.name) was written with the old protocol for externalizable objects, which can’t be read without the class")
                    }
                    object.classData.append(ClassData(className: level.name, values: [], annotations: try annotations(depth: depth)))
                }
            }
            return .object(object)
        }

        private mutating func value(_ field: Field, depth: Int) throws(RedisFormatProblem) -> Content {
            switch field.type {
            case UInt8(ascii: "L"), UInt8(ascii: "["): try content(depth: depth + 1)
            default: .primitive(try primitive(field.type))
            }
        }

        private mutating func primitive(_ type: UInt8) throws(RedisFormatProblem) -> RedisJSONNode {
            switch type {
            case UInt8(ascii: "B"): .integer(Int8(bitPattern: try input.byte()))
            case UInt8(ascii: "C"): .string(String(decoding: [UInt16(try input.bigEndian(2))], as: UTF16.self))
            case UInt8(ascii: "D"): .float(Double(bitPattern: try input.bigEndian(8)))
            case UInt8(ascii: "F"): .float(Float(bitPattern: UInt32(try input.bigEndian(4))))
            case UInt8(ascii: "I"): .integer(Int32(truncatingIfNeeded: try input.bigEndian(4)))
            case UInt8(ascii: "J"): .integer(Int64(bitPattern: try input.bigEndian(8)))
            case UInt8(ascii: "S"): .integer(Int16(truncatingIfNeeded: try input.bigEndian(2)))
            case UInt8(ascii: "Z"): .bool(try input.byte() != 0)
            default: throw RedisFormatProblem("type code 0x\(RedisTextEscaping.hexPair(type)) doesn’t exist in Java serialization")
            }
        }

        private mutating func array(depth: Int) throws(RedisFormatProblem) -> Content {
            let offset = input.index
            guard let description = try classDescription(depth: depth) else { throw RedisFormatProblem("an array at offset \(offset) has no class") }
            let array = JavaArray(description: description)
            let handle = handles.count
            handles.append(.array(array))
            let count = Int(Int32(truncatingIfNeeded: try input.bigEndian(4)))
            guard count >= 0, count <= input.remaining else { throw RedisFormatProblem("an array at offset \(offset) has a bad length") }
            let elementType = description.name.utf8.dropFirst().first ?? UInt8(ascii: "L")
            switch elementType {
            case UInt8(ascii: "B"):
                let bytes = Content.bytes(Array(try input.take(count)))
                handles[handle] = bytes
                return bytes
            case UInt8(ascii: "C"):
                var units: [UInt16] = []
                for _ in 0..<count { units.append(UInt16(try input.bigEndian(2))) }
                let text = Content.string(String(decoding: units, as: UTF16.self))
                handles[handle] = text
                return text
            case UInt8(ascii: "L"), UInt8(ascii: "["):
                for _ in 0..<count { array.elements.append(try content(depth: depth + 1)) }
            default:
                for _ in 0..<count { array.elements.append(.primitive(try primitive(elementType))) }
            }
            return .array(array)
        }

        /// Modified UTF-8 with a 2-byte or 8-byte length: NUL as C0 80, characters beyond U+FFFF as surrogate pairs.
        mutating func utf(width: Int) throws(RedisFormatProblem) -> String {
            let length = try input.bigEndian(width)
            guard length <= UInt64(input.remaining) else { throw RedisFormatProblem("a string is longer than the bytes left") }
            return RedisJavaSerial.modifiedUTF8(Array(try input.take(Int(length))))
        }
    }

    /// Text in Java’s modified UTF-8; a malformed sequence reads as U+FFFD.
    static func modifiedUTF8(_ bytes: [UInt8]) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count)
        var index = 0
        func continuation(_ at: Int) -> UInt16? {
            at < bytes.count && bytes[at] & 0xC0 == 0x80 ? UInt16(bytes[at] & 0x3F) : nil
        }
        while index < bytes.count {
            let byte = bytes[index]
            if byte < 0x80 {
                units.append(UInt16(byte))
                index += 1
            } else if byte & 0xE0 == 0xC0, let low = continuation(index + 1) {
                units.append(UInt16(byte & 0x1F) << 6 | low)
                index += 2
            } else if byte & 0xF0 == 0xE0, let middle = continuation(index + 1), let low = continuation(index + 2) {
                units.append(UInt16(byte & 0x0F) << 12 | middle << 6 | low)
                index += 3
            } else {
                units.append(0xFFFD)
                index += 1
            }
        }
        return String(decoding: units, as: UTF16.self)
    }

    // MARK: Trees

    private struct Converter {
        /// How deep this converter may go.
        let limit: Int
        var budget = RedisJavaSerial.nodeLimit
        var path: Set<ObjectIdentifier> = []

        mutating func node(_ content: Content, depth: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            budget -= 1
            guard budget >= 0 else { throw RedisFormatProblem("it expands to more than \(RedisJavaSerial.nodeLimit) values") }
            try RedisFormatProblem.check(depth: depth, limit: limit)
            switch content {
            case .null: return .null
            case .primitive(let node): return node
            case .string(let text): return .string(text)
            case .bytes(let bytes): return .string(RedisFormatText.string(bytes))
            case .enumConstant(let name): return .string(name)
            case .classReference(let description): return .string(description.name)
            case .classDescription(let description): return .object([RedisJSONNode.Member("@classDescription", .string(description.name))])
            case .blockData(let bytes): return .object([RedisJSONNode.Member("@data", .string(RedisTextEscaping.hex(Data(bytes))))])
            case .exception(let thrown): return .object([RedisJSONNode.Member("@exception", try node(thrown, depth: depth + 1))])
            case .array(let array):
                return try within(ObjectIdentifier(array), array.description.name) { (converter) throws(RedisFormatProblem) in
                    var elements: [RedisJSONNode] = []
                    elements.reserveCapacity(array.elements.count)
                    for element in array.elements { elements.append(try converter.node(element, depth: depth + 1)) }
                    return .array(elements)
                }
            case .object(let object):
                return try within(ObjectIdentifier(object), object.description.name) { (converter) throws(RedisFormatProblem) in
                    if let known = try converter.known(object, depth: depth) { return known }
                    return try converter.generic(object, depth: depth)
                }
            }
        }

        private mutating func within(_ id: ObjectIdentifier, _ name: String,
                                     _ body: (inout Converter) throws(RedisFormatProblem) -> RedisJSONNode) throws(RedisFormatProblem) -> RedisJSONNode {
            guard !path.contains(id) else { return .object([RedisJSONNode.Member("@recursive", .string(name))]) }
            path.insert(id)
            defer { path.remove(id) }
            return try body(&self)
        }

        private mutating func generic(_ object: JavaObject, depth: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            var members = [RedisJSONNode.Member("@class", .string(object.description.name))]
            for level in object.classData {
                for (name, value) in level.values { members.append(RedisJSONNode.Member(name, try node(value, depth: depth + 1))) }
                if !level.annotations.isEmpty {
                    var items: [RedisJSONNode] = []
                    for annotation in level.annotations {
                        if case .blockData(let bytes) = annotation {
                            items.append(.string(RedisTextEscaping.hex(Data(bytes))))
                        } else {
                            items.append(try node(annotation, depth: depth + 1))
                        }
                    }
                    members.append(RedisJSONNode.Member("@data", .array(items)))
                }
            }
            return .object(members)
        }

        // MARK: Known classes

        private static let listClasses: Set<String> = [
            "java.util.ArrayList", "java.util.LinkedList", "java.util.ArrayDeque", "java.util.PriorityQueue", "java.util.HashSet",
            "java.util.concurrent.CopyOnWriteArrayList", "java.util.concurrent.PriorityBlockingQueue", "java.util.concurrent.ArrayBlockingQueue",
            "java.util.concurrent.LinkedBlockingQueue", "java.util.concurrent.LinkedBlockingDeque",
        ]
        private static let nullTerminatedListClasses: Set<String> = [
            "java.util.concurrent.ConcurrentLinkedQueue", "java.util.concurrent.ConcurrentLinkedDeque", "java.util.concurrent.ConcurrentSkipListSet",
        ]
        private static let mapClasses: Set<String> = [
            "java.util.HashMap", "java.util.Hashtable", "java.util.TreeMap", "java.util.IdentityHashMap", "java.util.EnumMap",
        ]

        private mutating func known(_ object: JavaObject, depth: Int) throws(RedisFormatProblem) -> RedisJSONNode? {
            let name = object.description.name
            func level(_ className: String) -> ClassData? { object.classData.first { $0.className == className } }
            func field(_ fieldName: String, _ className: String? = nil) -> Content? {
                let levels = className.map { name in object.classData.filter { $0.className == name } } ?? object.classData
                for level in levels.reversed() { if let value = level.values.first(where: { $0.name == fieldName })?.value { return value } }
                return nil
            }
            func blockBytes(_ data: ClassData?) -> [UInt8] {
                (data?.annotations ?? []).reduce(into: []) { result, item in if case .blockData(let bytes) = item { result += bytes } }
            }

            switch name {
            case "java.lang.Integer", "java.lang.Long", "java.lang.Short", "java.lang.Byte", "java.lang.Double", "java.lang.Float", "java.lang.Boolean",
                 "java.lang.Character":
                if let value = field("value", name) { return try node(value, depth: depth + 1) }
            case "java.math.BigInteger":
                if case .primitive(.number(let signum))? = field("signum"), case .bytes(let magnitude)? = field("magnitude") {
                    let digits = RedisFormatBigInt.decimal(bigEndianMagnitude: magnitude)
                    return .number(signum == "0" || digits == "0" ? "0" : (signum.hasPrefix("-") ? "-" : "") + digits)
                }
            case "java.math.BigDecimal":
                if let integer = field("intVal"), case .number(let digits) = try node(integer, depth: depth + 1),
                   case .primitive(.number(let scaleText))? = field("scale"), let scale = Int(scaleText) {
                    return .number(RedisFormatBigInt.scaled(digits, scale: scale))
                }
            case "java.util.Date", "java.sql.Date", "java.sql.Time", "java.sql.Timestamp":
                let bytes = blockBytes(level("java.util.Date"))
                if bytes.count >= 8 {
                    let milliseconds = Int64(bitPattern: bytes.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
                    var (seconds, remainder) = RedisFormatDates.floorDivide(milliseconds, 1000)
                    var nanoseconds = Int(remainder) * 1_000_000
                    if name == "java.sql.Timestamp", case .primitive(.number(let nanosText))? = field("nanos"), let nanos = Int(nanosText),
                       (0..<1_000_000_000).contains(nanos) {
                        nanoseconds = nanos
                        remainder = 0
                        seconds = RedisFormatDates.floorDivide(milliseconds, 1000).0
                    }
                    return .string(RedisFormatDates.iso8601(seconds: seconds, nanoseconds: nanoseconds))
                }
            case "java.util.UUID":
                if case .primitive(.number(let high))? = field("mostSigBits"), case .primitive(.number(let low))? = field("leastSigBits"),
                   let most = Int64(high), let least = Int64(low) {
                    return .string(RedisJavaSerial.uuid(UInt64(bitPattern: most), UInt64(bitPattern: least)))
                }
            case "java.time.Ser":
                if let text = RedisJavaSerial.javaTime(blockBytes(level("java.time.Ser"))) { return .string(text) }
            case "java.util.Collections$EmptyList", "java.util.Collections$EmptySet":
                return .array([])
            case "java.util.Collections$EmptyMap":
                return .object([])
            case "java.util.Collections$SingletonList", "java.util.Collections$SingletonSet":
                if let element = field("element") { return .array([try node(element, depth: depth + 1)]) }
            case "java.util.Collections$SingletonMap":
                if let key = field("k"), let value = field("v") {
                    return .object([RedisJSONNode.Member(RedisMsgPack.keyText(try node(key, depth: depth + 1)), try node(value, depth: depth + 1))])
                }
            case "java.util.Arrays$ArrayList":
                if let array = field("a") { return try node(array, depth: depth + 1) }
            case "java.util.concurrent.CopyOnWriteArraySet":
                if let list = field("al") { return try node(list, depth: depth + 1) }
            case "java.util.EnumSet$SerializationProxy":
                if let elements = field("elements") { return try node(elements, depth: depth + 1) }
            case "java.util.CollSer", "java.util.ImmutableCollections$SerialProxy":
                if let data = object.classData.last {
                    let items = data.annotations.filter { if case .blockData = $0 { false } else { true } }
                    if case .primitive(.number(let tag))? = field("tag"), let kind = Int(tag), kind & 0xFF == 3 {
                        return try pairs(items, depth: depth)
                    }
                    return .array(try nodes(items, depth: depth))
                }
            default:
                break
            }
            if name.hasPrefix("java.util.Collections$Unmodifiable") || name.hasPrefix("java.util.Collections$Synchronized")
                || name.hasPrefix("java.util.Collections$Checked") {
                if let wrapped = field("m") ?? field("c") { return try node(wrapped, depth: depth + 1) }
            }
            for data in object.classData.reversed() {
                if Self.listClasses.contains(data.className) {
                    return .array(try nodes(data.annotations.filter { if case .blockData = $0 { false } else { true } }, depth: depth))
                }
                if data.className == "java.util.TreeSet" {
                    let afterSize = data.annotations.drop { if case .blockData = $0 { false } else { true } }.dropFirst()
                    return .array(try nodes(Array(afterSize), depth: depth))
                }
                if Self.nullTerminatedListClasses.contains(data.className) {
                    var items = data.annotations.filter { if case .blockData = $0 { false } else { true } }
                    if case .null? = items.last { items.removeLast() }
                    return .array(try nodes(items, depth: depth))
                }
                if data.className == "java.util.Vector", case .array(let array)? = field("elementData"),
                   case .primitive(.number(let countText))? = field("elementCount"), let count = Int(countText) {
                    return .array(try nodes(Array(array.elements.prefix(max(0, count))), depth: depth))
                }
                if Self.mapClasses.contains(data.className) {
                    return try pairs(data.annotations.filter { if case .blockData = $0 { false } else { true } }, depth: depth)
                }
                if data.className == "java.util.concurrent.ConcurrentHashMap" || data.className == "java.util.concurrent.ConcurrentSkipListMap" {
                    var items = data.annotations.filter { if case .blockData = $0 { false } else { true } }
                    while case .null? = items.last { items.removeLast() }
                    if items.count % 2 == 1 { items.append(.null) }
                    return try pairs(items, depth: depth)
                }
            }
            return nil
        }

        private mutating func nodes(_ items: [Content], depth: Int) throws(RedisFormatProblem) -> [RedisJSONNode] {
            var result: [RedisJSONNode] = []
            result.reserveCapacity(items.count)
            for item in items { result.append(try node(item, depth: depth + 1)) }
            return result
        }

        /// Keys and values one after another, as an object whose member names are the keys’ text.
        private mutating func pairs(_ items: [Content], depth: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            var members: [RedisJSONNode.Member] = []
            var index = 0
            while index + 1 < items.count {
                let key = try node(items[index], depth: depth + 1)
                members.append(RedisJSONNode.Member(RedisMsgPack.keyText(key), try node(items[index + 1], depth: depth + 1)))
                index += 2
            }
            return .object(members)
        }
    }

    // MARK: Known values

    /// A UUID’s text: 8-4-4-4-12 lowercase hex digits.
    static func uuid(_ most: UInt64, _ least: UInt64) -> String {
        var bytes: [UInt8] = []
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: most >> UInt64(shift))) }
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: least >> UInt64(shift))) }
        let hex = RedisTextEscaping.hex(Data(bytes))
        let parts = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
            String(hex[hex.index(hex.startIndex, offsetBy: range.lowerBound)..<hex.index(hex.startIndex, offsetBy: range.upperBound)])
        }
        return parts.joined(separator: "-")
    }

    /// The text of a `java.time` value from the external form `java.time.Ser` writes (a type byte, then the value), the
    /// way its `toString` writes it; nil for a type that isn’t known or bytes that don’t fit.
    static func javaTime(_ bytes: [UInt8]) -> String? {
        var reader = RedisFormatBytes(bytes)
        func int(_ width: Int) throws(RedisFormatProblem) -> Int64 {
            let value = try reader.bigEndian(width)
            let shift = UInt64(64 - width * 8)
            return Int64(bitPattern: value << shift) >> Int64(shift)
        }
        func date() throws(RedisFormatProblem) -> String {
            let year = try int(4)
            let month = Int(try int(1))
            let day = Int(try int(1))
            return RedisFormatDates.date(year: year, month: month, day: day)
        }
        func time() throws(RedisFormatProblem) -> String {
            var hour = Int(try int(1))
            var minute = 0
            var second = 0
            var nano = 0
            if hour < 0 {
                hour = ~hour
            } else {
                minute = Int(try int(1))
                if minute < 0 {
                    minute = ~minute
                } else {
                    second = Int(try int(1))
                    if second < 0 {
                        second = ~second
                    } else {
                        nano = Int(try int(4))
                    }
                }
            }
            let base = RedisFormatDates.two(hour) + ":" + RedisFormatDates.two(minute)
            if second == 0, nano == 0 { return base }
            return base + ":" + RedisFormatDates.two(second) + RedisFormatDates.fraction(nano)
        }
        func offset() throws(RedisFormatProblem) -> String {
            let code = Int(try int(1))
            let seconds = code == 127 ? Int(try int(4)) : code * 900
            return RedisFormatDates.offset(seconds: seconds, utcAsZ: true)
        }
        func zone() throws(RedisFormatProblem) -> (String, isOffset: Bool) {
            let type = try int(1)
            if type == 8 { return (try offset(), true) }
            guard type == 7 else { throw RedisFormatProblem("unknown zone") }
            let length = Int(try reader.bigEndian(2))
            return (modifiedUTF8(Array(try reader.take(length))), false)
        }
        do throws(RedisFormatProblem) {
            let type = try int(1)
            let text: String
            switch type {
            case 1: text = duration(seconds: try int(8), nanos: Int(try int(4)))
            case 2:
                let seconds = try int(8)
                text = RedisFormatDates.iso8601(seconds: seconds, nanoseconds: Int(try int(4)))
            case 3: text = try date()
            case 4: text = try time()
            case 5: text = try date() + "T" + (try time())
            case 6:
                let dateTime = try date() + "T" + (try time())
                let offsetText = try offset()
                let (zoneText, isOffset) = try zone()
                text = dateTime + offsetText + (isOffset ? "" : "[" + zoneText + "]")
            case 7:
                let length = Int(try reader.bigEndian(2))
                text = modifiedUTF8(Array(try reader.take(length)))
            case 8: text = try offset()
            case 9: text = try time() + (try offset())
            case 10: text = try date() + "T" + (try time()) + (try offset())
            case 11: text = String(try int(4))
            case 12:
                let year = try int(4)
                let month = Int(try int(1))
                text = String(RedisFormatDates.date(year: year, month: month, day: 1).dropLast(3))
            case 13:
                let month = Int(try int(1))
                text = "--" + RedisFormatDates.two(month) + "-" + RedisFormatDates.two(Int(try int(1)))
            case 14:
                let years = try int(4)
                let months = try int(4)
                let days = try int(4)
                if years == 0, months == 0, days == 0 {
                    text = "P0D"
                } else {
                    text = "P" + (years != 0 ? "\(years)Y" : "") + (months != 0 ? "\(months)M" : "") + (days != 0 ? "\(days)D" : "")
                }
            default: return nil
            }
            return reader.isAtEnd ? text : nil
        } catch {
            return nil
        }
    }

    /// A duration as `java.time.Duration` writes it: “PT8H6M12.345S”, “PT0S”, “PT-0.5S”.
    static func duration(seconds: Int64, nanos: Int) -> String {
        if seconds == 0, nanos == 0 { return "PT0S" }
        var total = seconds
        if seconds < 0, nanos > 0 { total += 1 }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        var text = "PT"
        if hours != 0 { text += "\(hours)H" }
        if minutes != 0 { text += "\(minutes)M" }
        if secs == 0, nanos == 0, text.count > 2 { return text }
        if seconds < 0, nanos > 0 {
            text += secs == 0 ? "-0" : String(secs)
        } else {
            text += String(secs)
        }
        if nanos > 0 {
            var fraction = String(seconds < 0 ? 2_000_000_000 - nanos : nanos + 1_000_000_000).dropFirst()
            while fraction.hasSuffix("0") { fraction = fraction.dropLast() }
            text += "." + fraction
        }
        return text + "S"
    }
}
