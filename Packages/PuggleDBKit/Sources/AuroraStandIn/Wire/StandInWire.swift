import CryptoKit
import Foundation

// The pieces of MySQL’s client/server protocol the stand-in speaks on both of its sides: to clients as a server, and to
// the MySQL servers behind it as a client. They’re written from the protocol’s documentation, independently of the
// Kit’s own MySQL client, so the stand-in also checks that client.

// MARK: Capabilities

/// The capability flags of MySQL’s protocol that the stand-in reads, sets or strips.
struct StandInCapabilities: OptionSet, Hashable, Sendable {
    let rawValue: UInt32

    init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    static let longPassword = StandInCapabilities(rawValue: 0x0000_0001)
    static let foundRows = StandInCapabilities(rawValue: 0x0000_0002)
    static let longFlag = StandInCapabilities(rawValue: 0x0000_0004)
    static let connectWithDatabase = StandInCapabilities(rawValue: 0x0000_0008)
    static let compress = StandInCapabilities(rawValue: 0x0000_0020)
    static let localFiles = StandInCapabilities(rawValue: 0x0000_0080)
    static let protocol41 = StandInCapabilities(rawValue: 0x0000_0200)
    static let ssl = StandInCapabilities(rawValue: 0x0000_0800)
    static let transactions = StandInCapabilities(rawValue: 0x0000_2000)
    static let secureConnection = StandInCapabilities(rawValue: 0x0000_8000)
    static let multiStatements = StandInCapabilities(rawValue: 0x0001_0000)
    static let multiResults = StandInCapabilities(rawValue: 0x0002_0000)
    static let psMultiResults = StandInCapabilities(rawValue: 0x0004_0000)
    static let pluginAuth = StandInCapabilities(rawValue: 0x0008_0000)
    static let connectAttributes = StandInCapabilities(rawValue: 0x0010_0000)
    static let lengthEncodedAuthData = StandInCapabilities(rawValue: 0x0020_0000)
    static let expiredPasswords = StandInCapabilities(rawValue: 0x0040_0000)
    static let sessionTrack = StandInCapabilities(rawValue: 0x0080_0000)
    static let deprecateEOF = StandInCapabilities(rawValue: 0x0100_0000)
    static let zstdCompression = StandInCapabilities(rawValue: 0x0400_0000)
    static let queryAttributes = StandInCapabilities(rawValue: 0x0800_0000)
    static let multiFactorAuthentication = StandInCapabilities(rawValue: 0x1000_0000)
    static let verifyServerCertificate = StandInCapabilities(rawValue: 0x4000_0000)
    static let rememberOptions = StandInCapabilities(rawValue: 0x8000_0000)

    /// What the stand-in’s own client asks for: protocol 4.1 with plug-in sign-in, connection attributes, several
    /// statements and results, and transactions.
    static let clientDefault: StandInCapabilities = [
        .longPassword, .longFlag, .protocol41, .transactions, .secureConnection, .multiStatements, .multiResults, .psMultiResults,
        .pluginAuth, .connectAttributes, .lengthEncodedAuthData,
    ]
}

// MARK: Commands and plug-ins

/// The command bytes the stand-in looks at.
enum StandInCommand {
    static let quit: UInt8 = 0x01
    static let initDatabase: UInt8 = 0x02
    static let query: UInt8 = 0x03
    static let ping: UInt8 = 0x0E
    static let changeUser: UInt8 = 0x11
    static let statementPrepare: UInt8 = 0x16
    static let statementExecute: UInt8 = 0x17
    static let statementClose: UInt8 = 0x19
    static let resetConnection: UInt8 = 0x1F
}

/// The authentication plug-ins the stand-in knows by name.
enum StandInAuthPlugin {
    static let nativePassword = "mysql_native_password"
    static let cachingSHA2 = "caching_sha2_password"
    static let clearPassword = "mysql_clear_password"
}

// MARK: Errors

/// Why a packet couldn’t be read: it ended early or wasn’t what was expected.
struct StandInWireError: Error, Hashable, Sendable, CustomStringConvertible {
    var message: String

    init(_ message: String) {
        self.message = message
    }

    var description: String { message }
}

/// An error packet (ERR): MySQL’s error number, its SQLSTATE and its message.
struct StandInServerError: Error, Hashable, Sendable, CustomStringConvertible {
    var code: UInt16
    var sqlState: String
    var message: String

