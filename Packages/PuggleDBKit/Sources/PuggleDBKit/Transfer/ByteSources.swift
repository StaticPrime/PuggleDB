import Foundation

/// Bytes read a chunk at a time, so a multi-gigabyte file is never in memory at once: a file through a `FileHandle`,
/// text already in memory, or another source decoded on the way (gzip, UTF-16).
protocol ChunkSource: AnyObject {
    /// The next bytes, never empty, or nil at the end.
    func nextChunk() throws -> [UInt8]?
    /// Bytes taken from the file or text underneath so far, for progress.
    var consumed: Int64 { get }
    /// The size of the file or text underneath, when it's known.
    var total: Int64? { get }
}

enum ChunkSize {
    /// What jobs read at a time.
    static let standard = 1 << 20
}

/// A file read through a `FileHandle`.
final class FileChunkSource: ChunkSource {
    private let handle: FileHandle
    private let chunkSize: Int
    let total: Int64?
    private(set) var consumed: Int64 = 0

    init(url: URL, chunkSize: Int = ChunkSize.standard) throws {
        handle = try FileHandle(forReadingFrom: url)
        self.chunkSize = max(chunkSize, 1)
        // The size of the file opened, through any symbolic link to it.
        total = (try? handle.seekToEnd()).map { Int64($0) }
        try handle.seek(toOffset: 0)
    }

    deinit {
        try? handle.close()
    }

    func nextChunk() throws -> [UInt8]? {
        guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { return nil }
        consumed += Int64(data.count)
        return [UInt8](data)
    }
}

/// Bytes already in memory (pasted text), handed out in chunks like a file's.
final class MemoryChunkSource: ChunkSource {
    private let bytes: [UInt8]
    private let chunkSize: Int
    private var offset = 0

    init(_ bytes: [UInt8], chunkSize: Int = ChunkSize.standard) {
        self.bytes = bytes
        self.chunkSize = max(chunkSize, 1)
    }

    var consumed: Int64 { Int64(offset) }
    var total: Int64? { Int64(bytes.count) }

    func nextChunk() throws -> [UInt8]? {
        guard offset < bytes.count else { return nil }
        let end = min(offset + chunkSize, bytes.count)
        defer { offset = end }
        return Array(bytes[offset..<end])
    }
}

/// Text as UTF-8, whatever it was written in: a UTF-8 byte-order mark is skipped, and text with a UTF-16 byte-order
/// mark is turned into UTF-8 as it's read. Text without a mark is taken as UTF-8.
final class TextChunkSource: ChunkSource {
    enum Encoding: Sendable {
        case utf8
        case utf16LittleEndian
        case utf16BigEndian
    }

    private let raw: any ChunkSource
    private(set) var encoding: Encoding?
    /// UTF-16 bytes waiting for the rest of their character: an odd byte, or a high surrogate.
    private var carry: [UInt8] = []
    private var isFinished = false

    init(_ raw: any ChunkSource) {
        self.raw = raw
    }

    var consumed: Int64 { raw.consumed }
    var total: Int64? { raw.total }

    func nextChunk() throws -> [UInt8]? {
        while !isFinished {
            let chunk: [UInt8]
            if encoding == nil {
                // Enough of the start to see a byte-order mark, however small the chunks.
                var start: [UInt8] = []
                while start.count < 3, let next = try raw.nextChunk() { start += next }
                chunk = takeByteOrderMark(start)
            } else if let next = try raw.nextChunk() {
                chunk = next
            } else {
                isFinished = true
                // A character cut off by the end of the text.
                return carry.isEmpty ? nil : Self.replacementCharacter
            }
            let decoded = decode(chunk)
            if !decoded.isEmpty { return decoded }
        }
        return nil
    }

    private func takeByteOrderMark(_ start: [UInt8]) -> [UInt8] {
        if start.starts(with: [0xEF, 0xBB, 0xBF]) {
            encoding = .utf8
            return Array(start.dropFirst(3))
        }
        if start.starts(with: [0xFF, 0xFE]) {
            encoding = .utf16LittleEndian
            return Array(start.dropFirst(2))
        }
        if start.starts(with: [0xFE, 0xFF]) {
            encoding = .utf16BigEndian
            return Array(start.dropFirst(2))
        }
        encoding = .utf8
        return start
    }

    private static let replacementCharacter: [UInt8] = [0xEF, 0xBF, 0xBD]

