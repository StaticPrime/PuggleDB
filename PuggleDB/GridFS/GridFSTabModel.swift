import AppKit
import Observation
import PuggleDBKit
import UniformTypeIdentifiers

/// A GridFS bucket's tab: a page of its files at a time, found by name, type, date, size or ID, with uploads,
/// downloads (Save to Disk, or dragging files out to the Finder), Quick Look, renaming, metadata and deleting.
/// Transfers run in the background, in Operations.
@Observable
final class GridFSTabModel {
    enum SortField: String, CaseIterable, Identifiable {
        case uploadDate = "Upload Date"
        case filename = "Name"
        case length = "Size"
        case contentType = "Type"
        case id = "ID"
        var id: Self { self }

        var key: String {
            switch self {
            case .uploadDate: "uploadDate"
            case .filename: "filename"
            case .length: "length"
            case .contentType: "metadata.contentType"
            case .id: "_id"
            }
        }
    }

    let bucket: GridFSBucket
    let connection: OpenConnection
    @ObservationIgnored private let operations: OperationsModel
    private(set) var files: [GridFSFile] = []
    private(set) var total: Int?
    private(set) var pagination = Pagination(pageSize: 100)
    var search = GridFSSearch()
    /// The search that's applied (Search, or Return in the field).
    private(set) var appliedFilter: BSONDocument = [:]
    var sort: SortField = .uploadDate
    var ascending = false
    var selection: Set<BSONValue> = []
    private(set) var isLoading = false
    var notice: (text: String, isError: Bool)?
    /// The file Quick Look shows, once it's downloaded.
    var quickLookURL: URL?
    private(set) var isPreparingQuickLook = false
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init(bucket: GridFSBucket, connection: OpenConnection, operations: OperationsModel) {
        self.bucket = bucket
        self.connection = connection
        self.operations = operations
    }

    var isReadOnly: Bool { connection.isReadOnly }

    var selectedFiles: [GridFSFile] { files.filter { selection.contains($0.id) } }

    var hasMD5: Bool { files.contains { $0.md5 != nil } }

    /// "1–100 of 1,234".
    var pageText: String {
        guard !files.isEmpty else { return total == 0 ? "No files" : "" }
        let first = pagination.offset + 1
        let last = pagination.offset + files.count
        return "\(first.formatted())–\(last.formatted())" + (total.map { " of \($0.formatted())" } ?? "")
    }

    var canGoForward: Bool {
        guard let total else { return files.count == pagination.pageSize }
        return pagination.offset + files.count < total
    }

    // MARK: Loading

    func load() {
        loadTask?.cancel()
        isLoading = true
        let bucket = bucket
        let filter = appliedFilter
        let sortDocument: BSONDocument = [sort.key: .int32(ascending ? 1 : -1), "_id": .int32(ascending ? 1 : -1)]
        let window = PageWindow(skip: pagination.offset, limit: pagination.pageSize)
        loadTask = Task {
            defer { isLoading = false }
            do {
                async let page = bucket.files(matching: filter, sort: sortDocument, window: window)
                async let count = bucket.count(matching: filter)
                files = try await page
                total = try? await count
                selection = selection.intersection(Set(files.map(\.id)))
                if notice?.isError == true { notice = nil }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                files = []
                notice = (OpenConnection.message(error), true)
            }
        }
    }

    func applySearch() {
        do {
            appliedFilter = try search.filter()
            pagination.pageIndex = 0
            load()
        } catch {
            notice = (OpenConnection.message(error), true)
        }
    }

    func clearSearch() {
        search.text = ""
        appliedFilter = [:]
        pagination.pageIndex = 0
        load()
    }

    func sortChanged() {
        pagination.pageIndex = 0
        load()
    }

    func nextPage() {
        guard canGoForward else { return }
        pagination.pageIndex += 1
        load()
    }

    func previousPage() {
        guard pagination.pageIndex > 0 else { return }
        pagination.pageIndex -= 1
        load()
    }

    // MARK: Uploading