    init(code: UInt16, sqlState: String = "HY000", message: String) {
        self.code = code
        self.sqlState = sqlState
        self.message = message
    }

    /// Reads an ERR payload (0xFF, the number, `#` and the SQLSTATE, the message); nil for any other payload.
    init?(payload: [UInt8]) {
        guard payload.first == 0xFF, payload.count >= 3 else { return nil }
        code = UInt16(payload[1]) | UInt16(payload[2]) << 8
        var rest = payload[3...]
        if rest.first == UInt8(ascii: "#"), rest.count >= 6 {
            sqlState = String(decoding: rest.dropFirst().prefix(5), as: UTF8.self)
            rest = rest.dropFirst(6)
        } else {
            sqlState = "HY000"
        }
        message = String(decoding: rest, as: UTF8.self)
    }

    /// The ERR payload, in protocol 4.1’s form.
    var payload: [UInt8] {
        var writer = StandInWriter()
        writer.byte(0xFF)
        writer.uint16(code)
        writer.byte(UInt8(ascii: "#"))
        writer.append(Array(sqlState.utf8.prefix(5)))
        writer.append(Array(message.utf8))
        return writer.bytes
    }

    /// "ERROR 1045 (28000): Access denied…", as MySQL prints errors.
    var description: String { "ERROR \(code) (\(sqlState)): \(message)" }

    // MARK: The errors the stand-in sends itself

    /// 1045: what MySQL and Aurora say for any refused sign-in, whatever the reason.
    static func accessDenied(user: String, host: String, usedPassword: Bool) -> StandInServerError {
        StandInServerError(code: 1045, sqlState: "28000",
                           message: "Access denied for user '\(user)'@'\(host)' (using password: \(usedPassword ? "YES" : "NO"))")
    }

    /// 3159: a connection without TLS while `require_secure_transport` is on.
    static let insecureTransport = StandInServerError(
        code: 3159, sqlState: "HY000", message: "Connections using insecure transport are prohibited while --require_secure_transport=ON.")

    /// 1290: Aurora’s error for a write on a reader.
    static let readOnly = StandInServerError(
        code: 1290, sqlState: "HY000", message: "The MySQL server is running with the --read-only option so it cannot execute this statement")
}

/// The connection ended, or was ended, before a whole packet arrived.
struct StandInConnectionClosed: Error, Hashable, Sendable, CustomStringConvertible {
    var description: String { "The connection was closed." }
}

/// Nothing arrived in time.
struct StandInTimeout: Error, Hashable, Sendable, CustomStringConvertible {
    var description: String { "The other side didn’t answer in time." }
}

// MARK: Packets

/// One packet of MySQL’s protocol: a sequence number and a payload of at most 16 MiB − 1 bytes (longer payloads take
/// several packets, the last one shorter than that).
struct StandInPacket: Hashable, Sendable {
    /// The longest payload one packet carries; a packet this long is followed by another of the same payload.
    static let maxPayload = 0xFF_FFFF

    var sequence: UInt8
    var payload: [UInt8]

    init(sequence: UInt8, payload: [UInt8]) {
        self.sequence = sequence
        self.payload = payload
    }

    /// The packet as it goes on the wire: the payload’s length in three bytes (little-endian), the sequence number,
    /// the payload.
    var bytes: [UInt8] {
        let count = payload.count
        return [UInt8(truncatingIfNeeded: count), UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count >> 16), sequence] + payload
    }

    /// Whether the payload goes on in the next packet.
    var continues: Bool { payload.count == Self.maxPayload }

    /// Whether it’s an OK packet (0x00, or 0xFE ending a result set when EOF packets are deprecated, at least 7 bytes).
    var isOK: Bool { payload.first == 0x00 || (payload.first == 0xFE && payload.count >= 7) }

    /// Whether it’s an error packet.
    var isError: Bool { payload.first == 0xFF }

    /// Whether it’s an old-style EOF packet (0xFE and fewer than 9 bytes).
    var isEOF: Bool { payload.first == 0xFE && payload.count < 9 }
}

/// Reads a payload’s fields in order. Every read throws `StandInWireError` when the payload ends first.
struct StandInReader {
    let bytes: [UInt8]
    private(set) var offset = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var remaining: Int { bytes.count - offset }
    var isAtEnd: Bool { offset >= bytes.count }

