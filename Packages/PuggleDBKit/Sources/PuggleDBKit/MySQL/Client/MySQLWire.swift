import Foundation

// MARK: Capabilities and commands

/// The capability flags a client and a server agree on in the handshake (`CLIENT_…`), with MySQL’s bit values.
struct MySQLCapabilities: OptionSet, Hashable, Sendable {
    let rawValue: UInt64

    init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    static let longPassword = MySQLCapabilities(rawValue: 1 << 0)
    /// UPDATE reports the rows its WHERE matched rather than the rows it changed, which table edits rely on.
    static let foundRows = MySQLCapabilities(rawValue: 1 << 1)
    /// Column definitions carry all their flags.
    static let longFlag = MySQLCapabilities(rawValue: 1 << 2)
    /// The handshake names the database the connection starts in.
    static let connectWithDB = MySQLCapabilities(rawValue: 1 << 3)
    static let noSchema = MySQLCapabilities(rawValue: 1 << 4)
    static let compress = MySQLCapabilities(rawValue: 1 << 5)
    static let odbc = MySQLCapabilities(rawValue: 1 << 6)
    /// The client may answer `LOAD DATA LOCAL INFILE`.
    static let localFiles = MySQLCapabilities(rawValue: 1 << 7)
    static let ignoreSpace = MySQLCapabilities(rawValue: 1 << 8)
    /// The 4.1 protocol: SQLSTATEs in errors, status flags and warnings in OK and EOF packets.
    static let protocol41 = MySQLCapabilities(rawValue: 1 << 9)
    static let interactive = MySQLCapabilities(rawValue: 1 << 10)
    /// The server offers TLS; the client asks for it with an SSLRequest.
    static let ssl = MySQLCapabilities(rawValue: 1 << 11)
    static let ignoreSigpipe = MySQLCapabilities(rawValue: 1 << 12)
    /// Status flags in every OK and EOF packet.
    static let transactions = MySQLCapabilities(rawValue: 1 << 13)
    static let reserved = MySQLCapabilities(rawValue: 1 << 14)
    /// The 20-byte scramble and its length-prefixed answer (`CLIENT_SECURE_CONNECTION`).
    static let secureConnection = MySQLCapabilities(rawValue: 1 << 15)
    static let multiStatements = MySQLCapabilities(rawValue: 1 << 16)
    /// A statement (a CALL) may return several results.
    static let multiResults = MySQLCapabilities(rawValue: 1 << 17)
    /// A prepared CALL may return several results.
    static let psMultiResults = MySQLCapabilities(rawValue: 1 << 18)
    /// Authentication plug-ins, named in the handshake, with switches between them.
    static let pluginAuth = MySQLCapabilities(rawValue: 1 << 19)
    /// The handshake carries connection attributes (`program_name`, `_client_name`…).
    static let connectAttributes = MySQLCapabilities(rawValue: 1 << 20)
    /// The handshake’s auth answer has a length-encoded length, so it may be longer than 250 bytes.
    static let pluginAuthLengthEncodedData = MySQLCapabilities(rawValue: 1 << 21)
    static let canHandleExpiredPasswords = MySQLCapabilities(rawValue: 1 << 22)
    /// OK packets say what changed in the session (the database, system variables, the transaction).
    static let sessionTrack = MySQLCapabilities(rawValue: 1 << 23)
    /// Results end with an OK packet rather than EOF packets.
    static let deprecateEOF = MySQLCapabilities(rawValue: 1 << 24)
    static let optionalResultsetMetadata = MySQLCapabilities(rawValue: 1 << 25)
    static let zstdCompression = MySQLCapabilities(rawValue: 1 << 26)
    static let queryAttributes = MySQLCapabilities(rawValue: 1 << 27)
    static let multiFactorAuthentication = MySQLCapabilities(rawValue: 1 << 28)
    static let capabilityExtension = MySQLCapabilities(rawValue: 1 << 29)
    static let sslVerifyServerCertificate = MySQLCapabilities(rawValue: 1 << 30)
    static let rememberOptions = MySQLCapabilities(rawValue: 1 << 31)

