import AppKit
import PuggleDBKit
import SwiftUI

/// A Snowflake connection's editor: the account (its identifier, or a host of its own for a private link or a local
/// Snowflake stand-in), the way it signs in and each way's fields, the role, warehouse, database and schema sessions
/// start with, SSH and a proxy (the shared forms), and Advanced (the query tag, the sign-in timeout, keeping sessions
/// alive, read-only). Test Connection signs in with the connector, step by step; sign-ins that need the person ask over
/// the editor (`SnowflakeSignInPrompter`), and Cancel on their sheets stops the test.
@MainActor
@Observable
final class SnowflakeConnectionEditorState {
    enum Tab: String, CaseIterable, Identifiable {
        case account = "Account", authentication = "Authentication", session = "Session", ssh = "SSH", proxy = "Proxy", advanced = "Advanced"
        var id: Self { self }
    }

    let app: AppModel
    var draft: SnowflakeConnectionDraft
    let isNew: Bool
    var tab: Tab = .account
    var problem: String?
    var isSaving = false
    private(set) var isReadingSecrets = false
    private(set) var secretsProblem: String?
    var testSteps: [ConnectionTestStep] = []
    var testResult: RelationalTestResult?
    var testFailure: String?
    var isTesting = false
    var showsTest = false
    var showsConnectionString = false
    /// The database chosen from those Test Connection found, once one is.
    private(set) var chosenDatabase: String?
    @ObservationIgnored let connector: (any RelationalConnecting)?
    @ObservationIgnored private var testTask: Task<Void, Never>?
    @ObservationIgnored private var secretsTask: Task<Void, Never>?
    @ObservationIgnored private var testGeneration = 0
    @ObservationIgnored private var isClosed = false
    /// The settings as they were opened (with the saved secrets once they're read), to tell whether anything changed.
    private var openedDraft: SnowflakeConnectionDraft

    init(app: AppModel, draft: SnowflakeConnectionDraft, isNew: Bool, connector: (any RelationalConnecting)? = nil) {
        var draft = draft
        if !isNew { draft.unseenSecrets = Set(SecretKind.allCases) }
        self.app = app
        self.draft = draft
        self.isNew = isNew
        self.connector = connector ?? app.relationalConnector(for: .snowflake)
        openedDraft = draft
        if !isNew { readSecrets() }
    }

    /// Whether the settings were changed since they were opened.
    var hasChanges: Bool { draft != openedDraft }

    /// Whether an OAuth access token was pasted for the connection this run.
    var hasPastedToken: Bool { SnowflakeAccessTokens.hasPastedToken(for: draft.profile.id) }

    /// Reads the saved secrets from the keychain into the fields not typed over meanwhile.
    func readSecrets() {
        let id = draft.profile.id
        secretsProblem = nil
        isReadingSecrets = true
        secretsTask = Task {
            do {
                fillIn(try await app.library.secrets(for: id))
            } catch {
                secretsProblem = OpenConnection.message(error) + " Saving keeps the passwords, keys and tokens stored there, except any typed here."
            }
            isReadingSecrets = false
        }
    }

    private func fillIn(_ secrets: ConnectionSecrets) {
        var typedOver: Set<SecretKind> = []
        func fill<Value: Equatable>(_ kind: SecretKind, _ field: WritableKeyPath<SnowflakeConnectionDraft, Value>, _ saved: Value) {
            if draft[keyPath: field] == openedDraft[keyPath: field] { draft[keyPath: field] = saved } else { typedOver.insert(kind) }
            openedDraft[keyPath: field] = saved
        }
        fill(.password, \.password, secrets.password ?? "")
        fill(.privateKey, \.privateKey, secrets.privateKey)
        fill(.privateKeyPassphrase, \.privateKeyPassphrase, secrets.privateKeyPassphrase ?? "")
        fill(.programmaticAccessToken, \.programmaticAccessToken, secrets.programmaticAccessToken ?? "")
        fill(.clientSecret, \.clientSecret, secrets.clientSecret ?? "")
        fill(.sshPassword, \.sshPassword, secrets.sshPassword ?? "")
        fill(.sshPrivateKey, \.sshPrivateKey, secrets.sshPrivateKey)
        fill(.sshPrivateKeyPassphrase, \.sshPrivateKeyPassphrase, secrets.sshPrivateKeyPassphrase ?? "")
        fill(.proxyPassword, \.proxyPassword, secrets.proxyPassword ?? "")
        let tokens = ConnectionSecrets(mfaToken: secrets.mfaToken, idToken: secrets.idToken, oauthRefreshToken: secrets.oauthRefreshToken)
        draft.keptTokens = tokens
        openedDraft.keptTokens = tokens
        // A key's passphrase goes with it.
        if typedOver.contains(.privateKey) { typedOver.insert(.privateKeyPassphrase) }
        if typedOver.contains(.sshPrivateKey) { typedOver.insert(.sshPrivateKeyPassphrase) }
        draft.unseenSecrets = typedOver
        openedDraft.unseenSecrets = typedOver
    }

