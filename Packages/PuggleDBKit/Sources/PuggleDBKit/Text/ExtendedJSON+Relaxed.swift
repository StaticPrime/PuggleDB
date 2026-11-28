import Foundation

extension ExtendedJSON {
    /// One document as Extended JSON, the way exports write it.
    ///
    /// Relaxed Extended JSON writes plain JSON where a reader can't mistake the type: Int32, Int64 and finite doubles
    /// are JSON numbers (a double always keeps a decimal point or an exponent), and a date from 1970 to 9999 is
    /// `{"$date": "2024-03-01T12:00:00.000Z"}`. Everything else is wrapped as in canonical Extended JSON, which wraps
    /// every value with its type. Relaxed text reads back with the same values, but an Int64 small enough for an
    /// Int32 comes back as an Int32.
    ///
    /// Pretty text puts each field and array item on its own line, indented two spaces; type wrappers such as
    /// `{"$oid": "…"}` stay on one line. Compact canonical text is exactly `canonicalString(_:)`.
    public static func string(_ document: BSONDocument, relaxed: Bool, pretty: Bool) -> String {
        var writer = ExtendedJSONWriter(relaxed: relaxed, pretty: pretty)
        writer.write(.document(document))
        return writer.text
    }

    /// One value as Extended JSON, as `string(_:relaxed:pretty:)` writes a document's values.
    public static func string(_ value: BSONValue, relaxed: Bool, pretty: Bool) -> String {
        var writer = ExtendedJSONWriter(relaxed: relaxed, pretty: pretty)
        writer.write(value)
        return writer.text
    }
}

/// Writes Extended JSON v2, relaxed or canonical, as UTF-8 bytes, so an export appends a document's text to its file
/// without making a `String` of it first.
struct ExtendedJSONWriter {
    let relaxed: Bool
    let pretty: Bool
    private(set) var bytes: [UInt8] = []
    /// Indentation levels: where the value being written sits.
    private var depth: Int
    /// Inside a type wrapper, where containers stay on one line (a code-with-scope's scope).
    private var inline = 0

    /// - Parameter depth: the indentation the first value starts at, for documents inside an export's array.
    init(relaxed: Bool, pretty: Bool, depth: Int = 0) {
        self.relaxed = relaxed
        self.pretty = pretty
        self.depth = depth
    }

    var text: String { String(decoding: bytes, as: UTF8.self) }

    /// Empties the bytes written, keeping their storage, to write the next document.
    mutating func reset() {
        bytes.removeAll(keepingCapacity: true)
    }

    mutating func write(_ value: BSONValue) {
        switch value {
        case .document(let document): writeDocument(document)
        case .array(let elements): writeArray(elements)
        case .string(let string): writeString(string)
        case .bool(let bool): append(bool ? "true" : "false")
        case .null: append("null")
        case .int32(let int):
            if relaxed { append(String(int)) } else { wrapped("$numberInt", string: String(int)) }
        case .int64(let int):
            if relaxed { append(String(int)) } else { wrapped("$numberLong", string: String(int)) }
        case .double(let double):
            if relaxed, double.isFinite { append(ExtendedJSON.doubleString(double)) } else { wrapped("$numberDouble", string: ExtendedJSON.doubleString(double)) }
        case .decimal128(let decimal):
            wrapped("$numberDecimal", string: decimal.description)
        case .objectId(let id):
            wrapped("$oid", string: id.hex)
        case .date(let date):
            // Relaxed dates are ISO 8601 from 1970 to 9999, the range the format and its readers agree on.
            if relaxed, date.millisecondsSinceEpoch >= 0, let iso = date.iso8601String {
                wrapped("$date", string: iso)
            } else {
                openWrapper("$date")
                wrapped("$numberLong", string: String(date.millisecondsSinceEpoch))
                append("}")
            }
        case .binary(let binary):
            let subtype = String(binary.subtype, radix: 16)
            openWrapper("$binary")
            append("{")
            writeKey("base64")
            writeString(binary.data.base64EncodedString())
            separator()
            writeKey("subType")
            writeString(subtype.count == 1 ? "0" + subtype : subtype)
            append("}}")
        case .regex(let regex):
            openWrapper("$regularExpression")
            append("{")
            writeKey("pattern")
            writeString(regex.pattern)
            separator()
            writeKey("options")
            writeString(regex.options)
            append("}}")
        case .timestamp(let timestamp):
            openWrapper("$timestamp")
            append("{")
            writeKey("t")
            append(String(timestamp.seconds))
            separator()
            writeKey("i")
            append(String(timestamp.increment))
            append("}}")
        case .javascript(let code):
            wrapped("$code", string: code)
        case .javascriptWithScope(let code, let scope):
            append("{")
            writeKey("$code")
            writeString(code)
            separator()
            writeKey("$scope")
            inline += 1
            writeDocument(scope)
            inline -= 1
            append("}")
        case .symbol(let symbol):
            wrapped("$symbol", string: symbol)
        case .dbPointer(let namespace, let id):
            openWrapper("$dbPointer")
            append("{")
            writeKey("$ref")
            writeString(namespace)
            separator()
            writeKey("$id")
            wrapped("$oid", string: id.hex)
            append("}}")
        case .minKey:
            openWrapper("$minKey")
            append("1}")
        case .maxKey:
            openWrapper("$maxKey")
            append("1}")
        case .undefined:
            openWrapper("$undefined")
            append("true}")
        }
    }

