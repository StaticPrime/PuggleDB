import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Connection ▸ Back Up Database…: a database backed up in full, differentially or its log, to files on the server (or
/// URLs), with the media, verification, expiry, compression and encryption chosen, the exact BACKUP (and RESTORE
/// VERIFYONLY) shown before it runs, and its progress as the server reports it. Once it's done, the server's backup
/// history is read again to show the database's last backups. It can be saved as a task, or scheduled on the server as
/// a SQL Server Agent job.
@MainActor
@Observable
final class SQLServerBackupSheetModel {
    enum Page: String, CaseIterable, Identifiable {
        case general = "General"
        case media = "Media"
        case options = "Options"
        var id: Self { self }
    }

    /// What happens to the backups the files already hold.
    enum MediaChoice: String, CaseIterable, Identifiable {
        case append
        case overwrite
        case newMediaSet
        var id: Self { self }
    }

    /// When the backup may be overwritten.
    enum ExpirationChoice: String, CaseIterable, Identifiable {
        case never
        case afterDays
        case on
        var id: Self { self }
    }

    /// The sheet being shown, for the self-tests.
    static weak var shown: SQLServerBackupSheetModel?

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var controller: SQLServerWindowController?
    @ObservationIgnored weak var window: NSWindow?
    var page: Page = .general
    /// The database backed up, kept by its scalars: choosing the other of two whose names differ only in how an accent
    /// is written (which a binary collation keeps apart) is a change, which views see too (`String`'s `==` takes the
    /// two for one, so a change between them as text isn't one Observation passes on); its facts are read and the file
    /// follows it.
    var databaseName: ScalarName {
        didSet {
            guard databaseName != oldValue else { return }
            Task { await loadFacts() }
            suggestDestination()
        }
    }
    /// The database backed up, as written.
    var database: String {
        get { databaseName.text }
        set { databaseName = ScalarName(newValue) }
    }
    var kind: SQLServerBackupTask.Kind = .full {
        didSet {
            if kind == .differential { copyOnly = false }
            if kind != .log { leavesRestoring = false; noTruncate = false }
            suggestDestination()
        }
    }
    var copyOnly = false
    var destinations: [SQLServerBackupDevice] = []
    var selectedDestination: String?
    /// The destination is still the one the sheet suggested, so it follows the database and the kind.
    private(set) var destinationIsSuggested = true
    var media: MediaChoice = .append
    var mediaName = ""
    var mediaDescription = ""
    var verify = true
    var checksum = true
    var continuesAfterError = false
    var leavesRestoring = false
    var noTruncate = false
    var name = ""
    var setDescription = ""
    var expiration: ExpirationChoice = .never
    var retainDays = 14
    var expiresOn = Date().addingTimeInterval(30 * 86_400)
    var compression: SQLServerBackupTask.Compression = .serverDefault
    var algorithm: SQLServerBackupOptions.CompressionAlgorithm?
    var level: SQLServerBackupOptions.CompressionLevel?
    var encrypts = false
    var encryptionAlgorithm: SQLServerBackupOptions.Encryption.Algorithm = .aes256
    var encryptor = ""
    var usesAsymmetricKey = false
    private(set) var facts: SQLServerDatabaseBackupFacts?
    private(set) var factsProblem: String?
    private(set) var clock: SQLServerServerClock?
    private(set) var folders: SQLServerServerFolders?
    private(set) var isRunning = false
    private(set) var progress: SQLServerBackupProgress?
    private(set) var result: SQLServerBackupResult?
    private(set) var failure: String?
    /// The database's last backups, read again once the backup is done.
    private(set) var lastBackups: SQLServerLastBackups?
    @ObservationIgnored var close: () -> Void = {}

    init(connection: RelationalOpenConnection, database: String, controller: SQLServerWindowController?) {
        self.connection = connection
        self.databaseName = ScalarName(database)
        self.controller = controller
    }

    /// Shows the sheet over the window, for a database.
    @discardableResult
    static func present(connection: RelationalOpenConnection, database: String, controller: SQLServerWindowController?) -> SQLServerBackupSheetModel {
        let model = SQLServerBackupSheetModel(connection: connection, database: database, controller: controller)
        shown = model
        RelationalSheet.present("Back Up Database", over: controller?.presentingWindow) { closer in
            model.close = { [weak model] in
                closer.close()
                if SQLServerBackupSheetModel.shown === model { SQLServerBackupSheetModel.shown = nil }
            }
            DispatchQueue.main.async { model.window = closer.window }
            return SQLServerBackupSheet(model: model)
        }
        Task { await model.start() }
        return model
    }

    var server: SQLServerServerInfo? { connection.sqlServerInfo }

    /// The databases a backup can be taken of: every one but tempdb, with the one chosen among them
    /// (`databaseChoices`).
    var databaseNames: [String] {
        let names = (connection.databases ?? []).map(\.name).filter { $0.caseInsensitiveCompare("tempdb") != .orderedSame }
        return connection.databaseChoices(names, keeping: database)
    }

    // MARK: Loading

    /// Reads the server's clock and default folders, suggests where the backup goes, and reads the database's recovery
    /// model and log chain.
    func start() async {
        do {
            clock = try await connection.readServerClock()
            folders = try await connection.readServerFolders()
        } catch {
            if connection.noteFailure(error) { return }
            factsProblem = SQLServerDataText.message(error)
        }
        suggestDestination()
        await loadFacts()
    }

    /// Reads what the backup needs to know about the database.
    func loadFacts() async {
        guard let session = connection.sqlServerSession else { return }
        let asked = database
        do {
            let read = try await SQLServerBackup.facts(for: asked, session: session)
            guard ScalarName.same(asked, database) else { return }
            facts = read
            factsProblem = nil
            if read.recoveryModel.uppercased() == "SIMPLE", kind == .log { kind = .full }
        } catch {
            guard ScalarName.same(asked, database) else { return }
            if connection.noteFailure(error) { return }
            facts = nil
            factsProblem = SQLServerDataText.message(error)
        }
    }

    /// The file the sheet suggests: the database, the kind and the server's time, in the backup folder (the last one
    /// chosen for backups on this connection, else the server's default).
    func suggestDestination() {
        guard destinationIsSuggested, let folders else { return }
        let folder = SQLServerFolderMemory.shared.startingFolder(for: .backup, connection: connection.id, defaults: folders)
        let clock = clock ?? SQLServerServerClock(now: Date())
        let fileName = SQLServerBackupFileName.render("{database}_{kind}_{date}_{time}.{extension}", database: database, kind: kind,
                                                      serverName: server?.serverName ?? "", at: clock.now, clock: clock)
        destinations = [SQLServerBackupDevice(SQLServerServerPath.join(folder, fileName, style: folders.style))]
    }

    // MARK: Destinations

    /// Add…: a file on the server, named in the folder browser.
    func addDestination() {
        let suggested = destinations.first.map { SQLServerServerPath.lastComponent($0.path) } ?? "\(database).bak"
        SQLServerFolderBrowserModel.present(connection: connection, purpose: .backup, mode: .save(suggestedName: suggested), title: "Back Up To",
                                            startingAt: destinations.first?.path, over: window ?? controller?.presentingWindow) { [weak self] paths in
            guard let self, let path = paths.first else { return }
            if destinationIsSuggested {
                destinations = []
                destinationIsSuggested = false
            }
            if !destinations.contains(where: { $0.path == path }) { destinations.append(SQLServerBackupDevice(path)) }
        }
    }

    /// Adds a destination typed as a path or URL (for URLs, which the browser can't choose).
    func addTypedDestination(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        if destinationIsSuggested {
            destinations = []
            destinationIsSuggested = false
        }
        if !destinations.contains(where: { $0.path == trimmed }) { destinations.append(SQLServerBackupDevice(trimmed)) }
    }

    func removeDestination() {
        guard let selectedDestination else { return }
        destinations.removeAll { $0.path == selectedDestination }
        self.selectedDestination = nil
        destinationIsSuggested = false
    }

    // MARK: What it runs

    /// The backup as chosen.
    var options: SQLServerBackupOptions {
        let mediaOption: SQLServerBackupOptions.Media = switch media {
        case .append: .append
        case .overwrite: .overwrite
        case .newMediaSet: .newMediaSet(name: mediaName.isEmpty ? nil : mediaName, description: mediaDescription.isEmpty ? nil : mediaDescription)
        }
        let expires: SQLServerBackupOptions.Expiration = switch expiration {
        case .never: .never
        case .afterDays: .afterDays(retainDays)
        case .on: .on(expiresOn)
        }
        return SQLServerBackupOptions(database: database, kind: kind, destinations: destinations, copyOnly: copyOnly, compression: compression,
                                      compressionAlgorithm: compression == .compressed ? algorithm : nil,
                                      compressionLevel: compression == .compressed ? level : nil, checksum: checksum,
                                      continuesAfterError: continuesAfterError, verify: verify, media: mediaOption,
                                      name: name.trimmingCharacters(in: .whitespaces).isEmpty ? nil : name,
                                      description: setDescription.trimmingCharacters(in: .whitespaces).isEmpty ? nil : setDescription, expiration: expires,
                                      encryption: encrypts && !encryptor.isEmpty
                                          ? SQLServerBackupOptions.Encryption(algorithm: encryptionAlgorithm, encryptor: encryptor, usesAsymmetricKey: usesAsymmetricKey)
                                          : nil,
                                      leavesRestoring: kind == .log && leavesRestoring, noTruncate: kind == .log && noTruncate)
    }

    /// The batches it runs: the backup, then the verification when asked for.
    var statements: [String] {
        SQLServerBackup.statements(options, server: server, clock: clock)
    }

    /// The T-SQL the sheet shows.
    var script: String { SQLServerDataText.script(statements) }

    /// Why the backup can't be taken as it's set, as sentences.
    var problems: [String] {
        guard let server else { return ["The connection isn’t connected."] }
        var found = SQLServerBackup.problems(options, facts: facts, server: server)
        if encrypts, encryptor.trimmingCharacters(in: .whitespaces).isEmpty { found.append("Name the certificate (or asymmetric key) the backup is encrypted with.") }
        return found
    }

    /// Whether the server takes compression algorithms and levels (SQL Server 2022 and later, and Azure).
    var offersCompressionChoices: Bool {
        guard let server else { return false }
        return server.engineEdition.isCloud || server.majorVersion >= 16
    }

    /// The algorithms this server takes.
    var algorithms: [SQLServerBackupOptions.CompressionAlgorithm] {
        guard let server else { return [.msXpress] }
        return SQLServerBackupOptions.CompressionAlgorithm.allCases.filter { algorithm in
            switch algorithm {
            case .msXpress: true
            case .zstd: server.engineEdition.isCloud || server.majorVersion >= 17
            case .qatDeflate: server.engineEdition.isCloud || server.majorVersion >= 16
            }
        }
    }

    /// The database's recovery model and log chain, in words.
    var factsText: String {
        guard let facts else { return factsProblem ?? "Reading the database’s recovery model…" }
        let model = switch facts.recoveryModel.uppercased() {
        case "SIMPLE": "Simple recovery model"
        case "BULK_LOGGED": "Bulk-logged recovery model"
        default: "Full recovery model"
        }
        var parts = [model]
        if facts.recoveryModel.uppercased() != "SIMPLE" {
            parts.append(facts.hasLogChain ? "its log chain has started" : "no full backup has started its log chain yet")
        }
        if facts.state.uppercased() != "ONLINE" { parts.append(facts.state.lowercased()) }
        return parts.joined(separator: ", ") + "."
    }

    // MARK: Running

    /// Takes the backup (asking first on a production connection), showing the server's progress; then reads the
    /// database's last backups again and refreshes its open Backup History.
    func run() async {
        guard problems.isEmpty, !isRunning, let session = connection.sqlServerSession else { return }
        if connection.isProduction, let controller {
            guard await controller.confirm(.edit, on: connection, title: "Back up “\(database)”?", message: "This connection is a production server.",
                                           action: "Back Up") else { return }
        }
        isRunning = true
        failure = nil
        result = nil
        progress = SQLServerBackupProgress(phase: .backingUp, percent: 0)
        defer { isRunning = false }
        let options = options
        do {
            let done = try await SQLServerBackup.run(options, clock: clock, session: session) { [weak self] step in
                Task { @MainActor in self?.progress = step }
            }
            result = done
            // A full backup can start the database's log chain: its facts are read again, so a log backup next isn't
            // refused for want of one.
            await loadFacts()
            lastBackups = try? await SQLServerBackupHistory.lastBackups(clock: clock, session: session)
                .first { connection.isSameDatabase($0.database, options.database) }
            SQLServerBackupHistoryTabModel.refreshOpen(on: connection, database: options.database)
        } catch {
            if connection.noteFailure(error) { failure = SQLServerDataText.message(error); return }
            failure = SQLServerDataText.message(error)
        }
    }

    /// The progress line.
    var progressText: String {
        guard let progress else { return "" }
        return (progress.phase == .verifying ? "Verifying the backup… " : "Backing up \(database)… ") + "\(progress.percent)%"
    }

    /// The share of the whole run done, verification counted as the second half when there is one.
    var progressFraction: Double {
        guard let progress else { return 0 }
        if !verify { return Double(progress.percent) / 100 }
        return progress.phase == .verifying ? 0.5 + Double(progress.percent) / 200 : Double(progress.percent) / 200
    }

    /// The last backups after this one, in words.
    var lastBackupsText: String? {
        guard let lastBackups, let zone = clock?.timeZone else { return nil }
        var parts: [String] = []
        if let full = lastBackups.lastFull { parts.append("last full backup " + SQLServerDataTime.full(full, in: zone)) }
        if let differential = lastBackups.lastDifferential { parts.append("last differential " + SQLServerDataTime.full(differential, in: zone)) }
        if let log = lastBackups.lastLog { parts.append("last log backup " + SQLServerDataTime.full(log, in: zone)) }
        guard !parts.isEmpty else { return nil }
        return "The server now has " + parts.joined(separator: ", ") + " (\(clock?.offsetText ?? "server time"))."
    }

    // MARK: Tasks

    /// The backup as a task: one file in a folder, its name made from a dated template when it's the suggested one.
    /// Nil when the backup goes to several files or to a URL.
    var backupTask: SQLServerBackupTask? {
        guard destinations.count == 1, destinations[0].kind == .disk else { return nil }
        let path = destinations[0].path
        let template = destinationIsSuggested ? "{database}_{kind}_{date}_{time}.{extension}" : SQLServerServerPath.lastComponent(path)
        return SQLServerBackupTask(connectionID: connection.id, database: database, kind: kind, folder: SQLServerServerPath.folder(of: path),
                                   fileNameTemplate: template, copyOnly: copyOnly, compression: compression, checksum: checksum, verify: verify,
                                   overwrites: media != .append, retainDays: expiration == .afterDays ? retainDays : nil)
    }

    /// Save as Task…: the backup as a task in the Tasks window, to run again or on a schedule.
    func saveAsTask() {
        guard let task = backupTask, let app = connection.workspace?.app else { return }
        app.tasks.saveNew(.sqlServerBackup(task), suggestedName: "Back up \(database) (\(kind.displayName.lowercased()))", over: window)
    }

    /// Schedule on the Server…: the backup as a SQL Server Agent job that runs on the server.
    func scheduleOnServer() {
        guard let task = backupTask else { return }
        SQLServerScheduleOnServerModel.present(task: .backup(task), taskName: "Back up \(database)", schedule: nil, connection: connection,
                                               over: window ?? controller?.presentingWindow)
    }

    /// Why Save as Task… and Schedule on the Server… can't be used, as a sentence.
    var taskProblem: String? {
        if destinations.count != 1 { return "A task backs up to one file." }
        if destinations.first?.kind != .disk { return "A task backs up to a file on the server, not a URL." }
        return nil
    }
}

/// The Back Up Database sheet.
struct SQLServerBackupSheet: View {
    @Bindable var model: SQLServerBackupSheetModel
    @State private var typedDestination = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Back Up “\(model.database)”").font(.db(15, .bold))
                Text("The backup is written on the server, “\(model.connection.name)”, as SQL Server writes it.")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)
            Picker("Page", selection: $model.page) {
                ForEach(SQLServerBackupSheetModel.Page.allCases) { page in Text(page.rawValue).tag(page) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch model.page {
                    case .general: general
                    case .media: media
                    case .options: options
                    }
                }
                .font(.db(12))
                .toggleStyle(.checkbox)
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 300)
            .disabled(model.isRunning || model.result != nil)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                SQLServerDataSQLBox(sql: model.script, syntax: model.connection.dataSyntax, width: 604, maximumHeight: 150)
                SQLServerDataProblems(problems: model.result == nil ? model.problems : [])
                if model.isRunning {
                    SQLServerDataProgress(text: model.progressText, fraction: model.progressFraction)
                }
                if let failure = model.failure { SQLServerDataFailure(text: failure) }
                if let result = model.result {
                    SQLServerDataSuccess(text: result.summary + (model.lastBackupsText.map { " " + $0 } ?? ""))
                }
            }
            .padding(18)
            Divider()
            buttons.padding(14)
        }
        .frame(width: 640)
    }

    private var buttons: some View {
        HStack {
            if model.result == nil {
                Button("Save as Task…") { model.saveAsTask() }
                    .disabled(model.taskProblem != nil || model.isRunning)
                    .help(model.taskProblem ?? "Save the backup as a task, to run again or on a schedule while PuggleDB is open")
                Button("Schedule on the Server…") { model.scheduleOnServer() }
                    .disabled(model.taskProblem != nil || model.isRunning || model.server.map { SQLServerAgentTaskJobs.unavailableReason(server: $0) != nil } ?? true)
                    .help("Make a SQL Server Agent job that takes this backup on the server, around the clock")
            }
            Spacer()
            if model.result != nil {
                Button("Show Backup History") {
                    model.close()
                    model.controller?.openBackupHistory(of: model.database, in: model.connection)
                }
                Button("Done") { model.close() }.keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") { model.close() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.isRunning)
                Button("Back Up") { Task { await model.run() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.problems.isEmpty || model.isRunning || model.connection.isReadOnly)
            }
        }
    }

    // MARK: Pages

    private var general: some View {
        VStack(alignment: .leading, spacing: 16) {
            SQLServerDataSection("Source") {
                FieldRow("Database") {
                    // By the names' scalars: of two that differ only in how an accent is written, each is a choice.
                    Picker("Database", selection: $model.databaseName) {
                        ForEach(model.databaseNames, id: \.scalarName) { name in Text(name).tag(name.scalarName) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                FieldRow("") {
                    Text(model.factsText).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                FieldRow("Backup type") {
                    Picker("Backup type", selection: $model.kind) {
                        ForEach(SQLServerBackupTask.Kind.allCases, id: \.self) { kind in Text(kind.displayName).tag(kind) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                FieldRow("") {
                    Toggle("Copy-only backup (outside the usual sequence, so later differential and log backups aren’t based on it)", isOn: $model.copyOnly)
                        .disabled(model.kind == .differential)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            SQLServerDataSection("Destination") {
                VStack(alignment: .leading, spacing: 0) {
                    List(model.destinations, id: \.path, selection: $model.selectedDestination) { device in
                        HStack(spacing: 6) {
                            Image(systemName: device.kind == .url ? "link" : "doc.zipper").foregroundStyle(Theme.accent)
                            Text(device.path).font(.code(11.5)).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                    .frame(height: 76)
                    HStack(spacing: 6) {
                        Button("Add…") { model.addDestination() }
                        Button("Remove") { model.removeDestination() }.disabled(model.selectedDestination == nil)
                        TextField("…or type a path or URL on the server", text: $typedDestination)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(11.5))
                            .onSubmit {
                                model.addTypedDestination(typedDestination)
                                typedDestination = ""
                            }
                            .accessibilityLabel("Path or URL to back up to")
                    }
                    .padding(.top, 6)
                }
                if model.destinations.count > 1 {
                    Text("The backup is striped across \(model.destinations.count) files: every one of them is needed to restore it.")
                        .font(.db(11)).foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private var media: some View {
        VStack(alignment: .leading, spacing: 16) {
            SQLServerDataSection("The Files’ Earlier Backups") {
                Picker("Earlier backups", selection: $model.media) {
                    Text("Add this backup after them").tag(SQLServerBackupSheetModel.MediaChoice.append)
                    Text("Overwrite them (unless they haven’t expired)").tag(SQLServerBackupSheetModel.MediaChoice.overwrite)
                    Text("Start a new media set, erasing the files").tag(SQLServerBackupSheetModel.MediaChoice.newMediaSet)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                if model.media == .newMediaSet {
                    FieldRow("Media name") { TextField("", text: $model.mediaName).textFieldStyle(.roundedBorder) }
                    FieldRow("Description") { TextField("", text: $model.mediaDescription).textFieldStyle(.roundedBorder) }
                }
            }
            SQLServerDataSection("Reliability") {
                Toggle("Check the backup can be restored once it’s written (RESTORE VERIFYONLY)", isOn: $model.verify)
                Toggle("Checksum the pages as they’re written", isOn: $model.checksum)
                Toggle("Go on past damaged pages, marking the backup damaged", isOn: $model.continuesAfterError)
            }
            if model.kind == .log {
                SQLServerDataSection("The Log") {
                    Toggle("Back up the tail of the log, leaving the database restoring (before restoring over it)", isOn: $model.leavesRestoring)
                    Toggle("Back up the log of a damaged database whose data files may be gone (NO_TRUNCATE)", isOn: $model.noTruncate)
                }
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 16) {
            SQLServerDataSection("Backup Set") {
                FieldRow("Name") { TextField("\(model.database) backup", text: $model.name).textFieldStyle(.roundedBorder) }
                FieldRow("Description") { TextField("", text: $model.setDescription).textFieldStyle(.roundedBorder) }
                FieldRow("Expires") {
                    HStack {
                        Picker("Expires", selection: $model.expiration) {
                            Text("Never").tag(SQLServerBackupSheetModel.ExpirationChoice.never)
                            Text("After").tag(SQLServerBackupSheetModel.ExpirationChoice.afterDays)
                            Text("On").tag(SQLServerBackupSheetModel.ExpirationChoice.on)
                        }
                        .labelsHidden()
                        .fixedSize()
                        switch model.expiration {
                        case .never: EmptyView()
                        case .afterDays:
                            TextField("14", value: $model.retainDays, format: .number).textFieldStyle(.roundedBorder).frame(width: 60)
                                .accessibilityLabel("Days")
                            Text("days")
                        case .on:
                            DatePicker("Expires on", selection: $model.expiresOn, displayedComponents: [.date, .hourAndMinute])
                                .labelsHidden()
                                .environment(\.timeZone, model.clock?.timeZone ?? .current)
                            Text(model.clock?.offsetText ?? "").foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
            SQLServerDataSection("Compression") {
                Picker("Compression", selection: $model.compression) {
                    Text("The server’s default").tag(SQLServerBackupTask.Compression.serverDefault)
                    Text("Compress the backup").tag(SQLServerBackupTask.Compression.compressed)
                    Text("Don’t compress it").tag(SQLServerBackupTask.Compression.uncompressed)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                if model.compression == .compressed, model.offersCompressionChoices {
                    FieldRow("Algorithm") {
                        Picker("Algorithm", selection: $model.algorithm) {
                            Text("The server’s default").tag(SQLServerBackupOptions.CompressionAlgorithm?.none)
                            ForEach(model.algorithms, id: \.self) { algorithm in Text(algorithm.rawValue).tag(Optional(algorithm)) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    FieldRow("Level") {
                        Picker("Level", selection: $model.level) {
                            Text("The server’s default").tag(SQLServerBackupOptions.CompressionLevel?.none)
                            ForEach(SQLServerBackupOptions.CompressionLevel.allCases, id: \.self) { level in Text(level.rawValue.capitalized).tag(Optional(level)) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
            SQLServerDataSection("Encryption") {
                Toggle("Encrypt the backup (restoring it then needs the certificate or key on the server)", isOn: $model.encrypts)
                if model.encrypts {
                    FieldRow("Algorithm") {
                        Picker("Algorithm", selection: $model.encryptionAlgorithm) {
                            ForEach(SQLServerBackupOptions.Encryption.Algorithm.allCases, id: \.self) { algorithm in Text(algorithm.rawValue).tag(algorithm) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    FieldRow(model.usesAsymmetricKey ? "Key" : "Certificate") {
                        TextField("In master", text: $model.encryptor).textFieldStyle(.roundedBorder)
                    }
                    FieldRow("") { Toggle("It’s an asymmetric key, not a certificate", isOn: $model.usesAsymmetricKey) }
                }
            }
        }
    }
}
