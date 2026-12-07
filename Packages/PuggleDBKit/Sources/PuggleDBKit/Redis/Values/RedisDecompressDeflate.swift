import Compression
import Foundation

/// GZIP and zlib around raw DEFLATE, and Brotli, decoded with the Compression framework. The GZIP and zlib wrappers
/// (headers, checksums, sizes) are read here, since the framework only decodes the raw streams. The framework takes
/// whatever follows a stream as part of it, so where a stream ends is found from the wrapper: zlib’s checksum is its
/// last four bytes, and a GZIP member ends at the end of the value or where the next member starts, wherever its
/// CRC-32 and size match.
package enum RedisDecompressDeflate {
    // MARK: GZIP

    /// Decompresses GZIP (RFC 1952): one member or several one after another, each with its CRC-32 and size checked.
    package static func gunzip(_ input: [UInt8], limit: Int) throws(RedisDecompressProblem) -> Data {
        var output = RedisDecompressOutput(limit: limit, expected: min(input.count * 4, limit))
        var index = 0
        repeat {
            let dataStart = try gzipHeader(input, at: index)
            // The member ends at the end of the value, or where another member’s header starts (tried first, so two
            // members with the same content aren’t read as one).
            var ends: [Int] = []
            var search = dataStart + 10
            while search + 10 <= input.count {
                if input[search] == 0x1F, input[search + 1] == 0x8B, input[search + 2] == 8 { ends.append(search) }
                search += 1
            }
            ends.append(input.count)
            var member: RedisDecompressOutput?
            var lastProblem = RedisDecompressProblem.truncated
            for end in ends where end - 8 >= dataStart {
                var attempt = RedisDecompressOutput(limit: output.limit - output.count)
                do throws(RedisDecompressProblem) {
                    try inflate(input[dataStart..<(end - 8)], algorithm: COMPRESSION_ZLIB, into: &attempt)
                } catch {
                    if error == .tooLarge(attempt.limit) { throw .tooLarge(output.limit) }
                    lastProblem = error
                    continue
                }
                let crc = UInt32(try RedisDecompressRead.littleEndian(input, at: end - 8, count: 4))
                let size = UInt32(try RedisDecompressRead.littleEndian(input, at: end - 4, count: 4))
                guard crc == RedisDecompressChecksum.crc32(attempt.bytes) else {
                    lastProblem = RedisDecompressProblem("the CRC-32 doesn’t match")
                    continue
                }
                guard size == UInt32(truncatingIfNeeded: attempt.count) else {
                    lastProblem = RedisDecompressProblem("the size doesn’t match")
                    continue
                }
                member = attempt
                index = end
                break
            }
            guard let member else { throw lastProblem }
            try output.append(member.bytes)
        } while index < input.count
        return output.data()
    }

    /// Reads a GZIP member’s header at `index` and returns where its compressed data starts.
    private static func gzipHeader(_ input: [UInt8], at start: Int) throws(RedisDecompressProblem) -> Int {
        guard input.count - start >= 18 else { throw start == 0 ? RedisDecompressProblem("it’s too short to be GZIP data") : .truncated }
        guard input[start] == 0x1F, input[start + 1] == 0x8B else {
            throw RedisDecompressProblem(start == 0 ? "it doesn’t start with the GZIP magic number" : "there’s data after the GZIP data")
        }
        guard input[start + 2] == 8 else { throw RedisDecompressProblem("it uses a GZIP compression method other than DEFLATE") }
        let flags = input[start + 3]
        guard flags & 0xE0 == 0 else { throw RedisDecompressProblem("its header uses reserved flags") }
        var index = start + 10
        if flags & 0x04 != 0 {
            let extra = Int(try RedisDecompressRead.littleEndian(input, at: index, count: 2))
            index += 2 + extra
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {
            guard index < input.count, let end = input[index...].firstIndex(of: 0) else { throw .truncated }
            index = end + 1
        }
        if flags & 0x02 != 0 {
            let stored = UInt16(try RedisDecompressRead.littleEndian(input, at: index, count: 2))
            guard stored == UInt16(truncatingIfNeeded: RedisDecompressChecksum.crc32(input[start..<index])) else {
                throw RedisDecompressProblem("its header checksum doesn’t match")
            }
            index += 2
        }
        guard index + 8 <= input.count else { throw .truncated }
        return index
    }

    // MARK: zlib

    /// Decompresses zlib (RFC 1950), as PHP’s `gzcompress` writes it, with its Adler-32 (the last four bytes) checked.
    static func zlib(_ input: [UInt8], limit: Int) throws(RedisDecompressProblem) -> Data {
        guard input.count >= 7 else { throw RedisDecompressProblem("it’s too short to be zlib data") }
        let method = input[0]
        let flags = input[1]
        guard method & 0x0F == 8, method >> 4 <= 7, (UInt16(method) << 8 | UInt16(flags)) % 31 == 0 else {
            throw RedisDecompressProblem("it doesn’t start with a zlib header")
        }
        guard flags & 0x20 == 0 else { throw RedisDecompressProblem("it was compressed with a preset dictionary, which PuggleDB doesn’t have") }
        var output = RedisDecompressOutput(limit: limit, expected: min(input.count * 4, limit))
        try inflate(input[2..<(input.count - 4)], algorithm: COMPRESSION_ZLIB, into: &output)
        let checksum = UInt32(try RedisDecompressRead.bigEndian(input, at: input.count - 4, count: 4))
        guard checksum == RedisDecompressChecksum.adler32(output.bytes) else { throw RedisDecompressProblem("the Adler-32 checksum doesn’t match") }
        return output.data()
    }

    // MARK: Brotli

    /// Decompresses a Brotli stream, which must fill the value exactly: a stream that still decodes without its last
    /// byte had data after it.
    static func brotli(_ input: [UInt8], limit: Int) throws(RedisDecompressProblem) -> Data {
        guard !input.isEmpty else { throw RedisDecompressProblem("it’s empty") }
        var output = RedisDecompressOutput(limit: limit, expected: min(input.count * 4, limit))
        try inflate(input[...], algorithm: COMPRESSION_BROTLI, into: &output)
        if input.count > 1 {
            var shorter = RedisDecompressOutput(limit: limit, expected: output.count)
            if (try? inflate(input.dropLast(), algorithm: COMPRESSION_BROTLI, into: &shorter)) != nil, shorter.bytes == output.bytes {
                throw RedisDecompressProblem("there’s data after the Brotli data")
            }
        }
        return output.data()
    }

    // MARK: Streams

    /// Decodes one whole raw stream onto the end of `output`.
    private static func inflate(_ input: ArraySlice<UInt8>, algorithm: compression_algorithm,
                                into output: inout RedisDecompressOutput) throws(RedisDecompressProblem) {
        guard !input.isEmpty else { throw .truncated }
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else { throw .corrupt }
        defer { compression_stream_destroy(stream) }
        let chunkSize = 64 << 10
        let chunk = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { chunk.deallocate() }
        var problem: RedisDecompressProblem?
        input.withUnsafeBufferPointer { buffer in
            stream.pointee.src_ptr = buffer.baseAddress!
            stream.pointee.src_size = buffer.count
            while true {
                stream.pointee.dst_ptr = chunk
                stream.pointee.dst_size = chunkSize
                let before = stream.pointee.src_size
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.pointee.dst_size
                guard status == COMPRESSION_STATUS_OK || status == COMPRESSION_STATUS_END else {
                    problem = .corrupt
                    break
                }
                do throws(RedisDecompressProblem) {
                    try output.append(UnsafeBufferPointer(start: chunk, count: produced))
                } catch {
                    problem = error
                    break
                }
                if status == COMPRESSION_STATUS_END { break }
                if produced == 0, stream.pointee.src_size == before {
                    problem = .truncated
                    break
                }
            }
        }
        if let problem { throw problem }
    }
}

/// Snappy: the raw format (a length, then literals and copies), and the framed stream format (chunks with CRC-32C
/// checksums, starting with the `sNaPpY` identifier).
enum RedisDecompressSnappy {
    private static let streamIdentifier: [UInt8] = [0xFF, 0x06, 0x00, 0x00] + Array("sNaPpY".utf8)

    static func decompress(_ input: [UInt8], limit: Int) throws(RedisDecompressProblem) -> Data {
        if input.starts(with: streamIdentifier) { return try framed(input, limit: limit) }
        return Data(try raw(input[...], limit: limit))
    }

    /// The raw format: the decompressed length as a varint, then the elements that make it.
    static func raw(_ input: ArraySlice<UInt8>, limit: Int) throws(RedisDecompressProblem) -> [UInt8] {
        var index = input.startIndex
        var length = 0
        var shift = 0
        while true {
            guard index < input.endIndex, shift <= 28 else { throw RedisDecompressProblem("it doesn’t start with a Snappy length") }
            let byte = input[index]
            index += 1
            length |= Int(byte & 0x7F) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
        }
        guard length <= UInt32.max, length <= limit else { throw .tooLarge(limit) }
        var output = RedisDecompressOutput(limit: length, expected: length)
        while index < input.endIndex {
            let tag = input[index]
            index += 1
            switch tag & 0x03 {
            case 0:
                var count = Int(tag >> 2)
                if count >= 60 {
                    let width = count - 59
                    guard index + width <= input.endIndex else { throw .truncated }
                    count = (0..<width).reduce(0) { $0 | Int(input[index + $1]) << (8 * $1) }
                    index += width
                }
                count += 1
                guard count <= input.endIndex - index else { throw .truncated }
                try output.append(input[index..<(index + count)])
                index += count
            case 1:
                guard index < input.endIndex else { throw .truncated }
                let count = Int(tag >> 2 & 0x07) + 4
                let distance = Int(tag >> 5) << 8 | Int(input[index])
                index += 1
                try copy(distance: distance, count: count, into: &output)
            case 2:
                guard index + 2 <= input.endIndex else { throw .truncated }
                let distance = Int(input[index]) | Int(input[index + 1]) << 8
                index += 2
                try copy(distance: distance, count: Int(tag >> 2) + 1, into: &output)
            default:
                guard index + 4 <= input.endIndex else { throw .truncated }
                let distance = (0..<4).reduce(0) { $0 | Int(input[index + $1]) << (8 * $1) }
                index += 4
                try copy(distance: distance, count: Int(tag >> 2) + 1, into: &output)
            }
        }
        guard output.count == length else { throw RedisDecompressProblem("it decompresses to \(output.count) bytes, not the \(length) it says") }
        return Array(output.bytes)
    }

    private static func copy(distance: Int, count: Int, into output: inout RedisDecompressOutput) throws(RedisDecompressProblem) {
        guard distance > 0, distance <= output.count else { throw RedisDecompressProblem("a copy reaches back before the start of the data") }
        do throws(RedisDecompressProblem) {
            try output.copyMatch(distance: distance, length: count)
        } catch {
            throw RedisDecompressProblem("it decompresses to more bytes than it says")
        }
    }

    /// The framed format’s chunks.
    private static func framed(_ input: [UInt8], limit: Int) throws(RedisDecompressProblem) -> Data {
        var output = RedisDecompressOutput(limit: limit, expected: min(input.count * 2, limit))
        var index = 0
        while index < input.count {
            guard index + 4 <= input.count else { throw .truncated }
            let type = input[index]
            let length = Int(input[index + 1]) | Int(input[index + 2]) << 8 | Int(input[index + 3]) << 16
            index += 4
            guard length <= input.count - index else { throw .truncated }
            let body = input[index..<(index + length)]
            index += length
            switch type {
            case 0xFF:
                guard body.elementsEqual(Array("sNaPpY".utf8)) else { throw RedisDecompressProblem("its stream identifier is damaged") }
            case 0x00, 0x01:
                guard body.count >= 4 else { throw .truncated }
                let stored = UInt32(body[body.startIndex]) | UInt32(body[body.startIndex + 1]) << 8 | UInt32(body[body.startIndex + 2]) << 16
                    | UInt32(body[body.startIndex + 3]) << 24
                let data = type == 0x00 ? try raw(body.dropFirst(4), limit: 65536)[...] : body.dropFirst(4)
                let crc = RedisDecompressChecksum.crc32c(data)
                let masked = (crc >> 15 | crc << 17) &+ 0xA282_EAD8
                guard masked == stored else { throw RedisDecompressProblem("a chunk’s CRC-32C doesn’t match") }
                try output.append(data)
            case 0x02...0x7F:
                throw RedisDecompressProblem("it has a reserved chunk type PuggleDB can’t skip")
            default:
                break
            }
        }
        return output.data()
    }
}
