import AppKit
import Observation
import PuggleDBKit
import UniformTypeIdentifiers

/// The Profiler panel's state (Tools area): `MONITOR` on connections of its own to the server in front (to every node
/// of a cluster), the commands it saw, and whether it's running. One per window (`RedisDrawerModel.profiler`).
///
/// Start asks first on a production connection, since MONITOR sends the server's every command to PuggleDB too. While
/// it runs, every line kept is also written to a file of its own (in the temporary folder), so Save Log… can save all
/// of them, not only the newest 10,000 the panel keeps. Pause closes the MONITOR connections (a paused Profiler costs
/// the server nothing) and Resume opens new ones; Stop ends it for good. A lost connection stops it, saying why.
@Observable
final class RedisProfilerModel {
    /// Lines the panel keeps: the newest 10,000.
    static let capacity = RedisProfiler.capacity

    /// The connection profiled: running, paused, or stopped with its lines still shown.
    private(set) var connection: RedisOpenConnection?
    /// Where the Profiler is, as it last said.
    private(set) var status = RedisProfilerStatus()
    /// When `status` came, for the running time between updates.
    private(set) var statusDate = Date()
    /// The lines kept, oldest first.
    private(set) var lines: [RedisMonitorLine] = []
    /// Bumped whenever `lines` changes.
    private(set) var revision = 0
    /// Whether it's opening its connections.
    private(set) var isStarting = false
    /// Why it couldn't start, or stopped: a sentence.
    var problem: String?
    /// Whether PuggleDB's own commands (the overview's INFO, the Browser's SCAN…) are left out: it takes effect when the
    /// Profiler starts.
    var hidesOwnConnections = RedisToolPreferences.profilerHidesOwnConnections {
        didSet { RedisToolPreferences.profilerHidesOwnConnections = hidesOwnConnections }
    }

    /// The run: observed, so the panel moves from its welcome to the run's lines as it starts.
    private var profiler: RedisProfiler?
    @ObservationIgnored private var updates: Task<Void, Never>?
    @ObservationIgnored private var lastSequence = 0
    @ObservationIgnored private var logFile: URL?
    @ObservationIgnored private var logHandle: FileHandle?

    var isRunning: Bool { status.state == .running }
    var isPaused: Bool { status.state == .paused }
    /// Whether a Profiler was started and not reset since (its lines may still show).
    var hasStarted: Bool { profiler != nil }
    /// Whether it's watching a cluster, so lines name their node.
    var showsNodes: Bool { connection?.isCluster == true }

    /// How long it has run, pauses left out, as of `date`.
    func runningTime(at date: Date = Date()) -> TimeInterval {
        let base = Double(status.runningTime.components.seconds) + Double(status.runningTime.components.attoseconds) / 1e18
        return isRunning ? base + max(0, date.timeIntervalSince(statusDate)) : base
    }

    // MARK: Starting and stopping

    /// Starts profiling a connection (on production, once asked), after stopping and clearing any earlier run.
    func start(on connection: RedisOpenConnection, controller: RedisWindowController?) async {
        guard !isStarting, let session = connection.session else { return }
        if let controller {
            let asked = await controller.confirm(.edit, on: connection, title: "Start the Profiler on a production server?",
                                                 message: "While it runs, the server sends every command it runs to PuggleDB too, which slows a busy server down. Profile briefly, and stop when you have what you need.",
                                                 action: "Start Profiler")
            guard asked else { return }
        }
        isStarting = true
        defer { isStarting = false }
        await reset()
        self.connection = connection
        problem = nil
        openLog(for: connection)
        let prefixes = hidesOwnConnections ? RedisToolFormat.ownClientPrefixes(connection.profile) : []
        let profiler = RedisProfiler(session: session, hidingClientsNamedAnyOf: prefixes, log: logHandle)
        self.profiler = profiler
        follow(profiler)
        do {
            try await profiler.start()
        } catch is CancellationError {
            return
        } catch {
            if connection.noteFailure(error) {
                problem = "The connection to “\(connection.name)” was lost, so the Profiler couldn’t start."
            } else {
                problem = OpenConnection.message(error)
            }
        }
    }

    /// Pauses: the MONITOR connections close until Resume. Lines stay.
    func pause() async {
        await profiler?.pause()
    }

    /// Resumes after a pause, on new MONITOR connections.
    func resume() async {
        guard let profiler, let connection else { return }
        problem = nil
        do {
            try await profiler.resume()
        } catch is CancellationError {
        } catch {
            if connection.noteFailure(error) { return }
            problem = OpenConnection.message(error)
        }
    }

    /// Stops for good; the lines stay until the next Start or Clear.
    func stop() {
        guard let profiler else { return }
        if status.state == .running || status.state == .paused { status.state = .stopped }
        Task { await profiler.stop() }
    }

