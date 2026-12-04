import Foundation

// MARK: Metadata

enum DumpMetadataCoding {
    static func decode(_ data: Data) throws -> DumpMetadata {
        guard let text = String(data: data, encoding: .utf8) else { throw TransferError("The metadata isn’t UTF-8 text.") }
        let document: BSONDocument
        do {
            // The stored form: canonical Extended JSON, where a `$regex`/`$options` pair is a validator's query operator.
            document = try ExtendedJSON.parseStoredDocument(text)
        } catch {
            throw TransferError("The metadata isn’t Extended JSON: \(error.errorDescription ?? error.message)")
        }
        return DumpMetadata(
            options: document["options"]?.documentValue ?? [:],
            indexes: document["indexes"]?.arrayValue?.compactMap(\.documentValue) ?? [],
            uuid: document["uuid"]?.stringValue,
            collectionName: document["collectionName"]?.stringValue,
            type: document["type"]?.stringValue
        )
    }

    /// As MongoDB's tools write it: compact canonical Extended JSON, options left out when there are none.
    static func encode(_ metadata: DumpMetadata) -> Data {
        var document = BSONDocument()
        if !metadata.options.isEmpty { document.append("options", .document(metadata.options)) }
        document.append("indexes", .array(metadata.indexes.map(BSONValue.document)))
        if let uuid = metadata.uuid { document.append("uuid", .string(uuid)) }
        if let name = metadata.collectionName { document.append("collectionName", .string(name)) }
        if let type = metadata.type { document.append("type", .string(type)) }
        return Data(ExtendedJSON.canonicalString(document).utf8)
    }
}

// MARK: Reading a dump folder

enum DumpFolderReading {
    private static let documentSuffixes = [".bson", ".bson.gz"]
    private static let metadataSuffixes = [".metadata.json", ".metadata.json.gz"]

    static func read(_ url: URL) throws -> DumpFolder {
        guard isDirectory(url) else { throw TransferError("“\(url.lastPathComponent)” isn’t a folder.") }
        let databaseFolders = try contents(of: url).filter { isDirectory($0) && (try? holdsDumpFiles($0)) == true }
        var collections: [DumpFolder.Collection] = []
        if !databaseFolders.isEmpty {
            for folder in databaseFolders {
                collections += try readDatabase(folder)
            }
        } else if try holdsDumpFiles(url) {
            collections = try readDatabase(url)
        } else {
            throw TransferError("“\(url.lastPathComponent)” doesn’t hold a dump: there are no .bson or .metadata.json files in it or in the folders inside it.")
        }
        collections.sort { lhs, rhs in
            if !ScalarName.same(lhs.database, rhs.database) { return naturalOrder(lhs.database, rhs.database) }
            return naturalOrder(lhs.name, rhs.name)
        }
        return DumpFolder(url: url, collections: collections)
    }

    /// One database's folder: `<name>.bson` and `<name>.metadata.json` pairs (or their `.gz`), a view's metadata
    /// alone. `system.*` files are left out, except a time-series collection's buckets and old dumps' view
    /// definitions (`system.views.bson`), which make what they hold.
    private static func readDatabase(_ folder: URL) throws -> [DumpFolder.Collection] {
        let database = folder.lastPathComponent
        var documents: [String: URL] = [:]
        var metadata: [String: URL] = [:]
        for file in try contents(of: folder) where !isDirectory(file) {
            let name = file.lastPathComponent
            if let base = base(of: name, suffixes: metadataSuffixes) {
                if metadata[base] == nil || !name.hasSuffix(".gz") { metadata[base] = file }
            } else if let base = base(of: name, suffixes: documentSuffixes) {
                if documents[base] == nil || !name.hasSuffix(".gz") { documents[base] = file }
            }
        }
        var collections: [DumpFolder.Collection] = []
        for base in Set(documents.keys).union(metadata.keys) {
            let name = TransferFileNames.collectionName(fromDumpName: base)
            guard !SystemCollections.isSystem(name) else { continue }
            var info: DumpMetadata?
            if let file = metadata[base] {
                do {
                    info = try DumpMetadataCoding.decode(try DumpFiles.contents(file))
                } catch let error as TransferError {
                    throw TransferError("“\(file.lastPathComponent)” doesn’t read. \(error.message)")
                }
            }
            var documentsFile = documents[base]
            // A time-series collection's data, as MongoDB's tools dump it: its buckets.
            if documentsFile == nil, info?.type == "timeseries" { documentsFile = documents["system.buckets." + base] }
            collections.append(DumpFolder.Collection(database: database, name: name, documentsFile: documentsFile, metadata: info, bytes: size(of: documentsFile)))
        }
        if let views = documents["system.views"] {
            for view in try legacyViews(views, database: database) where !collections.contains(where: { ScalarName.same($0.name, view.name) }) {
                collections.append(view)
            }
        }
        return collections
    }

