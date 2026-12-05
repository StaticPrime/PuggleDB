import AppKit
import PuggleDBKit
import SwiftUI

/// The SQLite connection editor: the database file (an existing one chosen in an open panel, or a new one made where the
/// person chooses), the folder SQLite's files beside it are in when PuggleDB was given it, how the file opens (read-only,
/// immutable, foreign keys, the busy timeout), the databases attached to every connection, Test Connection, and the
/// connection's `file:` URI. A file is reached through its bookmark, never its path: a connection made from a pasted
/// string names a file the person then picks, in a panel that starts there. SQLite needs no password, so there are no
/// secrets to keep.
@MainActor
@Observable
final class SQLiteConnectionEditorState {
    /// What the editor edits: the settings, and where the connection is kept.
    struct Draft: Equatable {
        var profile: SQLiteProfile
        var folderID: UUID?
        var tags: [ConnectionTag] = []
    }

    let app: AppModel
    var draft: Draft
    let isNew: Bool
    /// What's missing or wrong with the settings, in a sentence.
    var problem: String?
    var isSaving = false
    /// The busy timeout as typed, in milliseconds.
    var busyTimeoutText: String
    /// Test Connection's steps while it runs (or how it went).
    var testSteps: [ConnectionTestStep] = []
    var testResult: RelationalTestResult?
    var testFailure: String?
    /// Why the test failed, when it's PuggleDB's access to the file or its folder: the sheet offers to choose it.
    var testFailureReason: SQLiteError.Reason?
    var isTesting = false
    var showsTest = false
    /// The connection string sheet.
    var showsConnectionString = false
    /// The window the editor shows in, for its panels.
    @ObservationIgnored weak var window: NSWindow?
    /// The connector tests go through: the app's, unless another is given (a self-test's).
    @ObservationIgnored let connector: (any RelationalConnecting)?
    @ObservationIgnored private var testTask: Task<Void, Never>?
    /// Counts tests, so that a test that was stopped doesn't change what a newer one shows.
    @ObservationIgnored private var testGeneration = 0
    /// The settings as they were opened, to tell whether anything changed.
    private var openedDraft: Draft

    init(app: AppModel, draft: Draft, isNew: Bool, connector: (any RelationalConnecting)? = nil) {
        self.app = app
        self.draft = draft
        self.isNew = isNew
        busyTimeoutText = String(draft.profile.busyTimeoutMilliseconds)
        self.connector = connector ?? app.relationalConnector(for: .sqlite)
        openedDraft = draft
    }

    /// A saved connection's editor.
    convenience init(app: AppModel, saved: SavedConnection) {
        self.init(app: app, draft: Draft(profile: saved.sqlite ?? SQLiteProfile(id: saved.id), folderID: saved.folderID, tags: saved.tags), isNew: false)
    }

    /// A new connection's editor, with no file yet.
    convenience init(newIn app: AppModel) {
        self.init(app: app, draft: Draft(profile: SQLiteProfile()), isNew: true)
    }

    /// A new connection's editor, filled in from a connection string: the file it names, which the person then picks (a
    /// path gives no access). Throws why the string can't be read.
    convenience init(app: AppModel, connectionString text: String) throws {
        var profile = try SQLiteConnectionString.parse(text.trimmingCharacters(in: .whitespacesAndNewlines))
        profile.name = app.library.library.unusedName(profile.suggestedName)
        self.init(app: app, draft: Draft(profile: profile), isNew: true)
    }

    /// Whether the settings were changed since they were opened.
    var hasChanges: Bool { draft != openedDraft || busyTimeoutText != String(openedDraft.profile.busyTimeoutMilliseconds) }

    var canSave: Bool { !isSaving }

    /// The connection names a file PuggleDB hasn't been given yet: a pasted path's, until the person picks the file.
    var needsFileChosen: Bool { draft.profile.fileBookmark == nil && !draft.profile.path.isEmpty }

    /// The name a connection saved without one gets: the file's, that no other connection has; nil without a file.
    var suggestedName: String? {
        draft.profile.path.isEmpty ? nil : app.library.library.unusedName(draft.profile.suggestedName)
    }

    /// The file's path for showing, with the home folder as "~".
    var displayPath: String { draft.profile.path.isEmpty ? "" : SQLiteProfile.abbreviatingHome(draft.profile.path) }

