import Foundation

/// Reads a schema analysis's sample through a cursor and describes it a batch at a time, as the transfer jobs read:
/// progress at most five times a second, and a stop between two batches, keeping what was read.
struct SchemaSampling {
    let namespace: CollectionNamespace
    let options: SchemaAnalysisOptions
    let batchSize: Int

    init(namespace: CollectionNamespace, options: SchemaAnalysisOptions, batchSize: Int) {
        self.namespace = namespace
        self.options = options
        self.batchSize = max(batchSize, 1)
    }

    /// How many documents the sample asks for: nil for all of them.
    var limit: Int? {
        switch options.sample {
        case .random(let count), .first(let count), .last(let count): max(count, 0)
        case .all: nil
        }
    }

    /// The command that reads the sample: `$sample` after a `$match` for the filter, a find sorted by `$natural` with a
    /// limit, or a find of everything the filter matches. None of them has a `maxTimeMS`: like an export, an analysis
    /// of a whole collection takes as long as it takes.
    var command: BSONDocument {
        switch options.sample {
        case .random(let count):
            let match: [BSONDocument] = options.filter.isEmpty ? [] : [["$match": .document(options.filter)]]
            let stages = match + [["$sample": .document(["size": .integer(max(count, 0))])]]
            return TransferCommands.aggregate(namespace.collection, pipeline: stages, options: AggregateOptions(), batchSize: batchSize)
        case .first(let count):
            return TransferCommands.find(namespace.collection, spec: QuerySpec(filter: options.filter, sort: ["$natural": .int32(1)], limit: count),
                                         batchSize: batchSize)
        case .last(let count):
            return TransferCommands.find(namespace.collection, spec: QuerySpec(filter: options.filter, sort: ["$natural": .int32(-1)], limit: count),
                                         batchSize: batchSize)
        case .all:
            return TransferCommands.find(namespace.collection, spec: QuerySpec(filter: options.filter), batchSize: batchSize)
        }
    }

    func run(session: any MongoSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> SchemaAnalysis {
        let clock = ContinuousClock()
        let start = clock.now
        var reporter = ProgressReporter(TransferProgress(item: namespace.description), send: progress)
        var describer = SchemaDescriber(omitsArrayElements: options.omitsArrayElements)
        // A sample of none reads nothing; a find's limit of 0 would read everything.
        if limit == 0 {
            reporter.progress.expectedDocuments = 0
            reporter.reportNow()
            return analysis(describer, wasStopped: false, duration: start.duration(to: clock.now))
        }
        reporter.progress.expectedDocuments = try await ReadSource.query(namespace, QuerySpec(filter: options.filter, limit: limit)).expectedCount(session: session)
        reporter.reportNow()

        let cursor = try await session.openCursor(command, on: namespace.database)
        var wasStopped = false
        do {
            var batch = cursor.firstBatch
            while true {
                for document in batch { describer.add(document) }
                reporter.progress.documents = describer.documentCount
                reporter.report()
                if cursor.isExhausted { break }
                if stop.isStopped {
                    wasStopped = true
                    await cursor.close()
                    break
                }
                batch = try await cursor.nextBatch(size: batchSize)
            }
        } catch {
            await cursor.close()
            throw error
        }
        reporter.reportNow()
        return analysis(describer, wasStopped: wasStopped, duration: start.duration(to: clock.now))
    }

    private func analysis(_ describer: SchemaDescriber, wasStopped: Bool, duration: Duration) -> SchemaAnalysis {
        SchemaAnalysis(namespace: namespace, options: options, documentCount: describer.documentCount, duration: duration, fields: describer.fields(),
                       wasStopped: wasStopped)
    }
}
