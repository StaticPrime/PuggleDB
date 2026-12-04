import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Connection ▸ Restore Database…: a database restored from the server's backup history or from backup files on the
/// server, to the newest point the backups reach or to a moment in the log, as SQL Server needs it: the plan of
/// backups (a full backup, maybe a differential, the log backups that continue from it, and a tail-log backup when
/// restoring over the database itself), each with why it's there; the database's files moved where this server keeps
/// them; the state it's left in; and other connections closed in the same batch as the first step, with the database
/// opened to everyone again whatever happens. Times are the server's.
@MainActor
@Observable
final class SQLServerRestoreSheetModel {
    enum Page: String, CaseIterable, Identifiable {
        case general = "General"
        case files = "Files"
        case options = "Options"
        var id: Self { self }
    }

    /// Where the backups come from.
    enum Source: String, CaseIterable, Identifiable {
        /// msdb's history of the server's own backups.
        case history
        /// Backup files on the server, read with RESTORE HEADERONLY (backups from another server, say).
        case files
        var id: Self { self }
    }

    /// The point restored to.
    enum PointChoice: String, CaseIterable, Identifiable {
        case latest
        case time
        var id: Self { self }
    }

    /// The sheet being shown, for the self-tests.
    static weak var shown: SQLServerRestoreSheetModel?

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var controller: SQLServerWindowController?
    @ObservationIgnored weak var window: NSWindow?
    var page: Page = .general
    var source: Source = .history {
        didSet { if source != oldValue { Task { await loadSets() } } }
    }
    /// The database whose history is read, kept by its scalars: choosing the other of two whose names differ only in
    /// how an accent is written (which a binary collation keeps apart) is a change, which views see too (`String`'s
    /// `==` takes the two for one, so a change between them as text isn't one Observation passes on); its history is
    /// read, and the target follows it.
    var historyDatabaseName: ScalarName {
        didSet {
            guard historyDatabaseName != oldValue else { return }
            if targetFollowsSource { setTarget(historyDatabase) }
            Task { await loadSets() }
        }
    }
    /// The database whose history is read, as written.
    var historyDatabase: String {
        get { historyDatabaseName.text }
        set { historyDatabaseName = ScalarName(newValue) }
    }
    /// The backup files read, in the order added.
    private(set) var backupFiles: [String] = []
    var selectedFile: String?
    private(set) var sets: [SQLServerBackupSet] = [] {
        didSet { replan() }
    }
    /// Files that couldn't be read, or striped backups with files missing.
    private(set) var fileProblems: [String] = []
    private(set) var isLoading = false
    private(set) var loadProblem: String?
    /// The database restored into.
    var target: String {
        didSet { if !ScalarName.same(target, oldValue) { replan(); suggestTailLog() } }
    }
    @ObservationIgnored private var targetFollowsSource = true
    var pointChoice: PointChoice = .latest {
        didSet { replan() }
    }
    /// The moment restored to, in the server's time.
    var pointTime = Date() {
        didSet { replan() }
    }
    var takesTailLog = false {
        didSet { replan() }
    }
    var tailLogPath = "" {
        didSet { replan() }
    }
    var tailNoTruncate = false {
        didSet { replan() }
    }
    /// The plan of backups for the choices made.
    private(set) var plan = SQLServerRestorePlan(sourceDatabase: "", point: .latest)
    /// The backups on a time line.
    private(set) var timeline = SQLServerRestoreTimeline()
    var selectedStep: String?
    /// What the restored database's source is on this server, when it's there (for the tail-log backup).
    private(set) var sourceFacts: SQLServerDatabaseBackupFacts?
    /// The database files the plan's first backup holds.
    private(set) var filesInBackup: [SQLServerBackupFile] = []
    @ObservationIgnored private var filesForSet: String?
    private(set) var filesProblem: String?
    var relocatesAll = false
    var dataFolder = ""
    var logFolder = ""
    /// Paths typed for the backup's files, by logical name.
    var editedMoves: [String: String] = [:]
    var replaces = false
    var recovery: SQLServerRestoreTask.Recovery = .recovery
    var standbyFile = ""
    var keepsReplication = false
    var restrictsAccess = false
    var checksum = false
    var continuesAfterError = false
    var closesConnections = true
    private(set) var clock: SQLServerServerClock?
    private(set) var folders: SQLServerServerFolders?
    private(set) var isRunning = false
    private(set) var progress: SQLServerRestoreProgress?
    private(set) var result: SQLServerRestoreResult?
    private(set) var failure: String?
    @ObservationIgnored var close: () -> Void = {}

