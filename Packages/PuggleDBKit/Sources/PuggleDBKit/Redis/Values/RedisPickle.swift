import Foundation

/// Python pickles, protocols 0 to 5, read into trees without running anything.
///
/// The opcodes build values on a stack the way Python’s unpickler does, but a call (`REDUCE`, `NEWOBJ`, `INST`,
/// `OBJ`) is never made: it’s recorded as the global it names, its arguments and any state, and shown as
/// `{"@reduce": "module.name", "@args": […]}` (or `"@class"` for instances). A few calls whose meaning is plain data
/// are shown as that data: sets and frozensets, bytes and bytearrays, `datetime` dates and times (as ISO 8601
/// text), `Decimal` (as a number), and ordered, default and counting dictionaries (as objects).
enum RedisPickle {
    /// At most this many values come out of one pickle, so memo references that fan out can’t explode.
    static let nodeLimit = 1_000_000

    /// The value a pickle holds.
    static func decode(_ bytes: [UInt8]) throws(RedisFormatProblem) -> RedisJSONNode {
        guard !bytes.isEmpty else { throw RedisFormatProblem("it’s empty") }
        return try RedisFormatStack.decode { (limit) throws(RedisFormatProblem) in
            var machine = Machine(input: RedisFormatBytes(bytes))
            let value = try machine.run()
            var converter = Converter(limit: limit)
            return try converter.node(value, depth: 0)
        }
    }

    // MARK: Values

    /// What the stack holds.
    indirect enum Value {
        case none
        case bool(Bool)
        /// An integer as its decimal text.
        case int(String)
        case float(Double)
        case string(String)
        /// Python 2’s `str` (STRING, BINSTRING, SHORT_BINSTRING): bytes that are often text.
        case legacyString([UInt8])
        case bytes([UInt8])
        case tuple([Value])
        case list(Box)
        case dict(Box)
        case set(Box)
        case frozenset([Value])
        case global(module: String, name: String)
        case object(Box)
        case persistent(Value)
        case extensionCode(Int)
    }

    /// A mutable value shared through the memo: a list, dictionary, set or object.
    final class Box {
        enum Call { case reduce, instance }

        var items: [Value] = []
        var pairs: [(Value, Value)] = []
        var call = Call.reduce
        var callable = Value.none
        var arguments: [Value] = []
        var keywordArguments: Value?
        var state: Value?

        init(items: [Value] = [], pairs: [(Value, Value)] = []) {
            self.items = items
            self.pairs = pairs
        }
    }

    // MARK: Machine

    private struct Machine {
        var input: RedisFormatBytes
        var stack: [Value] = []
        var marks: [Int] = []
        var memo: [Int: Value] = [:]

