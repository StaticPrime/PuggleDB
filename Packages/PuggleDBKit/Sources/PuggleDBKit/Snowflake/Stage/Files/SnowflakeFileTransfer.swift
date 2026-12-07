import CryptoKit
import Darwin
import Foundation

/// Runs what a PUT's or GET's reply says: the files go between this Mac and the stage's cloud storage, a few at a time,
/// and the statement's result is a row for each (UPLOADED, DOWNLOADED, SKIPPED or ERROR, with why). A problem with one
/// file is its row; one with the whole statement (a stage PuggleDB can't reach, no files chosen) is the statement's
/// error message; cancelling the run stops every transfer and leaves no part-written file behind.
struct SnowflakeFileTransfer: Sendable {
    let command: SnowflakeFileTransferCommand
    /// The PUT or GET as it was sent.
    let sql: String
    let http: SnowflakeHTTPClient
    /// How to ask the person for files when the app didn't hand any over.
    let files: SnowflakeBoundFileAccess?
    /// Sends a statement on the same session and gives its reply's data: the PUT or GET again for new credentials, or a
    /// PUT for one file's presigned URL.
    let rerun: @Sendable (String) async throws -> SnowflakeQueryData

    /// Moves the files and reports the result; a failure of the whole statement is a message.
    func run(emit: @escaping @Sendable (RelationalEvent) -> Void, message: @escaping @Sendable (RelationalMessage) -> Void) async throws {
        do {
            switch command.direction {
            case .upload: try await upload(emit: emit)
            case .download: try await download(emit: emit)
            }
        } catch let failure as SnowflakeFileTransferFailure {
            message(RelationalMessage(severity: .error, message: failure.message))
        } catch let error as SnowflakeError where ![.sessionExpired, .timeout, .cancelled].contains(error.reason) {
            message(error.serverMessage)
        }
    }

    /// The result: its columns, every row, and its end.
    private func report(_ columns: [String], _ rows: [RelationalRow], emit: @Sendable (RelationalEvent) -> Void) {
        emit(.columns(SnowflakeFileResults.columns(columns)))
        if !rows.isEmpty { emit(.rows(RelationalRowBatch(rows: rows))) }
        emit(.resultEnded(rowCount: rows.count, summary: rows.count == 1 ? "1 row" : "\(rows.count) rows"))
    }

    // MARK: The stage's storage

    /// The store a reply names. LOCAL_FS is refused: it would have PuggleDB read or write a folder the server names.
    func store(for command: SnowflakeFileTransferCommand, presign: (@Sendable (String) async throws -> String?)?) throws -> any SnowflakeFileStore {
        let tuning = SnowflakeFileTransferTuning.current
        switch command.stage.locationType {
        case "S3":
            return try SnowflakeS3FileStore(stage: command.stage, http: http, threshold: command.threshold, tuning: tuning)
        case "AZURE":
            return try SnowflakeAzureFileStore(stage: command.stage, http: http, threshold: command.threshold, tuning: tuning)
        case "GCS":
            return try SnowflakeGCSFileStore(stage: command.stage, downloadURLs: command.presignedURLs, http: http, tuning: tuning, presign: presign)
        case "LOCAL_FS":
            throw SnowflakeFileTransferFailure(
                "Snowflake answered that this stage keeps its files in a folder it names (LOCAL_FS). PuggleDB never lets a server choose where it reads or writes files, so nothing was moved.")
        default:
            throw SnowflakeFileTransferFailure(
                "Snowflake keeps this stage’s files in a kind of storage PuggleDB doesn’t know (\(command.stage.locationType.isEmpty ? "none named" : command.stage.locationType)), so nothing was moved.")
        }
    }

    /// The statement sent again, one at a time.
    private func serialRerun() -> @Sendable (String) async throws -> SnowflakeQueryData {
        let turns = SnowflakeTurns()
        let rerun = rerun
        return { statement in
            try await turns.acquire()
            defer { turns.release() }
            return try await rerun(statement)
        }
    }

    /// The store, and how it gets new credentials: the statement sent again.
    private func holder(presign: (@Sendable (String) async throws -> String?)?, again: @escaping @Sendable (String) async throws -> SnowflakeQueryData)
        throws -> SnowflakeFileStoreHolder {
        let first = try store(for: command, presign: presign)
        let sql = sql
        let transfer = self
        return SnowflakeFileStoreHolder(store: first) {
            guard let fresh = try await again(sql).fileTransfer else {
                throw SnowflakeFileTransferFailure("Snowflake didn’t send new credentials for this stage’s cloud storage.")
            }
            return try transfer.store(for: fresh, presign: presign)
        }
    }

