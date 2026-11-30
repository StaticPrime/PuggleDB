import AppKit
import PuggleDBKit
import SwiftUI

/// A SQL Server or Azure SQL Database connection being made or edited: its settings, plus what the form shows
/// separately (the port and the user as typed, the tags, and the password).
struct SQLServerConnectionDraft: Equatable {
    var profile: SQLServerProfile
    var folderID: UUID?
    var tags: [ConnectionTag] = []
    /// The port as typed; empty means 1433 (or, for a named instance, the one the SQL Server Browser gives).
    var port: String
    /// The SQL Server login's name, for a connection that signs in with one.
    var user: String
    /// The login's password.
    var password = ""

    /// A new connection of a kind (SQL Server, or Azure SQL Database), to a server on this Mac.
    init(kind: DatabaseKind = .sqlServer) {
        var profile = SQLServerProfile(id: SQLServerProfile.ID(UUID()), color: .default, kind: kind == .azureSQL ? .azureSQL : .sqlServer)
        if kind == .azureSQL { profile.host = "" }
        self.init(profile: profile, folderID: nil)
    }

    init(saved: SavedConnection) {
        self.init(profile: saved.sqlServer ?? SQLServerProfile(id: saved.id, name: saved.name), folderID: saved.folderID)
        tags = saved.tags
    }

    private init(profile: SQLServerProfile, folderID: UUID?) {
        self.profile = profile
        self.folderID = folderID
        port = profile.port.map(String.init) ?? ""
        if case .sqlLogin(let user) = profile.authentication { self.user = user } else { user = "" }
    }

    /// A new connection from a connection string (`Server=…;Database=…`, `jdbc:sqlserver://…`, `sqlserver://…`,
    /// `mssql://…`), with the string's password. Throws why the string can't be read.
    init(parsing text: String, library: LibraryModel) throws {
        let parsed = try SQLServerConnectionString.parse(text)
        var profile = parsed.profile
        profile.id = SQLServerProfile.ID(UUID())
        profile.color = .default
        profile.name = library.library.unusedName(parsed.profile.suggestedName)
        self.init(profile: profile, folderID: nil)
        password = parsed.password ?? ""
    }

    /// Whether text looks like a SQL Server connection string, so a link or a paste goes to this editor: a
    /// `sqlserver://`, `mssql://` or `jdbc:sqlserver://` one, or `key=value` settings separated by semicolons with a
    /// `Server`, `Data Source`, `Address`, `Addr` or `Network Address` (a PostgreSQL string uses `Host`).
    static func looksLikeConnectionString(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["sqlserver://", "mssql://", "jdbc:sqlserver://"].contains(where: lower.hasPrefix) { return true }
        guard lower.contains("=") else { return false }
        let keys = lower.split(separator: ";").compactMap { pair -> String? in
            guard let equals = pair.firstIndex(of: "=") else { return nil }
            return pair[..<equals].trimmingCharacters(in: .whitespaces)
        }
        return keys.contains { ["server", "data source", "address", "addr", "network address"].contains($0) }
    }

    /// The settings to save: the typed port, and the user for a connection that signs in with a SQL Server login.
    func makeProfile() -> SQLServerProfile {
        var made = profile
        made.name = profile.name.trimmingCharacters(in: .whitespaces)
        made.host = profile.host.trimmingCharacters(in: .whitespaces)
        made.port = Int(port.trimmingCharacters(in: .whitespaces))
        made.database = profile.database.trimmingCharacters(in: .whitespaces)
        if signsInWithLogin { made.authentication = .sqlLogin(user: user.trimmingCharacters(in: .whitespaces)) }
        return made
    }

    /// Whether it signs in with a SQL Server login, which this editor sets up (other sign-ins keep what they have).
    var signsInWithLogin: Bool {
        if case .sqlLogin = profile.authentication { true } else { false }
    }