    mutating func byte() throws(StandInWireError) -> UInt8 {
        guard offset < bytes.count else { throw StandInWireError("The packet ended early.") }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func bytes(_ count: Int) throws(StandInWireError) -> [UInt8] {
        guard count >= 0, offset + count <= bytes.count else { throw StandInWireError("The packet ended early.") }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    /// An unsigned little-endian integer of `count` bytes (1 to 8).
    mutating func integer(_ count: Int) throws(StandInWireError) -> UInt64 {
        let raw = try bytes(count)
        var value: UInt64 = 0
        for (index, byte) in raw.enumerated() {
            value |= UInt64(byte) << (8 * UInt64(index))
        }
        return value
    }

    mutating func uint16() throws(StandInWireError) -> UInt16 { UInt16(try integer(2)) }
    mutating func uint32() throws(StandInWireError) -> UInt32 { UInt32(try integer(4)) }

    /// The bytes up to the next NUL, which is read too.
    mutating func nulTerminated() throws(StandInWireError) -> [UInt8] {
        guard let end = bytes[offset...].firstIndex(of: 0) else { throw StandInWireError("A string in the packet has no NUL at its end.") }
        defer { offset = end + 1 }
        return Array(bytes[offset..<end])
    }

    /// The bytes up to the next NUL (read too), or to the end when there’s none.
    mutating func nulTerminatedOrRest() -> [UInt8] {
        if let end = bytes[offset...].firstIndex(of: 0) {
            defer { offset = end + 1 }
            return Array(bytes[offset..<end])
        }
        return rest()
    }

    /// A length-encoded integer; nil for 0xFB, which stands for NULL in a row.
    mutating func lengthEncodedInteger() throws(StandInWireError) -> UInt64? {
        let first = try byte()
        switch first {
        case 0xFB: return nil
        case 0xFC: return try integer(2)
        case 0xFD: return try integer(3)
        case 0xFE: return try integer(8)
        case 0xFF: throw StandInWireError("0xFF doesn’t start a length-encoded integer.")
        default: return UInt64(first)
        }
    }

    /// A length-encoded string’s bytes; nil for NULL.
    mutating func lengthEncodedBytes() throws(StandInWireError) -> [UInt8]? {
        guard let length = try lengthEncodedInteger() else { return nil }
        guard length <= UInt64(remaining) else { throw StandInWireError("The packet ended early.") }
        return try bytes(Int(length))
    }

    /// Everything left.
    mutating func rest() -> [UInt8] {
        defer { offset = bytes.count }
        return offset < bytes.count ? Array(bytes[offset...]) : []
    }

    mutating func skip(_ count: Int) throws(StandInWireError) {
        _ = try bytes(count)
    }
}

/// Builds a payload field by field.
struct StandInWriter {
    private(set) var bytes: [UInt8] = []

    init() {}

    mutating func byte(_ value: UInt8) { bytes.append(value) }
    mutating func append(_ value: [UInt8]) { bytes.append(contentsOf: value) }
    mutating func append(_ value: ArraySlice<UInt8>) { bytes.append(contentsOf: value) }
    mutating func zeros(_ count: Int) { bytes.append(contentsOf: repeatElement(0, count: count)) }

    /// An unsigned integer in `count` little-endian bytes.
    mutating func integer(_ value: UInt64, _ count: Int) {
        for index in 0..<count {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))))
        }
    }

    mutating func uint16(_ value: UInt16) { integer(UInt64(value), 2) }
    mutating func uint32(_ value: UInt32) { integer(UInt64(value), 4) }

    mutating func nulTerminated(_ text: String) {
        bytes.append(contentsOf: text.utf8)
        bytes.append(0)
    }

    mutating func lengthEncodedInteger(_ value: UInt64) {
        switch value {
        case ..<0xFB: bytes.append(UInt8(value))
        case ..<0x1_0000: bytes.append(0xFC); integer(value, 2)
        case ..<0x100_0000: bytes.append(0xFD); integer(value, 3)
        default: bytes.append(0xFE); integer(value, 8)
        }
    }

    mutating func lengthEncodedBytes(_ value: [UInt8]) {
        lengthEncodedInteger(UInt64(value.count))
        bytes.append(contentsOf: value)
    }

    mutating func lengthEncodedString(_ text: String) {
        lengthEncodedBytes(Array(text.utf8))
    }
}

// MARK: The connection phase

