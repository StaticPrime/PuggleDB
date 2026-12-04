import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Restore (File ▸ Restore from SQL File…): a SQL script, such as a dump, run into a database a statement at a time, with
/// its progress and each statement's result as it goes: the command it ran, the server's message for one that failed,
/// and the commands meant for PostgreSQL's own command-line client (`\connect`, `\set`), which are skipped. It runs in
/// Operations too, so closing the sheet leaves it running; it can be saved as a task.
@MainActor
enum PostgresRestoreSheet {
    @discardableResult
    static func show(connection: PostgresOpenConnection, database: String?, file: URL? = nil, over window: NSWindow?) -> PostgresRestoreState? {
        guard let session = connection.session, let app = connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = PostgresRestoreState(connection: connection, session: session, database: database, app: app, closer: closer)
        let host = NSHostingController(rootView: PostgresRestoreView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Restore"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 680, height: 600))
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
final class PostgresRestoreState {
    enum Phase: Equatable {
        case setup
        case running
        case finished
        case failed(String)
    }

    /// One statement's result, as the list shows it.
    struct Entry: Identifiable, Hashable {
        let id: Int
        let line: Int
        let tag: String
        let error: String?
        let isSkipped: Bool
    }

    /// The most results the list keeps: failures and skipped commands always, the oldest of the rest go.
    static let keptEntries = 5000

    let connection: PostgresOpenConnection
    let session: any PostgresSession
    let app: AppModel
    let closer: SheetCloser
    private(set) var file: URL?
    private(set) var fileSize: Int64?
    var database: String
    /// Makes the database first (CREATE DATABASE, from template0), named `newDatabase`.
    var createsDatabase = false
    var newDatabase = ""
    var stopsOnError = true
    var singleTransaction = false
    var showsOnlyProblems = false
    private(set) var phase: Phase = .setup
    private(set) var entries: [Entry] = []
    private(set) var ran = 0
    private(set) var failed = 0
    private(set) var skipped = 0
    private(set) var report: TransferReport?
    private(set) var operation: OperationsModel.Operation?
    private(set) var problem: String?

    init(connection: PostgresOpenConnection, session: any PostgresSession, database: String?, app: AppModel, closer: SheetCloser) {
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        self.database = database ?? session.profile.initialDatabase
    }

    var databaseNames: [String] {
        (connection.databases ?? []).filter { $0.info?.allowsConnections != false && $0.info?.isTemplate != true }.map(\.name)
    }

    var targetDatabase: String {
        (createsDatabase ? newDatabase : database).trimmingCharacters(in: .whitespaces)
    }

    var setupProblem: String? {
        if file == nil { return "Choose a SQL file to run." }
        if connection.isReadOnly { return "“\(connection.name)” is read-only: PuggleDB never writes to a read-only connection." }
        if targetDatabase.isEmpty { return createsDatabase ? "Name the new database." : "Choose the database to run it in." }
        if createsDatabase, databaseNames.containsByScalars(targetDatabase) { return "There’s already a database named “\(targetDatabase)”." }
        return nil
    }

    var shownEntries: [Entry] {
        showsOnlyProblems ? entries.filter { $0.error != nil || $0.isSkipped } : entries
    }

    // MARK: The file

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "sql") ?? .plainText, .plainText]
        panel.allowsOtherFileTypes = true
        panel.prompt = "Choose"
        panel.message = "Choose a SQL file to run: a dump, or any script."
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
    }

    // MARK: Running