        mutating func run() throws(RedisFormatProblem) -> Value {
            while true {
                let offset = input.index
                let opcode = try input.byte()
                switch opcode {
                case 0x80: // PROTO
                    let version = try input.byte()
                    guard version <= 5 else { throw RedisFormatProblem("it uses pickle protocol \(version), newer than 5") }
                case 0x95: // FRAME
                    _ = try input.take(8)
                case UInt8(ascii: "."): // STOP
                    guard let result = stack.popLast() else { throw RedisFormatProblem("it stops with nothing on the stack") }
                    return result
                case UInt8(ascii: "("): marks.append(stack.count)
                case UInt8(ascii: "0"): // POP
                    if stack.count == marks.last {
                        _ = try popMark()
                    } else {
                        _ = try pop()
                    }
                case UInt8(ascii: "1"): _ = try popMark()
                case UInt8(ascii: "2"): stack.append(try top())

                // Numbers
                case UInt8(ascii: "F"):
                    let text = String(decoding: try input.line(), as: UTF8.self)
                    guard let value = Double(text.trimmingCharacters(in: .whitespaces)) else { throw bad("FLOAT", offset) }
                    stack.append(.float(value))
                case UInt8(ascii: "I"):
                    let text = String(decoding: try input.line(), as: UTF8.self)
                    switch text {
                    case "00": stack.append(.bool(false))
                    case "01": stack.append(.bool(true))
                    default: stack.append(.int(try integer(text, opcode: "INT", offset)))
                    }
                case UInt8(ascii: "J"): stack.append(.int(String(Int32(truncatingIfNeeded: try input.littleEndian(4)))))
                case UInt8(ascii: "K"): stack.append(.int(String(try input.byte())))
                case UInt8(ascii: "M"): stack.append(.int(String(try input.littleEndian(2))))
                case UInt8(ascii: "L"):
                    var text = String(decoding: try input.line(), as: UTF8.self)
                    if text.hasSuffix("L") { text.removeLast() }
                    stack.append(.int(try integer(text, opcode: "LONG", offset)))
                case 0x8A: // LONG1
                    let count = Int(try input.byte())
                    stack.append(.int(RedisFormatBigInt.decimal(littleEndianTwosComplement: try input.take(count))))
                case 0x8B: // LONG4
                    let count = Int(Int32(truncatingIfNeeded: try input.littleEndian(4)))
                    guard count >= 0 else { throw bad("LONG4", offset) }
                    stack.append(.int(RedisFormatBigInt.decimal(littleEndianTwosComplement: try input.take(count))))
                case UInt8(ascii: "G"): stack.append(.float(Double(bitPattern: try input.bigEndian(8))))
                case UInt8(ascii: "N"): stack.append(.none)
                case 0x88: stack.append(.bool(true))
                case 0x89: stack.append(.bool(false))

                // Strings and bytes
                case UInt8(ascii: "S"):
                    guard let bytes = RedisPickle.pythonStringLiteral(try input.line()) else { throw bad("STRING", offset) }
                    stack.append(.legacyString(bytes))
                case UInt8(ascii: "T"): stack.append(.legacyString(Array(try input.take(try size(4, offset)))))
                case UInt8(ascii: "U"): stack.append(.legacyString(Array(try input.take(Int(try input.byte())))))
                case UInt8(ascii: "B"): stack.append(.bytes(Array(try input.take(try size(4, offset)))))
                case UInt8(ascii: "C"): stack.append(.bytes(Array(try input.take(Int(try input.byte())))))
                case 0x8E, 0x96: stack.append(.bytes(Array(try input.take(try size(8, offset)))))
                case UInt8(ascii: "V"): stack.append(.string(RedisPickle.rawUnicodeEscape(try input.line())))
                case UInt8(ascii: "X"): stack.append(.string(String(decoding: try input.take(try size(4, offset)), as: UTF8.self)))
                case 0x8C: stack.append(.string(String(decoding: try input.take(Int(try input.byte())), as: UTF8.self)))
                case 0x8D: stack.append(.string(String(decoding: try input.take(try size(8, offset)), as: UTF8.self)))

                // Containers
                case UInt8(ascii: "]"): stack.append(.list(Box()))
                case UInt8(ascii: "}"): stack.append(.dict(Box()))
                case UInt8(ascii: ")"): stack.append(.tuple([]))
                case 0x8F: stack.append(.set(Box()))
                case UInt8(ascii: "l"): stack.append(.list(Box(items: try popMark())))
                case UInt8(ascii: "t"): stack.append(.tuple(try popMark()))
                case UInt8(ascii: "d"):
                    let items = try popMark()
                    stack.append(.dict(Box(pairs: try pairs(items, offset))))
                case 0x91: stack.append(.frozenset(try popMark()))
                case 0x85, 0x86, 0x87:
                    let count = Int(opcode - 0x84)
                    guard stack.count >= count, stack.count - count >= (marks.last ?? 0) else { throw bad("TUPLE", offset) }
                    let items = Array(stack.suffix(count))
                    stack.removeLast(count)
                    stack.append(.tuple(items))
                // A method call takes its copy of the machine before its arguments run, so what they pop is taken first.
                case UInt8(ascii: "a"):
                    let item = try pop()
                    try append([item], offset)
                case UInt8(ascii: "e"):
                    let items = try popMark()
                    try append(items, offset)
                case UInt8(ascii: "s"):
                    let value = try pop()
                    let key = try pop()
                    try setItems([(key, value)], offset)
                case UInt8(ascii: "u"):
                    let items = try popMark()
                    try setItems(try pairs(items, offset), offset)
                case 0x90:
                    let items = try popMark()
                    try append(items, offset)

                // Globals, calls and state
                case UInt8(ascii: "c"):
                    let module = String(decoding: try input.line(), as: UTF8.self)
                    let name = String(decoding: try input.line(), as: UTF8.self)
                    stack.append(.global(module: module, name: name))
                case 0x93: // STACK_GLOBAL
                    let name = try pop()
                    let module = try pop()
                    guard case .string(let nameText) = name, case .string(let moduleText) = module else { throw bad("STACK_GLOBAL", offset) }
                    stack.append(.global(module: moduleText, name: nameText))
                case UInt8(ascii: "R"): // REDUCE
                    let arguments = try pop()
                    let callable = try pop()
                    stack.append(.object(call(.reduce, callable, arguments)))
                case 0x81: // NEWOBJ
                    let arguments = try pop()
                    let type = try pop()
                    stack.append(.object(call(.instance, type, arguments)))
                case 0x92: // NEWOBJ_EX
                    let keywords = try pop()
                    let arguments = try pop()
                    let type = try pop()
                    let box = call(.instance, type, arguments)
                    box.keywordArguments = keywords
                    stack.append(.object(box))
                case UInt8(ascii: "i"): // INST
                    let module = String(decoding: try input.line(), as: UTF8.self)
                    let name = String(decoding: try input.line(), as: UTF8.self)
                    let box = call(.instance, .global(module: module, name: name), .tuple([]))
                    box.arguments = try popMark()
                    stack.append(.object(box))
                case UInt8(ascii: "o"): // OBJ
                    var items = try popMark()
                    guard !items.isEmpty else { throw bad("OBJ", offset) }
                    let type = items.removeFirst()
                    let box = call(.instance, type, .tuple([]))
                    box.arguments = items
                    stack.append(.object(box))
                case UInt8(ascii: "b"): // BUILD
                    let state = try pop()
                    if case .object(let box) = try top() {
                        box.state = RedisPickle.merged(box.state, state)
                    }

                // Memo
                case UInt8(ascii: "p"): memo[try memoIndex(String(decoding: try input.line(), as: UTF8.self), offset)] = try top()
                case UInt8(ascii: "q"): memo[Int(try input.byte())] = try top()
                case UInt8(ascii: "r"): memo[Int(try input.littleEndian(4))] = try top()
                case 0x94: memo[memo.count] = try top()
                case UInt8(ascii: "g"):
                    let index = try memoIndex(String(decoding: try input.line(), as: UTF8.self), offset)
                    stack.append(try fetch(index, offset))
                case UInt8(ascii: "h"):
                    let index = Int(try input.byte())
                    stack.append(try fetch(index, offset))
                case UInt8(ascii: "j"):
                    let index = Int(try input.littleEndian(4))
                    stack.append(try fetch(index, offset))

                // Rarities
                case UInt8(ascii: "P"): stack.append(.persistent(.string(String(decoding: try input.line(), as: UTF8.self))))
                case UInt8(ascii: "Q"):
                    let id = try pop()
                    stack.append(.persistent(id))
                case 0x82: stack.append(.extensionCode(Int(try input.byte())))
                case 0x83: stack.append(.extensionCode(Int(try input.littleEndian(2))))
                case 0x84: stack.append(.extensionCode(Int(Int32(truncatingIfNeeded: try input.littleEndian(4)))))
                case 0x97, 0x98: throw RedisFormatProblem("it refers to out-of-band buffers, which aren’t stored in the value")
                default:
                    throw RedisFormatProblem("byte 0x\(RedisTextEscaping.hexPair(opcode)) at offset \(offset) isn’t a pickle opcode")
                }
            }
        }

