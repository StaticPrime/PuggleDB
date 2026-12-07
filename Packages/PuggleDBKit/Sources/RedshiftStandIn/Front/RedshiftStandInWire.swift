import Foundation

// PostgreSQL's frontend/backend protocol 3.0, which Redshift speaks with a few additions: every message but the first
// ones a client sends (the startup message, SSLRequest, GSSENCRequest, CancelRequest) is a type byte, a 4-byte
// big-endian length that counts itself, and the body. Strings are NUL-terminated UTF-8.

/// One protocol message: its type byte (0 for the untyped first messages) and its body.
struct RedshiftStandInWireMessage: Sendable, Hashable {
    var type: UInt8
    var body: [UInt8]

    init(_ type: UInt8, _ body: [UInt8] = []) {
        self.type = type
        self.body = body
    }

    init(_ type: Character, _ body: [UInt8] = []) {
        self.init(type.asciiValue ?? 0, body)
    }

    /// The message as it goes on the wire.
    var bytes: [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(body.count + 5)
        if type != 0 { bytes.append(type) }
        let length = UInt32(body.count + 4)
        bytes += [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)]
        bytes += body
        return bytes
    }

    /// The type as a character, for matching ("T", "D").
    var kind: Character { Character(UnicodeScalar(type)) }
}

/// The codes of the untyped first messages, in place of a protocol version.
enum RedshiftStandInRequestCode {
    static let protocol30: Int32 = 196_608
    static let sslRequest: Int32 = 80_877_103
    static let gssEncryptionRequest: Int32 = 80_877_104
    static let cancelRequest: Int32 = 80_877_102
}

/// Builds a message body.
struct RedshiftStandInWireWriter {
    private(set) var bytes: [UInt8] = []

    init() {}

    mutating func int8(_ value: UInt8) { bytes.append(value) }

    mutating func int16(_ value: Int16) {
        let raw = UInt16(bitPattern: value)
        bytes += [UInt8(raw >> 8), UInt8(raw & 0xFF)]
    }

    mutating func uint16(_ value: UInt16) { int16(Int16(bitPattern: value)) }

    mutating func int32(_ value: Int32) {
        let raw = UInt32(bitPattern: value)
        bytes += [UInt8(raw >> 24), UInt8(raw >> 16 & 0xFF), UInt8(raw >> 8 & 0xFF), UInt8(raw & 0xFF)]
    }

    mutating func uint32(_ value: UInt32) { int32(Int32(bitPattern: value)) }

    /// A NUL-terminated string.
    mutating func string(_ text: String) {
        bytes += text.utf8
        bytes.append(0)
    }

    mutating func raw(_ data: some Sequence<UInt8>) { bytes += data }

    func message(_ type: Character) -> RedshiftStandInWireMessage {
        RedshiftStandInWireMessage(type, bytes)
    }
}

/// Reads a message body, failing on anything cut short.
struct RedshiftStandInWireReader {
    let bytes: [UInt8]
    private(set) var offset = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var remaining: Int { bytes.count - offset }
    var isAtEnd: Bool { offset >= bytes.count }

    mutating func int8() throws(RedshiftStandInWireError) -> UInt8 {
        try need(1)
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func int16() throws(RedshiftStandInWireError) -> Int16 {
        try need(2)
        defer { offset += 2 }
        return Int16(bitPattern: UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1]))
    }

    mutating func int32() throws(RedshiftStandInWireError) -> Int32 {
        try need(4)
        defer { offset += 4 }
        let raw = UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
        return Int32(bitPattern: raw)
    }

    mutating func uint32() throws(RedshiftStandInWireError) -> UInt32 {
        UInt32(bitPattern: try int32())
    }

    /// A NUL-terminated string.
    mutating func string() throws(RedshiftStandInWireError) -> String {
        guard let end = bytes[offset...].firstIndex(of: 0) else { throw RedshiftStandInWireError("a string isn’t ended") }
        defer { offset = end + 1 }
        return String(decoding: bytes[offset..<end], as: UTF8.self)
    }

    mutating func take(_ count: Int) throws(RedshiftStandInWireError) -> [UInt8] {
        guard count >= 0 else { throw RedshiftStandInWireError("a length is negative") }
        try need(count)
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    mutating func rest() -> [UInt8] {
        defer { offset = bytes.count }
        return Array(bytes[min(offset, bytes.count)...])
    }

    private func need(_ count: Int) throws(RedshiftStandInWireError) {
        guard remaining >= count else { throw RedshiftStandInWireError("a message is shorter than its fields") }
    }
}

/// A message that breaks the protocol, in a phrase.
struct RedshiftStandInWireError: Error, CustomStringConvertible, Sendable {
    var description: String

    init(_ description: String) {
        self.description = description
    }
}

// MARK: Messages

