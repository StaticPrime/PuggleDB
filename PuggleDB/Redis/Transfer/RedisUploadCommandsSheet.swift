import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Upload Commands… (File, in a Redis window): a file of Redis commands, one per line, run on a database, as Redis's own
/// command line reads them. The sheet shows the file's size and first lines (a file can be dropped on it too), asks
/// before it runs (production connections by typing their name), then shows the run as it goes (the line it's on), with
/// Stop, and at the end what ran and the first commands that failed, with their line numbers. It runs in Operations
/// too, so closing the sheet leaves it running; it can be saved as a task.
@MainActor
enum RedisUploadCommandsSheet {
    /// Opens the sheet on a database of `connection`, with `file` read straight away, or a file chosen first.
    @discardableResult
    static func show(connection: RedisOpenConnection, database: Int, file: URL? = nil, over window: NSWindow?) -> RedisUploadCommandsState? {
        guard connection.session != nil, let app = connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = RedisUploadCommandsState(connection: connection, database: database, app: app, closer: closer)
        let host = NSHostingController(rootView: RedisUploadCommandsView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Upload Commands"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 680, height: 560))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        if let file {
            state.open(file)
        } else {
            DispatchQueue.main.async { state.chooseFile() }
        }
        return state
    }
}

@MainActor
@Observable
final class RedisUploadCommandsState {
    enum Phase: Equatable {
        case setup
        case running
        case finished
        case failed(String)
    }

    let app: AppModel
    let closer: SheetCloser
    let connection: RedisOpenConnection
    var database: Int
    private(set) var file: URL?
    private(set) var fileSize: Int64?
    private(set) var firstLines = ""
    private(set) var phase: Phase = .setup
    private(set) var operation: OperationsModel.Operation?
    private(set) var report: TransferReport?
    private(set) var problem: String?

    init(connection: RedisOpenConnection, database: Int, app: AppModel, closer: SheetCloser) {
        self.connection = connection
        self.database = database
        self.app = app
        self.closer = closer
    }

    var setupProblem: String? {
        if file == nil { return "Choose a file of commands to run." }
        if connection.isReadOnly { return "“\(connection.name)” is read-only: PuggleDB never writes to a read-only connection." }
        if connection.session == nil { return "“\(connection.name)” isn’t connected." }
        if connection.isCluster, database != 0 { return "A cluster has only database 0." }
        return nil
    }

    /// What's asked before the file runs: always, since any command can change or delete keys; on a production
    /// connection, by typing its name.
    var question: RedisTransferQuestion? {
        guard let file else { return nil }
        return RedisTransferQuestion(title: "Run every command in “\(file.lastPathComponent)” on \(connection.name) · db\(database)?",
                                     message: "Each line runs as it’s written, and can change or delete any key. Run files only from people you trust.",
                                     action: "Run Commands", typesName: connection.isProduction, connectionName: connection.name)
    }

    // MARK: The file

    func chooseFile() {
        guard phase != .running else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText]
        panel.allowsOtherFileTypes = true
        panel.prompt = "Choose"
        panel.message = "Choose a text file of Redis commands, one per line, such as SET key value."
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.open(url)
        }
        if let window = closer.window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    func open(_ url: URL) {
        guard phase != .running else { return }
        file = url
        fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        problem = nil
        phase = .setup
        report = nil
        firstLines = ""
        Task {
            do {
                firstLines = try await offMain { try RedisImportKeysState.firstLines(of: url, count: 60) }
            } catch {
                problem = "The file couldn’t be read: \(OpenConnection.message(error))"
            }
        }
    }

    // MARK: Running

    /// Asks, then runs the file.
    func upload() {
        if let setupProblem {
            problem = setupProblem
            return
        }
        guard let question else { return }
        Task {
            guard await question.ask(over: closer.window) else { return }
            start()
        }
    }

    /// Runs the file in Operations without asking, its progress and outcome coming into the sheet. Returns the
    /// operation, or nil when it can't run as set up (`problem` says why).
    @discardableResult
    func start() -> OperationsModel.Operation? {
        if let setupProblem {
            problem = setupProblem
            return nil
        }
        guard let file, let session = connection.session, phase != .running else { return nil }
        problem = nil
        report = nil
        phase = .running
        let upload = RedisBulkUpload(input: .file(file), database: database)
        let id = connection.id
        let app = app
        let operation = app.operations.start("Upload \(file.lastPathComponent)", detail: "into \(connection.name) · db\(database)", symbol: "terminal",
                                             connections: [id], unit: .commands) { stop, progress in
            try await upload.run(session: session, stop: stop, progress: progress)
        } finished: { _ in
            RedisTransferResults.refreshKeyspace(of: id, app: app)
        }
        self.operation = operation
        Task { [weak self] in
            while operation.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            guard let self else { return }
            switch operation.state {
            case .finished(let report):
                self.report = report
                phase = .finished
            case .failed(let message):
                phase = .failed(message)
            case .running:
                break
            }
        }
        return operation
    }

    func stop() {
        operation?.stop()
    }

    // MARK: Saving as a task

    var canSaveAsTask: Bool { setupProblem == nil && phase == .setup }

    func task() throws -> RedisUploadTask? {
        guard let file else { return nil }
        return RedisUploadTask(connectionID: connection.id, file: try TaskLocation(url: file, isFolder: false), database: database)
    }

    /// Saves the upload as a task, once a production connection's name is typed.
    func saveAsTask() {
        guard canSaveAsTask, let file else { return }
        let task: RedisUploadTask
        do {
            guard let made = try self.task() else { return }
            task = made
        } catch {
            problem = OpenConnection.message(error)
            return
        }
        let connection = connection
        Task {
            if connection.isProduction, !(await RedisTransferQuestion.savingTask(writingTo: connection.name).ask(over: closer.window)) { return }
            let parent = closer.window?.sheetParent
            closer.close()
            app.tasks.saveNew(.redisUpload(task), suggestedName: "Upload \(file.lastPathComponent)", over: parent)
        }
    }
}

