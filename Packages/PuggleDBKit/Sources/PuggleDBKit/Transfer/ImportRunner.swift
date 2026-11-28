import Foundation

/// Runs one import of a JSON, CSV or BSON source into a collection.
struct ImportRunner {
    let job: ImportJob
    let session: any MongoSession
    let stop: TransferStopSignal
    var reporter: ProgressReporter

    init(job: ImportJob, session: any MongoSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.job = job
        self.session = session
        self.stop = stop
        reporter = ProgressReporter(send: progress)
    }

    mutating func run() async throws -> TransferReport {
        if session.profile.isReadOnly { throw DatabaseError.readOnly }
        try TransferTargets.check(job.target)
        let clock = ContinuousClock()
        let start = clock.now
        let writer = DocumentWriter(
            session: session, namespace: job.target, mode: job.mode == .upsert ? .upsert : .insert, ordered: job.stopsAtFirstError,
            bypassesValidation: false, batchSize: job.batchSize
        )
        var report = TransferReport()
        // The source opens before anything is dropped, so a file that can't be read changes nothing.
        switch job.format {
        case .json:
            var reader = JSONDocumentReader(try ImportSources.text(job.input, chunkSize: job.chunkSize))
            try await prepareTarget()
            report.wasStopped = try await importJSON(&reader, into: writer)
        case .csv:
            let analysis = try CSVAnalyzer.analyze(job.input, options: job.csv, limit: CSVImport.defaultLimit, chunkSize: job.chunkSize)
            var reader = CSVRecordReader(try ImportSources.text(job.input, chunkSize: job.chunkSize), delimiter: analysis.delimiter, qualifier: job.csv.qualifier)
            try await prepareTarget()
            report.wasStopped = try await importCSV(&reader, columns: analysis.columns, into: writer)
        case .bson:
            var stream = BSONDocumentStream(try ImportSources.raw(job.input, chunkSize: job.chunkSize))
            try stream.prime()
            try await prepareTarget()
            reporter.progress.expectedBytes = stream.total
            reporter.reportNow()
            report.wasStopped = try await TransferImporting.importBSON(&stream, file: nil, into: writer, stop: stop, reporter: &reporter, progressBase: 0)
        }
        try await writer.flush()
        writer.add(to: &report)
        report.duration = start.duration(to: clock.now)
        reporter.progress.documents = writer.processed
        reporter.reportNow()
        return report
    }

    /// Drops the target first, or makes sure documents can go into it as asked: not a view, and not replaced one by
    /// one in a time-series collection, which the server refuses for every document.
    private func prepareTarget() async throws {
        if job.mode == .dropFirst {
            try await session.dropCollection(job.target)
            return
        }
        var cache = CollectionInfoCache()
        guard let existing = try await cache.infoIfListed(job.target, session: session) else { return }
        if existing.kind == .view {
            throw TransferError("“\(job.target.collection)” is a view, so documents can’t be imported into it. Choose a collection, or Drop First to replace the view.")
        }
        if existing.kind == .timeseries, job.mode == .upsert {
            throw TransferError(TransferTargets.timeseriesReplacementMessage(job.target.collection, choices: "Import with Insert or Drop First instead."))
        }
    }

    private mutating func importJSON(_ reader: inout JSONDocumentReader, into writer: DocumentWriter) async throws -> Bool {
        reporter.progress.expectedBytes = reader.total
        reporter.reportNow()
        var sinceCheck = 0
        while let item = try reader.next() {
            switch item {
            case .document(let document, let location):
                do {
                    try await writer.add(try EncodedDocument(document), id: document["_id"], location: location)
                } catch let error as BSONEncodingError {
                    try await writer.fail(TransferIssue(location: location.description, message: TransferImporting.message(for: error)))
                }
            case .failure(let issue):
                try await writer.fail(issue)
            }
            if writer.stoppedAtFailure { return false }
            sinceCheck += 1
            if sinceCheck >= writer.batchSize {
                sinceCheck = 0
                if try await TransferImporting.checkpoint(writer, stop: stop, reporter: &reporter, bytes: reader.consumed) { return true }
            }
        }
        reporter.progress.bytes = reader.consumed
        return false
    }