    // MariaDB’s own capabilities, past the first 32 bits: its greeting and a client’s handshake response keep them in four
    // bytes of their filler, read only when CLIENT_MYSQL (`longPassword`, bit 0) is clear.

    /// Progress reports during long statements (never asked for: they’d arrive as errors).
    static let mariaDBProgress = MySQLCapabilities(rawValue: 1 << 32)
    /// Bulk operations on prepared statements.
    static let mariaDBStatementBulkOperations = MySQLCapabilities(rawValue: 1 << 34)
    /// Column definitions carry the column’s extended type name and format (uuid, inet6, json…).
    static let mariaDBExtendedMetadata = MySQLCapabilities(rawValue: 1 << 35)
    /// Prepared statements may leave out column definitions the client cached (never asked for).
    static let mariaDBCacheMetadata = MySQLCapabilities(rawValue: 1 << 36)
}

/// The commands a client sends, by their first byte.
enum MySQLCommand: UInt8, Sendable {
    case quit = 0x01
    case initDB = 0x02
    case query = 0x03
    case statistics = 0x09
    case ping = 0x0E
    case statementPrepare = 0x16
    case statementExecute = 0x17
    case statementSendLongData = 0x18
    case statementClose = 0x19
    case statementReset = 0x1A
    case setOption = 0x1B
    case statementFetch = 0x1C
    case resetConnection = 0x1F
}

// MARK: Errors

/// Bytes the server sent that PuggleDB couldn’t read as the MySQL protocol, with what was wrong.
struct MySQLProtocolError: Error, Hashable, Sendable {
    var reason: String

    init(_ reason: String) {
        self.reason = reason
    }
}

// MARK: Reading

/// Reads the fields of one packet’s payload, in order. Every read throws `MySQLProtocolError` when the payload ends
/// too early.
struct MySQLReader {
    let bytes: [UInt8]
    private(set) var offset: Int