    var canSave: Bool { !isSaving }

    /// The name a connection gets when none is typed: its account's.
    var suggestedName: String? {
        let profile = draft.makeProfile()
        return profile.account.isEmpty ? nil : app.library.library.unusedName(profile.suggestedName)
    }

    func save(connecting: Bool = false) async -> SavedConnection? {
        isSaving = true
        defer { isSaving = false }
        await secretsTask?.value
        // Cancel was pressed while the keychain kept it waiting.
        guard !isClosed, check(connecting: connecting) else { return nil }
        if draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty, let name = suggestedName { draft.profile.name = name }
        var saved = SavedConnection(snowflake: draft.makeProfile(), folderID: draft.folderID)
        saved.tags = draft.tags
        do {
            try await app.library.save(saved, secrets: draft.secrets, keeping: draft.unseenSecrets)
            draft.keepPastedToken()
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

    /// What's missing or wrong, in a sentence, and the tab it's on; nil when nothing is. Signing in (`connecting`) also
    /// needs the chosen sign-in's secret.
    func validation(connecting: Bool) -> (message: String, tab: Tab)? {
        let profile = draft.makeProfile()
        if profile.account.isEmpty {
            return ("Type the account identifier, such as myorg-myaccount, or paste the account’s URL.", .account)
        }
        if SnowflakeAccountIdentifier(profile.account) == nil {
            return ("“\(profile.account)” isn’t an account identifier: Snowflake writes one as orgname-accountname (myorg-myaccount), "
                    + "or as an account locator (xy12345.us-east-2.aws).", .account)
        }
        if profile.host.contains(where: { $0.isWhitespace || "/@;=?".contains($0) }) {
            return ("“\(profile.host)” isn’t a host name. Type just the host, such as myorg-myaccount.privatelink.snowflakecomputing.com.", .account)
        }
        if !draft.port.isEmpty, Int(draft.port).map({ (1...65_535).contains($0) }) != true {
            return ("The port is a number from 1 to 65,535. Leave it empty for 443.", .account)
        }
        if !profile.usesTLS, !profile.isLoopbackHost {
            return ("Plain HTTP goes only to this Mac (localhost, 127.0.0.1 or ::1). Turn on Use HTTPS for any other host.", .account)
        }
        if let problem = signInProblem(connecting: connecting) { return (problem, .authentication) }
        if profile.transport == .ssh {
            let ssh = profile.ssh ?? SSHSettings()
            if ssh.host.trimmingCharacters(in: .whitespaces).isEmpty { return ("Type the SSH server’s host name.", .ssh) }
            if !(1...65_535).contains(ssh.port) { return ("The SSH server’s port, \(ssh.port), isn’t a port number (1 to 65,535).", .ssh) }
            if ssh.username.trimmingCharacters(in: .whitespaces).isEmpty { return ("Type your user name on the SSH server.", .ssh) }
            if ssh.authMethod == .privateKey, draft.sshPrivateKey == nil, !draft.unseenSecrets.contains(.sshPrivateKey) { return ("Choose your SSH private key.", .ssh) }
        }
        if let proxy = profile.proxy {
            if proxy.host.trimmingCharacters(in: .whitespaces).isEmpty { return ("Type the proxy server’s host name.", .proxy) }
            if !(1...65_535).contains(proxy.port) { return ("The proxy server’s port, \(proxy.port), isn’t a port number (1 to 65,535).", .proxy) }
        }
        if !draft.loginTimeout.isEmpty, (Int(draft.loginTimeout) ?? 0) < 1 {
            return ("The sign-in timeout is a number of seconds, 1 or more. Leave it empty for \(SnowflakeProfile.defaultLoginTimeoutSeconds).", .advanced)
        }
        return nil
    }

    /// What the chosen sign-in is missing, or nil. Its secrets are asked for only to sign in: a connection can be saved
    /// without them.
    private func signInProblem(connecting: Bool) -> String? {
        let profile = draft.makeProfile()
        if draft.signIn.needsUser, profile.user.isEmpty { return "Type the user’s login name." }
        if case .oauth(let settings) = profile.authentication, settings.provider == .external {
            if settings.clientID.isEmpty { return "Type the OAuth client’s ID, as your identity provider shows it." }
            if settings.authorizationURL.isEmpty || settings.tokenURL.isEmpty { return "Type your identity provider’s authorization and token URLs." }
            for url in [settings.authorizationURL, settings.tokenURL] where !url.lowercased().hasPrefix("https://") {
                return "“\(url)” isn’t an HTTPS address: OAuth’s endpoints start with https://."
            }
        }
        if case .oauth(let settings) = profile.authentication, !settings.redirectURI.isEmpty {
            let redirect = URLComponents(string: settings.redirectURI)
            let host = redirect?.host?.lowercased()
            guard redirect?.scheme?.lowercased() == "http", host == "127.0.0.1" || host == "localhost", redirect?.query == nil else {
                return "The redirect URI is an address on this Mac over HTTP, like http://127.0.0.1:8001 or http://127.0.0.1:8001/callback."
            }
            if settings.provider == .snowflake, settings.clientID.isEmpty, host != "127.0.0.1" {
                return "Snowflake’s built-in OAuth client takes only redirects to http://127.0.0.1, on any port and path."
            }
        }
        guard connecting else { return nil }
        let unseen = draft.unseenSecrets
        switch draft.signIn {
        case .password, .mfaPush, .mfaPasscode:
            if draft.password.isEmpty, !unseen.contains(.password) { return "Type the password." }
        case .keyPair:
            if draft.privateKey == nil, !unseen.contains(.privateKey) { return "Choose the private key file whose public key is set on the user." }
        case .programmaticAccessToken:
            if draft.programmaticAccessToken.isEmpty, !unseen.contains(.programmaticAccessToken) { return "Paste the programmatic access token." }
        case .oauthAccessToken:
            if draft.accessToken.isEmpty, !hasPastedToken { return "Paste the OAuth access token." }
        case .browserSSO, .snowflakeOAuth, .externalOAuth:
            break
        }
        return nil
    }

    // MARK: Test Connection

    func test() {
        // The saved secrets may still be on their way from the keychain: the test waits for them.
        guard !isReadingSecrets else {
            testTask?.cancel()
            testTask = Task {
                await secretsTask?.value
                if !Task.isCancelled { test() }
            }
            return
        }
        guard check(connecting: true) else { return }
        testSteps = []
        testResult = nil
        testFailure = nil
        chosenDatabase = nil
        isTesting = true
        showsTest = true
        guard let connector else {
            testFailure = "This version of PuggleDB can’t connect to Snowflake."
            isTesting = false
            return
        }
        draft.keepPastedToken()
        let saved = SavedConnection(snowflake: draft.makeProfile(), folderID: draft.folderID)
        let secrets = draft.secrets
        let id = saved.id
        testGeneration += 1
        let generation = testGeneration
        let progress: @Sendable (ConnectionTestStep) -> Void = { [weak self] step in
            Task { @MainActor in
                guard let self, generation == self.testGeneration else { return }
                self.record(step)
            }
        }
        // Cancel on a sign-in's sheet stops the test.
        SnowflakeSignInPrompter.testCancellers[id] = { [weak self] in self?.stopTest() }
        testTask = Task {
            let outcome: Result<RelationalTestResult, any Error>
            do {
                outcome = .success(try await connector.test(saved, secrets: secrets, progress: progress))
            } catch {
                outcome = .failure(error)
            }
            guard generation == testGeneration else { return }
            SnowflakeSignInPrompter.testCancellers[id] = nil
            switch outcome {
            case .success(let result): testResult = result
            case .failure(let error): testFailure = error is CancellationError ? "Stopped." : OpenConnection.message(error)
            }
            isTesting = false
        }
    }

    private func record(_ step: ConnectionTestStep) {
        // A step that doesn't apply (an SSH tunnel the connection doesn't use) isn't listed.
        if step.outcome == .skipped, step.kind != .connecting, step.kind != .authenticating { return }
        if let index = testSteps.firstIndex(where: { $0.kind == step.kind }) {
            testSteps[index] = step
        } else {
            testSteps.append(step)
        }
    }

    /// What to check when nothing took the connection at the account's address, which the failure's sentence doesn't
    /// say; nil for any other failure, and through an SSH tunnel or a proxy.
    var testAdvice: String? {
        let profile = draft.makeProfile()
        let place = HostAddress(host: profile.effectiveHost, port: profile.port).displayString
        guard profile.transport != .ssh, profile.proxy == nil, testFailure == "Couldn’t reach \(place): connection refused." else { return nil }
        return profile.isLoopbackHost
            ? "Nothing takes connections there. Check that the Snowflake stand-in is running on this Mac, and that the port is the one it listens on."
            : "Nothing takes connections there. Check the host and the port: Snowflake takes HTTPS on port 443, and a private link’s host takes "
                + "connections only from the network it’s on."
    }

    func stopTest() {
        testTask?.cancel()
        testTask = nil
        testGeneration += 1
        SnowflakeSignInPrompter.testCancellers[draft.profile.id] = nil
        if isTesting {
            isTesting = false
            testFailure = "Stopped."
        }
    }

    /// Stops what's running for the editor: it's closing.
    func close() {
        isClosed = true
        stopTest()
    }

    /// Snowflake's names for Test Connection's steps, where the shared ones don't fit.
    static func stepTitle(_ kind: ConnectionTestStep.Kind) -> String? {
        switch kind {
        case .connecting: "Reaching the account"
        case .serverVersion: "Reading Snowflake’s version"
        default: nil
        }
    }

    /// The databases Test Connection found, when the connection starts in none of its own yet: one can be chosen.
    var databasesToOffer: [String] {
        guard !isTesting, draft.profile.database.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return (testResult?.databases ?? []).filter { $0.uppercased() != "SNOWFLAKE" }
    }

    /// Open This Database: the one chosen of those Test Connection found is the one sessions start in.
    func open(database: String) {
        draft.profile.database = database
        chosenDatabase = database
    }

    // MARK: Bindings for the tabs

    /// The Account field: a connection string or an account's address pasted there fills in the settings.
    var account: Binding<String> {
        Binding(get: { self.draft.profile.account }, set: { self.draft.typeAccount($0) })
    }

    /// The sign-in timeout field: digits only.
    var loginTimeout: Binding<String> {
        Binding(get: { self.draft.loginTimeout }, set: { self.draft.loginTimeout = $0.filter(\.isNumber) })
    }

    /// The Port field: digits only.
    var port: Binding<String> {
        Binding(get: { self.draft.port }, set: { self.draft.port = $0.filter(\.isNumber) })
    }

    /// One of the OAuth client's fields.
    func oauth(_ keyPath: WritableKeyPath<SnowflakeOAuthSettings, String>) -> Binding<String> {
        Binding(get: { self.draft.oauth[keyPath: keyPath] }, set: { self.draft.oauth[keyPath: keyPath] = $0 })
    }
}

struct SnowflakeConnectionEditorView: View {
    @Bindable var editor: SnowflakeConnectionEditorState
    /// Called with the saved connection and whether to connect, or nil when cancelled.
    let finish: (SavedConnection?, Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ConnectionEditorHeader(title: editor.isNew ? "New Snowflake Connection" : "Edit Snowflake Connection",
                                   name: $editor.draft.profile.name, color: $editor.draft.profile.color, folderID: $editor.draft.folderID,
                                   folders: editor.app.library.folders, tags: $editor.draft.tags,
                                   tagSuggestions: ConnectionTagInput.suggestions(from: editor.app.library.connections, excluding: editor.draft.profile.id),
                                   namePlaceholder: editor.suggestedName ?? "Connection name")
            Divider()
            Picker("Settings", selection: $editor.tab) {
                ForEach(SnowflakeConnectionEditorState.Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            ScrollView {
                Group {
                    switch editor.tab {
                    case .account: SnowflakeAccountTab(editor: editor)
                    case .authentication: SnowflakeAuthenticationTab(editor: editor)
                    case .session: SnowflakeSessionTab(editor: editor)
                    case .ssh:
                        SSHTunnelForm(transport: $editor.draft.profile.transport, settings: $editor.draft.profile.ssh, password: $editor.draft.sshPassword,
                                      privateKey: $editor.draft.sshPrivateKey, passphrase: $editor.draft.sshPrivateKeyPassphrase,
                                      hostTab: SnowflakeConnectionEditorState.Tab.account.rawValue)
                    case .proxy:
                        ProxyForm(settings: $editor.draft.profile.proxy, password: $editor.draft.proxyPassword,
                                  throughSSH: editor.draft.profile.transport == .ssh)
                    case .advanced: SnowflakeAdvancedTab(editor: editor)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            // A long tab scrolls rather than making the sheet taller than its window, or than a small display.
            .editorTabsHeight()
            if let problem = editor.secretsProblem {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "key.slash").foregroundStyle(Theme.warning)
                        .accessibilityHidden(true)
                    Text(problem).font(.db(12)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Try Again") { editor.readSecrets() }
                        .controlSize(.small)
                        .help("Read the saved passwords, keys and tokens from your keychain again")
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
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
                    if let saved = await editor.save(connecting: connect) {
                        editor.close()
                        finish(saved, connect)
                    }
                }
            }
        }
        .frame(width: 700)
        .sheet(isPresented: $editor.showsTest) { SnowflakeTestConnectionView(editor: editor) }
        .sheet(isPresented: $editor.showsConnectionString) {
            ConnectionStringSheet(placeholder: "snowflake://jane@myorg-myaccount/SALES/PUBLIC?warehouse=COMPUTE_WH&role=ANALYST",
                                  explanation: "Paste a connection string to fill in the settings: a snowflake:// or jdbc:snowflake:// link, or the "
                                      + "account’s https://….snowflakecomputing.com address. Or copy the one these settings make, which never holds a secret.",
                                  current: { editor.draft.connectionString },
                                  use: { try editor.draft.apply(connectionString: $0) },
                                  close: { editor.showsConnectionString = false })
        }
    }

    /// What Test Connection says it signed in to.
    static func summary(_ result: RelationalTestResult) -> String {
        result.serverDescription + (result.tlsVersion.map { ", " + $0 } ?? "")
    }
}

// MARK: - Test Connection

struct SnowflakeTestConnectionView: View {
    @Bindable var editor: SnowflakeConnectionEditorState

    var body: some View {
        ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                            steps: editor.testSteps, connected: editor.testResult.map(SnowflakeConnectionEditorView.summary),
                            failure: editor.testFailure, stop: { editor.stopTest() }, done: { editor.showsTest = false },
                            accessory: accessory, stepTitle: SnowflakeConnectionEditorState.stepTitle, saysFailureOnce: true, advice: editor.testAdvice)
    }

    private var accessory: AnyView? {
        if let database = editor.chosenDatabase {
            return AnyView(Label("Sessions start in “\(database)” now. Save the connection to keep that.", systemImage: "checkmark.circle.fill")
                .font(.db(12.5))
                .foregroundStyle(Theme.success)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45))))
        }
        let databases = editor.databasesToOffer
        return databases.isEmpty ? nil : AnyView(SnowflakeDatabaseOffer(editor: editor, databases: databases))
    }
}

/// The databases Test Connection found, to choose the one sessions start in.
private struct SnowflakeDatabaseOffer: View {
    @Bindable var editor: SnowflakeConnectionEditorState
    let databases: [String]
    @State private var chosen = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sessions start in the user’s default database. To start in another, choose it.")
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Picker("Database", selection: Binding(get: { chosen.isEmpty ? (databases.first ?? "") : chosen }, set: { chosen = $0 })) {
                    ForEach(databases, id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
                .fixedSize()
                Button("Start in This Database") { editor.open(database: chosen.isEmpty ? (databases.first ?? "") : chosen) }
                    .help("Make the chosen database the one sessions start in")
                Spacer()
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45)))
    }
}