    private func decode(_ chunk: [UInt8]) -> [UInt8] {
        guard let encoding, encoding != .utf8 else { return chunk }
        let input = carry + chunk
        carry = []
        var output: [UInt8] = []
        output.reserveCapacity(input.count * 3 / 2)
        let isLittleEndian = encoding == .utf16LittleEndian
        func unit(at index: Int) -> UInt16 {
            isLittleEndian ? UInt16(input[index]) | UInt16(input[index + 1]) << 8 : UInt16(input[index]) << 8 | UInt16(input[index + 1])
        }
        var index = 0
        while index + 1 < input.count {
            let first = unit(at: index)
            switch first {
            case 0xD800...0xDBFF:
                guard index + 3 < input.count else {
                    carry = Array(input[index...])
                    return output
                }
                let second = unit(at: index + 2)
                if (0xDC00...0xDFFF).contains(second) {
                    let value = 0x10000 + (UInt32(first - 0xD800) << 10) + UInt32(second - 0xDC00)
                    Self.appendUTF8(Unicode.Scalar(value) ?? "\u{FFFD}", to: &output)
                    index += 4
                } else {
                    output += Self.replacementCharacter
                    index += 2
                }
            case 0xDC00...0xDFFF:
                output += Self.replacementCharacter
                index += 2
            default:
                Self.appendUTF8(Unicode.Scalar(first) ?? "\u{FFFD}", to: &output)
                index += 2
            }
        }
        carry = Array(input[index...])
        return output
    }

    private static func appendUTF8(_ scalar: Unicode.Scalar, to output: inout [UInt8]) {
        UTF8.encode(scalar) { output.append($0) }
    }
}

/// A window onto a chunk source that the readers peek into as far ahead as they need: it grows from the source as
/// they do, and drops what they're done with. Bytes from `mark` on are kept, so a reader can cut out a whole value
/// once it has found its end.
struct ByteWindow {
    private let source: any ChunkSource
    private(set) var buffer: [UInt8] = []
    /// The next byte to read, in `buffer`.
    private(set) var position = 0
    /// The start of the value being cut out, in `buffer`, kept until it's taken.
    var mark: Int?
    private var sourceIsEmpty = false

    init(_ source: any ChunkSource) {
        self.source = source
    }

    var consumed: Int64 { source.consumed }
    var total: Int64? { source.total }

    /// The byte `offset` places past the next one, reading more of the source as needed; nil past the end.
    mutating func peek(_ offset: Int = 0) throws -> UInt8? {
        // Filling may drop bytes already read and move the position, so the index is worked out afresh.
        while position + offset >= buffer.count {
            guard try fill() else { return nil }
        }
        return buffer[position + offset]
    }

    mutating func advance(_ count: Int = 1) {
        position += count
    }

    /// Whether the bytes at the next position are `bytes`.
    mutating func matches(_ bytes: [UInt8]) throws -> Bool {
        for (offset, byte) in bytes.enumerated() where try peek(offset) != byte {
            return false
        }
        return true
    }

    /// The bytes from `mark` to the next position.
    var marked: ArraySlice<UInt8> {
        buffer[(mark ?? position)..<position]
    }

    private mutating func fill() throws -> Bool {
        guard !sourceIsEmpty else { return false }
        compact()
        guard let chunk = try source.nextChunk() else {
            sourceIsEmpty = true
            return false
        }
        buffer.append(contentsOf: chunk)
        return true
    }

    /// Drops the bytes before the next position (or the mark), once they're most of the buffer.
    private mutating func compact() {
        let keep = min(position, mark ?? position)
        guard keep > 0, keep >= buffer.count / 2 else { return }
        buffer.removeSubrange(0..<keep)
        position -= keep
        if let mark { self.mark = mark - keep }
    }
}

/// The byte sources of an import's input.
enum ImportSources {
    /// The raw bytes of a file or of pasted text (as UTF-8). A file that can't be opened throws the system's error,
    /// which names it.
    static func raw(_ input: ImportInput, chunkSize: Int) throws -> any ChunkSource {
        switch input {
        case .file(let url):
            return try FileChunkSource(url: url, chunkSize: chunkSize)
        case .text(let text):
            return MemoryChunkSource(Array(text.utf8), chunkSize: chunkSize)
        }
    }

    /// Text as UTF-8, its byte-order mark skipped and UTF-16 decoded.
    static func text(_ input: ImportInput, chunkSize: Int) throws -> TextChunkSource {
        TextChunkSource(try raw(input, chunkSize: chunkSize))
    }
}
