import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Maintenance tab of one database: SQLite's checks (integrity, quick and foreign key checks, of the database or one
/// table), what it does to the file (VACUUM, ANALYZE, REINDEX, PRAGMA optimize, an incremental VACUUM, each shown as SQL
/// first, and a WAL checkpoint), and copies of the database in another file (`SQLiteBackup`: SQLite's backup API, or
/// VACUUM INTO). The checks and copies only read, so they run on a read-only connection too.
@Observable
final class SQLiteMaintenanceModel: SQLiteTool {
    /// What the last check found.
    enum Finding: Equatable {
        case check(SQLiteMaintenance.Check, table: String?, SQLiteMaintenance.CheckResult)
        case foreignKeys(table: String?, SQLiteMaintenance.ForeignKeyCheckResult)
    }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// The database's journal mode, auto vacuum and free pages, for what the tab offers; nil until read.
    private(set) var properties: SQLiteDatabaseProperties?
    private(set) var problem: String?
    /// What's running now: "Integrity Check", "Backup".
    private(set) var running: String?
    private(set) var finding: Finding?
    var notice: (text: String, isError: Bool)?
    var checkpointMode: SQLiteMaintenance.CheckpointMode = .passive
    var backupMethod: SQLiteBackup.Method = .backup
    /// How far a copy has come, from 0 to 1, while one is made.
    private(set) var backupProgress: Double?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    var tabTitle: String { SQLiteToolKind.maintenance.title }
    var tabSymbol: String { SQLiteToolKind.maintenance.symbol }
    var tabIdentity: String? { SQLiteToolKind.maintenance.identity(database: database) }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLiteMaintenanceView(model: self)) }

    func refresh() {
        loadTask?.cancel()
        loadTask = Task { await load() }
    }

    func close() {
        task?.cancel()
        loadTask?.cancel()
    }

    /// Reads what the tab offers by: the journal mode, auto vacuum and the free pages; whether it did.
    @discardableResult
    func load() async -> Bool {
        guard let session else {
            problem = notConnected
            return false
        }
        do {
            properties = try await SQLiteProperties.read(schema: database, session: session)
            problem = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            connection.noteFailure(error)
            problem = error.localizedDescription
            return false
        }
    }

    var isRunning: Bool { running != nil }

    /// Why what changes the file can't run here; nil when it can.
    var changeRefusal: String? {
        if connection.isReadOnly { return "The connection opens the file read-only: the checks and copies work, and nothing changes the file." }
        if properties?.isReadOnly == true { return "SQLite opened \(database) read-only: the checks and copies work, and nothing changes the file." }
        return nil
    }

    var isWAL: Bool { properties?.journalMode.uppercased() == "WAL" }

    var isIncrementalVacuum: Bool { properties?.autoVacuum.uppercased() == "INCREMENTAL" }

    // MARK: Checks

    /// Runs a check of the database, or of one table and its indexes, and keeps what it found.
    func check(_ check: SQLiteMaintenance.Check, table: String? = nil) {
        start(check.displayName) { model, session in
            let result = try await SQLiteMaintenance.check(check, schema: model.database, table: table, session: session)
            model.finding = .check(check, table: table, result)
        }
    }

    /// Lists the rows whose foreign keys find no parent row, in the database or one table.
    func checkForeignKeys(table: String? = nil) {
        start("Foreign Key Check") { model, session in
            let result = try await SQLiteMaintenance.foreignKeyCheck(schema: model.database, table: table, session: session)
            model.finding = .foreignKeys(table: table, result)
        }
    }

    /// Copies the WAL's pages into the database file.
    func checkpoint() {
        let mode = checkpointMode
        start("Checkpoint") { model, session in
            let result = try await SQLiteMaintenance.checkpoint(mode, schema: model.database, session: session)
            model.notice = (result.summary, false)
            await model.load()
        }
    }

    /// Stops what's running.
    func stop() {
        task?.cancel()
    }

    /// Runs one thing at a time, on the connection's session, and says why it failed.
    private func start(_ name: String, _ work: @escaping (SQLiteMaintenanceModel, any SQLiteSession) async throws -> Void) {
        guard !isRunning else { return }
        guard let session else {
            notice = (notConnected, true)
            return
        }
        running = name
        notice = nil
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.running = nil }
            do {
                try await work(self, session)
            } catch is CancellationError {
                self.notice = ("\(name) was stopped.", true)
            } catch {
                self.connection.noteFailure(error)
                self.notice = (error.localizedDescription, true)
            }
        }
    }

    /// Waits for what's running to end, for the self-tests.
    func waitUntilDone() async {
        await task?.value
    }

    // MARK: Changes to the file

    /// Shows an operation's statement, then runs it and reads the database again.
    func perform(_ operation: SQLiteMaintenance.Operation) {
        guard changeRefusal == nil, let review = review(of: operation) else { return }
        review.present(over: hostWindow)
    }

    /// The review of an operation; nil when the connection isn't open.
    func review(of operation: SQLiteMaintenance.Operation) -> RelationalChangeState? {
        let schema = database
        guard let runner = SQLiteToolChangeRunner(connection, perform: { session in
            try await SQLiteMaintenance.run(operation, schema: schema, session: session)
        }) else { return nil }
        let words = Self.words(for: operation, in: schema)
        let change = RelationalChange(statements: [SQLiteMaintenance.statement(operation, schema: schema)], mode: .eachOnItsOwn, database: schema)
        let review = RelationalChangeState(title: words.title, message: words.message, actionTitle: words.action, connection: runner, change: change,
                                           notes: words.notes)
        let before = properties
        review.onDone = { [weak self] in
            guard let self else { return }
            Task {
                await self.load()
                self.notice = (Self.doneSentence(for: operation, before: before, after: self.properties), false)
            }
        }
        return review
    }

    /// What a review says about an operation.
    static func words(for operation: SQLiteMaintenance.Operation, in schema: String) -> (title: String, message: String, action: String, notes: [String]) {
        switch operation {
        case .vacuum:
            ("Vacuum \(schema)?", "VACUUM rebuilds the database file without its free pages, each table’s pages together.", "Vacuum",
             ["It needs room for a copy of the database while it works, and every other connection to the file waits until it’s done."])
        case .analyze(let target):
            ("Analyze \(name(of: target, in: schema))?", "ANALYZE gathers statistics on indexes, which SQLite’s query planner uses to choose them.",
             "Analyze", [])
        case .reindex(let target):
            ("Rebuild the Indexes of \(name(of: target, in: schema))?", "REINDEX rebuilds indexes from their tables: after a collation’s order "
                + "changed, or to mend an index.", "Rebuild", target == .database ? ["Without a table, SQLite rebuilds the indexes of every database "
                + "of the connection, attached ones too."] : [])
        case .optimize:
            ("Optimize \(schema)?", "PRAGMA optimize runs ANALYZE on the tables whose statistics are out of date, as SQLite advises now and then.",
             "Optimize", [])
        case .incrementalVacuum:
            ("Give Back \(schema)’s Free Pages?", "An incremental VACUUM gives the free pages back to the file system, so the file gets smaller.",
             "Give Back", [])
        }
    }

    private static func name(of target: SQLiteMaintenance.Target, in schema: String) -> String {
        switch target {
        case .database: schema
        case .table(let table): table
        case .index(let index): index
        }
    }

    /// What the notice says when an operation is done: how the file's size changed, for a VACUUM.
    static func doneSentence(for operation: SQLiteMaintenance.Operation, before: SQLiteDatabaseProperties?, after: SQLiteDatabaseProperties?) -> String {
        switch operation {
        case .vacuum, .incrementalVacuum:
            guard let before, let after else { return "\(operation.displayName) is done." }
            return "\(operation.displayName) is done: \(SQLiteToolText.bytes(before.size)) before, \(SQLiteToolText.bytes(after.size)) now."
        case .analyze: return "ANALYZE is done: SQLite’s query planner uses the new statistics from now on."
        case .reindex: return "REINDEX is done."
        case .optimize: return "PRAGMA optimize is done."
        }
    }

    // MARK: Tasks

    /// Why this database's maintenance and backups can't be tasks: temp lasts only as long as its connection.
    var taskRefusal: String? {
        database.lowercased() == "temp" ? "temp lasts only as long as its connection, so it can’t be a task’s." : nil
    }

    /// The database's file name without its extension, for task names: "Pug Shop".
    private var fileStem: String {
        let file = properties?.path.map { URL(fileURLWithPath: $0) } ?? (database.lowercased() == "main" ? connection.sqliteSession?.fileURL : nil)
        return file?.deletingPathExtension().lastPathComponent ?? database
    }

    /// Save as Task…: this database's integrity and foreign key checks, optimize and, in WAL mode, a checkpoint, as a
    /// task the Tasks window runs, schedules and edits.
    func saveMaintenanceTask() {
        guard taskRefusal == nil, let app = connection.workspace?.app else { return }
        let task = SQLiteMaintenanceTask(connectionID: connection.id, schemas: [database], checkpoint: isWAL ? .passive : nil)
        app.tasks.saveNew(.sqliteMaintenance(task), suggestedName: "Maintain \(fileStem)", over: hostWindow)
    }

    /// Save as Task… beside Back Up…: asks for the folder the copies go in, then saves a task writing one there, with
    /// the way of copying chosen, a file for each run, each checked once it's written.
    func chooseBackupTaskFolder() {
        guard taskRefusal == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder the task writes copies of \(database) to, each named “\(backupTaskFileName)” with the run’s date and time."
        RelationalTransferSheet.run(panel, over: hostWindow) { [weak self] folder in self?.saveBackupTask(in: folder) }
    }

    /// "Pug Shop backup.sqlite".
    var backupTaskFileName: String {
        let file = URL(fileURLWithPath: suggestedBackupName)
        return fileStem + " backup." + (file.pathExtension.isEmpty ? "sqlite" : file.pathExtension)
    }

    /// The backup task writing in `folder`.
    func backupTask(in folder: URL) throws -> SQLiteBackupTask {
        let location = try TaskLocation(url: folder.appendingPathComponent(backupTaskFileName), isFolder: false, bookmarksFolder: true)
        return SQLiteBackupTask(connectionID: connection.id, schema: database, method: backupMethod, destination: location)
    }

    private func saveBackupTask(in folder: URL) {
        guard let app = connection.workspace?.app else { return }
        do {
            app.tasks.saveNew(.sqliteBackup(try backupTask(in: folder)), suggestedName: "Back up \(fileStem)", over: hostWindow)
        } catch {
            notice = (OpenConnection.message(error), true)
        }
    }

    // MARK: Copies

    /// Back Up…: asks where to save a copy, then makes it.
    func chooseBackup() {
        guard !isRunning else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedBackupName
        panel.canCreateDirectories = true
        panel.message = "Choose where to save a copy of \(database), made with \(backupMethod == .backup ? "SQLite’s backup API" : "VACUUM INTO")."
        panel.prompt = "Back Up"
        let save: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.backUp(to: url)
        }
        if let hostWindow { panel.beginSheetModal(for: hostWindow, completionHandler: save) } else { save(panel.runModal()) }
    }

    /// "Pug Shop copy.sqlite", from the database's file.
    var suggestedBackupName: String {
        let file = properties?.path.map { URL(fileURLWithPath: $0) } ?? (database.lowercased() == "main" ? connection.sqliteSession?.fileURL : nil)
        guard let file else { return database + " copy.sqlite" }
        let stem = file.deletingPathExtension().lastPathComponent
        return stem + " copy" + (file.pathExtension.isEmpty ? ".sqlite" : "." + file.pathExtension)
    }

    /// Copies the database into a file, replacing a file there.
    func backUp(to url: URL) {
        let method = backupMethod
        backupProgress = 0
        start(method.displayName) { model, session in
            defer { model.backupProgress = nil }
            let size = try await SQLiteBackup.copy(model.database, to: url, method: method, session: session) { [weak model] share in
                Task { @MainActor in
                    if model?.backupProgress != nil { model?.backupProgress = share }
                }
            }
            model.notice = ("Saved a copy of \(model.database) as “\(url.lastPathComponent)” (\(SQLiteToolText.bytes(size))).", false)
        }
        if running == nil { backupProgress = nil }
    }
}

