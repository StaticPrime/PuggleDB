import Foundation

/// A value as the app shows it after the connection’s compression setting has been applied.
public struct RedisDecompressionResult: Hashable, Sendable {
    /// The bytes to format: decompressed, or the value as it’s stored.
    public var data: Data
    /// The algorithm that decompressed the value; nil when it’s shown as stored.
    public var compression: RedisCompression?
    /// Why a value that looked compressed with the connection’s algorithm couldn’t be decompressed, or why one that
    /// looks compressed with a different algorithm is shown as stored; nil otherwise.
    public var problem: String?

    /// A result showing `data`, decompressed with `compression` when that’s given.
    public init(data: Data, compression: RedisCompression? = nil, problem: String? = nil) {
        self.data = data
        self.compression = compression
        self.problem = problem
    }

    /// Whether the value was decompressed (and so can’t be edited, since PuggleDB never compresses).
    public var isDecompressed: Bool { compression != nil }
}

/// Shows values an app stored compressed, following the connection’s compression setting
/// (`RedisProfile.compression`). Every algorithm is decoded here in Swift (GZIP, zlib and Brotli through the Compression
/// framework), and output stops at a limit so a small value can’t expand without end.
public enum RedisDecompressor {
    /// The most a value may decompress to: 512 MiB.
    public static let defaultLimit = 512 << 20

    /// The algorithm a value’s first bytes say it was compressed with: GZIP (`1F 8B`), Zstandard (`28 B5 2F FD`) and
    /// LZ4 frames (`04 22 4D 18`, or `02 21 4C 18` for the legacy frame) carry magic numbers, and the value must be
    /// longer than its magic number. Snappy, Brotli and zlib have none, so they’re never detected.
    public static func detectedCompression(_ data: Data) -> RedisCompression? {
        let magics: [(RedisCompression, [UInt8])] = [
            (.gzip, [0x1F, 0x8B]), (.zstd, [0x28, 0xB5, 0x2F, 0xFD]), (.lz4, [0x04, 0x22, 0x4D, 0x18]), (.lz4, [0x02, 0x21, 0x4C, 0x18]),
        ]
        for (algorithm, magic) in magics where data.count > magic.count && data.prefix(magic.count).elementsEqual(magic) {
            return algorithm
        }
        return nil
    }

    /// A value as the connection’s compression `setting` says to show it:
    /// - with no setting (`.none`), always as stored;
    /// - when the value carries a different algorithm’s magic number, as stored;
    /// - when it carries the setting’s own magic number, decompressed, or as stored (with the reason) when that fails;
    /// - otherwise decompressed with the setting’s algorithm only when that succeeds and changes the bytes, since
    ///   Snappy, Brotli and zlib values carry no magic number to tell them from values that were never compressed.
    public static func decompress(_ data: Data, setting: RedisCompression, limit: Int = defaultLimit) -> RedisDecompressionResult {
        guard setting != .none else { return RedisDecompressionResult(data: data) }
        let detected = detectedCompression(data)
        if let detected, detected != setting {
            return RedisDecompressionResult(data: data, problem: "The value starts like \(detected.displayName) data, but the connection decompresses \(setting.displayName), so it’s shown as stored.")
        }
        do {
            let output = try decompressed(data, with: setting, limit: limit)
            if detected == nil, output == data { return RedisDecompressionResult(data: data) }
            return RedisDecompressionResult(data: output, compression: setting)
        } catch {
            return RedisDecompressionResult(data: data, problem: detected == setting ? error.localizedDescription : nil)
        }
    }

    /// Decompresses a value with one algorithm, throwing when the bytes aren’t in its format, are damaged (a checksum
    /// that doesn’t match), need a dictionary, or would expand past `limit`. `.none` gives the bytes back as they are.
    public static func decompressed(_ data: Data, with algorithm: RedisCompression, limit: Int = defaultLimit) throws(RedisDecompressError) -> Data {
        let bytes = [UInt8](data)
        do throws(RedisDecompressProblem) {
            switch algorithm {
            case .none: return data
            case .gzip: return try RedisDecompressDeflate.gunzip(bytes, limit: limit)
            case .phpGZCompress: return try RedisDecompressDeflate.zlib(bytes, limit: limit)
            case .brotli: return try RedisDecompressDeflate.brotli(bytes, limit: limit)
            case .zstd: return try RedisDecompressZstd.decompress(bytes, limit: limit)
            case .lz4: return try RedisDecompressLZ4.decompress(bytes, limit: limit)
            case .snappy: return try RedisDecompressSnappy.decompress(bytes, limit: limit)
            }
        } catch {
            throw RedisDecompressError(algorithm: algorithm, reason: error.reason)
        }
    }
}
