import Compression
import Foundation

/// A gzip file's contents, inflated as they're read, for dumps written with compression (`.bson.gz`,
/// `.metadata.json.gz`).
///
/// The gzip framing (RFC 1952) is read here: the header with its optional fields, then the DEFLATE data, which the
/// Compression framework inflates, then the trailer, whose CRC-32 and size are checked, so a damaged or cut-off file
/// is an error rather than missing documents.
///
/// The framework takes in all the bytes it's given, past the end of the DEFLATE data, so it can't say where the
/// trailer starts. The trailer is the file's last 8 bytes instead, as it is in a file of one gzip member, which is what
/// MongoDB's tools write. A file of several members (gzip files joined end to end) is refused rather than read in part.
final class GzipChunkSource: ChunkSource {
    private enum State {
        case header
        case body
        case trailer
        case finished
    }

    private let raw: any ChunkSource
    private let name: String
    private var input: [UInt8] = []
    /// The next byte to read, in `input`.
    private var inputOffset = 0
    /// The file offset of `input[0]`.
    private var inputBase: Int64 = 0
    private var rawIsEmpty = false
    private var state = State.header
    private var stream: UnsafeMutablePointer<compression_stream>?
    private var output = [UInt8](repeating: 0, count: 64 * 1024)
    private var checksum = CRC32()
    private var size: UInt32 = 0

    /// - Parameters:
    ///   - raw: the file, whose size must be known.
    ///   - name: the file's name, for errors.
    init(_ raw: any ChunkSource, name: String) {
        self.raw = raw
        self.name = name
    }

    deinit {
        endStream()
    }

    var consumed: Int64 { raw.consumed }
    var total: Int64? { raw.total }

    func nextChunk() throws -> [UInt8]? {
        while true {
            switch state {
            case .finished:
                return nil
            case .header:
                // An empty file holds nothing.
                guard try ensure(1) else {
                    state = .finished
                    return nil
                }
                try readHeader()
                try startStream()
                state = .body
            case .body:
                let produced = try inflate()
                if !produced.isEmpty {
                    checksum.update(produced)
                    size &+= UInt32(truncatingIfNeeded: produced.count)
                    return produced
                }
            case .trailer:
                guard try ensure(8) else { throw damaged("it ends before its checksum") }
                let expectedChecksum = littleEndian32(at: inputOffset)
                let expectedSize = littleEndian32(at: inputOffset + 4)
                inputOffset += 8
                endStream()
                guard expectedChecksum == checksum.value, expectedSize == size else { throw damaged("its checksum doesn’t match its contents") }
                state = .finished
            }
        }
    }

    // MARK: Framing

    /// Where the DEFLATE data ends: before the trailer, the file's last 8 bytes.
    private var bodyEnd: Int64 { (raw.total ?? 0) - 8 }

    private func readHeader() throws {
        guard try ensure(10), raw.total.map({ $0 >= 18 }) == true else { throw TransferError("“\(name)” isn’t a gzip file.") }
        guard input[inputOffset] == 0x1F, input[inputOffset + 1] == 0x8B else { throw TransferError("“\(name)” isn’t a gzip file.") }
        guard input[inputOffset + 2] == 8 else { throw TransferError("“\(name)” is compressed in a way PuggleDB can’t read.") }
        let flags = input[inputOffset + 3]
        inputOffset += 10
        if flags & 0x04 != 0 {
            guard try ensure(2) else { throw damaged("its header is cut off") }
            let length = Int(input[inputOffset]) | Int(input[inputOffset + 1]) << 8
            inputOffset += 2
            guard try ensure(length) else { throw damaged("its header is cut off") }
            inputOffset += length
        }
        // The original name and a comment, each ending in a NUL.
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {
            while true {
                guard try ensure(1) else { throw damaged("its header is cut off") }
                let byte = input[inputOffset]
                inputOffset += 1
                if byte == 0 { break }
            }
        }
        if flags & 0x02 != 0 {
            guard try ensure(2) else { throw damaged("its header is cut off") }
            inputOffset += 2
        }
        guard inputBase + Int64(inputOffset) <= bodyEnd else { throw damaged("its header is cut off") }
    }

    /// Makes `count` unread bytes available, reading more of the file as needed; false when it ends first.
    private func ensure(_ count: Int) throws -> Bool {
        while input.count - inputOffset < count {
            guard try readMore() else { return false }
        }
        return true
    }