    /// Empties the list (the log file keeps every line for Save Log…).
    func clear() {
        profiler?.clear()
        lines = []
        revision &+= 1
    }

    /// Stops, and forgets the run: its lines and its log file.
    private func reset() async {
        updates?.cancel()
        updates = nil
        if let profiler { await profiler.stop() }
        profiler = nil
        closeLog(deleting: true)
        lines = []
        lastSequence = 0
        status = RedisProfilerStatus()
        statusDate = Date()
        revision &+= 1
    }

    // MARK: Following the Profiler

    private func follow(_ profiler: RedisProfiler) {
        updates?.cancel()
        let stream = profiler.updates()
        updates = Task { [weak self] in
            for await status in stream {
                guard let self, self.profiler === profiler else { return }
                self.apply(status, from: profiler)
            }
        }
    }

    private func apply(_ status: RedisProfilerStatus, from profiler: RedisProfiler) {
        self.status = status
        statusDate = Date()
        let fresh = profiler.lines(after: lastSequence)
        if status.keptCount == 0, !lines.isEmpty, fresh.isEmpty {
            lines = []
            revision &+= 1
        }
        if let last = fresh.last {
            lines.append(contentsOf: fresh)
            if lines.count > Self.capacity { lines.removeFirst(lines.count - Self.capacity) }
            lastSequence = last.sequence
            revision &+= 1
        }
        guard let reason = status.problem else { return }
        switch reason {
        case .connectionLost:
            // A lost connection stops the Profiler for good: Resume would only find it gone again.
            if status.state == .paused {
                problem = (reason.errorDescription ?? "The Profiler lost its connection.") + " It stopped; start it again once the server is back."
                Task { await profiler.stop() }
            }
        case .logFailed(let message):
            problem = "The Profiler goes on, but its log for Save Log… couldn’t be written: \(message)"
        case .notPermitted, .unavailable, .noAnswer:
            problem = reason.errorDescription
        }
    }

    // MARK: The log

    /// A new file for this run's lines, in the temporary folder.
    private func openLog(for connection: RedisOpenConnection) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB Profiler", isDirectory: true)
        let file = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("log")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else { return }
            logHandle = try FileHandle(forWritingTo: file)
            logFile = file
        } catch {
            logHandle = nil
            logFile = nil
        }
    }

    private func closeLog(deleting: Bool) {
        try? logHandle?.close()
        logHandle = nil
        if deleting, let logFile { try? FileManager.default.removeItem(at: logFile) }
        if deleting { logFile = nil }
    }

    /// What Save Log… suggests: "Pug Cache 2026-11-28 09.41.log".
    var suggestedLogName: String {
        let date = (status.startedAt ?? Date()).formatted(.iso8601.year().month().day()) + " "
            + (status.startedAt ?? Date()).formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)).replacingOccurrences(of: ":", with: ".")
        return "\(connection?.name ?? "Profiler") \(date).log".replacingOccurrences(of: "/", with: "-")
    }

    /// Writes every line of this run to a file: the log file's, else the lines kept.
    func writeLog(to destination: URL) throws {
        try? logHandle?.synchronize()
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        if let logFile, FileManager.default.fileExists(atPath: logFile.path) {
            try FileManager.default.copyItem(at: logFile, to: destination)
        } else {
            let cluster = showsNodes
            let text = lines.map { cluster ? "[\($0.node?.address ?? "")] \($0.text)" : $0.text }.joined(separator: "\n") + "\n"
            try Data(text.utf8).write(to: destination, options: .atomic)
        }
    }

    /// Save Log…: asks where, then saves every line of this run.
    func saveLog(over window: NSWindow?) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedLogName
        panel.allowedContentTypes = [.log, .plainText]
        panel.message = "Every command the Profiler kept since it started, one per line."
        let save: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do {
                try self.writeLog(to: url)
            } catch {
                self.problem = "The log couldn’t be saved: \(OpenConnection.message(error))"
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: save) } else { save(panel.runModal()) }
    }

    // MARK: Closing

    /// A connection was disconnected: the Profiler stops if it was watching that server, saying so.
    func disconnected(_ connection: RedisOpenConnection) {
        guard connection === self.connection, let profiler, status.state == .running || status.state == .paused else { return }
        problem = "“\(connection.name)” was disconnected, so the Profiler stopped."
        Task { await profiler.stop() }
    }

    /// The window is closing: the Profiler stops, and its log file goes.
    func close() {
        updates?.cancel()
        updates = nil
        if let profiler { Task { await profiler.stop() } }
        profiler = nil
        closeLog(deleting: true)
    }
}
