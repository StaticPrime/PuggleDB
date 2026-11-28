import Foundation

/// Reads BSON documents laid end to end, as a `.bson` file holds a collection's documents, a few at a time.
///
/// Each document's framing is checked (a length prefix that fits, a trailing NUL) and its contents are read, so a
/// damaged document is an issue here rather than a refused write. Its bytes are kept as they are for the write, so
/// nothing about it changes on the way, not even text that isn't valid UTF-8, which MongoDB stores as it is. A file
/// whose framing breaks can't be read past that point: the stream ends there with an issue.
struct BSONDocumentStream {
    enum Item {
        /// A document as its bytes, and as read (strings that aren't valid UTF-8 shown with U+FFFD), with its number in
        /// the file from 1.
        case document(EncodedDocument, BSONDocument, number: Int)
        /// A document that can't be imported. When `endsFile`, nothing after it can be read either.
        case failure(number: Int, message: String, endsFile: Bool)
    }

    /// MongoDB's limit on a document.
    static let maxDocumentBytes = 16 * 1024 * 1024
    /// A length prefix past this is a damaged file rather than a large document.
    static let maxFramedBytes = maxDocumentBytes + 16 * 1024

    private var window: ByteWindow
    private var number = 0
    private var hasEnded = false

    init(_ source: any ChunkSource) {
        window = ByteWindow(source)
    }

    var consumed: Int64 { window.consumed }
    var total: Int64? { window.total }

    /// Reads the start of the source without taking anything, so a file that can't be read at all (a `.gz` that
    /// isn't gzip) fails before a job changes anything.
    mutating func prime() throws {
        _ = try window.peek()
    }

    mutating func next() throws -> Item? {
        guard !hasEnded, try window.peek() != nil else { return nil }
        number += 1
        guard try window.peek(3) != nil else {
            return end(with: "The file ends partway through this document: only \(window.buffer.count - window.position) bytes of its length are there.")
        }
        let prefix = window.buffer[window.position..<window.position + 4]
        let length = Int(Int32(bitPattern: prefix.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }))
        guard length >= 5, length <= Self.maxFramedBytes else {
            return end(with: "Its length prefix says \(length) bytes, so the file is damaged here and the rest of it can’t be read.")
        }
        guard try window.peek(length - 1) != nil else {
            let available = window.buffer.count - window.position
            return end(with: "The file ends partway through this document: \(TransferText.number(available)) of its \(TransferText.number(length)) bytes are there.")
        }
        let bytes = Array(window.buffer[window.position..<window.position + length])
        window.advance(length)
        guard bytes[length - 1] == 0 else {
            return end(with: "This document doesn’t end where its length prefix says, so the file is damaged here and the rest of it can’t be read.")
        }
        guard length <= Self.maxDocumentBytes else {
            return .failure(number: number, message: "This document is \(TransferText.megabytes(length)), over MongoDB’s 16 MB limit.", endsFile: false)
        }
        do {
            let read = try BSONDocument.readingInvalidUTF8(bsonBytes: bytes, maxLevels: BSONNesting.maxLevels)
            return .document(EncodedDocument(framed: ArraySlice(bytes)), read.document, number: number)
        } catch {
            return .failure(number: number, message: "This document doesn’t read: \(error.reason).", endsFile: false)
        }
    }

    private mutating func end(with message: String) -> Item {
        hasEnded = true
        return .failure(number: number, message: message, endsFile: true)
    }
}
