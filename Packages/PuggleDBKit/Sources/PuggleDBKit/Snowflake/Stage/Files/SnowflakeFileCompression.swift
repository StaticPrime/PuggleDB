import CryptoKit
import Foundation
import zlib

/// A compression a staged file may have, as Snowflake names them. PUT uploads a file compressed with a supported one as
/// it is; one with an unsupported one isn't uploaded; one with none is gzipped first when PUT's AUTO_COMPRESS says so.
struct SnowflakeFileCompression: Hashable, Sendable {
    /// Snowflake's name: "GZIP", "BZIP2", "NONE".
    let name: String
    /// The file name's extension, with its dot: ".gz".
    let fileExtension: String
    /// What PUT's SOURCE_COMPRESSION and the reply may call it, in lower case.
    let aliases: [String]
    /// Snowflake loads files compressed this way.
    let isSupported: Bool

    static let none = SnowflakeFileCompression(name: "NONE", fileExtension: "", aliases: ["none"], isSupported: true)
    static let gzip = SnowflakeFileCompression(name: "GZIP", fileExtension: ".gz", aliases: ["gzip", "x-gzip"], isSupported: true)
    static let deflate = SnowflakeFileCompression(name: "DEFLATE", fileExtension: ".deflate", aliases: ["deflate", "zlib"], isSupported: true)
    static let rawDeflate = SnowflakeFileCompression(name: "RAW_DEFLATE", fileExtension: ".raw_deflate", aliases: ["raw_deflate"], isSupported: true)
    static let bzip2 = SnowflakeFileCompression(name: "BZIP2", fileExtension: ".bz2", aliases: ["bzip2", "bz2", "x-bzip2", "x-bz2", "x-bzip"],
                                                isSupported: true)
    static let lzip = SnowflakeFileCompression(name: "LZIP", fileExtension: ".lz", aliases: ["lzip", "x-lzip"], isSupported: false)
    static let lzma = SnowflakeFileCompression(name: "LZMA", fileExtension: ".lzma", aliases: ["lzma", "x-lzma"], isSupported: false)
    static let lzo = SnowflakeFileCompression(name: "LZO", fileExtension: ".lzo", aliases: ["lzo", "x-lzo"], isSupported: false)
    static let xz = SnowflakeFileCompression(name: "XZ", fileExtension: ".xz", aliases: ["xz", "x-xz"], isSupported: false)
    static let compress = SnowflakeFileCompression(name: "COMPRESS", fileExtension: ".Z", aliases: ["compress", "x-compress"], isSupported: false)
    static let parquet = SnowflakeFileCompression(name: "PARQUET", fileExtension: ".parquet", aliases: ["parquet"], isSupported: true)
    static let zstd = SnowflakeFileCompression(name: "ZSTD", fileExtension: ".zst", aliases: ["zstd", "x-zstd"], isSupported: true)
    static let brotli = SnowflakeFileCompression(name: "BROTLI", fileExtension: ".br", aliases: ["brotli", "br", "x-br"], isSupported: true)
    static let orc = SnowflakeFileCompression(name: "ORC", fileExtension: ".orc", aliases: ["orc"], isSupported: true)

    /// Every compression a file may have (NONE aside).
    static let all: [SnowflakeFileCompression] = [gzip, deflate, rawDeflate, bzip2, lzip, lzma, lzo, xz, compress, parquet, zstd, brotli, orc]

    /// A compression by its name or one of its aliases, in any case: "GZIP", "gzip", "bz2", "brotli", "none".
    static func named(_ text: String) -> SnowflakeFileCompression? {
        let key = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !key.isEmpty else { return nil }
        if key == "none" { return SnowflakeFileCompression.none }
        return all.first { $0.name.lowercased() == key || $0.aliases.contains(key) }
    }

    /// The compression a file's name says it has, by its extension in any case: "orders.csv.GZ" is GZIP.
    static func byExtension(_ fileName: String) -> SnowflakeFileCompression? {
        guard let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex else { return nil }
        let suffix = fileName[dot...].lowercased()
        return all.first { $0.fileExtension.lowercased() == suffix }
    }

    /// The compression a file's first bytes show. DEFLATE (zlib) and RAW_DEFLATE have no mark to tell them by, and
    /// BROTLI none either: those are known by their names alone.
    static func byContent(_ head: [UInt8]) -> SnowflakeFileCompression? {
        func starts(_ prefix: [UInt8]) -> Bool { head.count >= prefix.count && Array(head.prefix(prefix.count)) == prefix }
        if starts([0x1F, 0x8B]) { return gzip }
        if starts([0x42, 0x5A, 0x68]) { return bzip2 }                                   // "BZh"
        if starts([0x28, 0xB5, 0x2F, 0xFD]) { return zstd }
        if starts([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return xz }
        if starts([0x4C, 0x5A, 0x49, 0x50]) { return lzip }                              // "LZIP"
        if starts([0x1F, 0x9D]) { return compress }
        if starts([0x50, 0x41, 0x52, 0x31]) { return parquet }                           // "PAR1"
        if starts([0x4F, 0x52, 0x43]) { return orc }                                     // "ORC"
        if starts([0x89, 0x4C, 0x5A, 0x4F, 0x00, 0x0D, 0x0A, 0x1A, 0x0A]) { return lzo }
        if starts([0x5D, 0x00, 0x00]) { return lzma }
        return nil
    }

    /// What PUT with SOURCE_COMPRESSION = AUTO_DETECT takes a file to be: its name's extension first, then its first
    /// bytes; nil when it shows no compression.
    static func detect(fileName: String, head: [UInt8]) -> SnowflakeFileCompression? {
        byExtension(fileName) ?? byContent(head)
    }
}

/// Reads a whole file a piece at a time, for digests and copies.
struct SnowflakeFileReader {
    static let chunkSize = 1 << 20