    init(_ bytes: [UInt8], offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    var isAtEnd: Bool { offset >= bytes.count }
    var remaining: Int { max(bytes.count - offset, 0) }

    /// The next byte without reading it.
    var peek: UInt8? { offset < bytes.count ? bytes[offset] : nil }

    private mutating func need(_ count: Int, _ what: String) throws(MySQLProtocolError) {
        guard count >= 0, count <= remaining else { throw MySQLProtocolError("a packet ended inside \(what)") }
    }

    mutating func skip(_ count: Int) throws(MySQLProtocolError) {
        try need(count, "a field")
        offset += count
    }

    mutating func readUInt8() throws(MySQLProtocolError) -> UInt8 {
        try need(1, "a 1-byte integer")
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func readUInt16() throws(MySQLProtocolError) -> UInt16 {
        UInt16(truncatingIfNeeded: try readInteger(2, "a 2-byte integer"))
    }

    mutating func readUInt24() throws(MySQLProtocolError) -> UInt32 {
        UInt32(truncatingIfNeeded: try readInteger(3, "a 3-byte integer"))
    }

    mutating func readUInt32() throws(MySQLProtocolError) -> UInt32 {
        UInt32(truncatingIfNeeded: try readInteger(4, "a 4-byte integer"))
    }

    mutating func readUInt64() throws(MySQLProtocolError) -> UInt64 {
        try readInteger(8, "an 8-byte integer")
    }

    /// A little-endian integer of `count` bytes.
    mutating func readInteger(_ count: Int, _ what: String = "an integer") throws(MySQLProtocolError) -> UInt64 {
        try need(count, what)
        var value: UInt64 = 0
        for index in 0..<count {
            value |= UInt64(bytes[offset + index]) << (8 * UInt64(index))
        }
        offset += count
        return value
    }

    /// A length-encoded integer; nil for the NULL marker (0xFB) rows use.
    mutating func readLengthEncodedInteger() throws(MySQLProtocolError) -> UInt64? {
        let first = try readUInt8()
        switch first {
        case 0..<0xFB: return UInt64(first)
        case 0xFB: return nil
        case 0xFC: return try readInteger(2, "a length-encoded integer")
        case 0xFD: return try readInteger(3, "a length-encoded integer")
        case 0xFE: return try readInteger(8, "a length-encoded integer")
        default: throw MySQLProtocolError("a length-encoded integer starts with 0xFF")
        }
    }

    /// A length-encoded integer that must be there (not the NULL marker).
    mutating func readLength() throws(MySQLProtocolError) -> UInt64 {
        guard let value = try readLengthEncodedInteger() else { throw MySQLProtocolError("a length is NULL") }
        return value
    }

    /// A length-encoded string’s bytes; nil for NULL.
    mutating func readLengthEncodedBytes() throws(MySQLProtocolError) -> [UInt8]? {
        guard let length = try readLengthEncodedInteger() else { return nil }
        guard length <= UInt64(remaining) else { throw MySQLProtocolError("a packet ended inside a string") }
        return try readBytes(Int(length))
    }

    /// A length-encoded string as UTF-8 text (an empty string for NULL).
    mutating func readLengthEncodedString() throws(MySQLProtocolError) -> String {
        String(decoding: try readLengthEncodedBytes() ?? [], as: UTF8.self)
    }

    mutating func readBytes(_ count: Int) throws(MySQLProtocolError) -> [UInt8] {
        try need(count, "a string")
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    /// The bytes up to the next NUL, which is read too; to the end when there’s none.
    mutating func readNullTerminatedBytes() -> [UInt8] {
        guard offset < bytes.count else { return [] }
        if let end = bytes[offset...].firstIndex(of: 0) {
            defer { offset = end + 1 }
            return Array(bytes[offset..<end])
        }
        defer { offset = bytes.count }
        return Array(bytes[offset...])
    }

    mutating func readNullTerminatedString() -> String {
        String(decoding: readNullTerminatedBytes(), as: UTF8.self)
    }

    /// Everything that’s left.
    mutating func readRest() -> [UInt8] {
        guard offset < bytes.count else { return [] }
        defer { offset = bytes.count }
        return Array(bytes[offset...])
    }
}

// MARK: Writing

/// Builds one packet’s payload.
struct MySQLWriter {
    private(set) var bytes: [UInt8] = []

    init(capacity: Int = 64) {
        bytes.reserveCapacity(capacity)
    }

    mutating func write(_ value: UInt8) {
        bytes.append(value)
    }

    mutating func write(_ values: [UInt8]) {
        bytes += values
    }

    mutating func write<S: Sequence>(contentsOf values: S) where S.Element == UInt8 {
        bytes.append(contentsOf: values)
    }

    mutating func writeUInt16(_ value: UInt16) {
        writeInteger(UInt64(value), 2)
    }

    mutating func writeUInt24(_ value: UInt32) {
        writeInteger(UInt64(value), 3)
    }

    mutating func writeUInt32(_ value: UInt32) {
        writeInteger(UInt64(value), 4)
    }

    mutating func writeUInt64(_ value: UInt64) {
        writeInteger(value, 8)
    }

    /// A little-endian integer of `count` bytes.
    mutating func writeInteger(_ value: UInt64, _ count: Int) {
        for index in 0..<count {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))))
        }
    }

    mutating func writeLengthEncodedInteger(_ value: UInt64) {
        switch value {
        case 0..<0xFB:
            bytes.append(UInt8(value))
        case 0xFB..<0x1_0000:
            bytes.append(0xFC)
            writeInteger(value, 2)
        case 0x1_0000..<0x100_0000:
            bytes.append(0xFD)
            writeInteger(value, 3)
        default:
            bytes.append(0xFE)
            writeInteger(value, 8)
        }
    }

    mutating func writeLengthEncodedBytes(_ value: [UInt8]) {
        writeLengthEncodedInteger(UInt64(value.count))
        bytes += value
    }

    mutating func writeLengthEncodedString(_ value: String) {
        writeLengthEncodedBytes(Array(value.utf8))
    }

    mutating func writeNullTerminated(_ value: String) {
        bytes += Array(value.utf8)
        bytes.append(0)
    }
}

