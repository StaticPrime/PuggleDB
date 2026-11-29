import Foundation

/// One reply from a Redis server, in either protocol: RESP2's status, error, integer, bulk string and array, plus
/// RESP3's null, double, boolean, big number, verbatim string, map, set and push. Strings are bytes (`Data`), because
/// key names and values needn't be UTF-8; decode them only to show them.
public enum RedisValue: Hashable, Sendable {
    /// A status reply (`+OK`, `+PONG`).
    case simple(String)
    /// An error reply (`-ERR …`, `-WRONGTYPE …`), and RESP3's blob errors.
    case error(RedisError)
    case integer(Int64)
    /// A bulk string.
    case bulk(Data)
    /// RESP2's null bulk string and null array, and RESP3's null.
    case null
    case array([RedisValue])
    case double(Double)
    case boolean(Bool)
    /// A big number, as its digits (with a leading `-` when it's negative).
    case bigNumber(String)
    /// A verbatim string: its three-letter format (`txt`, `mkd`) and its text.
    case verbatim(format: String, text: String)
    /// A map, in the order the server sent it.
    case map([RedisPair])
    case set([RedisValue])
    /// An out-of-band push (RESP3): Pub/Sub messages, invalidations and the like.
    case push([RedisValue])

    /// A bulk string holding UTF-8 text.
    public static func bulk(_ text: String) -> RedisValue { .bulk(Data(text.utf8)) }

    /// The bytes of a string reply: a bulk string's, or a status or verbatim string's text as UTF-8.
    public var data: Data? {
        switch self {
        case .bulk(let data): data
        case .simple(let text): Data(text.utf8)
        case .verbatim(_, let text): Data(text.utf8)
        default: nil
        }
    }

    /// A string reply as text (bytes that aren't UTF-8 become U+FFFD), or a number or boolean written out; nil for
    /// null, errors and aggregates.
    public var string: String? {
        switch self {
        case .simple(let text): text
        case .bulk(let data): String(decoding: data, as: UTF8.self)
        case .verbatim(_, let text): text
        case .bigNumber(let digits): digits
        case .integer(let value): String(value)
        case .double(let value): RedisArgument.text(value)
        case .boolean(let value): value ? "1" : "0"
        default: nil
        }
    }

    /// An integer reply, or a string or double that holds a whole number (RESP2 sends some numbers as bulk strings).
    public var int: Int64? {
        switch self {
        case .integer(let value): value
        case .boolean(let value): value ? 1 : 0
        case .double(let value): value.rounded() == value && abs(value) < 9.2e18 ? Int64(value) : nil
        case .simple, .bulk, .bigNumber, .verbatim: string.flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
        default: nil
        }
    }

    /// A double reply, or an integer or a string that holds a number (`inf`, `-inf` and `nan` too, as Redis writes
    /// them).
    public var double: Double? {
        switch self {
        case .double(let value): value
        case .integer(let value): Double(value)
        case .simple, .bulk, .bigNumber, .verbatim:
            string.flatMap { text in
                switch text.lowercased() {
                case "inf", "+inf", "infinity", "+infinity": .infinity
                case "-inf", "-infinity": -.infinity
                case "nan": .nan
                default: Double(text.trimmingCharacters(in: .whitespaces))
                }
            }
        default: nil
        }
    }

    /// A boolean reply, or an integer 0 or 1 (RESP2's way of saying yes or no).
    public var bool: Bool? {
        switch self {
        case .boolean(let value): value
        case .integer(let value) where value == 0 || value == 1: value == 1
        default: nil
        }
    }

    /// An array's, set's or push's elements.
    public var elements: [RedisValue]? {
        switch self {
        case .array(let values), .set(let values), .push(let values): values
        default: nil
        }
    }

    /// A map's pairs, or an array of even length read as key, value, key, value… (RESP2 sends maps that way).
    public var pairs: [RedisPair]? {
        switch self {
        case .map(let pairs): return pairs
        case .array(let values) where values.count.isMultiple(of: 2):
            return stride(from: 0, to: values.count, by: 2).map { RedisPair(key: values[$0], value: values[$0 + 1]) }
        default: return nil
        }
    }

    /// The value for a key in a map (or a flat key-value array), compared as text: `info.field("length")`.
    public func field(_ key: String) -> RedisValue? {
        pairs?.first { $0.key.string == key }?.value
    }

    public var isNull: Bool {
        if case .null = self { true } else { false }
    }

    /// The error, when this is an error reply.
    public var error: RedisError? {
        if case .error(let error) = self { error } else { nil }
    }

    /// The value itself, or its error thrown.
    public func unwrapped() throws(RedisError) -> RedisValue {
        if case .error(let error) = self { throw error }
        return self
    }
}

/// One key and value in a map reply.
public struct RedisPair: Hashable, Sendable {
    public var key: RedisValue
    public var value: RedisValue

    public init(key: RedisValue, value: RedisValue) {
        self.key = key
        self.value = value
    }
}

/// An error reply from a Redis server, as a value (`RedisValue.error`) and as a thrown error.
public struct RedisError: Error, Hashable, Sendable, LocalizedError, CustomStringConvertible {
    /// The error's code: the reply's first word when it's written in capitals (`ERR`, `WRONGTYPE`, `NOPERM`, `MOVED`,
    /// `ASK`, `READONLY`, `NOSCRIPT`, `BUSY`, `LOADING`, `NOAUTH`, `WRONGPASS`…), else `ERR`.
    public var code: String
    /// The whole reply as the server sent it: "ERR unknown command 'FOO', with args beginning with: ".
    public var message: String

    public init(message: String) {
        self.message = message
        let first = message.prefix { $0 != " " }
        let isCode = !first.isEmpty && first.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" || $0 == "-" }
        code = isCode ? String(first) : "ERR"
    }

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    /// The message without a leading `ERR`, which tells a reader nothing: "unknown command 'FOO'…".
    public var text: String {
        guard code == "ERR", message.hasPrefix("ERR ") else { return message }
        return String(message.dropFirst(4))
    }

    public var errorDescription: String? { message }
    public var description: String { message }
}
