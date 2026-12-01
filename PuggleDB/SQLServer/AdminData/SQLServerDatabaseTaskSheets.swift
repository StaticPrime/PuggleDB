import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Connection ▸ Database Tasks ▸ Take Offline, Bring Online and Detach…: reviews of the T-SQL each runs, with the
/// database's state read first (who else is connected, what stands in the way of a detach), run from master; the
/// explorer lists the databases again afterwards.
@MainActor
enum SQLServerDatabaseTaskSheets {
    /// Take Offline: ends other connections at once (or fails while there are any), with the review saying how many there
    /// are now.
    static func takeOffline(_ database: String, connection: RelationalOpenConnection, controller: SQLServerWindowController?) {
        guard let session = connection.sqlServerSession else { return }
        Task {
            let status = try? await SQLServerDatabaseTasks.status(of: database, session: session)
            let others = status.map { $0.connections == 0 ? "No one else is connected to it now." : "\(SQLServerDataCount.count($0.connections, "other connection")) to it now." } ?? ""
            SQLServerDataReview.present(
                title: "Take “\(database)” offline?", message: "No one can use it until it’s brought online again. " + others, action: "Take Offline",
                destructive: true, connection: connection, database: "master", risk: .bulk,
                options: [RelationalChangeOption(id: "rollback", title: "End other connections at once, rolling back their work",
                                                 help: "Otherwise it fails at once while anyone is connected.", isOn: true)],
                over: controller?.presentingWindow,
                build: { choices in [SQLServerDatabaseTasks.takeOfflineSQL(database, connections: choices["rollback"] == false ? .noWait : .rollbackImmediate)] },
                perform: { choices in
                    try await SQLServerDatabaseTasks.takeOffline(database, connections: choices["rollback"] == false ? .noWait : .rollbackImmediate, session: session)
                },
                done: { Task { await listDatabasesAgain(connection) } })
        }
    }

    /// Bring Online.
    static func bringOnline(_ database: String, connection: RelationalOpenConnection, controller: SQLServerWindowController?) {
        guard let session = connection.sqlServerSession else { return }
        SQLServerDataReview.present(title: "Bring “\(database)” online?", message: "SQL Server opens it again, recovering it first when it needs to.",
                                    action: "Bring Online", connection: connection, database: "master", over: controller?.presentingWindow,
                                    build: { _ in [SQLServerDatabaseTasks.bringOnlineSQL(database)] },
                                    perform: { _ in try await SQLServerDatabaseTasks.bringOnline(database, session: session) },
                                    done: { Task { await listDatabasesAgain(connection) } })
    }

    /// Detach…: what stands in the way is read first (snapshots, replication, mirroring, an availability group); the
    /// detach drops other connections in the same batch, and updates statistics unless told not to.
    static func detach(_ database: String, connection: RelationalOpenConnection, controller: SQLServerWindowController?) {
        guard let session = connection.sqlServerSession else { return }
        Task {
            let status: SQLServerDatabaseTasks.Status
            do {
                status = try await SQLServerDatabaseTasks.status(of: database, session: session)
            } catch {
                tell("“\(database)” can’t be detached", SQLServerDataText.message(error), over: controller?.presentingWindow)
                return
            }
            let check = SQLServerDatabaseTasks.detachCheck(status, dropsConnections: true)
            let warning = check.isReady
                ? (status.connections > 0 ? "\(SQLServerDataCount.count(status.connections, "other connection")) to it end when it’s detached." : nil)
                : check.problems.joined(separator: " ")
            SQLServerDataReview.present(
                title: "Detach “\(database)”?", message: "It’s taken off the server; its files stay where they are, for Attach… to find again.",
                action: "Detach", destructive: true, connection: connection, database: "master", risk: .bulk, warning: warning,
                options: [
                    RelationalChangeOption(id: "drop", title: "Close other connections first", help: "In the same batch, so no one takes it in between.", isOn: true),
                    RelationalChangeOption(id: "statistics", title: "Update its statistics first", isOn: true),
                    RelationalChangeOption(id: "fullText", title: "Keep its full-text catalogs with it", isOn: true),
                ],
                over: controller?.presentingWindow,
                build: { choices in
                    let drops = choices["drop"] != false
                    guard SQLServerDatabaseTasks.detachCheck(status, dropsConnections: drops).isReady else { return [] }
                    return [SQLServerDatabaseTasks.detachSQL(database, dropsConnections: drops, updatesStatistics: choices["statistics"] != false,
                                                              keepsFullTextCatalogs: choices["fullText"] != false)]
                },
                perform: { choices in
                    try await SQLServerDatabaseTasks.detach(database, dropsConnections: choices["drop"] != false, updatesStatistics: choices["statistics"] != false,
                                                            keepsFullTextCatalogs: choices["fullText"] != false, session: session)
                },
                done: { Task { await listDatabasesAgain(connection) } })
        }
    }

