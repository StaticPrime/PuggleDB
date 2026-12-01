import Foundation

extension PGImportJob {
    /// It empties or makes its table first (Truncate First, a new table).
    public var preparesTarget: Bool { createsTable || truncatesFirst }

    /// The same import into a table another file of the import has already made or emptied: it only adds to it. The
    /// mapping stays, so a new table's columns are filled as this file's would have been.
    public func addingToPreparedTarget() -> PGImportJob {
        var job = self
        job.createsTable = false
        job.createColumns = []
        job.truncatesFirst = false
        return job
    }

    /// Imports several files side by side, as many at once as `concurrency` allows, as `ParallelImport.run` runs them;
    /// each opens a connection of its own. `name` names each in the report ("orders.csv"). Files going into the same
    /// table share it: when it's made or emptied first, the first of them does that, and the others only add to it
    /// once it has.
    public static func run(_ jobs: [(name: String, job: PGImportJob)], session: any PostgresSession, concurrency: ImportConcurrency = .relational(),
                           stopsAtFirstError: Bool = false, stop: TransferStopSignal = TransferStopSignal(),
                           progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(jobs, session: session, concurrency: concurrency, stopsAtFirstError: stopsAtFirstError, stop: stop, progress: progress, services: .standard)
    }

    static func run(_ jobs: [(name: String, job: PGImportJob)], session: any PostgresSession, concurrency: ImportConcurrency, stopsAtFirstError: Bool,
                    stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void, services: PGTransferServices,
                    chunkSize: Int = ChunkSize.standard) async throws -> TransferReport {
        let items = jobs.map {
            ParallelImport.Item(name: $0.name, bytes: ImportFileSize.of($0.job.file), target: $0.job.target.importTargetName, preparesTarget: $0.job.preparesTarget)
        }
        let jobs = jobs.map(\.job)
        return try await ParallelImport.run(items, concurrency: concurrency, stopsAtFirstError: stopsAtFirstError, stop: stop, progress: progress) {
            index, isFirst, stop, progress in
            let job = isFirst ? jobs[index] : jobs[index].addingToPreparedTarget()
            return try await job.run(session: session, stop: stop, progress: progress, services: services, chunkSize: chunkSize)
        }
    }
}

extension PGRelationRef {
    /// "pugshop.public.orders": the table an import goes into, as a report names it.
    var importTargetName: String { database + "." + schema + "." + name }
}
