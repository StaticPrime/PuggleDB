import Foundation

/// The ways PuggleDB can show a value’s bytes, chosen from the format menu in each value viewer: as text, as bits or
/// hex, or decoded from the formats apps store (JSON, Markdown, MessagePack, Pickle, Protobuf, PHP and Java
/// serialization, raw float vectors, timestamps). Formats apply to string values, hash fields and values, list
/// elements, set and sorted set members, stream fields and values, vector set element names and array values, never
/// to key names. Nothing is guessed: the person picks the format.
public enum RedisValueFormat: String, Hashable, Sendable, Codable, CaseIterable, Identifiable {
    /// UTF-8 text; bytes that aren’t UTF-8 show as U+FFFD.
    case unicode
    /// Printable ASCII, with every other byte escaped (`\n`, `\xff`): the format for editing binary values exactly.
    case ascii
    /// Every byte as eight bits.
    case binary
    /// Every byte as two hex digits.
    case hex
    case json
    case markdown
    case messagePack
    /// Python’s pickle format.
    case pickle
    /// Protocol Buffers, read without a schema.
    case protobuf
    /// PHP’s `serialize` format.
    case phpSerialized
    /// Java’s object serialization.
    case javaSerialized
    /// Little-endian 32-bit floats, as vector search stores embeddings.
    case vector32
    /// Little-endian 64-bit floats.
    case vector64
    /// A number of seconds, milliseconds, microseconds or nanoseconds since 1970, shown as a date.
    case timestamp

    /// The format’s identity, its raw value, for menus and stored settings.
    public var id: String { rawValue }

    /// The name the format menu shows.
    public var displayName: String {
        switch self {
        case .unicode: "Unicode"
        case .ascii: "ASCII"
        case .binary: "Binary"
        case .hex: "Hex"
        case .json: "JSON"
        case .markdown: "Markdown"
        case .messagePack: "MessagePack"
        case .pickle: "Pickle"
        case .protobuf: "Protobuf"
        case .phpSerialized: "PHP Serialized"
        case .javaSerialized: "Java Serialized"
        case .vector32: "32-bit Float Vector"
        case .vector64: "64-bit Float Vector"
        case .timestamp: "Timestamp to Date"
        }
    }

    /// Every format in menu order.
    public static var menuOrder: [RedisValueFormat] { allCases }

    /// The formats in menu order, in the groups the menu separates: text views, text formats, binary serializations,
    /// vectors, and timestamps.
    public static let menuGroups: [[RedisValueFormat]] = [
        [.unicode, .ascii, .binary, .hex],
        [.json, .markdown],
        [.messagePack, .pickle, .protobuf, .phpSerialized, .javaSerialized],
        [.vector32, .vector64],
        [.timestamp],
    ]

    /// Whether values can be edited in this format and saved back as bytes: Unicode, ASCII, JSON, Markdown,
    /// MessagePack, PHP Serialized and Timestamp to Date (as its text) can; Binary, Hex, Pickle, Protobuf, Java
    /// Serialized and the vector formats show values only.
    public var isEditable: Bool {
        switch self {
        case .unicode, .ascii, .json, .markdown, .messagePack, .phpSerialized, .timestamp: true
        case .binary, .hex, .pickle, .protobuf, .javaSerialized, .vector32, .vector64: false
        }
    }

    /// Whether values that read show as a tree (JSON and the serialization formats, and vectors as arrays).
    public var showsTree: Bool {
        switch self {
        case .json, .messagePack, .pickle, .protobuf, .phpSerialized, .javaSerialized, .vector32, .vector64: true
        case .unicode, .ascii, .binary, .hex, .markdown, .timestamp: false
        }
    }

    /// Where a value being formatted comes from. Only field names change anything: a vector format shows hash and
    /// stream field names as text, since a field name is never a vector.
    public enum Role: String, Hashable, Sendable, CaseIterable {
        /// A string key’s value.
        case value
        case hashField
        case hashValue
        case listElement
        case setMember
        case sortedSetMember
        case streamField
        case streamValue
        case vectorSetElement
        case arrayValue

        /// Whether it’s a hash or stream field name.
        public var isFieldName: Bool { self == .hashField || self == .streamField }
    }

    // MARK: Reading

