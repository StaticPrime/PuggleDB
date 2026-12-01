import Foundation

// MARK: Tokens

/// One column of a result set, as COLMETADATA describes it.
struct TDSColumn: Hashable, Sendable {
    /// The column’s name; empty for an expression without an alias.
    var name: String
    /// The type, with the column’s user type (0x50 for rowversion).
    var type: TDSTypeInfo
    var flags: Flags
    /// text, ntext and image columns’ table, in parts ("dbo", "notes").
    var tableName: [String] = []

    /// COLMETADATA’s column flags.
    struct Flags: OptionSet, Hashable, Sendable {
        let rawValue: UInt16
        static let nullable = Flags(rawValue: 0x0001)
        static let caseSensitive = Flags(rawValue: 0x0002)
        static let identity = Flags(rawValue: 0x0010)
        static let computed = Flags(rawValue: 0x0020)
        static let sparseColumnSet = Flags(rawValue: 0x0400)
        static let encrypted = Flags(rawValue: 0x0800)
        static let hidden = Flags(rawValue: 0x2000)
        static let key = Flags(rawValue: 0x4000)
    }
}

/// The end of a statement (DONE), of a procedure (DONEPROC), or of a statement inside a procedure (DONEINPROC).
struct TDSDone: Hashable, Sendable {
    enum Kind: UInt8, Hashable, Sendable {
        case done = 0xFD
        case doneProc = 0xFE
        case doneInProc = 0xFF
    }

    struct Status: OptionSet, Hashable, Sendable {
        let rawValue: UInt16
        /// More results follow in this response.
        static let more = Status(rawValue: 0x0001)
        /// The statement failed.
        static let error = Status(rawValue: 0x0002)
        /// `rowCount` is valid.
        static let count = Status(rawValue: 0x0010)
        /// Acknowledges an attention.
        static let attention = Status(rawValue: 0x0020)
        /// One of several procedure calls sent together, and not the last.
        static let rpcInBatch = Status(rawValue: 0x0080)
        /// A severe error: the result is to be thrown away, and the connection usually ends.
        static let serverError = Status(rawValue: 0x0100)
    }

    var kind: Kind
    var status: Status
    /// The statement’s kind: 0xC1 SELECT, 0xC3 INSERT, 0xC4 DELETE, 0xC5 UPDATE…
    var command: UInt16
    var rowCount: UInt64

    /// A SELECT statement.
    static let selectCommand: UInt16 = 0xC1
    /// INSERT, DELETE, UPDATE and MERGE.
    static let changeCommands: Set<UInt16> = [0xC3, 0xC4, 0xC5, 0x117]

    var hasCount: Bool { status.contains(.count) }
    var isFinal: Bool { !status.contains(.more) }
}

/// An INFO or ERROR token: PRINT output, information, warnings and errors, with every detail SQL Server gives.
struct TDSServerMessage: Hashable, Sendable {
    /// It came as an ERROR token.
    var isError: Bool
    var number: Int
    var state: Int
    /// The severity, 0–25.
    var level: Int
    var text: String
    var server: String
    var procedure: String
    /// The line in the batch or module, from 1; 0 when there’s none.
    var line: Int

    /// The message in the shared layer’s terms: errors are class 11 and up, the rest information.
    var relationalMessage: RelationalMessage {
        RelationalMessage(
            severity: isError && level > 10 ? .error : .info, code: String(number), number: number, state: state, level: level, message: text,
            line: line > 0 ? line : nil, procedure: procedure.isEmpty ? nil : procedure, server: server.isEmpty ? nil : server
        )
    }
}

/// A change to the session the server reports (ENVCHANGE).
enum TDSEnvironmentChange: Hashable, Sendable {
    case database(String)
    case language(String)
    case packetSize(Int)
    /// The database’s collation, which `varchar` parameters use.
    case collation(SQLServerCollation?)
    /// A transaction began; its descriptor goes in every later request.
    case beginTransaction(UInt64)
    case commitTransaction
    case rollbackTransaction
    /// A bound session’s transaction ended.
    case transactionEnded
    /// The reset a request asked for happened.
    case resetAcknowledged
    case mirroringPartner(String)
    /// The server sent the connection elsewhere (Azure’s gateway, read-only routing).
    case routing(host: String, port: Int, database: String?)
    /// A change PuggleDB doesn’t act on.
    case other(UInt8)
}

