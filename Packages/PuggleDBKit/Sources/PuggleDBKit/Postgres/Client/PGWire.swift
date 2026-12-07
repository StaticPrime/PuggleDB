import Foundation

// The frontend/backend protocol, version 3.0: every message but the first ones (startup, SSLRequest, CancelRequest)
// is a type byte, a 4-byte big-endian length that counts itself, and the body. Strings are NUL-terminated UTF-8.

/// Builds one message: the type byte, a length filled in at the end, and the body.
struct PGMessageWriter {
    private(set) var bytes: [UInt8]
    private let bodyStart: Int

    /// A typed message, or (with nil) one of the untyped first messages.
    init(_ type: UInt8?, capacity: Int = 64) {
        bytes = []
        bytes.reserveCapacity(capacity + 5)
        if let type { bytes.append(type) }
        bodyStart = bytes.count
        bytes += [0, 0, 0, 0]
    }

    mutating func int8(_ value: UInt8) { bytes.append(value) }

    mutating func int16(_ value: Int16) {
        let raw = UInt16(bitPattern: value)
        bytes += [UInt8(raw >> 8), UInt8(raw & 0xFF)]
    }

    mutating func int32(_ value: Int32) {
        let raw = UInt32(bitPattern: value)
        bytes += [UInt8(raw >> 24), UInt8(raw >> 16 & 0xFF), UInt8(raw >> 8 & 0xFF), UInt8(raw & 0xFF)]
    }

    mutating func string(_ text: String) {
        bytes += text.utf8
        bytes.append(0)
    }

    mutating func raw(_ data: some Sequence<UInt8>) { bytes += data }

    /// The message with its length in place.
    func finished() -> [UInt8] {
        var message = bytes
        let length = UInt32(message.count - bodyStart)
        message[bodyStart] = UInt8(length >> 24)
        message[bodyStart + 1] = UInt8(length >> 16 & 0xFF)
        message[bodyStart + 2] = UInt8(length >> 8 & 0xFF)
        message[bodyStart + 3] = UInt8(length & 0xFF)
        return message
    }
}

/// The messages PuggleDB sends.
enum PGFrontend {
    static let protocolVersion: Int32 = 196_608 // 3.0
    static let sslRequestCode: Int32 = 80_877_103
    static let cancelRequestCode: Int32 = 80_877_102

    /// `StartupMessage`: the protocol version and the parameters, in order.
    static func startup(_ parameters: [(String, String)]) -> [UInt8] {
        var writer = PGMessageWriter(nil, capacity: 128)
        writer.int32(protocolVersion)
        for (name, value) in parameters {
            writer.string(name)
            writer.string(value)
        }
        writer.int8(0)
        return writer.finished()
    }

    /// `SSLRequest`, which the server answers with one byte: `S` to go on with TLS, `N` to go on without.
    static var sslRequest: [UInt8] {
        var writer = PGMessageWriter(nil)
        writer.int32(sslRequestCode)
        return writer.finished()
    }

    /// `CancelRequest`, alone on a connection of its own.
    static func cancelRequest(processID: Int32, secretKey: [UInt8]) -> [UInt8] {
        var writer = PGMessageWriter(nil)
        writer.int32(cancelRequestCode)
        writer.int32(processID)
        writer.raw(secretKey)
        return writer.finished()
    }