// MARK: The view

struct SQLiteMaintenanceView: View {
    @Bindable var model: SQLiteMaintenanceModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.database, tool: SQLiteToolKind.maintenance.title) {
                if let running = model.running {
                    ProgressView().controlSize(.small)
                    Text(running + "…").font(.db(11)).foregroundStyle(Theme.textSecondary)
                    Button("Stop") { model.stop() }.controlSize(.small)
                }
                Button("Save as Task…") { model.saveMaintenanceTask() }
                    .controlSize(.small)
                    .disabled(model.taskRefusal != nil)
                    .help(model.taskRefusal.map { "Can’t be a task: " + $0 } ?? "Run this database’s checks, statistics and checkpoint again from the Tasks window, now or on a schedule")
                BarButton(symbol: "arrow.clockwise", help: "Read the database’s journal mode and free pages again (⌘R)") { model.refresh() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let problem = model.problem { SQLiteToolNote(text: problem) }
                    checks
                    changes
                    copies
                }
                .padding(12)
            }
            .background(Theme.canvas)
        }
        .background(Theme.surface)
        .task { if model.properties == nil { await model.load() } }
    }

    private var checks: some View {
        SQLiteToolSection(title: "Checks", subtitle: "they read the file and change nothing") {
            HStack(spacing: 8) {
                ForEach(SQLiteMaintenance.Check.allCases) { check in
                    Button(check.displayName) { model.check(check) }
                }
                Button("Foreign Key Check") { model.checkForeignKeys() }
            }
            .disabled(model.isRunning)
            Text("An integrity check reads every page and compares each index with its table, which takes a while on a big database; a quick check "
                + "leaves the indexes out. The foreign key check lists the rows whose key finds no row to refer to, whether or not foreign keys are on.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            if let finding = model.finding { SQLiteFindingView(finding: finding, database: model.database) }
        }
    }

    private var changes: some View {
        SQLiteToolSection(title: "Maintenance", subtitle: "each shown as SQL before it runs") {
            if let refusal = model.changeRefusal { SQLiteToolNote(text: refusal, symbol: "lock.fill", color: Theme.warning) }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                action("VACUUM…", .vacuum, freeNote)
                action("ANALYZE…", .analyze(.database), "Gathers statistics on every table’s indexes for the query planner.")
                action("REINDEX…", .reindex(.database), "Rebuilds every index from its table.")
                action("Optimize…", .optimize, "Runs ANALYZE where statistics are out of date.")
                if model.isIncrementalVacuum {
                    action("Give Back…", .incrementalVacuum(pages: nil), "Gives the free pages back to the file system (auto vacuum is INCREMENTAL).")
                }
                if model.isWAL {
                    GridRow {
                        Button("Checkpoint") { model.checkpoint() }
                            .disabled(model.isRunning || model.changeRefusal != nil)
                        HStack(spacing: 6) {
                            Picker("Mode", selection: $model.checkpointMode) {
                                ForEach(SQLiteMaintenance.CheckpointMode.allCases) { Text($0.rawValue).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            Text("Copies the write-ahead log’s pages into the database file.").font(.db(11)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
        }
    }

    private var freeNote: String {
        guard let properties = model.properties else { return "Rebuilds the file without its free pages." }
        return "Rebuilds the file without its free pages: \(properties.freePages.formatted()) now (\(SQLiteToolText.bytes(properties.freeSize)))."
    }

    private func action(_ title: String, _ operation: SQLiteMaintenance.Operation, _ note: String) -> some View {
        GridRow {
            Button(title) { model.perform(operation) }
                .disabled(model.isRunning || model.changeRefusal != nil)
            Text(note).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var copies: some View {
        SQLiteToolSection(title: "Back Up", subtitle: "a copy of the database in another file") {
            HStack(spacing: 8) {
                Picker("Copy with", selection: $model.backupMethod) {
                    ForEach(SQLiteBackup.Method.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Button("Back Up…") { model.chooseBackup() }
                    .disabled(model.isRunning)
                Button("Save as Task…") { model.chooseBackupTaskFolder() }
                    .disabled(model.taskRefusal != nil)
                    .help("Make a copy again from the Tasks window, now or on a schedule, a file for each run")
                if let progress = model.backupProgress {
                    ProgressView(value: progress).frame(width: 120)
                }
            }
            Text(model.backupMethod == .backup
                ? "Copies every page as it is while the database stays in use, starting again if another app writes to it meanwhile."
                : "Makes a compacted copy without free pages, each table’s pages together; it may take longer.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What a check found: that all is well, each problem SQLite named, or each row whose foreign key finds no parent row.
struct SQLiteFindingView: View {
    let finding: SQLiteMaintenanceModel.Finding
    let database: String

    var body: some View {
        switch finding {
        case .check(let check, let table, let result):
            if result.isOK {
                SQLiteToolNote(text: "\(check.displayName) of \(table ?? database): no problems found.", symbol: "checkmark.circle.fill", color: Theme.success)
            } else {
                SQLiteToolNote(text: "\(check.displayName) of \(table ?? database) found \(SQLiteToolText.count(result.problems.count, "problem", "problems"))"
                    + (result.reachedLimit ? ", and stopped listing them there." : ":"), symbol: "exclamationmark.triangle.fill", color: Theme.warning)
                ScrollView {
                    Text(result.problems.joined(separator: "\n")).font(.code(11.5)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading).padding(8)
                }
                .frame(minHeight: 60, maxHeight: 220)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            }
        case .foreignKeys(let table, let result):
            if result.problems.isEmpty {
                SQLiteToolNote(text: "Foreign Key Check of \(table ?? database): every row finds the row it refers to.", symbol: "checkmark.circle.fill",
                               color: Theme.success)
            } else {
                SQLiteToolNote(text: "\(SQLiteToolText.count(result.problems.count, "row refers", "rows refer")) to rows that aren’t there"
                    + (result.reachedLimit ? ", and the list stops there." : ":"), symbol: "exclamationmark.triangle.fill", color: Theme.warning)
                Table(result.problems) {
                    TableColumn("Table") { problem in Text(problem.table).font(.db(12)) }
                    TableColumn("Row") { problem in Text(problem.rowID.map(String.init) ?? "—").font(.db(12)).monospacedDigit() }.width(70)
                    TableColumn("Refers to") { problem in Text(problem.parent).font(.db(12)) }
                    TableColumn("Key") { problem in
                        Text(problem.columns.joined(separator: ", ") + (problem.parentColumns.isEmpty ? "" : " → " + problem.parentColumns.joined(separator: ", ")))
                            .font(.db(12))
                    }
                    TableColumn("Values") { problem in Text(problem.values.map { $0 ?? "NULL" }.joined(separator: ", ")).font(.code(11.5)) }
                }
                .frame(minHeight: 120, idealHeight: min(CGFloat(result.problems.count) * 24 + 32, 300))
            }
        }
    }
}