/// An output parameter’s or a function’s returned value (RETURNVALUE).
struct TDSReturnValue: Hashable, Sendable {
    var ordinal: Int
    /// With its "@".
    var name: String
    /// 1 for an output parameter, 2 for a user-defined function’s value.
    var status: UInt8
    var type: TDSTypeInfo
    var value: TDSValue
}

/// What LOGINACK says: the TDS version and the server’s program and version.
struct TDSLoginAck: Hashable, Sendable {
    var interface: UInt8
    /// 0x74000004 for TDS 7.4, 0x08000000 for 8.0.
    var tdsVersion: UInt32
    var programName: String
    var majorVersion: Int
    var minorVersion: Int
    var build: Int

    /// "7.4", "8.0".
    var tdsVersionText: String {
        switch tdsVersion {
        case 0x0800_0000: "8.0"
        case 0x7400_0004: "7.4"
        case 0x730B_0003: "7.3"
        case 0x730A_0003: "7.3"
        case 0x7209_0002: "7.2"
        default: String(format: "0x%08X", tdsVersion)
        }
    }
}

/// One token of a server’s response.
enum TDSToken: Sendable {
    case columnMetadata([TDSColumn])
    /// A row’s values, in the columns' order.
    case row([TDSValue])
    /// A row read and dropped (past `maxRows`).
    case skippedRow
    case done(TDSDone)
    case message(TDSServerMessage)
    case environment(TDSEnvironmentChange)
    case returnStatus(Int32)
    case returnValue(TDSReturnValue)
    case loginAck(TDSLoginAck)
    /// FEATUREEXTACK: each acknowledged feature’s data, by its ID.
    case featureAck([UInt8: [UInt8]])
    case sspi([UInt8])
    case fedAuthInfo([UInt8])
    /// ORDER, TABNAME, COLINFO and SESSIONSTATE, which PuggleDB reads past.
    case ignored
}

// MARK: The reader

/// Hands a reader the next packet of a response: from the connection’s inbox, or during sign-in from the stream.
typealias TDSPacketSource = @Sendable () async throws -> TDSPacket

/// Reads a response’s tokens from its packets as they arrive. Tokens cross packet boundaries freely and many have no
/// length, so each read awaits more packets only when the bytes it needs haven’t arrived; values can be up to 2 GB,
/// and only as many bytes of each as the caller keeps are held.
///
/// `@unchecked Sendable`: one operation at a time uses a reader, under its connection’s turn.
final class TDSTokenReader: @unchecked Sendable {
    private let source: TDSPacketSource
    private var buffer: [UInt8] = []
    private var position = 0
    /// The current message’s last packet has been taken (or no message has begun).
    private var messageEnded = true
    /// The current result set’s columns.
    private(set) var columns: [TDSColumn]?
    /// Called for every packet taken, for the session ID and the client statistics.
    var onPacket: (@Sendable (TDSPacket) -> Void)?

    init(source: @escaping TDSPacketSource) {
        self.source = source
    }

    /// Bytes taken from packets and not yet read.
    var bufferedCount: Int { buffer.count - position }

    /// The current message has been read to its end.
    var isMessageComplete: Bool { bufferedCount == 0 && messageEnded }

    /// Starts reading the next message: its packets are taken as tokens need them.
    func beginMessage() {
        messageEnded = false
        columns = nil
    }

    // MARK: Bytes

    private func pull() async throws {
        guard !messageEnded else { throw TDSProtocolError("a token cut short at the end of the server’s message") }
        let packet = try await source()
        onPacket?(packet)
        if packet.isEndOfMessage { messageEnded = true }
        if position == buffer.count {
            buffer = packet.payload
        } else {
            buffer = Array(buffer[position...]) + packet.payload
        }
        position = 0
    }