    /// Views as older dumps keep them: `system.views.bson`, `{ _id: "<database>.<view>", viewOn, pipeline }`.
    private static func legacyViews(_ file: URL, database: String) throws -> [DumpFolder.Collection] {
        var stream = BSONDocumentStream(try DumpFiles.source(file, chunkSize: ChunkSize.standard))
        var views: [DumpFolder.Collection] = []
        while let item = try stream.next() {
            guard case .document(_, let definition, _) = item, case .string(let id)? = definition["_id"], let dot = id.firstIndex(of: "."),
                  definition["viewOn"] != nil else { continue }
            let name = String(id[id.index(after: dot)...])
            let metadata = DumpMetadata(options: CollectionMaking.viewOptions(definition), collectionName: name, type: "view")
            views.append(DumpFolder.Collection(database: database, name: name, documentsFile: nil, metadata: metadata, bytes: 0))
        }
        return views
    }

    private static func base(of name: String, suffixes: [String]) -> String? {
        for suffix in suffixes where name.hasSuffix(suffix) && name.count > suffix.count {
            return String(name.dropLast(suffix.count))
        }
        return nil
    }

    private static func holdsDumpFiles(_ folder: URL) throws -> Bool {
        try contents(of: folder).contains { file in
            !isDirectory(file) && (base(of: file.lastPathComponent, suffixes: documentSuffixes + metadataSuffixes) != nil)
        }
    }

    private static func contents(of folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles])
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func size(of url: URL?) -> Int64 {
        guard let url, let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber else { return 0 }
        return size.int64Value
    }

    /// Names as people sort them: without regard to case, numbers by value.
    static func naturalOrder(_ lhs: String, _ rhs: String) -> Bool {
        switch lhs.compare(rhs, options: [.caseInsensitive, .numeric]) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }
    }
}

extension DumpFolder.Collection {
    /// The documents file holds a time-series collection's buckets (`system.buckets.<name>.bson`), as MongoDB's tools
    /// dump time-series collections, rather than its measurements. A restore puts them in the collection's buckets,
    /// making it as a time-series collection whether or not options are restored, and counts buckets as documents.
    public var holdsBuckets: Bool {
        documentsFile.map { $0.lastPathComponent.hasPrefix("system.buckets.") } ?? false
    }
}

// MARK: Restoring

/// Runs one restore of a dump's collections: the collections side by side (`ParallelImport`), then the views.
struct DumpImportRunner {
    let job: DumpImportJob
    let session: any MongoSession
    let concurrency: ImportConcurrency
    let stop: TransferStopSignal
    let progress: @Sendable (TransferProgress) -> Void
    private var report = TransferReport()
    private var infos = CollectionInfoCache()

    init(job: DumpImportJob, session: any MongoSession, concurrency: ImportConcurrency, stop: TransferStopSignal,
         progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.job = job
        self.session = session
        self.concurrency = concurrency
        self.stop = stop
        self.progress = progress
    }

