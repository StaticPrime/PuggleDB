import AppKit
import os
import PuggleDBKit
import SwiftUI

nonisolated extension OperationUnit {
    /// A stage's files, as Upload Files… and Download… count them.
    static let stageFiles = OperationUnit(singular: "file", plural: "files")
}

/// Upload Files… and Download… (Snowflake windows): the sheet that moves files between this Mac and a stage with PUT and
/// GET. Uploads show the files chosen (a folder's files, in folders of its name), PUT's options and the statements
/// first; downloads start once the folder is chosen. Both run in Operations, so closing the sheet leaves them running,
/// show each file as it goes, stop with Stop (what was moved stays), and end with each file's result as PUT and GET
/// report it.
@MainActor
enum SnowflakeFileTransferSheet {
    #if DEBUG
    /// The sheet shown last, for the self-test.
    static weak var shown: SnowflakeFileTransferState?
    #endif

    /// The most files one Upload Files… takes.
    static let fileLimit = 10_000

    /// Upload Files…: `files` (folders among them) into `target.folder`, with PUT's options to set first.
    @discardableResult
    static func showUpload(_ files: [URL], to target: SnowflakeStageFileTarget, over window: NSWindow?) -> SnowflakeFileTransferState? {
        guard let app = target.connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = SnowflakeFileTransferState(uploading: files, to: target, app: app, closer: closer)
        RelationalTransferSheet.present("Upload Files", size: NSSize(width: 680, height: 560), over: window, closer: closer,
                                        content: SnowflakeFileTransferView(state: state))
        #if DEBUG
        shown = state
        #endif
        return state
    }

    /// Download…: what `target` chose into `folder`, started at once.
    @discardableResult
    static func showDownload(_ target: SnowflakeStageFileTarget, into folder: URL, over window: NSWindow?) -> SnowflakeFileTransferState? {
        guard let app = target.connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = SnowflakeFileTransferState(downloading: target, into: folder, app: app, closer: closer)
        RelationalTransferSheet.present("Download", size: NSSize(width: 680, height: 520), over: window, closer: closer,
                                        content: SnowflakeFileTransferView(state: state))
        #if DEBUG
        shown = state
        #endif
        state.run()
        return state
    }

    /// What a download takes, in words: "everything in @RAW/2024/", "“a.csv” from @RAW/", "2 files and a folder from
    /// @~/".
    static func downloadDescription(_ target: SnowflakeStageFileTarget) -> String {
        let place = target.folder.displayName
        if target.isWholeFolder { return "everything in \(place)" }
        if target.files.count == 1, target.folders.isEmpty { return "“\(target.files[0].name)” from \(place)" }
        if target.folders.count == 1, target.files.isEmpty {
            return "the folder “\(SnowflakeStageLocation(target.folder.stage, path: target.folders[0]).name)” from \(place)"
        }
        var parts: [String] = []
        if !target.files.isEmpty { parts.append(SnowflakeStageText.count(target.files.count, "file", "files")) }
        if !target.folders.isEmpty { parts.append(SnowflakeStageText.count(target.folders.count, "folder", "folders")) }
        return parts.joined(separator: " and ") + " from \(place)"
    }
}

/// One file in the sheet: an upload's, or a download's as it's saved, with how far it has got.
nonisolated struct SnowflakeFileTransferItem: Sendable, Hashable, Identifiable {
    let id: Int
    /// The progress's name for it: an upload's path on this Mac, a download's name below the chosen folder.
    let key: String
    /// As the sheet lists it: an upload's name (below the folder chosen with it), a download's saved name.
    var name: String
    /// Nil while it waits.
    var phase: SnowflakeFileTransferProgress.Phase?
    var bytesDone: Int64 = 0
    var bytesTotal: Int64?
    /// Once done: UPLOADED, DOWNLOADED, SKIPPED or ERROR, and why.
    var status: String?
    var message: String?
    /// Once done, from the result: where an upload went ("→ a.csv.gz, 1.2 KB, gzip"), a download's size.
    var detail: String?

    /// Waiting, compressing, sending or receiving, or how it ended.
    var stateText: String {
        switch phase {
        case nil: "Waiting"
        case .preparing?: "Preparing"
        case .sending?: "Sending"
        case .receiving?: "Receiving"
        case .finished?: status.map(SnowflakeFileTransferBoard.statusText) ?? "Done"
        }
    }

    /// How much of its current step is done, when that's known.
    var fraction: Double? {
        guard phase != nil, phase != .finished, let bytesTotal, bytesTotal > 0 else { return nil }
        return min(Double(bytesDone) / Double(bytesTotal), 1)
    }

    var isProblem: Bool { status == SnowflakeFileResults.error }
}

