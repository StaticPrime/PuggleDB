import AppKit
import PuggleDBKit
import SwiftUI

/// How a connection reaches its servers, as the editor's Server tab chooses it.
enum ServerType: String, CaseIterable, Identifiable {
    case standalone, replicaSet, sharded, srv

    var id: Self { self }

    var title: String {
        switch self {
        case .standalone: "Standalone"
        case .replicaSet: "Replica Set"
        case .sharded: "Sharded Cluster"
        case .srv: "DNS Seed List (mongodb+srv)"
        }
    }
}

/// A connection being made or edited: its settings, plus what the form shows separately (how it reaches its servers,
/// the host rows, the password and the client certificate).
struct ConnectionDraft: Equatable {
    var profile: ConnectionProfile
    var folderID: UUID?
    /// The connection's tags ("env: production").
    var tags: [ConnectionTag] = []
    var serverType: ServerType
    var hosts: [HostRow]
    var srvHost: String
    var password = ""
    var clientCertificate: Data?
    var clientCertificateName: String?
    var clientCertificatePassword = ""
    var sshPassword = ""
    var sshPrivateKey: Data?
    var sshPrivateKeyPassphrase = ""
    var proxyPassword = ""
    var awsSessionToken = ""
    /// The kinds of secret the keychain may hold that the form hasn't shown: every one until they're read (or when they
    /// can't be), then those typed over meanwhile. Saving leaves them there unless they're typed, and a client certificate
    /// among them stays in use.
    var unseenSecrets: Set<SecretKind> = []

    /// A new connection to localhost.
    init(library: LibraryModel) {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.name = ""
        self.init(profile: profile, folderID: nil)
    }

    init(saved: SavedConnection) {
        self.init(profile: saved.mongoDB ?? ConnectionProfile(id: saved.id, name: saved.name), folderID: saved.folderID)
        tags = saved.tags
    }

    private init(profile: ConnectionProfile, folderID: UUID?) {
        self.profile = profile
        self.folderID = folderID
        switch profile.endpoint {
        case .srv(let hostname):
            serverType = .srv
            srvHost = hostname
            hosts = [HostRow(host: "localhost", port: "")]
        case .hosts(let addresses):
            srvHost = ""
            hosts = addresses.map { HostRow(host: $0.host, port: $0.port.map(String.init) ?? "") }
            if hosts.isEmpty { hosts = [HostRow(host: "localhost", port: "")] }
            if profile.replicaSetName?.isEmpty == false {
                serverType = .replicaSet
            } else {
                serverType = addresses.count > 1 ? .sharded : .standalone
            }
        }
    }

    /// A new connection from a connection string, with the string's password.
    init(parsing text: String, library: LibraryModel) throws {
        let components = try ConnectionString.parse(text)
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.apply(components)
        profile.name = library.library.unusedName(components.endpoint.suggestedConnectionName.isEmpty
                                                  ? "New Connection" : components.endpoint.suggestedConnectionName)
        self.init(profile: profile, folderID: nil)
        password = components.password ?? ""
    }

    init?(connectionString text: String, library: LibraryModel) {
        guard let draft = try? ConnectionDraft(parsing: text, library: library) else { return nil }
        self = draft
    }

    /// Fills the form from a connection string (From URI): the name, color, folder and certificates stay.
    mutating func apply(connectionString text: String) throws {
        let components = try ConnectionString.parse(text)
        profile.apply(components)
        let refreshed = ConnectionDraft(profile: profile, folderID: folderID)
        serverType = refreshed.serverType
        hosts = refreshed.hosts
        srvHost = refreshed.srvHost
        if let newPassword = components.password { password = newPassword }
    }

