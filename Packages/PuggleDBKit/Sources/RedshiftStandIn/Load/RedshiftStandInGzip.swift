import Compression
import Foundation
import PuggleDBKit

/// GZIP (RFC 1952) for COPY's GZIP files and UNLOAD's: written here as one member around a raw DEFLATE stream, read
/// with PuggleDBKit's own decoder (`RedisDecompressDeflate.gunzip`), which checks each member's CRC-32 and size.
package enum RedshiftStandInGzip {
    /// The most a COPY file may decompress to: the stand-in keeps files in memory.
    package static let limit = 256 << 20

    /// `data` as a GZIP file: no file name, time 0, so the same data always gives the same bytes.
    package static func gzip(_ data: Data) -> Data {
        var output = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        output.append(deflate(data))
        var crc = RedisDecompressChecksum.crc32(data).littleEndian
        var size = UInt32(truncatingIfNeeded: data.count).littleEndian
        withUnsafeBytes(of: &crc) { output.append(contentsOf: $0) }
        withUnsafeBytes(of: &size) { output.append(contentsOf: $0) }
        return output
    }

    /// What a GZIP file holds, all its members one after another; nil when it isn't GZIP, is damaged, or decompresses to
    /// more than `limit` bytes.
    package static func gunzip(_ data: Data, limit: Int = limit) -> Data? {
        try? RedisDecompressDeflate.gunzip(Array(data), limit: limit)
    }

    /// Raw DEFLATE (RFC 1951), as the Compression framework's zlib algorithm writes it: room for stored blocks' five
    /// bytes in every 64 KiB, so data that doesn't compress still fits. Empty data is one empty final block.
    static func deflate(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data([0x03, 0x00]) }
        let capacity = data.count + data.count / 1000 + 1024
        var destination = [UInt8](repeating: 0, count: capacity)
        let written = data.withUnsafeBytes { source -> Int in
            guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(&destination, capacity, base, data.count, nil, COMPRESSION_ZLIB)
        }
        return Data(destination.prefix(written))
    }
}