    init(connection: RelationalOpenConnection, database: String, controller: SQLServerWindowController?) {
        self.connection = connection
        historyDatabaseName = ScalarName(database)
        target = database
        self.controller = controller
    }

    /// Shows the sheet over the window: the history of `database`, or (with `files`) those backup files.
    @discardableResult
    static func present(connection: RelationalOpenConnection, database: String, files: [String] = [], point: Date? = nil,
                        controller: SQLServerWindowController?) -> SQLServerRestoreSheetModel {
        let model = SQLServerRestoreSheetModel(connection: connection, database: database, controller: controller)
        shown = model
        if !files.isEmpty {
            model.backupFiles = files
            model.source = .files
        }
        if let point {
            model.pointChoice = .time
            model.pointTime = point
        }
        RelationalSheet.present("Restore Database", over: controller?.presentingWindow, resizable: true) { closer in
            model.close = { [weak model] in
                closer.close()
                if SQLServerRestoreSheetModel.shown === model { SQLServerRestoreSheetModel.shown = nil }
            }
            DispatchQueue.main.async { model.window = closer.window }
            return SQLServerRestoreSheet(model: model)
        }
        Task { await model.start() }
        return model
    }

    var server: SQLServerServerInfo? { connection.sqlServerInfo }

    /// The server's time zone, which every time in the sheet is in.
    var zone: TimeZone { clock?.timeZone ?? .current }

    /// The databases whose history can be read, with the one chosen among them (`databaseChoices`).
    var databaseNames: [String] {
        let names = (connection.databases ?? []).map(\.name).filter { $0.caseInsensitiveCompare("tempdb") != .orderedSame }
        return connection.databaseChoices(names, keeping: historyDatabase)
    }

    // MARK: Loading

    /// Reads the server's clock and folders, then the backups.
    func start() async {
        do {
            clock = try await connection.readServerClock()
            folders = try await connection.readServerFolders()
            if let folders {
                dataFolder = folders.data
                logFolder = folders.log
            }
        } catch {
            if connection.noteFailure(error) { return }
            loadProblem = SQLServerDataText.message(error)
        }
        await loadSets()
    }

    /// Reads the backups from msdb's history or from the files.
    func loadSets() async {
        guard let session = connection.sqlServerSession else { return }
        isLoading = true
        defer { isLoading = false }
        let source = source
        do {
            switch source {
            case .history:
                let database = historyDatabase
                let found = try await SQLServerBackupHistory.backups(of: database, clock: clock, session: session)
                guard source == self.source, ScalarName.same(database, historyDatabase) else { return }
                fileProblems = []
                sets = found
            case .files:
                let devices = backupFiles.map { SQLServerBackupDevice($0) }
                guard !devices.isEmpty else {
                    sets = []
                    fileProblems = []
                    loadProblem = nil
                    return
                }
                let reading = try await SQLServerBackupHistory.read(devices, clock: clock, session: session)
                guard source == self.source else { return }
                fileProblems = reading.problems
                sets = reading.sets
                if targetFollowsSource, !plan.sourceDatabase.isEmpty { setTarget(plan.sourceDatabase) }
            }
            loadProblem = nil
            if pointChoice == .time, let range = plan.restorableRange, !range.contains(pointTime) { pointTime = range.upperBound }
        } catch {
            if connection.noteFailure(error) { return }
            sets = []
            loadProblem = SQLServerDataText.message(error)
        }
        await loadSourceFacts()
    }