/// Each file's progress, gathered as the client reports it (from any task), for the sheet to show and Operations to
/// count: a part for each file.
nonisolated final class SnowflakeFileTransferBoard: Sendable {
    private struct State {
        var items: [SnowflakeFileTransferItem]
        var positions: [String: Int]
    }

    private let state: OSAllocatedUnfairLock<State>
    /// The files are known from the start (uploads), so Operations counts toward them.
    private let knowsAll: Bool

    /// A board for files known before they start (`key`, `name`); empty for downloads, whose files come as GET finds them.
    init(_ files: [(key: String, name: String)]) {
        var positions: [String: Int] = [:]
        let items = files.enumerated().map { index, file in
            positions[file.key] = index
            return SnowflakeFileTransferItem(id: index, key: file.key, name: file.name)
        }
        state = OSAllocatedUnfairLock(initialState: State(items: items, positions: positions))
        knowsAll = !files.isEmpty
    }

    var items: [SnowflakeFileTransferItem] { state.withLock { $0.items } }

    /// Takes a file's progress.
    func record(_ event: SnowflakeFileTransferProgress) {
        state.withLock { state in
            let position: Int
            if let known = state.positions[event.file] {
                position = known
            } else {
                position = state.items.count
                state.positions[event.file] = position
                state.items.append(SnowflakeFileTransferItem(id: position, key: event.file, name: event.file))
            }
            var item = state.items[position]
            item.phase = event.phase
            item.bytesDone = event.bytesDone
            item.bytesTotal = event.bytesTotal
            if event.phase == .finished {
                item.status = event.status
                item.message = event.message
            }
            state.items[position] = item
        }
    }

    /// How far they've got, for Operations: the files done of those known, and each file as a part.
    var progress: TransferProgress {
        let items = items
        let done = items.filter { $0.phase == .finished }.count
        let current = items.first { $0.phase != nil && $0.phase != .finished }
        return TransferProgress(documents: done, expectedDocuments: knowsAll ? items.count : nil, item: current?.name,
                                parts: items.map(Self.part))
    }

    /// A file as a part of the job in Operations.
    static func part(_ item: SnowflakeFileTransferItem) -> TransferProgress.Part {
        var part = TransferProgress.Part(id: item.id, name: item.name, state: .waiting(after: nil), bytes: item.bytesDone, expectedBytes: item.bytesTotal)
        switch item.phase {
        case nil:
            break
        case .preparing?, .sending?, .receiving?:
            part.state = .running
        case .finished?:
            switch item.status {
            case SnowflakeFileResults.uploaded?, SnowflakeFileResults.downloaded?:
                part.state = .finished
                part.documents = 1
            case SnowflakeFileResults.skipped?:
                part.state = .finished
                part.skipped = 1
            default:
                let message = item.message ?? ""
                if message == SnowflakeFileTransfers.notUploadedStopped {
                    part.state = .cancelled(started: false)
                } else if message == SnowflakeFileTransfers.stoppedPartWay {
                    part.state = .cancelled(started: true)
                } else if message == SnowflakeFileTransfers.notUploadedAfterError {
                    part.state = .notRun(message)
                } else {
                    part.state = .failed(message)
                    part.failed = 1
                }
            }
        }
        return part
    }

    /// The job's report for Operations: files moved, skipped and failed, each file's part, and what failed as a whole.
    func transferReport(_ report: SnowflakeFileTransferReport, duration: Duration, output: URL?) -> TransferReport {
        let parts = items.map { item in
            let part = Self.part(item)
            let problem: String? = switch part.state {
            case .failed(let message), .notRun(let message): message
            case .cancelled: item.message
            default: nil
            }
            let wasCancelled = if case .cancelled = part.state { true } else { false }
            return TransferReport.Part(name: item.name, documents: part.documents, skipped: part.skipped, failed: part.failed, problem: problem,
                                       wasCancelled: wasCancelled)
        }
        let moved = report.count(of: SnowflakeFileResults.uploaded) + report.count(of: SnowflakeFileResults.downloaded)
        var result = TransferReport(documents: moved, skipped: report.count(of: SnowflakeFileResults.skipped), failed: parts.reduce(0) { $0 + $1.failed },
                                    parts: parts, wasStopped: report.wasStopped, duration: duration, output: output, notes: report.errors)
        for item in items where item.isProblem {
            result.record(TransferIssue(location: item.name, message: item.message ?? ""))
        }
        return result
    }

    /// Runs `work` until it ends or `stop` is signalled, which cancels it: it ends soon after, with what it did.
    static func stoppable<T: Sendable>(_ stop: TransferStopSignal, _ work: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                while !stop.isStopped, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
                return nil
            }
            var result: T?
            while let value = await group.next() {
                if let value { result = value }
                // The work ended (the watch ends too), or a stop was asked for (the work ends, and is waited for).
                group.cancelAll()
            }
            return result
        }
    }

    /// A status as the sheet shows it.
    static func statusText(_ status: String) -> String {
        switch status {
        case SnowflakeFileResults.uploaded: "Uploaded"
        case SnowflakeFileResults.downloaded: "Downloaded"
        case SnowflakeFileResults.skipped: "Skipped"
        default: "Not moved"
        }
    }
}