// MARK: Packets

/// One logical packet: its payload (put back together when it came in 16 MB pieces) and the sequence ID of its last
/// piece, which the next packet of the exchange follows.
struct MySQLPacket: Hashable, Sendable {
    var sequenceID: UInt8
    var payload: [UInt8]

    /// The first byte, which says what kind of reply it is (0x00 OK, 0xFF error, 0xFE EOF or switch, 0xFB local file).
    var header: UInt8? { payload.first }

    /// An ERR packet.
    var isError: Bool { payload.first == 0xFF }
    /// An OK packet, where a reply starts (never among a result’s rows, which can start with 0x00 too).
    var isOK: Bool { payload.first == 0x00 }
    /// An EOF packet, or with `CLIENT_DEPRECATE_EOF` the OK packet that ends a result: 0xFE and shorter than a full
    /// packet (a row that starts with 0xFE is at least 16 MB long).
    var isEndOfRows: Bool { payload.first == 0xFE && payload.count < MySQLPackets.maximumPayload }

    /// The sequence ID of its first piece: the one the packet before it in the exchange is followed by. A payload of N
    /// full pieces came in N + 1.
    var firstSequenceID: UInt8 { sequenceID &- UInt8(truncatingIfNeeded: payload.count / MySQLPackets.maximumPayload) }

    /// The sequence ID of the last packet in `bytes`, whole packets as `MySQLPackets.frame` makes them; nil for none.
    static func lastSequenceID(in bytes: [UInt8]) -> UInt8? {
        var offset = 0
        var last: UInt8?
        while offset + 4 <= bytes.count {
            last = bytes[offset + 3]
            offset += 4 + (Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16)
        }
        return last
    }
}

/// How payloads are cut into packets and put back together.
enum MySQLPackets {
    /// The most a packet carries: a payload this long or longer continues in the next packet.
    static let maximumPayload = 0xFF_FFFF
    /// The largest payload PuggleDB takes from a server (MySQL’s own limit for `max_allowed_packet`).
    static let largestPayload = 1 << 30
    /// The largest payload PuggleDB takes while it signs in, from a server nobody has trusted with anything yet.
    static let largestSignInPayload = 1 << 20
    /// What the handshake says PuggleDB takes (`max_allowed_packet` caps what the server sends anyway).
    static let clientMaxPacketSize: UInt32 = 1 << 30

    /// `payload` as packets, numbered from `sequenceID`: pieces of 16 MB less a byte, and an empty packet after a
    /// payload that fills its last piece. Returns the bytes and the next sequence ID.
    static func frame(_ payload: [UInt8], sequenceID: UInt8) -> (bytes: [UInt8], next: UInt8) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(payload.count + 4 * (payload.count / maximumPayload + 1))
        var sequence = sequenceID
        var offset = 0
        while true {
            let length = min(payload.count - offset, maximumPayload)
            bytes += [UInt8(length & 0xFF), UInt8((length >> 8) & 0xFF), UInt8((length >> 16) & 0xFF), sequence]
            bytes += payload[offset..<offset + length]
            sequence = sequence &+ 1
            offset += length
            if length < maximumPayload { break }
        }
        return (bytes, sequence)
    }
}

/// Collects received bytes and hands out whole logical packets, putting 16 MB pieces back together and checking that
/// their sequence IDs follow each other. A packet larger than the limit is refused as soon as it says how long it is.
struct MySQLPacketAssembler: Sendable {
    private let limit: Int
    private var buffer: [UInt8] = []
    private var head = 0
    private var partial: [UInt8]?
    private var partialSequence: UInt8 = 0