    private func need(_ count: Int) async throws {
        while buffer.count - position < count { try await pull() }
    }

    func uint8() async throws -> UInt8 {
        if buffer.count - position < 1 { try await need(1) }
        defer { position += 1 }
        return buffer[position]
    }

    func uint16() async throws -> UInt16 {
        if buffer.count - position < 2 { try await need(2) }
        defer { position += 2 }
        return UInt16(buffer[position]) | UInt16(buffer[position + 1]) << 8
    }

    func uint32() async throws -> UInt32 {
        if buffer.count - position < 4 { try await need(4) }
        defer { position += 4 }
        return UInt32(buffer[position]) | UInt32(buffer[position + 1]) << 8 | UInt32(buffer[position + 2]) << 16 | UInt32(buffer[position + 3]) << 24
    }

    func uint64() async throws -> UInt64 {
        if buffer.count - position < 8 { try await need(8) }
        var value: UInt64 = 0
        for index in 0..<8 { value |= UInt64(buffer[position + index]) << UInt64(index * 8) }
        position += 8
        return value
    }

    /// `count` bytes, gathered across packets.
    func bytes(_ count: Int) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        if buffer.count - position >= count {
            defer { position += count }
            return Array(buffer[position..<position + count])
        }
        var collected: [UInt8] = []
        collected.reserveCapacity(min(count, 1 << 20))
        var remaining = count
        while remaining > 0 {
            if buffer.count == position { try await pull() }
            let take = min(remaining, buffer.count - position)
            collected.append(contentsOf: buffer[position..<position + take])
            position += take
            remaining -= take
        }
        return collected
    }

    /// Reads past `count` bytes without keeping them.
    func skip(_ count: Int) async throws {
        var remaining = count
        while remaining > 0 {
            if buffer.count == position { try await pull() }
            let take = min(remaining, buffer.count - position)
            position += take
            remaining -= take
        }
    }

    private func bVarchar() async throws -> String {
        TDSWireText.utf16(try await bytes(Int(try await uint8()) * 2))
    }

    private func usVarchar() async throws -> String {
        TDSWireText.utf16(try await bytes(Int(try await uint16()) * 2))
    }

    // MARK: Tokens

    /// What a row’s values keep: each column’s byte limit (nil for all of it), or nothing at all.
    enum RowMode: Sendable {
        case keep([Int?])
        case skip
    }

    /// The next token of the current message, or nil at its end. Throws `TDSProtocolError` for a token PuggleDB
    /// doesn’t know or one that doesn’t make sense, and the source’s error when the connection fails.
    func nextToken(rows mode: RowMode = .keep([])) async throws -> TDSToken? {
        while buffer.count == position {
            if messageEnded { return nil }
            try await pull()
        }
        let token = buffer[position]
        position += 1
        switch token {
        case 0x81:
            let columns = try await columnMetadata()
            self.columns = columns
            return .columnMetadata(columns)
        case 0xD1:
            return try await row(nullBitmap: false, mode: mode)
        case 0xD2:
            return try await row(nullBitmap: true, mode: mode)
        case 0xFD, 0xFE, 0xFF:
            let status = TDSDone.Status(rawValue: try await uint16())
            let command = try await uint16()
            let count = try await uint64()
            return .done(TDSDone(kind: TDSDone.Kind(rawValue: token) ?? .done, status: status, command: command, rowCount: count))
        case 0xAA, 0xAB:
            let length = Int(try await uint16())
            return .message(try Self.message(try await bytes(length), isError: token == 0xAA))
        case 0xE3:
            return .environment(try await environmentChange())
        case 0x79:
            return .returnStatus(Int32(bitPattern: try await uint32()))
        case 0xAC:
            return .returnValue(try await returnValue())
        case 0xAD:
            let length = Int(try await uint16())
            return .loginAck(try Self.loginAck(try await bytes(length)))
        case 0xAE:
            var features: [UInt8: [UInt8]] = [:]
            while true {
                let id = try await uint8()
                if id == 0xFF { break }
                let length = Int(try await uint32())
                guard length <= 1 << 20 else { throw TDSProtocolError("a feature acknowledgement \(length) bytes long") }
                features[id] = try await bytes(length)
            }
            return .featureAck(features)
        case 0xED:
            return .sspi(try await bytes(Int(try await uint16())))
        case 0xEE:
            let length = Int(try await uint32())
            guard length <= 1 << 20 else { throw TDSProtocolError("a FEDAUTHINFO token \(length) bytes long") }
            return .fedAuthInfo(try await bytes(length))
        case 0xE4:
            try await skip(Int(try await uint32()))
            return .ignored
        case 0xA9, 0xA4, 0xA5:
            try await skip(Int(try await uint16()))
            return .ignored
        default:
            throw TDSProtocolError(String(format: "a token PuggleDB doesn’t know (0x%02X)", token))
        }
    }

    // MARK: Column metadata and rows

    private func columnMetadata() async throws -> [TDSColumn] {
        let count = Int(try await uint16())
        guard count != 0xFFFF else { return [] }
        var columns: [TDSColumn] = []
        columns.reserveCapacity(count)
        for _ in 0..<count {
            let userType = try await uint32()
            let flags = TDSColumn.Flags(rawValue: try await uint16())
            var type = try await typeInfo()
            type.userType = userType
            var tableName: [String] = []
            if [.text, .nText, .image].contains(type.type) {
                let parts = Int(try await uint8())
                for _ in 0..<parts { tableName.append(try await usVarchar()) }
            }
            let name = try await bVarchar()
            columns.append(TDSColumn(name: name, type: type, flags: flags, tableName: tableName))
        }
        return columns
    }

    /// TYPE_INFO: the type byte, then whatever that type carries.
    func typeInfo() async throws -> TDSTypeInfo {
        let raw = try await uint8()
        guard let type = TDSTypeID(rawValue: raw) else {
            throw TDSProtocolError(String(format: "a data type PuggleDB doesn’t know (0x%02X)", raw))
        }
        switch type {
        case .null, .int1, .bit, .int2, .int4, .datetime4, .float4, .money, .datetime, .float8, .money4, .int8:
            return TDSTypeInfo(type: type, length: type.fixedLength)
        case .guid, .intN, .bitN, .floatN, .moneyN, .datetimeN, .binary, .varBinary:
            return TDSTypeInfo(type: type, length: Int(try await uint8()))
        case .char, .varChar:
            let length = Int(try await uint8())
            return TDSTypeInfo(type: type, length: length, collation: SQLServerCollation(bytes: try await bytes(5)))
        case .decimalN, .numericN, .decimal, .numeric:
            let length = Int(try await uint8())
            let precision = Int(try await uint8())
            let scale = Int(try await uint8())
            return TDSTypeInfo(type: type, length: length, precision: precision, scale: scale)
        case .dateN:
            return TDSTypeInfo(type: type, length: 3)
        case .timeN, .datetime2N, .datetimeOffsetN:
            return TDSTypeInfo(type: type, scale: Int(try await uint8()))
        case .bigVarChar, .bigChar, .nVarChar, .nChar:
            let length = Int(try await uint16())
            let collation = SQLServerCollation(bytes: try await bytes(5))
            return TDSTypeInfo(type: type, length: length, collation: collation, isPLP: length == TDSTypeInfo.maxLength)
        case .bigVarBinary, .bigBinary:
            let length = Int(try await uint16())
            return TDSTypeInfo(type: type, length: length, isPLP: length == TDSTypeInfo.maxLength)
        case .text, .nText:
            let length = Int(try await uint32())
            return TDSTypeInfo(type: type, length: length, collation: SQLServerCollation(bytes: try await bytes(5)))
        case .image, .sqlVariant:
            return TDSTypeInfo(type: type, length: Int(try await uint32()))
        case .xml:
            var schema: TDSTypeInfo.XMLSchema?
            if try await uint8() & 0x01 != 0 {
                let database = try await bVarchar()
                let owner = try await bVarchar()
                schema = TDSTypeInfo.XMLSchema(database: database, owningSchema: owner, collection: try await usVarchar())
            }
            return TDSTypeInfo(type: type, xmlSchema: schema, isPLP: true)
        case .udt:
            let length = Int(try await uint16())
            let database = try await bVarchar()
            let schema = try await bVarchar()
            let name = try await bVarchar()
            let assembly = try await usVarchar()
            return TDSTypeInfo(type: type, length: length, udt: TDSTypeInfo.UDT(database: database, schema: schema, typeName: name, assemblyQualifiedName: assembly),
                               isPLP: true)
        case .json:
            return TDSTypeInfo(type: type, isPLP: true)
        case .vector:
            let length = Int(try await uint16())
            return TDSTypeInfo(type: type, length: length, scale: Int(try await uint8()))
        case .tvp:
            throw TDSProtocolError("a table-valued type in a result")
        }
    }

    private func row(nullBitmap: Bool, mode: RowMode) async throws -> TDSToken {
        guard let columns else { throw TDSProtocolError("a row without column metadata") }
        var nulls: [UInt8] = []
        if nullBitmap { nulls = try await bytes((columns.count + 7) / 8) }
        switch mode {
        case .skip:
            for (index, column) in columns.enumerated() where !nullBitmap || nulls[index / 8] & (1 << (index % 8)) == 0 {
                try await skipValue(column.type)
            }
            return .skippedRow
        case .keep(let limits):
            var values: [TDSValue] = []
            values.reserveCapacity(columns.count)
            for (index, column) in columns.enumerated() {
                if nullBitmap, nulls[index / 8] & (1 << (index % 8)) != 0 {
                    values.append(.null)
                } else {
                    values.append(try await value(column.type, keep: index < limits.count ? limits[index] : nil))
                }
            }
            return .row(values)
        }
    }

    /// One value of `type`, keeping at most `keep` bytes of it (nil for all) and reading past the rest.
    func value(_ type: TDSTypeInfo, keep: Int?) async throws -> TDSValue {
        switch type.valueClass {
        case .fixed(let length):
            return TDSValue(bytes: Data(try await bytes(length)))
        case .byteLength:
            let length = Int(try await uint8())
            if length == 0 { return .null }
            return TDSValue(bytes: Data(try await bytes(length)))
        case .ushortLength:
            let length = try await uint16()
            if length == 0xFFFF { return .null }
            return try await capped(Int(length), keep: keep)
        case .textPointer:
            let pointer = Int(try await uint8())
            if pointer == 0 { return .null }
            try await skip(pointer + 8)
            return try await capped(Int(try await uint32()), keep: keep)
        case .variant:
            let length = Int(try await uint32())
            if length == 0 { return .null }
            return TDSValue(bytes: Data(try await bytes(length)))
        case .plp:
            let total = try await uint64()
            if total == UInt64.max { return .null }
            var kept: [UInt8] = []
            var seen = 0
            while true {
                let chunk = Int(try await uint32())
                if chunk == 0 { break }
                let room = keep.map { max($0 - kept.count, 0) } ?? chunk
                let take = min(room, chunk)
                if take > 0 { kept.append(contentsOf: try await bytes(take)) }
                if chunk > take { try await skip(chunk - take) }
                seen += chunk
            }
            let isTruncated = seen > kept.count
            return TDSValue(bytes: Data(kept), totalLength: isTruncated ? seen : nil, isTruncated: isTruncated)
        }
    }

    private func capped(_ length: Int, keep: Int?) async throws -> TDSValue {
        guard let keep, keep < length else { return TDSValue(bytes: Data(try await bytes(length))) }
        let kept = try await bytes(keep)
        try await skip(length - keep)
        return TDSValue(bytes: Data(kept), totalLength: length, isTruncated: true)
    }

    private func skipValue(_ type: TDSTypeInfo) async throws {
        switch type.valueClass {
        case .fixed(let length): try await skip(length)
        case .byteLength: try await skip(Int(try await uint8()))
        case .ushortLength:
            let length = try await uint16()
            if length != 0xFFFF { try await skip(Int(length)) }
        case .textPointer:
            let pointer = Int(try await uint8())
            if pointer != 0 {
                try await skip(pointer + 8)
                try await skip(Int(try await uint32()))
            }
        case .variant: try await skip(Int(try await uint32()))
        case .plp:
            if try await uint64() == UInt64.max { return }
            while true {
                let chunk = Int(try await uint32())
                if chunk == 0 { break }
                try await skip(chunk)
            }
        }
    }

    private func returnValue() async throws -> TDSReturnValue {
        let ordinal = Int(try await uint16())
        let name = try await bVarchar()
        let status = try await uint8()
        let userType = try await uint32()
        _ = try await uint16()
        var type = try await typeInfo()
        type.userType = userType
        let value = try await value(type, keep: nil)
        return TDSReturnValue(ordinal: ordinal, name: name, status: status, type: type, value: value)
    }

    private func environmentChange() async throws -> TDSEnvironmentChange {
        let length = Int(try await uint16())
        let body = try await bytes(length)
        guard let type = body.first else { return .other(0) }
        if type == 15, length == 1 {
            // Promote transaction: the DTC token follows outside the length.
            try await skip(Int(try await uint32()))
            try await skip(1)
            return .other(type)
        }
        var reader = TDSByteReader(body, from: 1)
        switch type {
        case 1: return .database(try reader.bVarchar())
        case 2: return .language(try reader.bVarchar())
        case 4: return .packetSize(Int(try reader.bVarchar()) ?? TDSPackets.initialSize)
        case 7: return .collation(SQLServerCollation(bytes: try reader.bVarbyte()))
        case 8:
            let descriptor = try reader.bVarbyte()
            return .beginTransaction(Self.descriptor(descriptor))
        case 9: return .commitTransaction
        case 10: return .rollbackTransaction
        case 17: return .transactionEnded
        case 18: return .resetAcknowledged
        case 13: return .mirroringPartner(try reader.bVarchar())
        case 20, 21:
            let valueLength = Int(try reader.uint16())
            guard valueLength >= 5, try reader.uint8() == 0 else { throw TDSProtocolError("a routing change that isn’t to a TCP address") }
            let port = Int(try reader.uint16())
            let host = try reader.usVarchar()
            let database = type == 21 ? try reader.usVarchar() : nil
            guard (1...65_535).contains(port), !host.isEmpty else { throw TDSProtocolError("a routing change without a host and port") }
            return .routing(host: host, port: port, database: database)
        default: return .other(type)
        }
    }

    private static func descriptor(_ bytes: [UInt8]) -> UInt64 {
        var value: UInt64 = 0
        for (index, byte) in bytes.prefix(8).enumerated() { value |= UInt64(byte) << UInt64(index * 8) }
        return value
    }

    static func message(_ body: [UInt8], isError: Bool) throws(TDSProtocolError) -> TDSServerMessage {
        var reader = TDSByteReader(body)
        let number = Int(try reader.int32())
        let state = Int(try reader.uint8())
        let level = Int(try reader.uint8())
        let text = try reader.usVarchar()
        let server = try reader.bVarchar()
        let procedure = try reader.bVarchar()
        let line = reader.remaining >= 4 ? Int(try reader.int32()) : Int(try reader.uint16())
        return TDSServerMessage(isError: isError, number: number, state: state, level: level, text: text, server: server, procedure: procedure, line: line)
    }

    static func loginAck(_ body: [UInt8]) throws(TDSProtocolError) -> TDSLoginAck {
        var reader = TDSByteReader(body)
        let interface = try reader.uint8()
        let version = try reader.uint32BE()
        let program = try reader.bVarchar().trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        let major = Int(try reader.uint8())
        let minor = Int(try reader.uint8())
        let build = Int(try reader.uint8()) << 8 | Int(try reader.uint8())
        return TDSLoginAck(interface: interface, tdsVersion: version, programName: program, majorVersion: major, minorVersion: minor, build: build)
    }
}
