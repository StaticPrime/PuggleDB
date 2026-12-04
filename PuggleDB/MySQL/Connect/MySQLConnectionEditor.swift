import AppKit
import PuggleDBKit
import SwiftUI

/// The MySQL and Amazon Aurora MySQL connection editor. A MySQL connection's: the server (its host and port, the
/// database, what the explorer shows), the account and password, TLS, SSH, a proxy and the advanced settings. An Aurora
/// connection's: the cluster (the endpoint's host and port, the database, AWS's region and keys, and Choose Cluster…),
/// how it signs in (a password, an IAM token, AWS Secrets Manager), and the same TLS, SSH, proxy and advanced settings.
/// Both have Test Connection, the connection string, Save and Save & Connect. An Aurora host typed in works with no AWS
/// keys at all; the keys are only for choosing the cluster, IAM and Secrets Manager sign-ins and the cluster's own
/// actions. A MySQL connection never has AWS settings. A MariaDB connection's editor is MySQL's in MariaDB's words, and
/// signs in with a password or, for an Amazon RDS for MariaDB instance, an IAM token made from AWS keys typed on its
/// Authentication tab.
@MainActor
@Observable
final class MySQLConnectionEditorState {
    enum Tab: String, CaseIterable, Identifiable {
        case server = "Server", cluster = "Cluster", authentication = "Authentication", tls = "TLS", ssh = "SSH", proxy = "Proxy", advanced = "Advanced"
        var id: Self { self }

        /// A kind's tabs, in order: MySQL's start with the Server, Amazon Aurora MySQL's with the Cluster.
        static func tabs(for kind: DatabaseKind) -> [Tab] {
            [kind == .auroraMySQL ? .cluster : .server, .authentication, .tls, .ssh, .proxy, .advanced]
        }
    }

    let app: AppModel
    var draft: MySQLConnectionDraft
    let isNew: Bool
    /// The tab shown: the one chosen when the connection's kind has it, else the host's tab, so a MySQL connection's
    /// editor never draws Aurora's Cluster tab (nor an Aurora one MySQL's Server tab).
    var tab: Tab {
        get { tabs.contains(chosenTab) ? chosenTab : hostTab }
        set { chosenTab = newValue }
    }
    private var chosenTab: Tab
    /// What's missing or wrong with the settings, in a sentence.
    var problem: String?
    /// What AWS said when it refused the keys, when the editor was opened to fix them (the Aurora cluster view's Edit
    /// AWS Keys…): shown by the key fields.
    var awsKeyProblem: String?
    var isSaving = false
    /// Whether the saved connection's secrets are being read from the keychain, which Test Connection and Save wait for.
    private(set) var isReadingSecrets = false
    /// Why the saved secrets couldn't be read, in a sentence; nil when they were. Saving then leaves them in the keychain
    /// as they are, but for those typed over.
    private(set) var secretsProblem: String?
    /// Test Connection's steps while it runs (or how it went).
    var testSteps: [ConnectionTestStep] = []
    var testResult: RelationalTestResult?
    var testFailure: String?
    var isTesting = false
    var showsTest = false
    /// The database Open This Database made the connection's own since the last test.
    private(set) var chosenDatabase: String?
    /// What the server said when Test Connection found the account's password expired: Change Password… is offered,
    /// unless it can't be changed here.
    var expiredPassword: MySQLPasswordExpired?
    /// The connection string sheet (Paste or Copy…).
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
    @ObservationIgnored private var secretsTask: Task<Void, Never>?
    /// Choose Cluster… waiting for the saved secrets.
    @ObservationIgnored private var chooserTask: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false
    /// Counts tests, so that a test that was stopped doesn't change what a newer one shows.
    @ObservationIgnored private var testGeneration = 0
    /// The settings as they were opened (with the saved secrets once they're read), to tell whether anything changed.
    private var openedDraft: MySQLConnectionDraft

