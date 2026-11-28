import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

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

/// A host and port row in the editor.
struct HostRow: Identifiable, Equatable {
    let id = UUID()
    var host: String
    var port: String
}

/// A connection being made or edited: its settings, plus what the form shows separately (how it reaches its servers,
/// the host rows, the password and the client certificate).
struct ConnectionDraft: Equatable {
    var profile: ConnectionProfile
    var folderID: UUID?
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

    /// A new connection to localhost.
    init(library: LibraryModel) {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()))
        profile.name = ""
        self.init(profile: profile, folderID: nil)
    }

    init(saved: SavedConnection) {
        self.init(profile: saved.mongoDB, folderID: saved.folderID)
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
        result.tls.usesClientCertificate = clientCertificate != nil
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
    /// Test Connection's steps while it runs (or how it went).
    var testSteps: [ConnectionTestStep] = []
    var testResult: ConnectionTestResult?
    var testFailure: String?
    var isTesting = false
    var showsTest = false
    private var testTask: Task<Void, Never>?

    /// The settings as they were opened (with the saved secrets once they're read), to tell whether anything changed.
    private var openedDraft: ConnectionDraft

    init(app: AppModel, draft: ConnectionDraft, isNew: Bool) {
        self.app = app
        self.draft = draft
        self.isNew = isNew
        openedDraft = draft
        if !isNew { loadSecrets() }
    }

    /// Whether the settings were changed since they were opened.
    var hasChanges: Bool { draft != openedDraft }

    private func loadSecrets() {
        let id = draft.profile.id
        Task {
            guard let secrets = try? await app.library.secrets(for: id) else { return }
            func apply(to draft: inout ConnectionDraft) {
                draft.password = secrets.password ?? ""
                draft.clientCertificate = secrets.clientCertificate
                if secrets.clientCertificate != nil { draft.clientCertificateName = draft.clientCertificateName ?? "Saved certificate" }
                draft.clientCertificatePassword = secrets.clientCertificatePassword ?? ""
                draft.sshPassword = secrets.sshPassword ?? ""
                draft.sshPrivateKey = secrets.sshPrivateKey
                draft.sshPrivateKeyPassphrase = secrets.sshPrivateKeyPassphrase ?? ""
                draft.proxyPassword = secrets.proxyPassword ?? ""
                draft.awsSessionToken = secrets.awsSessionToken ?? ""
            }
            apply(to: &draft)
            apply(to: &openedDraft)
        }
    }

    var canSave: Bool { !draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty && !isSaving }

    /// Checks the settings, saves them (and the secrets), and returns the saved connection.
    func save() async -> SavedConnection? {
        problem = validate()
        guard problem == nil else { return nil }
        isSaving = true
        defer { isSaving = false }
        let saved = SavedConnection(mongoDB: draft.makeProfile(), folderID: draft.folderID)
        do {
            try await app.library.save(saved, secrets: draft.secrets)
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
        if profile.auth.mechanism == .x509, draft.clientCertificate == nil {
            return "X.509 signs in with a client certificate: choose one on the TLS tab."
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

    func stopTest() {
        testTask?.cancel()
        testTask = nil
        isTesting = false
    }
}

// MARK: - The editor

struct ConnectionEditorView: View {
    @Bindable var editor: ConnectionEditorState
    /// Called with the saved connection (nil when cancelled), and whether to connect to it.
    let finish: (SavedConnection?, Bool) -> Void
    @State private var uriText = ""
    @State private var showsURISheet = false
    @State private var uriProblem: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Picker("", selection: $editor.tab) {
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
                    case .ssh: SSHTab(editor: editor)
                    case .proxy: ProxyTab(editor: editor)
                    case .advanced: AdvancedTab(editor: editor)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            .frame(minHeight: 330)
            if let problem = editor.problem {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
                    Text(problem).font(.db(12)).foregroundStyle(Theme.danger)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
            }
            Divider()
            footer
        }
        .frame(width: 700)
        .sheet(isPresented: $editor.showsTest) { TestConnectionView(editor: editor) }
        .sheet(isPresented: $showsURISheet) { uriSheet }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(editor.isNew ? "New Connection" : "Edit Connection").font(.db(15, .bold))
            HStack(spacing: 10) {
                Text("Name:").font(.db(12.5)).frame(width: 60, alignment: .trailing)
                TextField("Connection name", text: $editor.draft.profile.name)
                    .textFieldStyle(.roundedBorder)
                ColorSwatches(color: $editor.draft.profile.color)
            }
            HStack(spacing: 10) {
                Text("Folder:").font(.db(12.5)).frame(width: 60, alignment: .trailing)
                Picker("Folder", selection: $editor.draft.folderID) {
                    Text("Top Level").tag(UUID?.none)
                    ForEach(editor.app.library.folders) { folder in
                        Text(folder.name).tag(UUID?.some(folder.id))
                    }
                }
                .labelsHidden()
                .fixedSize()
                Spacer()
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                editor.test()
            } label: {
                Label("Test Connection", systemImage: "bolt.horizontal")
            }
            Spacer()
            Button("Cancel") { finish(nil, false) }
                .keyboardShortcut(.cancelAction)
            Button("Save") {
                Task { if let saved = await editor.save() { finish(saved, false) } }
            }
            .disabled(!editor.canSave)
            Button("Save & Connect") {
                Task { if let saved = await editor.save() { finish(saved, true) } }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!editor.canSave)
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
    }

    private var uriSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connection String").font(.db(14, .bold))
            Text("Paste a connection string to fill in the settings, or copy the one these settings make. The password is never shown here.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            TextField("mongodb://", text: $uriText, axis: .vertical)
                .font(.code(12))
                .lineLimit(3...8)
                .textFieldStyle(.roundedBorder)
            if let uriProblem { Text(uriProblem).font(.db(11.5)).foregroundStyle(Theme.danger) }
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(uriText, forType: .string)
                }
                Spacer()
                Button("Cancel") { showsURISheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("Use This String") {
                    do {
                        try editor.draft.apply(connectionString: uriText)
                        showsURISheet = false
                    } catch {
                        uriProblem = (error as? LocalizedError)?.errorDescription ?? "That isn’t a connection string PuggleDB can read."
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            uriText = editor.draft.connectionString
            uriProblem = nil
        }
    }
}

/// The connection's color: a row of swatches, the chosen one ringed.
private struct ColorSwatches: View {
    @Binding var color: ConnectionColor

    var body: some View {
        HStack(spacing: 5) {
            ForEach(ConnectionColor.allCases) { option in
                Button {
                    color = option
                } label: {
                    Circle()
                        .fill(Theme.connectionColor(option) ?? .gray)
                        .frame(width: 14, height: 14)
                        .overlay(Circle().strokeBorder(Theme.textPrimary, lineWidth: option == color ? 2 : 0).padding(-3))
                        .padding(3)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(option.displayName)
                .accessibilityLabel(option.displayName)
                .accessibilityAddTraits(option == color ? .isSelected : [])
            }
        }
        .help("The connection’s color, shown beside it in the tree and on its tabs: red for production, say")
    }
}

/// A label and its control, lined up in the editor's tabs.
private struct FormRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.db(12.5)).frame(width: 160, alignment: .trailing)
            content
            Spacer(minLength: 0)
        }
    }
}

