import AppKit
import os
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Run SQL File… (File menu, or a .sql file dropped on the explorer): a SQL script, such as a dump, run on a database a
/// batch at a time (T-SQL's `GO` batches, `GO 5` five times), read from the file a piece at a time so a script of any
/// size runs. Each batch's result comes into the sheet as it finishes: what its statements did, or the server's error at
/// the script's own line. It runs in Operations (`RelationalScriptRunner`) on a connection of its own, so closing the
/// sheet leaves it running; it can stop at the first failure, run in one transaction, or go into a new database, and
/// it can be saved as a task.
@MainActor
enum RelationalRunScriptSheet {
    @discardableResult
    static func show(connection: RelationalOpenConnection, database: String?, file: URL? = nil, over window: NSWindow?) -> RelationalRunScriptState? {
        guard let session = connection.session, let app = connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = RelationalRunScriptState(connection: connection, session: session, database: database, app: app, closer: closer)
        RelationalTransferSheet.present("Run SQL File", size: NSSize(width: 700, height: 600), over: window, closer: closer,
                                        content: RelationalRunScriptView(state: state))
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
final class RelationalRunScriptState {
    enum Phase: Equatable {
        case setup
        case running
        case finished
        case failed(String)
    }

    /// One run of a batch, as the list shows it.
    struct Entry: Identifiable, Hashable {
        let id: Int
        /// The script's line the batch starts on.
        let line: Int
        /// Which run of a repeated batch it is, from 1.
        let repetition: Int
        /// What its statements did: "(3 rows affected)", "done".
        let summary: String
        let error: String?
        /// The script's line the error is about.
        let errorLine: Int?
        /// PRINT output and other messages that aren't errors.
        let messages: [String]
        /// The server ended the script's transaction here.
        let endedTransaction: Bool
    }

    /// The most results the list keeps: failures always, the oldest of the rest go.
    static let keptEntries = 5000

    let connection: RelationalOpenConnection
    let session: any RelationalSession
    let app: AppModel
    let closer: SheetCloser
    private(set) var file: URL?
    private(set) var fileSize: Int64?
    var database: String
    /// Makes the database first, named `newDatabase`.
    var createsDatabase = false
    var newDatabase = ""
    var stopsOnError = true
    var singleTransaction = false
    var showsOnlyProblems = false
    private(set) var phase: Phase = .setup
    private(set) var entries: [Entry] = []
    private(set) var ran = 0
    private(set) var failed = 0
    private(set) var report: TransferReport?
    /// What the kind's own runner said when the script ended (MySQL's: "All 345 statements ran.", or where it stopped and
    /// what was applied before it); nil for the shared runner.
    private(set) var summary: String?
    private(set) var operation: OperationsModel.Operation?
    private(set) var problem: String?

    init(connection: RelationalOpenConnection, session: any RelationalSession, database: String?, app: AppModel, closer: SheetCloser) {
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        self.database = database ?? connection.initialDatabase
    }

    var databaseNames: [String] { RelationalTransferDatabases.names(on: connection, keeping: database) }

    var targetDatabase: String {
        (createsDatabase ? newDatabase : database).trimmingCharacters(in: .whitespaces)
    }

    /// Whether the kind runs scripts as batches (T-SQL's `GO`) rather than statement by statement.
    var runsBatches: Bool { session.dialect.capabilities.contains(.batches) }

    var setupProblem: String? {
        if file == nil { return "Choose a SQL file to run." }
        if connection.isReadOnly { return RelationalTransferText.readOnly(connection) }
        if targetDatabase.isEmpty { return createsDatabase ? "Name the new database." : "Choose the database to run it in." }
        if createsDatabase, connection.database(targetDatabase) != nil { return "There’s already a database named “\(targetDatabase)”." }
        return nil
    }

    var shownEntries: [Entry] {
        showsOnlyProblems ? entries.filter { $0.error != nil } : entries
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
        RelationalTransferSheet.run(panel, over: closer.window) { [weak self] url in self?.open(url) }
    }

    func open(_ url: URL) {
        guard phase != .running else { return }
        file = url
        fileSize = RelationalTransferText.fileSize(of: url)
        problem = nil
        phase = .setup
    }

    // MARK: Running

    /// Runs the script, once a production connection has confirmed it by typing (a script can change anything).
    /// Returns the operation, or nil when it can't run as set up (`problem` says why) or wasn't confirmed.
    @discardableResult
    func start() async -> OperationsModel.Operation? {
        if let setupProblem {
            problem = setupProblem
            return nil
        }
        guard let file else { return nil }
        guard await RelationalTransferSheet.confirm(.bulk, on: connection, title: "Run \(file.lastPathComponent) on “\(connection.name)”?",
                                                    message: "A script can change anything in \(targetDatabase), and this is a production connection.",
                                                    action: "Run") else { return nil }
        return run()
    }

    /// Runs the script in Operations without asking, its results coming into the sheet as they go.
    @discardableResult
    func run() -> OperationsModel.Operation? {
        if let setupProblem {
            problem = setupProblem
            return nil
        }
        guard let file, phase != .running else { return nil }
        problem = nil
        entries = []
        ran = 0
        failed = 0
        report = nil
        summary = nil
        phase = .running
        let target = targetDatabase
        let creates = createsDatabase
        let session = session
        let createStatements = creates ? session.dialect.createDatabase(target, options: [:]) : []
        let choices = RelationalTransferChoices.choices(for: connection.kind)
        let serverDatabase = choices.serverDatabase
        let fileRunner = choices.scriptFileRunner
        let options = RelationalScriptRunner.Options(stopsOnError: stopsOnError, singleTransaction: singleTransaction)
        let runner = RelationalScriptRunner(script: .file(file), database: target, options: options)
        let said = OSAllocatedUnfairLock<String?>(initialState: nil)
        let (results, continuation) = AsyncStream<RelationalScriptRunner.BatchResult>.makeStream()
        let operation = app.operations.start("Run \(file.lastPathComponent)", detail: "on \(target)", symbol: "play.rectangle", connections: [connection.id],
                                             unit: runsBatches ? .batches : .statements) { stop, progress in
            defer { continuation.finish() }
            if !createStatements.isEmpty {
                // A script refused before anything is sent (Redshift's TRUNCATE in one transaction) makes no database either.
                if let refusal = try runner.refusal(for: session.dialect, stop: stop) { throw TransferError(refusal) }
                // A database is made outside any transaction, and before the script's connection opens in it.
                try await session.withConnection(to: serverDatabase.isEmpty ? session.defaultDatabase : serverDatabase) { connection in
                    for statement in createStatements { _ = try await connection.execute(statement) }
                }
            }
            guard let fileRunner else { return try await runner.run(session: session, stop: stop, batch: { continuation.yield($0) }, progress: progress) }
            let ran = try await fileRunner.run(file: file, database: target, options: options, session: session, stop: stop, batch: { continuation.yield($0) },
                                               progress: progress)
            said.withLock { $0 = ran.summary }
            return ran.report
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
                summary = said.withLock { $0 }
                phase = .finished
            case .failed(let message):
                phase = .failed(message)
            case .running:
                break
            }
            if creates { RelationalTransferRefresh.databasesChanged(on: connection) }
            RelationalTransferRefresh.objectsChanged(in: target, on: connection)
        }
        return operation
    }

    private func add(_ result: RelationalScriptRunner.BatchResult, index: Int) {
        if result.error != nil { failed += 1 } else { ran += 1 }
        let messages = result.messages.filter { !$0.isError }.map(\.message)
        entries.append(Entry(id: index, line: result.line, repetition: result.repetition, summary: result.summary, error: result.error,
                             errorLine: result.errorLine, messages: messages, endedTransaction: result.endedTransaction))
        if entries.count > Self.keptEntries, let oldest = entries.firstIndex(where: { $0.error == nil }) {
            entries.remove(at: oldest)
        }
    }

    func stop() {
        operation?.stop()
    }

    // MARK: Saving as a task

    var canSaveAsTask: Bool { setupProblem == nil && !createsDatabase && phase == .setup }

    /// The task's job for this run.
    func taskJob() throws -> TaskDefinition.Job? {
        guard canSaveAsTask, let file else { return nil }
        return .relationalScript(RelationalScriptTask(connectionID: connection.id, database: targetDatabase, script: .file(try TaskLocation(url: file, isFolder: false)),
                                                      stopsOnError: stopsOnError, singleTransaction: singleTransaction))
    }

    /// Saves the run as a task: named `taskName`, or asked for a name.
    func saveAsTask(named taskName: String? = nil) {
        do {
            guard let job = try taskJob(), let file else { return }
            let parent = closer.window?.sheetParent
            closer.close()
            if let taskName {
                app.tasks.save(TaskDefinition(name: taskName, job: job))
            } else {
                app.tasks.saveNew(job, suggestedName: "Run \(file.lastPathComponent)", over: parent)
            }
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

private struct RelationalRunScriptView: View {
    @Bindable var state: RelationalRunScriptState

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
                RelationalTransferProblem(text: state.problem)
                Spacer()
                switch state.phase {
                case .setup:
                    Button("Save as Task…") { state.saveAsTask() }
                        .disabled(!state.canSaveAsTask)
                        .help("Save this script to run again from Tasks, now or on a schedule")
                    Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                    Button("Run") { Task { await state.start() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(state.setupProblem != nil)
                case .running:
                    Button("Stop") { state.stop() }
                        .disabled(state.operation?.isStopping == true)
                        .help("Stop before the next \(state.runsBatches ? "batch" : "statement"); what ran is kept")
                    Button("Close") { state.closer.close() }
                        .help("Close this sheet: the script goes on running, in Operations")
                case .finished, .failed:
                    Button("Done") { state.closer.close() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
        .frame(minWidth: 620, minHeight: 480)
    }

    private var fileBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text").font(.system(size: 22, weight: .light)).foregroundStyle(Theme.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.file?.lastPathComponent ?? "Choose a SQL file to run")
                    .font(.db(14, .semibold)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    if let size = state.fileSize { Text(size.fileSize) }
                    Text("on \(state.targetDatabase.isEmpty ? "a database" : state.targetDatabase) of \(state.connection.name)")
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
                    SectionTitle("Run It On")
                    Picker("Database", selection: $state.createsDatabase) {
                        Text("A database").tag(false)
                        Text("A new database").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    if state.createsDatabase {
                        FieldRow("Named", width: 60) {
                            TextField("restored", text: $state.newDatabase).textFieldStyle(.roundedBorder).frame(width: 220)
                                .accessibilityLabel("The new database’s name")
                        }
                    } else {
                        FieldRow("Database", width: 60) {
                            RelationalTransferDatabasePicker(database: $state.database, names: state.databaseNames)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle(state.runsBatches ? "When a Batch Fails" : "When a Statement Fails")
                    Toggle("Stop at the first failure", isOn: $state.stopsOnError)
                    Toggle("Run everything in one transaction, taken back when it stops at a failure", isOn: $state.singleTransaction)
                    RelationalTransferNote(RelationalTransferChoices.choices(for: state.connection.kind).transactionNote
                        ?? "Without one transaction, each batch is kept as it runs. Statements that can’t run in a transaction (CREATE DATABASE, BACKUP, most ALTER DATABASE) need it off.")
                        .padding(.leading, 20)
                }
                .toggleStyle(.checkbox)
                Text(state.runsBatches
                     ? "The script runs a batch at a time on a connection of its own, as GO lines split it (GO 5 runs a batch five times). An error is shown at the script’s own line."
                     : "The script runs a statement at a time on a connection of its own. An error is shown at the script’s own line.")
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
                HStack(alignment: .firstTextBaseline) {
                    Text(headline).font(.db(13, .semibold)).foregroundStyle(headlineColor).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Toggle("Only failures", isOn: $state.showsOnlyProblems).toggleStyle(.checkbox).font(.db(12))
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
                }
                .font(.db(11.5))
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                List(state.shownEntries) { entry in
                    RelationalBatchRow(entry: entry).id(entry.id)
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
            if let summary = state.summary { return summary }
            let report = state.report
            let took = report.map { " in " + OperationsModel.Operation.duration($0.duration) } ?? ""
            if report?.wasStopped == true { return "Stopped: what ran was kept." }
            if state.entries.contains(where: \.endedTransaction) { return "The server ended the script’s transaction at a failure, so nothing was kept." }
            if state.failed > 0, state.stopsOnError {
                let line = state.entries.last(where: { $0.error != nil }).map { " at line \(($0.errorLine ?? $0.line).formatted())" } ?? ""
                return state.singleTransaction ? "It stopped at a failure\(line), and nothing was kept."
                    : "It stopped at a failure\(line). What ran before it was kept\(took)."
            }
            return state.failed > 0 ? "Done, with failures\(took)." : "Done\(took)."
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

/// One run of a batch: its line, then what it did or why it failed, and what it printed.
private struct RelationalBatchRow: View {
    let entry: RelationalRunScriptState.Entry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: entry.error != nil ? "xmark.octagon.fill" : "checkmark.circle")
                .foregroundStyle(entry.error != nil ? Theme.danger : Theme.success)
                .accessibilityLabel(entry.error != nil ? "Failed" : "Ran")
            Text("Line \((entry.error != nil ? entry.errorLine ?? entry.line : entry.line).formatted())")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).monospacedDigit().frame(width: 76, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                if let error = entry.error {
                    Text(error).font(.db(11.5)).foregroundStyle(Theme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(entry.summary.prefix(1).uppercased() + entry.summary.dropFirst()).font(.code(11.5))
                }
                if entry.repetition > 1 {
                    Text("Run \(entry.repetition.formatted()) of the batch").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                }
                ForEach(Array(entry.messages.prefix(3).enumerated()), id: \.offset) { _, message in
                    Text(message).font(.code(11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled).lineLimit(2)
                }
            }
        }
    }
}
