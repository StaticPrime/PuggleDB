import AppKit
import PuggleDBKit
import SwiftUI

/// One of a PostgreSQL connection's other parameters, as a row in the editor: a connection string parameter PuggleDB
/// has no setting of its own for.
struct ParameterRow: Identifiable, Equatable {
    let id = UUID()
    var key: String
    var value: String
}

/// A PostgreSQL connection being made or edited: its settings, plus what the form shows separately (the host rows, the
/// other parameters, the password and the client certificate).
struct PostgresConnectionDraft: Equatable {
    var profile: PostgresProfile
    var folderID: UUID?
    /// The connection's tags ("env: production").
    var tags: [ConnectionTag] = []
    var hosts: [HostRow]
    var parameters: [ParameterRow]
    /// The password, or for AWS IAM the secret access key.
    var password = ""
    var clientCertificate: Data?
    var clientCertificateName: String?
    var clientCertificatePassword = ""
    var sshPassword = ""
    var sshPrivateKey: Data?
    var sshPrivateKeyPassphrase = ""
    var proxyPassword = ""
    /// For AWS IAM, the session token that comes with temporary credentials.
    var awsSessionToken = ""
    /// The kinds of secret the keychain may hold that the form hasn't shown: every one until they're read (or when they
    /// can't be), then those typed over meanwhile. Saving leaves them there unless they're typed, and a client certificate
    /// among them stays in use.
    var unseenSecrets: Set<SecretKind> = []

    /// A new connection, to PostgreSQL on this Mac.
    init() {
        self.init(profile: PostgresProfile(id: PostgresProfile.ID(UUID()), color: .default), folderID: nil)
    }

    init(saved: SavedConnection) {
        self.init(profile: saved.postgreSQL ?? PostgresProfile(id: saved.id, name: saved.name), folderID: saved.folderID)
        tags = saved.tags
    }

    private init(profile: PostgresProfile, folderID: UUID?) {
        self.profile = profile
        self.folderID = folderID
        hosts = Self.hostRows(profile.hosts)
        parameters = Self.parameterRows(profile.extraParameters)
    }

    /// A new connection from a connection string (a URI or key=value pairs), with the string's password.
    init(parsing text: String, library: LibraryModel) throws {
        let parsed = try PostgresConnectionString.parse(text)
        var profile = parsed.profile
        profile.id = PostgresProfile.ID(UUID())
        profile.color = .default
        profile.name = library.library.unusedName(parsed.profile.suggestedName)
        self.init(profile: profile, folderID: nil)
        password = parsed.password ?? ""
    }

    /// Fills the form from a connection string (From URI). The name, color, folder, certificates, SSH and proxy stay, and
    /// so do PuggleDB's own settings (the tree's, read-only). The sign-in method, the statement timeout, the search path
    /// and the AWS settings stay too unless the string sets them, as most strings have no way to.
    mutating func apply(connectionString text: String) throws {
        let parsed = try PostgresConnectionString.parse(text)
        let read = parsed.profile
        profile.hosts = read.hosts
        profile.targetSession = read.targetSession
        profile.database = read.database
        profile.username = read.username
        profile.sslMode = read.sslMode
        profile.applicationName = read.applicationName
        profile.connectTimeoutSeconds = read.connectTimeoutSeconds
        profile.kerberosServiceName = read.kerberosServiceName
        profile.extraParameters = read.extraParameters
        // A password in the string means signing in with it.
        if read.auth != .password || parsed.password != nil { profile.auth = read.auth }
        if let timeout = read.statementTimeoutSeconds { profile.statementTimeoutSeconds = timeout }
        if let path = read.searchPath { profile.searchPath = path }
        if let region = read.awsRegion { profile.awsRegion = region }
        if let key = read.awsAccessKeyID { profile.awsAccessKeyID = key }
        hosts = Self.hostRows(profile.hosts)
        parameters = Self.parameterRows(profile.extraParameters)
        if let newPassword = parsed.password { password = newPassword }
    }

    /// The servers as rows. PostgreSQL's own port (5432) is left for the field's placeholder to show, as for a new
    /// connection.
    private static func hostRows(_ hosts: [PostgresHost]) -> [HostRow] {
        let rows = hosts.map { HostRow(host: $0.host, port: $0.port == PostgresHost.defaultPort ? "" : String($0.port)) }
        return rows.isEmpty ? [HostRow(host: "localhost", port: "")] : rows
    }

    /// The other parameters as rows, in name order.
    private static func parameterRows(_ parameters: [String: String]) -> [ParameterRow] {
        parameters.sorted { $0.key < $1.key }.map { ParameterRow(key: $0.key, value: $0.value) }
    }