private struct Note: View {
    let text: String
    var color: Color = Theme.textSecondary

    var body: some View {
        Text(text)
            .font(.db(11))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 170)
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
                    Text("Port:").font(.db(12.5))
                    TextField("27017", text: portBinding(0))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 80)
                }
            case .replicaSet, .sharded:
                FormRow(label: editor.draft.serverType == .replicaSet ? "Members:" : "Routers (mongos):") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(editor.draft.hosts.enumerated()), id: \.element.id) { index, _ in
                            HStack(spacing: 6) {
                                TextField("host", text: hostBinding(index))
                                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240)
                                Text(":").foregroundStyle(Theme.textSecondary)
                                TextField("27017", text: portBinding(index))
                                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                                Button {
                                    editor.draft.hosts.remove(at: index)
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .disabled(editor.draft.hosts.count < 2)
                                .help("Remove this server")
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
                    }
                    Note(text: "List one or more members: PuggleDB finds the others and the primary from them.")
                }
            case .srv:
                FormRow(label: "Server:") {
                    TextField("cluster0.example.net", text: $editor.draft.srvHost)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 340)
                }
                Note(text: "The cluster’s servers and options come from its DNS records (SRV and TXT). TLS is on unless you turn it off.")
                FormRow(label: "Replica set name:") {
                    TextField("Optional", text: optional(\.replicaSetName))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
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
                }
                Note(text: "Signs in with the client certificate chosen on the TLS tab. Leave the user name empty to use the certificate’s subject.")
            case .gssapi:
                FormRow(label: "User principal:") {
                    TextField("user@EXAMPLE.COM", text: $editor.draft.profile.auth.username)
                        .textFieldStyle(.roundedBorder).frame(width: 300)
                }
                FormRow(label: "Service name:") {
                    property(Authentication.Property.serviceName, placeholder: Authentication.defaultServiceName, width: 200)
                }
                FormRow(label: "Service realm:") { property(Authentication.Property.serviceRealm, placeholder: "The server’s own", width: 200) }
                FormRow(label: "Service host:") { property(Authentication.Property.serviceHost, placeholder: "Each server’s own", width: 200) }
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
                }
                FormRow(label: "Secret access key:") {
                    SecureField("", text: $editor.draft.password).textFieldStyle(.roundedBorder).frame(width: 300)
                }
                FormRow(label: "Session token:") {
                    SecureField("For temporary credentials", text: $editor.draft.awsSessionToken).textFieldStyle(.roundedBorder).frame(width: 300)
                }
                Note(text: "Signs in with AWS IAM credentials. The secret access key and the session token are kept in your keychain. Leave all three empty to use AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN from the environment PuggleDB was opened in (only when it’s opened from Terminal).")
            case .oidc:
                FormRow(label: "User name:") {
                    TextField("Optional", text: $editor.draft.profile.auth.username)
                        .textFieldStyle(.roundedBorder).frame(width: 300)
                }
                FormRow(label: "Allowed hosts:") {
                    property(Authentication.Property.allowedHosts, placeholder: "*.mongodb.net, localhost and others", width: 300)
                        .help("Empty allows " + Authentication.defaultAllowedHosts.joined(separator: ", ") + ". Separate hosts with commas; *.example.com allows every host under example.com.")
                }
                Note(text: "Signs in with the deployment’s identity provider in your browser, the first time you connect each time PuggleDB opens. PuggleDB asks before it opens the browser, and signs in only to the hosts allowed here. The provider must allow http://localhost:27097/redirect as a redirect address.")
            default:
                FormRow(label: "User name:") {
                    TextField("", text: $editor.draft.profile.auth.username)
                        .textFieldStyle(.roundedBorder).frame(width: 300)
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
                    Button {
                        showsPassword.toggle()
                    } label: {
                        Image(systemName: showsPassword ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .help(showsPassword ? "Hide the password" : "Show the password")
                }
                Note(text: "The password is kept in your keychain, never in PuggleDB’s files.")
                if mechanism != .plain {
                    FormRow(label: "Authentication database:") {
                        TextField(editor.draft.profile.defaultDatabase ?? "admin", text: Binding(
                            get: { editor.draft.profile.auth.source ?? "" },
                            set: { editor.draft.profile.auth.source = $0.isEmpty ? nil : $0 }))
                            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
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

private struct TLSTab: View {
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
                Picker("", selection: trust) {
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
                }
                Button("Choose…", action: chooseClientCertificate)
            }
            if editor.draft.clientCertificate != nil {
                FormRow(label: "Certificate password:") {
                    SecureField("If it has one", text: $editor.draft.clientCertificatePassword)
                        .textFieldStyle(.roundedBorder).frame(width: 240)
                }
            }
            Note(text: "A .p12 file holding your certificate and its private key, for servers that check client certificates and for X.509 authentication. PuggleDB keeps it in your keychain.")
        }
        .padding(.top, 4)
    }

    private func chooseCA() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "pem"), UTType(filenameExtension: "crt"), UTType(filenameExtension: "cer"), .x509Certificate]
            .compactMap { $0 }
        panel.message = "Choose the certificate authority’s certificate (PEM)."
        guard panel.runModal() == .OK, let url = panel.url, let text = try? String(contentsOf: url, encoding: .utf8),
              text.contains("-----BEGIN CERTIFICATE-----") else {
            return
        }
        editor.draft.profile.tls.caCertificate = CACertificate(fileName: url.lastPathComponent, pem: text)
    }

    private func chooseClientCertificate() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "p12"), UTType(filenameExtension: "pfx"), .pkcs12].compactMap { $0 }
        panel.message = "Choose your client certificate (.p12)."
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        editor.draft.clientCertificate = data
        editor.draft.clientCertificateName = url.lastPathComponent
    }
}

