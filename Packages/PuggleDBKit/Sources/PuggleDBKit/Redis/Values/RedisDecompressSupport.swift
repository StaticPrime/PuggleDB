import Foundation

/// Why a value couldn’t be decompressed with an algorithm.
public struct RedisDecompressError: Error, Hashable, Sendable, LocalizedError {
    /// The algorithm the value was decompressed with.
    public var algorithm: RedisCompression
    /// What was wrong, as a clause: “the checksum doesn’t match”.
    public var reason: String

    /// An error for an algorithm and a reason clause.
    public init(algorithm: RedisCompression, reason: String) {
        self.algorithm = algorithm
        self.reason = reason
    }

    /// A sentence: “Couldn’t decompress the value as Zstandard: the content checksum doesn’t match.”
    public var errorDescription: String? { "Couldn’t decompress the value as \(algorithm.displayName): \(reason)." }
}

/// Why compressed bytes couldn’t be read, as a clause; it becomes a `RedisDecompressError`.
package struct RedisDecompressProblem: Error, Hashable {
    package var reason: String

    init(_ reason: String) {
        self.reason = reason
    }

    static let truncated = RedisDecompressProblem("the compressed data ends too soon")
    static let corrupt = RedisDecompressProblem("the compressed data is damaged")

    static func tooLarge(_ limit: Int) -> RedisDecompressProblem {
        RedisDecompressProblem("it would decompress to more than \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .binary)), more than PuggleDB shows")
    }
}

// MARK: Output

/// The bytes a decompressor writes, growing as needed but never past a limit, so a small value that would expand
/// enormously (a decompression bomb) stops early.
struct RedisDecompressOutput {
    /// The buffer; only the first `count` bytes are output.
    private(set) var storage: [UInt8]
    private(set) var count = 0
    let limit: Int

    init(limit: Int, expected: Int = 0) {
        self.limit = limit
        storage = [UInt8](repeating: 0, count: min(max(expected, 0), limit))
    }

    /// Makes room for `extra` more bytes, or throws when that would pass the limit.
    mutating func reserve(_ extra: Int) throws(RedisDecompressProblem) {
        let needed = count + extra
        guard extra >= 0, needed <= limit else { throw .tooLarge(limit) }
        if needed > storage.count {
            let grown = min(limit, max(needed, storage.count * 2, 4096))
            storage.append(contentsOf: repeatElement(0, count: grown - storage.count))
        }
    }

    mutating func append(_ byte: UInt8) throws(RedisDecompressProblem) {
        try reserve(1)
        storage[count] = byte
        count += 1
    }

    mutating func append(_ bytes: UnsafeBufferPointer<UInt8>) throws(RedisDecompressProblem) {
        guard !bytes.isEmpty else { return }
        try reserve(bytes.count)
        let start = count
        storage.withUnsafeMutableBufferPointer { buffer in
            (buffer.baseAddress! + start).update(from: bytes.baseAddress!, count: bytes.count)
        }
        count += bytes.count
    }

    mutating func append(_ bytes: ArraySlice<UInt8>) throws(RedisDecompressProblem) {
        var problem: RedisDecompressProblem?
        bytes.withUnsafeBufferPointer { buffer in
            do throws(RedisDecompressProblem) { try append(buffer) } catch { problem = error }
        }
        if let problem { throw problem }
    }

    /// Appends `length` copies of a byte.
    mutating func append(repeating byte: UInt8, count length: Int) throws(RedisDecompressProblem) {
        try reserve(length)
        let start = count
        storage.withUnsafeMutableBufferPointer { buffer in
            (buffer.baseAddress! + start).update(repeating: byte, count: length)
        }
        count += length
    }