    /// Reads the source database's facts when it's on this server, for the tail-log backup.
    private func loadSourceFacts() async {
        guard let session = connection.sqlServerSession else { return }
        let name = plan.sourceDatabase
        guard !name.isEmpty, isOnServer(name) else {
            sourceFacts = nil
            suggestTailLog()
            return
        }
        sourceFacts = try? await SQLServerBackup.facts(for: name, session: session)
        suggestTailLog()
    }

    /// A tail-log backup is suggested when restoring over the database itself, online and keeping a log: it keeps the
    /// changes since the newest log backup.
    private func suggestTailLog() {
        let overItself = connection.isSameDatabase(target, plan.sourceDatabase)
        let keepsLog = sourceFacts.map { $0.state.uppercased() == "ONLINE" && $0.recoveryModel.uppercased() != "SIMPLE" && $0.hasLogChain } ?? false
        takesTailLog = overItself && keepsLog
        if takesTailLog, tailLogPath.isEmpty, let folders {
            let clock = clock ?? SQLServerServerClock(now: Date())
            let name = SQLServerBackupFileName.render("{database}_tail_{date}_{time}.trn", database: plan.sourceDatabase, kind: .log, at: clock.now, clock: clock)
            tailLogPath = SQLServerServerPath.join(SQLServerFolderMemory.shared.startingFolder(for: .backup, connection: connection.id, defaults: folders),
                                                   name, style: folders.style)
        }
    }

    /// Whether a tail-log backup can be taken: only of the database itself, online, keeping a log.
    var canTakeTailLog: Bool {
        connection.isSameDatabase(target, plan.sourceDatabase) && sourceFacts.map { $0.state.uppercased() == "ONLINE" && $0.recoveryModel.uppercased() != "SIMPLE" } == true
    }

    /// Sets the target without it stopping to follow the source.
    private func setTarget(_ name: String) {
        guard !ScalarName.same(target, name) else { return }
        let follows = targetFollowsSource
        target = name
        targetFollowsSource = follows
    }

    /// The target typed by the person: it stops following the source.
    func typeTarget(_ name: String) {
        targetFollowsSource = false
        target = name
    }

    // MARK: Files

    /// Add…: backup files on the server, chosen in the folder browser.
    func addFiles() {
        SQLServerFolderBrowserModel.present(connection: connection, purpose: .restore, mode: .files(multiple: true, extensions: []), title: "Restore From",
                                            startingAt: backupFiles.last, over: window ?? controller?.presentingWindow) { [weak self] paths in
            self?.add(paths)
        }
    }