    // MARK: The file

    /// Choose File…: an existing database file, in an open panel that starts at the file named so far. A file that
    /// isn't a SQLite database (or is encrypted) is refused with a sentence. True when one was chosen.
    @discardableResult
    func chooseFile() async -> Bool {
        let name = draft.profile.fileName.isEmpty ? "the database file" : "“\(draft.profile.fileName)”"
        let message = needsFileChosen ? "Choose \(name) so PuggleDB may open it: a path that’s typed or pasted doesn’t give access to a file."
            : "Choose a SQLite database file."
        guard let url = await SQLiteFilePanels.chooseFile(message: message, prompt: "Choose", startingAt: draft.profile.fileURL, over: window) else {
            return false
        }
        do {
            let picked = try SQLiteConnector().profile(forFileAt: url, readOnly: draft.profile.isReadOnly)
            useFile(picked)
            problem = nil
            return true
        } catch {
            problem = OpenConnection.message(error)
            return false
        }
    }

    /// New Database…: a new, empty database where the person chooses in a save panel, made now.
    func createFile() async {
        guard let url = await SQLiteFilePanels.chooseNewDatabase(over: window) else { return }
        do {
            useFile(try await SQLiteConnector().createDatabase(at: url))
            problem = nil
        } catch {
            problem = OpenConnection.message(error)
        }
    }

    /// Takes a file's bookmark and path from a profile made for it; the name too, while there's none.
    private func useFile(_ picked: SQLiteProfile) {
        let changesFile = picked.path != draft.profile.path
        draft.profile.fileBookmark = picked.fileBookmark
        draft.profile.path = picked.path
        // Access to another file's folder doesn't reach this one's.
        if changesFile { draft.profile.folderBookmark = nil }
        if draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty, let name = suggestedName { draft.profile.name = name }
    }

    /// Give Access to Folder…: the folder the file is in, for SQLite's files beside it, in an open panel saying why.
    func giveFolderAccess() async {
        guard let file = draft.profile.fileURL else { return }
        let folder = file.deletingLastPathComponent()
        let message = SQLiteAccessPrompt.folderMessage(fileName: draft.profile.fileName, folderName: folder.lastPathComponent)
        guard let chosen = await SQLiteFilePanels.chooseFolder(folder, message: message, over: window) else { return }
        guard SQLiteAccessPrompt.contains(chosen, folder), let bookmark = SQLiteFilePanels.bookmark(of: chosen) else {
            problem = "That folder doesn’t hold “\(draft.profile.fileName)”. Choose the folder “\(folder.lastPathComponent)”, or one it’s in."
            return
        }
        draft.profile.folderBookmark = bookmark
        problem = nil
    }

    /// Forgets the folder PuggleDB was given.
    func removeFolderAccess() {
        draft.profile.folderBookmark = nil
    }

    // MARK: Attached databases

    /// Attach…: another database file attached to every connection, under a name of its own that isn't taken.
    func attachDatabase() async {
        guard let url = await SQLiteFilePanels.chooseFile(message: "Choose a SQLite database file to attach to every connection.", prompt: "Attach",
                                                           over: window) else { return }
        do {
            let picked = try SQLiteConnector().profile(forFileAt: url, readOnly: true)
            let name = SQLiteAttaching.unusedSchemaName(for: url, besides: draft.profile.attachments.map(\.schemaName))
            draft.profile.attachments.append(SQLiteAttachment(schemaName: name, fileBookmark: picked.fileBookmark, path: picked.path))
            problem = nil
        } catch {
            problem = OpenConnection.message(error)
        }
    }

    func removeAttachment(_ schemaName: String) {
        draft.profile.attachments.removeAll { $0.schemaName == schemaName }
    }

    // MARK: Saving and testing

    /// Checks the settings, saves them (with the tags), and returns the saved connection. A file named but not given
    /// yet is asked for first.
    func save(connecting: Bool = false) async -> SavedConnection? {
        isSaving = true
        defer { isSaving = false }
        guard await check() else { return nil }
        if draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty, let name = suggestedName { draft.profile.name = name }
        var saved = SavedConnection(sqlite: draft.profile, folderID: draft.folderID)
        saved.tags = draft.tags
        do {
            try await app.library.save(saved, secrets: nil)
            openedDraft = draft
            return saved
        } catch {
            problem = OpenConnection.message(error)
            return nil
        }
    }

