import Foundation

/// One CBOR data item (RFC 8949), as DAX's protocol sends them: DAX requests and responses are a stream of CBOR items
/// with no length prefix or delimiter between messages, so a reader parses item by item.
indirect enum DAXCBORItem: Hashable, Sendable {
    /// A whole number from 0 up (major type 0).
    case unsigned(UInt64)
    /// A negative whole number, −1 − n (major type 1).
    case negative(UInt64)
    /// A byte string (major type 2); DAX puts more CBOR inside some of them.
    case bytes([UInt8])
    /// A UTF-8 text string (major type 3).
    case text(String)
    /// An array (major type 4).
    case array([DAXCBORItem])
    /// A map, its entries in the order sent (major type 5).
    case map([DAXCBORPair])
    /// A tagged item (major type 6): bignums (2, 3), decimal fractions (4) and DAX's own set and list-index tags.
    case tag(UInt64, DAXCBORItem)
    case bool(Bool)
    case null
    case undefined
    /// A floating-point number, sent as half, single or double precision.
    case double(Double)

    /// The item as an `Int`, when it's a whole number that fits one.
    var int: Int? {
        switch self {
        case .unsigned(let value): value <= UInt64(Int.max) ? Int(value) : nil
        case .negative(let value): value <= UInt64(Int.max) ? -1 - Int(value) : nil
        default: nil
        }
    }

    var text: String? {
        if case .text(let text) = self { text } else { nil }
    }

    var bytes: [UInt8]? {
        if case .bytes(let bytes) = self { bytes } else { nil }
    }

    var array: [DAXCBORItem]? {
        if case .array(let items) = self { items } else { nil }
    }

    var map: [DAXCBORPair]? {
        if case .map(let pairs) = self { pairs } else { nil }
    }

    var isNull: Bool {
        switch self {
        case .null, .undefined: true
        default: false
        }
    }

    /// A number as a `Double`: whole numbers and floats.
    var double: Double? {
        switch self {
        case .double(let value): value
        case .unsigned(let value): Double(value)
        case .negative(let value): -1 - Double(value)
        default: nil
        }
    }

    /// The value of a map's entry whose key is the whole number `key` (DAX's maps are keyed by numbers).
    func member(_ key: Int) -> DAXCBORItem? {
        map?.first { $0.key.int == key }?.value
    }
}

/// One entry of a CBOR map.
struct DAXCBORPair: Hashable, Sendable {
    var key: DAXCBORItem
    var value: DAXCBORItem
}

/// Why CBOR couldn't be read.
enum DAXCBORError: Error, Hashable, Sendable {
    /// The bytes end before the item does: wait for more.
    case incomplete
    /// The bytes aren't CBOR DAX sends.
    case malformed(String)
}

/// Writes CBOR, always in the shortest form for each number and length.
struct DAXCBORWriter: Sendable {
    private(set) var bytes: [UInt8] = []

    init() {}

    /// A head: the major type and its argument, in the fewest bytes.
    mutating func head(_ major: UInt8, _ argument: UInt64) {
        let type = major << 5
        switch argument {
        case 0..<24:
            bytes.append(type | UInt8(argument))
        case 24...0xFF:
            bytes.append(type | 24)
            bytes.append(UInt8(argument))
        case 0x100...0xFFFF:
            bytes.append(type | 25)
            appendBigEndian(argument, count: 2)
        case 0x1_0000...0xFFFF_FFFF:
            bytes.append(type | 26)
            appendBigEndian(argument, count: 4)
        default:
            bytes.append(type | 27)
            appendBigEndian(argument, count: 8)
        }
    }

    mutating func int(_ value: Int64) {
        if value >= 0 {
            head(0, UInt64(value))
        } else {
            head(1, UInt64(-1 - value))
        }
    }

    mutating func int(_ value: Int) {
        int(Int64(value))
    }

    mutating func byteString(_ data: [UInt8]) {
        head(2, UInt64(data.count))
        bytes.append(contentsOf: data)
    }

    mutating func text(_ text: String) {
        let utf8 = Array(text.utf8)
        head(3, UInt64(utf8.count))
        bytes.append(contentsOf: utf8)
    }

    mutating func arrayHeader(_ count: Int) {
        head(4, UInt64(count))
    }

    mutating func mapHeader(_ count: Int) {
        head(5, UInt64(count))
    }

    /// The start of a map whose end is marked by `end()`.
    mutating func indefiniteMapStart() {
        bytes.append(0xBF)
    }

    /// The end of an indefinite array or map.
    mutating func end() {
        bytes.append(0xFF)
    }

    mutating func tag(_ tag: UInt64) {
        head(6, tag)
    }

    mutating func bool(_ value: Bool) {
        bytes.append(value ? 0xF5 : 0xF4)
    }

    mutating func null() {
        bytes.append(0xF6)
    }

    /// A double-precision float (never half precision, which some readers refuse).
    mutating func double(_ value: Double) {
        bytes.append(0xFB)
        appendBigEndian(value.bitPattern, count: 8)
    }

