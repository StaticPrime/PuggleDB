import Foundation

// TDS carries every message in packets of an 8-byte header and a payload. Integers are little-endian, except the
// header’s length and session ID, PRELOGIN’s offsets and lengths, and LOGINACK’s TDS version. Strings are UTF-16LE,
// with lengths counted in UTF-16 code units.

// MARK: Errors

/// The server sent bytes that aren’t TDS as PuggleDB reads it: the connection can’t be trusted to be in step any more,
/// so it’s closed.
struct TDSProtocolError: Error, Hashable, Sendable {
    /// What was wrong, in a few words: "a ROW token without column metadata".
    var reason: String

    init(_ reason: String) {
        self.reason = reason
    }
}

// MARK: Packets

/// The kinds of TDS message, by the byte in each packet’s header.
enum TDSPacketType: UInt8, Sendable {
    case sqlBatch = 0x01
    case rpc = 0x03
    /// Every message from the server, the PRELOGIN response included.
    case tabularResult = 0x04
    case attention = 0x06
    case bulkLoad = 0x07
    case federatedAuthenticationToken = 0x08
    case transactionManager = 0x0E
    case login7 = 0x10
    case sspi = 0x11
    /// PRELOGIN, and the TLS handshake TDS 7.x wraps in it.
    case prelogin = 0x12
}

/// The status bits in a packet’s header.
struct TDSPacketStatus: OptionSet, Hashable, Sendable {
    let rawValue: UInt8

    /// The last packet of its message.
    static let endOfMessage = TDSPacketStatus(rawValue: 0x01)
    /// With `endOfMessage`: drop the request whose packets went before, which the server answers with a DONE that
    /// carries DONE_ERROR.
    static let ignore = TDSPacketStatus(rawValue: 0x02)
    /// On a request’s first packet: reset the session to how it was after signing in, then run the request.
    static let resetConnection = TDSPacketStatus(rawValue: 0x08)
    /// Like `resetConnection`, but keeping the transaction.
    static let resetConnectionSkipTransaction = TDSPacketStatus(rawValue: 0x10)
}

/// One packet as it came off the wire.
struct TDSPacket: Sendable {
    /// The header’s type byte, which may be one PuggleDB doesn’t know.
    var type: UInt8
    var status: TDSPacketStatus
    /// The server’s session ID, from the header (`@@SPID`).
    var sessionID: UInt16
    var payload: [UInt8]

    /// The packet ends its message.
    var isEndOfMessage: Bool { status.contains(.endOfMessage) }
}

enum TDSPackets {
    static let headerSize = 8
    /// Packets may be at most this long until the server agrees to another size.
    static let initialSize = 4_096
    /// The smallest and largest sizes a server takes.
    static let minimumSize = 512
    static let maximumSize = 32_767
    /// The largest size over TLS, so that a packet always fits in one TLS record.
    static let maximumSizeWithTLS = 16_383

    /// The header for a packet of `length` bytes in all.
    static func header(type: UInt8, status: TDSPacketStatus, length: Int, packetID: UInt8) -> [UInt8] {
        [type, status.rawValue, UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF), 0, 0, packetID, 0]
    }

    /// The packets that carry `payload` as one message: each `size` bytes long but the last, which has
    /// `endOfMessage`. `firstStatus` goes on the first packet (a reset).
    static func split(_ payload: [UInt8], type: TDSPacketType, size: Int, firstStatus: TDSPacketStatus = []) -> [[UInt8]] {
        var packetizer = TDSPacketizer(type: type, size: size, firstStatus: firstStatus)
        packetizer.append(payload)
        return packetizer.finish()
    }

    /// The attention packet, which asks the server to stop what it’s running.
    static let attention: [UInt8] = header(type: TDSPacketType.attention.rawValue, status: .endOfMessage, length: headerSize, packetID: 1)
}

/// Cuts a message into packets as its payload is written: every packet but the last is exactly the negotiated size, as
/// TDS 7.3 and later require.
struct TDSPacketizer: Sendable {
    let type: TDSPacketType
    let size: Int
    private var firstStatus: TDSPacketStatus
    private var pending: [UInt8] = []
    private var packetID: UInt8 = 1
    /// Packets cut so far (finished ones are handed over by `takeFull`).
    private(set) var packetCount = 0

    init(type: TDSPacketType, size: Int, firstStatus: TDSPacketStatus = []) {
        self.type = type
        self.size = max(size, TDSPackets.minimumSize)
        self.firstStatus = firstStatus
    }

    /// Bytes waiting for the next packet.
    var pendingCount: Int { pending.count }

    mutating func append(_ bytes: some Collection<UInt8>) {
        pending.append(contentsOf: bytes)
    }