    /// `PasswordMessage` with a password (cleartext, MD5 or an IAM token).
    static func password(_ text: String) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "p"))
        writer.string(text)
        return writer.finished()
    }

    /// `SASLInitialResponse`: the chosen mechanism and the client's first message.
    static func saslInitialResponse(mechanism: String, data: [UInt8]) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "p"))
        writer.string(mechanism)
        writer.int32(Int32(data.count))
        writer.raw(data)
        return writer.finished()
    }

    /// Amazon Redshift's answer to a SHA-256 digest request (`d`): the digest and the client's nonce, each after its
    /// length.
    static func digestPassword(digest: [UInt8], clientNonce: [UInt8]) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "d"), capacity: digest.count + clientNonce.count + 8)
        writer.int32(Int32(clamping: digest.count))
        writer.raw(digest)
        writer.int32(Int32(clamping: clientNonce.count))
        writer.raw(clientNonce)
        return writer.finished()
    }

    /// Amazon Redshift's answer to an identity provider token request (`i`): the token, NUL-terminated.
    static func identityProviderToken(_ token: String) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "i"), capacity: token.utf8.count + 1)
        writer.string(token)
        return writer.finished()
    }

    /// `SASLResponse` and `GSSResponse`: the bytes alone.
    static func authenticationData(_ data: [UInt8]) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "p"))
        writer.raw(data)
        return writer.finished()
    }

    static func query(_ sql: String) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "Q"), capacity: sql.utf8.count + 1)
        writer.string(sql)
        return writer.finished()
    }

    /// `Parse` with every parameter's type left for the server to infer.
    static func parse(statement: String, sql: String) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "P"), capacity: sql.utf8.count + statement.utf8.count + 4)
        writer.string(statement)
        writer.string(sql)
        writer.int16(0)
        return writer.finished()
    }

    /// `Bind` with every parameter and every result column in text format; nil is NULL.
    static func bind(portal: String, statement: String, parameters: [String?]) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "B"), capacity: parameters.reduce(16) { $0 + 4 + ($1?.utf8.count ?? 0) })
        writer.string(portal)
        writer.string(statement)
        writer.int16(0)
        writer.int16(Int16(bitPattern: UInt16(clamping: parameters.count)))
        for parameter in parameters {
            if let parameter {
                let bytes = Array(parameter.utf8)
                writer.int32(Int32(clamping: bytes.count))
                writer.raw(bytes)
            } else {
                writer.int32(-1)
            }
        }
        writer.int16(0)
        return writer.finished()
    }

    static func describePortal(_ name: String) -> [UInt8] { describe(UInt8(ascii: "P"), name) }
    static func describeStatement(_ name: String) -> [UInt8] { describe(UInt8(ascii: "S"), name) }

    private static func describe(_ kind: UInt8, _ name: String) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "D"))
        writer.int8(kind)
        writer.string(name)
        return writer.finished()
    }

    /// `Execute`, returning at most `maxRows` rows (0 for all of them).
    static func execute(portal: String, maxRows: Int32) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "E"))
        writer.string(portal)
        writer.int32(maxRows)
        return writer.finished()
    }

    static func closePortal(_ name: String) -> [UInt8] { close(UInt8(ascii: "P"), name) }
    static func closeStatement(_ name: String) -> [UInt8] { close(UInt8(ascii: "S"), name) }

    private static func close(_ kind: UInt8, _ name: String) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "C"))
        writer.int8(kind)
        writer.string(name)
        return writer.finished()
    }

    static let sync: [UInt8] = PGMessageWriter(UInt8(ascii: "S")).finished()
    static let flush: [UInt8] = PGMessageWriter(UInt8(ascii: "H")).finished()
    static let terminate: [UInt8] = PGMessageWriter(UInt8(ascii: "X")).finished()
    static let copyDone: [UInt8] = PGMessageWriter(UInt8(ascii: "c")).finished()

    static func copyData(_ data: some Collection<UInt8>) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "d"), capacity: data.count)
        writer.raw(data)
        return writer.finished()
    }

    static func copyFail(_ reason: String) -> [UInt8] {
        var writer = PGMessageWriter(UInt8(ascii: "f"))
        writer.string(reason)
        return writer.finished()
    }
}

/// What the server asks for while a connection signs in (`Authentication*`).
enum PGAuthenticationRequest: Hashable, Sendable {
    case ok
    case kerberosV5
    case cleartextPassword
    case md5Password(salt: [UInt8])
    case scmCredential
    case gss
    case gssContinue([UInt8])
    case sspi
    case sasl(mechanisms: [String])
    case saslContinue([UInt8])
    case saslFinal([UInt8])
    /// Amazon Redshift's SHA-256 digest of the password (code 13): the hashing algorithm (0 for SHA-256), the salt and
    /// the server's nonce. A body that can't be read is `unknown(13)`.
    case digestPassword(algorithm: Int32, salt: [UInt8], serverNonce: [UInt8])
    /// Amazon Redshift's request for an identity provider's token (code 14).
    case identityProviderToken
    case unknown(Int32)
}