/// The server’s first packet (protocol version 10): the server’s version, which connection this is, the scramble a
/// password is proved against, what the server can do and its default sign-in plug-in.
struct StandInGreeting: Hashable, Sendable {
    var serverVersion: String
    var connectionID: UInt32
    /// 20 bytes, none of them NUL.
    var scramble: [UInt8]
    var capabilities: StandInCapabilities
    var characterSet: UInt8
    var status: UInt16
    var authPlugin: String

    init(serverVersion: String, connectionID: UInt32, scramble: [UInt8], capabilities: StandInCapabilities, characterSet: UInt8 = 255,
         status: UInt16 = 0x0002, authPlugin: String) {
        self.serverVersion = serverVersion
        self.connectionID = connectionID
        self.scramble = scramble
        self.capabilities = capabilities
        self.characterSet = characterSet
        self.status = status
        self.authPlugin = authPlugin
    }

    /// Reads a greeting. Throws the server’s error when it sent one instead (too many connections, a blocked host),
    /// and `StandInWireError` for anything else that isn’t a version 10 greeting.
    init(payload: [UInt8]) throws {
        if let error = StandInServerError(payload: payload) { throw error }
        var reader = StandInReader(payload)
        guard try reader.byte() == 10 else { throw StandInWireError("The server’s greeting isn’t protocol version 10.") }
        serverVersion = String(decoding: try reader.nulTerminated(), as: UTF8.self)
        connectionID = try reader.uint32()
        var scramble = try reader.bytes(8)
        try reader.skip(1)
        var flags = UInt32(try reader.uint16())
        characterSet = 255
        status = 0
        if !reader.isAtEnd { characterSet = try reader.byte() }
        if !reader.isAtEnd { status = try reader.uint16() }
        if !reader.isAtEnd { flags |= UInt32(try reader.uint16()) << 16 }
        capabilities = StandInCapabilities(rawValue: flags)
        var dataLength = 0
        if !reader.isAtEnd { dataLength = Int(try reader.byte()) }
        if reader.remaining >= 10 { try reader.skip(10) }
        if capabilities.contains(.secureConnection) {
            let count = max(13, dataLength - 8)
            let second = try reader.bytes(min(count, reader.remaining))
            scramble += second.prefix { $0 != 0 }.prefix(12)
        }
        self.scramble = scramble
        authPlugin = capabilities.contains(.pluginAuth) ? String(decoding: reader.nulTerminatedOrRest(), as: UTF8.self) : StandInAuthPlugin.nativePassword
    }

    var payload: [UInt8] {
        var writer = StandInWriter()
        writer.byte(10)
        writer.nulTerminated(serverVersion)
        writer.uint32(connectionID)
        writer.append(scramble.prefix(8))
        writer.byte(0)
        writer.uint16(UInt16(truncatingIfNeeded: capabilities.rawValue))
        writer.byte(characterSet)
        writer.uint16(status)
        writer.uint16(UInt16(truncatingIfNeeded: capabilities.rawValue >> 16))
        writer.byte(capabilities.contains(.pluginAuth) ? UInt8(scramble.count + 1) : 0)
        writer.zeros(10)
        writer.append(scramble.dropFirst(8))
        writer.byte(0)
        if capabilities.contains(.pluginAuth) { writer.nulTerminated(authPlugin) }
        return writer.bytes
    }
}

/// The client’s short first answer when it wants TLS (SSLRequest): its capabilities with `ssl`, its largest packet
/// and its character set. The TLS handshake follows at once.
struct StandInSSLRequest: Hashable, Sendable {
    var capabilities: StandInCapabilities
    var maxPacketSize: UInt32
    var characterSet: UInt8

    /// The 32-byte payload.
    var payload: [UInt8] {
        var writer = StandInWriter()
        writer.uint32(capabilities.union(.ssl).rawValue)
        writer.uint32(maxPacketSize)
        writer.byte(characterSet)
        writer.zeros(23)
        return writer.bytes
    }
}

/// The client’s answer to the greeting (HandshakeResponse41): what it can do, who it is, its proof for the scramble,
/// the database to open, its plug-in and its connection attributes.
struct StandInHandshakeResponse: Sendable {
    var capabilities: StandInCapabilities
    var maxPacketSize: UInt32
    var characterSet: UInt8
    var user: String
    var authResponse: [UInt8]
    var database: String?
    var authPlugin: String?
    /// The connection attributes (`_client_name`, `program_name`…), in order.
    var attributes: [StandInAttribute]
    var zstdLevel: UInt8?