    private mutating func importCSV(_ reader: inout CSVRecordReader, columns: [CSVColumn], into writer: DocumentWriter) async throws -> Bool {
        reporter.progress.expectedBytes = reader.total
        reporter.reportNow()
        try reader.skipLines(job.csv.skippedLines)
        if job.csv.hasHeader { _ = try reader.next() }
        let plan = CSVDocumentPlan(columns: columns, options: job.csv)
        var sinceCheck = 0
        while let record = try reader.next() {
            if record.isBlank { continue }
            let location = DocumentLocation.row(record.row)
            if let problem = CSVAnalyzer.problem(with: record, columnCount: columns.count) {
                try await writer.fail(problem)
            } else {
                switch plan.document(from: record.cells) {
                case .document(let document) where document.isEmpty:
                    // A row of empty cells, left out.
                    writer.skip()
                case .document(let document):
                    do {
                        try await writer.add(try EncodedDocument(document), id: document["_id"], location: location)
                    } catch let error as BSONEncodingError {
                        try await writer.fail(TransferIssue(location: location.description, message: TransferImporting.message(for: error)))
                    }
                case .failure(let message):
                    try await writer.fail(TransferIssue(location: location.description, message: message))
                }
            }
            if writer.stoppedAtFailure { return false }
            sinceCheck += 1
            if sinceCheck >= writer.batchSize {
                sinceCheck = 0
                if try await TransferImporting.checkpoint(writer, stop: stop, reporter: &reporter, bytes: reader.consumed) { return true }
            }
        }
        reporter.progress.bytes = reader.consumed
        return false
    }
}

/// Steps imports and restores share.
enum TransferImporting {
    /// Between two batches: writes what's waiting, reports progress, and says whether the job was asked to stop.
    static func checkpoint(_ writer: DocumentWriter, stop: TransferStopSignal, reporter: inout ProgressReporter, bytes: Int64, progressBase: Int = 0) async throws -> Bool {
        try await writer.flush()
        try Task.checkCancellation()
        reporter.progress.bytes = bytes
        reporter.progress.documents = progressBase + writer.processed
        reporter.report()
        return stop.isStopped && !writer.stoppedAtFailure
    }

    /// Imports a BSON stream's documents as they are. True when the job was asked to stop part-way.
    static func importBSON(
        _ stream: inout BSONDocumentStream, file: String?, into writer: DocumentWriter, stop: TransferStopSignal, reporter: inout ProgressReporter,
        progressBase: Int, bytesBase: Int64 = 0
    ) async throws -> Bool {
        var sinceCheck = 0
        while let item = try stream.next() {
            switch item {
            case .document(let encoded, let document, let number):
                try await writer.add(encoded, id: document["_id"], location: .document(number, file: file))
            case .failure(let number, let message, _):
                try await writer.fail(TransferIssue(location: DocumentLocation.document(number, file: file).description, message: message))
            }
            if writer.stoppedAtFailure { return false }
            sinceCheck += 1
            if sinceCheck >= writer.batchSize {
                sinceCheck = 0
                if try await checkpoint(writer, stop: stop, reporter: &reporter, bytes: bytesBase + stream.consumed, progressBase: progressBase) { return true }
            }
        }
        reporter.progress.bytes = bytesBase + stream.consumed
        return false
    }

    static func message(for error: BSONEncodingError) -> String {
        switch error {
        case .nullInFieldName(let name): "The field name \(TransferText.quoted(name)) holds a NUL character, which BSON can’t store."
        case .nullInRegex: "A regular expression holds a NUL character, which BSON can’t store."
        case .nestedTooDeeply: "This document nests deeper than MongoDB’s \(BSONNesting.maxLevels) levels."
        }
    }
}

enum TransferTargets {
    static func timeseriesReplacementMessage(_ collection: String, choices: String) -> String {
        "“\(collection)” is a time-series collection, where documents can’t be replaced one at a time. \(choices)"
    }