/// One message from the server.
enum PGBackendMessage: Sendable {
    case authentication(PGAuthenticationRequest)
    case backendKeyData(processID: Int32, secretKey: [UInt8])
    case bindComplete
    case closeComplete
    case commandComplete(String)
    case copyData([UInt8])
    case copyDone
    case copyInResponse
    case copyOutResponse
    case copyBothResponse
    case dataRow(PGRow)
    case emptyQueryResponse
    case errorResponse(PGNotice)
    case noticeResponse(PGNotice)
    case notificationResponse(PGNotification)
    case noData
    case parameterDescription([UInt32])
    case parameterStatus(name: String, value: String)
    case parseComplete
    case portalSuspended
    case readyForQuery(PGTransactionStatus)
    case rowDescription([PGColumn])
    case negotiateProtocolVersion(newestMinor: Int32, unrecognized: [String])
    /// A message PuggleDB never asks for (`FunctionCallResponse`), or one it doesn't know.
    case other(type: UInt8)

    /// "ReadyForQuery", for protocol errors.
    var name: String {
        switch self {
        case .authentication: "Authentication"
        case .backendKeyData: "BackendKeyData"
        case .bindComplete: "BindComplete"
        case .closeComplete: "CloseComplete"
        case .commandComplete: "CommandComplete"
        case .copyData: "CopyData"
        case .copyDone: "CopyDone"
        case .copyInResponse: "CopyInResponse"
        case .copyOutResponse: "CopyOutResponse"
        case .copyBothResponse: "CopyBothResponse"
        case .dataRow: "DataRow"
        case .emptyQueryResponse: "EmptyQueryResponse"
        case .errorResponse: "ErrorResponse"
        case .noticeResponse: "NoticeResponse"
        case .notificationResponse: "NotificationResponse"
        case .noData: "NoData"
        case .parameterDescription: "ParameterDescription"
        case .parameterStatus: "ParameterStatus"
        case .parseComplete: "ParseComplete"
        case .portalSuspended: "PortalSuspended"
        case .readyForQuery: "ReadyForQuery"
        case .rowDescription: "RowDescription"
        case .negotiateProtocolVersion: "NegotiateProtocolVersion"
        case .other(let type): "message “\(Character(Unicode.Scalar(type)))”"
        }
    }

    /// Roughly how much memory the message takes, for the inbox's limit.
    var weight: Int {
        switch self {
        case .dataRow(let row): row.reduce(16) { $0 + 16 + ($1?.utf8.count ?? 0) }
        case .copyData(let data): data.count + 16
        default: 64
        }
    }
}

/// The server sent something that breaks the protocol.
struct PGProtocolError: Error, Hashable, Sendable {
    var reason: String

    init(_ reason: String) {
        self.reason = reason
    }
}

/// Splits the bytes the server sends into messages and reads them.
struct PGMessageDecoder {
    /// A message larger than this can't be a real one (a row holds at most a few fields of 1 GB).
    static let maximumLength = Int(Int32.max)

    private var buffer: [UInt8] = []
    private var start = 0

    mutating func append(_ bytes: [UInt8]) {
        if start == buffer.count {
            buffer = bytes
            start = 0
        } else {
            if start > 0, start >= buffer.count / 2 {
                buffer.removeFirst(start)
                start = 0
            }
            buffer += bytes
        }
    }

    /// Bytes received and not yet read as messages.
    var bufferedCount: Int { buffer.count - start }

    /// The next whole message, or nil until more bytes arrive.
    mutating func next() throws(PGProtocolError) -> PGBackendMessage? {
        guard buffer.count - start >= 5 else { return nil }
        let type = buffer[start]
        let length = Int(UInt32(buffer[start + 1]) << 24 | UInt32(buffer[start + 2]) << 16 | UInt32(buffer[start + 3]) << 8 | UInt32(buffer[start + 4]))
        guard length >= 4, length <= Self.maximumLength else { throw PGProtocolError("a message claims to be \(length) bytes long") }
        guard buffer.count - start >= 1 + length else { return nil }
        let bodyStart = start + 5
        let bodyEnd = start + 1 + length
        start = bodyEnd
        return try buffer.withUnsafeBufferPointer { pointer throws(PGProtocolError) -> PGBackendMessage in
            var reader = PGReader(UnsafeBufferPointer(rebasing: pointer[bodyStart..<bodyEnd]))
            return try Self.decode(type, &reader)
        }
    }