    /// Shows what's wrong; true when nothing is. A pasted path's file is asked for in an open panel first.
    private func check() async -> Bool {
        if let found = validate() {
            problem = found
            return false
        }
        if needsFileChosen, !(await chooseFile()) {
            problem = problem ?? "Choose “\(draft.profile.fileName)” so PuggleDB may open it: a path that’s typed or pasted doesn’t give access to a file."
            return false
        }
        problem = nil
        return true
    }

    /// What's missing or wrong, in a sentence; nil when the settings can be saved (a pasted path's file may still need
    /// choosing, which saving asks for).
    func validate() -> String? {
        if draft.profile.path.isEmpty { return "Choose a database file, or make a new one." }
        guard let milliseconds = Int(busyTimeoutText.trimmingCharacters(in: .whitespaces)), (0...3_600_000).contains(milliseconds) else {
            return "The busy timeout is a number of milliseconds, from 0 to 3600000 (an hour)."
        }
        draft.profile.busyTimeoutMilliseconds = milliseconds
        return nil
    }

    func test() {
        guard validate() == nil else {
            problem = validate()
            return
        }
        testSteps = []
        testResult = nil
        testFailure = nil
        testFailureReason = nil
        isTesting = true
        showsTest = true
        guard let connector else {
            testFailure = "This version of PuggleDB can’t open SQLite databases."
            isTesting = false
            return
        }
        let saved = SavedConnection(sqlite: draft.profile, folderID: draft.folderID)
        testGeneration += 1
        let generation = testGeneration
        let progress: @Sendable (ConnectionTestStep) -> Void = { [weak self] step in
            Task { @MainActor in
                guard let self, generation == self.testGeneration else { return }
                self.record(step)
            }
        }
        testTask = Task {
            let outcome: Result<RelationalTestResult, any Error>
            do {
                outcome = .success(try await connector.test(saved, secrets: ConnectionSecrets(), progress: progress))
            } catch {
                outcome = .failure(error)
            }
            guard generation == testGeneration else { return }
            switch outcome {
            case .success(let result): testResult = result
            case .failure(let error):
                testFailure = error is CancellationError ? "Stopped." : OpenConnection.message(error)
                testFailureReason = (error as? SQLiteError)?.reason
            }
            isTesting = false
        }
    }

    private func record(_ step: ConnectionTestStep) {
        if step.outcome == .skipped, step.kind != .connecting { return }
        if let index = testSteps.firstIndex(where: { $0.kind == step.kind }) {
            testSteps[index] = step
        } else {
            testSteps.append(step)
        }
    }

    func stopTest() {
        testTask?.cancel()
        testTask = nil
        testGeneration += 1
        if isTesting {
            isTesting = false
            testFailure = "Stopped."
        }
    }

    /// Stops what's running for the editor: it's closing.
    func close() {
        stopTest()
    }

    /// After a test that PuggleDB's access stopped: the file chosen, or the folder given, then the test again.
    func grantAndTestAgain() {
        Task {
            switch testFailureReason {
            case .fileAccessNeeded?, .fileMissing?:
                guard await chooseFile() else { return }
            case .folderAccessNeeded?:
                await giveFolderAccess()
                guard draft.profile.folderBookmark != nil else { return }
            default:
                return
            }
            test()
        }
    }

    /// SQLite's names for Test Connection's steps: a file opens, rather than a server answering.
    static func stepTitle(_ kind: ConnectionTestStep.Kind) -> String? {
        switch kind {
        case .connecting: "Opening the database file"
        case .serverVersion: "Reading SQLite’s version"
        case .listingDatabases: "Listing the databases: main, temp and those attached"
        default: nil
        }
    }

    // MARK: The connection string

    /// The `file:` URI these settings make.
    var connectionString: String { SQLiteConnectionString.format(draft.profile) }

