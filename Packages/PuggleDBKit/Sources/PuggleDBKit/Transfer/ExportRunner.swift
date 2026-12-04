import Foundation

extension ExportSource {
    /// What it reads, one part per file: each collection of several on its own.
    var readSources: [ReadSource] {
        switch self {
        case .collection(let namespace): [.collection(namespace)]
        case .query(let namespace, let spec): [.query(namespace, spec)]
        case .aggregation(let namespace, let pipeline, let options): [.aggregation(namespace, pipeline: pipeline, options: options)]
        case .documents(let documents, let name): [.documents(documents, name: name)]
        case .collections(let namespaces):
            // Each collection once, in the order given.
            namespaces.reduce(into: [CollectionNamespace]()) { list, namespace in
                if !list.contains(namespace) { list.append(namespace) }
            }.map(ReadSource.collection)
        }
    }

    var isSeveralCollections: Bool {
        if case .collections = self { true } else { false }
    }
}

enum ExportPlanning {
    static func problem(_ job: ExportJob) -> String? {
        if case .collections(let namespaces) = job.source, namespaces.isEmpty {
            return "Choose at least one collection to export."
        }
        if case .aggregation(_, let pipeline, _) = job.source, CommandBuilder.pipelineWrites(pipeline) {
            return "A pipeline that writes ($out or $merge) can’t be exported. Remove its last stage to export its results."
        }
        let several = job.source.readSources.count > 1
        switch job.format {
        case .bsonDump:
            if case .documents = job.source {
                return "Selected documents can’t be dumped: a dump holds collections, or a query’s or an aggregation’s results. Export them as JSON or CSV instead."
            }
            switch job.destination {
            case .file: return "A dump goes to a folder, not a file."
            case .text: return "A dump goes to a folder; it can’t be copied as text."
            case .folder: return nil
            }
        case .csv(let options):
            if options.delimiter.isEmpty { return "The CSV delimiter can’t be empty." }
            if options.delimiter.contains(where: { $0 == "\"" || $0.isNewline }) {
                return "The CSV delimiter can’t hold a quote or a line break."
            }
        case .json:
            break
        }
        if several {
            switch job.destination {
            case .file: return "Several collections go to a folder, a file for each."
            case .text: return "Several collections can’t be copied as text. Export them to a folder."
            case .folder: break
            }
        }
        return nil
    }
}

/// Runs one export.
struct ExportRunner {
    let job: ExportJob
    let session: any MongoSession
    let stop: TransferStopSignal
    var reporter: ProgressReporter
    var report = TransferReport()
    /// Each database's collections, listed once, by the database's name's scalars.
    private var infos: [ScalarName: [CollectionInfo]] = [:]

    init(job: ExportJob, session: any MongoSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.job = job
        self.session = session
        self.stop = stop
        reporter = ProgressReporter(send: progress)
    }

    private var batchSize: Int { max(job.batchSize, 1) }

