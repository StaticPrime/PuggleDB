import Foundation

extension RedisImportJob {
    /// Imports several files side by side, as many at once as `concurrency` allows, as `ParallelImport.run` runs them.
    /// `name` names each in the report ("keys.jsonl"). Nothing is emptied first, so no file waits for another, and
    /// files are written in no fixed order: when two hold the same key, either one's value may be the one kept.
    public static func run(_ jobs: [(name: String, job: RedisImportJob)], session: any RedisSession, concurrency: ImportConcurrency = .redis(),
                           stopsAtFirstError: Bool = false, stop: TransferStopSignal = TransferStopSignal(),
                           progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        let items = jobs.map { ParallelImport.Item(name: $0.name, bytes: ImportFileSize.of($0.job.file), target: "db\($0.job.database)") }
        let jobs = jobs.map(\.job)
        return try await ParallelImport.run(items, concurrency: concurrency, stopsAtFirstError: stopsAtFirstError, stop: stop, progress: progress) {
            index, _, stop, progress in
            try await jobs[index].run(session: session, stop: stop, progress: progress)
        }
    }
}