    /// Runs the script in Operations, its results coming into the sheet as they go. Returns the operation, or nil when it
    /// can't run as set up (`problem` says why).
    @discardableResult
    func start() -> OperationsModel.Operation? {
        if let setupProblem {
            problem = setupProblem
            return nil
        }
        guard let file, phase != .running else { return nil }
        problem = nil
        entries = []
        ran = 0
        failed = 0
        skipped = 0
        report = nil
        phase = .running
        let target = targetDatabase
        let creates = createsDatabase
        let session = session
        let initial = session.profile.initialDatabase
        let options = PGScriptRunner.Options(stopsOnError: stopsOnError, singleTransaction: singleTransaction)
        let (results, continuation) = AsyncStream<PGScriptRunner.StatementResult>.makeStream()
        let operation = app.operations.start("Restore \(file.lastPathComponent)", detail: "into \(target)", symbol: "square.and.arrow.down.on.square",
                                             connections: [connection.id], unit: .statements) { stop, progress in
            defer { continuation.finish() }
            if creates {
                // From template0, as a restore should be: nothing added to template1 gets in the script's way.
                _ = try await session.execute("CREATE DATABASE " + PostgresSQL.quoteIdentifier(target) + " TEMPLATE template0", in: initial)
            }
            let connection = try await session.openConnection(to: target)
            do {
                let report = try await PGScriptRunner(options: options).run(.file(file), on: connection, stop: stop,
                                                                           statement: { continuation.yield($0) }, progress: progress)
                await connection.close()
                return report
            } catch {
                await connection.close()
                throw error
            }
        }
        self.operation = operation
        let connection = connection
        Task { [weak self] in
            var index = 0
            for await result in results {
                self?.add(result, index: index)
                index += 1
            }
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
            if creates { await connection.loadDatabases() }
            await connection.database(target)?.loadSchemas()
        }
        return operation
    }

    private func add(_ result: PGScriptRunner.StatementResult, index: Int) {
        if result.isSkipped { skipped += 1 } else if result.error != nil { failed += 1 } else { ran += 1 }
        entries.append(Entry(id: index, line: result.line, tag: result.commandTag, error: result.error, isSkipped: result.isSkipped))
        if entries.count > Self.keptEntries, let oldest = entries.firstIndex(where: { $0.error == nil && !$0.isSkipped }) {
            entries.remove(at: oldest)
        }
    }

    func stop() {
        operation?.stop()
    }

    // MARK: Saving as a task

    var canSaveAsTask: Bool { setupProblem == nil && !createsDatabase && phase == .setup }

