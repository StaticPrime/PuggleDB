import Foundation

/// The server's limits on one write, from its handshake.
public struct WriteLimits: Hashable, Sendable {
    /// The largest document the server stores.
    public var maxBSONObjectSize: Int
    /// The most statements one write command may hold.
    public var maxWriteBatchSize: Int
    /// The largest message the server reads, statements included.
    public var maxMessageSize: Int

    /// MongoDB's documented values, for a handshake that leaves one out.
    public static let standard = WriteLimits(maxBSONObjectSize: nil, maxWriteBatchSize: nil, maxMessageSize: nil)

    public init(maxBSONObjectSize: Int?, maxWriteBatchSize: Int?, maxMessageSize: Int? = nil) {
        self.maxBSONObjectSize = maxBSONObjectSize ?? 16 * 1024 * 1024
        self.maxWriteBatchSize = maxWriteBatchSize ?? 100_000
        self.maxMessageSize = maxMessageSize ?? 48_000_000
    }

    /// The largest command body the server reads: a document plus 16 KiB for the command around it.
    public var maxCommandSize: Int { maxBSONObjectSize + 16 * 1024 }

    /// The largest statement: an update's statement may hold a whole replacement document plus
    /// its filter, so the server allows statements the same 16 KiB over the document limit.
    public var maxStatementSize: Int { maxBSONObjectSize + 16 * 1024 }
}

/// Splits a write by the server's limits and sends the parts as one write, as pure
/// functions: the session supplies the sending.
public enum WriteBatching {
    /// Refuses the whole call when any document is over the server's limit, naming the first one,
    /// so nothing is sent.
    public static func checkDocumentSizes(_ sizes: some Collection<Int>, limit: Int) throws(DatabaseError) {
        guard let index = sizes.firstIndex(where: { $0 > limit }) else { return }
        let position = sizes.distance(from: sizes.startIndex, to: index) + 1
        throw .invalidWrite(
            message: "Document \(position) of \(sizes.count) is \(megabytes(sizes[index])), over MongoDB’s \(megabytes(limit)) limit. Nothing was written."
        )
    }

    /// Checks every size, then splits into messages that carry their statements as a document
    /// sequence. Refuses the whole call, before anything is sent, when a document is over the
    /// server's limit, or a statement is too big to send even alone in a message whose other
    /// parts take `fixedSize` bytes (`CommandBuilder.statementMessageFixedSize`).
    public static func plan(
        statementSizes: [Int],
        documentSizes: [Int],
        fixedSize: Int,
        limits: WriteLimits
    ) throws(DatabaseError) -> [Range<Int>] {
        try checkDocumentSizes(documentSizes, limit: limits.maxBSONObjectSize)
        let room = min(limits.maxStatementSize, limits.maxMessageSize - fixedSize)
        if let index = statementSizes.firstIndex(where: { $0 > room }) {
            throw .invalidWrite(
                message: "Document \(index + 1) of \(statementSizes.count) is too large to send: with the statement around it, it’s over "
                    + "\(megabytes(room)). Nothing was written."
            )
        }
        return batches(
            statementSizes: statementSizes,
            fixedSize: fixedSize,
            maxSize: limits.maxMessageSize,
            maxCount: limits.maxWriteBatchSize
        )
    }

    /// Consecutive statements per command: at most `maxCount` of them, with the command
    /// (`fixedSize` plus the statements) within `maxSize`. A statement too big to share a command
    /// gets one of its own, and the server judges it.
    public static func batches(statementSizes: [Int], fixedSize: Int, maxSize: Int, maxCount: Int) -> [Range<Int>] {
        var batches: [Range<Int>] = []
        var start = 0
        var size = fixedSize
        for (index, statementSize) in statementSizes.enumerated() {
            let count = index - start
            if count > 0, count == maxCount || size + statementSize > maxSize {
                batches.append(start..<index)
                start = index
                size = fixedSize
            }
            size += statementSize
        }
        if start < statementSizes.count { batches.append(start..<statementSizes.count) }
        return batches
    }

    /// Sends each part in order and merges what they did, at the caller's indexes. An ordered
    /// write stops after a part with an error, as the server stops inside a part.
    ///
    /// Once a part has been sent, the call can't end as if nothing happened: a later part's
    /// failure, or a cancel between parts, ends it with `writeOutcomeUnknown`. A first part that
    /// fails throws its own error, since nothing was written.
    public static func send(
        _ batches: [Range<Int>],
        ordered: Bool,
        _ sendBatch: (Range<Int>) async throws -> WriteResult
    ) async throws -> WriteResult {
        var total = WriteResult()
        for (number, batch) in batches.enumerated() {
            if number > 0, Task.isCancelled { throw DatabaseError.writeStopped }
            let part: WriteResult
            do {
                part = try await sendBatch(batch)
            } catch {
                guard number > 0 else { throw error }
                throw interrupted(by: error)
            }
            total.absorb(part, offset: batch.lowerBound)
            if ordered, !part.writeErrors.isEmpty { break }
        }
        return total
    }

    /// A failure after earlier parts were written, as an unknown outcome.
    private static func interrupted(by error: any Error) -> DatabaseError {
        switch error {
        case let error as DatabaseError:
            if case .writeOutcomeUnknown = error { return error }
            return .writeInterrupted(by: error)
        case is CancellationError:
            return .writeStopped
        default:
            // Not known to be a lost connection, so no Retry; the session maps its errors first.
            return .writeOutcomeUnknown(
                message: "The write failed: \(error). The write’s outcome is unknown, so some changes may have been made.",
                connectionLost: false
            )
        }
    }

    private static func megabytes(_ bytes: Int) -> String {
        let megabytes = Double(bytes) / Double(1024 * 1024)
        return megabytes.formatted(.number.precision(.fractionLength(0...2))) + " MB"
    }
}