    /// Bytes that are already CBOR.
    mutating func raw(_ encoded: [UInt8]) {
        bytes.append(contentsOf: encoded)
    }

    private mutating func appendBigEndian(_ value: UInt64, count: Int) {
        for shift in stride(from: (count - 1) * 8, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }
}

/// Reads CBOR items one after another from bytes received so far.
///
/// Reading is a loop over an explicit stack of open arrays, maps and tags, never recursion, so deeply nested input
/// can't run a thread out of stack; nesting past `maximumDepth` is refused. Lengths aren't trusted for memory: nothing is
/// reserved ahead of the bytes that are actually there. When the bytes end mid-item, `read()` throws `.incomplete` and
/// leaves its position where the item started, so it can be called again once more bytes have arrived.
struct DAXCBORReader: Sendable {
    /// How deeply arrays, maps and tags may nest in a reply: well past DynamoDB's 32 levels of values inside DAX's own
    /// wrappers.
    static let maximumDepth = 128
    /// How deeply they may nest in a request a server reads: a compiled expression nests once for each of its up to 300
    /// operators.
    static let maximumRequestDepth = 1024

    private(set) var bytes: [UInt8]
    /// Where the next item starts.
    private(set) var position: Int
    /// How deeply items may nest.
    let maximumDepth: Int

    init(_ bytes: [UInt8], position: Int = 0, maximumDepth: Int = DAXCBORReader.maximumDepth) {
        self.bytes = bytes
        self.position = position
        self.maximumDepth = maximumDepth
    }

    /// Whether every byte has been read.
    var isAtEnd: Bool { position >= bytes.count }

    /// Bytes not read yet.
    var remaining: Int { bytes.count - position }

    /// Adds bytes received after the ones already here.
    mutating func append(_ more: [UInt8]) {
        bytes.append(contentsOf: more)
    }

    /// Drops the bytes already read, keeping the rest.
    mutating func discardRead() {
        guard position > 0 else { return }
        bytes.removeFirst(position)
        position = 0
    }

    /// An open container being filled.
    private enum Open {
        case array(remaining: Int?, items: [DAXCBORItem])
        case map(remaining: Int?, pairs: [DAXCBORPair], key: DAXCBORItem?)
        case tag(UInt64)
        case chunks(text: Bool, data: [UInt8])
    }

    /// The next whole item. Throws `.incomplete` (position unchanged) when the bytes end before it does.
    mutating func read() throws(DAXCBORError) -> DAXCBORItem {
        let start = position
        do {
            return try readItem()
        } catch {
            position = start
            throw error
        }
    }

    /// Whether a whole item follows, without keeping it.
    func hasWholeItem() throws(DAXCBORError) -> Bool {
        var copy = self
        do {
            _ = try copy.readItem()
            return true
        } catch .incomplete {
            return false
        }
    }

    private mutating func readItem() throws(DAXCBORError) -> DAXCBORItem {
        var stack: [Open] = []
        while true {
            var finished: DAXCBORItem
            let initial = try byte()
            let major = initial >> 5
            let info = initial & 0x1F

            if initial == 0xFF {
                // A break ends the innermost indefinite container.
                guard let top = stack.popLast() else { throw .malformed("a break outside an indefinite item") }
                switch top {
                case .array(nil, let items): finished = .array(items)
                case .map(nil, let pairs, nil): finished = .map(pairs)
                case .chunks(let isText, let data):
                    if isText {
                        guard let text = String(bytes: data, encoding: .utf8) else { throw .malformed("text that isn't UTF-8") }
                        finished = .text(text)
                    } else {
                        finished = .bytes(data)
                    }
                default: throw .malformed("a break inside a definite item")
                }
            } else {
                if case .chunks(let isText, _) = stack.last, major != (isText ? 3 : 2) || info == 31 {
                    throw .malformed("an indefinite string with a chunk of another type")
                }
                switch major {
                case 0:
                    finished = .unsigned(try argument(info))
                case 1:
                    finished = .negative(try argument(info))
                case 2, 3:
                    if info == 31 {
                        stack.append(.chunks(text: major == 3, data: []))
                        try checkDepth(stack)
                        continue
                    }
                    let data = try take(try length(info))
                    if case .chunks(let isText, let collected) = stack.last {
                        stack[stack.count - 1] = .chunks(text: isText, data: collected + data)
                        continue
                    }
                    if major == 2 {
                        finished = .bytes(data)
                    } else {
                        guard let text = String(bytes: data, encoding: .utf8) else { throw .malformed("text that isn't UTF-8") }
                        finished = .text(text)
                    }
                case 4:
                    let count = info == 31 ? nil : try length(info)
                    if count == 0 {
                        finished = .array([])
                    } else {
                        stack.append(.array(remaining: count, items: []))
                        try checkDepth(stack)
                        continue
                    }
                case 5:
                    let count = info == 31 ? nil : try length(info)
                    if count == 0 {
                        finished = .map([])
                    } else {
                        stack.append(.map(remaining: count.map { $0 * 2 }, pairs: [], key: nil))
                        try checkDepth(stack)
                        continue
                    }
                case 6:
                    stack.append(.tag(try argument(info)))
                    try checkDepth(stack)
                    continue
                default:
                    finished = try simple(info)
                }
            }

            // Hand the finished item to the containers it completes, innermost first.
            while true {
                guard let top = stack.popLast() else { return finished }
                switch top {
                case .array(let remaining, var items):
                    items.append(finished)
                    if let remaining, remaining == 1 {
                        finished = .array(items)
                        continue
                    }
                    stack.append(.array(remaining: remaining.map { $0 - 1 }, items: items))
                case .map(let remaining, var pairs, let key):
                    if let key {
                        pairs.append(DAXCBORPair(key: key, value: finished))
                        if let remaining, remaining == 1 {
                            finished = .map(pairs)
                            continue
                        }
                        stack.append(.map(remaining: remaining.map { $0 - 1 }, pairs: pairs, key: nil))
                    } else {
                        stack.append(.map(remaining: remaining.map { $0 - 1 }, pairs: pairs, key: finished))
                    }
                case .tag(let tag):
                    finished = .tag(tag, finished)
                    continue
                case .chunks:
                    throw .malformed("an indefinite string with a chunk that isn't a string")
                }
                break
            }
        }
    }