    func saveAsTask() {
        guard canSaveAsTask, let file else { return }
        do {
            let task = PGScriptTask(connectionID: connection.id, database: targetDatabase, script: .file(try TaskLocation(url: file, isFolder: false)),
                                    stopsOnError: stopsOnError, singleTransaction: singleTransaction)
            let parent = closer.window?.sheetParent
            closer.close()
            app.tasks.saveNew(.postgresScript(task), suggestedName: "Restore \(file.lastPathComponent)", over: parent)
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

private struct PostgresRestoreView: View {
    @Bindable var state: PostgresRestoreState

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
                if let problem = state.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.danger).lineLimit(2)
                }
                Spacer()
                switch state.phase {
                case .setup:
                    Button("Save as Task…") { state.saveAsTask() }
                        .disabled(!state.canSaveAsTask)
                        .help("Save this restore to run again from Tasks, now or on a schedule")
                    Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                    Button("Restore") { state.start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(state.setupProblem != nil)
                case .running:
                    Button("Stop") { state.stop() }
                        .disabled(state.operation?.isStopping == true)
                        .help("Stop before the next statement; what ran is kept")
                    Button("Close") { state.closer.close() }
                        .help("Close this sheet: the restore goes on, in Operations")
                case .finished, .failed:
                    Button("Done") { state.closer.close() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
        .frame(minWidth: 600, minHeight: 480)
    }

    private var fileBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text").font(.system(size: 22, weight: .light)).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.file?.lastPathComponent ?? "Choose a SQL file to run")
                    .font(.db(14, .semibold)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    if let size = state.fileSize { Text(size.fileSize) }
                    Text("into \(state.targetDatabase.isEmpty ? "a database" : state.targetDatabase) on \(state.connection.name)")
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
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle("Into")
                    Picker("Database", selection: $state.createsDatabase) {
                        Text("The database").tag(false)
                        Text("A new database").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    if state.createsDatabase {
                        FieldRow("Named", width: 60) {
                            TextField("restored", text: $state.newDatabase).textFieldStyle(.roundedBorder).frame(width: 220)
                        }
                    } else {
                        FieldRow("Database", width: 60) {
                            Picker("Database", selection: $state.database.scalarName) {
                                ForEach(state.databaseNames.map(ScalarName.init), id: \.self) { name in Text(name.text).tag(name) }
                                if !state.databaseNames.containsByScalars(state.database) { Text(state.database).tag(state.database.scalarName) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle("When a Statement Fails")
                    Toggle("Stop at the first statement that fails", isOn: $state.stopsOnError)
                    Toggle("Run everything in one transaction, taken back when it stops at a failure", isOn: $state.singleTransaction)
                    Text("Without one transaction, each statement is kept as it runs. Statements that can’t run in a transaction (CREATE DATABASE, VACUUM) need it off.")
                        .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true).padding(.leading, 20)
                }
                .toggleStyle(.checkbox)
                Text("The script runs a statement at a time on a connection of its own, with its COPY data. Commands for PostgreSQL’s own command-line client, such as \\connect and \\set, are skipped and listed.")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            .font(.db(12))
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(headline).font(.db(13, .semibold)).foregroundStyle(headlineColor)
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
                    Label("\(state.ran.formatted()) ran", systemImage: "checkmark.circle").foregroundStyle(Theme.success)
                    Label("\(state.failed.formatted()) failed", systemImage: "xmark.octagon").foregroundStyle(state.failed > 0 ? Theme.danger : Theme.textTertiary)
                    Label("\(state.skipped.formatted()) skipped", systemImage: "arrow.uturn.right").foregroundStyle(state.skipped > 0 ? Theme.warning : Theme.textTertiary)
                }
                .font(.db(11.5))
                if let issues = state.report?.issues.filter({ issue in state.entries.contains { $0.isSkipped && "line \($0.line)" == issue.location } }), !issues.isEmpty {
                    ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                        Text("\(issue.location.prefix(1).uppercased() + issue.location.dropFirst()): \(issue.message)")
                            .font(.db(11)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                List(state.shownEntries) { entry in
                    PostgresStatementRow(entry: entry).id(entry.id)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .onChange(of: state.entries.count) { _, _ in
                    if state.phase == .running, let last = state.shownEntries.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private var headline: String {
        switch state.phase {
        case .setup: return ""
        case .running: return state.operation?.isStopping == true ? "Stopping…" : "Running \(state.file?.lastPathComponent ?? "the script")…"
        case .finished:
            let report = state.report
            let took = report.map { " in " + OperationsModel.Operation.duration($0.duration) } ?? ""
            if report?.wasStopped == true { return "Stopped: what ran was kept." }
            if state.failed > 0, state.stopsOnError {
                return state.singleTransaction ? "It stopped at a statement that failed, and nothing was kept." : "It stopped at a statement that failed\(took)."
            }
            return state.failed > 0 ? "Done, with statements that failed\(took)." : "Done\(took)."
        case .failed(let message): return message
        }
    }

    private var headlineColor: Color {
        switch state.phase {
        case .failed: Theme.danger
        case .finished where state.failed > 0: Theme.warning
        case .finished: Theme.success
        default: Theme.textPrimary
        }
    }
}

/// One statement's result: its line, then the command it ran, why it failed, or that it was skipped.
private struct PostgresStatementRow: View {
    let entry: PostgresRestoreState.Entry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: entry.error != nil ? "xmark.octagon.fill" : entry.isSkipped ? "arrow.uturn.right.circle" : "checkmark.circle")
                .foregroundStyle(entry.error != nil ? Theme.danger : entry.isSkipped ? Theme.warning : Theme.success)
            Text("Line \(entry.line.formatted())").font(.db(11)).foregroundStyle(Theme.textTertiary).monospacedDigit().frame(width: 76, alignment: .leading)
            if let error = entry.error {
                Text(error).font(.db(11.5)).foregroundStyle(Theme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else if entry.isSkipped {
                Text("Skipped: a command for PostgreSQL’s own command-line client").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            } else {
                Text(entry.tag.isEmpty ? "Done" : entry.tag).font(.code(11.5))
            }
        }
    }
}
