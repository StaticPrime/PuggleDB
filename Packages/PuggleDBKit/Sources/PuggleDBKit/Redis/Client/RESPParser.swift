import Foundation

/// Why bytes from a server couldn't be read as RESP replies.
struct RESPProtocolError: Error, Hashable, Sendable {
    /// What was wrong, as the end of a sentence: "an unknown reply type ‘?’".
    var reason: String
}

/// Reads RESP2 and RESP3 replies from bytes as they arrive, in pieces of any size.
///
/// Every type of both protocols is read: simple strings, errors, integers, bulk strings (and RESP2's null bulk string
/// and null array), arrays, RESP3's null, doubles (`inf`, `-inf` and `nan` too), booleans, big numbers, verbatim
/// strings, blob errors, maps, sets and pushes. Attributes (`|`) are read and dropped: they describe the value after
/// them, which is what `next()` returns. Streamed strings (`$?` and `;` chunks) and streamed aggregates (`*?`, `~?`,
/// `%?` ended by `.`) are read too, though Redis doesn't send them.
///
/// Aggregates are built on a stack of their own rather than by recursion, and the bytes of a value that hasn't fully
/// arrived are never read twice except for its header line, so a reply of millions of elements, or one bulk string of
/// hundreds of megabytes arriving in small pieces, costs time in proportion to its size.
struct RESPParser: Sendable {
    /// How deeply aggregates may nest. Redis's own replies nest a few levels; a value nested thousands deep would take
    /// more stack than a thread has to compare or release.
    static let maximumDepth = 1_024
    /// The longest bulk string read (2 GiB, four times Redis's default `proto-max-bulk-len`).
    static let maximumBulkLength = Int(Int32.max)
    /// The most elements an aggregate may announce.
    static let maximumElements = Int(Int32.max)

    private var buffer: [UInt8] = []
    private var index = 0
    private var stack: [Frame] = []

    private struct Frame: Sendable {
        enum Kind: Sendable {
            case array, set, map, push, attribute, streamedString
        }

        var kind: Kind
        /// Elements still to come (twice the pairs, for maps and attributes); nil for a streamed aggregate, which ends
        /// at `.`.
        var remaining: Int?
        var items: [RedisValue] = []
        /// A streamed string's bytes so far.
        var bytes: [UInt8] = []
    }

    private enum Token {
        case value(RedisValue)
        /// An aggregate's header: its kind and how many elements follow (nil when streamed).
        case start(Frame.Kind, Int?)
        /// A streamed string's header.
        case streamedString
        /// One chunk of a streamed string; empty for the last.
        case chunk([UInt8])
        /// `.`: the end of a streamed aggregate.
        case end
    }

    /// A parser with nothing read yet.
    init() {}

    /// Bytes not read yet, for tests.
    var unreadCount: Int { buffer.count - index }

    /// Whether a value has started arriving but isn't complete.
    var isInsideValue: Bool { !stack.isEmpty || index < buffer.count }

    /// Adds bytes that arrived.
    mutating func append(_ bytes: [UInt8]) {
        compact()
        buffer.append(contentsOf: bytes)
    }

    /// Adds bytes that arrived, as `Data`.
    mutating func append(_ data: Data) {
        compact()
        buffer.append(contentsOf: data)
    }

    /// The next complete reply, or nil until more bytes arrive. Throws when the bytes aren't RESP; the parser can't be
    /// used after that.
    mutating func next() throws(RESPProtocolError) -> RedisValue? {
        while true {
            guard let token = try readToken() else { return nil }
            var completed: RedisValue?
            switch token {
            case .value(let value):
                completed = value
            case .start(let kind, let count):
                if count == 0 {
                    // An empty attribute describes the next value and leaves nothing behind.
                    guard kind != .attribute else { continue }
                    completed = Self.aggregate(kind, items: [])
                } else {
                    guard stack.count < Self.maximumDepth else {
                        throw RESPProtocolError(reason: "replies nested more than \(Self.maximumDepth) levels deep")
                    }
                    let elements = count.map { kind == .map || kind == .attribute ? $0 * 2 : $0 }
                    stack.append(Frame(kind: kind, remaining: elements))
                    continue
                }
            case .streamedString:
                guard stack.count < Self.maximumDepth else {
                    throw RESPProtocolError(reason: "replies nested more than \(Self.maximumDepth) levels deep")
                }
                stack.append(Frame(kind: .streamedString, remaining: nil))
                continue
            case .chunk(let bytes):
                guard var top = stack.popLast(), top.kind == .streamedString else {
                    throw RESPProtocolError(reason: "a string chunk (;) outside a streamed string")
                }
                if bytes.isEmpty {
                    completed = .bulk(Data(top.bytes))
                } else {
                    guard top.bytes.count + bytes.count <= Self.maximumBulkLength else {
                        throw RESPProtocolError(reason: "a streamed string longer than \(Self.maximumBulkLength) bytes")
                    }
                    top.bytes.append(contentsOf: bytes)
                    stack.append(top)
                    continue
                }
            case .end:
                guard let top = stack.popLast(), top.kind != .streamedString, top.remaining == nil else {
                    throw RESPProtocolError(reason: "an end marker (.) outside a streamed aggregate")
                }
                if top.kind == .map || top.kind == .attribute, !top.items.count.isMultiple(of: 2) {
                    throw RESPProtocolError(reason: "a streamed map with a key but no value")
                }
                guard top.kind != .attribute else { continue }
                completed = Self.aggregate(top.kind, items: top.items)
            }
            // Hands the value to the aggregates waiting for it, closing each one it completes.
            while let value = completed {
                guard var top = stack.popLast() else { return value }
                guard top.kind != .streamedString else {
                    throw RESPProtocolError(reason: "a value inside a streamed string, where only chunks (;) belong")
                }
                top.items.append(value)
                if let remaining = top.remaining {
                    top.remaining = remaining - 1
                }
                if top.remaining == 0 {
                    completed = top.kind == .attribute ? nil : Self.aggregate(top.kind, items: top.items)
                } else {
                    stack.append(top)
                    completed = nil
                }
            }
        }
    }