    private static func decode(_ type: UInt8, _ reader: inout PGReader) throws(PGProtocolError) -> PGBackendMessage {
        switch type {
        case UInt8(ascii: "R"): return .authentication(try authentication(&reader))
        case UInt8(ascii: "K"):
            let processID = try reader.int32()
            return .backendKeyData(processID: processID, secretKey: reader.rest())
        case UInt8(ascii: "2"): return .bindComplete
        case UInt8(ascii: "3"): return .closeComplete
        case UInt8(ascii: "C"): return .commandComplete(try reader.string())
        case UInt8(ascii: "d"): return .copyData(reader.rest())
        case UInt8(ascii: "c"): return .copyDone
        case UInt8(ascii: "G"): return .copyInResponse
        case UInt8(ascii: "H"): return .copyOutResponse
        case UInt8(ascii: "W"): return .copyBothResponse
        case UInt8(ascii: "D"): return .dataRow(try dataRow(&reader))
        case UInt8(ascii: "I"): return .emptyQueryResponse
        case UInt8(ascii: "E"): return .errorResponse(try notice(&reader))
        case UInt8(ascii: "N"): return .noticeResponse(try notice(&reader))
        case UInt8(ascii: "A"):
            let processID = try reader.int32()
            let channel = try reader.string()
            return .notificationResponse(PGNotification(channel: channel, payload: try reader.string(), processID: processID))
        case UInt8(ascii: "n"): return .noData
        case UInt8(ascii: "t"):
            let count = Int(try reader.int16())
            var types: [UInt32] = []
            types.reserveCapacity(max(count, 0))
            for _ in 0..<max(count, 0) { types.append(UInt32(bitPattern: try reader.int32())) }
            return .parameterDescription(types)
        case UInt8(ascii: "S"):
            let name = try reader.string()
            return .parameterStatus(name: name, value: try reader.string())
        case UInt8(ascii: "1"): return .parseComplete
        case UInt8(ascii: "s"): return .portalSuspended
        case UInt8(ascii: "Z"):
            switch try reader.int8() {
            case UInt8(ascii: "I"): return .readyForQuery(.idle)
            case UInt8(ascii: "T"): return .readyForQuery(.inTransaction)
            case UInt8(ascii: "E"): return .readyForQuery(.failed)
            case let status: throw PGProtocolError("ReadyForQuery has the unknown status \(status)")
            }
        case UInt8(ascii: "T"): return .rowDescription(try rowDescription(&reader))
        case UInt8(ascii: "v"):
            let minor = try reader.int32()
            let count = Int(try reader.int32())
            var names: [String] = []
            for _ in 0..<max(count, 0) { names.append(try reader.string()) }
            return .negotiateProtocolVersion(newestMinor: minor, unrecognized: names)
        default:
            return .other(type: type)
        }
    }

    private static func authentication(_ reader: inout PGReader) throws(PGProtocolError) -> PGAuthenticationRequest {
        let code = try reader.int32()
        switch code {
        case 0: return .ok
        case 2: return .kerberosV5
        case 3: return .cleartextPassword
        case 5: return .md5Password(salt: try reader.bytes(4))
        case 6: return .scmCredential
        case 7: return .gss
        case 8: return .gssContinue(reader.rest())
        case 9: return .sspi
        case 10:
            var mechanisms: [String] = []
            while !reader.isAtEnd {
                let name = try reader.string()
                if name.isEmpty { break }
                mechanisms.append(name)
            }
            return .sasl(mechanisms: mechanisms)
        case 11: return .saslContinue(reader.rest())
        case 12: return .saslFinal(reader.rest())
        case 13:
            var body = reader
            do {
                let algorithm = try body.int32()
                let salt = try body.bytes(Int(try body.int32()))
                let serverNonce = try body.bytes(Int(try body.int32()))
                reader = body
                return .digestPassword(algorithm: algorithm, salt: salt, serverNonce: serverNonce)
            } catch {
                return .unknown(code)
            }
        case 14: return .identityProviderToken
        default: return .unknown(code)
        }
    }