        private func bad(_ opcode: String, _ offset: Int) -> RedisFormatProblem {
            RedisFormatProblem("its \(opcode) at offset \(offset) can’t be read")
        }

        private mutating func pop() throws(RedisFormatProblem) -> Value {
            guard let value = stack.popLast(), stack.count >= (marks.last ?? 0) else { throw RedisFormatProblem("it takes more from the stack than there is") }
            return value
        }

        private func top() throws(RedisFormatProblem) -> Value {
            guard let value = stack.last else { throw RedisFormatProblem("it uses the stack while it’s empty") }
            return value
        }

        private mutating func popMark() throws(RedisFormatProblem) -> [Value] {
            guard let mark = marks.popLast() else { throw RedisFormatProblem("a MARK is missing") }
            let items = Array(stack[mark...])
            stack.removeSubrange(mark...)
            return items
        }

        private mutating func size(_ width: Int, _ offset: Int) throws(RedisFormatProblem) -> Int {
            let value = try input.littleEndian(width)
            guard value <= UInt64(input.remaining) else { throw RedisFormatProblem("a string at offset \(offset) is longer than the bytes left") }
            return Int(value)
        }

        private func integer(_ text: String, opcode: String, _ offset: Int) throws(RedisFormatProblem) -> String {
            var digits = Substring(text.trimmingCharacters(in: .whitespaces))
            var sign = ""
            if let first = digits.first, first == "-" || first == "+" {
                sign = first == "-" ? "-" : ""
                digits = digits.dropFirst()
            }
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw bad(opcode, offset) }
            let trimmed = digits.drop { $0 == "0" }
            return trimmed.isEmpty ? "0" : sign + trimmed
        }