    /// A file's failure as its row's message.
    static func sentence(_ error: any Error) -> String {
        switch error {
        case let failure as SnowflakeFileTransferFailure: failure.message
        case let error as SnowflakeError: error.serverMessage.message
        case SnowflakeFileStoreError.credentialsExpired:
            "The credentials Snowflake gave for this stage’s cloud storage ran out, and new ones ran out too."
        default: error.localizedDescription
        }
    }

    // MARK: PUT

    /// How PUT takes files' compression: found for each file, or what SOURCE_COMPRESSION says.
    private enum CompressionRule {
        case detect
        case given(SnowflakeFileCompression)
    }

    private func upload(emit: @escaping @Sendable (RelationalEvent) -> Void) async throws {
        let job = SnowflakeFileTransferJob.current
        let rule: CompressionRule
        switch command.sourceCompression {
        case "auto_detect", "": rule = .detect
        default:
            guard let compression = SnowflakeFileCompression.named(command.sourceCompression) else {
                throw SnowflakeFileTransferFailure("PuggleDB doesn’t know the source compression “\(command.sourceCompression.uppercased())”.")
            }
            guard compression.isSupported else {
                throw SnowflakeFileTransferFailure("Snowflake can’t load files compressed with \(compression.name), so PUT doesn’t upload them.")
            }
            rule = .given(compression)
        }
        let again = serialRerun()
        let sql = sql
        let presign: @Sendable (String) async throws -> String? = { name in
            guard let statement = SnowflakeFileStatements.replacingLocalPath(in: sql, with: name) else { return nil }
            return try await again(statement).fileTransfer?.stage.presignedURL
        }
        let holder = try holder(presign: presign, again: again)
        let sources: [URL]
        if let job, !job.uploads.isEmpty {
            sources = job.uploads
        } else {
            guard let files else {
                throw SnowflakeFileTransferFailure("PUT uploads files the person using PuggleDB chooses, and there’s nobody to ask here.")
            }
            var chosen: [URL] = []
            for location in command.sourceLocations {
                chosen += try await files.access.filesToUpload(SnowflakeFileStatements.expandingTilde(location), for: files.context)
            }
            sources = chosen
        }
        guard !sources.isEmpty else { throw SnowflakeFileTransferFailure("PUT found no files to upload.") }
        let progress = job?.progress
        let threshold = command.threshold ?? SnowflakeFileTransferTuning.current.multipartThreshold
        let parallel = min(16, max(1, command.parallel))
        // Small files go a few at a time; big ones one after another, each in parts a few at a time.
        let sizes = sources.map { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? 0 }
        let small = sources.indices.filter { sizes[$0] < threshold }
        let big = sources.indices.filter { sizes[$0] >= threshold }
        var rows = [RelationalRow?](repeating: nil, count: sources.count)
        let smallRows = try await SnowflakeFileParts.run(count: small.count, atOnce: parallel) { position in
            try await uploadOne(sources[small[position]], rule: rule, holder: holder, parallel: parallel, progress: progress)
        }
        for (position, row) in smallRows.enumerated() { rows[small[position]] = row }
        for index in big {
            rows[index] = try await uploadOne(sources[index], rule: rule, holder: holder, parallel: parallel, progress: progress)
        }
        report(SnowflakeFileResults.uploadColumns, rows.compactMap { $0 }, emit: emit)
    }

