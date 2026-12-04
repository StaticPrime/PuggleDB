import Foundation

extension CopySource {
    var readSource: ReadSource {
        switch self {
        case .collection(let namespace): .collection(namespace)
        case .query(let namespace, let spec): .query(namespace, spec)
        case .aggregation(let namespace, let pipeline, let options): .aggregation(namespace, pipeline: pipeline, options: options)
        }
    }
}

/// Copies collections from one session to another (or the same one), a batch at a time.
struct CopyRunner {
    let source: any MongoSession
    let target: any MongoSession
    let stop: TransferStopSignal
    var reporter: ProgressReporter
    var report = TransferReport()
    private var sourceInfos = CollectionInfoCache()
    private var targetInfos = CollectionInfoCache()

    init(source: any MongoSession, target: any MongoSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.source = source
        self.target = target
        self.stop = stop
        reporter = ProgressReporter(send: progress)
    }

    // MARK: One copy

    mutating func run(_ copy: CollectionCopy) async throws -> TransferReport {
        if target.profile.isReadOnly { throw DatabaseError.readOnly }
        try TransferTargets.check(copy.target)
        let clock = ContinuousClock()
        let start = clock.now
        if case .collection(let namespace) = copy.source, try await sourceInfos.info(namespace, session: source)?.kind == .view {
            reporter.progress.expectedDocuments = 0
        } else {
            reporter.progress.expectedDocuments = try await copy.source.readSource.expectedCount(session: source)
        }
        reporter.reportNow()
        report.wasStopped = try await perform(copy, renamed: [:], partOfSeveral: false)
        report.duration = start.duration(to: clock.now)
        reporter.reportNow()
        return report
    }

    /// Copies one source. True when it was stopped part-way.
    ///
    /// Nothing is dropped until the source is open, and never a collection the source reads: the same collection,
    /// one a view reads from, or the same collection reached through another name for the server (the server's own
    /// UUID for it says so).
    private mutating func perform(_ copy: CollectionCopy, renamed: [ScalarName: String], partOfSeveral: Bool) async throws -> Bool {
        let namespace = copy.source.namespace
        if case .aggregation(_, let pipeline, _) = copy.source, CommandBuilder.pipelineWrites(pipeline) {
            throw TransferError(TransferCommands.writingPipelineMessage)
        }
        try await checkNotReading(copy.target, from: namespace)
        var sourceInfo: CollectionInfo?
        if case .collection = copy.source {
            sourceInfo = try await sourceInfos.info(namespace, session: source)
            guard sourceInfo != nil else { throw TransferError("\(namespace) isn’t there any more, so it can’t be copied.") }
        }
        var existing = try await targetInfos.info(copy.target, session: target)
        var part = TransferReport.Part(name: copy.target.description)
        defer { if partOfSeveral { report.parts.append(part) } }

        // A view is made as a view on the same collection and pipeline, and never copied as documents.
        if let sourceInfo, sourceInfo.kind == .view {
            let definition = CollectionMaking.viewOptions(sourceInfo.options, renamed: renamed)
            if copy.existing == .replace, existing != nil {
                try await target.dropCollection(copy.target)
                targetInfos.forget(copy.target.database)
                existing = nil
            }
            if let existing {
                guard CollectionMaking.isSameView(existing, definition) else {
                    throw TransferError("\(copy.target) is already there, so the view can’t be made there. Replace it to make the view.")
                }
            } else {
                try await target.createCollection(copy.target, options: definition)
                targetInfos.forget(copy.target.database)
            }
            return false
        }

        var replacesDocuments = copy.existing == .overwrite
        if let existing, copy.existing != .replace {
            if existing.kind == .view {
                throw TransferError("\(copy.target) is a view, so documents can’t be copied into it. Replace it, or choose another name.")
            }
            if existing.kind == .timeseries, replacesDocuments {
                throw TransferError(TransferTargets.timeseriesReplacementMessage(copy.target.collection, choices: "Append to it, or Replace it."))
            }
        }
        // The source opens first, so a query the server refuses drops nothing.
        var feed = try await DocumentFeed.open(copy.source.readSource, session: source, batchSize: max(copy.batchSize, 1))
        let writer: DocumentWriter
        do {
            if copy.existing == .replace, existing != nil {
                try await target.dropCollection(copy.target)
                targetInfos.forget(copy.target.database)
                existing = nil
            }
            if existing == nil {
                // Made even when empty, so an empty collection or result is copied too.
                let options = copy.copiesOptions ? sourceInfo?.options ?? [:] : [:]
                for option in try await CollectionMaking.create(copy.target, options: options, session: target) {
                    report.record(CollectionMaking.leftOutIssue(option, collection: copy.target))
                }
                targetInfos.forget(copy.target.database)
                // A collection just made has nothing to replace.
                replacesDocuments = false
            }
            // Existing data was valid under the source's rules when it was written, so the target's don't refuse it.
            writer = DocumentWriter(
                session: target, namespace: copy.target, mode: replacesDocuments ? .upsert : .insert, ordered: false,
                bypassesValidation: true, batchSize: copy.batchSize
            )
        } catch {
            await feed.close()
            throw error
        }

        let label = partOfSeveral ? namespace.description : nil
        let documentsBase = reporter.progress.documents
        var wasStopped = false
        // What was written counts, even when the copy fails part-way.
        func tally(_ report: inout TransferReport, _ part: inout TransferReport.Part) {
            writer.add(to: &report)
            part.documents = writer.written
            part.skipped = writer.skipped
            part.failed = writer.failed
        }
        do {
            while let batch = try await feed.next() {
                for document in batch {
                    let location = DocumentLocation.id(document["_id"], collection: label)
                    do {
                        try await writer.add(try EncodedDocument(document), id: document["_id"], location: location)
                    } catch let error as BSONEncodingError {
                        try await writer.fail(TransferIssue(location: location.description, message: TransferImporting.message(for: error)))
                    }
                }
                try await writer.flush()
                reporter.progress.documents = documentsBase + writer.processed
                reporter.report()
                if stop.isStopped, !feed.isFinished {
                    wasStopped = true
                    await feed.close()
                    break
                }
            }
            try await writer.flush()
        } catch {
            await feed.close()
            tally(&report, &part)
            throw error
        }
        tally(&report, &part)
        reporter.progress.documents = documentsBase + writer.processed

        if !wasStopped, copy.copiesIndexes, case .collection = copy.source {
            let indexes = try await source.indexes(of: namespace).map(\.document)
            for issue in try await CollectionMaking.createIndexes(indexes, on: copy.target, session: target) { report.record(issue) }
        }
        return wasStopped
    }