    private func readMore() throws -> Bool {
        guard !rawIsEmpty else { return false }
        if inputOffset > 0 {
            input.removeSubrange(0..<inputOffset)
            inputBase += Int64(inputOffset)
            inputOffset = 0
        }
        guard let chunk = try raw.nextChunk() else {
            rawIsEmpty = true
            return false
        }
        input.append(contentsOf: chunk)
        return true
    }

    private func littleEndian32(at offset: Int) -> UInt32 {
        UInt32(input[offset]) | UInt32(input[offset + 1]) << 8 | UInt32(input[offset + 2]) << 16 | UInt32(input[offset + 3]) << 24
    }

    // MARK: Inflating

    private func startStream() throws {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            stream.deallocate()
            throw TransferError("“\(name)” can’t be decompressed on this Mac.")
        }
        self.stream = stream
    }

    private func endStream() {
        guard let stream else { return }
        compression_stream_destroy(stream)
        stream.deallocate()
        self.stream = nil
    }

    /// Inflates what it can of the DEFLATE data read so far, reading more as it needs to; empty only when the data
    /// ended (the trailer is next).
    private func inflate() throws -> [UInt8] {
        guard let stream else { return [] }
        while true {
            // The DEFLATE data in hand, never the trailer.
            let available = max(0, Int(min(Int64(input.count), bodyEnd - inputBase)) - inputOffset)
            let bodyRemains = inputBase + Int64(inputOffset + available) < bodyEnd
            if available == 0, bodyRemains {
                guard try readMore() else { throw damaged("it’s cut off") }
                continue
            }
            let flags = bodyRemains ? 0 : Int32(bitPattern: COMPRESSION_STREAM_FINALIZE.rawValue)
            var status = COMPRESSION_STATUS_ERROR
            var produced = 0
            var taken = 0
            output.withUnsafeMutableBufferPointer { destination in
                input.withUnsafeBufferPointer { source in
                    // An empty input still needs a pointer.
                    stream.pointee.src_ptr = source.baseAddress.map { UnsafePointer($0 + inputOffset) } ?? UnsafePointer(destination.baseAddress!)
                    stream.pointee.src_size = available
                    stream.pointee.dst_ptr = destination.baseAddress!
                    stream.pointee.dst_size = destination.count
                    status = compression_stream_process(stream, flags)
                    produced = destination.count - stream.pointee.dst_size
                    taken = available - stream.pointee.src_size
                }
            }
            inputOffset += taken
            switch status {
            case COMPRESSION_STATUS_END:
                // The data ended before the bytes before the trailer did: another member follows.
                if inputBase + Int64(inputOffset) < bodyEnd { throw damaged("it holds several compressed parts, which PuggleDB can’t read") }
                state = .trailer
                return Array(output[0..<produced])
            case COMPRESSION_STATUS_OK:
                if produced > 0 { return Array(output[0..<produced]) }
                if taken == 0 {
                    guard bodyRemains else { throw damaged("it’s cut off") }
                    guard try readMore() else { throw damaged("it’s cut off") }
                }
            default:
                throw damaged("its compressed data doesn’t read")
            }
        }
    }

    private func damaged(_ reason: String) -> TransferError {
        TransferError("“\(name)” is damaged: \(reason).")
    }
}

/// The CRC-32 gzip checks its contents with (IEEE 802.3).
struct CRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 != 0 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    private(set) var value: UInt32 = 0

    mutating func update(_ bytes: [UInt8]) {
        var crc = ~value
        for byte in bytes {
            crc = Self.table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        value = ~crc
    }
}

/// A dump's files, compressed or not.
enum DumpFiles {
    static func source(_ url: URL, chunkSize: Int) throws -> any ChunkSource {
        let file = try FileChunkSource(url: url, chunkSize: chunkSize)
        return url.pathExtension.lowercased() == "gz" ? GzipChunkSource(file, name: url.lastPathComponent) : file
    }

    /// A whole small file (metadata), decompressed if need be.
    static func contents(_ url: URL) throws -> Data {
        let source = try source(url, chunkSize: ChunkSize.standard)
        var data = Data()
        while let chunk = try source.nextChunk() { data.append(contentsOf: chunk) }
        return data
    }
}
