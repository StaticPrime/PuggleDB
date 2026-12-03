import Foundation

/// Stops a long job (an import, an export, a copy, a GridFS upload or download) between two batches. The batch being
/// written finishes first, so what the report says was written was written. Cancelling the job's task instead
/// interrupts it at once, as quitting the app does.
public final class TransferStopSignal: Sendable {
    private let stopped = LockedValue(false)
    private let stoppedParts = LockedValue<Set<Int>>([])
    private let parent: TransferStopSignal?
    /// The part of `parent`'s job this signal is for, when it's one of several: stopping that part stops it.
    private let part: Int?

    public init() {
        parent = nil
        part = nil
    }

    /// A signal that's stopped when it's stopped itself or when `parent` is: one job of several that run together can
    /// be stopped alone, and stopping them all stops it too. With `part`, it's also stopped when `parent` stops that
    /// part (`stop(part:)`).
    public init(following parent: TransferStopSignal, part: Int? = nil) {
        self.parent = parent
        self.part = part
    }

    public func stop() {
        stopped.withLock { $0 = true }
    }

    /// Stops one part of a job of several (`ParallelImport`), as Cancel beside a file does: a file not started yet never
    /// is, and one running ends after its batch, keeping what it wrote. The others go on.
    public func stop(part: Int) {
        stoppedParts.withLock { _ = $0.insert(part) }
    }

    /// Whether `part` was stopped on its own, by this signal or one it follows.
    public func isStopped(part: Int) -> Bool {
        stoppedParts.value.contains(part) || parent?.isStopped(part: part) == true
    }

    public var isStopped: Bool {
        if stopped.value { return true }
        guard let parent else { return false }
        if parent.isStopped { return true }
        if let part { return parent.isStopped(part: part) }
        return false
    }
}

/// How far a job has got, as it reports it along the way (at most a few times a second).
public struct TransferProgress: Hashable, Sendable {
    /// Documents read and written so far (for GridFS, chunks).
    public var documents: Int
    /// The documents expected, when they're known: a collection's count, a query's count. Nil when they aren't.
    public var expectedDocuments: Int?
    /// Bytes of the source read so far, and its size: an import's file, a GridFS file.
    public var bytes: Int64
    public var expectedBytes: Int64?
    /// What's being worked on, in a job of several parts: "shop.orders".
    public var item: String?
    /// In a job of several files (or a dump's collections) run side by side (`ParallelImport`): each one's own
    /// progress, in the job's order. Empty for a job of one.
    public var parts: [Part]

    public init(documents: Int = 0, expectedDocuments: Int? = nil, bytes: Int64 = 0, expectedBytes: Int64? = nil, item: String? = nil,
                parts: [Part] = []) {
        self.documents = documents
        self.expectedDocuments = expectedDocuments
        self.bytes = bytes
        self.expectedBytes = expectedBytes
        self.item = item
        self.parts = parts
    }

    /// How much is done, from 0 to 1, when the job knows how much there is (bytes first, then documents). Nil when it
    /// doesn't, for an indeterminate progress bar.
    public var fraction: Double? {
        if let expectedBytes, expectedBytes > 0 { return min(Double(bytes) / Double(expectedBytes), 1) }
        if let expectedDocuments, expectedDocuments > 0 { return min(Double(documents) / Double(expectedDocuments), 1) }
        return nil
    }

    /// One file of a job of several, as far as it has got.
    public struct Part: Hashable, Sendable, Identifiable {
        public enum State: Hashable, Sendable {
            /// Not started: waiting for a free slot, or (`after`) for the file that empties or makes its target first.
            case waiting(after: String?)
            case running
            case finished
            /// Cancelled, on its own or with the whole job: before it started, or part-way (what it wrote stays).
            case cancelled(started: Bool)
            /// Stopped part-way because another file (`atFailureIn`) failed, with Stop at the First Error.
            case stopped(atFailureIn: String)
            /// It couldn't be imported, and why.
            case failed(String)
            /// It wasn't started, and why: the file before it into its target wasn't imported, or the job stopped at
            /// another file's failure.
            case notRun(String)
        }