    /// The other parameters that have a name, trimmed, in the editor's order.
    var namedParameters: [(key: String, value: String)] {
        parameters.compactMap { row in
            let key = row.key.trimmingCharacters(in: .whitespaces)
            return key.isEmpty ? nil : (key, row.value.trimmingCharacters(in: .whitespaces))
        }
    }

    /// Whether an SSL mode checks the server's certificate, the only modes that use a certificate authority.
    static func verifiesCertificate(_ mode: PostgresSSLMode) -> Bool {
        mode == .verifyCA || mode == .verifyFull
    }

    /// The settings as they'll be saved: the host rows and the other parameters made into the profile's.
    func makeProfile() -> PostgresProfile {
        var result = profile
        result.name = result.name.trimmingCharacters(in: .whitespaces)
        result.hosts = hosts.compactMap { row in
            let host = row.host.trimmingCharacters(in: .whitespaces)
            return host.isEmpty ? nil : PostgresHost(host: host, port: Int(row.port) ?? PostgresHost.defaultPort)
        }
        result.extraParameters = Dictionary(namedParameters.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        result.tls.usesClientCertificate = clientCertificate != nil || (unseenSecrets.contains(.clientCertificate) && profile.tls.usesClientCertificate)
        if !Self.verifiesCertificate(result.sslMode) { result.tls.caCertificate = nil }
        return result
    }

    /// The secrets the settings use, for the keychain: those a setting no longer uses are left out (and so removed).
    var secrets: ConnectionSecrets {
        let ssh = profile.transport == .ssh ? profile.ssh : nil
        let signsInWithPassword = profile.auth == .password || profile.auth == .awsIAM
        return ConnectionSecrets(
            password: password.isEmpty || !signsInWithPassword ? nil : password,
            clientCertificate: clientCertificate,
            clientCertificatePassword: clientCertificate == nil || clientCertificatePassword.isEmpty ? nil : clientCertificatePassword,
            sshPassword: ssh?.authMethod == .password && !sshPassword.isEmpty ? sshPassword : nil,
            sshPrivateKey: ssh?.authMethod == .privateKey ? sshPrivateKey : nil,
            sshPrivateKeyPassphrase: ssh?.authMethod == .privateKey && sshPrivateKey != nil && !sshPrivateKeyPassphrase.isEmpty ? sshPrivateKeyPassphrase : nil,
            proxyPassword: profile.proxy != nil && !proxyPassword.isEmpty ? proxyPassword : nil,
            awsSessionToken: profile.auth == .awsIAM && !awsSessionToken.isEmpty ? awsSessionToken : nil
        )
    }

    /// The connection string the settings make, without the password.
    var connectionString: String { PostgresConnectionString.format(makeProfile()) }
}

// MARK: - The editor's state

@MainActor
@Observable
final class PostgresConnectionEditorState {
    enum Tab: String, CaseIterable, Identifiable {
        case server = "Server", authentication = "Authentication", tls = "TLS", ssh = "SSH", proxy = "Proxy", advanced = "Advanced"
        var id: Self { self }
    }

    let app: AppModel
    var draft: PostgresConnectionDraft
    let isNew: Bool
    var tab: Tab = .server
    var problem: String?
    var isSaving = false
    /// Whether the saved connection's secrets are being read from the keychain, which Test Connection and Save wait for.
    private(set) var isReadingSecrets = false
    /// Why the saved secrets couldn't be read, in a sentence; nil when they were. Saving then leaves them in the keychain
    /// as they are, but for those typed over.
    private(set) var secretsProblem: String?
    /// Test Connection's steps while it runs (or how it went).
    var testSteps: [ConnectionTestStep] = []
    var testResult: PostgresTestResult?
    var testFailure: String?
    var isTesting = false
    var showsTest = false
    private var testTask: Task<Void, Never>?
    @ObservationIgnored private var secretsTask: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false

    /// The settings as they were opened (with the saved secrets once they're read), to tell whether anything changed.
    private var openedDraft: PostgresConnectionDraft

    init(app: AppModel, draft: PostgresConnectionDraft, isNew: Bool) {
        var draft = draft
        if !isNew { draft.unseenSecrets = Set(SecretKind.allCases) }
        self.app = app
        self.draft = draft
        self.isNew = isNew
        openedDraft = draft
        if !isNew { readSecrets() }
    }

    /// Whether the settings were changed since they were opened.
    var hasChanges: Bool { draft != openedDraft }

    /// Reads the saved connection's secrets from the keychain into the form (again, for Try Again), or says why they
    /// couldn't be read.
    func readSecrets() {
        let id = draft.profile.id
        secretsProblem = nil
        isReadingSecrets = true
        secretsTask = Task {
            do {
                fillIn(try await app.library.secrets(for: id))
            } catch {
                secretsProblem = ConnectionEditorSecretsProblem.text(for: error)
            }
            isReadingSecrets = false
        }
    }