// MARK: - SSH

private struct SSHTab: View {
    @Bindable var editor: ConnectionEditorState
    /// What the chosen key file is, or what's wrong with it, checked off the main thread (a passphrase's key
    /// derivation can take a moment).
    @State private var keyStatus: KeyStatus?

    struct KeyStatus: Equatable {
        /// nil when the file isn't a private key PuggleDB reads.
        var needsPassphrase: Bool?
        var text: String
        var isError: Bool
    }

    private struct KeyCheck: Equatable {
        var key: Data?
        var passphrase: String
    }

    private var ssh: Binding<SSHSettings> {
        Binding(get: { editor.draft.profile.ssh ?? SSHSettings() }, set: { editor.draft.profile.ssh = $0 })
    }

    private var usesSSH: Binding<Bool> {
        Binding(get: { editor.draft.profile.transport == .ssh }, set: { on in
            editor.draft.profile.transport = on ? .ssh : .direct
            if on, editor.draft.profile.ssh == nil { editor.draft.profile.ssh = SSHSettings() }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "") {
                Toggle("Connect through an SSH tunnel", isOn: usesSSH).toggleStyle(.checkbox)
            }
            if editor.draft.profile.transport == .ssh {
                FormRow(label: "SSH server:") {
                    TextField("bastion.example.com", text: ssh.host).textFieldStyle(.roundedBorder).frame(width: 240)
                    Text("Port:")
                    TextField("22", value: ssh.port, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 60)
                }
                FormRow(label: "User name:") {
                    TextField("", text: ssh.username).textFieldStyle(.roundedBorder).frame(width: 240)
                }
                FormRow(label: "Sign in with:") {
                    Picker("Sign in with", selection: ssh.authMethod) {
                        Text("A password").tag(SSHSettings.AuthMethod.password)
                        Text("A private key").tag(SSHSettings.AuthMethod.privateKey)
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()
                }
                if editor.draft.profile.ssh?.authMethod == .privateKey {
                    FormRow(label: "Private key:") {
                        if editor.draft.sshPrivateKey != nil {
                            Text(editor.draft.profile.ssh?.privateKeyFileName ?? "Saved key").font(.code(12))
                            Button("Remove") {
                                editor.draft.sshPrivateKey = nil
                                editor.draft.profile.ssh?.privateKeyFileName = nil
                                editor.draft.sshPrivateKeyPassphrase = ""
                            }
                        }
                        Button("Choose…", action: chooseKey)
                    }
                    if editor.draft.sshPrivateKey != nil, keyStatus?.needsPassphrase != false {
                        FormRow(label: "Passphrase:") {
                            SecureField("The key’s passphrase", text: $editor.draft.sshPrivateKeyPassphrase).textFieldStyle(.roundedBorder).frame(width: 240)
                        }
                    }
                    if let keyStatus, editor.draft.sshPrivateKey != nil {
                        Note(text: keyStatus.text, color: keyStatus.isError ? Theme.danger : Theme.textSecondary)
                    }
                    Note(text: "Ed25519, ECDSA and RSA keys, in the OpenSSH format, PEM or PKCS #8. PuggleDB keeps a copy of the key and its passphrase in your keychain.")
                } else {
                    FormRow(label: "Password:") {
                        SecureField("", text: $editor.draft.sshPassword).textFieldStyle(.roundedBorder).frame(width: 240)
                    }
                    Note(text: "The password is kept in your keychain, never in PuggleDB’s files.")
                }
                Note(text: "The servers are reached from the SSH server, by the names and ports on the Server tab. The first time PuggleDB connects to an SSH server, it shows the server’s key to check, and remembers it.")
            } else {
                Note(text: "Use an SSH tunnel to reach servers that are only open to a bastion or jump host.")
            }
        }
        .padding(.top, 4)
        .task(id: KeyCheck(key: editor.draft.sshPrivateKey, passphrase: editor.draft.sshPrivateKeyPassphrase)) {
            guard let key = editor.draft.sshPrivateKey else {
                keyStatus = nil
                return
            }
            // Waits for typing to pause before deriving a key from the passphrase.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let passphrase = editor.draft.sshPrivateKeyPassphrase
            let status = await Task.detached { Self.check(key, passphrase: passphrase) }.value
            if !Task.isCancelled { keyStatus = status }
        }
    }

    /// The key's type and fingerprint, or why it can't be used.
    nonisolated static func check(_ key: Data, passphrase: String) -> KeyStatus {
        let needsPassphrase = SSHPrivateKeyInfo.needsPassphrase(key)
        do {
            let info = try SSHPrivateKeyInfo(keyFile: key, passphrase: passphrase.isEmpty ? nil : passphrase)
            return KeyStatus(needsPassphrase: needsPassphrase, text: "\(info.typeDescription) key, \(info.fingerprint)", isError: false)
        } catch {
            // A key waiting for its passphrase isn't a mistake yet.
            let waiting = needsPassphrase == true && passphrase.isEmpty
            return KeyStatus(needsPassphrase: needsPassphrase, text: waiting ? "Enter the key’s passphrase." : (error.errorDescription ?? "PuggleDB can’t read this key."),
                             isError: !waiting)
        }
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.message = "Choose your SSH private key."
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        editor.draft.sshPrivateKey = data
        editor.draft.profile.ssh?.privateKeyFileName = url.lastPathComponent
    }
}

// MARK: - Proxy

private struct ProxyTab: View {
    @Bindable var editor: ConnectionEditorState