    /// The settings as they'll be saved: the Server tab's choice made into the endpoint.
    func makeProfile() -> ConnectionProfile {
        var result = profile
        switch serverType {
        case .srv:
            result.endpoint = .srv(hostname: srvHost.trimmingCharacters(in: .whitespaces))
        case .standalone:
            let first = hosts.first ?? HostRow(host: "localhost", port: "")
            result.endpoint = .hosts([HostAddress(host: first.host.trimmingCharacters(in: .whitespaces), port: Int(first.port))])
            result.replicaSetName = nil
        case .replicaSet, .sharded:
            result.endpoint = .hosts(hosts.filter { !$0.host.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { HostAddress(host: $0.host.trimmingCharacters(in: .whitespaces), port: Int($0.port)) })
            if serverType == .sharded { result.replicaSetName = nil }
        }
        result.name = result.name.trimmingCharacters(in: .whitespaces)
        result.tls.usesClientCertificate = clientCertificate != nil || (unseenSecrets.contains(.clientCertificate) && profile.tls.usesClientCertificate)
        return result
    }

    /// The secrets the settings use, for the keychain: those a setting no longer uses are left out (and so removed).
    var secrets: ConnectionSecrets {
        let ssh = profile.transport == .ssh ? profile.ssh : nil
        return ConnectionSecrets(
            password: password.isEmpty || !profile.auth.mechanism.usesPassword ? nil : password,
            clientCertificate: clientCertificate,
            clientCertificatePassword: clientCertificate == nil || clientCertificatePassword.isEmpty ? nil : clientCertificatePassword,
            sshPassword: ssh?.authMethod == .password && !sshPassword.isEmpty ? sshPassword : nil,
            sshPrivateKey: ssh?.authMethod == .privateKey ? sshPrivateKey : nil,
            sshPrivateKeyPassphrase: ssh?.authMethod == .privateKey && sshPrivateKey != nil && !sshPrivateKeyPassphrase.isEmpty ? sshPrivateKeyPassphrase : nil,
            proxyPassword: profile.proxy != nil && !proxyPassword.isEmpty ? proxyPassword : nil,
            awsSessionToken: profile.auth.mechanism == .aws && !awsSessionToken.isEmpty ? awsSessionToken : nil
        )
    }

    /// The connection string the settings make, without the password.
    var connectionString: String { ConnectionString.format(makeProfile()) }
}

// MARK: - The editor's state

@MainActor
@Observable
final class ConnectionEditorState {
    enum Tab: String, CaseIterable, Identifiable {
        case server = "Server", authentication = "Authentication", tls = "TLS", ssh = "SSH", proxy = "Proxy", advanced = "Advanced"
        var id: Self { self }
    }

    let app: AppModel
    var draft: ConnectionDraft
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
    var testResult: ConnectionTestResult?
    var testFailure: String?
    var isTesting = false
    var showsTest = false
    private var testTask: Task<Void, Never>?
    @ObservationIgnored private var secretsTask: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false

    /// The settings as they were opened (with the saved secrets once they're read), to tell whether anything changed.
    private var openedDraft: ConnectionDraft