    /// The packets that are full, keeping the rest for later.
    mutating func takeFull() -> [[UInt8]] {
        let room = size - TDSPackets.headerSize
        var packets: [[UInt8]] = []
        var offset = 0
        // A full packet is cut only when more follows, so the last packet of the message can still carry EOM.
        while pending.count - offset > room {
            packets.append(packet(pending[offset..<offset + room], last: false))
            offset += room
        }
        if offset > 0 { pending.removeFirst(offset) }
        return packets
    }

    /// The remaining packets, the last with `endOfMessage` (plus `extra`, `ignore` to drop the message).
    mutating func finish(extra: TDSPacketStatus = []) -> [[UInt8]] {
        var packets = takeFull()
        packets.append(packet(pending[...], last: true, extra: extra))
        pending = []
        return packets
    }

    private mutating func packet(_ body: ArraySlice<UInt8>, last: Bool, extra: TDSPacketStatus = []) -> [UInt8] {
        var status = packetCount == 0 ? firstStatus : []
        if last { status.formUnion(extra.union(.endOfMessage)) }
        var bytes = TDSPackets.header(type: type.rawValue, status: status, length: TDSPackets.headerSize + body.count, packetID: packetID)
        bytes.append(contentsOf: body)
        packetID = packetID &+ 1
        packetCount += 1
        return bytes
    }
}

/// Cuts the bytes a server sends into packets.
struct TDSPacketSplitter: Sendable {
    private var buffer: [UInt8] = []
    private var offset = 0

    mutating func append(_ bytes: [UInt8]) {
        if offset == buffer.count {
            buffer = bytes
            offset = 0
        } else {
            buffer.append(contentsOf: bytes)
        }
    }

    /// Bytes received but not yet part of a packet handed out.
    var bufferedCount: Int { buffer.count - offset }

    /// The next whole packet, or nil until more bytes arrive. Throws for a header that can’t be a server’s.
    mutating func next() throws(TDSProtocolError) -> TDSPacket? {
        guard buffer.count - offset >= TDSPackets.headerSize else { return nil }
        let length = Int(buffer[offset + 2]) << 8 | Int(buffer[offset + 3])
        guard length >= TDSPackets.headerSize else {
            throw TDSProtocolError("a packet \(length) bytes long")
        }
        guard buffer.count - offset >= length else { return nil }
        let packet = TDSPacket(
            type: buffer[offset], status: TDSPacketStatus(rawValue: buffer[offset + 1]),
            sessionID: UInt16(buffer[offset + 4]) << 8 | UInt16(buffer[offset + 5]),
            payload: Array(buffer[offset + TDSPackets.headerSize..<offset + length])
        )
        offset += length
        if offset == buffer.count {
            buffer = []
            offset = 0
        } else if offset > 65_536 {
            buffer.removeFirst(offset)
            offset = 0
        }
        return packet
    }
}

// MARK: Writing

/// Builds TDS bytes: integers little-endian unless a method says otherwise, strings UTF-16LE.
struct TDSWriter: Sendable {
    private(set) var bytes: [UInt8]

    init(capacity: Int = 64) {
        bytes = []
        bytes.reserveCapacity(capacity)
    }

    var count: Int { bytes.count }

    mutating func uint8(_ value: UInt8) { bytes.append(value) }

    mutating func uint16(_ value: UInt16) {
        bytes += [UInt8(value & 0xFF), UInt8(value >> 8)]
    }

    mutating func uint16BE(_ value: UInt16) {
        bytes += [UInt8(value >> 8), UInt8(value & 0xFF)]
    }

