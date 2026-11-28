import Foundation
import Security

/// A message that breaks SSH's encoding: a length past the end, a negative number where only a positive one fits,
/// a name that isn't ASCII. The sentence says what was wrong, never what the field held.
struct SSHWireError: Error, Hashable, Sendable, CustomStringConvertible {
    var description: String

    init(_ description: String) {
        self.description = description
    }
}

/// Reads SSH's data types (RFC 4251, section 5) from one message, checking every length against what's left, so a
/// hostile length can never read past the end or ask for a huge allocation.
struct SSHReader {
    private let bytes: [UInt8]
    private(set) var offset: Int

    init(_ bytes: [UInt8], offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    init(_ bytes: some Collection<UInt8>) {
        self.init(Array(bytes))
    }

    var remainingCount: Int { bytes.count - offset }
    var isAtEnd: Bool { offset >= bytes.count }

    /// Everything not read yet.
    var remaining: ArraySlice<UInt8> { bytes[offset...] }

    mutating func readByte() throws(SSHWireError) -> UInt8 {
        guard offset < bytes.count else { throw SSHWireError("the message ends early") }
        defer { offset += 1 }
        return bytes[offset]
    }

    /// A boolean: any value other than 0 is true (RFC 4251).
    mutating func readBool() throws(SSHWireError) -> Bool {
        try readByte() != 0
    }

    mutating func readUInt32() throws(SSHWireError) -> UInt32 {
        guard remainingCount >= 4 else { throw SSHWireError("the message ends early") }
        defer { offset += 4 }
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    mutating func readUInt64() throws(SSHWireError) -> UInt64 {
        let high = try readUInt32()
        let low = try readUInt32()
        return UInt64(high) << 32 | UInt64(low)
    }

    /// Exactly `count` bytes.
    mutating func readBytes(_ count: Int) throws(SSHWireError) -> [UInt8] {
        guard count >= 0, count <= remainingCount else { throw SSHWireError("a field runs past the end of the message") }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    /// A `string`: a 32-bit length, then that many bytes.
    mutating func readString() throws(SSHWireError) -> [UInt8] {
        let length = try readUInt32()
        guard Int(length) <= remainingCount else { throw SSHWireError("a string runs past the end of the message") }
        return try readBytes(Int(length))
    }

    /// A `string` that must be valid UTF-8 text.
    mutating func readText() throws(SSHWireError) -> String {
        let raw = try readString()
        guard let text = String(bytes: raw, encoding: .utf8) else { throw SSHWireError("a text field isn’t valid UTF-8") }
        return text
    }

    /// A `name-list`: comma-separated ASCII names, none of them empty (RFC 4251).
    mutating func readNameList() throws(SSHWireError) -> [String] {
        let raw = try readString()
        guard !raw.isEmpty else { return [] }
        guard raw.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { throw SSHWireError("a name list holds a character that isn’t printable ASCII") }
        let names = raw.split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false)
        guard !names.contains(where: \.isEmpty) else { throw SSHWireError("a name list holds an empty name") }
        return names.map { String(decoding: $0, as: UTF8.self) }
    }

    /// An `mpint` that must not be negative, as its magnitude in big-endian bytes without leading zeros (empty for
    /// zero). Leading zero bytes are accepted, as other implementations do; a set top bit (a negative number) isn't.
    mutating func readPositiveMPInt() throws(SSHWireError) -> [UInt8] {
        let raw = try readString()
        if let first = raw.first, first & 0x80 != 0 { throw SSHWireError("a number is negative where it can’t be") }
        return Array(raw.drop { $0 == 0 })
    }

    /// Throws unless every byte was read: messages whose fields are fixed must not carry anything after them.
    func expectEnd() throws(SSHWireError) {
        guard isAtEnd else { throw SSHWireError("the message has \(remainingCount) bytes past its last field") }
    }
}

/// Writes SSH's data types (RFC 4251, section 5).
struct SSHWriter {
    private(set) var bytes: [UInt8] = []

    init() {}

    init(reservingCapacity capacity: Int) {
        bytes.reserveCapacity(capacity)
    }

    mutating func writeByte(_ value: UInt8) {
        bytes.append(value)
    }

    mutating func writeBool(_ value: Bool) {
        bytes.append(value ? 1 : 0)
    }

    mutating func writeUInt32(_ value: UInt32) {
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func writeUInt64(_ value: UInt64) {
        writeUInt32(UInt32(truncatingIfNeeded: value >> 32))
        writeUInt32(UInt32(truncatingIfNeeded: value))
    }

    /// Bytes as they are, without a length.
    mutating func writeRaw(_ raw: some Sequence<UInt8>) {
        bytes.append(contentsOf: raw)
    }

    /// A `string`: a 32-bit length, then the bytes.
    mutating func writeString(_ value: some Collection<UInt8>) {
        writeUInt32(UInt32(value.count))
        bytes.append(contentsOf: value)
    }

    /// A `string` holding UTF-8 text.
    mutating func writeText(_ text: String) {
        writeString(Array(text.utf8))
    }

    mutating func writeNameList(_ names: [String]) {
        writeText(names.joined(separator: ","))
    }

    /// An `mpint` from a non-negative magnitude in big-endian bytes: leading zeros dropped, and a zero byte added when
    /// the top bit is set so the number doesn't read as negative.
    mutating func writePositiveMPInt(_ magnitude: some Collection<UInt8>) {
        let trimmed = magnitude.drop { $0 == 0 }
        if let first = trimmed.first, first & 0x80 != 0 {
            writeUInt32(UInt32(trimmed.count + 1))
            bytes.append(0)
        } else {
            writeUInt32(UInt32(trimmed.count))
        }
        bytes.append(contentsOf: trimmed)
    }
}

extension SSHWriter {
    /// One encoded `string`, for fields built separately (a key blob, a signature).
    static func string(_ value: some Collection<UInt8>) -> [UInt8] {
        var writer = SSHWriter()
        writer.writeString(value)
        return writer.bytes
    }
}

/// Compares two byte sequences in time that depends only on their lengths, for MACs, tags and check values.
func constantTimeEquals(_ a: some Collection<UInt8>, _ b: some Collection<UInt8>) -> Bool {
    guard a.count == b.count else { return false }
    var difference: UInt8 = 0
    for (x, y) in zip(a, b) { difference |= x ^ y }
    return difference == 0
}

/// Random bytes from the system's secure generator.
func secureRandomBytes(_ count: Int) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: count)
    guard count > 0 else { return bytes }
    let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
    // SecRandomCopyBytes doesn't fail in practice; the system generator is the fallback.
    if status != errSecSuccess {
        var generator = SystemRandomNumberGenerator()
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
    }
    return bytes
}

extension Array where Element == UInt8 {
    /// Overwrites the bytes with zeros, for keys and secrets that are no longer needed.
    mutating func wipe() {
        for index in indices { self[index] = 0 }
    }
}