    mutating func run() async throws -> TransferReport {
        if session.profile.isReadOnly { throw DatabaseError.readOnly }
        var targets = Set<CollectionNamespace>()
        for item in job.items {
            try TransferTargets.check(item.target)
            guard targets.insert(item.target).inserted else {
                throw TransferError("Two collections would be restored as \(item.target). Give one of them another name.")
            }
        }
        let clock = ContinuousClock()
        let start = clock.now
        // Collections first, so a view on one of them finds it.
        let collections = job.items.filter { !$0.source.isView }
        let views = job.items.filter(\.source.isView)
        let total = collections.reduce(Int64(0)) { $0 + $1.source.bytes }
        if !collections.isEmpty {
            let job = job
            let session = session
            let items = collections.map { ParallelImport.Item(name: $0.target.description, bytes: $0.source.bytes, target: $0.target.description) }
            report = try await ParallelImport.run(items, concurrency: concurrency, noun: .collection, stopsAtFirstError: job.stopsAtFirstError, stop: stop,
                                                  progress: progress) { index, _, stop, progress in
                var restorer = DumpCollectionRestorer(job: job, item: collections[index], session: session, stop: stop, progress: progress)
                return try await restorer.run()
            }
        }
        if report.wasStopped || stop.isStopped || (job.stopsAtFirstError && report.failed > 0) {
            if stop.isStopped { report.wasStopped = true }
        } else {
            for item in views {
                if stop.isStopped {
                    report.wasStopped = true
                    break
                }
                try await restoreView(item)
            }
        }
        report.duration = start.duration(to: clock.now)
        progress(TransferProgress(documents: report.documents + report.skipped + report.failed, bytes: total, expectedBytes: total > 0 ? total : nil))
        return report
    }

    private mutating func restoreView(_ item: DumpImportJob.Item) async throws {
        let target = item.target
        report.parts.append(TransferReport.Part(name: target.description))
        guard let options = item.source.metadata?.options, options["viewOn"] != nil else {
            report.record(TransferIssue(location: target.description, message: "The dump doesn’t say what this view is on, so it wasn’t restored."))
            return
        }
        // A view on a collection restored under another name follows it there.
        var renamed: [ScalarName: String] = [:]
        for other in job.items where ScalarName.same(other.source.database, item.source.database) && ScalarName.same(other.target.database, target.database) {
            renamed[ScalarName(other.source.name)] = renamed[ScalarName(other.source.name)] ?? other.target.collection
        }
        let definition = CollectionMaking.viewOptions(options, renamed: renamed)
        do {
            if let existing = try await infos.info(target, session: session) {
                if job.mode == .dropFirst {
                    try await session.dropCollection(target)
                } else if CollectionMaking.isSameView(existing, definition) {
                    return
                } else {
                    report.record(TransferIssue(location: target.description, message: "Something by this name is already there, so the view wasn’t restored."))
                    return
                }
            }
            try await session.createCollection(target, options: definition)
            infos.forget(target.database)
        } catch let error as DatabaseError where error.serverCode != nil {
            report.record(TransferIssue(location: target.description, message: "The view wasn’t restored: \(error.errorDescription ?? "the server refused it.")"))
        }
    }
}

/// Restores one collection of a dump: makes it (or drops it first), writes its documents, then makes its indexes.
private struct DumpCollectionRestorer {
    let job: DumpImportJob
    let item: DumpImportJob.Item
    let session: any MongoSession
    let stop: TransferStopSignal
    var reporter: ProgressReporter
    private var report = TransferReport()
    private var infos = CollectionInfoCache()

    init(job: DumpImportJob, item: DumpImportJob.Item, session: any MongoSession, stop: TransferStopSignal,
         progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.job = job
        self.item = item
        self.session = session
        self.stop = stop
        reporter = ProgressReporter(TransferProgress(expectedBytes: item.source.bytes, item: item.target.description), send: progress)
    }

    mutating func run() async throws -> TransferReport {
        reporter.reportNow()
        report.wasStopped = try await restore().wasStopped
        reporter.reportNow()
        return report
    }