    private func checkDepth(_ stack: [Open]) throws(DAXCBORError) {
        if stack.count > maximumDepth { throw .malformed("items nested more than \(maximumDepth) deep") }
    }

    private mutating func byte() throws(DAXCBORError) -> UInt8 {
        guard position < bytes.count else { throw .incomplete }
        defer { position += 1 }
        return bytes[position]
    }

    private mutating func take(_ count: Int) throws(DAXCBORError) -> [UInt8] {
        guard count <= bytes.count - position else { throw .incomplete }
        defer { position += count }
        return Array(bytes[position..<position + count])
    }

    private mutating func argument(_ info: UInt8) throws(DAXCBORError) -> UInt64 {
        switch info {
        case 0..<24: return UInt64(info)
        case 24: return UInt64(try byte())
        case 25: return try bigEndian(2)
        case 26: return try bigEndian(4)
        case 27: return try bigEndian(8)
        default: throw .malformed("an argument of reserved size \(info)")
        }
    }

    /// A length that fits in memory: a claimed length past the bytes that could ever arrive is refused.
    private mutating func length(_ info: UInt8) throws(DAXCBORError) -> Int {
        let value = try argument(info)
        guard value <= UInt64(Int32.max) else { throw .malformed("a length of \(value)") }
        return Int(value)
    }

    private mutating func bigEndian(_ count: Int) throws(DAXCBORError) -> UInt64 {
        var value: UInt64 = 0
        for byte in try take(count) { value = value << 8 | UInt64(byte) }
        return value
    }

    /// Major type 7: false, true, null, undefined and floats.
    private mutating func simple(_ info: UInt8) throws(DAXCBORError) -> DAXCBORItem {
        switch info {
        case 20: return .bool(false)
        case 21: return .bool(true)
        case 22: return .null
        case 23: return .undefined
        case 25: return .double(Self.halfPrecision(UInt16(try bigEndian(2))))
        case 26: return .double(Double(Float(bitPattern: UInt32(try bigEndian(4)))))
        case 27: return .double(Double(bitPattern: try bigEndian(8)))
        default: throw .malformed("the simple value \(info)")
        }
    }

    /// A half-precision float's value (RFC 8949, appendix D), worked out by hand so it reads the same on every Mac.
    static func halfPrecision(_ bits: UInt16) -> Double {
        let exponent = Int(bits >> 10 & 0x1F)
        let fraction = Double(bits & 0x3FF)
        let magnitude: Double = switch exponent {
        case 0: fraction * 0x1p-24
        case 31: fraction == 0 ? .infinity : .nan
        default: (fraction + 1024) * Double(sign: .plus, exponent: exponent - 25, significand: 1)
        }
        return bits & 0x8000 != 0 ? -magnitude : magnitude
    }
}

extension DAXCBORItem {
    /// The item written as CBOR again, definite lengths throughout.
    var encoded: [UInt8] {
        var writer = DAXCBORWriter()
        // A loop over pending items rather than recursion, as the reader does.
        var pending: [DAXCBORItem] = [self]
        while let item = pending.popLast() {
            switch item {
            case .unsigned(let value): writer.head(0, value)
            case .negative(let value): writer.head(1, value)
            case .bytes(let data): writer.byteString(data)
            case .text(let text): writer.text(text)
            case .array(let items):
                writer.arrayHeader(items.count)
                pending.append(contentsOf: items.reversed())
            case .map(let pairs):
                writer.mapHeader(pairs.count)
                for pair in pairs.reversed() {
                    pending.append(pair.value)
                    pending.append(pair.key)
                }
            case .tag(let tag, let inner):
                writer.tag(tag)
                pending.append(inner)
            case .bool(let value): writer.bool(value)
            case .null: writer.null()
            case .undefined: writer.raw([0xF7])
            case .double(let value): writer.double(value)
            }
        }
        return writer.bytes
    }
}