    /// Fills in the saved secrets, where nothing was typed while they were read.
    private func fillIn(_ secrets: ConnectionSecrets) {
        var typedOver: Set<SecretKind> = []
        func fill<Value: Equatable>(_ kind: SecretKind, _ field: WritableKeyPath<PostgresConnectionDraft, Value>, _ saved: Value) {
            if draft[keyPath: field] == openedDraft[keyPath: field] { draft[keyPath: field] = saved } else { typedOver.insert(kind) }
            openedDraft[keyPath: field] = saved
        }
        fill(.password, \.password, secrets.password ?? "")
        if secrets.clientCertificate != nil { fill(.clientCertificate, \.clientCertificateName, openedDraft.clientCertificateName ?? "Saved certificate") }
        fill(.clientCertificate, \.clientCertificate, secrets.clientCertificate)
        fill(.clientCertificatePassword, \.clientCertificatePassword, secrets.clientCertificatePassword ?? "")
        fill(.sshPassword, \.sshPassword, secrets.sshPassword ?? "")
        fill(.sshPrivateKey, \.sshPrivateKey, secrets.sshPrivateKey)
        fill(.sshPrivateKeyPassphrase, \.sshPrivateKeyPassphrase, secrets.sshPrivateKeyPassphrase ?? "")
        fill(.proxyPassword, \.proxyPassword, secrets.proxyPassword ?? "")
        fill(.awsSessionToken, \.awsSessionToken, secrets.awsSessionToken ?? "")
        // A certificate's password, and a key's passphrase, go with it.
        if typedOver.contains(.clientCertificate) { typedOver.insert(.clientCertificatePassword) }
        if typedOver.contains(.sshPrivateKey) { typedOver.insert(.sshPrivateKeyPassphrase) }
        draft.unseenSecrets = typedOver
        openedDraft.unseenSecrets = typedOver
    }

    var canSave: Bool { !isSaving }

    /// The name a connection saved without one gets: its first server's with the database, that no other connection
    /// has; nil while it has no host.
    var suggestedName: String? {
        let profile = draft.makeProfile()
        return profile.hosts.isEmpty ? nil : app.library.library.unusedName(profile.suggestedName)
    }

    /// Checks the settings, saves them (and the secrets), and returns the saved connection. The saved secrets are read
    /// first, so that one that isn't in the form yet is never taken for one removed; when they couldn't be, only those
    /// typed are saved.
    func save() async -> SavedConnection? {
        isSaving = true
        defer { isSaving = false }
        await secretsTask?.value
        // Cancel was pressed while the keychain kept it waiting.
        guard !isClosed else { return nil }
        problem = validate()
        guard problem == nil else { return nil }
        if draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty, let name = suggestedName { draft.profile.name = name }
        var saved = SavedConnection(postgreSQL: draft.makeProfile(), folderID: draft.folderID)
        saved.tags = draft.tags
        do {
            try await app.library.save(saved, secrets: draft.secrets, keeping: draft.unseenSecrets)
            return saved
        } catch {
            problem = OpenConnection.message(error)
            return nil
        }
    }

    /// What's missing or wrong, in a sentence, or nil.
    func validate() -> String? {
        let profile = draft.makeProfile()
        if profile.hosts.isEmpty {
            return "Type the server’s host name on the Server tab."
        }
        for row in draft.hosts where !row.port.isEmpty && (Int(row.port).map { !(1...65535).contains($0) } ?? true) {
            return "Port \(row.port) isn’t a port number (1 to 65535)."
        }
        if profile.username.trimmingCharacters(in: .whitespaces).isEmpty {
            return "Type the user name on the Authentication tab."
        }
        if profile.auth == .clientCertificate {
            if !profile.tls.usesClientCertificate {
                return "Signing in with a client certificate needs one: choose it on the TLS tab."
            }
            if profile.sslMode == .disable {
                return "A client certificate is sent over TLS: choose an SSL mode other than disable on the TLS tab."
            }
        }
        return parameterProblem()
    }

    /// Parameters PuggleDB has a setting of its own for, by the tab it's on.
    static let parametersWithSettings: [String: Tab] = [
        "host": .server, "port": .server, "dbname": .server, "target_session_attrs": .server,
        "user": .authentication, "krbsrvname": .authentication, "sslmode": .tls,
        "application_name": .advanced, "connect_timeout": .advanced,
    ]