    /// A pasted string: the file it names (to choose next, unless it's this one), and read-only or immutable as it says.
    func apply(connectionString text: String) throws {
        let parsed = try SQLiteConnectionString.parse(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if parsed.path != draft.profile.path {
            draft.profile.path = parsed.path
            draft.profile.fileBookmark = nil
            draft.profile.folderBookmark = nil
        }
        draft.profile.isReadOnly = parsed.isReadOnly
        draft.profile.isImmutable = parsed.isImmutable
    }
}

// MARK: - The editor

struct SQLiteConnectionEditorView: View {
    @Bindable var editor: SQLiteConnectionEditorState
    /// Called with the saved connection (nil when cancelled), and whether to connect to it.
    let finish: (SavedConnection?, Bool) -> Void
    @State private var window: NSWindow?

    var body: some View {
        VStack(spacing: 0) {
            ConnectionEditorHeader(title: editor.isNew ? "New SQLite Connection" : "Edit SQLite Connection", name: $editor.draft.profile.name,
                                   color: $editor.draft.profile.color, folderID: $editor.draft.folderID, folders: editor.app.library.folders,
                                   tags: $editor.draft.tags,
                                   tagSuggestions: ConnectionTagInput.suggestions(from: editor.app.library.connections, excluding: editor.draft.profile.id),
                                   namePlaceholder: editor.suggestedName ?? "Connection name")
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    SQLiteEditorFileSection(editor: editor)
                    Divider().padding(.vertical, 4)
                    SQLiteEditorSettingsSection(editor: editor)
                    Divider().padding(.vertical, 4)
                    SQLiteEditorAttachmentsSection(editor: editor)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .editorTabsHeight()
            if let problem = editor.problem {
                ConnectionEditorProblem(text: problem)
            }
            Divider()
            ConnectionEditorFooter(canSave: editor.canSave, test: { editor.test() }, cancel: {
                editor.close()
                finish(nil, false)
            }) { connect in
                Task {
                    if let saved = await editor.save(connecting: connect) {
                        editor.close()
                        finish(saved, connect)
                    }
                }
            }
        }
        .frame(width: 700)
        .background(WindowReader(window: $window))
        .onChange(of: window) { _, window in editor.window = window }
        .sheet(isPresented: $editor.showsTest) { SQLiteTestConnectionView(editor: editor) }
        .sheet(isPresented: $editor.showsConnectionString) {
            ConnectionStringSheet(placeholder: "file:///Users/pug/Data/shop.sqlite",
                                  explanation: "Paste a connection string to fill in the settings: a path, a file: URI, or a sqlite:, jdbc:sqlite: or Data Source= string. "
                                      + "You then choose the file it names, since a path alone doesn’t give PuggleDB access to it. Or copy the file: URI these settings make.",
                                  current: { editor.connectionString },
                                  use: { try editor.apply(connectionString: $0) },
                                  close: { editor.showsConnectionString = false })
        }
    }

    /// "SQLite 3.54.1".
    static func summary(_ result: RelationalTestResult) -> String {
        result.serverDescription
    }
}

/// The database file: where it is, Choose File… and New Database…, and the folder PuggleDB was given for SQLite's files
/// beside it.
private struct SQLiteEditorFileSection: View {
    @Bindable var editor: SQLiteConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FormRow(label: "Database file:") {
                if editor.displayPath.isEmpty {
                    Text("None chosen").foregroundStyle(Theme.textSecondary).font(.db(12.5))
                } else {
                    Text(editor.displayPath)
                        .font(.db(12.5))
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(editor.draft.profile.path)
                }
            }
            FormRow(label: "") {
                Button(editor.needsFileChosen ? "Choose This File…" : "Choose File…") { Task { await editor.chooseFile() } }
                    .help("Choose an existing SQLite database file")
                Button("New Database…") { Task { await editor.createFile() } }
                    .help("Make a new, empty SQLite database where you choose")
                Button("Paste or Copy…") { editor.showsConnectionString = true }
                    .help("Fill in the settings from a connection string, or copy the file: URI these settings make")
            }
            if editor.needsFileChosen {
                Note(text: "Choose the file once so PuggleDB may open it: macOS doesn’t let PuggleDB open a file from a path that’s typed or pasted.",
                     color: Theme.warning)
            } else if !editor.draft.profile.path.isEmpty {
                Note(text: "PuggleDB finds the file again wherever it moves, through the access macOS gave when you chose it.")
            }
            if !editor.draft.profile.path.isEmpty {
                FormRow(label: "Folder access:") {
                    if editor.draft.profile.folderBookmark != nil {
                        Text(editor.draft.profile.folderDescription).font(.db(12.5))
                        Button("Remove") { editor.removeFolderAccess() }
                            .controlSize(.small)
                            .help("Forget the folder PuggleDB was given")
                    } else {
                        Button("Give Access to Folder…") { Task { await editor.giveFolderAccess() } }
                            .help("Let PuggleDB reach the files SQLite keeps beside the database")
                    }
                }
                Note(text: "SQLite keeps files beside the database while it changes it (its journal and write-ahead log). PuggleDB asks for the folder only "
                    + "when macOS doesn’t let it reach them otherwise.")
            }
        }
    }
}