    init(app: AppModel, draft: MySQLConnectionDraft, isNew: Bool, connector: (any RelationalConnecting)? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        var draft = draft
        if !isNew { draft.unseenSecrets = Set(SecretKind.allCases) }
        self.app = app
        self.draft = draft
        self.isNew = isNew
        chosenTab = draft.isAurora ? .cluster : .server
        self.connector = connector ?? app.relationalConnector(for: draft.profile.kind)
        self.environment = environment
        openedDraft = draft
        if !isNew { readSecrets() }
    }

    /// The tabs the connection's kind has.
    var tabs: [Tab] { Tab.tabs(for: draft.profile.kind) }

    /// The first tab, which holds the host: MySQL's Server, or Aurora's Cluster.
    var hostTab: Tab { draft.isAurora ? .cluster : .server }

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
                secretsProblem = OpenConnection.message(error) + " Saving keeps the passwords and keys stored there, except any typed here."
            }
            isReadingSecrets = false
        }
    }

    /// Fills in the saved secrets, where nothing was typed while they were read.
    private func fillIn(_ secrets: ConnectionSecrets) {
        var typedOver: Set<SecretKind> = []
        func fill<Value: Equatable>(_ kind: SecretKind, _ field: WritableKeyPath<MySQLConnectionDraft, Value>, _ saved: Value) {
            if draft[keyPath: field] == openedDraft[keyPath: field] { draft[keyPath: field] = saved } else { typedOver.insert(kind) }
            openedDraft[keyPath: field] = saved
        }
        fill(.password, \.password, secrets.password ?? "")
        // A MySQL connection has no AWS keys (a MariaDB one only for IAM).
        if draft.isAurora || draft.isMariaDB {
            fill(.awsSecretAccessKey, \.awsSecretAccessKey, secrets.awsSecretAccessKey ?? "")
            fill(.awsSessionToken, \.awsSessionToken, secrets.awsSessionToken ?? "")
        }
        if secrets.clientCertificate != nil { fill(.clientCertificate, \.clientCertificateName, openedDraft.clientCertificateName ?? "Saved certificate") }
        fill(.clientCertificate, \.clientCertificate, secrets.clientCertificate)
        fill(.clientCertificatePassword, \.clientCertificatePassword, secrets.clientCertificatePassword ?? "")
        fill(.sshPassword, \.sshPassword, secrets.sshPassword ?? "")
        fill(.sshPrivateKey, \.sshPrivateKey, secrets.sshPrivateKey)
        fill(.sshPrivateKeyPassphrase, \.sshPrivateKeyPassphrase, secrets.sshPrivateKeyPassphrase ?? "")
        fill(.proxyPassword, \.proxyPassword, secrets.proxyPassword ?? "")
        // A certificate's password, and a key's passphrase, go with it.
        if typedOver.contains(.clientCertificate) { typedOver.insert(.clientCertificatePassword) }
        if typedOver.contains(.sshPrivateKey) { typedOver.insert(.sshPrivateKeyPassphrase) }
        draft.unseenSecrets = typedOver
        openedDraft.unseenSecrets = typedOver
    }

    /// Whether the `AWS_*` environment variables hold keys: PuggleDB was opened from Terminal with them set.
    var environmentHasKeys: Bool { AWSCredentials.fromEnvironment(environment) != nil }

    /// Whether the editor offers the environment's keys: when they're there, or the settings already use them.
    var offersEnvironmentKeys: Bool { environmentHasKeys || draft.usesEnvironmentKeys }

    var canSave: Bool { !isSaving }

    /// The name a connection saved without one gets: the server's (an Aurora cluster's), with the database, that no other
    /// connection has; nil while it has no host.
    var suggestedName: String? {
        let profile = draft.makeProfile()
        return profile.host.isEmpty ? nil : app.library.library.unusedName(profile.suggestedName)
    }

    /// Checks the settings, saves them (with the tags, and the secrets they use), and returns the saved connection. To
    /// connect next, the settings must have all a sign-in needs (the AWS keys for IAM or a secret). The saved secrets are
    /// read first, so that one that isn't in the form yet is never taken for one removed; those the form never showed are
    /// left in the keychain as they are, unless they're typed.
    func save(connecting: Bool = false) async -> SavedConnection? {
        isSaving = true
        defer { isSaving = false }
        await secretsTask?.value
        // Cancel was pressed while the keychain kept it waiting.
        guard !isClosed, check(connecting: connecting) else { return nil }
        if draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty, let name = suggestedName { draft.profile.name = name }
        var saved = SavedConnection(mySQL: draft.makeProfile(), folderID: draft.folderID)
        saved.tags = draft.tags
        do {
            try await app.library.save(saved, secrets: draft.secrets, keeping: draft.unseenSecrets)
            openedDraft = draft
            return saved
        } catch {
            problem = OpenConnection.message(error)
            return nil
        }
    }

    /// Shows what's wrong, on its tab; true when nothing is.
    private func check(connecting: Bool) -> Bool {
        draft.tidyHost()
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

    /// What's missing or wrong, in a sentence, and the tab it's on; nil when nothing is. What a connection string set
    /// that's to be looked at must be kept or removed first. Connecting an Aurora connection (Test Connection, Save &
    /// Connect) also needs what a sign-in can't do without: the AWS keys for an IAM token or a secret.
    func validation(connecting: Bool) -> (message: String, tab: Tab)? {
        let draft = draft
        let hostTab = hostTab
        if !draft.stringCautions.isEmpty {
            return ("Look at what the connection string sets, on the \(hostTab.rawValue) tab, and keep it or remove it first.", hostTab)
        }
        let server = draft.serverParts()
        let host = server.host
        if host.isEmpty {
            return (draft.isAurora ? "Type the endpoint’s host name, or choose the cluster with Choose Cluster…." : "Type the server’s host name or IP address.",
                    hostTab)
        }
        if host.contains(where: \.isWhitespace) { return ("“\(host)” isn’t a host name: host names can’t hold spaces.", hostTab) }
        if host.contains(where: { "/@;=?".contains($0) }) {
            return ("“\(host)” isn’t a host name. To fill in the settings from a connection string, use Paste or Copy… on the \(hostTab.rawValue) tab.", hostTab)
        }
        if host.contains(",") {
            return ("“\(host)” is more than one host, and PuggleDB connects to one server: type one, and make a connection of its own for each of the others.", hostTab)
        }
        if !MySQLConnectionString.isHost(host) {
            return ("“\(host)” isn’t a host name or an IP address. Type just the server’s name, such as db.example.com, and its port in the Port field.", hostTab)
        }
        let port = server.port
        if !port.isEmpty, Int(port).map({ (1...65_535).contains($0) }) != true {
            return ("The port is a number from 1 to 65,535. Leave it empty for 3306.", hostTab)
        }
        // A MariaDB connection's AWS settings are on its Authentication tab.
        let awsTab: Tab = draft.isMariaDB ? .authentication : .cluster
        if let problem = regionProblem() { return (problem, awsTab) }
        if let problem = signInProblem() { return (problem, .authentication) }
        if draft.isAurora || draft.isMariaDBWithIAM, draft.signIn == .awsIAM, !draft.profile.tlsMode.requiresTLS {
            return ("An IAM sign-in token is sent only over TLS: choose Required, Verify CA or Verify Identity.", .tls)
        }
        if connecting, draft.isAurora || draft.isMariaDBWithIAM, draft.signIn.usesAWS, let problem = keysProblem() { return (problem, awsTab) }
        if draft.profile.transport == .ssh {
            let ssh = draft.profile.ssh ?? SSHSettings()
            if ssh.host.trimmingCharacters(in: .whitespaces).isEmpty { return ("Type the SSH server’s host name.", .ssh) }
            if !(1...65_535).contains(ssh.port) { return ("The SSH server’s port, \(ssh.port), isn’t a port number (1 to 65,535).", .ssh) }
            if ssh.username.trimmingCharacters(in: .whitespaces).isEmpty { return ("Type your user name on the SSH server.", .ssh) }
            if ssh.authMethod == .privateKey, draft.sshPrivateKey == nil, !draft.unseenSecrets.contains(.sshPrivateKey) { return ("Choose your SSH private key.", .ssh) }
        }
        if let proxy = draft.profile.proxy {
            if proxy.host.trimmingCharacters(in: .whitespaces).isEmpty { return ("Type the proxy server’s host name.", .proxy) }
            if !(1...65_535).contains(proxy.port) { return ("The proxy server’s port, \(proxy.port), isn’t a port number (1 to 65,535).", .proxy) }
        }
        if let problem = advancedProblem() { return (problem, .advanced) }
        return nil
    }

    /// What's wrong with an Aurora connection's region (a MariaDB one's that signs in with IAM), or nil.
    private func regionProblem() -> String? {
        guard draft.isAurora || draft.isMariaDBWithIAM, let region = draft.profile.aws?.region.trimmingCharacters(in: .whitespaces) else { return nil }
        if region.isEmpty { return draft.isMariaDB ? "Choose the instance’s AWS region." : "Choose the cluster’s AWS region." }
        let parts = region.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count < 3 || !parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber } }) || parts.last?.allSatisfy(\.isNumber) != true {
            return "“\(region)” isn’t an AWS region: a region’s code looks like us-east-1."
        }
        return nil
    }

    /// What's wrong with the sign-in's settings, or nil. A MySQL connection signs in with a password, a MariaDB one with a
    /// password or an IAM token.
    private func signInProblem() -> String? {
        func isEmpty(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespaces).isEmpty }
        if draft.isMariaDB {
            if draft.signIn == .awsIAM { return isEmpty(draft.iamUser) ? "Type the database user that signs in with IAM, such as jane_iam." : nil }
            return isEmpty(draft.user) ? "Type the MariaDB user name." : nil
        }
        guard draft.isAurora else { return isEmpty(draft.user) ? "Type the MySQL user name." : nil }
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
            guard !key.contains(where: { $0 == "&" || $0 == "=" || $0 == ";" || $0.isNewline }) else {
                return "“\(key)” isn’t a setting’s name: a name can’t hold “&”, “;” or “=”."
            }
            // “Allow User Variables” and allow-user-variables are one setting, as a connection string's are.
            let normalized = key.lowercased().filter { !" -_".contains($0) }
            guard seen.insert(normalized).inserted else { return "\(key) is listed twice in the other settings." }
            if MySQLConnectionString.settingName(key) == "password" {
                return "Type the password on the Authentication tab: other settings aren’t kept in your keychain."
            }
            if MySQLConnectionString.mayHoldSecret(key) {
                return "Remove \(key) from the other settings: it may hold a secret, and PuggleDB keeps secrets only in your keychain."
            }
            switch MySQLConnectionString.settingName(key) {
            case "socket"?:
                return "PuggleDB connects over TCP, so \(key) can’t be one of the other settings: type the server’s host and port on the \(hostTab.rawValue) tab."
            case let setting?:
                let tab = Self.settingsWithFields[setting] ?? .tls
                return "\(key) has a setting of its own, on the \((tab == .server ? hostTab : tab).rawValue) tab: set it there instead."
            case nil:
                break
            }
        }
        return nil
    }

    /// Connection string settings PuggleDB has a field of its own for, as the Kit names them however they're spelled
    /// (`MySQLConnectionString.settingName`), by the tab it's on: `.server` is the host's tab, which is Aurora's Cluster
    /// tab, and TLS's are the rest.
    static let settingsWithFields: [String: Tab] = [
        "host": .server, "port": .server, "database": .server, "user": .authentication, "connect-timeout": .advanced,
        "default-command-timeout": .advanced, "local-infile": .advanced, "application-name": .advanced, "time-zone": .advanced,
        "sql-mode": .advanced, "init-command": .advanced,
    ]

    // MARK: What a string set

    /// Keep These Settings: what a connection string set has been looked at, and can be tested, saved and connected with.
    func keepStringSettings() {
        draft.keepStringSettings()
        problem = nil
    }

    /// Remove Them: what a connection string set to look at goes back to what it was.
    func removeStringSettings() {
        draft.removeStringSettings()
        problem = nil
    }

    // MARK: Choose Cluster…

    /// Choose Cluster…: the region's clusters, listed with the AWS keys the settings give. The saved secret access key
    /// may still be on its way from a keychain that asks first: the sheet waits for it.
    func chooseCluster() {
        guard !isReadingSecrets else {
            chooserTask?.cancel()
            chooserTask = Task {
                await secretsTask?.value
                if !Task.isCancelled, !isClosed { chooseCluster() }
            }
            return
        }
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
        // The saved password may still be on its way from the keychain: the test waits for it.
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
        expiredPassword = nil
        chosenDatabase = nil
        isTesting = true
        showsTest = true
        guard let connector else {
            testFailure = "This version of PuggleDB can’t connect to \(draft.profile.kind.displayName)."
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
            case .failure(let error):
                testFailure = error is CancellationError ? "Stopped." : OpenConnection.message(error)
                expiredPassword = error as? MySQLPasswordExpired
            }
            isTesting = false
        }
    }

    // MARK: An expired password

    /// Whether Test Connection offers to choose a new password: it found the account's expired, and the connector can
    /// change it.
    var offersNewPassword: Bool { !isTesting && expiredPassword?.canChange == true && connector is any MySQLPasswordChanging }

    /// Change Password…: asks for it over Test Connection's sheet and has the server take it; then the form has it,
    /// and Test Connection runs again.
    func askForNewPassword() {
        guard let expired = expiredPassword, let changer = connector as? any MySQLPasswordChanging else { return }
        let saved = SavedConnection(mySQL: draft.makeProfile(), folderID: draft.folderID)
        let secrets = draft.secrets
        let name = draft.profile.name.trimmingCharacters(in: .whitespaces)
        let model = MySQLExpiredPasswordModel(expired: expired, profile: draft.makeProfile(), connectionName: name.isEmpty ? draft.profile.suggestedName : name,
                                              isSaved: keepsPassword(of: saved), expiredPassword: draft.password) { newPassword in
            try await changer.changeExpiredPassword(of: saved, secrets: secrets, to: newPassword)
        }
        model.otherConnections = MySQLExpiredPassword.sameAccountConnections(as: model.profile, except: saved.id, in: app.library)
        Task {
            guard let newPassword = await MySQLExpiredPassword.ask(model, app: app, over: { DatabaseWindowController.frontmost?.presentingWindow }) else { return }
            await passwordChanged(to: newPassword, for: saved)
            await MySQLExpiredPassword.passwordTaken(newPassword, asked: model, app: app, over: { DatabaseWindowController.frontmost?.presentingWindow })
        }
    }

    /// Whether the form's password is a saved connection's, which the keychain keeps: an existing connection that still
    /// signs in as the account it's saved with.
    private func keepsPassword(of saved: SavedConnection) -> Bool {
        !isNew && MySQLExpiredPassword.isSameAccount(app.library[saved.id]?.mySQL, saved.mySQL)
    }

    /// The server has taken a new password: the form has it, and a saved connection's keychain item too, at once (the
    /// account's password has changed, whatever becomes of the form). Then it tests again.
    private func passwordChanged(to newPassword: String, for saved: SavedConnection) async {
        draft.password = newPassword
        if keepsPassword(of: saved) {
            if let problem = await MySQLExpiredPassword.keep(newPassword, for: saved, in: app.library) {
                tell("The new password isn’t in your keychain", problem, over: DatabaseWindowController.frontmost?.presentingWindow)
            } else {
                openedDraft.password = newPassword
            }
        }
        test()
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
        isClosed = true
        stopTest()
        clusterChooser?.stop()
        clusterChooser = nil
    }

    /// What to check when nothing took the connection at the host and port, which the failure's sentence doesn't say; nil
    /// for any other failure, and through an SSH tunnel or a proxy.
    var testAdvice: String? {
        let profile = draft.makeProfile()
        let place = HostAddress(host: profile.host, port: profile.port ?? MySQLProfile.defaultPort).displayString
        guard profile.transport != .ssh, profile.proxy == nil, testFailure == "Couldn’t reach \(place): connection refused." else { return nil }
        return draft.isAurora ? "Check that the instance is available, that the port is the cluster’s, and that its security group lets this Mac in."
            : "Nothing takes connections there. Check that the \(draft.isMariaDB ? "MariaDB" : "MySQL") server is running, that the port is the one it listens on (its port setting), and, on "
                + "another machine, that it listens on the network (bind_address) and no firewall is in the way."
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

    /// Open This Database: the one chosen of those Test Connection found is the one the connection opens.
    func open(database: String) {
        draft.profile.database = database
        chosenDatabase = database
    }

    // MARK: Bindings for the tabs

    /// The Host field: a host pasted with its port fills in both, a connection string the form, and an Amazon RDS name sets
    /// an Aurora connection's region.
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
                                   tagSuggestions: ConnectionTagInput.suggestions(from: editor.app.library.connections, excluding: editor.draft.profile.id),
                                   namePlaceholder: editor.suggestedName ?? "Connection name")
            Divider()
            Picker("Settings", selection: $editor.tab) {
                ForEach(editor.tabs) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            ScrollView {
                Group {
                    switch editor.tab {
                    case .server: MySQLServerTab(editor: editor)
                    case .cluster: MySQLClusterTab(editor: editor)
                    case .authentication: MySQLAuthenticationTab(editor: editor)
                    case .tls: MySQLTLSTab(editor: editor)
                    case .ssh:
                        SSHTunnelForm(transport: $editor.draft.profile.transport, settings: $editor.draft.profile.ssh, password: $editor.draft.sshPassword,
                                      privateKey: $editor.draft.sshPrivateKey, passphrase: $editor.draft.sshPrivateKeyPassphrase,
                                      hostTab: editor.hostTab.rawValue)
                    case .proxy:
                        ProxyForm(settings: $editor.draft.profile.proxy, password: $editor.draft.proxyPassword,
                                  throughSSH: editor.draft.profile.transport == .ssh)
                    case .advanced: MySQLAdvancedTab(editor: editor)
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
                        .help("Read the saved passwords and keys from your keychain again")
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
        .sheet(isPresented: $editor.showsTest) { MySQLTestConnectionView(editor: editor) }
        .sheet(item: $editor.clusterChooser) { chooser in
            AuroraClusterChooserView(model: chooser) { choice in editor.finishChoosingCluster(choice) }
        }
        .sheet(isPresented: $editor.showsConnectionString) {
            ConnectionStringSheet(placeholder: editor.draft.isAurora ? "mysql://admin@puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com:3306/pugshop"
                                      : editor.draft.isMariaDB ? "mariadb://root@db.example.com:3306/shop" : "mysql://root@db.example.com:3306/shop",
                                  explanation: editor.draft.isMariaDB
                                      ? "Paste a connection string to fill in the settings: a mariadb:// or mysql:// link, or Server=…;Port=…;Database=… settings. Or copy the one these settings make, which never holds a password."
                                      : "Paste a connection string to fill in the settings: a mysql:// link, or Server=…;Port=…;Database=… settings. Or copy the one these settings make, which never holds a password.",
                                  current: { editor.draft.connectionString },
                                  use: { try editor.draft.apply(connectionString: $0) },
                                  close: { editor.showsConnectionString = false })
        }
    }

    /// "MySQL 8.4.13, TLS 1.3"; "Amazon Aurora MySQL 3.10.2 (MySQL 8.0.42), TLS 1.3".
    static func summary(_ result: RelationalTestResult) -> String {
        result.serverDescription + ", " + (result.tlsVersion ?? "without TLS")
    }
}

extension AuroraClusterChooserModel: Identifiable {
    /// One chooser at a time: the sheet shows while there's one.
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}

// MARK: - Test Connection

/// Test Connection's sheet: its steps (for Aurora the AWS ones too: finding the keys, reading the secret, making the IAM
/// token; and how long a paused serverless instance takes to wake up), then the server's version and TLS, and when the
/// connection names no database, the databases found, to choose the one it opens.
struct MySQLTestConnectionView: View {
    @Bindable var editor: MySQLConnectionEditorState

    var body: some View {
        ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                            steps: editor.testSteps, connected: editor.testResult.map(MySQLConnectionEditorView.summary),
                            failure: editor.testFailure, stop: { editor.stopTest() }, done: { editor.showsTest = false },
                            accessory: accessory, stepTitle: MySQLConnectionEditorState.stepTitle, saysFailureOnce: true, advice: editor.testAdvice)
    }

    /// Change Password… when the account's password has expired, else the databases to choose from.
    private var accessory: AnyView? {
        if editor.offersNewPassword { return AnyView(MySQLNewPasswordOffer(editor: editor)) }
        if let database = editor.chosenDatabase { return AnyView(MySQLDatabaseChosen(database: database)) }
        let databases = editor.databasesToOffer
        return databases.isEmpty ? nil : AnyView(MySQLDatabaseOffer(editor: editor, databases: databases))
    }
}

/// Under Test Connection's steps when the server says the account's password has expired: Change Password…, which
/// asks for it, has the server take it, and tests again with it.
private struct MySQLNewPasswordOffer: View {
    @Bindable var editor: MySQLConnectionEditorState

    var body: some View {
        HStack(spacing: 8) {
            Label("The account’s password has expired", systemImage: "key.fill")
                .font(.db(12.5, .semibold))
                .foregroundStyle(Theme.accentText)
            Spacer()
            Button("Change Password…") { editor.askForNewPassword() }
                .help("Choose a new password for the account, and sign in with it")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45)))
    }
}