    init(app: AppModel, draft: ConnectionDraft, isNew: Bool) {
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
        func fill<Value: Equatable>(_ kind: SecretKind, _ field: WritableKeyPath<ConnectionDraft, Value>, _ saved: Value) {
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

    /// The name a connection saved without one gets: its first server's with the port (or the seed list's host), that no
    /// other connection has; nil while it has no host.
    var suggestedName: String? {
        let name = draft.makeProfile().endpoint.suggestedConnectionName
        return name.isEmpty ? nil : app.library.library.unusedName(name)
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
        var saved = SavedConnection(mongoDB: draft.makeProfile(), folderID: draft.folderID)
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
        switch draft.serverType {
        case .srv:
            if draft.srvHost.trimmingCharacters(in: .whitespaces).isEmpty { return "Type the cluster’s host name on the Server tab." }
        default:
            if case .hosts(let hosts) = profile.endpoint, hosts.isEmpty || hosts.contains(where: { $0.host.isEmpty }) {
                return "Type each server’s host name on the Server tab."
            }
            for row in draft.hosts where !row.port.isEmpty && (Int(row.port).map { !(1...65535).contains($0) } ?? true) {
                return "Port \(row.port) isn’t a port number (1 to 65535)."
            }
        }
        if draft.serverType == .replicaSet, (profile.replicaSetName ?? "").isEmpty, profile.endpoint.isSRV == false {
            return "Type the replica set’s name on the Server tab."
        }
        if profile.auth.requiresCredentials, profile.auth.mechanism != .x509, profile.auth.username.isEmpty {
            return "Type the user name on the Authentication tab."
        }
        if profile.auth.mechanism == .x509, !profile.tls.usesClientCertificate {
            return "X.509 signs in with a client certificate: choose one on the TLS tab."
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
        let request = ConnectionRequest(profile: draft.makeProfile(), secrets: draft.secrets)
        let connector = app.connector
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
        guard profile.transport != .ssh, profile.proxy == nil, case .hosts(let hosts) = profile.endpoint,
              hosts.contains(where: { testFailure == "Couldn’t reach \(HostAddress(host: $0.host, port: $0.effectivePort).displayString): connection refused." })
        else { return nil }
        return "Nothing takes connections there. Check that the MongoDB server is running, that the port is the one it listens on (net.port), and, on "
            + "another machine, that it listens on the network (net.bindIp) and no firewall is in the way."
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
}

// MARK: - The editor

struct ConnectionEditorView: View {
    @Bindable var editor: ConnectionEditorState
    /// Called with the saved connection (nil when cancelled), and whether to connect to it.
    let finish: (SavedConnection?, Bool) -> Void
    @State private var showsURISheet = false

    var body: some View {
        VStack(spacing: 0) {
            ConnectionEditorHeader(title: editor.isNew ? "New Connection" : "Edit Connection", name: $editor.draft.profile.name,
                                   color: $editor.draft.profile.color, folderID: $editor.draft.folderID, folders: editor.app.library.folders,
                                   tags: $editor.draft.tags,
                                   tagSuggestions: ConnectionTagInput.suggestions(from: editor.app.library.connections, excluding: editor.draft.profile.id),
                                   namePlaceholder: editor.suggestedName ?? "Connection name")
            Divider()
            Picker("Settings", selection: $editor.tab) {
                ForEach(ConnectionEditorState.Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            ScrollView {
                Group {
                    switch editor.tab {
                    case .server: ServerTab(editor: editor, showURI: { showsURISheet = true })
                    case .authentication: AuthenticationTab(editor: editor)
                    case .tls: TLSTab(editor: editor)
                    case .ssh:
                        SSHTunnelForm(transport: $editor.draft.profile.transport, settings: $editor.draft.profile.ssh, password: $editor.draft.sshPassword,
                                      privateKey: $editor.draft.sshPrivateKey, passphrase: $editor.draft.sshPrivateKeyPassphrase)
                    case .proxy:
                        ProxyForm(settings: $editor.draft.profile.proxy, password: $editor.draft.proxyPassword,
                                  throughSSH: editor.draft.profile.transport == .ssh)
                    case .advanced: AdvancedTab(editor: editor)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            // A long tab scrolls rather than making the sheet taller than its window, or than a small display.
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
        .sheet(isPresented: $editor.showsTest) { TestConnectionView(editor: editor) }
        .sheet(isPresented: $showsURISheet) {
            ConnectionStringSheet(placeholder: "mongodb://",
                                  explanation: "Paste a connection string to fill in the settings, or copy the one these settings make. The password is never shown here.",
                                  current: { editor.draft.connectionString },
                                  use: { try editor.draft.apply(connectionString: $0) },
                                  close: { showsURISheet = false })
        }
    }
}

// MARK: - Server

private struct ServerTab: View {
    @Bindable var editor: ConnectionEditorState
    let showURI: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Connection type:") {
                Picker("Connection type", selection: $editor.draft.serverType) {
                    ForEach(ServerType.allCases) { type in Text(type.title).tag(type) }
                }
                .labelsHidden()
                .frame(width: 280)
            }
            switch editor.draft.serverType {
            case .standalone:
                FormRow(label: "Server:") {
                    TextField("localhost", text: hostBinding(0))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260)
                        .accessibilityLabel("Server")
                    Text("Port:").font(.db(12.5))
                    TextField("27017", text: portBinding(0))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 80)
                        .accessibilityLabel("Port")
                }
            case .replicaSet, .sharded:
                FormRow(label: editor.draft.serverType == .replicaSet ? "Members:" : "Routers (mongos):") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(editor.draft.hosts.enumerated()), id: \.element.id) { index, _ in
                            HStack(spacing: 6) {
                                TextField("host", text: hostBinding(index))
                                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240)
                                    .accessibilityLabel("Server \(index + 1), its host")
                                Text(":").foregroundStyle(Theme.textSecondary)
                                TextField("27017", text: portBinding(index))
                                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                                    .accessibilityLabel("Server \(index + 1), its port")
                                Button {
                                    editor.draft.hosts.remove(at: index)
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .disabled(editor.draft.hosts.count < 2)
                                .help("Remove this server")
                                .accessibilityLabel("Remove server \(index + 1)")
                            }
                        }
                        Button {
                            editor.draft.hosts.append(HostRow(host: "", port: ""))
                        } label: {
                            Label("Add Server", systemImage: "plus")
                        }
                        .buttonStyle(.link)
                    }
                }
                if editor.draft.serverType == .replicaSet {
                    FormRow(label: "Replica set name:") {
                        TextField("rs0", text: optional(\.replicaSetName))
                            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                            .accessibilityLabel("Replica set name")
                    }
                    Note(text: "List one or more members: PuggleDB finds the others and the primary from them.")
                }
            case .srv:
                FormRow(label: "Server:") {
                    TextField("cluster0.example.net", text: $editor.draft.srvHost)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 340)
                        .accessibilityLabel("Server")
                }
                Note(text: "The cluster’s servers and options come from its DNS records (SRV and TXT). TLS is on unless you turn it off.")
                FormRow(label: "Replica set name:") {
                    TextField("Optional", text: optional(\.replicaSetName))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                        .accessibilityLabel("Replica set name")
                }
            }
            if editor.draft.serverType != .standalone {
                FormRow(label: "Read preference:") {
                    Picker("Read preference", selection: $editor.draft.profile.readPreference) {
                        ForEach(ReadPreference.allCases, id: \.self) { mode in Text(mode.displayName).tag(mode) }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                }
                Note(text: "Primary reads always see the latest data. Reading from secondaries spreads the load, but they can lag a little behind.")
            }
            Divider().padding(.vertical, 4)
            FormRow(label: "") {
                Toggle("Read-only", isOn: $editor.draft.profile.isReadOnly)
                    .toggleStyle(.checkbox)
            }
            Note(text: "PuggleDB won’t change anything on this connection: no edits, inserts, deletes or drops. The server’s own permissions aren’t changed.")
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

    private func optional(_ keyPath: WritableKeyPath<ConnectionProfile, String?>) -> Binding<String> {
        Binding(get: { editor.draft.profile[keyPath: keyPath] ?? "" },
                set: { editor.draft.profile[keyPath: keyPath] = $0.isEmpty ? nil : $0 })
    }
}

// MARK: - Authentication

private struct AuthenticationTab: View {
    @Bindable var editor: ConnectionEditorState
    @State private var showsPassword = false

    private var mechanism: Authentication.Mechanism { editor.draft.profile.auth.mechanism }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Authentication:") {
                Picker("Authentication", selection: $editor.draft.profile.auth.mechanism) {
                    ForEach(Authentication.Mechanism.allCases, id: \.self) { mechanism in
                        Text(Self.title(mechanism)).tag(mechanism)
                    }
                }
                .labelsHidden()
                .frame(width: 300)
            }
            switch mechanism {
            case .none:
                Note(text: "Connects without signing in. Use this only for a server on your own Mac or a trusted network.")
            case .x509:
                FormRow(label: "User name:") {
                    TextField("From the certificate", text: $editor.draft.profile.auth.username)
                        .textFieldStyle(.roundedBorder).frame(width: 300)
                        .accessibilityLabel("User name")
                }
                Note(text: "Signs in with the client certificate chosen on the TLS tab. Leave the user name empty to use the certificate’s subject.")
            case .gssapi:
                FormRow(label: "User principal:") {
                    TextField("user@EXAMPLE.COM", text: $editor.draft.profile.auth.username)
                        .textFieldStyle(.roundedBorder).frame(width: 300)
                        .accessibilityLabel("User principal")
                }
                FormRow(label: "Service name:") {
                    property(Authentication.Property.serviceName, placeholder: Authentication.defaultServiceName, width: 200)
                        .accessibilityLabel("Service name")
                }
                FormRow(label: "Service realm:") { property(Authentication.Property.serviceRealm, placeholder: "The server’s own", width: 200).accessibilityLabel("Service realm") }
                FormRow(label: "Service host:") { property(Authentication.Property.serviceHost, placeholder: "Each server’s own", width: 200).accessibilityLabel("Service host") }
                FormRow(label: "Canonical host names:") {
                    Picker("Canonical host names", selection: Binding(
                        get: { Self.canonicalization(editor.draft.profile.auth.properties[Authentication.Property.canonicalizeHostName]) },
                        set: { editor.draft.profile.auth.properties[Authentication.Property.canonicalizeHostName] = $0 == "none" ? nil : $0 })) {
                        Text("Use the names as given").tag("none")
                        Text("Look up each name (forward)").tag("forward")
                        Text("Forward and reverse lookups").tag("forwardAndReverse")
                    }
                    .labelsHidden()
                    .frame(width: 260)
                }
                Note(text: "Signs in with your Kerberos ticket: get one first, with Ticket Viewer or kinit. PuggleDB keeps no password for it. The service realm is needed only when the server is in another realm than Kerberos finds for its host.")
            case .aws:
                FormRow(label: "Access key ID:") {
                    TextField("Optional", text: $editor.draft.profile.auth.username)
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
                Note(text: "Signs in with AWS IAM credentials. The secret access key and the session token are kept in your keychain. Leave all three empty to use AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN from the environment PuggleDB was opened in (only when it’s opened from Terminal).")
            case .oidc:
                FormRow(label: "User name:") {
                    TextField("Optional", text: $editor.draft.profile.auth.username)
                        .textFieldStyle(.roundedBorder).frame(width: 300)
                        .accessibilityLabel("User name")
                }
                FormRow(label: "Allowed hosts:") {
                    property(Authentication.Property.allowedHosts, placeholder: "*.mongodb.net, localhost and others", width: 300)
                        .accessibilityLabel("Allowed hosts")
                        .help("Empty allows " + Authentication.defaultAllowedHosts.joined(separator: ", ") + ". Separate hosts with commas; *.example.com allows every host under example.com.")
                }
                Note(text: "Signs in with the deployment’s identity provider in your browser, the first time you connect each time PuggleDB opens. PuggleDB asks before it opens the browser, and signs in only to the hosts allowed here. The provider must allow http://localhost:27097/redirect as a redirect address.")
            default:
                FormRow(label: "User name:") {
                    TextField("", text: $editor.draft.profile.auth.username)
                        .textFieldStyle(.roundedBorder).frame(width: 300)
                        .accessibilityLabel("User name")
                }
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
                if mechanism != .plain {
                    FormRow(label: "Authentication database:") {
                        TextField(editor.draft.profile.defaultDatabase ?? "admin", text: Binding(
                            get: { editor.draft.profile.auth.source ?? "" },
                            set: { editor.draft.profile.auth.source = $0.isEmpty ? nil : $0 }))
                            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                            .accessibilityLabel("Authentication database")
                    }
                    Note(text: "The database the user is defined in.")
                } else {
                    Note(text: "LDAP users sign in through the server’s directory ($external).")
                }
            }
            if mechanism == .scramSHA1 {
                Note(text: "SCRAM-SHA-1 is the older mechanism: use it only for servers or users that need it.", color: Theme.warning)
            }
        }
        .padding(.top, 4)
    }

    /// A text field for one of the mechanism's properties (empty removes it).
    private func property(_ key: String, placeholder: String, width: CGFloat) -> some View {
        TextField(placeholder, text: Binding(
            get: { editor.draft.profile.auth.properties[key] ?? "" },
            set: { editor.draft.profile.auth.properties[key] = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }))
            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: width)
    }

    /// The picker's tag for a `CANONICALIZE_HOST_NAME` value, in any case or the older true/false spelling.
    static func canonicalization(_ value: String?) -> String {
        switch value?.lowercased() {
        case "forward": "forward"
        case "forwardandreverse", "true": "forwardAndReverse"
        default: "none"
        }
    }

    static func title(_ mechanism: Authentication.Mechanism) -> String {
        switch mechanism {
        case .none: "None"
        case .automatic: "User Name and Password (automatic)"
        case .scramSHA256: "SCRAM-SHA-256"
        case .scramSHA1: "SCRAM-SHA-1 (legacy)"
        case .x509: "X.509 Certificate"
        case .plain: "LDAP (PLAIN)"
        case .gssapi: "Kerberos (GSSAPI)"
        case .aws: "AWS IAM"
        case .oidc: "OpenID Connect (OIDC)"
        }
    }
}

// MARK: - TLS

struct TLSTab: View {
    @Bindable var editor: ConnectionEditorState