    init(limit: Int = MySQLPackets.largestPayload) {
        self.limit = limit
    }

    /// Bytes received and not yet handed out as packets.
    var bufferedCount: Int { buffer.count - head }

    mutating func append(_ bytes: [UInt8]) {
        if head > 0, head >= buffer.count / 2 {
            buffer.removeFirst(head)
            head = 0
        }
        buffer += bytes
    }

    /// The next whole packet, or nil until more bytes arrive.
    mutating func next() throws(MySQLProtocolError) -> MySQLPacket? {
        while buffer.count - head >= 4 {
            let length = Int(buffer[head]) | Int(buffer[head + 1]) << 8 | Int(buffer[head + 2]) << 16
            let sequence = buffer[head + 3]
            guard (partial?.count ?? 0) + length <= limit else {
                throw MySQLProtocolError("a packet is larger than \(limit >= 1 << 30 ? "1 GB" : "\(limit >> 20) MB")")
            }
            guard buffer.count - head >= 4 + length else { return nil }
            let start = head + 4
            if partial != nil, sequence != partialSequence &+ 1 {
                throw MySQLProtocolError("a long packet’s pieces came out of order")
            }
            // Taken out, so the pieces before this one aren’t copied to add it to them.
            var payload = partial ?? []
            partial = nil
            if payload.isEmpty, length < MySQLPackets.maximumPayload {
                payload = Array(buffer[start..<start + length])
            } else {
                payload += buffer[start..<start + length]
            }
            head = start + length
            if head == buffer.count {
                buffer.removeAll(keepingCapacity: buffer.capacity <= 1 << 20)
                head = 0
            }
            if length == MySQLPackets.maximumPayload {
                partial = payload
                partialSequence = sequence
                continue
            }
            return MySQLPacket(sequenceID: sequence, payload: payload)
        }
        return nil
    }

    /// Whatever arrived after the last whole packet, handed over when another reader takes the stream.
    mutating func takeRemaining() -> [UInt8] {
        defer {
            buffer = []
            head = 0
        }
        return Array(buffer[head...])
    }
}

// MARK: Replies

/// What the server reported changed in the session, from an OK packet’s session-state information.
enum MySQLSessionChange: Hashable, Sendable {
    /// A tracked system variable’s new value (`character_set_client`, `autocommit`, `time_zone`…).
    case systemVariable(name: String, value: String)
    /// The default database changed (`USE`): empty when there’s none now.
    case schema(String)
    /// Something about the session changed (a user variable, a temporary table, a prepared statement).
    case stateChanged
    /// The transaction’s state, as `session_track_transaction_info` reports it ("T_______").
    case transactionState(String)
    /// The statement that would start the transaction again (`session_track_transaction_info = CHARACTERISTICS`).
    case transactionCharacteristics(String)
    /// The GTIDs the transaction left.
    case gtids
}

/// An OK packet: what a statement without a result set did, and the end of a result with `CLIENT_DEPRECATE_EOF`.
struct MySQLOK: Hashable, Sendable {
    var affectedRows: UInt64
    var lastInsertID: UInt64
    var status: MySQLServerStatus
    var warnings: UInt16
    /// The server’s description of what happened ("Rows matched: 1  Changed: 1  Warnings: 0"); often empty.
    var info: String
    var sessionChanges: [MySQLSessionChange]

    init(affectedRows: UInt64 = 0, lastInsertID: UInt64 = 0, status: MySQLServerStatus = [], warnings: UInt16 = 0, info: String = "",
         sessionChanges: [MySQLSessionChange] = []) {
        self.affectedRows = affectedRows
        self.lastInsertID = lastInsertID
        self.status = status
        self.warnings = warnings
        self.info = info
        self.sessionChanges = sessionChanges
    }