    func chooseFilesToUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose files to add to the bucket “\(bucket.name)”."
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.upload(panel.urls)
        }
        if let hostWindow { panel.beginSheetModal(for: hostWindow, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// Uploads files (folders are skipped), each as its own operation; the list reloads as each one finishes.
    func upload(_ urls: [URL]) {
        guard !isReadOnly else {
            notice = ("This connection is read-only. PuggleDB never writes to a read-only connection.", true)
            return
        }
        let bucket = bucket
        for url in urls {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }
            let name = url.lastPathComponent
            let metadata: BSONDocument? = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType.map { ["contentType": .string($0)] }
            operations.start("Upload \(name)", detail: "to \(bucket.database).\(bucket.name)", symbol: "arrow.up.doc",
                             connections: [connection.id]) { stop, progress in
                do {
                    _ = try await bucket.upload(contentsOf: url, filename: name, metadata: metadata, stop: stop, progress: progress)
                    return TransferReport(documents: 1)
                } catch GridFSError.stopped {
                    return TransferReport(wasStopped: true)
                }
            } finished: { [weak self] _ in
                self?.load()
            }
        }
    }

    // MARK: Downloading

    /// Save to Disk: one file to a place chosen in a save panel, several to a chosen folder.
    func saveSelected() {
        let chosen = selectedFiles
        guard !chosen.isEmpty else { return }
        if chosen.count == 1, let file = chosen.first {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = Self.safeName(file.filename)
            panel.canCreateDirectories = true
            let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                self?.download(file, to: url)
            }
            if let hostWindow { panel.beginSheetModal(for: hostWindow, completionHandler: finish) } else { finish(panel.runModal()) }
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Save"
            panel.message = "Choose a folder for the \(chosen.count) files."
            let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard response == .OK, let folder = panel.url else { return }
                for file in chosen { self?.download(file, to: Self.uniqueURL(in: folder, name: Self.safeName(file.filename))) }
            }
            if let hostWindow { panel.beginSheetModal(for: hostWindow, completionHandler: finish) } else { finish(panel.runModal()) }
        }
    }

    func download(_ file: GridFSFile, to url: URL) {
        let bucket = bucket
        operations.start("Download \(file.filename)", detail: "to \(url.deletingLastPathComponent().lastPathComponent)", symbol: "arrow.down.doc",
                         connections: [connection.id]) { stop, progress in
            do {
                try await bucket.download(file, to: url, stop: stop, progress: progress)
                return TransferReport(documents: 1, output: url)
            } catch GridFSError.stopped {
                return TransferReport(wasStopped: true)
            }
        }
    }

    /// Quick Look: the file is downloaded to a temporary folder first.
    func quickLook(_ file: GridFSFile) {
        let bucket = bucket
        isPreparingQuickLook = true
        Task {
            defer { isPreparingQuickLook = false }
            do {
                let url = try await Self.temporaryCopy(of: file, from: bucket)
                quickLookURL = url
            } catch {
                notice = (OpenConnection.message(error), true)
            }
        }
    }

    /// A file's contents in a temporary folder of PuggleDB's own (one folder per file, so names never clash), for
    /// Quick Look and dragging out.
    static func temporaryCopy(of file: GridFSFile, from bucket: GridFSBucket) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PuggleDB GridFS", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(safeName(file.filename))
        try await bucket.download(file, to: url)
        return url
    }

    /// A file name the Finder accepts: GridFS names may hold slashes or be empty.
    static func safeName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "file" : cleaned
    }

    static func uniqueURL(in folder: URL, name: String) -> URL {
        var url = folder.appendingPathComponent(name)
        var number = 2
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        return url
    }

    // MARK: Changing files

    func rename(_ file: GridFSFile) {
        Task {
            guard let name = await askForText("Rename “\(file.filename)”", "The file’s new name:", value: file.filename, action: "Rename", over: hostWindow),
                  !name.isEmpty, name != file.filename else { return }
            do {
                try await bucket.rename(file.id, to: name)
                load()
            } catch {
                notice = (OpenConnection.message(error), true)
            }
        }
    }

    func setMetadata(_ metadata: BSONDocument?, of file: GridFSFile) async -> String? {
        do {
            try await bucket.setMetadata(metadata, of: file.id)
            load()
            return nil
        } catch {
            return OpenConnection.message(error)
        }
    }

    func deleteSelected() {
        let chosen = selectedFiles
        guard !chosen.isEmpty, !isReadOnly else { return }
        Task {
            let title = chosen.count == 1 ? "Delete “\(chosen[0].filename)”?" : "Delete \(chosen.count) files?"
            guard await ask(title, "The files and their contents are deleted from the bucket. This can’t be undone.", action: "Delete",
                            destructive: true, over: hostWindow) else { return }
            var failures: [String] = []
            for file in chosen {
                do {
                    try await bucket.delete(file.id)
                } catch {
                    failures.append("\(file.filename): \(OpenConnection.message(error))")
                }
            }
            selection = []
            if !failures.isEmpty { notice = (failures.joined(separator: "\n"), true) }
            load()
        }
    }

    func copyID(_ file: GridFSFile) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(CopyText.rawValue(file.id) ?? ShellSyntax.format(file.id), forType: .string)
    }

    func close() {
        loadTask?.cancel()
    }
}