    /// Refuses a copy whose target is something the source reads: the source itself, or what it's a view on (views
    /// on views too). Sessions that may share a deployment are compared by names; any two also by the collection's
    /// UUID, which catches one server reached by two names (`localhost` and `127.0.0.1`). A UUID alone isn't enough,
    /// since a restore can keep a collection's UUID on another server, so the server process must match too.
    private mutating func checkNotReading(_ copyTarget: CollectionNamespace, from namespace: CollectionNamespace) async throws {
        var read = [namespace]
        var current = namespace
        while read.count <= 20, let info = try await sourceInfos.infoIfListed(current, session: source), info.kind == .view,
              case .string(let viewOn)? = info.options["viewOn"] {
            current = CollectionNamespace(database: namespace.database, collection: viewOn)
            if read.contains(current) { break }
            read.append(current)
        }
        func refusal(_ base: CollectionNamespace) -> TransferError {
            base == namespace
                ? TransferError("\(namespace) can’t be copied onto itself. Choose another name or database for the copy.")
                : TransferError("\(namespace) reads from \(base), so it can’t be copied into it. Choose another name or database for the copy.")
        }
        if source.mayShareDeployment(with: target), let base = read.first(where: { $0 == copyTarget }) { throw refusal(base) }
        guard let targetUUID = try await ExportRunner.uuid(of: copyTarget, session: target) else { return }
        var sameProcess: Bool?
        for base in read where try await ExportRunner.uuid(of: base, session: source) == targetUUID {
            if sameProcess == nil {
                let (sourceProcess, targetProcess) = (try await Self.processID(source), try await Self.processID(target))
                sameProcess = sourceProcess == nil || targetProcess == nil || sourceProcess == targetProcess
            }
            if sameProcess == true { throw refusal(base) }
        }
    }