/// Under Test Connection's steps once Open This Database has set the database: which one.
private struct MySQLDatabaseChosen: View {
    let database: String

    var body: some View {
        Label("The connection opens “\(database)” first now. Save it to keep that.", systemImage: "checkmark.circle.fill")
            .font(.db(12.5))
            .foregroundStyle(Theme.success)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45)))
    }
}

/// Under Test Connection's steps when the connection names no database: the databases the account can see, and Open
/// This Database, which makes the chosen one the connection's own.
private struct MySQLDatabaseOffer: View {
    @Bindable var editor: MySQLConnectionEditorState
    let databases: [String]
    /// By the name's scalars: of two names that differ only in how an accent is written, each is a choice.
    @State private var chosen = ScalarName("")

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("The connection opens no database first. To open one, choose it.")
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Picker("Database", selection: Binding(get: { chosen.text.isEmpty ? (databases.first ?? "").scalarName : chosen }, set: { chosen = $0 })) {
                    ForEach(databases, id: \.scalarName) { name in Text(name).tag(name.scalarName) }
                }
                .labelsHidden()
                .fixedSize()
                Button("Open This Database") { editor.open(database: chosen.text.isEmpty ? (databases.first ?? "") : chosen.text) }
                .help("Make the chosen database the one the connection opens")
                Spacer()
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45)))
    }
}