@MainActor
@Observable
final class SnowflakeFileTransferState {
    enum Direction: Equatable {
        case upload
        case download
    }

    enum Phase: Equatable {
        case setup
        case running
        case finished
        case failed(String)
    }

    /// A file for Upload Files…, as the sheet lists it.
    nonisolated struct Upload: Hashable, Identifiable, Sendable {
        let upload: SnowflakeFileUpload
        /// Its name below the folder it was chosen with ("photos/2024/a.jpg"), or its own name.
        let name: String
        let size: Int64

        var id: String { upload.file.path }
    }

    let direction: Direction
    let target: SnowflakeStageFileTarget
    let app: AppModel
    let closer: SheetCloser
    /// Upload Files…: each file, and the stage's folder it goes in.
    private(set) var uploads: [Upload] = []
    /// Upload Files…: what was chosen but isn't uploaded (links, hidden files, files past the limit), and why.
    private(set) var leftOut: [String] = []
    var autoCompress = true
    var sourceCompression = "AUTO_DETECT"
    var overwrite = false
    var parallel = 4
    /// Download…: the folder on this Mac.
    let destination: URL?
    private(set) var phase: Phase = .setup
    private(set) var items: [SnowflakeFileTransferItem] = []
    private(set) var operation: OperationsModel.Operation?
    private(set) var report: SnowflakeFileTransferReport?
    var problem: String?
    var showsOnlyProblems = false

    init(uploading files: [URL], to target: SnowflakeStageFileTarget, app: AppModel, closer: SheetCloser) {
        direction = .upload
        self.target = target
        self.app = app
        self.closer = closer
        destination = nil
        let gathered = Self.gather(files, into: target.folder, limit: SnowflakeFileTransferSheet.fileLimit)
        uploads = gathered.uploads
        leftOut = gathered.leftOut
    }

    init(downloading target: SnowflakeStageFileTarget, into folder: URL, app: AppModel, closer: SheetCloser) {
        direction = .download
        self.target = target
        self.app = app
        self.closer = closer
        destination = folder
    }

    var connection: RelationalOpenConnection { target.connection }

    var options: SnowflakeFileUploadOptions {
        SnowflakeFileUploadOptions(autoCompress: autoCompress, sourceCompression: sourceCompression, overwrite: overwrite, parallel: parallel)
    }

    /// The statements it runs.
    var statements: [String] {
        switch direction {
        case .upload:
            let options = options
            return uploads.map { SnowflakeFileStatements.put($0.upload.file, into: $0.upload.folder, options: options) }
        case .download:
            guard let destination else { return [] }
            return SnowflakeFileStatements.gets(files: target.files, folders: target.folders, in: target.folder, into: destination)
        }
    }

    /// Why it can't start as it is.
    var setupProblem: String? {
        if connection.session == nil { return "“\(connection.name)” isn’t connected." }
        guard direction == .upload else { return nil }
        if connection.isReadOnly { return "“\(connection.name)” is read-only: PuggleDB never writes to a read-only connection." }
        if uploads.isEmpty { return "There are no files to upload among those chosen." }
        return nil
    }

    // MARK: The files