    private enum Choice: String, CaseIterable, Identifiable {
        case none = "Connect directly"
        case socks5 = "SOCKS5 proxy"
        case httpConnect = "HTTP proxy (CONNECT)"
        var id: Self { self }
    }

    private var choice: Binding<Choice> {
        Binding(get: {
            switch editor.draft.profile.proxy?.kind {
            case nil: .none
            case .socks5?: .socks5
            case .httpConnect?: .httpConnect
            }
        }, set: { choice in
            switch choice {
            case .none: editor.draft.profile.proxy = nil
            case .socks5:
                var proxy = editor.draft.profile.proxy ?? ProxySettings(kind: .socks5, port: Self.socksPort)
                if proxy.kind == .httpConnect, proxy.port == Self.httpPort { proxy.port = Self.socksPort }
                proxy.kind = .socks5
                editor.draft.profile.proxy = proxy
            case .httpConnect:
                var proxy = editor.draft.profile.proxy ?? ProxySettings(kind: .httpConnect, port: Self.httpPort)
                if proxy.kind == .socks5, proxy.port == Self.socksPort { proxy.port = Self.httpPort }
                proxy.kind = .httpConnect
                editor.draft.profile.proxy = proxy
            }
        })
    }

    /// The ports the two kinds of proxy usually listen on.
    private static let socksPort = 1080
    private static let httpPort = 3128

