import AppKit
import PuggleDBKit
import SwiftUI

/// The Amazon Aurora MySQL connection editor: the cluster (the endpoint's host and port, the database, AWS's region and
/// keys, and Choose Cluster…), how it signs in (a password, an IAM token, AWS Secrets Manager), TLS, SSH, a proxy and
/// the advanced settings, with Test Connection, the connection string, Save and Save & Connect. A host typed in works
/// with no AWS keys at all; the keys are only for choosing the cluster, IAM and Secrets Manager sign-ins and the
/// cluster's own actions.
@MainActor
@Observable
final class MySQLConnectionEditorState {
    enum Tab: String, CaseIterable, Identifiable {
        case cluster = "Cluster", authentication = "Authentication", tls = "TLS", ssh = "SSH", proxy = "Proxy", advanced = "Advanced"
        var id: Self { self }
    }

    let app: AppModel
    var draft: MySQLConnectionDraft
    let isNew: Bool
    var tab: Tab = .cluster
    /// What's missing or wrong with the settings, in a sentence.
    var problem: String?
    /// What AWS said when it refused the keys, when the editor was opened to fix them (the Aurora cluster view's Edit
    /// AWS Keys…): shown by the key fields.
    var awsKeyProblem: String?
    var isSaving = false
    /// Test Connection's steps while it runs (or how it went).
    var testSteps: [ConnectionTestStep] = []
    var testResult: RelationalTestResult?
    var testFailure: String?
    var isTesting = false
    var showsTest = false
    /// The connection string sheet (Connection String…).
    var showsConnectionString = false
    /// Choose Cluster…'s sheet, while it shows.
    var clusterChooser: AuroraClusterChooserModel?
    /// The connector tests go through: the app's, unless another is given (a self-test's).
    @ObservationIgnored let connector: (any RelationalConnecting)?
    /// How Choose Cluster… lists a region's clusters: AWS's, unless a self-test gives its own.
    @ObservationIgnored var clusterLoader: AuroraClusterChooserModel.Loader?
    /// The environment the `AWS_*` keys are read from (a self-test gives its own).
    @ObservationIgnored let environment: [String: String]
    @ObservationIgnored private var testTask: Task<Void, Never>?
    /// Counts tests, so that a test that was stopped doesn't change what a newer one shows.
    @ObservationIgnored private var testGeneration = 0
    /// The settings as they were opened (with the saved secrets once they're read), to tell whether anything changed.
    private var openedDraft: MySQLConnectionDraft

    init(app: AppModel, draft: MySQLConnectionDraft, isNew: Bool, connector: (any RelationalConnecting)? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.app = app
        self.draft = draft
        self.isNew = isNew
        self.connector = connector ?? app.relationalConnector(for: .auroraMySQL)
        self.environment = environment
        openedDraft = draft
        if !isNew { loadSecrets() }
    }

    /// Whether the settings were changed since they were opened.
    var hasChanges: Bool { draft != openedDraft }

    private func loadSecrets() {
        let id = draft.profile.id
        Task {
            guard let secrets = try? await app.library.secrets(for: id) else { return }
            func apply(to draft: inout MySQLConnectionDraft) {
                draft.password = secrets.password ?? ""
                draft.awsSecretAccessKey = secrets.awsSecretAccessKey ?? ""
                draft.awsSessionToken = secrets.awsSessionToken ?? ""
                draft.clientCertificate = secrets.clientCertificate
                if secrets.clientCertificate != nil { draft.clientCertificateName = draft.clientCertificateName ?? "Saved certificate" }
                draft.clientCertificatePassword = secrets.clientCertificatePassword ?? ""
                draft.sshPassword = secrets.sshPassword ?? ""
                draft.sshPrivateKey = secrets.sshPrivateKey
                draft.sshPrivateKeyPassphrase = secrets.sshPrivateKeyPassphrase ?? ""
                draft.proxyPassword = secrets.proxyPassword ?? ""
            }
            apply(to: &draft)
            apply(to: &openedDraft)
        }
    }