    init(capabilities: StandInCapabilities, maxPacketSize: UInt32 = 16 * 1024 * 1024, characterSet: UInt8 = 255, user: String, authResponse: [UInt8],
         database: String? = nil, authPlugin: String?, attributes: [StandInAttribute] = []) {
        self.capabilities = capabilities
        self.maxPacketSize = maxPacketSize
        self.characterSet = characterSet
        self.user = user
        self.authResponse = authResponse
        self.database = database
        self.authPlugin = authPlugin
        self.attributes = attributes
    }

    /// Reads an answer sent over TLS as MySQL reads it: the capabilities, largest packet and character set are the ones
    /// the client’s SSLRequest named, and only the fields after them are read from the answer itself.
    init(payload: [UInt8], sslRequest: [UInt8]) throws(StandInWireError) {
        guard sslRequest.count >= 32, payload.count >= 32 else { throw StandInWireError("The client’s SSLRequest or answer is too short.") }
        try self.init(payload: Array(sslRequest.prefix(32)) + Array(payload.dropFirst(32)))
    }

    init(payload: [UInt8]) throws(StandInWireError) {
        var reader = StandInReader(payload)
        capabilities = StandInCapabilities(rawValue: try reader.uint32())
        guard capabilities.contains(.protocol41) else { throw StandInWireError("The client doesn’t speak protocol 4.1, which MySQL 8 needs.") }
        maxPacketSize = try reader.uint32()
        characterSet = try reader.byte()
        try reader.skip(23)
        user = String(decoding: try reader.nulTerminated(), as: UTF8.self)
        if capabilities.contains(.lengthEncodedAuthData) {
            authResponse = try reader.lengthEncodedBytes() ?? []
        } else if capabilities.contains(.secureConnection) {
            authResponse = try reader.bytes(Int(try reader.byte()))
        } else {
            authResponse = try reader.nulTerminated()
        }
        database = capabilities.contains(.connectWithDatabase) && !reader.isAtEnd ? String(decoding: reader.nulTerminatedOrRest(), as: UTF8.self) : nil
        authPlugin = capabilities.contains(.pluginAuth) && !reader.isAtEnd ? String(decoding: reader.nulTerminatedOrRest(), as: UTF8.self) : nil
        var attributes: [StandInAttribute] = []
        if capabilities.contains(.connectAttributes), !reader.isAtEnd, let length = try reader.lengthEncodedInteger() {
            var block = StandInReader(try reader.bytes(Int(length)))
            while !block.isAtEnd {
                let key = String(decoding: try block.lengthEncodedBytes() ?? [], as: UTF8.self)
                let value = String(decoding: try block.lengthEncodedBytes() ?? [], as: UTF8.self)
                attributes.append(StandInAttribute(key: key, value: value))
            }
        }
        self.attributes = attributes
        zstdLevel = nil
        if capabilities.contains(.zstdCompression), !reader.isAtEnd { zstdLevel = try reader.byte() }
    }

    var payload: [UInt8] {
        var writer = StandInWriter()
        writer.uint32(capabilities.rawValue)
        writer.uint32(maxPacketSize)
        writer.byte(characterSet)
        writer.zeros(23)
        writer.nulTerminated(user)
        if capabilities.contains(.lengthEncodedAuthData) {
            writer.lengthEncodedBytes(authResponse)
        } else if capabilities.contains(.secureConnection) {
            writer.byte(UInt8(min(authResponse.count, 255)))
            writer.append(authResponse.prefix(255))
        } else {
            writer.append(authResponse)
            writer.byte(0)
        }
        if capabilities.contains(.connectWithDatabase) { writer.nulTerminated(database ?? "") }
        if capabilities.contains(.pluginAuth) { writer.nulTerminated(authPlugin ?? "") }
        if capabilities.contains(.connectAttributes) {
            var block = StandInWriter()
            for attribute in attributes {
                block.lengthEncodedString(attribute.key)
                block.lengthEncodedString(attribute.value)
            }
            writer.lengthEncodedBytes(block.bytes)
        }
        if capabilities.contains(.zstdCompression) { writer.byte(zstdLevel ?? 3) }
        return writer.bytes
    }
}

/// One connection attribute: a key and its value.
struct StandInAttribute: Hashable, Sendable {
    var key: String
    var value: String
}

/// The server asks the client to sign in again with another plug-in, or with the same one and new data
/// (AuthSwitchRequest: 0xFE, the plug-in’s name, its data).
struct StandInAuthSwitch: Hashable, Sendable {
    var plugin: String
    var data: [UInt8]