    private var proxy: Binding<ProxySettings> {
        Binding(get: { editor.draft.profile.proxy ?? ProxySettings() }, set: { editor.draft.profile.proxy = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Connect:") {
                Picker("Connect", selection: choice) {
                    ForEach(Choice.allCases) { choice in Text(choice.rawValue).tag(choice) }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }
            if editor.draft.profile.proxy != nil {
                FormRow(label: "Proxy server:") {
                    TextField("proxy.example.com", text: proxy.host).textFieldStyle(.roundedBorder).frame(width: 240)
                    Text("Port:")
                    TextField(String(editor.draft.profile.proxy?.kind == .httpConnect ? Self.httpPort : Self.socksPort), value: proxy.port,
                              format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 60)
                }
                FormRow(label: "User name:") {
                    TextField("If the proxy asks", text: proxy.username).textFieldStyle(.roundedBorder).frame(width: 240)
                }
                FormRow(label: "Password:") {
                    SecureField("", text: $editor.draft.proxyPassword).textFieldStyle(.roundedBorder).frame(width: 240)
                }
                Note(text: editor.draft.profile.transport == .ssh
                     ? "The connection to the SSH server goes through the proxy."
                     : "Every connection to the servers goes through the proxy. Its password is kept in your keychain.")
            }
        }
        .padding(.top, 4)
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
            }
            Note(text: "Shown when the user may not list databases, and used for signing in when no authentication database is set.")
            FormRow(label: "Application name:") {
                TextField("PuggleDB", text: optional(\.appName))
                    .textFieldStyle(.roundedBorder).frame(width: 220)
            }
            Note(text: "How the server’s logs and current operations name this connection.")
            FormRow(label: "Connect timeout (ms):") { number(\.connectTimeoutMS, placeholder: "10000") }
            FormRow(label: "Server selection timeout (ms):") { number(\.serverSelectionTimeoutMS, placeholder: "15000") }
            FormRow(label: "Socket timeout (ms):") { number(\.socketTimeoutMS, placeholder: "No limit") }
            FormRow(label: "Max. connection pool size:") { number(\.maxConnections, placeholder: "10") }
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

/// Test Connection's sheet: each step as it happens, then Connected (with the server's version) or what failed.
private struct TestConnectionView: View {
    @Bindable var editor: ConnectionEditorState
    @State private var showsDetails = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ColorDot(color: Theme.connectionColor(editor.draft.profile.color), size: 10)
                Text(editor.isTesting ? "Testing connection to \(name)…" : (editor.testResult != nil ? "Connected to \(name)" : "Couldn’t connect to \(name)"))
                    .font(.db(14, .semibold))
            }
            if editor.isTesting {
                ProgressView().progressViewStyle(.linear)
            }
            if showsDetails {
                VStack(spacing: 0) {
                    HStack {
                        Text("Step").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text("Status").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 22)
                    Divider()
                    ForEach(editor.testSteps) { step in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.title(step.kind)).font(.db(12.5))
                                if !step.detail.isEmpty {
                                    Text(step.detail).font(.db(11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                                }
                            }
                            Spacer()
                            status(step.outcome)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        Divider()
                    }
                    if let result = editor.testResult {
                        HStack {
                            Text("Connected: MongoDB \(result.server.version), \(Self.topology(result.server))").font(.db(12.5, .semibold))
                            Spacer()
                            Text("OK").font(.db(12, .bold)).foregroundStyle(Theme.success)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.selection.opacity(0.6))
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
            }
            if let failure = editor.testFailure {
                Text(failure).font(.db(12)).foregroundStyle(Theme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(showsDetails ? "Hide Details" : "Show Details") { showsDetails.toggle() }
                Spacer()
                if editor.isTesting {
                    Button("Stop") { editor.stopTest() }
                        .keyboardShortcut(".", modifiers: .command)
                }
                Button("OK") { editor.showsTest = false }
                    .keyboardShortcut(.defaultAction)
                    .disabled(editor.isTesting)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private var name: String {
        let name = editor.draft.profile.name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "the server" : "“\(name)”"
    }

    @ViewBuilder private func status(_ outcome: ConnectionTestStep.Outcome) -> some View {
        switch outcome {
        case .running: ProgressView().controlSize(.mini)
        case .succeeded: Text("OK").font(.db(12, .bold)).foregroundStyle(Theme.success)
        case .failed: Text("FAILED").font(.db(12, .bold)).foregroundStyle(Theme.danger)
        case .skipped: Text("N/A").font(.db(12)).foregroundStyle(Theme.textTertiary)
        }
    }

    static func title(_ kind: ConnectionTestStep.Kind) -> String {
        switch kind {
        case .tunneling: "Opening the SSH tunnel"
        case .resolving: "Looking up the cluster’s DNS records"
        case .connecting: "Connecting to the server"
        case .authenticating: "Signing in"
        case .discovering: "Finding the servers"
        case .serverVersion: "Reading the server’s version"
        case .listingDatabases: "Listing the databases you can use"
        }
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