    /// What's wrong with the other parameters, or nil.
    private func parameterProblem() -> String? {
        var seen: Set<String> = []
        for row in draft.parameters {
            let key = row.key.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                if !row.value.trimmingCharacters(in: .whitespaces).isEmpty { return "Name each of the other parameters on the Advanced tab." }
                continue
            }
            guard key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else {
                return "“\(key)” isn’t a parameter name: use letters, digits and underscores."
            }
            guard seen.insert(key).inserted else {
                return "\(key) is listed twice in the other parameters, on the Advanced tab."
            }
            switch key {
            case "password":
                return "Type the password on the Authentication tab: other parameters aren’t kept in your keychain."
            case "sslpassword":
                return "Type the certificate’s password on the TLS tab: other parameters aren’t kept in your keychain."
            default:
                if let tab = Self.parametersWithSettings[key] {
                    return "\(key) has a setting of its own, on the \(tab.rawValue) tab: set it there instead."
                }
            }
        }
        return nil
    }

    // MARK: Test Connection

    func test() {
        // The saved password may still be on its way from the keychain: the test waits for it.
        guard !isReadingSecrets else {
            testTask?.cancel()
            testTask = Task {
                await secretsTask?.value
                if !Task.isCancelled { test() }
            }
            return
        }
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
        let request = PostgresConnectionRequest(profile: draft.makeProfile(), secrets: draft.secrets)
        let connector = app.postgresConnector
        let progress: @Sendable (ConnectionTestStep) -> Void = { [weak self] step in
            Task { @MainActor in self?.record(step) }
        }
        testTask = Task {
            do {
                let result = try await connector.test(request, progress: progress)
                testResult = result
            } catch is CancellationError {
                testFailure = "Stopped."
            } catch {
                testFailure = OpenConnection.message(error)
            }
            isTesting = false
        }
    }

    private func record(_ step: ConnectionTestStep) {
        // DNS seed lists and finding a replica set's members are MongoDB's: skipped, they aren't listed.
        if step.outcome == .skipped, step.kind == .resolving || step.kind == .discovering { return }
        if let index = testSteps.firstIndex(where: { $0.kind == step.kind }) {
            testSteps[index] = step
        } else {
            testSteps.append(step)
        }
    }

    /// What to check when nothing took the connection at a server's port, which the failure's sentence doesn't say; nil
    /// for any other failure, and through an SSH tunnel or a proxy.
    var testAdvice: String? {
        let profile = draft.makeProfile()
        guard profile.transport != .ssh, profile.proxy == nil,
              profile.hosts.contains(where: { testFailure == "Couldn’t reach \($0.displayString): connection refused." }) else { return nil }
        return "Nothing takes connections there. Check that the PostgreSQL server is running, that the port is the one it listens on (its port setting), and, "
            + "on another machine, that it listens on the network (listen_addresses) and no firewall is in the way."
    }

    func stopTest() {
        testTask?.cancel()
        testTask = nil
        isTesting = false
    }

    /// Stops what's running for the editor: it's closing.
    func close() {
        isClosed = true
        stopTest()
    }

    // MARK: Bindings for the tabs

    /// A text field's binding to an optional setting: an empty field is nil.
    func text(_ keyPath: WritableKeyPath<PostgresProfile, String?>) -> Binding<String> {
        Binding(get: { self.draft.profile[keyPath: keyPath] ?? "" },
                set: { self.draft.profile[keyPath: keyPath] = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 })
    }

    /// A text field's binding to an optional number: only digits are kept, and an empty field is nil.
    func number(_ keyPath: WritableKeyPath<PostgresProfile, Int?>) -> Binding<String> {
        Binding(get: { self.draft.profile[keyPath: keyPath].map(String.init) ?? "" },
                set: { self.draft.profile[keyPath: keyPath] = Int($0.filter(\.isNumber)) })
    }
}

// MARK: - The editor

struct PostgresConnectionEditorView: View {
    @Bindable var editor: PostgresConnectionEditorState
    /// Called with the saved connection (nil when cancelled), and whether to connect to it.
    let finish: (SavedConnection?, Bool) -> Void
    @State private var showsURISheet = false