    init(plugin: String, data: [UInt8]) {
        self.plugin = plugin
        self.data = data
    }

    /// Reads an AuthSwitchRequest payload; nil for any other payload. A trailing NUL after the data is dropped.
    init?(payload: [UInt8]) {
        guard payload.first == 0xFE, payload.count > 1 else { return nil }
        var reader = StandInReader(Array(payload.dropFirst()))
        plugin = String(decoding: reader.nulTerminatedOrRest(), as: UTF8.self)
        var data = reader.rest()
        if data.last == 0 { data.removeLast() }
        self.data = data
    }

    /// The payload, with the data NUL-terminated as MySQL sends it.
    var payload: [UInt8] {
        var writer = StandInWriter()
        writer.byte(0xFE)
        writer.nulTerminated(plugin)
        writer.append(data)
        writer.byte(0)
        return writer.bytes
    }
}

/// The parts of an OK packet the stand-in reads or sends.
struct StandInOK: Hashable, Sendable {
    var affectedRows: UInt64 = 0
    var lastInsertID: UInt64 = 0
    var status: UInt16 = 0x0002
    var warnings: UInt16 = 0
    var info: String = ""

    init(affectedRows: UInt64 = 0, lastInsertID: UInt64 = 0, status: UInt16 = 0x0002, warnings: UInt16 = 0, info: String = "") {
        self.affectedRows = affectedRows
        self.lastInsertID = lastInsertID
        self.status = status
        self.warnings = warnings
        self.info = info
    }

    /// Reads an OK payload (0x00, or 0xFE ending a result set); nil for any other payload.
    init?(payload: [UInt8]) {
        guard payload.first == 0x00 || payload.first == 0xFE else { return nil }
        var reader = StandInReader(Array(payload.dropFirst()))
        guard let rows = try? reader.lengthEncodedInteger(), let insertID = try? reader.lengthEncodedInteger() else { return nil }
        affectedRows = rows
        lastInsertID = insertID
        status = (try? reader.uint16()) ?? 0
        warnings = (try? reader.uint16()) ?? 0
        info = ""
    }

    /// The payload: 0x00 (or `header`), the counts, the status and the warnings, then the info text.
    func payload(header: UInt8 = 0x00) -> [UInt8] {
        var writer = StandInWriter()
        writer.byte(header)
        writer.lengthEncodedInteger(affectedRows)
        writer.lengthEncodedInteger(lastInsertID)
        writer.uint16(status)
        writer.uint16(warnings)
        writer.append(Array(info.utf8))
        return writer.bytes
    }
}

// MARK: Scrambles

/// The proofs MySQL’s password plug-ins send for a scramble, and the scrambles themselves.
enum StandInScramble {
    /// 20 random printable bytes, as a server’s greeting carries (never NUL, which would end the string).
    static func random() -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<20).map { _ in UInt8.random(in: 0x21...0x7E, using: &generator) }
    }

    /// `mysql_native_password`: SHA1(password) XOR SHA1(scramble + SHA1(SHA1(password))); empty for an empty password.
    static func nativePassword(_ password: String, scramble: [UInt8]) -> [UInt8] {
        guard !password.isEmpty else { return [] }
        let stage1 = Array(Insecure.SHA1.hash(data: Array(password.utf8)))
        let stage2 = Array(Insecure.SHA1.hash(data: stage1))
        let mask = Array(Insecure.SHA1.hash(data: Array(scramble.prefix(20)) + stage2))
        return zip(stage1, mask).map { $0 ^ $1 }
    }

    /// `caching_sha2_password`’s fast proof: SHA256(password) XOR SHA256(SHA256(SHA256(password)) + scramble); empty
    /// for an empty password.
    static func cachingSHA2(_ password: String, scramble: [UInt8]) -> [UInt8] {
        guard !password.isEmpty else { return [] }
        let stage1 = Array(SHA256.hash(data: Array(password.utf8)))
        let stage2 = Array(SHA256.hash(data: stage1))
        let mask = Array(SHA256.hash(data: stage2 + Array(scramble.prefix(20))))
        return zip(stage1, mask).map { $0 ^ $1 }
    }

    /// Whether two proofs are equal, comparing every byte whatever the first difference.
    static func matches(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(lhs, rhs) {
            difference |= left ^ right
        }
        return difference == 0
    }
}
