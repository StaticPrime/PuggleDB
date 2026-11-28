import Foundation

/// Where an export's bytes go: a file, written somewhere temporary and moved into place when the export finishes, so
/// a stopped or failed export leaves no partial file; or text kept in memory for the pasteboard. Bytes gather in
/// `buffer` and go to the file a megabyte at a time.
///
/// The temporary file is in the folder the system keeps for replacing files on the destination's volume, as a safe
/// save does: a sandboxed app may write there, and may then put the file in place with only the access a save panel
/// gives to the destination itself. Where there's no such folder, it's a hidden file beside the destination.
final class ExportSink {
    private enum Target {
        case file(destination: URL, temporary: URL, scratchFolder: URL?, handle: FileHandle)
        case text
    }

    static let flushSize = 1 << 20

    private let target: Target
    /// Bytes not yet written to the file; the encoders append here.
    var buffer: [UInt8] = []
    private var text: [UInt8] = []
    private var isClosed = false

    private init(target: Target) {
        self.target = target
    }

    /// A file at `destination`, which is replaced when the export finishes (unless it's a folder).
    static func file(_ destination: URL) throws -> ExportSink {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw TransferError("“\(destination.lastPathComponent)” is a folder, so the export can’t replace it with a file.")
        }
        let scratchFolder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        let temporary = scratchFolder?.appendingPathComponent(destination.lastPathComponent, isDirectory: false)
            ?? destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial", isDirectory: false)
        do {
            try Data().write(to: temporary)
            let handle = try FileHandle(forWritingTo: temporary)
            return ExportSink(target: .file(destination: destination, temporary: temporary, scratchFolder: scratchFolder, handle: handle))
        } catch {
            try? FileManager.default.removeItem(at: scratchFolder ?? temporary)
            throw error
        }
    }

    static func text() -> ExportSink {
        ExportSink(target: .text)
    }

    deinit {
        discard()
    }

    /// Writes the buffer out once it holds a megabyte.
    func flushIfNeeded() throws {
        if buffer.count >= Self.flushSize { try flush() }
    }

    func append(_ bytes: some Sequence<UInt8>) throws {
        buffer.append(contentsOf: bytes)
        try flushIfNeeded()
    }

    private func flush() throws {
        switch target {
        case .file(_, _, _, let handle):
            try handle.write(contentsOf: buffer)
        case .text:
            text.append(contentsOf: buffer)
        }
        buffer.removeAll(keepingCapacity: true)
    }

    /// Writes what's left and puts the file in place, replacing a file of the same name; returns the text for a
    /// text export.
    func finish() throws -> String? {
        try flush()
        isClosed = true
        switch target {
        case .file(let destination, let temporary, let scratchFolder, let handle):
            defer { try? FileManager.default.removeItem(at: scratchFolder ?? temporary) }
            try handle.close()
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
            return nil
        case .text:
            return String(decoding: text, as: UTF8.self)
        }
    }

    /// Leaves nothing behind: the temporary file is removed.
    func discard() {
        guard !isClosed else { return }
        isClosed = true
        buffer = []
        text = []
        if case .file(_, let temporary, let scratchFolder, let handle) = target {
            try? handle.close()
            try? FileManager.default.removeItem(at: scratchFolder ?? temporary)
        }
    }
}

enum ExportFolders {
    /// Makes a folder (and the folders it's in) unless it's there; a file in its place is an error.
    static func make(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw TransferError("“\(url.lastPathComponent)” is a file, so the export can’t make a folder there.")
            }
            return
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}