    /// The secrets the settings use.
    var secrets: ConnectionSecrets {
        ConnectionSecrets(password: password.isEmpty ? nil : password)
    }
}

/// The SQL Server connection editor's state: the draft, what's wrong with it, Test Connection, Save and Save & Connect.
/// It has the server, the database and a SQL Server login; the connection's other settings are kept as they are.
@MainActor
@Observable
final class SQLServerConnectionEditorState {
    let app: AppModel
    var draft: SQLServerConnectionDraft
    let isNew: Bool
    /// What's missing or wrong with the settings, in a sentence.
    var problem: String?
    var isSaving = false
    /// Test Connection's steps while it runs (or how it went).
    var testSteps: [ConnectionTestStep] = []
    var testResult: RelationalTestResult?
    var testFailure: String?
    var isTesting = false
    var showsTest = false
    /// The connector tests go through: the app's, unless another is given (a self-test's).
    @ObservationIgnored let connector: (any RelationalConnecting)?
    @ObservationIgnored private var testTask: Task<Void, Never>?
    /// The settings as they were opened (with the saved password once it's read), to tell whether anything changed.
    private var openedDraft: SQLServerConnectionDraft

    init(app: AppModel, draft: SQLServerConnectionDraft, isNew: Bool, connector: (any RelationalConnecting)? = nil) {
        self.app = app
        self.draft = draft
        self.isNew = isNew
        self.connector = connector ?? app.relationalConnector(for: .sqlServer)
        openedDraft = draft
        if !isNew { loadSecrets() }
    }

    /// Whether the settings were changed since they were opened.
    var hasChanges: Bool { draft != openedDraft }

    private func loadSecrets() {
        let id = draft.profile.id
        Task {
            guard let secrets = try? await app.library.secrets(for: id) else { return }
            draft.password = secrets.password ?? ""
            openedDraft.password = secrets.password ?? ""
        }
    }

    var canSave: Bool { !draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty && !isSaving }

    /// Checks the settings, saves them (with the tags, and the password), and returns the saved connection.
    func save() async -> SavedConnection? {
        problem = validate()
        guard problem == nil else { return nil }
        isSaving = true
        defer { isSaving = false }
        var saved = SavedConnection(sqlServer: draft.makeProfile(), folderID: draft.folderID)
        saved.tags = draft.tags
        do {
            try await app.library.save(saved, secrets: draft.secrets)
            openedDraft = draft
            return saved
        } catch {
            problem = OpenConnection.message(error)
            return nil
        }
    }

    /// What's missing or wrong, in a sentence; nil when the settings can be saved.
    func validate() -> String? {
        if draft.profile.host.trimmingCharacters(in: .whitespaces).isEmpty {
            return draft.profile.kind == .azureSQL ? "Type the server’s name, such as pugshop.database.windows.net." : "Type the server’s host name or address."
        }
        let port = draft.port.trimmingCharacters(in: .whitespaces)
        if !port.isEmpty, Int(port).map({ (1...65_535).contains($0) }) != true {
            return "The port is a number from 1 to 65,535. Leave it empty for 1433."
        }
        if draft.signsInWithLogin, draft.user.trimmingCharacters(in: .whitespaces).isEmpty {
            return "Type the SQL Server login’s name."
        }
        return nil
    }

    // MARK: Test Connection

    func test() {
        if let problem = validate() {
            self.problem = problem
            return
        }
        problem = nil
        testSteps = []
        testResult = nil
        testFailure = nil
        isTesting = true
        showsTest = true
        guard let connector else {
            testFailure = "This version of PuggleDB can’t connect to SQL Server."
            isTesting = false
            return
        }
        let saved = SavedConnection(sqlServer: draft.makeProfile(), folderID: draft.folderID)
        let secrets = draft.secrets
        let progress: @Sendable (ConnectionTestStep) -> Void = { [weak self] step in
            Task { @MainActor in self?.record(step) }
        }
        testTask = Task {
            do {
                testResult = try await connector.test(saved, secrets: secrets, progress: progress)
            } catch is CancellationError {
                testFailure = "Stopped."
            } catch {
                testFailure = OpenConnection.message(error)
            }
            isTesting = false
        }
    }

