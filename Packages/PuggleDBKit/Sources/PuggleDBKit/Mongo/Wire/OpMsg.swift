/// An OP_MSG (opcode 2013), the only message MongoDB 3.6 and later need: a 16-byte header, flag
/// bits, then sections. Exactly one section is the command body (kind 0, one BSON document); any
/// number are document sequences (kind 1), which carry a write's statements beside the body so a
/// write isn't bound by the 16 MiB document limit.
///
/// Layout, all integers little-endian:
///
///     header:    messageLength int32 · requestID int32 · responseTo int32 · opCode int32 (2013)
///     flagBits:  uint32
///     sections:  kind 0: 0x00 · document
///                kind 1: 0x01 · size int32 · identifier cstring · documents…
///                (size counts itself, the identifier and the documents, not the kind byte)
///     checksum:  uint32 CRC-32C of everything before it, when `checksumPresent` is set
struct OpMsg: Hashable, Sendable {
    static let opCode: Int32 = 2013
    static let headerSize = 16
    /// The smallest whole message: the header, the flags and a body section holding `{}`.
    static let minimumSize = headerSize + 4 + 1 + 5

    struct Flags: OptionSet, Hashable, Sendable {
        let rawValue: UInt32

        /// The message ends with a CRC-32C checksum.
        static let checksumPresent = Flags(rawValue: 1 << 0)
        /// Another message follows without a request: the sender won't wait for an answer.
        static let moreToCome = Flags(rawValue: 1 << 1)
        /// The client accepts several replies to one request (exhaust cursors).
        static let exhaustAllowed = Flags(rawValue: 1 << 16)

        /// Bits 0–15 are required: a reader must refuse a message with one it doesn't know.
        static let requiredBits: UInt32 = 0xFFFF
        static let knownRequired: Flags = [.checksumPresent, .moreToCome]
    }

    /// A kind-1 section: documents named by `identifier` (`documents`, `updates` or `deletes`),
    /// which the server reads as that field of the body.
    struct DocumentSequence: Hashable, Sendable {
        var identifier: String
        /// Each a whole, framed BSON document.
        var documents: [ArraySlice<UInt8>]

        init(identifier: String, documents: [ArraySlice<UInt8>]) {
            self.identifier = identifier
            self.documents = documents
        }
    }

    var requestID: Int32
    var responseTo: Int32
    var flags: Flags
    /// The kind-0 section: one framed BSON document.
    var body: ArraySlice<UInt8>
    var sequences: [DocumentSequence]

    init(requestID: Int32, responseTo: Int32 = 0, flags: Flags = [], body: some Collection<UInt8>, sequences: [DocumentSequence] = []) {
        self.requestID = requestID
        self.responseTo = responseTo
        self.flags = flags
        self.body = ArraySlice(body)
        self.sequences = sequences
    }

    // MARK: Encoding

    /// The message's size once encoded.
    var encodedSize: Int {
        var size = Self.headerSize + 4 + 1 + body.count
        for sequence in sequences {
            size += 1 + Self.sequenceSize(sequence)
        }
        if flags.contains(.checksumPresent) { size += 4 }
        return size
    }

    /// A kind-1 section's size field: itself, the identifier and its NUL, and the documents.
    private static func sequenceSize(_ sequence: DocumentSequence) -> Int {
        4 + sequence.identifier.utf8.count + 1 + sequence.documents.reduce(0) { $0 + $1.count }
    }

