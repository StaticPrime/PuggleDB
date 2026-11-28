import Foundation

/// Writes documents into one collection in batches, for imports, restores and copies, and keeps their numbers.
///
/// Inserting, a document whose `_id` is already in the collection is skipped and counted; any other refusal fails
/// the document, with an issue saying where it came from. Upserting, each document replaces the one with its `_id`
/// (`{ q: { _id }, u: document, upsert: true }`), and one without an `_id` is inserted.
///
/// Unordered writes try every document. Ordered writes (`stopsAtFirstError`) stop at the first failure, which ends the
/// job: `stoppedAtFailure` is set, and what came before it is written. A skipped duplicate doesn't end it.
///
/// A write that bypasses validation, refused because the user may not, is sent again without bypassing, once, with an
/// issue saying so.
final class DocumentWriter {
    enum Mode {
        case insert
        case upsert
    }

    private struct Pending {
        var document: EncodedDocument
        var id: BSONValue?
        var location: DocumentLocation
        /// Its place among the documents added, to keep their order across lookups.
        var sequence: Int
    }

    /// Most bytes held before a batch is written, so a batch of large documents doesn't fill memory.
    static let maxBatchBytes = 32 * 1024 * 1024

    let session: any MongoSession
    let namespace: CollectionNamespace
    let mode: Mode
    let ordered: Bool
    private(set) var bypassesValidation: Bool
    let batchSize: Int

    private var pending: [Pending] = []
    private var pendingBytes = 0
    private var added = 0
    private(set) var written = 0
    private(set) var skipped = 0
    private(set) var failed = 0
    private(set) var issues: [TransferIssue] = []
    /// Ordered, a document failed: the job ends here.
    private(set) var stoppedAtFailure = false

    init(session: any MongoSession, namespace: CollectionNamespace, mode: Mode, ordered: Bool, bypassesValidation: Bool, batchSize: Int) {
        self.session = session
        self.namespace = namespace
        self.mode = mode
        self.ordered = ordered
        self.bypassesValidation = bypassesValidation
        self.batchSize = max(batchSize, 1)
    }

    /// Every document done with: written, skipped or failed.
    var processed: Int { written + skipped + failed }

    /// Adds a document to the batch, writing the batch once it's full.
    func add(_ document: EncodedDocument, id: BSONValue?, location: DocumentLocation) async throws {
        guard !stoppedAtFailure else { return }
        guard document.count <= BSONDocumentStream.maxDocumentBytes else {
            try await fail(TransferIssue(location: location.description, message: "This document is \(TransferText.megabytes(document.count)), over MongoDB’s 16 MB limit."))
            return
        }
        pending.append(Pending(document: document, id: id, location: location, sequence: added))
        added += 1
        pendingBytes += document.count
        if pending.count >= batchSize || pendingBytes >= Self.maxBatchBytes { try await flush() }
    }

    /// A document that couldn't be read. What came before it is written first, so issues come in the source's order;
    /// ordered, the job ends here.
    func fail(_ issue: TransferIssue) async throws {
        try await flush()
        guard !stoppedAtFailure else { return }
        failed += 1
        record(issue)
        if ordered { stoppedAtFailure = true }
    }

    /// A document left out on purpose (an empty CSV row).
    func skip() {
        skipped += 1
    }

    func record(_ issue: TransferIssue) {
        if issues.count < TransferReport.maxIssues { issues.append(issue) }
    }

    /// Writes the documents waiting.
    func flush() async throws {
        guard !pending.isEmpty, !stoppedAtFailure else { return }
        let batch = pending[...]
        pending = []
        pendingBytes = 0
        switch mode {
        case .insert:
            try await insert(batch)
        case .upsert:
            // In order, a run of documents with `_id`s replaced, then a run without them inserted.
            var start = batch.startIndex
            while start < batch.endIndex, !stoppedAtFailure {
                let hasID = batch[start].id != nil
                var end = start
                while end < batch.endIndex, (batch[end].id != nil) == hasID { end += 1 }
                if hasID { try await upsert(batch[start..<end]) } else { try await insert(batch[start..<end]) }
                start = end
            }
        }
    }

    /// Adds what this writer did to a report.
    func add(to report: inout TransferReport) {
        report.documents += written
        report.skipped += skipped
        report.failed += failed
        for issue in issues { report.record(issue) }
    }

    // MARK: Writing