    mutating func uint32(_ value: UInt32) {
        bytes += [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 24)]
    }

    mutating func uint32BE(_ value: UInt32) {
        bytes += [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    mutating func int32(_ value: Int32) { uint32(UInt32(bitPattern: value)) }

    mutating func uint64(_ value: UInt64) {
        for shift in stride(from: 0, to: 64, by: 8) { bytes.append(UInt8(value >> UInt64(shift) & 0xFF)) }
    }

    mutating func raw(_ data: some Sequence<UInt8>) { bytes.append(contentsOf: data) }

    /// Text as UTF-16LE, without a length.
    mutating func utf16(_ text: String) {
        for unit in text.utf16 {
            bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)]
        }
    }

    /// B_VARCHAR: a one-byte count of UTF-16 code units, then the text (cut at 255 units).
    mutating func bVarchar(_ text: String) {
        let units = Array(text.utf16.prefix(255))
        uint8(UInt8(units.count))
        for unit in units { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
    }

    /// US_VARCHAR: a two-byte count of UTF-16 code units, then the text.
    mutating func usVarchar(_ text: String) {
        let units = Array(text.utf16.prefix(Int(UInt16.max)))
        uint16(UInt16(units.count))
        for unit in units { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
    }

    /// B_VARBYTE: a one-byte count of bytes, then the bytes.
    mutating func bVarbyte(_ data: [UInt8]) {
        uint8(UInt8(min(data.count, 255)))
        bytes.append(contentsOf: data.prefix(255))
    }

    /// Writes a little-endian UInt16 over the bytes at `offset`.
    mutating func setUInt16(_ value: UInt16, at offset: Int) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8(value >> 8)
    }

    /// Writes a little-endian UInt32 over the bytes at `offset`.
    mutating func setUInt32(_ value: UInt32, at offset: Int) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8(value >> 8 & 0xFF)
        bytes[offset + 2] = UInt8(value >> 16 & 0xFF)
        bytes[offset + 3] = UInt8(value >> 24)
    }

    /// Writes a big-endian UInt16 over the bytes at `offset`.
    mutating func setUInt16BE(_ value: UInt16, at offset: Int) {
        bytes[offset] = UInt8(value >> 8)
        bytes[offset + 1] = UInt8(value & 0xFF)
    }
}

// MARK: Reading

/// Reads TDS bytes held in memory: a PRELOGIN response, a whole login response, a token’s body.
struct TDSByteReader: Sendable {
    let bytes: [UInt8]
    private(set) var offset: Int
    let end: Int

    init(_ bytes: [UInt8], from start: Int = 0, to end: Int? = nil) {
        self.bytes = bytes
        offset = start
        self.end = min(end ?? bytes.count, bytes.count)
    }

    var remaining: Int { end - offset }
    var isAtEnd: Bool { offset >= end }

    private mutating func need(_ count: Int) throws(TDSProtocolError) {
        guard count >= 0, end - offset >= count else { throw TDSProtocolError("a value cut short") }
    }

    mutating func uint8() throws(TDSProtocolError) -> UInt8 {
        try need(1)
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func uint16() throws(TDSProtocolError) -> UInt16 {
        try need(2)
        defer { offset += 2 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    mutating func uint16BE() throws(TDSProtocolError) -> UInt16 {
        try need(2)
        defer { offset += 2 }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    mutating func uint32() throws(TDSProtocolError) -> UInt32 {
        try need(4)
        defer { offset += 4 }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    mutating func uint32BE() throws(TDSProtocolError) -> UInt32 {
        try need(4)
        defer { offset += 4 }
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    mutating func int32() throws(TDSProtocolError) -> Int32 { Int32(bitPattern: try uint32()) }

    mutating func uint64() throws(TDSProtocolError) -> UInt64 {
        try need(8)
        var value: UInt64 = 0
        for index in 0..<8 { value |= UInt64(bytes[offset + index]) << UInt64(index * 8) }
        offset += 8
        return value
    }

    mutating func bytes(_ count: Int) throws(TDSProtocolError) -> [UInt8] {
        try need(count)
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    mutating func skip(_ count: Int) throws(TDSProtocolError) {
        try need(count)
        offset += count
    }

    /// `units` UTF-16 code units of text; lone surrogates become U+FFFD.
    mutating func utf16(units: Int) throws(TDSProtocolError) -> String {
        TDSWireText.utf16(try bytes(units * 2))
    }

    mutating func bVarchar() throws(TDSProtocolError) -> String { try utf16(units: Int(try uint8())) }
    mutating func usVarchar() throws(TDSProtocolError) -> String { try utf16(units: Int(try uint16())) }
    mutating func bVarbyte() throws(TDSProtocolError) -> [UInt8] { try bytes(Int(try uint8())) }
}

/// Text helpers the client’s wire code shares.
enum TDSWireText {
    /// UTF-16LE bytes as text: lone surrogates become U+FFFD instead of failing the whole value, and an odd last byte is
    /// dropped.
    static func utf16(_ bytes: some Collection<UInt8>) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        var iterator = bytes.makeIterator()
        while let low = iterator.next(), let high = iterator.next() {
            units.append(UInt16(low) | UInt16(high) << 8)
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// Text as UTF-16LE bytes.
    static func utf16Bytes(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf16.count * 2)
        for unit in text.utf16 { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
        return bytes
    }

    /// "(1 row affected)", "(3 rows affected)": what a statement’s count reads as.
    static func affected(_ count: Int) -> String {
        "(\(count) row\(count == 1 ? "" : "s") affected)"
    }

    /// Bytes as `0x` and upper-case hex, as SQL Server writes binary.
    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var text: [UInt8] = Array("0x".utf8)
        for byte in bytes {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: text, as: UTF8.self)
    }
}