    func encoded() -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(encodedSize)
        Self.append(Int32(truncatingIfNeeded: encodedSize), to: &bytes)
        Self.append(requestID, to: &bytes)
        Self.append(responseTo, to: &bytes)
        Self.append(Self.opCode, to: &bytes)
        Self.append(Int32(bitPattern: flags.rawValue), to: &bytes)
        bytes.append(0)
        bytes.append(contentsOf: body)
        for sequence in sequences {
            bytes.append(1)
            Self.append(Int32(truncatingIfNeeded: Self.sequenceSize(sequence)), to: &bytes)
            bytes.append(contentsOf: sequence.identifier.utf8)
            bytes.append(0)
            for document in sequence.documents {
                bytes.append(contentsOf: document)
            }
        }
        if flags.contains(.checksumPresent) {
            Self.append(Int32(bitPattern: CRC32C.checksum(bytes)), to: &bytes)
        }
        return bytes
    }

    private static func append(_ value: Int32, to bytes: inout [UInt8]) {
        let raw = UInt32(bitPattern: value)
        bytes.append(UInt8(truncatingIfNeeded: raw))
        bytes.append(UInt8(truncatingIfNeeded: raw >> 8))
        bytes.append(UInt8(truncatingIfNeeded: raw >> 16))
        bytes.append(UInt8(truncatingIfNeeded: raw >> 24))
    }

    // MARK: Decoding

    /// The message's opcode, read from its header, so a reply of another kind can be named.
    static func opCode(of message: [UInt8]) -> Int32? {
        guard message.count >= headerSize else { return nil }
        return readInt32(message, at: 12)
    }

    /// Reads one whole message, checking its framing, its flags, its checksum when it has one,
    /// and that every section fills exactly the space it claims.
    init(decoding message: [UInt8]) throws(WireProtocolError) {
        guard message.count >= Self.headerSize else {
            throw WireProtocolError("a message needs at least \(Self.headerSize) bytes, not \(message.count)")
        }
        let length = Int(Self.readInt32(message, at: 0))
        guard length == message.count else {
            throw WireProtocolError("the message says it's \(length) bytes long, but it's \(message.count)")
        }
        let opCode = Self.readInt32(message, at: 12)
        guard opCode == Self.opCode else { throw WireProtocolError.unsupportedOpCode(opCode) }
        guard message.count >= Self.minimumSize else {
            throw WireProtocolError("an OP_MSG needs at least \(Self.minimumSize) bytes, not \(message.count)")
        }
        requestID = Self.readInt32(message, at: 4)
        responseTo = Self.readInt32(message, at: 8)
        let rawFlags = UInt32(bitPattern: Self.readInt32(message, at: 16))
        let unknownRequired = rawFlags & Flags.requiredBits & ~Flags.knownRequired.rawValue
        guard unknownRequired == 0 else {
            throw WireProtocolError("the message sets flag bits this client doesn't know (0x\(String(unknownRequired, radix: 16)))")
        }
        flags = Flags(rawValue: rawFlags)
        var end = message.count
        if flags.contains(.checksumPresent) {
            guard message.count >= Self.minimumSize + 4 else { throw WireProtocolError("the message is too short to hold its checksum") }
            end -= 4
            let expected = UInt32(bitPattern: Self.readInt32(message, at: end))
            let actual = CRC32C.checksum(message[0..<end])
            guard expected == actual else {
                throw WireProtocolError("the message's checksum doesn't match its contents, so it was damaged on the way")
            }
        }
        var body: ArraySlice<UInt8>?
        var sequences: [DocumentSequence] = []
        var index = Self.headerSize + 4
        while index < end {
            let kind = message[index]
            index += 1
            switch kind {
            case 0:
                let document = try Self.document(in: message, at: index, end: end, what: "the body")
                guard body == nil else { throw WireProtocolError("the message has more than one body section") }
                body = document
                index += document.count
            case 1:
                guard index + 4 <= end else { throw WireProtocolError("a document sequence is cut short") }
                let size = Int(Self.readInt32(message, at: index))
                guard size >= 5, index + size <= end else {
                    throw WireProtocolError("a document sequence says it's \(size) bytes long, which doesn't fit the message")
                }
                let sectionEnd = index + size
                var cursor = index + 4
                guard let terminator = message[cursor..<sectionEnd].firstIndex(of: 0) else {
                    throw WireProtocolError("a document sequence's name has no terminating NUL")
                }
                let identifier = String(decoding: message[cursor..<terminator], as: UTF8.self)
                guard identifier.utf8.elementsEqual(message[cursor..<terminator]), !identifier.isEmpty else {
                    throw WireProtocolError("a document sequence's name isn't valid text")
                }
                cursor = terminator + 1
                var documents: [ArraySlice<UInt8>] = []
                while cursor < sectionEnd {
                    let document = try Self.document(in: message, at: cursor, end: sectionEnd, what: "a document in sequence “\(identifier)”")
                    documents.append(document)
                    cursor += document.count
                }
                sequences.append(DocumentSequence(identifier: identifier, documents: documents))
                index = sectionEnd
            default:
                throw WireProtocolError("the message has a section of unknown kind \(kind)")
            }
        }
        guard let body else { throw WireProtocolError("the message has no body section") }
        self.body = body
        self.sequences = sequences
    }

    /// One framed document starting at `start`: a length of at least 5 that fits before `end`,
    /// and a trailing NUL. Its contents are read later.
    private static func document(in message: [UInt8], at start: Int, end: Int, what: String) throws(WireProtocolError) -> ArraySlice<UInt8> {
        guard start + 4 <= end else { throw WireProtocolError("\(what) is cut short") }
        let length = Int(readInt32(message, at: start))
        guard length >= 5, start + length <= end else {
            throw WireProtocolError("\(what) says it's \(length) bytes long, which doesn't fit the message")
        }
        guard message[start + length - 1] == 0 else { throw WireProtocolError("\(what) doesn't end with a NUL byte") }
        return message[start..<start + length]
    }

    private static func readInt32(_ bytes: [UInt8], at offset: Int) -> Int32 {
        Int32(bitPattern: UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24)
    }
}

extension OpMsg {
    /// The body with each document sequence added as an array field of the same name, as the
    /// server reads it: what an in-process server receives.
    func foldedBody() throws(BSONDecodingError) -> BSONDocument {
        var document = try BSONDocument(bsonBytes: body, maxLevels: BSONNesting.maxCommandLevels)
        for sequence in sequences {
            var values: [BSONValue] = []
            values.reserveCapacity(sequence.documents.count)
            for bytes in sequence.documents {
                values.append(.document(try BSONDocument(bsonBytes: bytes, maxLevels: BSONNesting.maxCommandLevels)))
            }
            document[sequence.identifier] = .array(values)
        }
        return document
    }
}

/// A message that breaks the wire protocol: the connection it came on can't be trusted after it.
struct WireProtocolError: Error, Hashable, Sendable, CustomStringConvertible {
    var reason: String

    init(_ reason: String) {
        self.reason = reason
    }

    static func unsupportedOpCode(_ opCode: Int32) -> WireProtocolError {
        switch opCode {
        case 1: WireProtocolError("the server answered in the legacy OP_REPLY format, which servers before MongoDB 3.6 use")
        case 2012: WireProtocolError("the server answered with a compressed message, which this client never asked for")
        default: WireProtocolError("the server answered with a message of unknown kind (opcode \(opCode))")
        }
    }

    var description: String { "The server’s reply couldn’t be read: \(reason)." }
}