    private func insert(_ batch: ArraySlice<Pending>) async throws {
        guard ordered else {
            let result = try await send { options in
                try await self.session.insert(Self.documents(batch), into: self.namespace, options: options)
            }
            written += result.inserted
            noteConcern(result)
            for error in result.writeErrors {
                let item = batch[batch.startIndex + error.index]
                if error.isDuplicateID {
                    skipped += 1
                } else {
                    failed += 1
                    record(issue(item, error))
                }
            }
            return
        }
        // Ordered, the server stops at a duplicate as at any failure, and the rest of the batch is sent again after
        // it. The `_id`s already there are looked up first, so a batch of them isn't sent again once per duplicate.
        let present = try await presentIDs(batch)
        let remaining = batch.filter { $0.id.map { !present.contains($0) } ?? true }
        var start = remaining.startIndex
        while start < remaining.endIndex {
            let result = try await send { options in
                try await self.session.insert(Self.documents(remaining[start...]), into: self.namespace, options: options)
            }
            written += result.inserted
            noteConcern(result)
            guard let error = result.writeErrors.first else { break }
            let item = remaining[start + error.index]
            if error.isDuplicateID {
                skipped += 1
                start += error.index + 1
                continue
            }
            failed += 1
            record(issue(item, error))
            stoppedAtFailure = true
            // The duplicates found beforehand count only up to the failure, where the job ends.
            skipped += batch.prefix { $0.sequence < item.sequence }.count { $0.id.map(present.contains) ?? false }
            return
        }
        skipped += batch.count { $0.id.map(present.contains) ?? false }
    }

    private static func documents(_ items: some Sequence<Pending>) -> RawDocumentBatch {
        var documents = RawDocumentBatch()
        for item in items { documents.append(item.document) }
        return documents
    }

    /// The batch's `_id`s that are in the collection already. None when the lookup fails: the duplicates are then
    /// found as they're written.
    private func presentIDs(_ batch: ArraySlice<Pending>) async throws -> Set<BSONValue> {
        let ids = batch.compactMap(\.id)
        guard !ids.isEmpty else { return [] }
        do {
            let spec = QuerySpec(filter: ["_id": .document(["$in": .array(ids)])], projection: ["_id": .int32(1)])
            let page = try await session.page(of: namespace, spec: spec, window: PageWindow(skip: 0, limit: ids.count))
            return Set(page.documents.compactMap { $0["_id"] })
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return []
        }
    }

    private func upsert(_ batch: ArraySlice<Pending>) async throws {
        let statements = batch.map { item in
            UpdateStatement(filter: Self.filter(id: item.id ?? .null), update: .replacement(item.document), upsert: true)
        }
        let result = try await send { options in
            try await self.session.update(statements, in: self.namespace, options: options)
        }
        written += result.matched + result.upserted.count
        noteConcern(result)
        for error in ordered ? Array(result.writeErrors.prefix(1)) : result.writeErrors {
            failed += 1
            record(issue(batch[batch.startIndex + error.index], error))
        }
        if ordered, !result.writeErrors.isEmpty { stoppedAtFailure = true }
    }

    /// `{ _id: value }`, or for an `_id` that's a document, `{ _id: { $eq: value } }`, so its fields are never read
    /// as operators.
    static func filter(id: BSONValue) -> BSONDocument {
        if case .document = id { return ["_id": .document(["$eq": id])] }
        return ["_id": id]
    }

    private func send(_ write: (WriteOptions) async throws -> WriteResult) async throws -> WriteResult {
        while true {
            let options = WriteOptions(ordered: ordered, bypassDocumentValidation: bypassesValidation)
            do {
                return try await write(options)
            } catch let error as DatabaseError where bypassesValidation && error.serverCode == DatabaseError.unauthorizedCode {
                // Refused before anything was written: the user may not bypass validation.
                bypassesValidation = false
                record(TransferIssue(
                    location: namespace.description,
                    message: "This user may not skip the collection’s validation rules, so its documents were checked against them."
                ))
            }
        }
    }

    private func noteConcern(_ result: WriteResult) {
        guard let concern = result.writeConcernError else { return }
        record(TransferIssue(
            location: namespace.description,
            message: "The documents were written, but the server couldn’t confirm them as the write concern asks: \(concern.detail)"
        ))
    }

    private func issue(_ item: Pending, _ error: WriteError) -> TransferIssue {
        TransferIssue(location: item.location.description, message: error.error.detail)
    }
}