    /// The server process a session reaches (`hello`'s `topologyVersion.processId`), or nil when the server doesn't
    /// say.
    private static func processID(_ session: any MongoSession) async throws -> BSONValue? {
        do {
            let reply = try await session.runCommand(["hello": .int32(1)], on: "admin")
            return reply["topologyVersion"]?.documentValue?["processId"]
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }

    // MARK: Several collections

    mutating func run(_ copy: CollectionsCopy) async throws -> TransferReport {
        if target.profile.isReadOnly { throw DatabaseError.readOnly }
        guard !copy.targetDatabase.isEmpty else { throw TransferError("Choose a database to paste into.") }
        let clock = ContinuousClock()
        let start = clock.now

        struct Item {
            var source: CollectionNamespace
            var target: CollectionNamespace
            var isView: Bool
        }
        var items: [Item] = []
        var seen = Set<CollectionNamespace>()
        for namespace in copy.sources where !SystemCollections.isSystem(namespace.collection) && seen.insert(namespace).inserted {
            guard let info = try await sourceInfos.info(namespace, session: source) else {
                report.record(TransferIssue(location: namespace.description, message: "This collection isn’t there any more, so it wasn’t copied."))
                continue
            }
            let name = copy.renames[namespace].flatMap { $0.isEmpty ? nil : $0 } ?? namespace.collection
            items.append(Item(source: namespace, target: CollectionNamespace(database: copy.targetDatabase, collection: name), isView: info.kind == .view))
        }
        // A collection pasted into its own database needs a name of its own, and one that no other collection being
        // pasted has: writing there would change, or with Replace drop, what's still to be read.
        if source.mayShareDeployment(with: target) {
            let ontoThemselves = items.filter { $0.source == $0.target }.map(\.source.collection)
            if !ontoThemselves.isEmpty {
                let names = TransferText.list(ontoThemselves.map { "“\($0)”" })
                throw TransferError("\(names) can’t be pasted into “\(copy.targetDatabase)” under the same name. Give \(ontoThemselves.count == 1 ? "it" : "them") a new name.")
            }
            let sources = Set(items.map(\.source))
            if let onto = items.first(where: { sources.contains($0.target) }) {
                throw TransferError("“\(onto.source.collection)” can’t be pasted as “\(onto.target.collection)”, which is being pasted too. Give it another name.")
            }
        }
        let targets = items.map(\.target)
        if let repeated = targets.first(where: { target in targets.filter { $0 == target }.count > 1 }) {
            throw TransferError("Two collections would be pasted as “\(repeated.collection)”. Give one of them another name.")
        }

        let ordered = items.filter { !$0.isView } + items.filter(\.isView)
        var expected: Int? = 0
        for item in ordered where !item.isView {
            guard let count = try await ReadSource.collection(item.source).expectedCount(session: source) else {
                expected = nil
                break
            }
            expected? += count
        }
        reporter.progress.expectedDocuments = expected
        reporter.progress.item = ordered.first?.source.description
        reporter.reportNow()

        for item in ordered {
            if stop.isStopped {
                report.wasStopped = true
                break
            }
            reporter.progress.item = item.source.description
            reporter.report()
            // A view on a collection pasted under another name follows it.
            var renamed: [ScalarName: String] = [:]
            for other in items where ScalarName.same(other.source.database, item.source.database) {
                renamed[ScalarName(other.source.collection)] = other.target.collection
            }
            let single = CollectionCopy(
                source: .collection(item.source), target: item.target, existing: copy.existing, copiesIndexes: copy.copiesIndexes,
                copiesOptions: copy.copiesOptions, batchSize: copy.batchSize
            )
            do {
                if try await perform(single, renamed: renamed, partOfSeveral: true) {
                    report.wasStopped = true
                    break
                }
            } catch let error as TransferError {
                report.record(TransferIssue(location: item.source.description, message: error.message))
            } catch let error as DatabaseError where error.serverCode != nil {
                report.record(TransferIssue(location: item.source.description, message: error.errorDescription ?? "The server refused it."))
            }
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.item = nil
        reporter.reportNow()
        return report
    }
}