private struct RedisUploadCommandsView: View {
    @Bindable var state: RedisUploadCommandsState
    @State private var isDropTarget = false

    var body: some View {
        VStack(spacing: 0) {
            fileBar
            Divider()
            if state.phase == .setup {
                setup
            } else {
                results
            }
            Divider()
            HStack {
                RedisTransferProblem(text: state.problem ?? (state.file == nil || state.phase != .setup ? nil : state.setupProblem))
                Spacer()
                switch state.phase {
                case .setup:
                    Button("Save as Task…") { state.saveAsTask() }
                        .disabled(!state.canSaveAsTask)
                        .help("Save this upload to run again from Tasks, now or on a schedule")
                    Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                    Button("Run Commands…") { state.upload() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(state.setupProblem != nil)
                case .running:
                    Button("Stop") { state.stop() }
                        .disabled(state.operation?.isStopping == true)
                        .help("Stop after the commands being sent; what ran is kept")
                    Button("Close") { state.closer.close() }
                        .help("Close this sheet: the upload goes on, in Operations")
                case .finished, .failed:
                    Button("Done") { state.closer.close() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
        .frame(minWidth: 600, minHeight: 460)
        .background(isDropTarget ? Theme.dropTarget : .clear)
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
            guard state.phase != .running, let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async { state.open(url) }
            }
            return true
        }
    }

    private var fileBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal").font(.system(size: 20, weight: .light)).foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.file?.lastPathComponent ?? "Choose a file of commands")
                    .font(.db(14, .semibold)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    if let size = state.fileSize { Text(size.fileSize) }
                    Text("on \(state.connection.name)")
                    if state.connection.isProduction { RedisProductionCapsule() }
                }
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if state.phase == .setup {
                Button("Choose…") { state.chooseFile() }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Starting in").font(.db(12)).foregroundStyle(Theme.textSecondary)
                RedisDatabasePicker(connection: state.connection, database: $state.database, label: "Starting database")
                Spacer()
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.shield").foregroundStyle(Theme.warning).accessibilityHidden(true)
                Text("Run files only from people you trust: every line runs as it’s written. A SELECT moves to another database, and MULTI … EXEC runs as a transaction.")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("The File’s First Lines").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                Group {
                    if state.file == nil {
                        Text("Choose a file, or drop one here.").font(.db(12)).foregroundStyle(Theme.textTertiary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        CodeEditor(text: .constant(state.firstLines), isEditable: false, wraps: false, highlights: false)
                    }
                }
                .background(Theme.surface)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(18)
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(headline).font(.db(13, .semibold)).foregroundStyle(headlineColor).fixedSize(horizontal: false, vertical: true)
                if state.phase == .running {
                    if let fraction = state.operation?.progress.fraction {
                        ProgressView(value: fraction).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                    Text(progressLine).font(.db(11.5)).foregroundStyle(Theme.textSecondary).monospacedDigit()
                }
                if let report = state.report {
                    HStack(spacing: 14) {
                        Label("\(report.documents.formatted()) ran", systemImage: "checkmark.circle").foregroundStyle(Theme.success)
                        Label("\(report.failed.formatted()) failed", systemImage: "xmark.octagon")
                            .foregroundStyle(report.failed > 0 ? Theme.danger : Theme.textTertiary)
                    }
                    .font(.db(11.5))
                }
            }
            .padding(14)
            Divider()
            if let report = state.report, !report.issues.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Text(report.failed > report.issues.count ? "The First \(report.issues.count) Commands That Failed" : "Commands That Failed")
                        .font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                    List(Array(report.issues.enumerated()), id: \.offset) { _, issue in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger).accessibilityHidden(true)
                            Text(issue.location.prefix(1).uppercased() + issue.location.dropFirst())
                                .font(.db(11)).foregroundStyle(Theme.textTertiary).monospacedDigit().frame(width: 84, alignment: .leading)
                            Text(issue.message).font(.db(11.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                }
            } else {
                Spacer()
            }
        }
    }

    private var progressLine: String {
        guard let progress = state.operation?.progress else { return "Starting…" }
        var parts: [String] = []
        if let item = progress.item { parts.append("At " + item) }
        parts.append(progress.documents == 1 ? "1 command sent" : "\(progress.documents.formatted()) commands sent")
        if let total = progress.expectedBytes, total > 0 { parts.append("\(progress.bytes.fileSize) of \(total.fileSize)") }
        return parts.joined(separator: " · ")
    }

    private var headline: String {
        switch state.phase {
        case .setup: return ""
        case .running: return state.operation?.isStopping == true ? "Stopping…" : "Running \(state.file?.lastPathComponent ?? "the commands")…"
        case .finished:
            guard let report = state.report else { return "Done." }
            let took = OperationsModel.Operation.duration(report.duration)
            if report.wasStopped { return "Stopped: the commands that ran are kept." }
            guard report.failed > 0 else { return "Done in \(took): every command ran." }
            return "Done in \(took): " + (report.failed == 1 ? "1 command failed." : "\(report.failed.formatted()) commands failed.")
        case .failed(let message): return message
        }
    }

    private var headlineColor: Color {
        switch state.phase {
        case .failed: Theme.danger
        case .finished where (state.report?.failed ?? 0) > 0: Theme.warning
        case .finished: Theme.success
        default: Theme.textPrimary
        }
    }
}
