import Testing
@testable import PuggleDBKit

/// Splitting a write by the server's limits, and sending the parts so the caller sees one
/// result whose indexes match its own input.
@Suite("Write batching")
struct WriteBatchingTests {

    // MARK: Sizes

    @Test("A document over the server's limit refuses the whole call, naming it counting from 1: catches a 17 MB document sent anyway")
    func oversizedDocument() {
        #expect {
            try WriteBatching.checkDocumentSizes([10, 100, 101, 5], limit: 100)
        } throws: { error in
            guard case .invalidWrite(let message)? = error as? DatabaseError else { return false }
            return message.contains("Document 3 of 4")
        }
        #expect(throws: Never.self) { try WriteBatching.checkDocumentSizes([10, 100], limit: 100) }
    }

    @Test("Batches hold at most maxWriteBatchSize statements: catches one insert of 100,001 documents refused by the server")
    func splitsByCount() {
        let batches = WriteBatching.batches(statementSizes: Array(repeating: 10, count: 7), fixedSize: 50, maxSize: 1_000, maxCount: 3)
        #expect(batches == [0..<3, 3..<6, 6..<7])
    }

    @Test("Batches keep the whole command within its size limit: catches a command the server refuses as too large")
    func splitsBySize() {
        // 50 + 400 + 400 = 850 fits; a third 400 would make 1,250.
        let batches = WriteBatching.batches(statementSizes: [400, 400, 400, 100], fixedSize: 50, maxSize: 1_000, maxCount: 3)
        #expect(batches == [0..<2, 2..<4])
    }

    @Test("A statement that fills a command alone still gets one: catches an endless loop on a big document")
    func loneStatement() {
        let batches = WriteBatching.batches(statementSizes: [5, 2_000, 5], fixedSize: 50, maxSize: 1_000, maxCount: 3)
        #expect(batches == [0..<1, 1..<2, 2..<3])
        #expect(WriteBatching.batches(statementSizes: [], fixedSize: 50, maxSize: 1_000, maxCount: 3).isEmpty)
    }

    @Test("Missing limits from an old hello fall back to MongoDB's documented values, and a command may be 16 KiB over: catches a zero-sized batch")
    func defaultLimits() {
        let limits = WriteLimits(maxBSONObjectSize: nil, maxWriteBatchSize: nil)
        #expect(limits == .standard)
        #expect(limits.maxBSONObjectSize == 16 * 1024 * 1024)
        #expect(limits.maxWriteBatchSize == 100_000)
        #expect(limits.maxMessageSize == 48_000_000)
        #expect(limits.maxCommandSize == 16 * 1024 * 1024 + 16 * 1024)
        #expect(limits.maxStatementSize == 16 * 1024 * 1024 + 16 * 1024)
        #expect(WriteLimits(maxBSONObjectSize: 1_000, maxWriteBatchSize: 10).maxCommandSize == 1_000 + 16 * 1024)
    }

    @Test("A statement over the statement limit, or too big for a message even alone, is refused before anything is sent: catches a server refusal mid-import")
    func planRefusesUnsendable() {
        let limits = WriteLimits(maxBSONObjectSize: 1_000, maxWriteBatchSize: 10, maxMessageSize: 100_000)
        // The statement limit is the document limit plus 16 KiB.
        #expect(throws: Never.self) {
            try WriteBatching.plan(statementSizes: [limits.maxStatementSize], documentSizes: [], fixedSize: 100, limits: limits)
        }
        #expect {
            try WriteBatching.plan(statementSizes: [10, limits.maxStatementSize + 1], documentSizes: [], fixedSize: 100, limits: limits)
        } throws: { error in
            guard case .invalidWrite(let message)? = error as? DatabaseError else { return false }
            return message.contains("Document 2 of 2 is too large to send")
        }
        // A message can't hold a statement bigger than what's left after its fixed parts.
        let small = WriteLimits(maxBSONObjectSize: 100_000, maxWriteBatchSize: 10, maxMessageSize: 1_000)
        #expect(throws: DatabaseError.self) {
            try WriteBatching.plan(statementSizes: [901], documentSizes: [], fixedSize: 100, limits: small)
        }
        #expect(throws: Never.self) { try WriteBatching.plan(statementSizes: [900], documentSizes: [], fixedSize: 100, limits: small) }
    }

    @Test("Planning checks document sizes against the server's limit, then splits by count and message size: catches a plan that skips a check")
    func planChecksThenSplits() throws {
        let limits = WriteLimits(maxBSONObjectSize: 100, maxWriteBatchSize: 2)
        #expect(throws: DatabaseError.self) { try WriteBatching.plan(statementSizes: [10], documentSizes: [101], fixedSize: 50, limits: limits) }
        #expect(try WriteBatching.plan(statementSizes: [10, 10, 10], documentSizes: [10, 10, 10], fixedSize: 50, limits: limits) == [0..<2, 2..<3])
        let bySize = WriteLimits(maxBSONObjectSize: 1_000, maxWriteBatchSize: 100, maxMessageSize: 1_000)
        #expect(try WriteBatching.plan(statementSizes: [400, 400, 400], documentSizes: [], fixedSize: 100, limits: bySize) == [0..<2, 2..<3])
    }

    // MARK: Sending

    @Test("Parts merge into one result with errors and upserts at the caller's indexes: catches error 2 of part 2 reported as 2")
    func mergesParts() async throws {
        let result = try await WriteBatching.send([0..<3, 3..<5], ordered: false) { range in
            if range.lowerBound == 0 {
                return WriteResult(inserted: 2, writeErrors: [Self.duplicate(at: 1)])
            }
            return WriteResult(matched: 1, upserted: [WriteResult.Upsert(index: 1, id: .int32(9))], writeErrors: [Self.duplicate(at: 0)])
        }
        #expect(result.inserted == 2)
        #expect(result.matched == 1)
        #expect(result.writeErrors.map(\.index) == [1, 3])
        #expect(result.upserted == [WriteResult.Upsert(index: 4, id: .int32(9))])
    }

    @Test("An ordered write stops after the first part with an error: catches later documents written after a failure")
    func orderedStops() async throws {
        let sent = SentParts()
        let result = try await WriteBatching.send([0..<2, 2..<4], ordered: true) { range in
            await sent.record(range)
            return WriteResult(inserted: 1, writeErrors: [Self.duplicate(at: 1)])
        }
        #expect(await sent.ranges == [0..<2])
        #expect(result.writeErrors.map(\.index) == [1])
    }

    @Test("An unordered write sends every part despite errors: catches an import stopping at the first duplicate")
    func unorderedContinues() async throws {
        let sent = SentParts()
        _ = try await WriteBatching.send([0..<2, 2..<4], ordered: false) { range in
            await sent.record(range)
            return WriteResult(inserted: 1, writeErrors: [Self.duplicate(at: 1)])
        }
        #expect(await sent.ranges == [0..<2, 2..<4])
    }

    @Test("A first part that fails throws its own error, since nothing was written: catches a refusal reported as an unknown outcome")
    func firstPartFails() async {
        let refusal = DatabaseError.server(ServerError(code: 13, codeName: "Unauthorized", message: "not authorized"))
        await #expect(throws: refusal) {
            _ = try await WriteBatching.send([0..<2, 2..<4], ordered: false) { _ in throw refusal }
        }
    }

    @Test("A later part that fails reports an unknown outcome, since earlier parts were written: catches a partial write reported as a refusal")
    func laterPartFails() async {
        let refusal = DatabaseError.server(ServerError(code: 13, codeName: "Unauthorized", message: "not authorized"))
        await #expect {
            _ = try await WriteBatching.send([0..<2, 2..<4], ordered: false) { range in
                if range.lowerBound == 0 { return WriteResult(inserted: 2) }
                throw refusal
            }
        } throws: { error in
            guard case .writeOutcomeUnknown(let message, let connectionLost)? = error as? DatabaseError else { return false }
            return message.contains("not authorized") && !connectionLost
        }
    }

    @Test("A later part's failure that isn't a DatabaseError is an unknown outcome without Retry: catches any failure offered as a lost connection")
    func laterPartFailsUnmapped() async {
        struct Unmapped: Error {}
        await #expect {
            _ = try await WriteBatching.send([0..<2, 2..<4], ordered: false) { range in
                if range.lowerBound == 0 { return WriteResult(inserted: 2) }
                throw Unmapped()
            }
        } throws: { error in
            guard case .writeOutcomeUnknown(_, let connectionLost)? = error as? DatabaseError else { return false }
            return !connectionLost
        }
    }

    @Test("A one-part write whose reply is in returns its result even if the task was cancelled meanwhile: catches a known outcome thrown away")
    func replyBeforeCancel() async throws {
        let task = Task {
            try await WriteBatching.send([0..<2], ordered: true) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return WriteResult(inserted: 2)
            }
        }
        #expect(try await task.value.inserted == 2)
    }

    @Test("Cancelled between parts, the call ends with an unknown outcome and sends no more: catches ⌘. claiming nothing was written")
    func cancelledBetweenParts() async throws {
        let sent = SentParts()
        let task = Task {
            try await WriteBatching.send([0..<2, 2..<4], ordered: false) { range in
                await sent.record(range)
                withUnsafeCurrentTask { $0?.cancel() }
                return WriteResult(inserted: 2)
            }
        }
        await #expect {
            _ = try await task.value
        } throws: { error in
            guard case .writeOutcomeUnknown(_, let connectionLost)? = error as? DatabaseError else { return false }
            return !connectionLost
        }
        #expect(await sent.ranges == [0..<2])
    }

    private static func duplicate(at index: Int) -> WriteError {
        WriteError(index: index, error: ServerError(code: 11000, codeName: "DuplicateKey", message: "E11000"), keyPattern: ["_id": .int32(1)])
    }
}

/// The parts a send passed to its closure, in order.
private actor SentParts {
    private(set) var ranges: [Range<Int>] = []

    func record(_ range: Range<Int>) {
        ranges.append(range)
    }
}