    /// Has the explorer list the server's databases again (or, without a window, lists them on the connection).
    static func listDatabasesAgain(_ connection: RelationalOpenConnection) async {
        if let explorer = connection.dataWindowController?.explorer {
            explorer.noteDatabasesChanged(on: connection)
        } else {
            await connection.refreshDatabases()
        }
    }
}

/// Counts in words for the tools' sentences and status bars.
enum SQLServerDataCount {
    /// "1 backup", "12 backups".
    static func count(_ value: Int, _ singular: String, _ plural: String? = nil) -> String {
        value.formatted() + " " + (value == 1 ? singular : plural ?? singular + "s")
    }
}

// MARK: Attach

/// Connection ▸ Database Tasks ▸ Attach…: a detached database's primary data file (.mdf) on the server, read for the
/// database's name and its other files, each of which can be pointed elsewhere; the log can be made anew when it's gone.
@MainActor
@Observable
final class SQLServerAttachSheetModel {
    /// The sheet being shown, for the self-tests.
    static weak var shown: SQLServerAttachSheetModel?

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var controller: SQLServerWindowController?
    @ObservationIgnored weak var window: NSWindow?
    var primaryFile = ""
    private(set) var candidate: SQLServerDatabaseTasks.AttachCandidate?
    var name = ""
    var owner = ""
    var rebuildsLog = false
    /// Paths typed for the database's files, by file ID.
    var filePaths: [Int: String] = [:]
    private(set) var checks: [String: SQLServerPathCheck] = [:]
    private(set) var isReading = false
    private(set) var readProblem: String?
    private(set) var isRunning = false
    private(set) var failure: String?
    private(set) var isDone = false
    @ObservationIgnored var close: () -> Void = {}

    init(connection: RelationalOpenConnection, controller: SQLServerWindowController?) {
        self.connection = connection
        self.controller = controller
    }

    @discardableResult
    static func present(connection: RelationalOpenConnection, controller: SQLServerWindowController?) -> SQLServerAttachSheetModel {
        let model = SQLServerAttachSheetModel(connection: connection, controller: controller)
        shown = model
        RelationalSheet.present("Attach Database", over: controller?.presentingWindow) { closer in
            model.close = { [weak model] in
                closer.close()
                if SQLServerAttachSheetModel.shown === model { SQLServerAttachSheetModel.shown = nil }
            }
            DispatchQueue.main.async { model.window = closer.window }
            return SQLServerAttachSheet(model: model)
        }
        return model
    }

    /// Choose…: the primary data file, in the server folder browser.
    func choosePrimaryFile() {
        SQLServerFolderBrowserModel.present(connection: connection, purpose: .attach, mode: .files(multiple: false, extensions: ["mdf"]),
                                            title: "Choose the Primary Data File", startingAt: primaryFile.isEmpty ? nil : primaryFile,
                                            over: window ?? controller?.presentingWindow) { [weak self] paths in
            guard let self, let path = paths.first else { return }
            primaryFile = path
            Task { await self.readPrimaryFile() }
        }
    }

    /// Reads the primary file for the database's name and files, then checks each file is on the server.
    func readPrimaryFile() async {
        guard let session = connection.sqlServerSession, !primaryFile.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        isReading = true
        defer { isReading = false }
        do {
            let found = try await SQLServerDatabaseTasks.primaryFile(primaryFile.trimmingCharacters(in: .whitespaces), session: session)
            candidate = found
            readProblem = nil
            name = found.database ?? SQLServerServerPath.baseName(SQLServerServerPath.lastComponent(primaryFile))
            filePaths = Dictionary(found.files.map { ($0.fileID, $0.path) }, uniquingKeysWith: { first, _ in first })
            await checkFiles()
        } catch {
            if connection.noteFailure(error) { return }
            candidate = nil
            readProblem = SQLServerDataText.message(error)
        }
    }

