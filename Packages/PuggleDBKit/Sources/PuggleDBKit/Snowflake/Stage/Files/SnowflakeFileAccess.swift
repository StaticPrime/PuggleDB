import Foundation

/// How a PUT or GET typed in a console gets at this Mac's files: the app asks the person, since PuggleDB reads only
/// files the person chose and writes only into a folder they chose, never at a path a statement or a server names.
/// Given to `SnowflakeConnector(files:)`. Upload Files… and Download… choose their files first and hand them over with
/// `SnowflakeFileTransferJob`, so they're never asked twice.
public protocol SnowflakeFileAccess: Sendable {
    /// The files a console's PUT uploads. `path` is the local path the statement names, with `~` made the home folder
    /// ("/Users/me/data/*.csv"): the app asks the person to choose the files (an open panel in that folder, saying what
    /// the statement asked for) and returns them, readable. Throws `CancellationError` when the person cancels.
    func filesToUpload(_ path: String, for context: SnowflakeSignInContext) async throws -> [URL]

    /// The folder a console's GET downloads into. `path` is the local folder the statement names, with `~` made the home
    /// folder: the app asks the person to choose it (an open panel there) and returns it, writable. Throws
    /// `CancellationError` when the person cancels.
    func folderToDownload(_ path: String, for context: SnowflakeSignInContext) async throws -> URL
}

/// A connection's way to ask the person for files: the app's `SnowflakeFileAccess`, with the connection it's for.
struct SnowflakeBoundFileAccess: Sendable {
    let access: any SnowflakeFileAccess
    let context: SnowflakeSignInContext
}

/// What Upload Files… and Download… hand the PUT or GET they run, so the client uses the files the person already chose
/// rather than asking: set around the run with `SnowflakeFileTransferJob.$current.withValue(job) { … }` (which
/// `SnowflakeFileTransfers` does).
public struct SnowflakeFileTransferJob: Sendable {
    /// The job of the PUT or GET being run, if the app gave one.
    @TaskLocal public static var current: SnowflakeFileTransferJob?

    /// PUT: the files it uploads, readable, in place of the statement's path.
    public var uploads: [URL]
    /// GET: the folder it downloads into, writable, in place of the statement's path.
    public var downloadFolder: URL?
    /// GET: the stage's folder the files are downloaded from. Files keep the folders they're in below it (from
    /// `@RAW/2024/`, `2024/01/a.csv` is saved as `01/a.csv`); nil saves every file by its name alone, as GET does.
    public var keepsFoldersBelow: SnowflakeStageLocation?
    /// Each file's progress, from any task.
    public var progress: (@Sendable (SnowflakeFileTransferProgress) -> Void)?

    public init(uploads: [URL] = [], downloadFolder: URL? = nil, keepsFoldersBelow: SnowflakeStageLocation? = nil,
                progress: (@Sendable (SnowflakeFileTransferProgress) -> Void)? = nil) {
        self.uploads = uploads
        self.downloadFolder = downloadFolder
        self.keepsFoldersBelow = keepsFoldersBelow
        self.progress = progress
    }
}

/// Where one file of a PUT or GET is.
public struct SnowflakeFileTransferProgress: Sendable, Hashable {
    public enum Phase: Sendable, Hashable {
        /// Being read: gzipped, its digest taken, encrypted.
        case preparing
        /// Going to the stage.
        case sending
        /// Coming from the stage.
        case receiving
        /// Done: `status` and `message` say how.
        case finished
    }

    /// The file: an upload's path on this Mac, or a download's name as it's saved (below the chosen folder).
    public var file: String
    public var phase: Phase
    public var bytesDone: Int64
    /// The bytes there are, when known.
    public var bytesTotal: Int64?
    /// Once finished: UPLOADED, DOWNLOADED, SKIPPED or ERROR.
    public var status: String?
    /// Once finished: why it was skipped or failed; "" when it went.
    public var message: String?

    public init(file: String, phase: Phase, bytesDone: Int64 = 0, bytesTotal: Int64? = nil, status: String? = nil, message: String? = nil) {
        self.file = file
        self.phase = phase
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.status = status
        self.message = message
    }
}

/// PUT's and GET's results: a row for each file, as Snowflake's clients make them.
public enum SnowflakeFileResults {
    /// PUT's columns.
    public static let uploadColumns = ["source", "target", "source_size", "target_size", "source_compression", "target_compression", "status", "message"]
    /// GET's columns.
    public static let downloadColumns = ["file", "size", "status", "message"]
    /// The columns holding sizes, which are numbers.
    static let sizeColumns: Set<String> = ["source_size", "target_size", "size"]

    public static let uploaded = "UPLOADED"
    public static let downloaded = "DOWNLOADED"
    public static let skipped = "SKIPPED"
    public static let error = "ERROR"

    /// The result's columns, typed as Snowflake's results type them.
    static func columns(_ names: [String]) -> [RelationalColumn] {
        names.map { name in
            let type = sizeColumns.contains(name) ? SnowflakeRowType(name: name, type: "fixed", precision: 38, scale: 0, nullable: false)
                : SnowflakeRowType(name: name, type: "text", length: 16_777_216, byteLength: 16_777_216, nullable: true)
            return RelationalColumn(name: name, type: SnowflakeWireValues.columnType(type))
        }
    }
}