    /// Whether the `AWS_*` environment variables hold keys: PuggleDB was opened from Terminal with them set.
    var environmentHasKeys: Bool { AWSCredentials.fromEnvironment(environment) != nil }

    /// Whether the editor offers the environment's keys: when they're there, or the settings already use them.
    var offersEnvironmentKeys: Bool { environmentHasKeys || draft.usesEnvironmentKeys }

    var canSave: Bool { !draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty && !isSaving }

    /// Checks the settings, saves them (with the tags, and the secrets they use), and returns the saved connection. To
    /// connect next, the settings must have all a sign-in needs (the AWS keys for IAM or a secret).
    func save(connecting: Bool = false) async -> SavedConnection? {
        guard check(connecting: connecting) else { return nil }
        isSaving = true
        defer { isSaving = false }
        var saved = SavedConnection(mySQL: draft.makeProfile(), folderID: draft.folderID)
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

    /// Shows what's wrong, on its tab; true when nothing is.
    private func check(connecting: Bool) -> Bool {
        if let found = validation(connecting: connecting) {
            problem = found.message
            tab = found.tab
            return false
        }
        problem = nil
        return true
    }

    /// What's missing or wrong for saving, in a sentence; nil when the settings can be saved.
    func validate() -> String? {
        validation(connecting: false)?.message
    }

    /// What's missing or wrong, in a sentence, and the tab it's on; nil when nothing is. Connecting (Test Connection,
    /// Save & Connect) also needs what a sign-in can't do without: the AWS keys for an IAM token or a secret.
    func validation(connecting: Bool) -> (message: String, tab: Tab)? {
        let draft = draft
        let host = draft.profile.host.trimmingCharacters(in: .whitespaces)
        if host.isEmpty { return ("Type the endpoint’s host name, or choose the cluster with Choose Cluster….", .cluster) }
        if host.contains(where: \.isWhitespace) { return ("“\(host)” isn’t a host name: host names can’t hold spaces.", .cluster) }
        if host.contains(where: { "/@;=?".contains($0) }) {
            return ("“\(host)” isn’t a host name. To fill in the settings from a connection string, use Connection String… on the Cluster tab.", .cluster)
        }
        let port = draft.port.trimmingCharacters(in: .whitespaces)
        if !port.isEmpty, Int(port).map({ (1...65_535).contains($0) }) != true {
            return ("The port is a number from 1 to 65,535. Leave it empty for 3306.", .cluster)
        }
        if let problem = regionProblem() { return (problem, .cluster) }
        if let problem = signInProblem() { return (problem, .authentication) }
        if draft.signIn == .awsIAM, !draft.profile.tlsMode.requiresTLS {
            return ("An IAM sign-in token is sent only over TLS: choose Required, Verify CA or Verify Identity.", .tls)
        }
        if connecting, draft.signIn.usesAWS, let problem = keysProblem() { return (problem, .cluster) }
        if draft.profile.transport == .ssh {
            let ssh = draft.profile.ssh ?? SSHSettings()
            if ssh.host.trimmingCharacters(in: .whitespaces).isEmpty { return ("Type the SSH server’s host name.", .ssh) }
            if !(1...65_535).contains(ssh.port) { return ("The SSH server’s port, \(ssh.port), isn’t a port number (1 to 65,535).", .ssh) }
            if ssh.username.trimmingCharacters(in: .whitespaces).isEmpty { return ("Type your user name on the SSH server.", .ssh) }
            if ssh.authMethod == .privateKey, draft.sshPrivateKey == nil { return ("Choose your SSH private key.", .ssh) }
        }
        if let proxy = draft.profile.proxy {
            if proxy.host.trimmingCharacters(in: .whitespaces).isEmpty { return ("Type the proxy server’s host name.", .proxy) }
            if !(1...65_535).contains(proxy.port) { return ("The proxy server’s port, \(proxy.port), isn’t a port number (1 to 65,535).", .proxy) }
        }
        if let problem = advancedProblem() { return (problem, .advanced) }
        return nil
    }

    /// What's wrong with the region, or nil.
    private func regionProblem() -> String? {
        guard let region = draft.profile.aws?.region.trimmingCharacters(in: .whitespaces) else { return nil }
        if region.isEmpty { return "Choose the cluster’s AWS region." }
        let parts = region.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count < 3 || !parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber } }) || parts.last?.allSatisfy(\.isNumber) != true {
            return "“\(region)” isn’t an AWS region: a region’s code looks like us-east-1."
        }
        return nil
    }

    /// What's wrong with the sign-in's settings, or nil.
    private func signInProblem() -> String? {
        func isEmpty(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespaces).isEmpty }
        switch draft.signIn {
        case .password:
            if isEmpty(draft.user) { return "Type the MySQL user name." }
        case .awsIAM:
            if isEmpty(draft.iamUser) { return "Type the database user that signs in with IAM, such as jane_iam." }
        case .secretsManager:
            if isEmpty(draft.secretID) {
                return draft.managedSecretARN == nil ? "Type the secret’s name or ARN."
                    : "Type the secret’s name or ARN, or use the cluster’s own secret."
            }
        }
        return nil
    }

    /// What's missing from the AWS keys, or nil: the settings' own (`MySQLAWSSettings.resolveCredentials`) say it.
    private func keysProblem() -> String? {
        guard let aws = draft.makeProfile().aws else { return "Add the cluster’s AWS region and keys." }
        do {
            _ = try aws.resolveCredentials(secrets: draft.secrets, environment: environment)
            return nil
        } catch {
            return OpenConnection.message(error)
        }
    }

    /// What's wrong with the Advanced tab's settings, or nil.
    private func advancedProblem() -> String? {
        let profile = draft.profile
        if let seconds = profile.connectTimeoutSeconds, seconds > 3_600 {
            return "The connect timeout is at most 3,600 seconds (an hour). Leave it empty for 30."
        }
        if let seconds = profile.commandTimeoutSeconds, seconds > 2_147_483 {
            return "The command timeout is at most 2,147,483 seconds. Type 0, or leave it empty, for no limit."
        }
        var seen: Set<String> = []
        for row in draft.parameters {
            let key = row.key.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                if !row.value.trimmingCharacters(in: .whitespaces).isEmpty { return "Name each of the other settings." }
                continue
            }
            guard !key.contains(where: { $0 == "&" || $0 == "=" || $0 == ";" || $0.isWhitespace }) else {
                return "“\(key)” isn’t a setting’s name: a name can’t hold spaces, “&”, “;” or “=”."
            }
            let normalized = key.lowercased().replacingOccurrences(of: "_", with: "-")
            guard seen.insert(normalized).inserted else { return "\(key) is listed twice in the other settings." }
            if normalized == "password" || normalized == "pwd" {
                return "Type the password on the Authentication tab: other settings aren’t kept in your keychain."
            }
            if let tab = Self.settingsWithFields[normalized] {
                return "\(key) has a setting of its own, on the \(tab.rawValue) tab: set it there instead."
            }
        }
        return nil
    }

    /// Connection string settings PuggleDB has a field of its own for, by the tab it's on (lower case, hyphens).
    static let settingsWithFields: [String: Tab] = [
        "host": .cluster, "server": .cluster, "port": .cluster, "database": .cluster, "db": .cluster, "user": .authentication,
        "uid": .authentication, "username": .authentication, "ssl-mode": .tls, "sslmode": .tls, "ssl-ca": .tls, "ssl-cert": .tls, "ssl-key": .tls,
        "connect-timeout": .advanced, "connecttimeout": .advanced, "connection-timeout": .advanced, "time-zone": .advanced, "sql-mode": .advanced,
        "init-command": .advanced, "local-infile": .advanced, "allowloadlocalinfile": .advanced, "program-name": .advanced,
    ]

    // MARK: Choose Cluster…

    /// Choose Cluster…: the region's clusters, listed with the AWS keys the settings give.
    func chooseCluster() {
        let profile = draft.makeProfile()
        let aws = profile.aws ?? MySQLAWSSettings()
        let credentials = Result<AWSCredentials, any Error> { try aws.resolveCredentials(secrets: draft.secrets, environment: environment) }
        clusterChooser = AuroraClusterChooserModel(region: aws.region, credentials: credentials, loader: clusterLoader)
    }

    /// Choose Cluster…'s answer: the cluster and endpoint fill in the settings, or nothing changes.
    func finishChoosingCluster(_ choice: (cluster: AuroraCluster, endpoint: AuroraEndpointChoice)?) {
        clusterChooser = nil
        guard let choice else { return }
        draft.adopt(cluster: choice.cluster, endpoint: choice.endpoint)
        problem = nil
    }

    /// Authentication ▸ Use the Cluster's Secret: the cluster's managed master secret signs in.
    func useManagedSecret() {
        guard let secret = draft.managedSecretARN else { return }
        draft.signIn = .secretsManager
        draft.secretID = secret
    }

    // MARK: Test Connection

    func test() {
        guard check(connecting: true) else { return }
        testSteps = []
        testResult = nil
        testFailure = nil
        isTesting = true
        showsTest = true
        guard let connector else {
            testFailure = "This version of PuggleDB can’t connect to Amazon Aurora MySQL."
            isTesting = false
            return
        }
        let saved = SavedConnection(mySQL: draft.makeProfile(), folderID: draft.folderID)
        let secrets = draft.secrets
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
                outcome = .success(try await connector.test(saved, secrets: secrets, progress: progress))
            } catch {
                outcome = .failure(error)
            }
            guard generation == testGeneration else { return }
            switch outcome {
            case .success(let result): testResult = result
            case .failure(let error): testFailure = error is CancellationError ? "Stopped." : OpenConnection.message(error)
            }
            isTesting = false
        }
    }

    private func record(_ step: ConnectionTestStep) {
        // A step that doesn't apply (an SSH tunnel the connection doesn't use, AWS steps for a password sign-in) isn't
        // listed.
        if step.outcome == .skipped, step.kind != .connecting, step.kind != .authenticating { return }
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
        clusterChooser?.stop()
        clusterChooser = nil
    }

    /// MySQL's own names for Test Connection's steps, where the shared ones don't fit: a MySQL connection looks up its
    /// host's addresses, not a cluster's DNS records.
    static func stepTitle(_ kind: ConnectionTestStep.Kind) -> String? {
        kind == .resolving ? "Looking up the host" : nil
    }

    /// The databases Test Connection found, when the connection opens none of its own yet: one can be chosen.
    var databasesToOffer: [String] {
        guard !isTesting, draft.profile.database.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        let system: Set<String> = ["information_schema", "mysql", "performance_schema", "sys"]
        return (testResult?.databases ?? []).filter { !system.contains($0.lowercased()) }
    }

    // MARK: Bindings for the tabs

    /// The Host field: an Aurora endpoint with its port fills in both, and sets the region.
    var host: Binding<String> {
        Binding(get: { self.draft.profile.host }, set: { self.draft.typeHost($0) })
    }

    /// The region menu's choice.
    var region: Binding<String> {
        Binding(get: { self.draft.profile.aws?.region ?? MySQLAWSSettings.defaultRegion },
                set: { region in
                    if self.draft.profile.aws == nil { self.draft.profile.aws = MySQLAWSSettings() }
                    self.draft.profile.aws?.region = region
                })
    }

    /// A text field's binding to an optional setting: an empty field is nil.
    func text(_ keyPath: WritableKeyPath<MySQLProfile, String?>) -> Binding<String> {
        Binding(get: { self.draft.profile[keyPath: keyPath] ?? "" },
                set: { self.draft.profile[keyPath: keyPath] = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 })
    }

    /// A text field's binding to an optional number: only digits are kept, and an empty field is nil.
    func number(_ keyPath: WritableKeyPath<MySQLProfile, Int?>) -> Binding<String> {
        Binding(get: { self.draft.profile[keyPath: keyPath].map(String.init) ?? "" },
                set: { self.draft.profile[keyPath: keyPath] = Int($0.filter(\.isNumber).prefix(10)) })
    }
}