    /// Checks every file's path on the server.
    func checkFiles() async {
        guard let session = connection.sqlServerSession else { return }
        var found: [String: SQLServerPathCheck] = [:]
        for path in files {
            if let check = try? await SQLServerServerFiles.check(path, session: session) { found[path] = check }
        }
        checks = found
    }

    /// The files attached, the primary one first (without the log when it's made anew).
    var files: [String] {
        (candidate?.files ?? []).filter { !(rebuildsLog && $0.isLog) }.map { filePaths[$0.fileID] ?? $0.path }
    }

    var statements: [String] {
        guard candidate != nil else { return [] }
        return SQLServerDatabaseTasks.attachSQL(name.trimmingCharacters(in: .whitespaces), files: files,
                                                owner: owner.trimmingCharacters(in: .whitespaces).isEmpty ? nil : owner.trimmingCharacters(in: .whitespaces),
                                                rebuildsLog: rebuildsLog)
    }

    var problems: [String] {
        guard candidate != nil else { return [readProblem ?? "Choose the database’s primary data file (.mdf) on the server."] }
        return SQLServerDatabaseTasks.attachProblems(name, files: files, existingDatabases: (connection.databases ?? []).map(\.name), checks: checks)
    }

    /// Attaches the database (asking first on a production connection), then lists the databases again.
    func run() async {
        guard problems.isEmpty, !isRunning, let session = connection.sqlServerSession else { return }
        if connection.isProduction, let controller {
            guard await controller.confirm(.edit, on: connection, title: "Attach “\(name)”?", message: "This connection is a production server.",
                                           action: "Attach") else { return }
        }
        isRunning = true
        failure = nil
        defer { isRunning = false }
        do {
            try await SQLServerDatabaseTasks.attach(name.trimmingCharacters(in: .whitespaces), files: files,
                                                    owner: owner.trimmingCharacters(in: .whitespaces).isEmpty ? nil : owner, rebuildsLog: rebuildsLog,
                                                    session: session)
            isDone = true
            await SQLServerDatabaseTaskSheets.listDatabasesAgain(connection)
        } catch {
            failure = SQLServerDataText.message(error)
            _ = connection.noteFailure(error)
        }
    }
}

struct SQLServerAttachSheet: View {
    @Bindable var model: SQLServerAttachSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Attach a Database").font(.db(15, .bold))
                Text("A detached database’s files on the server, “\(model.connection.name)”, made a database again.")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                FieldRow("Primary file", width: 90) {
                    TextField("/var/opt/mssql/data/shop.mdf", text: $model.primaryFile)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11.5))
                        .onSubmit { Task { await model.readPrimaryFile() } }
                        .accessibilityLabel("Primary data file on the server")
                    Button("Choose…") { model.choosePrimaryFile() }
                    if model.isReading { ProgressView().controlSize(.small) }
                }
                if model.candidate != nil {
                    FieldRow("Attach as", width: 90) { TextField("Database", text: $model.name).textFieldStyle(.roundedBorder) }
                    FieldRow("Owner", width: 90) { TextField("The login attaching it", text: $model.owner).textFieldStyle(.roundedBorder) }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Its Files").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                        ForEach(model.candidate?.files ?? []) { file in
                            HStack(spacing: 6) {
                                Image(systemName: file.isLog ? "doc.text" : "cylinder").foregroundStyle(Theme.accent).frame(width: 16)
                                Text(file.logicalName).font(.code(11.5)).frame(width: 120, alignment: .leading).lineLimit(1)
                                TextField("Path", text: Binding(get: { model.filePaths[file.fileID] ?? file.path },
                                                                set: { model.filePaths[file.fileID] = $0 }))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.code(11))
                                    .onSubmit { Task { await model.checkFiles() } }
                                    .disabled(model.rebuildsLog && file.isLog)
                                    .accessibilityLabel("Where \(file.logicalName) is")
                                let path = model.filePaths[file.fileID] ?? file.path
                                if let check = model.checks[path] {
                                    Image(systemName: check.isFile ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .foregroundStyle(check.isFile ? Theme.success : Theme.warning)
                                        .help(check.isFile ? "It’s on the server" : "It isn’t on the server")
                                        .accessibilityLabel(check.isFile ? "Found" : "Not found")
                                }
                            }
                        }
                    }
                    Toggle("Make a new log (the old one is gone, and the database was shut down cleanly)", isOn: $model.rebuildsLog)
                        .toggleStyle(.checkbox)
                }
                SQLServerDataSQLBox(sql: model.statements.joined(separator: "\n"), syntax: model.connection.dataSyntax, width: 584)
                if !model.isDone { SQLServerDataProblems(problems: model.problems) }
                if let failure = model.failure { SQLServerDataFailure(text: failure) }
                if model.isDone { SQLServerDataSuccess(text: "“\(model.name)” was attached.") }
            }
            .font(.db(12))
            .padding(18)
            .disabled(model.isRunning || model.isDone)
            Divider()
            HStack {
                Spacer()
                if model.isRunning { ProgressView().controlSize(.small) }
                if model.isDone {
                    Button("Done") { model.close() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction).disabled(model.isRunning)
                    Button("Attach") { Task { await model.run() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.problems.isEmpty || model.isRunning)
                }
            }
            .padding(14)
        }
        .frame(width: 620)
    }
}