    /// Copies `length` bytes starting `distance` bytes back, overlapping as LZ77 matches do (a distance of 1 repeats the
    /// last byte). The caller has checked that `distance` reaches no further back than the output goes.
    mutating func copyMatch(distance: Int, length: Int) throws(RedisDecompressProblem) {
        guard distance > 0, distance <= count else { throw .corrupt }
        try reserve(length)
        let start = count
        storage.withUnsafeMutableBufferPointer { buffer in
            let base = buffer.baseAddress!
            if distance >= length {
                (base + start).update(from: base + start - distance, count: length)
            } else {
                var source = start - distance
                for destination in start..<(start + length) {
                    base[destination] = base[source]
                    source += 1
                }
            }
        }
        count += length
    }

    /// The output so far.
    var bytes: ArraySlice<UInt8> { storage[..<count] }

    func data() -> Data { Data(storage[..<count]) }
}

// MARK: Checksums

/// The checksums the compressed formats carry.
package enum RedisDecompressChecksum {
    private static let crc32Table: [UInt32] = table(polynomial: 0xEDB8_8320)
    private static let crc32cTable: [UInt32] = table(polynomial: 0x82F6_3B78)

    private static func table(polynomial: UInt32) -> [UInt32] {
        (0..<256).map { index in
            var value = UInt32(index)
            for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ polynomial : value >> 1 }
            return value
        }
    }

    /// CRC-32 as GZIP uses it (the ISO-HDLC polynomial, reflected).
    package static func crc32<Bytes: Sequence<UInt8>>(_ bytes: Bytes) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes { crc = crc32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return ~crc
    }

    /// CRC-32C (Castagnoli), as Snappy’s framing uses it.
    static func crc32c<Bytes: Sequence<UInt8>>(_ bytes: Bytes) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes { crc = crc32cTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return ~crc
    }

    /// Adler-32, as zlib uses it.
    static func adler32<Bytes: Sequence<UInt8>>(_ bytes: Bytes) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        var pending = 0
        for byte in bytes {
            a += UInt32(byte)
            b += a
            pending += 1
            // 5552 bytes is the most that can be summed before the 32-bit sums could overflow.
            if pending == 5552 {
                a %= 65521
                b %= 65521
                pending = 0
            }
        }
        return (b % 65521) << 16 | (a % 65521)
    }

    // MARK: xxHash

    /// Rotates left.
    private static func rotl(_ value: UInt32, _ count: UInt32) -> UInt32 {
        value << count | value >> (32 - count)
    }

    /// Rotates left.
    private static func rotl(_ value: UInt64, _ count: UInt64) -> UInt64 {
        value << count | value >> (64 - count)
    }

    private static let prime32: (UInt32, UInt32, UInt32, UInt32, UInt32) = (0x9E37_79B1, 0x85EB_CA77, 0xC2B2_AE3D, 0x27D4_EB2F, 0x1656_67B1)

    /// xxHash32 with seed 0, as LZ4 frames use it.
    static func xxh32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        bytes.withUnsafeBufferPointer { xxh32($0) }
    }

    static func xxh32(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        let (p1, p2, p3, p4, p5) = prime32
        func read32(_ at: Int) -> UInt32 {
            UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
        }
        func round(_ accumulator: UInt32, _ input: UInt32) -> UInt32 {
            rotl(accumulator &+ input &* p2, 13) &* p1
        }
        let length = bytes.count
        var index = 0
        var hash: UInt32
        if length >= 16 {
            var v1 = p1 &+ p2
            var v2 = p2
            var v3: UInt32 = 0
            var v4 = 0 &- p1
            while index + 16 <= length {
                v1 = round(v1, read32(index))
                v2 = round(v2, read32(index + 4))
                v3 = round(v3, read32(index + 8))
                v4 = round(v4, read32(index + 12))
                index += 16
            }
            hash = rotl(v1, 1) &+ rotl(v2, 7) &+ rotl(v3, 12) &+ rotl(v4, 18)
        } else {
            hash = p5
        }
        hash = hash &+ UInt32(truncatingIfNeeded: length)
        while index + 4 <= length {
            hash = rotl(hash &+ read32(index) &* p3, 17) &* p4
            index += 4
        }
        while index < length {
            hash = rotl(hash &+ UInt32(bytes[index]) &* p5, 11) &* p1
            index += 1
        }
        hash ^= hash >> 15
        hash = hash &* p2
        hash ^= hash >> 13
        hash = hash &* p3
        hash ^= hash >> 16
        return hash
    }

    private static let prime64: (UInt64, UInt64, UInt64, UInt64, UInt64) = (
        0x9E37_79B1_85EB_CA87, 0xC2B2_AE3D_27D4_EB4F, 0x1656_67B1_9E37_79F9, 0x85EB_CA77_C2B2_AE63, 0x27D4_EB2F_1656_67C5
    )

    /// xxHash64 with seed 0, as Zstandard’s content checksum uses it (its lowest 32 bits).
    static func xxh64(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        bytes.withUnsafeBufferPointer { xxh64($0) }
    }

    static func xxh64(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt64 {
        let (p1, p2, p3, p4, p5) = prime64
        func read64(_ at: Int) -> UInt64 {
            var value: UInt64 = 0
            for offset in (0..<8).reversed() { value = value << 8 | UInt64(bytes[at + offset]) }
            return value
        }
        func read32(_ at: Int) -> UInt64 {
            UInt64(bytes[at]) | UInt64(bytes[at + 1]) << 8 | UInt64(bytes[at + 2]) << 16 | UInt64(bytes[at + 3]) << 24
        }
        func round(_ accumulator: UInt64, _ input: UInt64) -> UInt64 {
            rotl(accumulator &+ input &* p2, 31) &* p1
        }
        func merge(_ hash: UInt64, _ value: UInt64) -> UInt64 {
            (hash ^ round(0, value)) &* p1 &+ p4
        }
        let length = bytes.count
        var index = 0
        var hash: UInt64
        if length >= 32 {
            var v1 = p1 &+ p2
            var v2 = p2
            var v3: UInt64 = 0
            var v4 = 0 &- p1
            while index + 32 <= length {
                v1 = round(v1, read64(index))
                v2 = round(v2, read64(index + 8))
                v3 = round(v3, read64(index + 16))
                v4 = round(v4, read64(index + 24))
                index += 32
            }
            hash = rotl(v1, 1) &+ rotl(v2, 7) &+ rotl(v3, 12) &+ rotl(v4, 18)
            hash = merge(hash, v1)
            hash = merge(hash, v2)
            hash = merge(hash, v3)
            hash = merge(hash, v4)
        } else {
            hash = p5
        }
        hash = hash &+ UInt64(length)
        while index + 8 <= length {
            hash ^= round(0, read64(index))
            hash = rotl(hash, 27) &* p1 &+ p4
            index += 8
        }
        if index + 4 <= length {
            hash ^= read32(index) &* p1
            hash = rotl(hash, 23) &* p2 &+ p3
            index += 4
        }
        while index < length {
            hash ^= UInt64(bytes[index]) &* p5
            hash = rotl(hash, 11) &* p1
            index += 1
        }
        hash ^= hash >> 33
        hash = hash &* p2
        hash ^= hash >> 29
        hash = hash &* p3
        hash ^= hash >> 32
        return hash
    }
}

// MARK: Reading

/// Little-endian reads with bounds checks, for the compressed formats’ headers.
enum RedisDecompressRead {
    static func littleEndian(_ bytes: [UInt8], at index: Int, count: Int) throws(RedisDecompressProblem) -> UInt64 {
        guard index >= 0, count >= 0, index + count <= bytes.count else { throw .truncated }
        var value: UInt64 = 0
        for offset in (0..<count).reversed() { value = value << 8 | UInt64(bytes[index + offset]) }
        return value
    }

    static func bigEndian(_ bytes: [UInt8], at index: Int, count: Int) throws(RedisDecompressProblem) -> UInt64 {
        guard index >= 0, count >= 0, index + count <= bytes.count else { throw .truncated }
        var value: UInt64 = 0
        for offset in 0..<count { value = value << 8 | UInt64(bytes[index + offset]) }
        return value
    }
}