    private enum Trust: String, CaseIterable {
        case system, customCA, any
    }

    private var trust: Binding<Trust> {
        Binding(get: {
            if editor.draft.profile.tls.allowsInvalidCertificates { return .any }
            return editor.draft.profile.tls.caCertificate != nil ? .customCA : .system
        }, set: { trust in
            editor.draft.profile.tls.allowsInvalidCertificates = trust == .any
            if trust != .customCA { editor.draft.profile.tls.caCertificate = nil }
            if trust == .customCA, editor.draft.profile.tls.caCertificate == nil { chooseCA() }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "") {
                Toggle("Use TLS to connect", isOn: Binding(get: { editor.draft.makeProfile().usesTLS },
                                                         set: { editor.draft.profile.tls.isEnabled = $0 }))
                    .toggleStyle(.checkbox)
            }
            Note(text: "On by default for DNS seed lists (mongodb+srv), as hosted clusters require it.")
            FormRow(label: "Server certificate:") {
                Picker("Server certificate", selection: trust) {
                    Text("Trusted by macOS").tag(Trust.system)
                    Text("Signed by my own certificate authority").tag(Trust.customCA)
                    Text("Accept any certificate (not secure)").tag(Trust.any)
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
            if editor.draft.profile.tls.allowsInvalidCertificates {
                Note(text: "Any certificate is accepted, so someone between you and the server could pose as it and read your data. Use this only for development servers.",
                     color: Theme.danger)
            }
            FormRow(label: "") {
                Toggle("Allow host names that don’t match the certificate", isOn: $editor.draft.profile.tls.allowsInvalidHostnames)
                    .toggleStyle(.checkbox)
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
            Note(text: "A .p12 file holding your certificate and its private key, for servers that check client certificates and for X.509 authentication. PuggleDB keeps it in your keychain.")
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
}

// MARK: - Advanced

private struct AdvancedTab: View {
    @Bindable var editor: ConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Default database:") {
                TextField("None", text: optional(\.defaultDatabase))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                    .accessibilityLabel("Default database")
            }
            Note(text: "Shown when the user may not list databases, and used for signing in when no authentication database is set.")
            FormRow(label: "Application name:") {
                TextField("PuggleDB", text: optional(\.appName))
                    .textFieldStyle(.roundedBorder).frame(width: 220)
                    .accessibilityLabel("Application name")
            }
            Note(text: "How the server’s logs and current operations name this connection.")
            FormRow(label: "Connect timeout (ms):") { number(\.connectTimeoutMS, placeholder: "10000").accessibilityLabel("Connect timeout in milliseconds") }
            FormRow(label: "Server selection timeout (ms):") {
                number(\.serverSelectionTimeoutMS, placeholder: "15000").accessibilityLabel("Server selection timeout in milliseconds")
            }
            FormRow(label: "Socket timeout (ms):") { number(\.socketTimeoutMS, placeholder: "No limit").accessibilityLabel("Socket timeout in milliseconds") }
            FormRow(label: "Max. connection pool size:") { number(\.maxConnections, placeholder: "10").accessibilityLabel("Maximum connection pool size") }
            Note(text: "Leave a field empty to use the default shown in gray.")
            FormRow(label: "") {
                Toggle("Connect directly to the server, without discovering other members", isOn: Binding(
                    get: { editor.draft.profile.directConnection ?? false },
                    set: { editor.draft.profile.directConnection = $0 ? true : nil }))
                    .toggleStyle(.checkbox)
            }
            if !editor.draft.profile.extraOptions.isEmpty {
                FormRow(label: "Other options:") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(editor.draft.profile.extraOptions.enumerated()), id: \.offset) { _, option in
                            Text("\(option.key)=\(option.value)")
                                .font(.code(11))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Theme.hover))
                        }
                    }
                }
                Note(text: "Kept in the connection string as they were. PuggleDB doesn’t use them yet.")
            }
        }
        .padding(.top, 4)
    }

    private func optional(_ keyPath: WritableKeyPath<ConnectionProfile, String?>) -> Binding<String> {
        Binding(get: { editor.draft.profile[keyPath: keyPath] ?? "" },
                set: { editor.draft.profile[keyPath: keyPath] = $0.isEmpty ? nil : $0 })
    }

    private func number(_ keyPath: WritableKeyPath<ConnectionProfile, Int?>, placeholder: String) -> some View {
        TextField(placeholder, text: Binding(
            get: { editor.draft.profile[keyPath: keyPath].map(String.init) ?? "" },
            set: { editor.draft.profile[keyPath: keyPath] = Int($0.filter(\.isNumber)) }))
            .textFieldStyle(.roundedBorder)
            .font(.code(12))
            .frame(width: 110)
    }
}

// MARK: - Test Connection

/// Test Connection's sheet for a MongoDB connection: Connected says the server's version and what it is.
struct TestConnectionView: View {
    @Bindable var editor: ConnectionEditorState

    var body: some View {
        ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                            steps: editor.testSteps,
                            connected: editor.testResult.map { "MongoDB \($0.server.version), \(Self.topology($0.server))" },
                            failure: editor.testFailure, stop: { editor.stopTest() }, done: { editor.showsTest = false },
                            saysFailureOnce: true, advice: editor.testAdvice)
    }

    static func topology(_ server: ServerSummary) -> String {
        switch server.topology {
        case .standalone: "standalone server"
        case .replicaSet: "replica set \(server.replicaSetName ?? "")".trimmingCharacters(in: .whitespaces)
        case .sharded: "sharded cluster"
        case .loadBalanced: "load-balanced"
        }
    }
}