    /// Reads an OK packet (header 0x00, or 0xFE when it ends a result) as the capabilities lay it out.
    init(_ payload: [UInt8], capabilities: MySQLCapabilities) throws(MySQLProtocolError) {
        var reader = MySQLReader(payload, offset: 1)
        affectedRows = try reader.readLength()
        lastInsertID = try reader.readLength()
        if capabilities.contains(.protocol41) || capabilities.contains(.transactions) {
            status = MySQLServerStatus(rawValue: try reader.readUInt16())
            warnings = capabilities.contains(.protocol41) ? try reader.readUInt16() : 0
        } else {
            status = []
            warnings = 0
        }
        sessionChanges = []
        if capabilities.contains(.sessionTrack) {
            info = reader.isAtEnd ? "" : try reader.readLengthEncodedString()
            if status.contains(.sessionStateChanged), !reader.isAtEnd {
                let block = try reader.readLengthEncodedBytes() ?? []
                sessionChanges = try Self.sessionChanges(block)
            }
        } else {
            info = String(decoding: reader.readRest(), as: UTF8.self)
        }
    }

    /// The entries of a session-state block: a type byte, then that entry’s data as a length-encoded string.
    static func sessionChanges(_ block: [UInt8]) throws(MySQLProtocolError) -> [MySQLSessionChange] {
        var reader = MySQLReader(block)
        var changes: [MySQLSessionChange] = []
        while !reader.isAtEnd {
            let type = try reader.readUInt8()
            let data = try reader.readLengthEncodedBytes() ?? []
            var entry = MySQLReader(data)
            switch type {
            case 0:
                let name = try entry.readLengthEncodedString()
                let value = entry.isAtEnd ? "" : try entry.readLengthEncodedString()
                changes.append(.systemVariable(name: name, value: value))
            case 1:
                changes.append(.schema(try entry.readLengthEncodedString()))
            case 2:
                changes.append(.stateChanged)
            case 3:
                changes.append(.gtids)
            case 4:
                changes.append(.transactionCharacteristics(entry.isAtEnd ? "" : try entry.readLengthEncodedString()))
            case 5:
                changes.append(.transactionState(entry.isAtEnd ? "" : try entry.readLengthEncodedString()))
            default:
                break
            }
        }
        return changes
    }
}

/// An EOF packet (without `CLIENT_DEPRECATE_EOF`): the end of column definitions or of rows.
struct MySQLEOF: Hashable, Sendable {
    var warnings: UInt16
    var status: MySQLServerStatus

    init(_ payload: [UInt8]) throws(MySQLProtocolError) {
        var reader = MySQLReader(payload, offset: 1)
        if reader.remaining >= 4 {
            warnings = try reader.readUInt16()
            status = MySQLServerStatus(rawValue: try reader.readUInt16())
        } else {
            warnings = 0
            status = []
        }
    }
}

/// An ERR packet: the error number, SQLSTATE and message.
struct MySQLErrorPacket: Hashable, Sendable {
    var code: Int
    var sqlState: String
    var message: String

    /// Reads an ERR packet; before the handshake (and from old servers) it has no SQLSTATE, which reads as HY000.
    init(_ payload: [UInt8]) throws(MySQLProtocolError) {
        var reader = MySQLReader(payload, offset: 1)
        code = Int(try reader.readUInt16())
        if reader.peek == UInt8(ascii: "#"), reader.remaining >= 6 {
            try reader.skip(1)
            sqlState = String(decoding: try reader.readBytes(5), as: UTF8.self)
        } else {
            sqlState = "HY000"
        }
        message = String(decoding: reader.readRest(), as: UTF8.self)
    }

    init(code: Int, sqlState: String = "HY000", message: String) {
        self.code = code
        self.sqlState = sqlState
        self.message = message
    }

    /// The error as the client throws it.
    var serverError: MySQLServerError {
        MySQLServerError(code: code, sqlState: sqlState, message: message)
    }

    /// The error as a run streams it.
    var relationalMessage: RelationalMessage {
        RelationalMessage(severity: .error, code: sqlState, number: code, message: message)
    }
}