    var body: some View {
        VStack(spacing: 0) {
            ConnectionEditorHeader(title: editor.isNew ? "New PostgreSQL Connection" : "Edit PostgreSQL Connection", name: $editor.draft.profile.name,
                                   color: $editor.draft.profile.color, folderID: $editor.draft.folderID, folders: editor.app.library.folders,
                                   tags: $editor.draft.tags,
                                   tagSuggestions: ConnectionTagInput.suggestions(from: editor.app.library.connections, excluding: editor.draft.profile.id),
                                   namePlaceholder: editor.suggestedName ?? "Connection name")
            Divider()
            Picker("Settings", selection: $editor.tab) {
                ForEach(PostgresConnectionEditorState.Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            ScrollView {
                Group {
                    switch editor.tab {
                    case .server: PostgresServerTab(editor: editor, showURI: { showsURISheet = true })
                    case .authentication: PostgresAuthenticationTab(editor: editor)
                    case .tls: PostgresTLSTab(editor: editor)
                    case .ssh:
                        SSHTunnelForm(transport: $editor.draft.profile.transport, settings: $editor.draft.profile.ssh, password: $editor.draft.sshPassword,
                                      privateKey: $editor.draft.sshPrivateKey, passphrase: $editor.draft.sshPrivateKeyPassphrase)
                    case .proxy:
                        ProxyForm(settings: $editor.draft.profile.proxy, password: $editor.draft.proxyPassword,
                                  throughSSH: editor.draft.profile.transport == .ssh)
                    case .advanced: PostgresAdvancedTab(editor: editor)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            // A long list of other parameters scrolls rather than making the sheet taller than its window, or than a small display.
            .editorTabsHeight()
            if let problem = editor.secretsProblem {
                ConnectionEditorSecretsProblem(text: problem) { editor.readSecrets() }
            }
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
        .frame(width: 700)
        .sheet(isPresented: $editor.showsTest) { PostgresTestConnectionView(editor: editor) }
        .sheet(isPresented: $showsURISheet) {
            ConnectionStringSheet(placeholder: "postgresql://",
                                  explanation: "Paste a connection string, a postgresql:// URI or key=value pairs, to fill in the settings, or copy the one these settings make. The password is never shown here.",
                                  current: { editor.draft.connectionString },
                                  use: { try editor.draft.apply(connectionString: $0) },
                                  close: { showsURISheet = false })
        }
    }
}

// MARK: - Server

private struct PostgresServerTab: View {
    @Bindable var editor: PostgresConnectionEditorState
    let showURI: () -> Void

    private var hasSeveralHosts: Bool { editor.draft.hosts.count > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: hasSeveralHosts ? "Servers:" : "Server:") {
                VStack(alignment: .leading, spacing: 6) {
                    if hasSeveralHosts {
                        ForEach(Array(editor.draft.hosts.enumerated()), id: \.element.id) { index, _ in
                            HStack(spacing: 6) {
                                TextField("host", text: hostBinding(index))
                                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240)
                                    .accessibilityLabel("Server \(index + 1), its host")
                                Text(":").foregroundStyle(Theme.textSecondary)
                                TextField(String(PostgresHost.defaultPort), text: portBinding(index))
                                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                                    .accessibilityLabel("Server \(index + 1), its port")
                                Button {
                                    editor.draft.hosts.remove(at: index)
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .help("Remove this server")
                                .accessibilityLabel("Remove server \(index + 1)")
                            }
                        }
                    } else {
                        HStack(spacing: 10) {
                            TextField("localhost", text: hostBinding(0))
                                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260)
                                .accessibilityLabel("Server")
                            Text("Port:").font(.db(12.5))
                            TextField(String(PostgresHost.defaultPort), text: portBinding(0))
                                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 80)
                                .accessibilityLabel("Port")
                        }
                    }
                    Button {
                        editor.draft.hosts.append(HostRow(host: "", port: ""))
                    } label: {
                        Label("Add Server", systemImage: "plus")
                    }
                    .buttonStyle(.link)
                    .help("Add a server to try when the ones before it don’t answer, or aren’t the kind the target session asks for")
                }
            }
            // Shown with several servers, or when a connection string chose one for a single server.
            if hasSeveralHosts || editor.draft.profile.targetSession != .any {
                FormRow(label: "Target session:") {
                    Picker("Target session", selection: $editor.draft.profile.targetSession) {
                        ForEach(PostgresTargetSession.allCases, id: \.self) { target in Text(Self.title(target)).tag(target) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Note(text: "PuggleDB tries the servers in order and stays with the first one that answers and is the kind chosen here: the primary takes writes, a standby only reads.")
            }
            FormRow(label: "Database:") {
                TextField("postgres", text: $editor.draft.profile.database)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                    .accessibilityLabel("Database")
            }
            Note(text: "The database PuggleDB connects to first, and the one the tree opens with.")
            FormRow(label: "") {
                Toggle("Show all databases", isOn: $editor.draft.profile.showsAllDatabases)
                    .toggleStyle(.checkbox)
            }
            Note(text: "The tree lists every database you may connect to, not just this one.")
            FormRow(label: "") {
                Toggle("Hide system schemas and template databases", isOn: $editor.draft.profile.hidesSystemObjects)
                    .toggleStyle(.checkbox)
            }
            Note(text: "pg_catalog, information_schema and the template databases stay out of the tree. SQL still reaches them.")
            Divider().padding(.vertical, 4)
            FormRow(label: "Connection string:") {
                Button("From URI / To URI…", action: showURI)
            }
        }
        .padding(.top, 4)
    }

    private func hostBinding(_ index: Int) -> Binding<String> {
        Binding(get: { editor.draft.hosts.indices.contains(index) ? editor.draft.hosts[index].host : "" },
                set: { if editor.draft.hosts.indices.contains(index) { editor.draft.hosts[index].host = $0 } })
    }

    private func portBinding(_ index: Int) -> Binding<String> {
        Binding(get: { editor.draft.hosts.indices.contains(index) ? editor.draft.hosts[index].port : "" },
                set: { if editor.draft.hosts.indices.contains(index) { editor.draft.hosts[index].port = $0.filter(\.isNumber) } })
    }

    static func title(_ target: PostgresTargetSession) -> String {
        switch target {
        case .any: "Any server"
        case .readWrite: "A server that takes writes"
        case .readOnly: "A read-only server"
        case .primary: "The primary"
        case .standby: "A standby"
        case .preferStandby: "A standby, else any server"
        }
    }
}

// MARK: - Authentication

private struct PostgresAuthenticationTab: View {
    @Bindable var editor: PostgresConnectionEditorState
    @State private var showsPassword = false

    private var method: PostgresAuthMethod { editor.draft.profile.auth }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Authentication:") {
                Picker("Authentication", selection: $editor.draft.profile.auth) {
                    ForEach(PostgresAuthMethod.allCases, id: \.self) { method in
                        Text(Self.title(method)).tag(method)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            FormRow(label: "User name:") {
                TextField(method == .awsIAM ? "The database user" : "", text: $editor.draft.profile.username)
                    .textFieldStyle(.roundedBorder).frame(width: 300)
                    .accessibilityLabel("User name")
            }
            switch method {
            case .password:
                FormRow(label: "Password:") {
                    Group {
                        if showsPassword {
                            TextField("", text: $editor.draft.password)
                        } else {
                            SecureField("", text: $editor.draft.password)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 300)
                    .accessibilityLabel("Password")
                    Button {
                        showsPassword.toggle()
                    } label: {
                        Image(systemName: showsPassword ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(showsPassword ? "Hide the password" : "Show the password")
                    .accessibilityLabel(showsPassword ? "Hide the password" : "Show the password")
                }
                Note(text: "The password is kept in your keychain, never in PuggleDB’s files.")
                Note(text: "PuggleDB signs in the way the server asks: with SCRAM-SHA-256 (and channel binding over TLS), MD5, or the password itself, as for LDAP, RADIUS and PAM accounts.")
            case .none:
                Note(text: "Connects with the user name alone, for servers set to trust the connection. Use this only for a server on your own Mac or a trusted network.")
            case .clientCertificate:
                Note(text: "Signs in with the client certificate chosen on the TLS tab. The server checks that it was issued to this user.")
            case .kerberos:
                FormRow(label: "Service name:") {
                    TextField("postgres", text: editor.text(\.kerberosServiceName))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                        .accessibilityLabel("Service name")
                }
                Note(text: "Signs in with your Kerberos ticket: get one first, with Ticket Viewer or kinit. PuggleDB keeps no password for it. Change the service name only when the server’s krb_srvname isn’t postgres.")
            case .awsIAM:
                FormRow(label: "Access key ID:") {
                    TextField("Optional", text: editor.text(\.awsAccessKeyID))
                        .textFieldStyle(.roundedBorder).frame(width: 300)
                        .accessibilityLabel("Access key ID")
                }
                FormRow(label: "Secret access key:") {
                    SecureField("", text: $editor.draft.password).textFieldStyle(.roundedBorder).frame(width: 300)
                        .accessibilityLabel("Secret access key")
                }
                FormRow(label: "Session token:") {
                    SecureField("For temporary credentials", text: $editor.draft.awsSessionToken).textFieldStyle(.roundedBorder).frame(width: 300)
                        .accessibilityLabel("Session token")
                }
                FormRow(label: "Region:") {
                    TextField("From the host name", text: editor.text(\.awsRegion))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                        .accessibilityLabel("Region")
                }
                Note(text: "Signs in with an IAM authentication token for the user, made from your AWS credentials. The secret access key and the session token are kept in your keychain. Leave all three empty to use AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN from the environment PuggleDB was opened in (only when it’s opened from Terminal).")
                Note(text: "Leave the region empty to read it from the host name (….us-east-1.rds.amazonaws.com).")
            }
        }
        .padding(.top, 4)
    }

    static func title(_ method: PostgresAuthMethod) -> String {
        switch method {
        case .password: "User Name and Password"
        case .none: "None (user name only)"
        case .clientCertificate: "Client Certificate"
        case .kerberos: "Kerberos (GSSAPI)"
        case .awsIAM: "AWS IAM"
        }
    }
}

// MARK: - TLS

struct PostgresTLSTab: View {
    @Bindable var editor: PostgresConnectionEditorState

    /// Whether the server's certificate must be signed by the connection's own certificate authority, rather than one
    /// macOS trusts.
    private var usesOwnAuthority: Binding<Bool> {
        Binding(get: { editor.draft.profile.tls.caCertificate != nil }, set: { own in
            if !own { editor.draft.profile.tls.caCertificate = nil }
            if own, editor.draft.profile.tls.caCertificate == nil { chooseCA() }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "SSL mode:") {
                Picker("SSL mode", selection: $editor.draft.profile.sslMode) {
                    ForEach(PostgresSSLMode.allCases, id: \.self) { mode in
                        HStack(spacing: 10) {
                            Text(mode.rawValue).font(.code(12)).frame(width: 82, alignment: .leading)
                            Text(Self.explanation(mode)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            Note(text: "Only verify-ca and verify-full make sure it’s the real server: with the others, someone between you and the server could pose as it.")
            if PostgresConnectionDraft.verifiesCertificate(editor.draft.profile.sslMode) {
                FormRow(label: "Server certificate:") {
                    Picker("Server certificate", selection: usesOwnAuthority) {
                        Text("Trusted by macOS").tag(false)
                        Text("Signed by my own certificate authority").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                }
                if let ca = editor.draft.profile.tls.caCertificate {
                    FormRow(label: "Certificate authority:") {
                        Text(ca.fileName).font(.code(12))
                        Button("Choose…", action: chooseCA)
                            .accessibilityLabel("Choose the certificate authority’s certificate")
                    }
                }
            }
            Divider().padding(.vertical, 4)
            FormRow(label: "Client certificate:") {
                if let name = editor.draft.clientCertificateName ?? (editor.draft.clientCertificate != nil ? "Saved certificate" : nil) {
                    Text(name).font(.code(12))
                    Button("Remove") {
                        editor.draft.clientCertificate = nil
                        editor.draft.clientCertificateName = nil
                        editor.draft.clientCertificatePassword = ""
                    }
                    .accessibilityLabel("Remove the client certificate")
                }
                Button("Choose…", action: chooseClientCertificate)
                    .accessibilityLabel("Choose your client certificate")
            }
            if editor.draft.clientCertificate != nil {
                FormRow(label: "Certificate password:") {
                    SecureField("If it has one", text: $editor.draft.clientCertificatePassword)
                        .textFieldStyle(.roundedBorder).frame(width: 240)
                        .accessibilityLabel("Certificate password")
                }
            }
            Note(text: "A .p12 file holding your certificate and its private key, for servers that ask for one and for signing in with it. PuggleDB keeps it in your keychain.")
        }
        .padding(.top, 4)
    }

    func chooseCA() {
        guard let ca = CertificateChooser.certificateAuthority(refuse: { editor.problem = $0 }) else { return }
        editor.draft.profile.tls.caCertificate = ca
        editor.problem = nil
    }

    private func chooseClientCertificate() {
        guard let certificate = CertificateChooser.clientCertificate() else { return }
        editor.draft.clientCertificate = certificate.data
        editor.draft.clientCertificateName = certificate.fileName
    }

    /// What a mode does, in a line.
    static func explanation(_ mode: PostgresSSLMode) -> String {
        switch mode {
        case .disable: "Never uses TLS."
        case .allow: "Uses TLS only when the server insists on it."
        case .prefer: "Uses TLS when the server offers it, else connects without."
        case .require: "Always uses TLS, without checking the server’s certificate."
        case .verifyCA: "Always uses TLS, with a certificate from an authority you trust."
        case .verifyFull: "Always uses TLS, with a trusted certificate for this host name."
        }
    }
}

// MARK: - Advanced

private struct PostgresAdvancedTab: View {
    @Bindable var editor: PostgresConnectionEditorState

    /// Parameters naming certificate files, which PuggleDB doesn't read: it keeps certificates in its own settings.
    private static let certificateFiles: Set<String> = ["sslrootcert", "sslcert", "sslkey", "sslcrl", "sslcrldir"]
    /// The parameter naming a password file, which PuggleDB doesn't read either: passwords go in the keychain.
    private static let passwordFile = "passfile"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Application name:") {
                TextField("PuggleDB", text: editor.text(\.applicationName))
                    .textFieldStyle(.roundedBorder).frame(width: 220)
                    .accessibilityLabel("Application name")
            }
            Note(text: "How the server’s activity and logs name this connection.")
            FormRow(label: "Connect timeout (s):") { number(\.connectTimeoutSeconds, placeholder: "15").accessibilityLabel("Connect timeout in seconds") }
            FormRow(label: "Statement timeout (s):") { number(\.statementTimeoutSeconds, placeholder: "No limit").accessibilityLabel("Statement timeout in seconds") }
            Note(text: "Leave a field empty to use the default shown in gray. A statement still running when its timeout is up is stopped.")
            FormRow(label: "Search path:") {
                TextField("The server’s", text: editor.text(\.searchPath))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                    .accessibilityLabel("Search path")
            }
            Note(text: "The schemas to look in for names given without one, in order, separated by commas: shop, public.")
            Divider().padding(.vertical, 4)
            FormRow(label: "") {
                Toggle("Read-only", isOn: $editor.draft.profile.isReadOnly)
                    .toggleStyle(.checkbox)
            }
            Note(text: "PuggleDB won’t change anything on this connection: no edits, inserts, deletes or drops, and its transactions are read-only. The server’s own permissions aren’t changed.")
            Divider().padding(.vertical, 4)
            FormRow(label: "Other parameters:") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(editor.draft.parameters.enumerated()), id: \.element.id) { index, row in
                        HStack(spacing: 6) {
                            TextField("name", text: keyBinding(index))
                                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 160)
                                .accessibilityLabel("Other parameter \(index + 1), its name")
                            Text("=").foregroundStyle(Theme.textSecondary)
                            TextField("value", text: valueBinding(index))
                                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                                .accessibilityLabel("Other parameter \(index + 1), its value")
                            Button {
                                editor.draft.parameters.remove(at: index)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove this parameter")
                            .accessibilityLabel("Remove other parameter \(index + 1)")
                            if Self.namesFile(row.key) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(Theme.warning)
                                    .help("PuggleDB doesn’t read this file")
                                    .accessibilityLabel("PuggleDB doesn’t read this file")
                            }
                        }
                    }
                    Button {
                        editor.draft.parameters.append(ParameterRow(key: "", value: ""))
                    } label: {
                        Label("Add Parameter", systemImage: "plus")
                    }
                    .buttonStyle(.link)
                }
            }
            Note(text: "Connection string parameters PuggleDB has no setting for, such as keepalives_idle or options, kept as you write them.")
            let keys = editor.draft.namedParameters.map(\.key)
            let certificates = keys.filter(Self.certificateFiles.contains)
            if !certificates.isEmpty {
                Note(text: "\(Self.list(certificates)) \(certificates.count == 1 ? "names a file" : "name files") PuggleDB doesn’t read: it keeps certificates in its own settings instead. Choose them on the TLS tab (a client certificate as a .p12 file).",
                     color: Theme.warning)
            }
            if keys.contains(Self.passwordFile) {
                Note(text: "passfile names a file PuggleDB doesn’t read: it keeps the password in your keychain instead. Type it on the Authentication tab.",
                     color: Theme.warning)
            }
        }
        .padding(.top, 4)
    }

    private func number(_ keyPath: WritableKeyPath<PostgresProfile, Int?>, placeholder: String) -> some View {
        TextField(placeholder, text: editor.number(keyPath))
            .textFieldStyle(.roundedBorder)
            .font(.code(12))
            .frame(width: 110)
    }

    private func keyBinding(_ index: Int) -> Binding<String> {
        Binding(get: { editor.draft.parameters.indices.contains(index) ? editor.draft.parameters[index].key : "" },
                set: { if editor.draft.parameters.indices.contains(index) { editor.draft.parameters[index].key = $0 } })
    }

    private func valueBinding(_ index: Int) -> Binding<String> {
        Binding(get: { editor.draft.parameters.indices.contains(index) ? editor.draft.parameters[index].value : "" },
                set: { if editor.draft.parameters.indices.contains(index) { editor.draft.parameters[index].value = $0 } })
    }

    private static func namesFile(_ key: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespaces)
        return certificateFiles.contains(key) || key == passwordFile
    }

    /// "a", "a and b", "a, b and c".
    private static func list(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }
}

// MARK: - Test Connection

/// Test Connection's sheet for a PostgreSQL connection: Connected says the server's version and whether TLS is on.
struct PostgresTestConnectionView: View {
    @Bindable var editor: PostgresConnectionEditorState

    var body: some View {
        ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                            steps: editor.testSteps, connected: editor.testResult.map(Self.summary),
                            failure: editor.testFailure, stop: { editor.stopTest() }, done: { editor.showsTest = false },
                            saysFailureOnce: true, advice: editor.testAdvice)
    }

    /// "PostgreSQL 17.2, TLS 1.3", or "…, without TLS".
    static func summary(_ result: PostgresTestResult) -> String {
        "PostgreSQL \(result.serverVersion.short), " + (result.tlsVersion ?? "without TLS")
    }
}