    // MARK: Tokens

    /// The next token, or nil when it hasn't fully arrived (nothing is consumed then).
    private mutating func readToken() throws(RESPProtocolError) -> Token? {
        guard index < buffer.count else { return nil }
        let type = buffer[index]
        guard let lineEnd = lineEnd(from: index + 1) else { return nil }
        let line = buffer[(index + 1)..<lineEnd]
        let afterLine = lineEnd + 2
        switch type {
        case UInt8(ascii: "+"):
            index = afterLine
            return .value(.simple(String(decoding: line, as: UTF8.self)))
        case UInt8(ascii: "-"):
            index = afterLine
            return .value(.error(RedisError(message: String(decoding: line, as: UTF8.self))))
        case UInt8(ascii: ":"):
            guard let number = Int64(String(decoding: line, as: UTF8.self)) else {
                throw RESPProtocolError(reason: "an integer that isn’t a 64-bit number: \(Self.excerpt(line))")
            }
            index = afterLine
            return .value(.integer(number))
        case UInt8(ascii: "$"):
            if line.elementsEqual([UInt8(ascii: "?")]) {
                index = afterLine
                return .streamedString
            }
            let length = try Self.length(line, of: "a bulk string", allowingNull: true)
            guard length >= 0 else {
                index = afterLine
                return .value(.null)
            }
            guard let payload = try payload(length, after: afterLine) else { return nil }
            return .value(.bulk(Data(payload)))
        case UInt8(ascii: "*"), UInt8(ascii: "~"), UInt8(ascii: "%"), UInt8(ascii: ">"), UInt8(ascii: "|"):
            let kind: Frame.Kind = switch type {
            case UInt8(ascii: "*"): .array
            case UInt8(ascii: "~"): .set
            case UInt8(ascii: "%"): .map
            case UInt8(ascii: ">"): .push
            default: .attribute
            }
            if line.elementsEqual([UInt8(ascii: "?")]) {
                guard kind == .array || kind == .set || kind == .map else {
                    throw RESPProtocolError(reason: "a streamed \(kind == .push ? "push" : "attribute"), which RESP3 doesn’t have")
                }
                index = afterLine
                return .start(kind, nil)
            }
            let count = try Self.length(line, of: "an aggregate", allowingNull: kind == .array, limit: Self.maximumElements)
            index = afterLine
            if count < 0 { return .value(.null) }
            return .start(kind, count)
        case UInt8(ascii: "_"):
            guard line.isEmpty else { throw RESPProtocolError(reason: "a null (_) followed by \(Self.excerpt(line))") }
            index = afterLine
            return .value(.null)
        case UInt8(ascii: ","):
            guard let value = Self.double(line) else {
                throw RESPProtocolError(reason: "a double that isn’t a number: \(Self.excerpt(line))")
            }
            index = afterLine
            return .value(.double(value))
        case UInt8(ascii: "#"):
            let value: Bool
            switch line.first {
            case UInt8(ascii: "t") where line.count == 1: value = true
            case UInt8(ascii: "f") where line.count == 1: value = false
            default: throw RESPProtocolError(reason: "a boolean that isn’t t or f: \(Self.excerpt(line))")
            }
            index = afterLine
            return .value(.boolean(value))
        case UInt8(ascii: "("):
            let digits = line.first == UInt8(ascii: "-") ? line.dropFirst() : line[...]
            guard !digits.isEmpty, digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else {
                throw RESPProtocolError(reason: "a big number that isn’t digits: \(Self.excerpt(line))")
            }
            index = afterLine
            return .value(.bigNumber(String(decoding: line, as: UTF8.self)))
        case UInt8(ascii: "="):
            let length = try Self.length(line, of: "a verbatim string", allowingNull: false)
            guard let payload = try payload(length, after: afterLine) else { return nil }
            guard payload.count >= 4, payload[payload.startIndex + 3] == UInt8(ascii: ":") else {
                throw RESPProtocolError(reason: "a verbatim string without its three-letter format")
            }
            let format = String(decoding: payload.prefix(3), as: UTF8.self)
            return .value(.verbatim(format: format, text: String(decoding: payload.dropFirst(4), as: UTF8.self)))
        case UInt8(ascii: "!"):
            let length = try Self.length(line, of: "a blob error", allowingNull: false)
            guard let payload = try payload(length, after: afterLine) else { return nil }
            return .value(.error(RedisError(message: String(decoding: payload, as: UTF8.self))))
        case UInt8(ascii: ";"):
            let length = try Self.length(line, of: "a string chunk", allowingNull: false)
            guard length > 0 else {
                index = afterLine
                return .chunk([])
            }
            guard let payload = try payload(length, after: afterLine) else { return nil }
            return .chunk(Array(payload))
        case UInt8(ascii: "."):
            guard line.isEmpty else { throw RESPProtocolError(reason: "an end marker (.) followed by \(Self.excerpt(line))") }
            index = afterLine
            return .end
        default:
            throw RESPProtocolError(reason: "an unknown reply type ‘\(Self.describe(type))’")
        }
    }