    // MARK: Containers

    private var expands: Bool { pretty && inline == 0 }

    private mutating func writeDocument(_ document: BSONDocument) {
        guard !document.isEmpty else {
            append("{}")
            return
        }
        append("{")
        depth += 1
        for (index, element) in document.enumerated() {
            if index > 0 { append(",") }
            if expands { newline() } else if pretty, index > 0 { append(" ") }
            writeKey(element.key)
            write(element.value)
        }
        depth -= 1
        if expands { newline() }
        append("}")
    }

    private mutating func writeArray(_ elements: [BSONValue]) {
        guard !elements.isEmpty else {
            append("[]")
            return
        }
        append("[")
        depth += 1
        for (index, element) in elements.enumerated() {
            if index > 0 { append(",") }
            if expands { newline() } else if pretty, index > 0 { append(" ") }
            write(element)
        }
        depth -= 1
        if expands { newline() }
        append("]")
    }

    private mutating func newline() {
        bytes.append(UInt8(ascii: "\n"))
        for _ in 0..<depth {
            bytes.append(UInt8(ascii: " "))
            bytes.append(UInt8(ascii: " "))
        }
    }

    // MARK: Wrappers

    /// `{"$key": "text"}`.
    private mutating func wrapped(_ key: String, string: String) {
        openWrapper(key)
        writeString(string)
        append("}")
    }

    /// `{"$key": `, ready for the wrapped value and the closing brace.
    private mutating func openWrapper(_ key: String) {
        append("{")
        writeKey(key)
    }

    private mutating func writeKey(_ key: String) {
        writeString(key)
        append(pretty ? ": " : ":")
    }

    private mutating func separator() {
        append(pretty ? ", " : ",")
    }

    // MARK: Text

    private mutating func append(_ text: String) {
        bytes.append(contentsOf: text.utf8)
    }

    /// A JSON string literal: quotes, backslashes and control characters escaped as `ExtendedJSON.jsonString`
    /// escapes them, everything else as it is. UTF-8 continuation bytes are never below 0x80, so escaping byte by
    /// byte never splits a character.
    private mutating func writeString(_ string: String) {
        bytes.append(UInt8(ascii: "\""))
        for byte in string.utf8 {
            switch byte {
            case UInt8(ascii: "\""): bytes.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "\"")])
            case UInt8(ascii: "\\"): bytes.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "\\")])
            case UInt8(ascii: "\n"): bytes.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "n")])
            case UInt8(ascii: "\r"): bytes.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "r")])
            case UInt8(ascii: "\t"): bytes.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "t")])
            case 0x08: bytes.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "b")])
            case 0x0C: bytes.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "f")])
            case 0..<0x20:
                bytes.append(contentsOf: "\\u00".utf8)
                bytes.append(Self.hexDigits[Int(byte >> 4)])
                bytes.append(Self.hexDigits[Int(byte & 0x0F)])
            default:
                bytes.append(byte)
            }
        }
        bytes.append(UInt8(ascii: "\""))
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
}