    /// Refuses a target with no database or collection name before anything is read.
    static func check(_ namespace: CollectionNamespace) throws {
        guard !namespace.database.isEmpty, !namespace.collection.isEmpty else {
            throw TransferError("Choose a database and a collection to import into.")
        }
    }
}

extension CSVImport {
    /// The rows an import reads to find the columns' types when the options don't give them.
    static let defaultLimit = 1000
}

// MARK: Formats

enum ImportFormatDetection {
    static func detect(_ url: URL) -> ImportFormat? {
        switch url.pathExtension.lowercased() {
        case "json", "jsonl", "ndjson": return .json
        case "csv", "tsv", "tab": return .csv
        case "bson": return .bson
        default: break
        }
        guard let source = try? FileChunkSource(url: url, chunkSize: 4096), let start = try? source.nextChunk() else { return nil }
        if looksLikeBSON(start, fileSize: source.total) { return .bson }
        // The start as text, its byte-order mark skipped or its UTF-16 decoded.
        let text = (try? TextChunkSource(MemoryChunkSource(start)).nextChunk()) ?? []
        guard let first = text.first(where: { ![UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r")].contains($0) }) else {
            return nil
        }
        if first == UInt8(ascii: "[") || first == UInt8(ascii: "{") { return .json }
        if url.pathExtension.lowercased() == "txt" { return .csv }
        let firstLine = text.prefix { $0 != UInt8(ascii: "\n") && $0 != UInt8(ascii: "\r") }
        if firstLine.contains(where: { [UInt8(ascii: ","), UInt8(ascii: ";"), UInt8(ascii: "\t"), UInt8(ascii: "|")].contains($0) }) { return .csv }
        return nil
    }

    /// A first document whose length fits the file, that ends in a NUL, and whose first element has a known type and
    /// a name: a text file almost never starts so.
    static func looksLikeBSON(_ bytes: [UInt8], fileSize: Int64?) -> Bool {
        guard bytes.count >= 5 else { return false }
        let length = Int(UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24)
        guard length >= 5, length <= BSONDocumentStream.maxFramedBytes else { return false }
        if let fileSize, Int64(length) > fileSize { return false }
        if length <= bytes.count, bytes[length - 1] != 0 { return false }
        if length == 5 { return bytes[4] == 0 }
        guard BSONType(rawValue: bytes[4]) != nil else { return false }
        // The first field's name ends with a NUL within the document.
        return bytes[5..<min(length, bytes.count)].contains(0)
    }
}

enum ImportPreviewReading {
    static func read(_ input: ImportInput, format: ImportFormat, limit: Int, chunkSize: Int) throws -> ImportPreview {
        switch format {
        case .json:
            var reader = JSONDocumentReader(try ImportSources.text(input, chunkSize: chunkSize))
            var documents: [BSONDocument] = []
            var issues: [TransferIssue] = []
            while documents.count < limit, issues.count < TransferReport.maxIssues, let item = try reader.next() {
                switch item {
                case .document(let document, _): documents.append(document)
                case .failure(let issue): issues.append(issue)
                }
            }
            let summary = documents.isEmpty && issues.isEmpty ? "No documents" : reader.summary
            return ImportPreview(documents: documents, issues: issues, summary: summary)
        case .bson:
            var stream = BSONDocumentStream(try ImportSources.raw(input, chunkSize: chunkSize))
            var documents: [BSONDocument] = []
            var issues: [TransferIssue] = []
            while documents.count < limit, let item = try stream.next() {
                switch item {
                case .document(_, let document, _):
                    documents.append(document)
                case .failure(let number, let message, _):
                    issues.append(TransferIssue(location: DocumentLocation.document(number, file: nil).description, message: message))
                }
            }
            return ImportPreview(documents: documents, issues: issues, summary: documents.isEmpty && issues.isEmpty ? "No documents" : "BSON")
        case .csv:
            let analysis = try CSVAnalyzer.analyze(input, options: CSVImportOptions(), limit: limit, chunkSize: chunkSize)
            return ImportPreview(documents: analysis.documents, issues: analysis.issues, summary: "CSV")
        }
    }
}