    private func record(_ step: ConnectionTestStep) {
        // A step that doesn't apply (resolving an instance's port when the connection names none) isn't listed.
        if step.outcome == .skipped, step.kind == .resolving || step.kind == .discovering { return }
        if let index = testSteps.firstIndex(where: { $0.kind == step.kind }) {
            testSteps[index] = step
        } else {
            testSteps.append(step)
        }
    }

    func stopTest() {
        testTask?.cancel()
        testTask = nil
        isTesting = false
    }

    /// Stops what's running for the editor: it's closing.
    func close() {
        stopTest()
    }

    /// The database field: empty for the login's default database.
    var database: Binding<String> {
        Binding(get: { self.draft.profile.database }, set: { self.draft.profile.database = $0 })
    }
}

// MARK: - The editor

struct SQLServerConnectionEditorView: View {
    @Bindable var editor: SQLServerConnectionEditorState
    /// Called with the saved connection (nil when cancelled), and whether to connect to it.
    let finish: (SavedConnection?, Bool) -> Void

    private var kindName: String { editor.draft.profile.kind.displayName }

    var body: some View {
        VStack(spacing: 0) {
            ConnectionEditorHeader(title: editor.isNew ? "New \(kindName) Connection" : "Edit \(kindName) Connection",
                                   name: $editor.draft.profile.name, color: $editor.draft.profile.color, folderID: $editor.draft.folderID,
                                   folders: editor.app.library.folders, tags: $editor.draft.tags,
                                   tagSuggestions: ConnectionTagInput.suggestions(from: editor.app.library.connections, excluding: editor.draft.profile.id))
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                FormRow(label: "Server:") {
                    TextField(editor.draft.profile.kind == .azureSQL ? "pugshop.database.windows.net" : "localhost", text: $editor.draft.profile.host)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 300)
                }
                FormRow(label: "Port:") {
                    TextField("1433", text: $editor.draft.port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                }
                FormRow(label: "Database:") {
                    TextField("The login’s default", text: editor.database)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 300)
                }
                if editor.draft.signsInWithLogin {
                    FormRow(label: "SQL Server login:") {
                        TextField("sa", text: $editor.draft.user)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 300)
                    }
                    FormRow(label: "Password:") {
                        SecureField("Password", text: $editor.draft.password)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 300)
                    }
                } else {
                    FormRow(label: "Sign in with:") {
                        Text(editor.draft.profile.authentication.displayName).font(.db(12.5))
                    }
                }
                FormRow(label: "") {
                    Toggle("Trust the server’s certificate without checking it", isOn: $editor.draft.profile.trustServerCertificate)
                }
                Note(text: "For a test server with a certificate of its own making. Leave it off for a server you reach over the internet.")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            if let problem = editor.problem {
                ConnectionEditorProblem(text: problem)
            }
            Divider()
            ConnectionEditorFooter(canSave: editor.canSave, test: { editor.test() }, cancel: {
                editor.close()
                finish(nil, false)
            }) { connect in
                Task {
                    if let saved = await editor.save() {
                        editor.close()
                        finish(saved, connect)
                    }
                }
            }
        }
        .frame(width: 640)
        .sheet(isPresented: $editor.showsTest) {
            ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                                steps: editor.testSteps, connected: editor.testResult.map(Self.summary), failure: editor.testFailure,
                                stop: { editor.stopTest() }, done: { editor.showsTest = false })
        }
    }

    /// "SQL Server 2022 (16.0.4135.4), Developer Edition (64-bit), TLS 1.2".
    static func summary(_ result: RelationalTestResult) -> String {
        result.serverDescription + ", " + (result.tlsVersion ?? "without TLS")
    }
}