    /// The files to upload from what was chosen: files as they are, and every file in a folder (its folders below it
    /// kept, as folders in the stage's folder), at most `limit`. Hidden files and links are left out.
    nonisolated static func gather(_ urls: [URL], into folder: SnowflakeStageLocation, limit: Int) -> (uploads: [Upload], leftOut: [String]) {
        var uploads: [Upload] = []
        var leftOut: [String] = []
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        func add(_ file: URL, into place: SnowflakeStageLocation, name: String, size: Int?) -> Bool {
            guard uploads.count < limit else {
                leftOut.append("“\(name)” and the files after it: one upload takes at most \(limit.formatted()) files.")
                return false
            }
            uploads.append(Upload(upload: SnowflakeFileUpload(file: file, folder: place), name: name, size: Int64(size ?? 0)))
            return true
        }
        for url in urls {
            let values = try? url.resourceValues(forKeys: keys)
            if values?.isSymbolicLink == true {
                leftOut.append("“\(url.lastPathComponent)” is a link; choose the file it points to.")
            } else if values?.isRegularFile == true {
                guard add(url, into: folder, name: url.lastPathComponent, size: values?.fileSize) else { break }
            } else if values?.isDirectory == true {
                let top = url.lastPathComponent
                var found: [(relative: [String], url: URL, size: Int?)] = []
                let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
                while let next = enumerator?.nextObject() as? URL {
                    let nextValues = try? next.resourceValues(forKeys: keys)
                    guard nextValues?.isRegularFile == true, nextValues?.isSymbolicLink != true else { continue }
                    let relative = Array(next.standardizedFileURL.pathComponents.dropFirst(url.standardizedFileURL.pathComponents.count))
                    found.append((relative, next, nextValues?.fileSize))
                    if found.count > limit { break }
                }
                if found.isEmpty { leftOut.append("“\(top)” has no files to upload.") }
                var full = false
                for file in found.sorted(by: { $0.relative.joined(separator: "/") < $1.relative.joined(separator: "/") }) {
                    let folders = [top] + file.relative.dropLast()
                    let place = folder.appending(folders.joined(separator: "/"), isFolder: true)
                    guard add(file.url, into: place, name: ([top] + file.relative).joined(separator: "/"), size: file.size) else {
                        full = true
                        break
                    }
                }
                if full { break }
            } else {
                leftOut.append("“\(url.lastPathComponent)” can’t be read.")
            }
        }
        return (uploads, leftOut)
    }

    var totalSize: Int64 { uploads.reduce(0) { $0 + $1.size } }

    // MARK: Running

    /// Asks before uploading to a production connection, then runs.
    func start() async {
        if let setupProblem {
            problem = setupProblem
            return
        }
        if direction == .upload {
            let count = SnowflakeStageText.count(uploads.count, "file", "files")
            guard await RelationalTransferSheet.confirm(overwrite ? .bulk : .edit, on: connection,
                                                        title: "Upload \(count) to \(target.folder.displayName) on “\(connection.name)”?",
                                                        message: overwrite ? "Files the stage already has by the same names are replaced, and this is a production connection."
                                                            : "This is a production connection.",
                                                        action: "Upload") else { return }
        }
        run()
    }