// MARK: Shrink

/// Connection ▸ Database Tasks ▸ Shrink…: the database, or one of its files, made smaller, with the space each file
/// holds and uses, the warning about fragmentation, and the server's progress while it runs.
@MainActor
@Observable
final class SQLServerShrinkSheetModel {
    enum Target: String, CaseIterable, Identifiable {
        case database = "The Database"
        case file = "One File"
        var id: Self { self }
    }

    enum FileAction: String, CaseIterable, Identifiable {
        case release
        case reorganize
        case empty
        var id: Self { self }
    }

    /// The sheet being shown, for the self-tests.
    static weak var shown: SQLServerShrinkSheetModel?

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var controller: SQLServerWindowController?
    var target: Target = .database
    private(set) var files: [SQLServerDatabaseTasks.FileSpace] = []
    private(set) var loadProblem: String?
    /// The database: move pages and leave this much free (else only give back the free space at the files' ends).
    var reorganizes = true
    var freePercent = 10
    var fileID: Int? {
        didSet { suggestTarget() }
    }
    var fileAction: FileAction = .release
    var targetMegabytes = 0
    var waitsAtLowPriority = false
    var lowPriority: SQLServerDatabaseTasks.LowPriorityWait = .giveUp
    private(set) var isRunning = false
    private(set) var progress: SQLServerDatabaseTasks.Progress?
    private(set) var failure: String?
    private(set) var isDone = false
    @ObservationIgnored var close: () -> Void = {}

    init(database: String, connection: RelationalOpenConnection, controller: SQLServerWindowController?) {
        self.database = database
        self.connection = connection
        self.controller = controller
    }

    @discardableResult
    static func present(database: String, connection: RelationalOpenConnection, controller: SQLServerWindowController?) -> SQLServerShrinkSheetModel {
        let model = SQLServerShrinkSheetModel(database: database, connection: connection, controller: controller)
        shown = model
        RelationalSheet.present("Shrink", over: controller?.presentingWindow) { closer in
            model.close = { [weak model] in
                closer.close()
                if SQLServerShrinkSheetModel.shown === model { SQLServerShrinkSheetModel.shown = nil }
            }
            return SQLServerShrinkSheet(model: model)
        }
        Task { await model.load() }
        return model
    }

    /// Reads the database's files and their space.
    func load() async {
        guard let session = connection.sqlServerSession else { return }
        do {
            files = try await SQLServerDatabaseTasks.fileSpace(in: database, session: session)
            loadProblem = nil
            if fileID == nil { fileID = files.first?.fileID }
        } catch {
            if connection.noteFailure(error) { return }
            loadProblem = SQLServerDataText.message(error)
        }
    }