// MARK: - The editor

struct MySQLConnectionEditorView: View {
    @Bindable var editor: MySQLConnectionEditorState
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
            Picker("", selection: $editor.tab) {
                ForEach(MySQLConnectionEditorState.Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            ScrollView {
                Group {
                    switch editor.tab {
                    case .cluster: MySQLClusterTab(editor: editor)
                    case .authentication: MySQLAuthenticationTab(editor: editor)
                    case .tls: MySQLTLSTab(editor: editor)
                    case .ssh:
                        SSHTunnelForm(transport: $editor.draft.profile.transport, settings: $editor.draft.profile.ssh, password: $editor.draft.sshPassword,
                                      privateKey: $editor.draft.sshPrivateKey, passphrase: $editor.draft.sshPrivateKeyPassphrase)
                    case .proxy:
                        ProxyForm(settings: $editor.draft.profile.proxy, password: $editor.draft.proxyPassword,
                                  throughSSH: editor.draft.profile.transport == .ssh)
                    case .advanced: MySQLAdvancedTab(editor: editor)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            // A long tab scrolls rather than making the sheet taller than its window.
            .frame(minHeight: 330, maxHeight: 580)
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
        .sheet(isPresented: $editor.showsTest) { MySQLTestConnectionView(editor: editor) }
        .sheet(item: $editor.clusterChooser) { chooser in
            AuroraClusterChooserView(model: chooser) { choice in editor.finishChoosingCluster(choice) }
        }
        .sheet(isPresented: $editor.showsConnectionString) {
            ConnectionStringSheet(placeholder: "mysql://admin@puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com:3306/pugshop",
                                  explanation: "Paste a connection string to fill in the settings: a mysql:// link, or Server=…;Port=…;Database=… settings. Or copy the one these settings make, which never holds a password.",
                                  current: { editor.draft.connectionString },
                                  use: { try editor.draft.apply(connectionString: $0) },
                                  close: { editor.showsConnectionString = false })
        }
    }

    /// "Amazon Aurora MySQL 3.10.2 (MySQL 8.0.42), TLS 1.3".
    static func summary(_ result: RelationalTestResult) -> String {
        result.serverDescription + ", " + (result.tlsVersion ?? "without TLS")
    }
}

extension AuroraClusterChooserModel: Identifiable {
    /// One chooser at a time: the sheet shows while there's one.
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}

// MARK: - Test Connection

/// Test Connection's sheet for an Aurora connection: its steps (the AWS ones too: finding the keys, reading the secret,
/// making the IAM token; and how long a paused serverless instance takes to wake up), then the server's version and
/// TLS, and when the connection names no database, the databases found, to choose the one it opens.
private struct MySQLTestConnectionView: View {
    @Bindable var editor: MySQLConnectionEditorState

    var body: some View {
        ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                            steps: editor.testSteps, connected: editor.testResult.map(MySQLConnectionEditorView.summary),
                            failure: editor.testFailure, stop: { editor.stopTest() }, done: { editor.showsTest = false },
                            accessory: accessory, stepTitle: MySQLConnectionEditorState.stepTitle)
    }

    private var accessory: AnyView? {
        let databases = editor.databasesToOffer
        return databases.isEmpty ? nil : AnyView(MySQLDatabaseOffer(editor: editor, databases: databases))
    }
}

/// Under Test Connection's steps when the connection names no database: the databases the account can see, and Open
/// This Database, which makes the chosen one the connection's own.
private struct MySQLDatabaseOffer: View {
    @Bindable var editor: MySQLConnectionEditorState
    let databases: [String]
    @State private var chosen = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("The connection opens no database first. To open one, choose it.")
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Picker("Database", selection: Binding(get: { chosen.isEmpty ? (databases.first ?? "") : chosen }, set: { chosen = $0 })) {
                    ForEach(databases, id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
                .fixedSize()
                Button("Open This Database") {
                    editor.draft.profile.database = chosen.isEmpty ? (databases.first ?? "") : chosen
                }
                .help("Make the chosen database the one the connection opens")
                Spacer()
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45)))
    }
}