    private mutating func restore() async throws -> (wasStopped: Bool, stoppedAtFailure: Bool) {
        let target = item.target
        let metadata = item.source.metadata
        let holdsBuckets = item.source.holdsBuckets
        var part = TransferReport.Part(name: target.description)
        defer { report.parts.append(part) }
        // The documents file is opened and its start read first, so one that can't be read drops nothing.
        var stream: BSONDocumentStream?
        if let file = item.source.documentsFile {
            var opened = BSONDocumentStream(try DumpFiles.source(file, chunkSize: job.chunkSize))
            try opened.prime()
            stream = opened
        }
        var existing = try await infos.info(target, session: session)
        if job.mode == .dropFirst, existing != nil {
            try await session.dropCollection(target)
            infos.forget(target.database)
            existing = nil
        }
        var bypassesValidation = false
        var replacesDocuments = job.mode == .upsert && !holdsBuckets
        if existing == nil {
            // A collection just made has nothing to replace.
            replacesDocuments = false
            // Made even without options, so an empty collection comes back too. Buckets need the time-series
            // collection they belong to.
            let options = job.restoresOptions || holdsBuckets ? metadata?.options ?? [:] : [:]
            do {
                for option in try await CollectionMaking.create(target, options: options, session: session) {
                    report.record(CollectionMaking.leftOutIssue(option, collection: target))
                }
                // These documents lived under these rules in the collection they came from, so they aren't refused
                // by them now.
                bypassesValidation = job.restoresOptions && options["validator"] != nil
            } catch let error as DatabaseError where error.serverCode != nil {
                let reason = error.errorDescription ?? "the server refused it."
                if holdsBuckets {
                    report.record(TransferIssue(location: target.description, message: "This time-series collection couldn’t be made, so its buckets weren’t restored: \(reason)"))
                    return (false, false)
                }
                report.record(TransferIssue(location: target.description, message: "This collection couldn’t be made with its options, so its documents went into one without them: \(reason)"))
            }
            infos.forget(target.database)
        } else if existing?.kind == .view {
            report.record(TransferIssue(location: target.description, message: "This is a view, so the dump’s documents can’t be restored into it."))
            return (false, false)
        } else if holdsBuckets, existing?.kind != .timeseries {
            report.record(TransferIssue(location: target.description, message: "This isn’t a time-series collection, so the time-series buckets in the dump can’t be restored into it."))
            return (false, false)
        } else if replacesDocuments, existing?.kind == .timeseries {
            report.record(TransferIssue(location: target.description, message: TransferTargets.timeseriesReplacementMessage(
                target.collection, choices: "Its documents weren’t restored: restore it with Insert or Drop First."
            )))
            return (false, false)
        }
        var wasStopped = false
        var stoppedAtFailure = false
        if let file = item.source.documentsFile, var stream {
            // Buckets go straight into the collection's buckets, as they were dumped.
            let namespace = holdsBuckets ? CollectionNamespace(database: target.database, collection: "system.buckets." + target.collection) : target
            let writer = DocumentWriter(
                session: session, namespace: namespace, mode: replacesDocuments ? .upsert : .insert, ordered: job.stopsAtFirstError,
                bypassesValidation: bypassesValidation, batchSize: job.batchSize
            )
            let documentsBase = reporter.progress.documents
            wasStopped = try await TransferImporting.importBSON(
                &stream, file: file.lastPathComponent, into: writer, stop: stop, reporter: &reporter, progressBase: documentsBase
            )
            try await writer.flush()
            writer.add(to: &report)
            part.documents = writer.written
            part.skipped = writer.skipped
            part.failed = writer.failed
            stoppedAtFailure = writer.stoppedAtFailure
            reporter.progress.documents = documentsBase + writer.processed
            reporter.progress.bytes = item.source.bytes
            reporter.report()
        }
        if !wasStopped, !stoppedAtFailure, job.restoresIndexes, let indexes = metadata?.indexes {
            for issue in try await CollectionMaking.createIndexes(indexes, on: target, session: session) { report.record(issue) }
        }
        return (wasStopped, stoppedAtFailure)
    }
}
