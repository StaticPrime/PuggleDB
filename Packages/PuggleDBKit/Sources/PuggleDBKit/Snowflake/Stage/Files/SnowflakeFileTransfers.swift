import Foundation

/// One file for Upload Files…: the file (readable) and the stage's folder it goes in.
public struct SnowflakeFileUpload: Sendable, Hashable {
    public var file: URL
    public var folder: SnowflakeStageLocation

    public init(file: URL, folder: SnowflakeStageLocation) {
        self.file = file
        self.folder = folder
    }
}

/// What Upload Files… or Download… did: a row for each file, as PUT's and GET's results have them, and the errors of
/// statements that failed as a whole.
public struct SnowflakeFileTransferReport: Sendable, Hashable {
    /// `SnowflakeFileResults.uploadColumns` or `downloadColumns`.
    public var columns: [String]
    public var rows: [RelationalRow]
    /// Each failed statement's error, in order.
    public var errors: [String]
    /// They were stopped before the end: the files done have their rows, and the files left say they weren't moved
    /// (a download's files not reached yet aren't known, so they have none).
    public var wasStopped: Bool

    public init(columns: [String], rows: [RelationalRow] = [], errors: [String] = [], wasStopped: Bool = false) {
        self.columns = columns
        self.rows = rows
        self.errors = errors
        self.wasStopped = wasStopped
    }

    /// How many files have `status` (UPLOADED, DOWNLOADED, SKIPPED, ERROR).
    public func count(of status: String) -> Int {
        guard let column = columns.firstIndex(of: "status") else { return 0 }
        return rows.filter { column < $0.count && $0[column] == status }.count
    }
}

/// Upload Files… and Download…: PUT and GET run on a connection, with the files and folder the person chose handed to
/// the client (`SnowflakeFileTransferJob`), each file's progress reported, and every row gathered. Cancelling the task
/// stops them; what was done before is still reported.
public enum SnowflakeFileTransfers {
    /// The message of a file the uploads didn't get to because they were stopped.
    public static let notUploadedStopped = "Not uploaded: the uploads were stopped."
    /// The message of a file the uploads didn't get to because a PUT before it failed.
    public static let notUploadedAfterError = "Not uploaded: PuggleDB stopped at the error before it."
    /// The message of a file being moved when the transfers were stopped.
    public static let stoppedPartWay = "Stopped before it finished."

    /// Uploads files, one PUT for each, in order. A PUT that fails as a whole (the stage is gone, the role may not
    /// write to it, the connection was lost) ends the uploads: the files after it get rows saying they weren't
    /// uploaded, as they do when the uploads are stopped.
    public static func upload(_ uploads: [SnowflakeFileUpload], options: SnowflakeFileUploadOptions = SnowflakeFileUploadOptions(),
                              on connection: any RelationalConnection,
                              progress: @escaping @Sendable (SnowflakeFileTransferProgress) -> Void) async -> SnowflakeFileTransferReport {
        var report = SnowflakeFileTransferReport(columns: SnowflakeFileResults.uploadColumns)
        /// Why the files left aren't uploaded, once something ended the uploads.
        var rest: String?
        for upload in uploads {
            if rest == nil, Task.isCancelled {
                report.wasStopped = true
                rest = notUploadedStopped
            }
            if let rest {
                report.rows.append(notUploaded(upload, rest, progress: progress))
                continue
            }
            let sql = SnowflakeFileStatements.put(upload.file, into: upload.folder, options: options)
            let job = SnowflakeFileTransferJob(uploads: [upload.file], progress: progress)
            do {
                let outcome = try await SnowflakeFileTransferJob.$current.withValue(job) {
                    try await gather(connection.run(sql, parameters: [], options: RelationalExecuteOptions()))
                }
                report.rows += outcome.rows
                if let error = outcome.error {
                    report.errors.append(error)
                    if outcome.rows.isEmpty { report.rows.append(notUploaded(upload, error, progress: progress)) }
                    rest = notUploadedAfterError
                } else if Task.isCancelled {
                    // A stopped run's results end early, without an error.
                    report.wasStopped = true
                    if outcome.rows.isEmpty { report.rows.append(notUploaded(upload, stoppedPartWay, progress: progress)) }
                    rest = notUploadedStopped
                }
            } catch {
                if error is CancellationError || Task.isCancelled {
                    report.wasStopped = true
                    report.rows.append(notUploaded(upload, stoppedPartWay, progress: progress))
                    rest = notUploadedStopped
                } else {
                    let message = SnowflakeFileTransfer.sentence(error)
                    report.errors.append(message)
                    report.rows.append(notUploaded(upload, message, progress: progress))
                    rest = notUploadedAfterError
                }
            }
        }
        return report
    }