    var file: SQLServerDatabaseTasks.FileSpace? { files.first { $0.fileID == fileID } }

    /// The smallest a file can be shrunk to: what it uses, in whole megabytes.
    var minimumMegabytes: Int {
        guard let used = file?.usedBytes else { return 0 }
        return Int((Double(used) / 1_048_576).rounded(.up))
    }

    private func suggestTarget() {
        targetMegabytes = minimumMegabytes
    }

    /// Space in the database, added up.
    var allocated: Int64 { files.reduce(0) { $0 + $1.sizeBytes } }
    var free: Int64 { files.reduce(0) { $0 + ($1.freeBytes ?? 0) } }

    var lowPriorityWait: SQLServerDatabaseTasks.LowPriorityWait? { waitsAtLowPriority ? lowPriority : nil }

    /// Whether the server waits at low priority while shrinking (SQL Server 2022 and later, Azure).
    var offersLowPriority: Bool {
        guard let server = connection.sqlServerInfo else { return false }
        return server.engineEdition.isCloud || server.majorVersion >= 16
    }

    var sql: String {
        switch target {
        case .database:
            return SQLServerDatabaseTasks.shrinkDatabaseSQL(database, freePercent: reorganizes ? freePercent : nil, truncateOnly: !reorganizes,
                                                            waitAtLowPriority: lowPriorityWait)
        case .file:
            guard let file else { return "" }
            let action: SQLServerDatabaseTasks.ShrinkAction = switch fileAction {
            case .release: .releaseUnusedSpace
            case .reorganize: .reorganize(targetMegabytes: targetMegabytes)
            case .empty: .emptyFile
            }
            return SQLServerDatabaseTasks.shrinkFileSQL(file.name, action: action, waitAtLowPriority: lowPriorityWait)
        }
    }

    var problems: [String] {
        var found: [String] = []
        if let loadProblem { found.append(loadProblem) }
        if target == .file, file == nil { found.append("Choose the file to shrink.") }
        if target == .file, fileAction == .reorganize, targetMegabytes < minimumMegabytes {
            found.append("The file holds \(minimumMegabytes) MB: it can’t be shrunk smaller than that.")
        }
        if let server = connection.sqlServerInfo, let problem = SQLServerDatabaseTasks.shrinkProblem(waitAtLowPriority: lowPriorityWait, server: server) {
            found.append(problem)
        }
        return found
    }

    /// Shrinks on a connection of its own, reading its progress from the server every second meanwhile.
    func run() async {
        guard problems.isEmpty, !isRunning, let session = connection.sqlServerSession else { return }
        if connection.isProduction, let controller {
            guard await controller.confirm(.bulk, on: connection, title: "Shrink “\(database)”?", message: SQLServerDatabaseTasks.shrinkWarning,
                                           action: "Shrink") else { return }
        }
        isRunning = true
        failure = nil
        progress = nil
        defer { isRunning = false }
        let sql = sql
        do {
            let own = try await session.openConnection(database: database)
            let processID = own.processID
            let poll = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    if let read = try? await SQLServerDatabaseTasks.progress(ofProcess: processID, session: session) { self?.progress = read }
                }
            }
            var errors: [RelationalMessage] = []
            do {
                for try await event in own.run(sql, parameters: [], options: RelationalExecuteOptions(timeout: .seconds(604_800))) {
                    if case .message(let message) = event, message.severity == .error { errors.append(message) }
                }
            } catch {
                poll.cancel()
                await own.close()
                throw error
            }
            poll.cancel()
            await own.close()
            if !errors.isEmpty {
                failure = "SQL Server didn’t finish shrinking: " + errors.map(\.message).joined(separator: " ")
                return
            }
            isDone = true
            await load()
        } catch {
            if connection.noteFailure(error) { return }
            failure = SQLServerDataText.message(error)
        }
    }

    var progressText: String {
        guard let progress else { return "Shrinking…" }
        var text = "Shrinking… " + progress.percent.formatted(.number.precision(.fractionLength(0...1))) + "%"
        if let remaining = progress.remainingSeconds { text += ", about " + SQLServerDataTime.duration(Int(remaining)) + " left" }
        return text
    }
}