    mutating func run() async throws -> TransferReport {
        if let problem = ExportPlanning.problem(job) { throw TransferError(problem) }
        let clock = ContinuousClock()
        let start = clock.now
        if case .bsonDump = job.format {
            try await runDump()
        } else {
            try await runText()
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.item = nil
        reporter.reportNow()
        return report
    }

    // MARK: JSON and CSV

    private mutating func runText() async throws {
        let sources = job.source.readSources
        let several = job.source.isSeveralCollections
        reporter.progress.expectedDocuments = try await expectedTotal(sources, countsViews: true)
        if several { reporter.progress.item = sources.first?.namespace?.description }
        reporter.reportNow()
        if case .folder(let folder) = job.destination {
            try ExportFolders.make(folder)
            report.output = folder
        }
        let names = fileNames(sources)
        for (index, source) in sources.enumerated() {
            if stop.isStopped {
                report.wasStopped = true
                break
            }
            if several {
                reporter.progress.item = source.namespace?.description
                reporter.report()
            }
            let sink: ExportSink
            switch job.destination {
            case .file(let url): sink = try ExportSink.file(url)
            case .folder(let folder):
                let name = names[index] + job.fileNameSuffix + "." + job.format.fileExtension
                sink = try ExportSink.file(folder.appendingPathComponent(name, isDirectory: false))
            case .text: sink = ExportSink.text()
            }
            guard let written = try await writeText(source, to: sink) else {
                sink.discard()
                report.wasStopped = true
                break
            }
            let text = try sink.finish()
            report.documents += written
            if several { report.parts.append(TransferReport.Part(name: source.namespace?.description ?? names[index], documents: written)) }
            switch job.destination {
            case .file(let url): report.output = url
            case .text: report.text = text
            case .folder: break
            }
        }
    }

    /// File names for a folder: each collection's name, or for collections of the same name in several databases,
    /// "database.collection". Names a Mac's disk takes for the same file (they differ only in case, as `Users` and
    /// `users` may) get `_2`, `_3`…
    private func fileNames(_ sources: [ReadSource]) -> [String] {
        let names = sources.map { source -> String in
            if case .documents(_, let name) = source { return name }
            return source.namespace?.collection ?? ""
        }
        var used = Set<String>()
        return sources.enumerated().map { index, source in
            let repeated = names.filter { $0 == names[index] }.count > 1
            let name = TransferFileNames.plainName(repeated ? source.namespace?.description ?? names[index] : names[index])
            var unique = name
            var suffix = 2
            while !used.insert(TransferFileNames.diskKey(unique)).inserted {
                unique = "\(name)_\(suffix)"
                suffix += 1
            }
            return unique
        }
    }

    /// Writes one source's documents as text. Nil when the export was stopped first.
    private mutating func writeText(_ source: ReadSource, to sink: ExportSink) async throws -> Int? {
        var feed = try await DocumentFeed.open(source, session: session, batchSize: batchSize)
        do {
            var fields: [String]?
            if case .csv(let options) = job.format {
                fields = options.fields.isEmpty ? nil : options.fields
            } else {
                fields = []
            }
            var encoder = fields.map { ExportTextEncoder(format: job.format, fields: $0) }
            encoder?.start(into: &sink.buffer)
            // Without columns, a CSV export holds back its first documents to find them.
            var held: [BSONDocument] = []
            var written = 0
            while let batch = try await feed.next() {
                if encoder == nil {
                    held += batch
                    if held.count >= FieldScan.defaultLimit {
                        encoder = startEncoder(held: &held, into: sink)
                    }
                } else {
                    for document in batch { encoder?.encode(document, into: &sink.buffer) }
                }
                try sink.flushIfNeeded()
                written += batch.count
                reporter.progress.documents += batch.count
                reporter.report()
                if stop.isStopped, !feed.isFinished {
                    await feed.close()
                    return nil
                }
            }
            if encoder == nil { encoder = startEncoder(held: &held, into: sink) }
            encoder?.finish(into: &sink.buffer)
            return written
        } catch {
            await feed.close()
            throw error
        }
    }

    /// The CSV encoder for the columns found in the documents held back, which it then writes.
    private func startEncoder(held: inout [BSONDocument], into sink: ExportSink) -> ExportTextEncoder {
        var encoder = ExportTextEncoder(format: job.format, fields: FieldScan.paths(in: held.prefix(FieldScan.defaultLimit)))
        encoder.start(into: &sink.buffer)
        for document in held { encoder.encode(document, into: &sink.buffer) }
        held = []
        return encoder
    }

    // MARK: Dumps

    private mutating func runDump() async throws {
        guard case .folder(let root) = job.destination else { return }
        let sources = job.source.readSources
        let several = job.source.isSeveralCollections
        reporter.progress.expectedDocuments = try await expectedTotal(sources, countsViews: false)
        if several { reporter.progress.item = sources.first?.namespace?.description }
        reporter.reportNow()
        try ExportFolders.make(root)
        report.output = root
        // A dump's files are named for their collections, so two whose names the disk takes for one can't both go.
        let caseSensitive = (try? root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
        var usedNames = Set<String>()
        for source in sources {
            if stop.isStopped {
                report.wasStopped = true
                break
            }
            guard let namespace = source.namespace else { continue }
            if several {
                reporter.progress.item = namespace.description
                reporter.report()
            }
            let info = try await collectionInfo(namespace)
            if info == nil, source.isWholeCollection {
                report.record(TransferIssue(location: namespace.description, message: "This collection isn’t there any more, so it wasn’t exported."))
                continue
            }
            let base = TransferFileNames.dumpName(namespace.collection)
            let key = namespace.database + "/" + (caseSensitive ? base.precomposedStringWithCanonicalMapping : TransferFileNames.diskKey(base))
            guard usedNames.insert(key).inserted else {
                report.record(TransferIssue(location: namespace.description, message: "This collection wasn’t exported: its files would replace another’s, since this Mac’s disk doesn’t tell their names apart."))
                continue
            }
            let folder = root.appendingPathComponent(namespace.database, isDirectory: true)
            try ExportFolders.make(folder)
            let metadataURL = folder.appendingPathComponent(base + ".metadata.json", isDirectory: false)
            if let info, info.kind == .view, source.isWholeCollection {
                // A view is its definition: metadata only.
                let metadata = DumpMetadata(options: info.options, indexes: [], collectionName: namespace.collection, type: "view")
                try metadata.json().write(to: metadataURL, options: .atomic)
                if several { report.parts.append(TransferReport.Part(name: namespace.description)) }
                continue
            }
            // The metadata is read before the documents are written, so a failure leaves no documents without it.
            let metadata = try await dumpMetadata(namespace, info: info, isWholeCollection: source.isWholeCollection)
            let sink = try ExportSink.file(folder.appendingPathComponent(base + ".bson", isDirectory: false))
            guard let written = try await writeBSON(source, namespace: namespace, to: sink) else {
                sink.discard()
                report.wasStopped = true
                break
            }
            _ = try sink.finish()
            try metadata.json().write(to: metadataURL, options: .atomic)
            report.documents += written.documents
            report.failed += written.failed
            if several { report.parts.append(TransferReport.Part(name: namespace.description, documents: written.documents, failed: written.failed)) }
        }
    }

    /// A collection's metadata as a dump keeps it. A query's or an aggregation's results on a view are a plain
    /// collection's documents.
    private func dumpMetadata(_ namespace: CollectionNamespace, info: CollectionInfo?, isWholeCollection: Bool) async throws -> DumpMetadata {
        guard let info, info.kind != .view else { return DumpMetadata(collectionName: namespace.collection, type: "collection") }
        let indexes = try await session.indexes(of: namespace).map(\.document)
        let uuid = try await Self.uuid(of: namespace, session: session)
        return DumpMetadata(options: info.options, indexes: indexes, uuid: uuid, collectionName: namespace.collection, type: Self.typeName(info.kind))
    }

    static func typeName(_ kind: CollectionSummary.Kind) -> String {
        switch kind {
        case .collection: "collection"
        case .view: "view"
        case .timeseries: "timeseries"
        case .other(let name): name
        }
    }

    /// The collection's UUID as 32 hex digits, when the server says (it doesn't for views and time-series
    /// collections, nor to a user who may only list names).
    static func uuid(of namespace: CollectionNamespace, session: any MongoSession) async throws -> String? {
        do {
            let reply = try await session.runCommand(TransferCommands.listCollection(namespace.collection), on: namespace.database)
            guard let entry = reply["cursor"]?.documentValue?["firstBatch"]?.arrayValue?.first?.documentValue,
                  case .binary(let binary)? = entry["info"]?.documentValue?["uuid"], binary.subtype == BSONBinary.uuidSubtype, binary.data.count == 16
            else { return nil }
            return HexCoding.encode(binary.data)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }

    /// Writes one source's documents as BSON, one after another. Nil when the export was stopped first.
    private mutating func writeBSON(_ source: ReadSource, namespace: CollectionNamespace, to sink: ExportSink) async throws -> (documents: Int, failed: Int)? {
        var feed = try await DocumentFeed.open(source, session: session, batchSize: batchSize)
        do {
            var written = 0
            var failed = 0
            while let batch = try await feed.next() {
                for document in batch {
                    do {
                        sink.buffer.append(contentsOf: try document.bsonBytes(maxLevels: BSONNesting.maxLevels))
                        written += 1
                    } catch {
                        failed += 1
                        report.record(TransferIssue(
                            location: DocumentLocation.id(document["_id"], collection: namespace.description).description,
                            message: TransferImporting.message(for: error)
                        ))
                    }
                }
                try sink.flushIfNeeded()
                reporter.progress.documents += batch.count
                reporter.report()
                if stop.isStopped, !feed.isFinished {
                    await feed.close()
                    return nil
                }
            }
            return (written, failed)
        } catch {
            await feed.close()
            throw error
        }
    }

    // MARK: Shared

    /// The documents expected in all, or nil when any count is unknown. A dump writes no documents for a view.
    private mutating func expectedTotal(_ sources: [ReadSource], countsViews: Bool) async throws -> Int? {
        var total = 0
        for source in sources {
            if !countsViews, source.isWholeCollection, let namespace = source.namespace, try await collectionInfo(namespace)?.kind == .view { continue }
            guard let count = try await source.expectedCount(session: session) else { return nil }
            total += count
        }
        return total
    }

    private mutating func collectionInfo(_ namespace: CollectionNamespace) async throws -> CollectionInfo? {
        let database = ScalarName(namespace.database)
        if infos[database] == nil {
            infos[database] = try await session.collections(in: namespace.database)
        }
        return infos[database]?.first { $0.name.utf8.elementsEqual(namespace.collection.utf8) }
    }
}

// MARK: Previews and fields

enum ExportPreviewText {
    static func text(for documents: [BSONDocument], format: ExportFormat) -> String {
        if case .bsonDump = format { return ShellSyntax.render(documents).text }
        var fields: [String] = []
        if case .csv(let options) = format { fields = options.fields.isEmpty ? FieldScan.paths(in: documents) : options.fields }
        var encoder = ExportTextEncoder(format: format, fields: fields)
        var buffer: [UInt8] = []
        encoder.start(into: &buffer)
        for document in documents { encoder.encode(document, into: &buffer) }
        encoder.finish(into: &buffer)
        return String(decoding: buffer, as: UTF8.self)
    }
}

/// Field paths in the order first seen, told apart scalar by scalar: `é` and `e` with U+0301 are two fields.
struct FieldPathCollector {
    private(set) var paths: [String] = []
    private var seen = Set<ScalarName>()
    let expandingArrays: Bool

    mutating func add(_ document: BSONDocument) {
        add(document, prefix: nil)
    }

    private mutating func add(_ document: BSONDocument, prefix: String?) {
        for element in document {
            let path = prefix.map { $0 + "." + element.key } ?? element.key
            switch element.value {
            case .document(let inner) where !inner.isEmpty:
                add(inner, prefix: path)
            case .array(let items) where expandingArrays && !items.isEmpty:
                for index in items.indices { insert(path + "." + String(index)) }
            default:
                insert(path)
            }
        }
    }

    private mutating func insert(_ path: String) {
        if seen.insert(ScalarName(path)).inserted { paths.append(path) }
    }
}

enum FieldScanning {
    static func scan(_ source: ExportSource, session: any MongoSession, limit: Int?, expandingArrays: Bool) async throws -> [String] {
        var collector = FieldPathCollector(expandingArrays: expandingArrays)
        for part in source.readSources {
            var feed = try await DocumentFeed.open(part, session: session, batchSize: min(limit ?? 1000, 1000), limit: limit)
            do {
                var read = 0
                while let batch = try await feed.next() {
                    for document in batch.prefix((limit ?? .max) - read) { collector.add(document) }
                    read += batch.count
                    if let limit, read >= limit { break }
                }
                if !feed.isFinished { await feed.close() }
            } catch {
                await feed.close()
                throw error
            }
        }
        return collector.paths
    }
}