    /// The file's first `count` bytes (fewer when it's shorter).
    static func head(of url: URL, count: Int) throws -> [UInt8] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return Array(try handle.read(upToCount: count) ?? Data())
    }

    /// Calls `body` with each piece of the file, in order, checking for cancellation between them.
    static func forEachChunk(of url: URL, _ body: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { return }
            try body(chunk)
        }
    }
}

/// Gzips a stream of pieces into gzip's file format (RFC 1952), the way the same input always gives the same bytes:
/// no file name and no time in the header, so a file uploaded twice has the same digest both times.
final class SnowflakeGzipWriter {
    private var stream = z_stream()
    private var isOpen = false
    private var output = [UInt8](repeating: 0, count: 1 << 18)

    init() throws {
        // 31 bits of window: gzip's wrapper (header and trailer) around deflate, with the largest window.
        let status = deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION,
                                   Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw SnowflakeFileTransferFailure("PuggleDB couldn’t start gzipping the file (zlib error \(status)).") }
        isOpen = true
    }

    deinit {
        if isOpen { deflateEnd(&stream) }
    }

    /// Gzips a piece, giving what's ready of the output (maybe nothing yet).
    func compress(_ data: Data) throws -> Data {
        try run(data, finishing: false)
    }

    /// Ends the stream, giving the rest of the output with gzip's trailer.
    func finish() throws -> Data {
        defer {
            deflateEnd(&stream)
            isOpen = false
        }
        return try run(Data(), finishing: true)
    }

    private func run(_ data: Data, finishing: Bool) throws -> Data {
        var result = Data()
        var input = [UInt8](data)
        let inputCount = input.count
        try input.withUnsafeMutableBufferPointer { inputBuffer in
            stream.next_in = inputBuffer.baseAddress
            stream.avail_in = uInt(inputCount)
            defer {
                stream.next_in = nil
                stream.avail_in = 0
            }
            while true {
                let (produced, status) = output.withUnsafeMutableBufferPointer { outputBuffer -> (Int, Int32) in
                    stream.next_out = outputBuffer.baseAddress
                    stream.avail_out = uInt(outputBuffer.count)
                    let status = deflate(&stream, finishing ? Z_FINISH : Z_NO_FLUSH)
                    let produced = outputBuffer.count - Int(stream.avail_out)
                    stream.next_out = nil
                    stream.avail_out = 0
                    return (produced, status)
                }
                if produced > 0 { result.append(contentsOf: output[0..<produced]) }
                if status == Z_STREAM_END { return }
                guard status == Z_OK || status == Z_BUF_ERROR else {
                    throw SnowflakeFileTransferFailure("PuggleDB couldn’t gzip the file (zlib error \(status)).")
                }
                // Room left over means deflate took all the input; finishing goes on until the end of the stream.
                if produced < output.count && !finishing { return }
                if status == Z_BUF_ERROR && produced == 0 {
                    throw SnowflakeFileTransferFailure("PuggleDB couldn’t gzip the file: zlib stopped making progress.")
                }
            }
        }
        return result
    }

    /// Gzips a whole file into `destination`, returning the gzipped file's size and its SHA-256 in base64.
    static func gzip(_ source: URL, to destination: URL, progress: (Int64) -> Void) throws -> (size: Int64, digest: String) {
        let writer = try SnowflakeGzipWriter()
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw SnowflakeFileTransferFailure("PuggleDB couldn’t make a temporary file to gzip “\(source.lastPathComponent)” in.")
        }
        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }
        var hash = SHA256()
        var size: Int64 = 0
        var read: Int64 = 0
        func write(_ data: Data) throws {
            guard !data.isEmpty else { return }
            hash.update(data: data)
            size += Int64(data.count)
            try out.write(contentsOf: data)
        }
        try SnowflakeFileReader.forEachChunk(of: source) { chunk in
            try write(try writer.compress(chunk))
            read += Int64(chunk.count)
            progress(read)
        }
        try write(try writer.finish())
        return (size, Data(hash.finalize()).base64EncodedString())
    }
}

/// A failure the transfer says in a sentence: a file's ERROR row, or the statement's error.
struct SnowflakeFileTransferFailure: Error, Sendable, Hashable {
    var message: String

    init(_ message: String) {
        self.message = message
    }
}