    /// A row (and the progress) of a file that wasn't uploaded, saying why.
    private static func notUploaded(_ upload: SnowflakeFileUpload, _ message: String,
                                    progress: @Sendable (SnowflakeFileTransferProgress) -> Void) -> RelationalRow {
        progress(SnowflakeFileTransferProgress(file: upload.file.path, phase: .finished, status: SnowflakeFileResults.error, message: message))
        return [upload.file.lastPathComponent, "", "0", "0", "", "", SnowflakeFileResults.error, message]
    }

    /// Downloads the files and folders chosen in a stage's folder (or, with none chosen, everything in it) into a
    /// folder on this Mac, keeping the folders they're in below the stage's folder. A GET that fails as a whole is an
    /// error, and the others go on; once stopped, the files the GET under way had finished keep their rows.
    public static func download(files: [SnowflakeStageFile], folders: [String], from location: SnowflakeStageLocation, into destination: URL,
                                parallel: Int = 10, on connection: any RelationalConnection,
                                progress: @escaping @Sendable (SnowflakeFileTransferProgress) -> Void) async -> SnowflakeFileTransferReport {
        var report = SnowflakeFileTransferReport(columns: SnowflakeFileResults.downloadColumns)
        // The files of the GET under way: each one's last progress, in the order they started.
        let seen = LockedValue<[SnowflakeFileTransferProgress]>([])
        let job = SnowflakeFileTransferJob(downloadFolder: destination, keepsFoldersBelow: location) { event in
            seen.withLock { events in
                if let index = events.firstIndex(where: { $0.file == event.file }) { events[index] = event } else { events.append(event) }
            }
            progress(event)
        }
        for sql in SnowflakeFileStatements.gets(files: files, folders: folders, in: location, into: destination, parallel: parallel) {
            if Task.isCancelled {
                report.wasStopped = true
                break
            }
            seen.withLock { $0 = [] }
            var failure: String?
            var rows: [RelationalRow] = []
            do {
                let outcome = try await SnowflakeFileTransferJob.$current.withValue(job) {
                    try await gather(connection.run(sql, parameters: [], options: RelationalExecuteOptions()))
                }
                rows = outcome.rows
                failure = outcome.error
            } catch {
                if !Task.isCancelled {
                    failure = error is CancellationError ? "The download was cancelled." : SnowflakeFileTransfer.sentence(error)
                }
            }
            if rows.isEmpty, failure == nil, Task.isCancelled {
                // Stopped part-way: the GET's result never came, so its files' rows are made from their progress.
                report.wasStopped = true
                report.rows += seen.value.map { event in
                    guard event.phase == .finished, let status = event.status else {
                        progress(SnowflakeFileTransferProgress(file: event.file, phase: .finished, status: SnowflakeFileResults.error, message: stoppedPartWay))
                        return [event.file, "0", SnowflakeFileResults.error, stoppedPartWay]
                    }
                    return [event.file, String(event.bytesDone), status, event.message ?? ""]
                }
                break
            }
            report.rows += rows
            if let failure { report.errors.append(failure) }
        }
        return report
    }

    /// A run's rows, and its first error.
    static func gather(_ events: AsyncThrowingStream<RelationalEvent, any Error>) async throws -> (rows: [RelationalRow], error: String?) {
        var rows: [RelationalRow] = []
        var error: String?
        for try await event in events {
            switch event {
            case .rows(let batch):
                rows += batch.rows
            case .message(let message) where message.severity == .error:
                if error == nil { error = message.message }
            default:
                break
            }
        }
        return (rows, error)
    }
}