    /// Runs the PUTs or GETs in Operations without asking, each file's progress coming into the sheet.
    @discardableResult
    func run() -> OperationsModel.Operation? {
        if let setupProblem {
            problem = setupProblem
            return nil
        }
        guard let session = connection.session, phase != .running else { return nil }
        problem = nil
        report = nil
        phase = .running
        let board = SnowflakeFileTransferBoard(direction == .upload ? uploads.map { ($0.upload.file.path, $0.name) } : [])
        items = board.items
        let outcome = OSAllocatedUnfairLock<SnowflakeFileTransferReport?>(initialState: nil)
        let database = target.folder.stage.object?.database ?? ""
        let place = target.folder.displayName
        let title: String
        let detail: String
        let symbol: String
        let work: OperationsModel.Work
        switch direction {
        case .upload:
            let uploads = uploads.map(\.upload)
            let options = options
            title = "Upload " + SnowflakeStageText.count(uploads.count, "file", "files")
            detail = "to \(place)"
            symbol = "square.and.arrow.up"
            work = { stop, progress in
                let started = ContinuousClock.now
                let report = try await session.withConnection(to: database) { connection in
                    await SnowflakeFileTransferBoard.stoppable(stop) {
                        await SnowflakeFileTransfers.upload(uploads, options: options, on: connection) { event in
                            board.record(event)
                            progress(board.progress)
                        }
                    }
                } ?? SnowflakeFileTransferReport(columns: SnowflakeFileResults.uploadColumns, wasStopped: true)
                outcome.withLock { $0 = report }
                return board.transferReport(report, duration: ContinuousClock.now - started, output: nil)
            }
        case .download:
            guard let destination else { return nil }
            let (files, folders, folder) = (target.files, target.folders, target.folder)
            title = "Download from \(place)"
            detail = "to \(destination.lastPathComponent)"
            symbol = "square.and.arrow.down"
            work = { stop, progress in
                let started = ContinuousClock.now
                let report = try await session.withConnection(to: database) { connection in
                    await SnowflakeFileTransferBoard.stoppable(stop) {
                        await SnowflakeFileTransfers.download(files: files, folders: folders, from: folder, into: destination, on: connection) { event in
                            board.record(event)
                            progress(board.progress)
                        }
                    }
                } ?? SnowflakeFileTransferReport(columns: SnowflakeFileResults.downloadColumns, wasStopped: true)
                outcome.withLock { $0 = report }
                return board.transferReport(report, duration: ContinuousClock.now - started, output: destination)
            }
        }
        let refreshes = direction == .upload
        let browser = target.browser
        let operation = app.operations.start(title, detail: detail, symbol: symbol, connections: [connection.id], unit: .stageFiles, work: work) { [weak browser] _ in
            // The stage's folder is read again, with what was uploaded.
            if refreshes { browser?.refresh() }
        }
        self.operation = operation
        Task { [weak self, weak browser] in
            while operation.isRunning {
                self?.items = board.items
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self else { return }
            items = board.items
            switch operation.state {
            case .finished:
                let report = outcome.withLock { $0 }
                self.report = report
                if let report { take(report) }
                phase = .finished
            case .failed(let message):
                phase = .failed(message)
                if refreshes { browser?.refresh() }
            case .running:
                break
            }
        }
        return operation
    }

    /// Fills in each file from the result: an upload's row by its place (one PUT for each file, in order), a
    /// download's by its saved name.
    private func take(_ report: SnowflakeFileTransferReport) {
        switch direction {
        case .upload:
            for (index, row) in report.rows.enumerated() where index < items.count && row.count == SnowflakeFileResults.uploadColumns.count {
                items[index].status = row[6]
                items[index].message = row[7]
                items[index].phase = .finished
                if row[6] == SnowflakeFileResults.uploaded {
                    let size = Int64(row[3] ?? "") ?? 0
                    let compression = (row[5] ?? "").uppercased() == "NONE" ? "" : ", " + (row[5] ?? "").lowercased()
                    items[index].detail = "→ " + (row[1] ?? "") + ", " + size.fileSize + compression
                }
            }
        case .download:
            for row in report.rows where row.count == SnowflakeFileResults.downloadColumns.count {
                let name = row[0] ?? ""
                let size = Int64(row[1] ?? "") ?? 0
                if let index = items.firstIndex(where: { $0.key == name }) {
                    items[index].status = row[2]
                    items[index].message = row[3]
                    items[index].phase = .finished
                    if row[2] == SnowflakeFileResults.downloaded { items[index].detail = size.fileSize }
                } else {
                    items.append(SnowflakeFileTransferItem(id: items.count, key: name, name: name, phase: .finished, bytesDone: size, bytesTotal: size,
                                                           status: row[2], message: row[3], detail: row[2] == SnowflakeFileResults.downloaded ? size.fileSize : nil))
                }
            }
        }
    }

    func stop() {
        operation?.stop()
    }

    func showInFinder() {
        guard let destination else { return }
        NSWorkspace.shared.activateFileViewerSelecting([destination])
    }

    // MARK: What it says

    /// How many files have `status`, as the sheet shows them.
    func count(_ status: String) -> Int {
        items.filter { $0.status == status }.count
    }

    /// The line at the top of the results.
    var headline: String {
        let place = target.folder.displayName
        switch (phase, direction) {
        case (.running, .upload):
            return operation?.isStopping == true ? "Stopping…" : "Uploading " + SnowflakeStageText.count(items.count, "file", "files") + " to \(place)…"
        case (.running, .download):
            return operation?.isStopping == true ? "Stopping…" : "Downloading from \(place)…"
        case (.failed(let message), _):
            return message
        case (.setup, _):
            return direction == .upload ? "Nothing was uploaded." : "The download didn’t start."
        default:
            let moved = count(direction == .upload ? SnowflakeFileResults.uploaded : SnowflakeFileResults.downloaded)
            let verb = direction == .upload ? "uploaded" : "downloaded"
            if report?.wasStopped == true { return "Stopped: " + SnowflakeStageText.count(moved, "file", "files") + " \(verb)." }
            if direction == .download, items.isEmpty, report?.errors.isEmpty != false { return "There were no files to download." }
            let all = SnowflakeStageText.count(items.count, "file", "files")
            return (direction == .upload ? "Uploaded " : "Downloaded ") + (moved == items.count ? all : "\(moved.formatted()) of \(all)")
                + (direction == .upload ? " to \(place)." : " into “\(destination?.lastPathComponent ?? "")”.")
        }
    }

    var hasProblems: Bool {
        if case .failed = phase { return true }
        return !(report?.errors.isEmpty ?? true) || items.contains(where: \.isProblem)
    }

    var shownItems: [SnowflakeFileTransferItem] {
        showsOnlyProblems ? items.filter(\.isProblem) : items
    }
}

// MARK: - The view

private struct SnowflakeFileTransferView: View {
    @Bindable var state: SnowflakeFileTransferState

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if state.phase == .setup, state.direction == .upload {
                setup
            } else {
                results
            }
            Divider()
            HStack {
                RelationalTransferProblem(text: state.problem)
                Spacer()
                switch state.phase {
                case .setup where state.direction == .download:
                    Button("Done") { state.closer.close() }.keyboardShortcut(.defaultAction)
                case .setup:
                    Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                    Button("Upload") { Task { await state.start() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(state.setupProblem != nil)
                case .running:
                    Button("Stop") { state.stop() }
                        .disabled(state.operation?.isStopping == true)
                        .help("Stop moving files; the files already moved stay")
                    Button("Close") { state.closer.close() }
                        .help("Close this sheet: the files go on moving, in Operations")
                case .finished, .failed:
                    if state.direction == .download, state.phase == .finished {
                        Button("Show in Finder") { state.showInFinder() }
                    }
                    Button("Done") { state.closer.close() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
        .frame(minWidth: 600, minHeight: 440)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: state.direction == .upload ? "square.and.arrow.up" : "square.and.arrow.down")
                .font(.system(size: 22, weight: .light)).foregroundStyle(Theme.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.direction == .upload ? "Upload to \(state.target.folder.displayName)" : "Download from \(state.target.folder.displayName)")
                    .font(.db(14, .semibold)).lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var subtitle: String {
        switch state.direction {
        case .upload:
            SnowflakeStageText.count(state.uploads.count, "file", "files") + ", " + state.totalSize.fileSize + " · on \(state.connection.name)"
        case .download:
            "into “\(state.destination?.path ?? "")” · on \(state.connection.name)"
        }
    }

    // MARK: Before it runs

    private var setup: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle("Files")
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(state.uploads.prefix(200)) { upload in
                            HStack {
                                Text(upload.name).font(.code(11.5)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(upload.size.fileSize).font(.db(11)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                            }
                        }
                        if state.uploads.count > 200 {
                            RelationalTransferNote("and \(SnowflakeStageText.count(state.uploads.count - 200, "more file", "more files"))")
                        }
                    }
                    .padding(8)
                    .background(Theme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    ForEach(state.leftOut, id: \.self) { RelationalTransferNote("Left out: " + $0) }
                }
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle("Options")
                    Toggle("Compress files with gzip that aren’t compressed already (AUTO_COMPRESS)", isOn: $state.autoCompress)
                    FieldRow("Files are", width: 70) {
                        Picker("Files are", selection: $state.sourceCompression) {
                            ForEach(SnowflakeFileUploadOptions.sourceCompressions, id: \.self) { name in
                                Text(Self.compressionName(name)).tag(name)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 260)
                    }
                    Toggle("Replace files the stage already has by the same names (OVERWRITE)", isOn: $state.overwrite)
                    RelationalTransferNote(state.overwrite ? "A file of the same name on the stage is replaced."
                        : "A file the stage already has by the same name is skipped, and its row says whether it’s the same.")
                        .padding(.leading, 20)
                    FieldRow("At once", width: 70) {
                        Stepper(value: $state.parallel, in: 1...99) {
                            Text("\(state.parallel) parts of a big file (PARALLEL)").font(.db(12)).monospacedDigit()
                        }
                    }
                }
                .toggleStyle(.checkbox)
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle("Statements")
                    statementsBox
                    RelationalTransferNote("Each file goes with a PUT of its own, so the query history shows each one. Files the stage encrypts are encrypted "
                        + "on this Mac before they go.")
                }
            }
            .font(.db(12))
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var statementsBox: some View {
        let statements = state.statements
        let shown = statements.prefix(3).joined(separator: "\n")
            + (statements.count > 3 ? "\n-- and \(SnowflakeStageText.count(statements.count - 3, "more statement", "more statements"))" : "")
        return Text(shown)
            .font(.code(11.5))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    /// A SOURCE_COMPRESSION value as the picker names it.
    static func compressionName(_ name: String) -> String {
        switch name {
        case "AUTO_DETECT": "Found from each file (AUTO_DETECT)"
        case "NONE": "Not compressed (NONE)"
        case "GZIP": "gzip (GZIP)"
        case "BZ2": "bzip2 (BZ2)"
        case "BROTLI": "Brotli (BROTLI)"
        case "ZSTD": "Zstandard (ZSTD)"
        case "DEFLATE": "Deflate with a zlib header (DEFLATE)"
        case "RAW_DEFLATE": "Raw Deflate (RAW_DEFLATE)"
        default: name
        }
    }

    // MARK: While it runs, and after

    private var results: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(state.headline).font(.db(13, .semibold)).foregroundStyle(headlineColor).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Toggle("Only problems", isOn: $state.showsOnlyProblems).toggleStyle(.checkbox).font(.db(12))
                }
                if state.phase == .running {
                    if let fraction = state.operation?.progress.fraction {
                        ProgressView(value: fraction).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                }
                HStack(spacing: 14) {
                    let moved = state.count(state.direction == .upload ? SnowflakeFileResults.uploaded : SnowflakeFileResults.downloaded)
                    Label("\(moved.formatted()) \(state.direction == .upload ? "uploaded" : "downloaded")", systemImage: "checkmark.circle")
                        .foregroundStyle(Theme.success)
                    if state.count(SnowflakeFileResults.skipped) > 0 {
                        Label("\(state.count(SnowflakeFileResults.skipped).formatted()) skipped", systemImage: "arrow.uturn.right.circle")
                            .foregroundStyle(Theme.textSecondary)
                    }
                    if state.count(SnowflakeFileResults.error) > 0 {
                        Label("\(state.count(SnowflakeFileResults.error).formatted()) not moved", systemImage: "xmark.octagon")
                            .foregroundStyle(Theme.danger)
                    }
                }
                .font(.db(12))
                ForEach(state.report?.errors ?? [], id: \.self) { error in
                    RelationalTransferProblem(text: error)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            Divider()
            List(state.shownItems) { item in
                SnowflakeFileTransferRow(item: item)
            }
            .listStyle(.plain)
            .accessibilityLabel("Files")
        }
    }

    private var headlineColor: Color {
        if case .failed = state.phase { return Theme.danger }
        return state.phase == .finished && state.hasProblems ? Theme.warning : Theme.textPrimary
    }
}

/// A file in the results: its name, its progress while it goes, and how it ended.
private struct SnowflakeFileTransferRow: View {
    let item: SnowflakeFileTransferItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 16).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(item.name).font(.code(11.5)).lineLimit(1).truncationMode(.middle).help(item.name)
                    Spacer()
                    Text(item.detail ?? item.stateText).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                if let fraction = item.fraction {
                    ProgressView(value: fraction).controlSize(.mini)
                }
                if let message = item.message, !message.isEmpty {
                    Text(message).font(.db(11)).foregroundStyle(item.isProblem ? Theme.danger : Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch item.status {
        case SnowflakeFileResults.uploaded?, SnowflakeFileResults.downloaded?: "checkmark.circle.fill"
        case SnowflakeFileResults.skipped?: "arrow.uturn.right.circle"
        case SnowflakeFileResults.error?: "xmark.octagon.fill"
        default: item.phase == nil ? "circle" : "arrow.triangle.2.circlepath"
        }
    }

    private var color: Color {
        switch item.status {
        case SnowflakeFileResults.uploaded?, SnowflakeFileResults.downloaded?: Theme.success
        case SnowflakeFileResults.error?: Theme.danger
        default: Theme.textTertiary
        }
    }
}