/// One column of a RowDescription. At protocol level 1 and above Redshift adds, after PostgreSQL's seven fields, the
/// column's schema, table, column and catalog names and a 16-bit set of flags.
struct RedshiftStandInFieldDescription: Sendable, Hashable {
    var name: String
    var tableOID: UInt32
    var columnNumber: Int16
    var typeOID: UInt32
    var typeSize: Int16
    var typeModifier: Int32
    var format: Int16
    var schemaName = ""
    var tableName = ""
    var columnName = ""
    var catalogName = ""
    var flags: UInt16 = 0

    /// Flags of the extended RowDescription.
    enum Flag {
        /// The column is NOT NULL: Redshift's own driver reads a set bit 0 as "no nulls".
        static let notNull: UInt16 = 1 << 0
        /// Case-sensitive, at protocol level 3 only.
        static let caseSensitive: UInt16 = 1 << 1
        static let autoIncrement: UInt16 = 1 << 4
        static let readOnly: UInt16 = 1 << 8
        static let searchable: UInt16 = 1 << 12
    }
}

/// The fields of an ErrorResponse or NoticeResponse, by their one-letter codes, in order.
struct RedshiftStandInWireNotice: Sendable, Hashable {
    var fields: [(code: UInt8, value: String)]

    init(fields: [(code: UInt8, value: String)]) {
        self.fields = fields
    }

    /// A message with the usual fields: severity ("ERROR", "FATAL", "INFO"), SQLSTATE and text.
    init(severity: String, code: String, message: String, detail: String? = nil, hint: String? = nil, position: Int? = nil) {
        var fields: [(code: UInt8, value: String)] = [(UInt8(ascii: "S"), severity), (UInt8(ascii: "C"), code), (UInt8(ascii: "M"), message)]
        if let detail { fields.append((UInt8(ascii: "D"), detail)) }
        if let hint { fields.append((UInt8(ascii: "H"), hint)) }
        if let position { fields.append((UInt8(ascii: "P"), String(position))) }
        self.fields = fields
    }

    init(body: [UInt8]) throws(RedshiftStandInWireError) {
        var reader = RedshiftStandInWireReader(body)
        var fields: [(code: UInt8, value: String)] = []
        while true {
            let code = try reader.int8()
            if code == 0 { break }
            fields.append((code, try reader.string()))
        }
        self.fields = fields
    }

    func value(_ code: Character) -> String? {
        let byte = code.asciiValue ?? 0
        return fields.first { $0.code == byte }?.value
    }

    mutating func set(_ code: Character, _ value: String?) {
        let byte = code.asciiValue ?? 0
        if let value {
            if let index = fields.firstIndex(where: { $0.code == byte }) {
                fields[index].value = value
            } else {
                fields.append((byte, value))
            }
        } else {
            fields.removeAll { $0.code == byte }
        }
    }

    var severity: String { value("S") ?? "" }
    var sqlState: String { value("C") ?? "" }
    var message: String { value("M") ?? "" }

    var body: [UInt8] {
        var writer = RedshiftStandInWireWriter()
        for field in fields {
            writer.int8(field.code)
            writer.string(field.value)
        }
        writer.int8(0)
        return writer.bytes
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fields.map(\.code) == rhs.fields.map(\.code) && lhs.fields.map(\.value) == rhs.fields.map(\.value)
    }

    func hash(into hasher: inout Hasher) {
        for field in fields {
            hasher.combine(field.code)
            hasher.combine(field.value)
        }
    }
}

/// The messages the stand-in builds and reads.
enum RedshiftStandInWire {
    // MARK: To clients