struct SQLServerShrinkSheet: View {
    @Bindable var model: SQLServerShrinkSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Shrink “\(model.database)”").font(.db(15, .bold))
                Text("Allocated \(SQLServerDataText.megabytes(model.allocated)), of which \(SQLServerDataText.megabytes(model.free)) is free.")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                Picker("Shrink", selection: $model.target) {
                    ForEach(SQLServerShrinkSheetModel.Target.allCases) { target in Text(target.rawValue).tag(target) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                switch model.target {
                case .database: databaseFields
                case .file: fileFields
                }
                if model.offersLowPriority {
                    HStack {
                        Toggle("Wait for its locks at low priority, then", isOn: $model.waitsAtLowPriority)
                        Picker("Then", selection: $model.lowPriority) {
                            Text("give up").tag(SQLServerDatabaseTasks.LowPriorityWait.giveUp)
                            Text("end what blocks it").tag(SQLServerDatabaseTasks.LowPriorityWait.endBlockers)
                        }
                        .labelsHidden()
                        .fixedSize()
                        .disabled(!model.waitsAtLowPriority)
                    }
                }
                Label(SQLServerDatabaseTasks.shrinkWarning, systemImage: "exclamationmark.triangle")
                    .font(.db(11.5)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
                SQLServerDataSQLBox(sql: model.sql, syntax: model.connection.dataSyntax, width: 544)
                if !model.isDone { SQLServerDataProblems(problems: model.problems) }
                if model.isRunning { SQLServerDataProgress(text: model.progressText, fraction: model.progress.map { $0.percent / 100 }) }
                if let failure = model.failure { SQLServerDataFailure(text: failure) }
                if model.isDone {
                    SQLServerDataSuccess(text: "Shrunk. “\(model.database)” now has \(SQLServerDataText.megabytes(model.allocated)) allocated, \(SQLServerDataText.megabytes(model.free)) of it free.")
                }
            }
            .toggleStyle(.checkbox)
            .font(.db(12))
            .padding(18)
            .disabled(model.isRunning || model.isDone)
            Divider()
            HStack {
                Spacer()
                if model.isDone {
                    Button("Done") { model.close() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction).disabled(model.isRunning)
                    Button("Shrink") { Task { await model.run() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.problems.isEmpty || model.isRunning)
                }
            }
            .padding(14)
        }
        .frame(width: 580)
    }

    private var databaseFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("How", selection: $model.reorganizes) {
                Text("Move pages toward the start of each file, then give back the space after them").tag(true)
                Text("Only give back the free space at the files’ ends, moving nothing").tag(false)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if model.reorganizes {
                HStack {
                    Text("Leave")
                    TextField("10", value: $model.freePercent, format: .number).textFieldStyle(.roundedBorder).frame(width: 50)
                        .accessibilityLabel("Percent left free")
                    Text("% of each file free")
                }
                .padding(.leading, 20)
            }
        }
    }

    private var fileFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("File", selection: $model.fileID) {
                ForEach(model.files) { file in
                    Text("\(file.name) (\(file.isLog ? "log" : file.fileGroup ?? "data")): \(SQLServerDataText.megabytes(file.sizeBytes)), \(SQLServerDataText.megabytes(file.freeBytes)) free")
                        .tag(Optional(file.fileID))
                }
            }
            .fixedSize()
            Picker("Action", selection: $model.fileAction) {
                Text("Give back the free space at its end").tag(SQLServerShrinkSheetModel.FileAction.release)
                Text("Move its pages, then shrink it to a size").tag(SQLServerShrinkSheetModel.FileAction.reorganize)
                Text("Move everything to the filegroup’s other files, to remove it after").tag(SQLServerShrinkSheetModel.FileAction.empty)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if model.fileAction == .reorganize {
                HStack {
                    Text("Shrink it to")
                    TextField("MB", value: $model.targetMegabytes, format: .number).textFieldStyle(.roundedBorder).frame(width: 80)
                        .accessibilityLabel("Size in megabytes")
                    Text("MB (at least \(model.minimumMegabytes) MB)").foregroundStyle(Theme.textSecondary)
                }
                .padding(.leading, 20)
            }
        }
    }
}