    /// One file's upload, as its row.
    private func uploadOne(_ source: URL, rule: CompressionRule, holder: SnowflakeFileStoreHolder, parallel: Int,
                           progress: (@Sendable (SnowflakeFileTransferProgress) -> Void)?) async throws -> RelationalRow {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }
        let name = source.lastPathComponent
        let key = source.path
        var sourceSize: Int64 = 0
        var sourceCompression = SnowflakeFileCompression.none
        var targetCompression = SnowflakeFileCompression.none
        var target = name
        func row(_ status: String, targetSize: Int64 = 0, _ message: String = "") -> RelationalRow {
            progress?(SnowflakeFileTransferProgress(file: key, phase: .finished, bytesDone: targetSize, bytesTotal: targetSize, status: status,
                                                    message: message))
            return [name, target, String(sourceSize), String(targetSize), sourceCompression.name, targetCompression.name, status, message]
        }
        do {
            let values = try source.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values.isDirectory == true { return row(SnowflakeFileResults.error, "“\(name)” is a folder; PUT uploads files.") }
            sourceSize = Int64(values.fileSize ?? 0)
            let head = try SnowflakeFileReader.head(of: source, count: 16)
            let found: SnowflakeFileCompression? = switch rule {
            case .detect: SnowflakeFileCompression.detect(fileName: name, head: head)
            case .given(let compression): compression == .none ? nil : compression
            }
            let gzip: Bool
            if let found {
                guard found.isSupported else {
                    sourceCompression = found
                    targetCompression = found
                    return row(SnowflakeFileResults.error, "“\(name)” is compressed with \(found.name), which Snowflake can’t load. Decompress it first.")
                }
                sourceCompression = found
                targetCompression = found
                gzip = false
            } else {
                gzip = command.autoCompress
                targetCompression = gzip ? .gzip : .none
                target = gzip ? name + SnowflakeFileCompression.gzip.fileExtension : name
            }
            progress?(SnowflakeFileTransferProgress(file: key, phase: .preparing, bytesTotal: sourceSize))
            let prepared = try SnowflakePreparedUpload.prepare(source, gzip: gzip, material: command.uploadEncryption, in: FileManager.default.temporaryDirectory) {
                progress?(SnowflakeFileTransferProgress(file: key, phase: .preparing, bytesDone: $0, bytesTotal: sourceSize))
            }
            defer { if prepared.isTemporary { try? FileManager.default.removeItem(at: prepared.url) } }
            var (store, generation) = await holder.current()
            var renewals = 0
            while true {
                do {
                    if !command.overwrite, store.canLookUp, let existing = try await store.info(of: target) {
                        return row(SnowflakeFileResults.skipped, Self.skippedMessage(target, same: existing.digest.map { $0 == prepared.digest }))
                    }
                    progress?(SnowflakeFileTransferProgress(file: key, phase: .sending, bytesTotal: prepared.size))
                    let total = prepared.size
                    let outcome = try await store.upload(target, prepared, overwrite: command.overwrite, parallel: parallel) { sent in
                        progress?(SnowflakeFileTransferProgress(file: key, phase: .sending, bytesDone: sent, bytesTotal: total))
                    }
                    switch outcome {
                    case .uploaded: return row(SnowflakeFileResults.uploaded, targetSize: prepared.size)
                    case .alreadyThere: return row(SnowflakeFileResults.skipped, Self.skippedMessage(target, same: nil))
                    }
                } catch SnowflakeFileStoreError.credentialsExpired where renewals < 2 {
                    renewals += 1
                    (store, generation) = try await holder.renewed(after: generation)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as SnowflakeError where error.reason == .sessionExpired {
            throw error
        } catch {
            return row(SnowflakeFileResults.error, Self.sentence(error))
        }
    }

    /// Why a file wasn't uploaded: the stage has one by its name, the same or not (`same` nil when that isn't known).
    static func skippedMessage(_ target: String, same: Bool?) -> String {
        if same == true { return "Skipped: the stage already has “\(target)”, with the same contents." }
        return "Skipped: the stage already has a file named “\(target)”. PUT with OVERWRITE = TRUE replaces it."
    }

    // MARK: GET

    private func download(emit: @escaping @Sendable (RelationalEvent) -> Void) async throws {
        let job = SnowflakeFileTransferJob.current
        let holder = try holder(presign: nil, again: serialRerun())
        guard !command.sourceLocations.isEmpty else {
            report(SnowflakeFileResults.downloadColumns, [], emit: emit)
            return
        }
        let folder: URL
        if let chosen = job?.downloadFolder {
            folder = chosen
        } else {
            guard let files else {
                throw SnowflakeFileTransferFailure("GET downloads into a folder the person using PuggleDB chooses, and there’s nobody to ask here.")
            }
            folder = try await files.access.folderToDownload(SnowflakeFileStatements.expandingTilde(command.localLocation ?? ""), for: files.context)
        }
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        // Each file's name below the folder, made safe; two files saved as one name keep the first.
        var names: [String?] = []
        var problems: [String?] = []
        var taken = Set<String>()
        for source in command.sourceLocations {
            let relative = SnowflakeDownloadNames.relativePath(source, below: job?.keepsFoldersBelow)
            guard let parts = SnowflakeDownloadNames.components(relative) else {
                names.append(relative)
                problems.append("Not downloaded: “\(relative)” isn’t a name PuggleDB saves files by.")
                continue
            }
            let joined = parts.joined(separator: "/")
            if taken.insert(joined.lowercased()).inserted {
                names.append(joined)
                problems.append(nil)
            } else {
                names.append(joined)
                problems.append("Not downloaded: another file of this GET is saved as “\(joined)”.")
            }
        }
        let progress = job?.progress
        let parallel = min(16, max(1, command.parallel))
        let saved = names
        let refused = problems
        let rows = try await SnowflakeFileParts.run(count: command.sourceLocations.count, atOnce: parallel) { index in
            let name = saved[index] ?? command.sourceLocations[index]
            if let problem = refused[index] {
                progress?(SnowflakeFileTransferProgress(file: name, phase: .finished, status: SnowflakeFileResults.error, message: problem))
                return [name, "0", SnowflakeFileResults.error, problem] as RelationalRow
            }
            return try await downloadOne(index: index, name: name, into: folder, holder: holder, progress: progress)
        }
        report(SnowflakeFileResults.downloadColumns, rows, emit: emit)
    }

    /// One file's download, as its row.
    private func downloadOne(index: Int, name: String, into folder: URL, holder: SnowflakeFileStoreHolder,
                             progress: (@Sendable (SnowflakeFileTransferProgress) -> Void)?) async throws -> RelationalRow {
        let source = command.sourceLocations[index]
        func row(_ status: String, size: Int64 = 0, _ message: String = "") -> RelationalRow {
            progress?(SnowflakeFileTransferProgress(file: name, phase: .finished, bytesDone: size, bytesTotal: size, status: status, message: message))
            return [name, String(size), status, message]
        }
        do {
            let destination = try SnowflakeDownloadNames.destination(name, in: folder)
            var (store, generation) = await holder.current()
            var renewals = 0
            while true {
                let writer = try SnowflakeDownloadWriter(destination: destination, shownAs: name, material: command.downloadEncryption(at: index))
                do {
                    progress?(SnowflakeFileTransferProgress(file: name, phase: .receiving))
                    var received: Int64 = 0
                    var total: Int64?
                    try await store.download(source, index: index, begin: { stored in
                        total = stored.size
                        try writer.begin(stored)
                    }, receive: { data in
                        try writer.receive(data)
                        received += Int64(data.count)
                        progress?(SnowflakeFileTransferProgress(file: name, phase: .receiving, bytesDone: received, bytesTotal: total))
                    })
                    return row(SnowflakeFileResults.downloaded, size: try writer.finish())
                } catch SnowflakeFileStoreError.credentialsExpired where renewals < 2 {
                    writer.discard()
                    renewals += 1
                    (store, generation) = try await holder.renewed(after: generation)
                } catch {
                    writer.discard()
                    throw error
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as SnowflakeError where error.reason == .sessionExpired {
            throw error
        } catch {
            return row(SnowflakeFileResults.error, Self.sentence(error))
        }
    }
}

/// The stage's store, and new credentials for it once for every file that found the old ones ran out.
actor SnowflakeFileStoreHolder {
    private var store: any SnowflakeFileStore
    private var generation = 0
    private var renewing: Task<any SnowflakeFileStore, any Error>?
    private let renew: @Sendable () async throws -> any SnowflakeFileStore

    init(store: any SnowflakeFileStore, renew: @escaping @Sendable () async throws -> any SnowflakeFileStore) {
        self.store = store
        self.renew = renew
    }

    func current() -> (any SnowflakeFileStore, Int) {
        (store, generation)
    }

    /// A store with new credentials: made once for all that found the store of `stale` ran out.
    func renewed(after stale: Int) async throws -> (any SnowflakeFileStore, Int) {
        if generation > stale { return (store, generation) }
        if let renewing {
            _ = try await renewing.value
            return (store, generation)
        }
        let renew = renew
        let task = Task { () -> any SnowflakeFileStore in
            let fresh = try await renew()
            self.install(fresh)
            return fresh
        }
        renewing = task
        defer { renewing = nil }
        _ = try await task.value
        return (store, generation)
    }

    private func install(_ fresh: any SnowflakeFileStore) {
        store = fresh
        generation += 1
    }
}

/// Where downloaded files go: always inside the folder the person chose, by names made safe.
enum SnowflakeDownloadNames {
    /// The name a stage's file is saved by: below `place` (the stage's folder the files come from) with the folders
    /// it's in below that, or its name alone.
    static func relativePath(_ source: String, below place: SnowflakeStageLocation?) -> String {
        let name = source.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? source
        guard let place else { return name }
        let path = SnowflakeStageFiles.path(ofListed: source, in: place.stage, url: nil)
        let base = place.isFolder ? place.path : (place.parent?.path ?? "")
        if base.isEmpty { return path }
        if path.hasPrefix(base) { return String(path.dropFirst(base.count)) }
        if let range = source.range(of: "/" + base) { return String(source[range.upperBound...]) }
        return name
    }

    /// A name's parts, or nil when it can't be saved safely: an empty name, `..`, a NUL, or a part too long.
    static func components(_ relative: String) -> [String]? {
        guard !relative.contains("\0") else { return nil }
        let parts = relative.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        guard !parts.isEmpty, !parts.contains(".."), parts.allSatisfy({ $0.utf8.count <= 255 }) else { return nil }
        return parts
    }

    /// The file's place in `folder`, with the folders on the way made. A folder on the way that's a link (or a file) is
    /// refused, so nothing is written outside the chosen folder.
    static func destination(_ relative: String, in folder: URL) throws -> URL {
        guard let parts = components(relative) else {
            throw SnowflakeFileTransferFailure("“\(relative)” isn’t a name PuggleDB saves files by.")
        }
        var directory = folder.standardizedFileURL
        for part in parts.dropLast() {
            directory = directory.appendingPathComponent(part, isDirectory: true)
            var status = stat()
            if lstat(directory.path, &status) == 0 {
                guard status.st_mode & S_IFMT == S_IFDIR else {
                    throw SnowflakeFileTransferFailure("“\(relative)” would go in “\(part)”, which isn’t a folder in the chosen folder.")
                }
            } else if mkdir(directory.path, 0o755) != 0, errno != EEXIST {
                throw SnowflakeFileTransferFailure("PuggleDB couldn’t make the folder “\(part)” for “\(relative)”.")
            }
        }
        let file = directory.appendingPathComponent(parts[parts.count - 1], isDirectory: false)
        let root = folder.standardizedFileURL.path
        guard file.standardizedFileURL.path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
            throw SnowflakeFileTransferFailure("“\(relative)” would be saved outside the chosen folder, so it wasn’t.")
        }
        return file
    }
}

/// Writes one downloaded file: to a hidden part file beside it, decrypted on the way when it's encrypted, its digest
/// checked, then put in place under its name (replacing a file of that name, as GET does).
final class SnowflakeDownloadWriter {
    private let destination: URL
    private let shownAs: String
    private let part: URL
    private let handle: FileHandle
    private let material: SnowflakeFileEncryptionMaterial?
    private var cipher: SnowflakeFileCipher?
    private var digest = SHA256()
    private var expected: String?
    private var written: Int64 = 0
    private var isDone = false

    init(destination: URL, shownAs: String, material: SnowflakeFileEncryptionMaterial?) throws {
        self.destination = destination
        self.shownAs = shownAs
        self.material = material
        part = destination.deletingLastPathComponent().appendingPathComponent(".puggledb-" + UUID().uuidString.lowercased().prefix(12) + ".part")
        let descriptor = open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard descriptor >= 0 else {
            throw SnowflakeFileTransferFailure("PuggleDB couldn’t write “\(shownAs)” in the chosen folder.")
        }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// What's stored with the file: its digest, and its key when it's encrypted.
    func begin(_ stored: SnowflakeStoredFile) throws {
        expected = stored.digest
        if let encryption = stored.encryption {
            guard let material else {
                throw SnowflakeFileTransferFailure("“\(shownAs)” is encrypted, and Snowflake didn’t send the key to decrypt it.")
            }
            let (key, iv) = try SnowflakeFileEncryption.fileKey(encryption, material: material)
            cipher = try SnowflakeFileCipher(encrypting: false, key: key, iv: iv)
        }
    }

    func receive(_ data: Data) throws {
        try write(try cipher?.update(data) ?? data)
    }

    private func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        digest.update(data: data)
        written += Int64(data.count)
        try handle.write(contentsOf: data)
    }

    /// Ends the file: checks its digest and puts it in place. Returns its size.
    func finish() throws -> Int64 {
        if let cipher { try write(try cipher.finish()) }
        try handle.close()
        if let expected, !expected.isEmpty, Data(digest.finalize()).base64EncodedString() != expected {
            throw SnowflakeFileTransferFailure("“\(shownAs)” didn’t arrive as the stage has it: its digest doesn’t match, so it wasn’t saved.")
        }
        guard rename(part.path, destination.path) == 0 else {
            let reason = String(cString: strerror(errno))
            throw SnowflakeFileTransferFailure("PuggleDB couldn’t save “\(shownAs)”: \(reason).")
        }
        isDone = true
        return written
    }

    /// Lets go of a file that won't be finished.
    func discard() {
        guard !isDone else { return }
        try? handle.close()
        unlink(part.path)
        isDone = true
    }

    deinit {
        if !isDone { unlink(part.path) }
    }
}