        private func memoIndex(_ text: String, _ offset: Int) throws(RedisFormatProblem) -> Int {
            guard let index = Int(text), index >= 0 else { throw bad("memo index", offset) }
            return index
        }

        private func fetch(_ index: Int, _ offset: Int) throws(RedisFormatProblem) -> Value {
            guard let value = memo[index] else { throw RedisFormatProblem("it fetches memo entry \(index) at offset \(offset), which was never stored") }
            return value
        }

        private func pairs(_ items: [Value], _ offset: Int) throws(RedisFormatProblem) -> [(Value, Value)] {
            guard items.count.isMultiple(of: 2) else { throw bad("dictionary", offset) }
            return stride(from: 0, to: items.count, by: 2).map { (items[$0], items[$0 + 1]) }
        }

        private func append(_ items: [Value], _ offset: Int) throws(RedisFormatProblem) {
            switch try top() {
            case .list(let box), .set(let box), .object(let box): box.items += items
            default: throw RedisFormatProblem("it appends at offset \(offset) to something that isn’t a list")
            }
        }

        private func setItems(_ pairs: [(Value, Value)], _ offset: Int) throws(RedisFormatProblem) {
            switch try top() {
            case .dict(let box), .object(let box): box.pairs += pairs
            default: throw RedisFormatProblem("it sets items at offset \(offset) on something that isn’t a dictionary")
            }
        }

