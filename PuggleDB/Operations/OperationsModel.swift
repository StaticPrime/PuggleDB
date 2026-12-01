import AppKit
import Observation
import PuggleDBKit

/// The long jobs PuggleDB runs in the background: imports, exports, copies of collections, and GridFS uploads and
/// downloads. Each one is listed in the Operations popover with its progress until it's cleared; while any is running,
/// the toolbar's Operations button shows how far they've got.
@Observable
final class OperationsModel {
    /// A job's work: it reads the stop signal between batches and reports progress as it goes.
    typealias Work = @Sendable (TransferStopSignal, @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport

    private(set) var operations: [Operation] = []
    /// Bumped when a job starts, so the toolbar shows the popover and the person sees it begin.
    private(set) var revealRequest = 0

    var running: [Operation] { operations.filter(\.isRunning) }
    var hasRunning: Bool { operations.contains(where: \.isRunning) }

    /// How far the running jobs have got together, from 0 to 1; nil when none of them knows.
    var overallFraction: Double? {
        let fractions = running.compactMap(\.progress.fraction)
        guard !fractions.isEmpty else { return nil }
        return fractions.reduce(0, +) / Double(fractions.count)
    }

    /// Starts a job and lists it. `finished` runs on the main actor once it ends well or is stopped (not when it
    /// fails): to refresh the connection tree, or open what it made. `connections` are the ones it works on, so closing
    /// their window asks first; `unit` is what it counts; `partsTitle` heads its report's parts when they aren't its
    /// unit's ("Files", for an import of several files).
    @discardableResult
    func start(_ title: String, detail: String? = nil, symbol: String, connections: [ConnectionProfile.ID] = [], unit: OperationUnit = .documents,
               partsTitle: String? = nil, work: @escaping Work, finished: ((TransferReport) -> Void)? = nil) -> Operation {
        let operation = Operation(title: title, detail: detail, symbol: symbol, connections: Set(connections), unit: unit, partsTitle: partsTitle)
        operations.insert(operation, at: 0)
        revealRequest &+= 1
        let signal = operation.stopSignal
        let mailbox = ProgressMailbox()
        operation.task = Task {
            do {
                let report = try await work(signal) { progress in
                    // Reports made faster than the main actor takes them replace each other.
                    if mailbox.put(progress) {
                        Task { @MainActor in if let latest = mailbox.take() { operation.update(latest) } }
                    }
                }
                // The last report is shown before the end is, so the parts of a job of several all show how they ended.
                if let latest = mailbox.take() { operation.update(latest) }
                operation.finish(report)
                finished?(report)
            } catch is CancellationError {
                if let latest = mailbox.take() { operation.update(latest) }
                operation.fail("The operation was cancelled.")
            } catch {
                if let latest = mailbox.take() { operation.update(latest) }
                operation.fail(OpenConnection.message(error))
            }
        }
        return operation
    }

    func remove(_ operation: Operation) {
        guard !operation.isRunning else { return }
        operations.removeAll { $0 === operation }
    }

    func clearFinished() {
        operations.removeAll { !$0.isRunning }
    }

    /// Stops every running job, as PuggleDB quits: each stops between batches.
    func stopAll() {
        for operation in running { operation.stop() }
    }

    /// The running jobs that work on any of these connections.
    func running(on connections: (ConnectionProfile.ID) -> Bool) -> [Operation] {
        running.filter { $0.connectionIDs.contains(where: connections) }
    }

    /// One job in the list.
    @Observable
    final class Operation: Identifiable {
        enum State {
            case running
            case finished(TransferReport)
            case failed(String)
        }

        let id = UUID()
        /// "Export orders", "Import customers.csv", "Copy 3 collections".
        let title: String
        /// "to orders.json", "into shop.customers", "from shop to archive".
        let detail: String?
        let symbol: String
        /// The connections it works on.
        let connectionIDs: Set<ConnectionProfile.ID>
        /// What it counts: documents, rows, statements.
        let unit: OperationUnit
        /// What its report's parts are, when they aren't its unit's ("Files").
        let partsTitle: String?
        let started = Date()
        private(set) var progress = TransferProgress()
        private(set) var state: State = .running
        private(set) var ended: Date?
        /// Cancel was asked for: the job ends after its batch, keeping what it wrote.
        private(set) var isStopping = false
        /// Files of a job of several cancelled on their own, with Cancel beside them in Show Details.
        private(set) var cancelledParts: Set<Int> = []
        /// Show Details is open: each file of an import of several, with its own progress.
        var showsDetails = false
        @ObservationIgnored let stopSignal = TransferStopSignal()
        @ObservationIgnored fileprivate var task: Task<Void, Never>?

        init(title: String, detail: String?, symbol: String, connections: Set<ConnectionProfile.ID> = [], unit: OperationUnit = .documents,
             partsTitle: String? = nil) {
            self.title = title
            self.detail = detail
            self.symbol = symbol
            connectionIDs = connections
            self.unit = unit
            self.partsTitle = partsTitle
        }

        var isRunning: Bool {
            if case .running = state { true } else { false }
        }

        var report: TransferReport? {
            if case .finished(let report) = state { report } else { nil }
        }

        /// A job of several files (or a dump's collections) run side by side: Show Details lists each one's progress.
        var hasDetails: Bool { progress.parts.count > 1 }

        /// Cancels the job (the Operations list's Cancel): it ends after the batch it's writing, keeping what it wrote.
        func stop() {
            guard isRunning else { return }
            isStopping = true
            stopSignal.stop()
        }

        /// Cancels one file of a job of several: one not started never is, and one running ends after its batch,
        /// keeping what it wrote. The others go on.
        func cancel(part: Int) {
            guard isRunning, !isStopping, progress.parts.contains(where: { $0.id == part }) else { return }
            cancelledParts.insert(part)
            stopSignal.stop(part: part)
        }

        fileprivate func update(_ progress: TransferProgress) {
            guard isRunning else { return }
            self.progress = progress
        }

        fileprivate func finish(_ report: TransferReport) {
            state = .finished(report)
            ended = Date()
            progress.documents = max(progress.documents, report.documents)
        }

        fileprivate func fail(_ message: String) {
            state = .failed(message)
            ended = Date()
        }

        /// What it's doing or did, in a line: "12,400 of 50,000 documents", "Done: 50,000 documents in 4.2 s".
        var status: String {
            switch state {
            case .running:
                if isStopping { return "Cancelling…" }
                return Self.progressText(progress, unit: unit)
            case .finished(let report):
                return Self.reportText(report, unit: unit)
            case .failed(let message):
                return message
            }
        }

        static func progressText(_ progress: TransferProgress, unit: OperationUnit = .documents) -> String {
            var parts: [String] = []
            if let item = progress.item { parts.append(item) }
            if let expected = progress.expectedBytes, expected > 0 {
                parts.append("\(bytes(progress.bytes)) of \(bytes(expected))")
            } else if let expected = progress.expectedDocuments {
                parts.append("\(progress.documents.formatted()) of \(unit.count(expected))")
            } else if progress.documents > 0 {
                parts.append(unit.count(progress.documents))
            } else if progress.bytes > 0 {
                parts.append(bytes(progress.bytes))
            } else {
                parts.append("Starting…")
            }
            return parts.joined(separator: " · ")
        }

        static func reportText(_ report: TransferReport, unit: OperationUnit = .documents) -> String {
            var text = report.wasStopped ? "Cancelled after \(report.documents.formatted())" : "Done: \(report.documents.formatted())"
            text += " " + (report.documents == 1 ? unit.singular : unit.plural)
            if !report.wasStopped { text += " in \(duration(report.duration))" }
            var extras: [String] = []
            if report.skipped > 0 { extras.append("\(report.skipped.formatted()) skipped") }
            if report.failed > 0 { extras.append("\(report.failed.formatted()) failed") }
            // Files of an import of several that were cancelled, and those that ended for another reason (couldn't be
            // read, left out, stopped at another's failure).
            let cancelled = report.parts.filter(\.wasCancelled).count
            if cancelled > 0 { extras.append("\(cancelled.formatted()) of \(report.parts.count.formatted()) cancelled") }
            let undone = report.parts.filter { $0.problem != nil && !$0.wasCancelled }.count
            if undone > 0 { extras.append("\(undone.formatted()) of \(report.parts.count.formatted()) didn’t finish") }
            if !extras.isEmpty { text += " (" + extras.joined(separator: ", ") + ")" }
            return text
        }

        static func bytes(_ count: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
        }

        static func duration(_ duration: Duration) -> String {
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            if seconds < 1 { return String(format: "%.0f ms", seconds * 1000) }
            if seconds < 60 { return String(format: "%.1f s", seconds) }
            return Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
        }
    }
}

/// The latest progress a job reported, kept until the main actor takes it.
nonisolated final class ProgressMailbox: @unchecked Sendable {
    // Unchecked: `latest` is only touched under `lock`.
    private let lock = NSLock()
    private var latest: TransferProgress?

    /// Keeps `progress` in place of any not taken yet. True when none was waiting, so the caller has the main actor
    /// take it.
    func put(_ progress: TransferProgress) -> Bool {
        lock.withLock {
            defer { latest = progress }
            return latest == nil
        }
    }

    func take() -> TransferProgress? {
        lock.withLock {
            defer { latest = nil }
            return latest
        }
    }
}

/// What an operation counts as it goes: MongoDB's documents, PostgreSQL's rows, a script's statements, Redis's keys
/// and commands.
nonisolated struct OperationUnit: Hashable, Sendable {
    var singular: String
    var plural: String

    static let documents = OperationUnit(singular: "document", plural: "documents")
    static let rows = OperationUnit(singular: "row", plural: "rows")
    static let statements = OperationUnit(singular: "statement", plural: "statements")
    static let keys = OperationUnit(singular: "key", plural: "keys")
    static let commands = OperationUnit(singular: "command", plural: "commands")

    /// "1 row", "1,204 rows".
    func count(_ number: Int) -> String {
        "\(number.formatted()) \(number == 1 ? singular : plural)"
    }
}

/// Runs synchronous work (reading the start of a file, rendering a preview) away from the main thread.
func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await Task.detached(priority: .userInitiated) { try work() }.value
}