    static func authentication(_ code: Int32, _ data: [UInt8] = []) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.int32(code)
        writer.raw(data)
        return writer.message("R")
    }

    static let authenticationOK = authentication(0)

    static func parameterStatus(_ name: String, _ value: String) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.string(name)
        writer.string(value)
        return writer.message("S")
    }

    static func backendKeyData(processID: Int32, key: [UInt8]) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.int32(processID)
        writer.raw(key)
        return writer.message("K")
    }

    static func readyForQuery(_ status: UInt8) -> RedshiftStandInWireMessage {
        RedshiftStandInWireMessage("Z", [status])
    }

    static func error(_ notice: RedshiftStandInWireNotice) -> RedshiftStandInWireMessage {
        RedshiftStandInWireMessage("E", notice.body)
    }

    static func notice(_ notice: RedshiftStandInWireNotice) -> RedshiftStandInWireMessage {
        RedshiftStandInWireMessage("N", notice.body)
    }

    static func commandComplete(_ tag: String) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.string(tag)
        return writer.message("C")
    }

    static let emptyQueryResponse = RedshiftStandInWireMessage("I")
    static let parseComplete = RedshiftStandInWireMessage("1")
    static let bindComplete = RedshiftStandInWireMessage("2")
    static let closeComplete = RedshiftStandInWireMessage("3")
    static let noData = RedshiftStandInWireMessage("n")
    static let portalSuspended = RedshiftStandInWireMessage("s")

    static func parameterDescription(_ types: [UInt32]) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.int16(Int16(clamping: types.count))
        for type in types { writer.uint32(type) }
        return writer.message("t")
    }

    /// RowDescription; at `level` 1 and above, with Redshift's extended fields.
    static func rowDescription(_ fields: [RedshiftStandInFieldDescription], level: Int) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.int16(Int16(clamping: fields.count))
        for field in fields {
            writer.string(field.name)
            writer.uint32(field.tableOID)
            writer.int16(field.columnNumber)
            writer.uint32(field.typeOID)
            writer.int16(field.typeSize)
            writer.int32(field.typeModifier)
            writer.int16(field.format)
            if level >= 1 {
                writer.string(field.schemaName)
                writer.string(field.tableName)
                writer.string(field.columnName)
                writer.string(field.catalogName)
                writer.uint16(level >= 3 ? field.flags : field.flags & ~RedshiftStandInFieldDescription.Flag.caseSensitive)
            }
        }
        return writer.message("T")
    }

    static func dataRow(_ values: [[UInt8]?]) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.int16(Int16(clamping: values.count))
        for value in values {
            if let value {
                writer.int32(Int32(clamping: value.count))
                writer.raw(value)
            } else {
                writer.int32(-1)
            }
        }
        return writer.message("D")
    }

    // MARK: To the PostgreSQL server

    static func startup(_ parameters: [(String, String)]) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.int32(RedshiftStandInRequestCode.protocol30)
        for (name, value) in parameters {
            writer.string(name)
            writer.string(value)
        }
        writer.int8(0)
        return RedshiftStandInWireMessage(0, writer.bytes)
    }

    static func cancelRequest(processID: Int32, key: [UInt8]) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.int32(RedshiftStandInRequestCode.cancelRequest)
        writer.int32(processID)
        writer.raw(key)
        return RedshiftStandInWireMessage(0, writer.bytes)
    }

    static func password(_ text: String) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.string(text)
        return writer.message("p")
    }

    static func saslInitialResponse(mechanism: String, data: [UInt8]) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.string(mechanism)
        writer.int32(Int32(data.count))
        writer.raw(data)
        return writer.message("p")
    }

    static func query(_ sql: String) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.string(sql)
        return writer.message("Q")
    }

    static func parse(name: String, sql: String, parameterTypes: [UInt32]) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.string(name)
        writer.string(sql)
        writer.int16(Int16(clamping: parameterTypes.count))
        for type in parameterTypes { writer.uint32(type) }
        return writer.message("P")
    }

    static func bind(portal: String, statement: String) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.string(portal)
        writer.string(statement)
        writer.int16(0)
        writer.int16(0)
        writer.int16(0)
        return writer.message("B")
    }

    static func describe(_ kind: Character, name: String) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.int8(kind.asciiValue ?? 0)
        writer.string(name)
        return writer.message("D")
    }

    static func execute(portal: String, maxRows: Int32 = 0) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.string(portal)
        writer.int32(maxRows)
        return writer.message("E")
    }

    static func close(_ kind: Character, name: String) -> RedshiftStandInWireMessage {
        var writer = RedshiftStandInWireWriter()
        writer.int8(kind.asciiValue ?? 0)
        writer.string(name)
        return writer.message("C")
    }

    static let sync = RedshiftStandInWireMessage("S")
    static let flush = RedshiftStandInWireMessage("H")
    static let terminate = RedshiftStandInWireMessage("X")

    // MARK: Reading

    /// The parameters of a startup message's body, after its protocol version, in order.
    static func startupParameters(_ body: [UInt8]) throws(RedshiftStandInWireError) -> [(String, String)] {
        var reader = RedshiftStandInWireReader(body)
        _ = try reader.int32()
        var parameters: [(String, String)] = []
        while !reader.isAtEnd {
            let name = try reader.string()
            if name.isEmpty { break }
            parameters.append((name, try reader.string()))
        }
        return parameters
    }

    static func rowDescription(body: [UInt8]) throws(RedshiftStandInWireError) -> [RedshiftStandInFieldDescription] {
        var reader = RedshiftStandInWireReader(body)
        let count = Int(try reader.int16())
        var fields: [RedshiftStandInFieldDescription] = []
        fields.reserveCapacity(max(count, 0))
        for _ in 0..<max(count, 0) {
            fields.append(RedshiftStandInFieldDescription(name: try reader.string(), tableOID: try reader.uint32(), columnNumber: try reader.int16(),
                                                          typeOID: try reader.uint32(), typeSize: try reader.int16(),
                                                          typeModifier: try reader.int32(), format: try reader.int16()))
        }
        return fields
    }

    /// A DataRow's values, NULL as nil.
    static func dataRow(body: [UInt8]) throws(RedshiftStandInWireError) -> [[UInt8]?] {
        var reader = RedshiftStandInWireReader(body)
        let count = Int(try reader.int16())
        var values: [[UInt8]?] = []
        values.reserveCapacity(max(count, 0))
        for _ in 0..<max(count, 0) {
            let length = try reader.int32()
            values.append(length < 0 ? nil : try reader.take(Int(length)))
        }
        return values
    }

    static func string(body: [UInt8]) -> String {
        var reader = RedshiftStandInWireReader(body)
        return (try? reader.string()) ?? String(decoding: body, as: UTF8.self)
    }
}