    /// The bytes of a length-prefixed value starting at `start`, followed by CRLF; nil until they've all arrived.
    /// Consumes them.
    private mutating func payload(_ length: Int, after start: Int) throws(RESPProtocolError) -> ArraySlice<UInt8>? {
        let end = start + length
        guard end + 2 <= buffer.count else { return nil }
        guard buffer[end] == 0x0D, buffer[end + 1] == 0x0A else {
            throw RESPProtocolError(reason: "a string longer than its length said")
        }
        index = end + 2
        return buffer[start..<end]
    }

    /// The index of the CR of the next CRLF at or after `start`, or nil when it hasn't arrived. A line feed without a
    /// carriage return before it isn't RESP.
    private func lineEnd(from start: Int) -> Int? {
        var position = start
        while position < buffer.count {
            if buffer[position] == 0x0D {
                guard position + 1 < buffer.count else { return nil }
                if buffer[position + 1] == 0x0A { return position }
            }
            position += 1
        }
        return nil
    }

    /// Drops bytes already read, now and then, so the buffer doesn't grow with every reply.
    private mutating func compact() {
        guard index > 0 else { return }
        if index >= buffer.count {
            buffer.removeAll(keepingCapacity: buffer.capacity <= 1 << 20)
            index = 0
        } else if index >= 64 * 1_024, index * 2 >= buffer.count {
            buffer.removeFirst(index)
            index = 0
        }
    }

    // MARK: Helpers

    private static func aggregate(_ kind: Frame.Kind, items: [RedisValue]) -> RedisValue {
        switch kind {
        case .array: .array(items)
        case .set: .set(items)
        case .push: .push(items)
        case .map, .attribute:
            .map(stride(from: 0, to: items.count - 1, by: 2).map { RedisPair(key: items[$0], value: items[$0 + 1]) })
        case .streamedString: .bulk(Data())
        }
    }

    /// A length or count: digits, or -1 for null where null is allowed.
    private static func length(_ line: ArraySlice<UInt8>, of what: String, allowingNull: Bool, limit: Int = maximumBulkLength) throws(RESPProtocolError) -> Int {
        guard let value = Int(String(decoding: line, as: UTF8.self)) else {
            throw RESPProtocolError(reason: "\(what) whose length isn’t a number: \(excerpt(line))")
        }
        if value == -1, allowingNull { return -1 }
        guard value >= 0 else { throw RESPProtocolError(reason: "\(what) with the negative length \(value)") }
        guard value <= limit else { throw RESPProtocolError(reason: "\(what) of \(value) bytes or elements, more than PuggleDB reads") }
        return value
    }

    /// A RESP3 double: decimal or exponent notation, `inf`, `-inf` or `nan`.
    private static func double(_ line: ArraySlice<UInt8>) -> Double? {
        let text = String(decoding: line, as: UTF8.self)
        switch text.lowercased() {
        case "inf", "+inf": return .infinity
        case "-inf": return -.infinity
        case "nan", "-nan", "+nan": return .nan
        default:
            guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || "+-.eE".contains($0)) }) else { return nil }
            return Double(text)
        }
    }

    private static func excerpt(_ line: ArraySlice<UInt8>) -> String {
        let text = String(decoding: line.prefix(40), as: UTF8.self)
        return "“" + text + (line.count > 40 ? "…" : "") + "”"
    }

    private static func describe(_ byte: UInt8) -> String {
        (0x21...0x7E).contains(byte) ? String(UnicodeScalar(byte)) : String(format: "0x%02X", byte)
    }
}