    private static func dataRow(_ reader: inout PGReader) throws(PGProtocolError) -> PGRow {
        let count = Int(try reader.int16())
        var row: PGRow = []
        row.reserveCapacity(max(count, 0))
        for _ in 0..<max(count, 0) {
            let length = Int(try reader.int32())
            if length < 0 {
                row.append(nil)
            } else {
                row.append(try reader.text(length))
            }
        }
        return row
    }

    private static func rowDescription(_ reader: inout PGReader) throws(PGProtocolError) -> [PGColumn] {
        let count = Int(try reader.int16())
        var columns: [PGColumn] = []
        columns.reserveCapacity(max(count, 0))
        for _ in 0..<max(count, 0) {
            let name = try reader.string()
            let table = UInt32(bitPattern: try reader.int32())
            let number = try reader.int16()
            let type = UInt32(bitPattern: try reader.int32())
            _ = try reader.int16() // the type's size
            let modifier = try reader.int32()
            _ = try reader.int16() // the format: always text here
            columns.append(PGColumn(name: name, tableOID: table, columnNumber: number, typeOID: type, typeModifier: modifier))
        }
        return columns
    }

    /// The fields of an ErrorResponse or NoticeResponse.
    static func notice(_ reader: inout PGReader) throws(PGProtocolError) -> PGNotice {
        var fields: [UInt8: String] = [:]
        while !reader.isAtEnd {
            let code = try reader.int8()
            if code == 0 { break }
            fields[code] = try reader.string()
        }
        func field(_ code: Character) -> String? { fields[code.asciiValue ?? 0] }
        return PGNotice(
            severity: field("V") ?? field("S") ?? "ERROR",
            code: field("C") ?? "XX000",
            message: field("M") ?? "The server reported an error without a message.",
            detail: field("D"),
            hint: field("H"),
            position: field("P").flatMap { Int($0) },
            schema: field("s"),
            table: field("t"),
            column: field("c"),
            constraint: field("n"),
            context: field("W"),
            localizedSeverity: field("S"),
            dataType: field("d"),
            internalPosition: field("p").flatMap { Int($0) },
            internalQuery: field("q"),
            file: field("F"),
            line: field("L").flatMap { Int($0) },
            routine: field("R")
        )
    }
}

/// Reads a message's body, checking every length against what's left.
struct PGReader {
    private let bytes: UnsafeBufferPointer<UInt8>
    private var offset = 0

    init(_ bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
    }

    var isAtEnd: Bool { offset >= bytes.count }

    mutating func int8() throws(PGProtocolError) -> UInt8 {
        guard offset < bytes.count else { throw PGProtocolError("a message ended early") }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func int16() throws(PGProtocolError) -> Int16 {
        guard offset + 2 <= bytes.count else { throw PGProtocolError("a message ended early") }
        defer { offset += 2 }
        return Int16(bitPattern: UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1]))
    }

    mutating func int32() throws(PGProtocolError) -> Int32 {
        guard offset + 4 <= bytes.count else { throw PGProtocolError("a message ended early") }
        defer { offset += 4 }
        return Int32(bitPattern: UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3]))
    }

    mutating func bytes(_ count: Int) throws(PGProtocolError) -> [UInt8] {
        guard count >= 0, offset + count <= bytes.count else { throw PGProtocolError("a message ended early") }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    /// `count` bytes as UTF-8 text (what isn't valid UTF-8 shows as U+FFFD).
    mutating func text(_ count: Int) throws(PGProtocolError) -> String {
        guard count >= 0, offset + count <= bytes.count else { throw PGProtocolError("a message ended early") }
        defer { offset += count }
        return String(decoding: UnsafeBufferPointer(rebasing: bytes[offset..<offset + count]), as: UTF8.self)
    }

    /// A NUL-terminated string.
    mutating func string() throws(PGProtocolError) -> String {
        guard let end = bytes[offset...].firstIndex(of: 0) else { throw PGProtocolError("a string has no end") }
        defer { offset = end + 1 }
        return String(decoding: UnsafeBufferPointer(rebasing: bytes[offset..<end]), as: UTF8.self)
    }

    mutating func rest() -> [UInt8] {
        defer { offset = bytes.count }
        return Array(bytes[offset...])
    }
}
