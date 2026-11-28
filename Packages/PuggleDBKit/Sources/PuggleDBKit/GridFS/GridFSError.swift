import Foundation

/// Why a GridFS operation failed, besides the server's own refusals (`DatabaseError`). Messages are readable sentences,
/// as the app shows them.
public enum GridFSError: Error, Hashable, Sendable, LocalizedError {
    /// No file in the bucket has this `_id`: it was deleted, or never finished uploading.
    case fileNotFound(BSONValue)
    /// The chunk numbered `n` isn't there, so the file is incomplete.
    case missingChunk(Int)
    /// A chunk numbered `n` is past the file's end, or a number came twice.
    case extraChunk(Int)
    /// The chunk numbered `n` holds `actual` bytes where the file's length and chunk size call for `expected`.
    case wrongChunkSize(n: Int, expected: Int, actual: Int)
    /// The file's `.files` document or a chunk isn't GridFS as the specification has it: what's wrong with it.
    case invalidFile(String)
    /// The upload or download was stopped (`TransferStopSignal`) before it finished. A stopped upload leaves nothing
    /// in the bucket, and a stopped download no file.
    case stopped
    /// The search field's text doesn't read as the field it searches: what to write instead.
    case invalidSearch(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let id):
            "There’s no file with the ID \(ShellSyntax.format(id)) in the bucket. It may have been deleted."
        case .missingChunk(let n):
            "The file is damaged: its chunk \(n) is missing."
        case .extraChunk(let n):
            "The file is damaged: it has a chunk \(n) its length doesn’t account for."
        case .wrongChunkSize(let n, let expected, let actual):
            "The file is damaged: its chunk \(n) holds \(Self.bytes(actual)) instead of \(Self.bytes(expected))."
        case .invalidFile(let reason):
            "The file can’t be read: \(reason)."
        case .stopped:
            "The transfer was stopped before it finished, so nothing was kept."
        case .invalidSearch(let message):
            message
        }
    }

    private static func bytes(_ count: Int) -> String {
        count == 1 ? "1 byte" : "\(count.formatted()) bytes"
    }
}