    /// Reads a value’s bytes in this format: what to show, the text to copy, and the text to edit (for editable
    /// formats). Bytes that aren’t in the format give a failure that says why and carries the value as text.
    public func decode(_ data: Data, role: Role = .value) -> RedisFormattedValue {
        let bytes = [UInt8](data)
        switch self {
        case .unicode:
            let text = String(decoding: bytes, as: UTF8.self)
            return RedisFormattedValue(format: self, content: .text(text), editText: text)
        case .ascii:
            let text = RedisTextEscaping.asciiEscape(data)
            return RedisFormattedValue(format: self, content: .text(text), editText: text)
        case .binary:
            return RedisFormattedValue(format: self, content: .text(RedisTextEscaping.bits(data)), editText: nil)
        case .hex:
            return RedisFormattedValue(format: self, content: .text(RedisTextEscaping.hex(data)), editText: nil)
        case .json:
            let text = String(decoding: bytes, as: UTF8.self)
            let scanner = RedisJSONNodeScanner(bytes: Array(text.utf8), format: .json, allowsNonFinite: false)
            do {
                let tokens = try scanner.tokens()
                return RedisFormattedValue(format: self, content: .tree(scanner.tree(tokens)), editSource: .layout(text))
            } catch {
                let place = error.position.map { " at line \($0.line), column \($0.column)" } ?? ""
                return failed(error.reason + place, bytes)
            }
        case .markdown:
            let text = String(decoding: bytes, as: UTF8.self)
            return RedisFormattedValue(format: self, content: .markdown(text), editText: text)
        case .messagePack:
            return tree(bytes) { (bytes) throws(RedisFormatProblem) in try RedisMsgPack.decode(bytes) }
        case .pickle:
            return tree(bytes) { (bytes) throws(RedisFormatProblem) in try RedisPickle.decode(bytes) }
        case .protobuf:
            return tree(bytes) { (bytes) throws(RedisFormatProblem) in try RedisProtobuf.decode(bytes) }
        case .phpSerialized:
            return tree(bytes) { (bytes) throws(RedisFormatProblem) in try RedisPHPSerial.decode(bytes) }
        case .javaSerialized:
            return tree(bytes) { (bytes) throws(RedisFormatProblem) in try RedisJavaSerial.decode(bytes) }
        case .vector32, .vector64:
            if role.isFieldName || RedisTextEscaping.isPrintableText(data) {
                return RedisFormattedValue(format: self, content: .text(String(decoding: bytes, as: UTF8.self)), editText: nil)
            }
            return tree(bytes) { (bytes) throws(RedisFormatProblem) in try RedisFloatVector.decode(bytes, width: self == .vector32 ? 4 : 8) }
        case .timestamp:
            let text = String(decoding: bytes, as: UTF8.self)
            guard let timestamp = RedisTimestamp(text) else {
                let reason = "it isn’t a number of seconds, milliseconds, microseconds or nanoseconds since 1970 (10, 13, 16 or 19 digits)"
                return failed(reason, bytes)
            }
            return RedisFormattedValue(format: self, content: .date(timestamp), editText: text)
        }
    }

    /// Decompresses a value the way the connection’s compression setting says (see `RedisDecompressor`), then reads it
    /// in this format. A value that was decompressed can’t be edited, since PuggleDB never compresses.
    public func decode(_ data: Data, role: Role = .value, compression: RedisCompression) -> RedisFormattedValue {
        let shown = RedisDecompressor.decompress(data, setting: compression)
        var value = decode(shown.data, role: role)
        value.decompressedFrom = shown.compression
        return value
    }

    private func tree(_ bytes: [UInt8], _ read: ([UInt8]) throws(RedisFormatProblem) -> RedisJSONNode) -> RedisFormattedValue {
        do {
            let node = try read(bytes)
            return RedisFormattedValue(format: self, content: .tree(node), editSource: isEditable ? .tree : .none)
        } catch {
            return failed(error.reason, bytes)
        }
    }

    private func failed(_ reason: String, _ bytes: [UInt8]) -> RedisFormattedValue {
        let text = String(decoding: bytes, as: UTF8.self)
        return RedisFormattedValue(format: self, content: .failed(RedisFormatFailure(format: self, reason: reason, rawText: text)),
                                   editText: isEditable ? text : nil)
    }

    // MARK: Writing

    /// The bytes edited text stands for in this format: UTF-8 for Unicode, Markdown and Timestamp to Date; ASCII’s
    /// escapes read back exactly; JSON checked and written compactly with every token as typed (big numbers, escapes,
    /// key order and duplicate keys stay); MessagePack and PHP Serialized from JSON text (which may also use `NaN`,
    /// `Infinity` and `-Infinity`). Throws when the text isn’t valid for the format (a `.syntax` error, after which the
    /// app may offer to save it as plain Unicode text instead) or holds something the format can’t
    /// (`.unrepresentable`), and for formats that can’t be edited.
    public func encode(_ text: String) throws(RedisFormatError) -> Data {
        switch self {
        case .unicode, .markdown, .timestamp:
            return Data(text.utf8)
        case .ascii:
            return try RedisTextEscaping.asciiUnescape(text)
        case .json:
            return Data(try RedisJSONNode.layout(text, indent: 0).utf8)
        case .messagePack:
            return try RedisMsgPack.encode(try RedisJSONNode.parse(Array(text.utf8), format: self, allowingNonFinite: true))
        case .phpSerialized:
            return try RedisPHPSerial.encode(try RedisJSONNode.parse(Array(text.utf8), format: self, allowingNonFinite: true))
        case .binary, .hex, .pickle, .protobuf, .javaSerialized, .vector32, .vector64:
            throw RedisFormatError(format: self, kind: .unrepresentable, reason: "values can’t be edited in this format")
        }
    }

    // MARK: Checking edits

    /// What saving a value’s edit text unchanged would do to its bytes, which decides whether the app warns before
    /// editing.
    public enum EditCheck: String, Hashable, Sendable {
        /// The bytes come back exactly.
        case exact
        /// The value comes back in the format’s own way of writing it (JSON laid out compactly, MessagePack’s smallest
        /// encodings, a float that was 32-bit written as 64-bit…), so the bytes change though the value reads the same,
        /// or a value the format didn’t read is saved as plain text.
        case rewrites
        /// The edit text can’t hold some of the bytes (they aren’t UTF-8), so saving would lose them; editing in ASCII
        /// keeps every byte.
        case losesBytes
        /// The format can’t write values back.
        case notEditable
    }

    /// What saving `data`’s edit text unchanged would do. Text the format can’t read back counts as saved as plain
    /// Unicode text, the way the app offers to.
    public func editCheck(for data: Data, role: Role = .value) -> EditCheck {
        guard isEditable else { return .notEditable }
        let value = decode(data, role: role)
        guard let text = value.editText else { return .notEditable }
        let saved = (try? encode(text)) ?? Data(text.utf8)
        if saved == data { return .exact }
        let readsAsText = value.failure != nil || self == .unicode || self == .json || self == .markdown || self == .timestamp
        return readsAsText && !RedisTextEscaping.isValidUTF8(data) ? .losesBytes : .rewrites
    }
}