        private func call(_ kind: Box.Call, _ callable: Value, _ arguments: Value) -> Box {
            let box = Box()
            box.call = kind
            box.callable = callable
            if case .tuple(let items) = arguments {
                box.arguments = items
            } else {
                box.arguments = [arguments]
            }
            return box
        }
    }

    /// State that BUILD sets on an object that already has some: dictionaries merge, anything else replaces.
    static func merged(_ old: Value?, _ new: Value) -> Value {
        if case .dict(let oldBox)? = old, case .dict(let newBox) = new {
            return .dict(Box(pairs: oldBox.pairs + newBox.pairs))
        }
        return new
    }

    // MARK: Text in pickles

    /// The bytes of a Python string literal as protocol 0 writes them (`'it\'s'`, `"a\x00b"`), or nil.
    static func pythonStringLiteral(_ line: ArraySlice<UInt8>) -> [UInt8]? {
        guard line.count >= 2, let quote = line.first, quote == UInt8(ascii: "'") || quote == UInt8(ascii: "\""), line.last == quote else { return nil }
        let body = Array(line.dropFirst().dropLast())
        var result: [UInt8] = []
        var index = 0
        while index < body.count {
            let byte = body[index]
            guard byte == UInt8(ascii: "\\"), index + 1 < body.count else {
                result.append(byte)
                index += 1
                continue
            }
            let escape = body[index + 1]
            index += 2
            switch escape {
            case UInt8(ascii: "n"): result.append(0x0A)
            case UInt8(ascii: "r"): result.append(0x0D)
            case UInt8(ascii: "t"): result.append(0x09)
            case UInt8(ascii: "a"): result.append(0x07)
            case UInt8(ascii: "b"): result.append(0x08)
            case UInt8(ascii: "f"): result.append(0x0C)
            case UInt8(ascii: "v"): result.append(0x0B)
            case UInt8(ascii: "\\"), UInt8(ascii: "'"), UInt8(ascii: "\""): result.append(escape)
            case UInt8(ascii: "\n"): break
            case UInt8(ascii: "x"):
                guard index + 1 < body.count, let high = RedisTextEscaping.hexValue(body[index]), let low = RedisTextEscaping.hexValue(body[index + 1]) else {
                    return nil
                }
                result.append(high << 4 | low)
                index += 2
            case UInt8(ascii: "0")...UInt8(ascii: "7"):
                var value = Int(escape - UInt8(ascii: "0"))
                var digits = 1
                while digits < 3, index < body.count, (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(body[index]) {
                    value = value * 8 + Int(body[index] - UInt8(ascii: "0"))
                    index += 1
                    digits += 1
                }
                result.append(UInt8(truncatingIfNeeded: value))
            default:
                result += [UInt8(ascii: "\\"), escape]
            }
        }
        return result
    }

    /// Text in Python’s raw-unicode-escape: `\uXXXX` and `\UXXXXXXXX` are characters, every other byte is Latin-1.
    static func rawUnicodeEscape(_ line: ArraySlice<UInt8>) -> String {
        let bytes = Array(line)
        var scalars = String.UnicodeScalarView()
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\\"), index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "u") || bytes[index + 1] == UInt8(ascii: "U") {
                let width = bytes[index + 1] == UInt8(ascii: "u") ? 4 : 8
                if index + 2 + width <= bytes.count {
                    let digits = bytes[(index + 2)..<(index + 2 + width)]
                    if digits.allSatisfy({ RedisTextEscaping.hexValue($0) != nil }) {
                        let value = digits.reduce(UInt32(0)) { $0 << 4 | UInt32(RedisTextEscaping.hexValue($1)!) }
                        scalars.append(Unicode.Scalar(value) ?? "\u{FFFD}")
                        index += 2 + width
                        continue
                    }
                }
            }
            scalars.append(Unicode.Scalar(byte))
            index += 1
        }
        return String(scalars)
    }

    // MARK: Trees

    private struct Converter {
        /// How deep this converter may go.
        let limit: Int
        var budget = RedisPickle.nodeLimit
        /// The mutable values being converted, to notice a value that contains itself.
        var path: Set<ObjectIdentifier> = []

        mutating func node(_ value: Value, depth: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            budget -= 1
            guard budget >= 0 else { throw RedisFormatProblem("it expands to more than \(RedisPickle.nodeLimit) values") }
            try RedisFormatProblem.check(depth: depth, limit: limit)
            switch value {
            case .none: return .null
            case .bool(let flag): return .bool(flag)
            case .int(let digits): return .number(digits)
            case .float(let number): return .float(number)
            case .string(let text): return .string(text)
            case .legacyString(let bytes), .bytes(let bytes): return .string(RedisFormatText.string(bytes))
            case .tuple(let items), .frozenset(let items): return .array(try items.map { (item) throws(RedisFormatProblem) in try node(item, depth: depth + 1) })
            case .list(let box), .set(let box):
                return try within(box, "list") { (converter) throws(RedisFormatProblem) in
                    .array(try box.items.map { (item) throws(RedisFormatProblem) in try converter.node(item, depth: depth + 1) })
                }
            case .dict(let box):
                return try within(box, "dict") { (converter) throws(RedisFormatProblem) in .object(try converter.members(box.pairs, depth: depth)) }
            case .global(let module, let name): return .string(module + "." + name)
            case .persistent(let id): return .object([RedisJSONNode.Member("@persistent", try node(id, depth: depth + 1))])
            case .extensionCode(let code): return .object([RedisJSONNode.Member("@extension", .integer(code))])
            case .object(let box):
                return try within(box, RedisPickle.name(box.callable)) { (converter) throws(RedisFormatProblem) in try converter.object(box, depth: depth) }
            }
        }

        /// Converts a mutable value, or shows `{"@recursive": kind}` when it’s already being converted further up.
        private mutating func within(_ box: Box, _ kind: String,
                                     _ body: (inout Converter) throws(RedisFormatProblem) -> RedisJSONNode) throws(RedisFormatProblem) -> RedisJSONNode {
            let id = ObjectIdentifier(box)
            guard !path.contains(id) else { return .object([RedisJSONNode.Member("@recursive", .string(kind))]) }
            path.insert(id)
            defer { path.remove(id) }
            return try body(&self)
        }

        mutating func members(_ pairs: [(Value, Value)], depth: Int) throws(RedisFormatProblem) -> [RedisJSONNode.Member] {
            var members: [RedisJSONNode.Member] = []
            members.reserveCapacity(pairs.count)
            for (key, value) in pairs {
                members.append(RedisJSONNode.Member(try keyText(key, depth: depth), try node(value, depth: depth + 1)))
            }
            return members
        }

        /// A dictionary key as a member name: text as it is, numbers as digits, `None`, `True` and `False` as Python
        /// writes them, anything else as compact JSON.
        private mutating func keyText(_ key: Value, depth: Int) throws(RedisFormatProblem) -> String {
            switch key {
            case .string(let text): return text
            case .int(let digits): return digits
            case .legacyString(let bytes), .bytes(let bytes): return RedisFormatText.string(bytes)
            case .float(let number): return RedisJSONNode.floatText(number)
            case .bool(let flag): return flag ? "True" : "False"
            case .none: return "None"
            default: return try node(key, depth: depth + 1).compactText
            }
        }

        // MARK: Objects

        private mutating func object(_ box: Box, depth: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            let name = RedisPickle.name(box.callable)
            let arguments = box.arguments
            switch (box.call, name) {
            case (.reduce, "builtins.set"), (.reduce, "__builtin__.set"), (.reduce, "builtins.frozenset"), (.reduce, "__builtin__.frozenset"):
                if box.state == nil, arguments.count <= 1 {
                    var elements: [RedisJSONNode] = []
                    if let first = arguments.first {
                        if let items = try iterable(first, depth: depth) {
                            elements = items
                        } else {
                            elements = [try node(first, depth: depth + 1)]
                        }
                    }
                    return .array(elements)
                }
            case (.reduce, "builtins.bytearray"), (.reduce, "__builtin__.bytearray"), (.reduce, "builtins.bytes"), (.reduce, "__builtin__.bytes"),
                 (.reduce, "_codecs.encode"):
                if arguments.isEmpty { return .string("") }
                if let bytes = RedisPickle.bytes(of: .object(box)) { return .string(RedisFormatText.string(bytes)) }
            case (.reduce, "datetime.datetime"), (.reduce, "datetime.date"), (.reduce, "datetime.time"):
                if let text = RedisPickle.dateText(name, arguments) { return .string(text) }
            case (.reduce, "decimal.Decimal"):
                if arguments.count == 1, case .string(let text) = arguments[0] {
                    let scanner = RedisJSONNodeScanner(bytes: Array(text.utf8), format: .pickle, allowsNonFinite: true)
                    if let tokens = try? scanner.tokens(), tokens.count == 1, tokens[0].kind == .number { return .number(text) }
                    return .string(text)
                }
            case (.reduce, "copyreg._reconstructor"), (.reduce, "copy_reg._reconstructor"):
                if arguments.count == 3 {
                    let instance = Box()
                    instance.call = .instance
                    instance.callable = arguments[0]
                    if case .none = arguments[2] {} else { instance.state = arguments[2] }
                    if let state = box.state { instance.state = RedisPickle.merged(instance.state, state) }
                    instance.items = box.items
                    instance.pairs = box.pairs
                    return try object(instance, depth: depth)
                }
            case (.reduce, "copyreg.__newobj__"), (.reduce, "copy_reg.__newobj__"):
                if let type = arguments.first {
                    let instance = Box()
                    instance.call = .instance
                    instance.callable = type
                    instance.arguments = Array(arguments.dropFirst())
                    instance.state = box.state
                    instance.items = box.items
                    instance.pairs = box.pairs
                    return try object(instance, depth: depth)
                }
            case (_, "collections.OrderedDict"), (_, "collections.defaultdict"), (_, "collections.Counter"):
                var members: [RedisJSONNode.Member] = []
                if name != "collections.defaultdict", let first = arguments.first {
                    if case .dict(let source) = first { members += try self.members(source.pairs, depth: depth) }
                    if case .list(let source) = first {
                        for item in source.items {
                            if case .tuple(let pair) = item, pair.count == 2 { members += try self.members([(pair[0], pair[1])], depth: depth) }
                            if case .list(let pair) = item, pair.items.count == 2 { members += try self.members([(pair.items[0], pair.items[1])], depth: depth) }
                        }
                    }
                }
                return .object(members + (try self.members(box.pairs, depth: depth)))
            default:
                break
            }
            var members = [RedisJSONNode.Member(box.call == .reduce ? "@reduce" : "@class", .string(name))]
            if !arguments.isEmpty {
                members.append(RedisJSONNode.Member("@args", .array(try arguments.map { (argument) throws(RedisFormatProblem) in try node(argument, depth: depth + 1) })))
            }
            if let keywords = box.keywordArguments {
                if case .dict(let source) = keywords, source.pairs.isEmpty {} else {
                    members.append(RedisJSONNode.Member("@kwargs", try node(keywords, depth: depth + 1)))
                }
            }
            if let state = box.state { members += try stateMembers(state, depth: depth) }
            if !box.items.isEmpty {
                members.append(RedisJSONNode.Member("@items", .array(try box.items.map { (item) throws(RedisFormatProblem) in try node(item, depth: depth + 1) })))
            }
            if !box.pairs.isEmpty { members.append(RedisJSONNode.Member("@dict", .object(try self.members(box.pairs, depth: depth)))) }
            return .object(members)
        }

        /// An object’s state as members: a dictionary’s entries (and the slots dictionary of a `(dict, slots)` pair),
        /// or `"@state"` for anything else.
        private mutating func stateMembers(_ state: Value, depth: Int) throws(RedisFormatProblem) -> [RedisJSONNode.Member] {
            switch state {
            case .dict(let box):
                return try members(box.pairs, depth: depth)
            case .tuple(let parts) where parts.count == 2:
                var result: [RedisJSONNode.Member] = []
                var isSlotState = true
                for part in parts {
                    switch part {
                    case .none: continue
                    case .dict(let box): result += try members(box.pairs, depth: depth)
                    default: isSlotState = false
                    }
                }
                if isSlotState { return result }
            default:
                break
            }
            return [RedisJSONNode.Member("@state", try node(state, depth: depth + 1))]
        }

        /// The elements of a list, tuple, set or frozenset.
        private mutating func iterable(_ value: Value, depth: Int) throws(RedisFormatProblem) -> [RedisJSONNode]? {
            switch value {
            case .list(let box), .set(let box): return try box.items.map { (item) throws(RedisFormatProblem) in try node(item, depth: depth + 1) }
            case .tuple(let items), .frozenset(let items): return try items.map { (item) throws(RedisFormatProblem) in try node(item, depth: depth + 1) }
            default: return nil
            }
        }
    }

    // MARK: Known calls

    /// A global’s dotted name (“datetime.datetime”), or a short description of another callable.
    static func name(_ callable: Value) -> String {
        switch callable {
        case .global(let module, let name): module + "." + name
        case .string(let text): text
        case .object(let box): name(box.callable) + "(…)"
        default: "callable"
        }
    }

    /// The bytes a value stands for: bytes, a Python 2 string, or bytes made from Latin-1 text (how protocols 0–2 write
    /// Python 3 bytes and bytearrays, through `_codecs.encode` or `bytearray(text, "latin-1")`).
    static func bytes(of value: Value) -> [UInt8]? {
        switch value {
        case .bytes(let bytes), .legacyString(let bytes):
            return bytes
        case .object(let box):
            guard box.call == .reduce else { return nil }
            let callName = name(box.callable)
            let arguments = box.arguments
            let isBytesCall = ["_codecs.encode", "builtins.bytearray", "__builtin__.bytearray", "builtins.bytes", "__builtin__.bytes"].contains(callName)
            guard isBytesCall else { return nil }
            if arguments.count == 1 { return bytes(of: arguments[0]) }
            if arguments.count == 2, case .string(let text) = arguments[0], case .string(let encoding) = arguments[1] {
                switch encoding.lowercased() {
                case "latin1", "latin-1", "iso-8859-1", "iso8859-1":
                    var result: [UInt8] = []
                    for scalar in text.unicodeScalars {
                        guard scalar.value < 256 else { return nil }
                        result.append(UInt8(scalar.value))
                    }
                    return result
                case "utf8", "utf-8": return Array(text.utf8)
                default: return nil
                }
            }
            return nil
        default:
            return nil
        }
    }

    /// The ISO 8601 text of a `datetime`, `date` or `time` from its pickled state (and its time zone, when that’s a
    /// `datetime.timezone` with a fixed offset), the way Python’s `isoformat` writes it; nil when the state isn’t one.
    static func dateText(_ name: String, _ arguments: [Value]) -> String? {
        guard let first = arguments.first, let state = bytes(of: first) else { return nil }
        var zone = ""
        if arguments.count == 2 {
            guard let offset = timezoneOffset(arguments[1]) else { return nil }
            zone = RedisFormatDates.offset(seconds: offset, utcAsZ: false)
        }
        func microseconds(_ at: Int) -> Int { Int(state[at]) << 16 | Int(state[at + 1]) << 8 | Int(state[at + 2]) }
        func clock(_ at: Int) -> String {
            let micro = microseconds(at + 3)
            return RedisFormatDates.clock(hour: Int(state[at] & 0x7F), minute: Int(state[at + 1]), second: Int(state[at + 2]), nanoseconds: 0)
                + (micro > 0 ? "." + String(format: "%06d", micro) : "")
        }
        switch name {
        case "datetime.datetime":
            guard state.count == 10 else { return nil }
            let year = Int64(state[0]) << 8 | Int64(state[1])
            return RedisFormatDates.date(year: year, month: Int(state[2] & 0x7F), day: Int(state[3])) + "T" + clock(4) + zone
        case "datetime.date":
            guard state.count == 4, arguments.count == 1 else { return nil }
            return RedisFormatDates.date(year: Int64(state[0]) << 8 | Int64(state[1]), month: Int(state[2]), day: Int(state[3]))
        case "datetime.time":
            guard state.count == 6 else { return nil }
            return clock(0) + zone
        default:
            return nil
        }
    }

    /// The offset in seconds of a pickled `datetime.timezone` (or `datetime.timezone.utc`).
    private static func timezoneOffset(_ value: Value) -> Int? {
        guard case .object(let box) = value, box.call == .reduce, name(box.callable) == "datetime.timezone",
              let delta = box.arguments.first, case .object(let deltaBox) = delta, name(deltaBox.callable) == "datetime.timedelta" else { return nil }
        let parts = deltaBox.arguments.map { part -> Int in
            if case .int(let digits) = part { return Int(digits) ?? 0 }
            return 0
        }
        let days = parts.count > 0 ? parts[0] : 0
        let seconds = parts.count > 1 ? parts[1] : 0
        return days * 86_400 + seconds
    }
}