        /// Its place in the job.
        public var id: Int
        /// "orders.csv", "shop.orders".
        public var name: String
        public var state: State
        /// Documents (rows, keys) done so far: written, skipped or failed. Once it's finished, written.
        public var documents: Int
        public var skipped: Int
        public var failed: Int
        /// Bytes of its file read, and the file's size.
        public var bytes: Int64
        public var expectedBytes: Int64?

        public init(id: Int, name: String, state: State, documents: Int = 0, skipped: Int = 0, failed: Int = 0, bytes: Int64 = 0,
                    expectedBytes: Int64? = nil) {
            self.id = id
            self.name = name
            self.state = state
            self.documents = documents
            self.skipped = skipped
            self.failed = failed
            self.bytes = bytes
            self.expectedBytes = expectedBytes
        }

        /// How much of its file is read, from 0 to 1, when its size is known.
        public var fraction: Double? {
            guard let expectedBytes, expectedBytes > 0 else { return nil }
            return min(Double(bytes) / Double(expectedBytes), 1)
        }
    }
}

/// One thing that went wrong without ending the job: a document the server refused, a line that didn't read.
public struct TransferIssue: Hashable, Sendable {
    /// Where it happened, as a person would look for it: "line 12", "document 4,031", "orders.bson, document 7".
    public var location: String
    public var message: String

    public init(location: String, message: String) {
        self.location = location
        self.message = message
    }
}

/// What a finished or stopped job did.
public struct TransferReport: Hashable, Sendable {
    /// One collection's numbers, in a job of several.
    public struct Part: Hashable, Sendable {
        /// "shop.orders", or a file's name.
        public var name: String
        public var documents: Int
        public var skipped: Int
        public var failed: Int
        /// Why this part wasn't done, or not to the end: in an import of several files, a file that couldn't be read,
        /// one left alone because the import stopped, or one cancelled. Nil for a part that was done.
        public var problem: String?
        /// It was cancelled, on its own or with the whole job: before it started, or part-way (what it wrote stays).
        public var wasCancelled: Bool

        public init(name: String, documents: Int = 0, skipped: Int = 0, failed: Int = 0, problem: String? = nil, wasCancelled: Bool = false) {
            self.name = name
            self.documents = documents
            self.skipped = skipped
            self.failed = failed
            self.problem = problem
            self.wasCancelled = wasCancelled
        }
    }

    /// The most issues a report keeps; `failed` still counts every one.
    public static let maxIssues = 100

    /// Documents written: exported to the file or folder, or inserted or replaced in the target collection.
    public var documents: Int
    /// Documents left out on purpose, such as an import's documents whose `_id` was already in the collection.
    public var skipped: Int
    /// Documents that couldn't be read or written. The first `maxIssues` of them are in `issues`.
    public var failed: Int
    public var issues: [TransferIssue]
    /// In a job of several collections, each one's numbers, in the order they were done.
    public var parts: [Part]
    /// The job was stopped (`TransferStopSignal`) before it got to the end.
    public var wasStopped: Bool
    public var duration: Duration
    /// The file or folder an export wrote, for Show in Finder.
    public var output: URL?
    /// The text an export made when it was asked for text (the clipboard) instead of a file.
    public var text: String?
    /// How it went, in sentences the report shows under its numbers: how a MySQL import’s rows went in and why, and what
    /// the server noted. Empty when there’s nothing to say.
    public var notes: [String]

    public init(documents: Int = 0, skipped: Int = 0, failed: Int = 0, issues: [TransferIssue] = [], parts: [Part] = [], wasStopped: Bool = false,
                duration: Duration = .zero, output: URL? = nil, text: String? = nil, notes: [String] = []) {
        self.documents = documents
        self.skipped = skipped
        self.failed = failed
        self.issues = issues
        self.parts = parts
        self.wasStopped = wasStopped
        self.duration = duration
        self.output = output
        self.text = text
        self.notes = notes
    }

    /// Records an issue, keeping only the first `maxIssues`.
    public mutating func record(_ issue: TransferIssue) {
        if issues.count < Self.maxIssues { issues.append(issue) }
    }
}