/// How the file opens: read-only, immutable, foreign keys and the busy timeout.
private struct SQLiteEditorSettingsSection: View {
    @Bindable var editor: SQLiteConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FormRow(label: "Opening:") {
                Toggle("Read-only", isOn: $editor.draft.profile.isReadOnly)
            }
            Note(text: "PuggleDB changes nothing in the file: tables and structures can’t be edited, and statements that write are refused.")
            FormRow(label: "") {
                Toggle("Immutable", isOn: $editor.draft.profile.isImmutable)
            }
            Note(text: "For a file nothing else changes, such as one on read-only media: it opens read-only, without locks, and without its write-ahead log.")
            FormRow(label: "Foreign keys:") {
                Toggle("Enforce foreign keys", isOn: $editor.draft.profile.enforcesForeignKeys)
            }
            Note(text: "Every connection checks foreign keys as rows change. SQLite leaves them unchecked unless a connection asks.")
            FormRow(label: "Busy timeout:") {
                TextField("5000", text: $editor.busyTimeoutText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    .accessibilityLabel("Busy timeout in milliseconds")
                Text("milliseconds").font(.db(12.5)).foregroundStyle(Theme.textSecondary)
            }
            Note(text: "How long a statement waits while another app holds a lock on the database, before it gives up.")
        }
    }
}

/// The databases attached to every connection: their names and files, Attach… and Remove.
private struct SQLiteEditorAttachmentsSection: View {
    @Bindable var editor: SQLiteConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FormRow(label: "Attached databases:") {
                if editor.draft.profile.attachments.isEmpty {
                    Text("None").font(.db(12.5)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Button("Attach…") { Task { await editor.attachDatabase() } }
                    .help("Attach another SQLite database file to every connection")
            }
            ForEach(editor.draft.profile.attachments, id: \.schemaName) { attachment in
                FormRow(label: "") {
                    Text(attachment.schemaName).font(.db(12.5, .semibold))
                    Text(SQLiteProfile.abbreviatingHome(attachment.path))
                        .font(.db(12))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if attachment.isReadOnly { Text("Read-only").font(.db(11)).foregroundStyle(Theme.textSecondary) }
                    Spacer()
                    Button("Remove") { editor.removeAttachment(attachment.schemaName) }
                        .controlSize(.small)
                        .accessibilityLabel("Remove \(attachment.schemaName)")
                }
            }
            Note(text: "Their tables read as name.table in every console, and show in the explorer beside main and temp.")
        }
    }
}

// MARK: - Test Connection

/// Test Connection's sheet: opening the file, SQLite's version, and the databases; when PuggleDB's access stopped it,
/// Choose File… or Give Access to Folder….
struct SQLiteTestConnectionView: View {
    @Bindable var editor: SQLiteConnectionEditorState

    var body: some View {
        ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                            steps: editor.testSteps, connected: editor.testResult.map(SQLiteConnectionEditorView.summary),
                            failure: editor.testFailure, stop: { editor.stopTest() }, done: { editor.showsTest = false },
                            accessory: accessory, stepTitle: SQLiteConnectionEditorState.stepTitle, saysFailureOnce: true)
    }

    private var accessory: AnyView? {
        guard !editor.isTesting else { return nil }
        switch editor.testFailureReason {
        case .fileAccessNeeded?, .fileMissing?:
            return AnyView(Button("Choose File…") { editor.grantAndTestAgain() })
        case .folderAccessNeeded?:
            return AnyView(Button("Give Access to Folder…") { editor.grantAndTestAgain() })
        default:
            return nil
        }
    }
}