    /// Adds backup files by path and reads them.
    func add(_ paths: [String]) {
        let new = paths.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !backupFiles.contains($0) }
        guard !new.isEmpty else { return }
        backupFiles += new
        if source != .files { source = .files } else { Task { await loadSets() } }
    }

    func removeFile() {
        guard let selectedFile else { return }
        backupFiles.removeAll { $0 == selectedFile }
        self.selectedFile = nil
        Task { await loadSets() }
    }

    // MARK: Planning

    /// The point the plan restores to.
    var point: SQLServerRestorePoint { pointChoice == .latest ? .latest : .time(pointTime) }

    /// The tail-log backup the plan takes, when chosen.
    var tailLog: SQLServerTailLogBackup? {
        guard takesTailLog, canTakeTailLog, !tailLogPath.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return SQLServerTailLogBackup(destination: SQLServerBackupDevice(tailLogPath.trimmingCharacters(in: .whitespaces)), noTruncate: tailNoTruncate)
    }

    /// Plans again from the backups and the choices, and reads the first backup's files when it changed.
    func replan() {
        let database = source == .history ? historyDatabase : nil
        plan = SQLServerRestorePlanner.plan(sets, database: database, server: server, to: point, tailLog: tailLog, timeZone: zone, locale: .current)
        timeline = SQLServerRestorePlanner.timeline(sets, database: database ?? (plan.sourceDatabase.isEmpty ? nil : plan.sourceDatabase), server: server)
        let base = plan.steps.first { !$0.isTailLog }?.backup
        if base?.id != filesForSet {
            filesForSet = base?.id
            Task { await loadFiles(of: base) }
        }
    }

    /// Reads the database files a backup holds (RESTORE FILELISTONLY).
    private func loadFiles(of set: SQLServerBackupSet?) async {
        guard let set, let session = connection.sqlServerSession else {
            filesInBackup = []
            return
        }
        do {
            let files = try await SQLServerBackupHistory.files(of: set, session: session)
            guard filesForSet == set.id else { return }
            filesInBackup = files
            filesProblem = nil
        } catch {
            guard filesForSet == set.id else { return }
            filesInBackup = []
            filesProblem = SQLServerDataText.message(error)
        }
    }

    /// Where the files go when nothing's typed for them: the server's default folders (or the ones chosen to relocate
    /// every file to), as SQL Server needs them.
    var suggestedMoves: [String: String] {
        guard var folders else { return [:] }
        if relocatesAll {
            if !dataFolder.trimmingCharacters(in: .whitespaces).isEmpty { folders.data = dataFolder.trimmingCharacters(in: .whitespaces) }
            if !logFolder.trimmingCharacters(in: .whitespaces).isEmpty { folders.log = logFolder.trimmingCharacters(in: .whitespaces) }
        }
        let moves = SQLServerRestore.fileMoves(for: filesInBackup, sourceDatabase: plan.sourceDatabase, targetDatabase: target, folders: folders,
                                               server: server, relocatesAll: relocatesAll)
        return Dictionary(moves.map { ($0.logicalName, $0.path) }, uniquingKeysWith: { first, _ in first })
    }

    /// Where a file goes: typed, else suggested, else where it was.
    func restorePath(of file: SQLServerBackupFile) -> String {
        editedMoves[file.logicalName] ?? suggestedMoves[file.logicalName] ?? file.physicalName
    }

    /// The WITH MOVE list: every file that doesn't keep its path.
    var fileMoves: [SQLServerRestoreTask.FileMove] {
        filesInBackup.filter(\.isPresent).compactMap { file in
            let path = restorePath(of: file)
            return path == file.physicalName ? nil : SQLServerRestoreTask.FileMove(logicalName: file.logicalName, path: path)
        }
    }

    /// The restore as chosen.
    var restoreOptions: SQLServerRestoreOptions {
        SQLServerRestoreOptions(targetDatabase: target, replaces: replaces, recovery: recovery, standbyFile: standbyFile.isEmpty ? nil : standbyFile,
                                fileMoves: fileMoves, closesConnections: closesConnections, keepsReplication: keepsReplication,
                                restrictsAccess: restrictsAccess, checksum: checksum, continuesAfterError: continuesAfterError)
    }

    /// Whether the target database is on the server already.
    var targetExists: Bool { isOnServer(target.trimmingCharacters(in: .whitespaces)) }

    /// Whether a database of this name is on the server, by its collation (`isSameDatabase`): under a binary one, of two
    /// names that differ only in capitals or in how an accent is written, only the one written alike.
    private func isOnServer(_ name: String) -> Bool {
        (connection.databases ?? []).contains { connection.isSameDatabase($0.name, name) }
    }

    /// Why the restore can't run as it's set, as sentences.
    var problems: [String] {
        guard let server else { return ["The connection isn’t connected."] }
        if isLoading { return [] }
        var found = SQLServerRestore.problems(plan, options: restoreOptions, server: server, targetExists: targetExists)
        if takesTailLog, canTakeTailLog, tailLog == nil { found.append("Choose where the tail-log backup goes on the server.") }
        return found
    }

    /// The script, when the plan can run.
    var script: SQLServerRestoreScript? {
        guard let server, let clock, problems.isEmpty else { return nil }
        return try? SQLServerRestore.script(plan, options: restoreOptions, server: server, clock: clock)
    }

    /// The T-SQL the sheet shows.
    var scriptText: String {
        script?.text ?? "-- The plan shows here once it can run."
    }

    /// The span the time line shows: the backups' restorable span, a little wider.
    var timelineRange: ClosedRange<Date>? {
        guard let range = plan.restorableRange ?? SQLServerRestorePlanner.plan(sets, database: source == .history ? historyDatabase : nil, server: server,
                                                                                to: .latest, timeZone: zone).restorableRange else { return nil }
        let span = max(range.upperBound.timeIntervalSince(range.lowerBound), 3600)
        return range.lowerBound.addingTimeInterval(-span * 0.04)...range.upperBound.addingTimeInterval(span * 0.04)
    }

    /// Restores to the newest point, or to `date` (snapped to a moment the backups can restore to).
    func choosePoint(_ date: Date?) {
        guard let date else {
            pointChoice = .latest
            return
        }
        pointTime = snapped(date)
        pointChoice = .time
    }

    /// The moment nearest `date` that the backups can restore to.
    func snapped(_ date: Date) -> Date {
        if timeline.canRestore(to: date) { return date }
        var candidates = timeline.fullBackups + timeline.differentialBackups
        for range in timeline.logCoverage { candidates += [range.lowerBound, range.upperBound] }
        return candidates.min { abs($0.timeIntervalSince(date)) < abs($1.timeIntervalSince(date)) } ?? date
    }

    // MARK: Running

    /// Restores (asking first, by typing the connection's name on a production one, when it replaces a database or
    /// the connection is a production one), showing each step's progress; then lists the server's databases again.
    func run() async {
        guard let script, !isRunning, let session = connection.sqlServerSession else { return }
        if connection.isProduction || targetExists, let controller {
            let message = targetExists
                ? "“\(target)” is replaced by what the backups hold: its changes since then are lost, and its connections are closed."
                : "This connection is a production server."
            guard await controller.confirm(.bulk, on: connection, title: "Restore “\(target)”?", message: message, action: "Restore") else { return }
        }
        isRunning = true
        failure = nil
        result = nil
        progress = SQLServerRestoreProgress(batch: 0, batchCount: script.batches.count, percent: 0, description: script.batches.first?.description ?? "")
        defer { isRunning = false }
        do {
            result = try await SQLServerRestore.run(script, session: session) { [weak self] step in
                Task { @MainActor in self?.progress = step }
            }
        } catch {
            failure = SQLServerDataText.message(error)
            if connection.noteFailure(error) { return }
        }
        await SQLServerDatabaseTaskSheets.listDatabasesAgain(connection)
        SQLServerBackupHistoryTabModel.refreshOpen(on: connection, database: target)
    }

    // MARK: Tasks

    /// The restore as a task: the plan's backup files, restored the same way (a test restore under a new name, say).
    var restoreTask: SQLServerRestoreTask? {
        guard plan.isRunnable else { return nil }
        var files: [String] = []
        for step in plan.steps where !step.isTailLog {
            for device in step.backup.devices.sorted(by: { $0.familySequence < $1.familySequence }) where !files.contains(device.path) {
                files.append(device.path)
            }
        }
        guard !files.isEmpty else { return nil }
        return SQLServerRestoreTask(connectionID: connection.id, backupFiles: files, targetDatabase: target, replaces: replaces, recovery: recovery,
                                    standbyFile: standbyFile.isEmpty ? nil : standbyFile, fileMoves: fileMoves, closesConnections: closesConnections,
                                    stopAt: pointChoice == .time ? pointTime : nil, relocatesFiles: true)
    }

    /// Save as Task…: the restore as a task in the Tasks window.
    func saveAsTask() {
        guard let task = restoreTask, let app = connection.workspace?.app else { return }
        app.tasks.saveNew(.sqlServerRestore(task), suggestedName: "Restore \(target)", over: window)
    }
}