// MARK: Columns

extension MySQLColumnDefinition {
    /// Reads a protocol 41 column definition. With `extendedMetadata` (a MariaDB connection that asked for
    /// `mariaDBExtendedMetadata`), the block of extended type information after the names is read too.
    init(packet payload: [UInt8], extendedMetadata: Bool = false) throws(MySQLProtocolError) {
        var reader = MySQLReader(payload)
        let catalog = try reader.readLengthEncodedString()
        let schema = try reader.readLengthEncodedString()
        let table = try reader.readLengthEncodedString()
        let orgTable = try reader.readLengthEncodedString()
        let name = try reader.readLengthEncodedString()
        let orgName = try reader.readLengthEncodedString()
        var extended: (typeName: String?, format: String?) = (nil, nil)
        if extendedMetadata { extended = try Self.mariaDBExtendedMetadata(try reader.readLengthEncodedBytes() ?? []) }
        let fixedLength = try reader.readLength()
        guard fixedLength >= 10 else { throw MySQLProtocolError("a column definition’s fixed fields are too short") }
        let characterSetID = try reader.readUInt16()
        let columnLength = try reader.readUInt32()
        let typeByte = try reader.readUInt8()
        let flags = try reader.readUInt16()
        let decimals = try reader.readUInt8()
        self.init(catalog: catalog, schema: schema, table: table, orgTable: orgTable, name: name, orgName: orgName,
                  characterSetID: characterSetID, columnLength: columnLength, type: MySQLFieldType(rawValue: typeByte) ?? .invalid,
                  flags: MySQLColumnFlags(rawValue: flags), decimals: decimals)
        mariaDBTypeName = extended.typeName
        mariaDBFormat = extended.format
    }

    /// MariaDB’s extended metadata: entries of a kind byte (0 the type’s name, 1 its format) and a length-encoded value.
    static func mariaDBExtendedMetadata(_ block: [UInt8]) throws(MySQLProtocolError) -> (typeName: String?, format: String?) {
        var reader = MySQLReader(block)
        var result: (typeName: String?, format: String?) = (nil, nil)
        while !reader.isAtEnd {
            let kind = try reader.readUInt8()
            let value = try reader.readLengthEncodedString()
            switch kind {
            case 0: result.typeName = value
            case 1: result.format = value
            default: break
            }
        }
        return result
    }

    /// The column definition’s packet with MariaDB’s extended metadata, as a MariaDB server sends it to a client that asked
    /// for it (the scripted server in tests writes these).
    var mariaDBPacket: [UInt8] {
        var writer = MySQLWriter()
        for text in [catalog, schema, table, orgTable, name, orgName] {
            writer.writeLengthEncodedString(text)
        }
        var block = MySQLWriter()
        for (kind, value) in [(UInt8(0), mariaDBTypeName), (1, mariaDBFormat)] {
            guard let value else { continue }
            block.write(kind)
            block.writeLengthEncodedString(value)
        }
        writer.writeLengthEncodedBytes(block.bytes)
        writer.writeLengthEncodedInteger(0x0C)
        writer.writeUInt16(characterSetID)
        writer.writeUInt32(columnLength)
        writer.write(type.rawValue)
        writer.writeUInt16(flags.rawValue)
        writer.write(decimals)
        writer.writeUInt16(0)
        return writer.bytes
    }

    /// The column definition’s packet, as a server sends it (the scripted server in tests writes these).
    var packet: [UInt8] {
        var writer = MySQLWriter()
        for text in [catalog, schema, table, orgTable, name, orgName] {
            writer.writeLengthEncodedString(text)
        }
        writer.writeLengthEncodedInteger(0x0C)
        writer.writeUInt16(characterSetID)
        writer.writeUInt32(columnLength)
        writer.write(type.rawValue)
        writer.writeUInt16(flags.rawValue)
        writer.write(decimals)
        writer.writeUInt16(0)
        return writer.bytes
    }
}
