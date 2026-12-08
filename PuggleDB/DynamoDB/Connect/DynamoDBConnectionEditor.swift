import AppKit
import PuggleDBKit
import SwiftUI

/// An Amazon DynamoDB connection's editor: where requests go (an AWS Region with FIPS, dual-stack and account-based
/// endpoints, DynamoDB local, a custom endpoint, or a DAX cluster with its region's DynamoDB endpoint), the AWS keys
/// (an access key, the environment's, an AWS profile, IAM Identity Center, SAML or OpenID Connect single sign-on, or
/// DynamoDB local's placeholder key) and the IAM role taken on with them, TLS, SSH and a proxy (the shared forms), and
/// Advanced (timeouts, tries, read-only and other settings). Test Connection signs in with the Kit's connector, step by
/// step, asking the person for an MFA code or a sign-in in the browser as the connection would.
@MainActor
@Observable
final class DynamoDBConnectionEditorState {
    enum Tab: String, CaseIterable, Identifiable {
        case connection = "Connection", aws = "AWS", tls = "TLS", ssh = "SSH", proxy = "Proxy", advanced = "Advanced"
        var id: Self { self }
    }

    let app: AppModel
    var draft: DynamoDBConnectionDraft
    let isNew: Bool
    var tab: Tab = .connection
    var problem: String?
    var isSaving = false
    private(set) var isReadingSecrets = false
    private(set) var secretsProblem: String?
    var testSteps: [ConnectionTestStep] = []
    var testResult: DynamoDBTestResult?
    var testFailure: String?
    var isTesting = false
    var showsTest = false
    var showsConnectionString = false
    /// Choose Cluster…'s sheet, while it's open.
    var clusterChooser: DynamoDBDAXClusterChooserModel?
    /// Whether PuggleDB may read the AWS folder, for an AWS profile's keys: read when the AWS tab shows the profile.
    private(set) var awsFolderAccess: RedshiftConnectionAWSFolder.Access = .notGiven
    /// Why the folder chosen with Allow Access to the AWS Folder… can't be used.
    var awsFolderProblem: String?
    /// The AWS folder's profiles, `default` first, once they're read.
    private(set) var awsProfileNames: [String] = []
    /// Why the AWS folder's profiles couldn't be read.
    private(set) var awsProfileNamesProblem: String?
    /// Why the AWS profile chosen can't give the connection keys; nil when it may work, or PuggleDB may not read the
    /// folder.
    private(set) var awsProfileProblem: String?
    /// The connector Test Connection and Choose Cluster… use (a self-test gives the made-up account's).
    @ObservationIgnored let connector: DynamoDBConnector
    /// What a sign-in asks of the person.
    @ObservationIgnored let interaction: any DynamoDBSignInInteraction
    /// The environment the `AWS_*` keys are read from (a self-test gives its own).
    @ObservationIgnored let environment: [String: String]
    /// Where the access to the AWS folder is kept (a self-test gives its own).
    @ObservationIgnored let awsFolder: RedshiftConnectionAWSFolder
    @ObservationIgnored private var testTask: Task<Void, Never>?
    @ObservationIgnored private var secretsTask: Task<Void, Never>?
    @ObservationIgnored private var profileNamesTask: Task<Void, Never>?
    @ObservationIgnored private var profileCheckTask: Task<Void, Never>?
    @ObservationIgnored private var testGeneration = 0
    @ObservationIgnored private var isClosed = false
    /// The settings as they were opened (with the saved secrets once they're read), to tell whether anything changed.
    private var openedDraft: DynamoDBConnectionDraft

    init(app: AppModel, draft: DynamoDBConnectionDraft, isNew: Bool, connector: DynamoDBConnector? = nil,
         interaction: (any DynamoDBSignInInteraction)? = nil, environment: [String: String] = ProcessInfo.processInfo.environment,
         awsFolder: RedshiftConnectionAWSFolder = .shared) {
        var draft = draft
        if !isNew { draft.unseenSecrets = Set(SecretKind.allCases) }
        self.app = app
        self.draft = draft
        self.isNew = isNew
        self.connector = connector ?? AppModel.dynamoDBTestConnector(for: app, awsFolder: awsFolder)
        self.interaction = interaction ?? DynamoDBSignInPrompts()
        self.environment = environment
        self.awsFolder = awsFolder
        openedDraft = draft
        if !isNew { readSecrets() }
    }

    /// Whether the settings were changed since they were opened.
    var hasChanges: Bool { draft != openedDraft }

    /// Reads the saved secrets from the keychain into the fields not typed over meanwhile.
    func readSecrets() {
        let id = draft.profile.id
        secretsProblem = nil
        isReadingSecrets = true
        secretsTask = Task {
            do {
                fillIn(try await app.library.secrets(for: id))
            } catch {
                secretsProblem = OpenConnection.message(error) + " Saving keeps the keys and tokens stored there, except any typed here."
            }
            isReadingSecrets = false
        }
    }

    private func fillIn(_ secrets: ConnectionSecrets) {
        var typedOver: Set<SecretKind> = []
        func fill<Value: Equatable>(_ kind: SecretKind, _ field: WritableKeyPath<DynamoDBConnectionDraft, Value>, _ saved: Value) {
            if draft[keyPath: field] == openedDraft[keyPath: field] { draft[keyPath: field] = saved } else { typedOver.insert(kind) }
            openedDraft[keyPath: field] = saved
        }
        fill(.awsSecretAccessKey, \.awsSecretAccessKey, secrets.awsSecretAccessKey ?? "")
        fill(.awsSessionToken, \.awsSessionToken, secrets.awsSessionToken ?? "")
        fill(.clientSecret, \.clientSecret, secrets.clientSecret ?? "")
        fill(.sshPassword, \.sshPassword, secrets.sshPassword ?? "")
        fill(.sshPrivateKey, \.sshPrivateKey, secrets.sshPrivateKey)
        fill(.sshPrivateKeyPassphrase, \.sshPrivateKeyPassphrase, secrets.sshPrivateKeyPassphrase ?? "")
        fill(.proxyPassword, \.proxyPassword, secrets.proxyPassword ?? "")
        let tokens = ConnectionSecrets(oauthRefreshToken: secrets.oauthRefreshToken)
        draft.keptTokens = tokens
        openedDraft.keptTokens = tokens
        // A key's passphrase goes with it, and a temporary key's session token with its secret.
        if typedOver.contains(.sshPrivateKey) { typedOver.insert(.sshPrivateKeyPassphrase) }
        if typedOver.contains(.awsSecretAccessKey) { typedOver.insert(.awsSessionToken) }
        draft.unseenSecrets = typedOver
        openedDraft.unseenSecrets = typedOver
    }

    var canSave: Bool { !isSaving }

    /// The name a connection gets when none is typed: its region's, DynamoDB local's, its endpoint's or its cluster's.
    var suggestedName: String? {
        let profile = draft.makeProfile()
        return profile.serverDescription.isEmpty && profile.deployment != .local ? nil : app.library.library.unusedName(profile.suggestedName)
    }

    /// Checks the settings, saves them (with the tags, and the secrets they use), and returns the saved connection. The
    /// saved secrets are read first, so that one not in the form yet is never taken for one removed; those the form never
    /// showed are left in the keychain as they are, unless they're typed.
    func save(connecting: Bool = false) async -> SavedConnection? {
        isSaving = true
        defer { isSaving = false }
        await secretsTask?.value
        guard !isClosed, check(connecting: connecting) else { return nil }
        if draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty, let name = suggestedName { draft.profile.name = name }
        var saved = SavedConnection(dynamoDB: draft.makeProfile(), folderID: draft.folderID)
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

    /// What's missing or wrong, and the tab it's on; `connecting` asks for what connecting needs too.
    func validation(connecting: Bool) -> (message: String, tab: Tab)? {
        if let problem = connectionProblem(connecting: connecting) { return (problem, .connection) }
        if let problem = awsProblem(connecting: connecting) { return (problem, .aws) }
        let profile = draft.makeProfile()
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
        if let problem = advancedProblem() { return (problem, .advanced) }
        return nil
    }

    /// What's wrong with where requests go, or nil.
    private func connectionProblem(connecting: Bool) -> String? {
        let profile = draft.makeProfile()
        switch profile.deployment {
        case .aws:
            if profile.region.isEmpty, connecting { return "Choose the AWS Region the tables are in." }
        case .local:
            if !profile.endpointURL.isEmpty, profile.effectiveEndpointURL == nil {
                return "“\(profile.endpointURL)” isn’t DynamoDB local’s address. Type it like http://localhost:8000."
            }
        case .customEndpoint:
            if profile.endpointURL.isEmpty { return connecting ? "Type the endpoint’s address, like https://vpce-0abc.dynamodb.us-east-1.vpce.amazonaws.com." : nil }
            if profile.effectiveEndpointURL == nil { return "“\(profile.endpointURL)” isn’t an endpoint’s address. Type it like https://dynamodb.example.com." }
            if profile.effectiveRegion.isEmpty, connecting { return "Choose the AWS Region requests to the endpoint are signed for." }
        case .dax:
            if (profile.dax?.clusterEndpoint ?? "").isEmpty {
                return connecting ? "Type the DAX cluster’s endpoint, like daxs://my-cluster.abc123.dax-clusters.us-east-1.amazonaws.com, or choose the cluster." : nil
            }
            if profile.dax?.endpoint == nil { return "“\(profile.dax?.clusterEndpoint ?? "")” isn’t a DAX cluster’s endpoint." }
            if profile.region.isEmpty, connecting { return "Choose the AWS Region the DAX cluster is in." }
        }
        guard connecting else { return nil }
        do {
            _ = try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: profile)
        } catch {
            return OpenConnection.message(error)
        }
        return nil
    }

    /// What's missing from the AWS keys or the role, or nil.
    private func awsProblem(connecting: Bool) -> String? {
        if draft.profile.deployment == .local, draft.keys.signsInToAWS {
            return "DynamoDB local doesn’t check AWS keys, so PuggleDB won’t sign in to AWS for it. Choose an access key, a profile with access keys, "
                + "or the placeholder key."
        }
        switch draft.keys {
        case .accessKey:
            let id = DynamoDBConnectionDraft.trimmed(draft.accessKeyID)
            if id.isEmpty, connecting || !draft.awsSecretAccessKey.isEmpty { return "Type the access key ID." }
            if id.contains(where: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }) {
                return "“\(id)” isn’t an access key ID: it’s letters and digits, such as AKIAIOSFODNN7EXAMPLE."
            }
            if connecting, draft.awsSecretAccessKey.isEmpty, !draft.unseenSecrets.contains(.awsSecretAccessKey) { return "Type the secret access key." }
        case .environment:
            if connecting, !environmentHasKeys {
                return "PuggleDB wasn’t opened with AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY set, so it has no keys from its environment now."
            }
        case .profile:
            guard connecting else { break }
            let name = draft.effectiveAWSProfileName
            switch awsFolder.access {
            case .given: break
            case .notGiven:
                return "To use the AWS profile “\(name)”, allow PuggleDB to read the AWS folder: choose Allow Access to the AWS Folder… below."
            case .lost:
                return "PuggleDB’s access to the AWS folder no longer works. To use the AWS profile “\(name)”, choose Allow Access to the AWS Folder… again."
            }
        case .identityCenter:
            if let problem = Self.addressProblem(draft.identityCenter.startURL, "the AWS access portal’s start URL", required: connecting) { return problem }
            if connecting, DynamoDBConnectionDraft.trimmed(draft.identityCenter.region).isEmpty { return "Type the region IAM Identity Center is in." }
            let account = DynamoDBConnectionDraft.trimmed(draft.identityCenter.accountID)
            if !account.isEmpty, !(account.count == 12 && account.allSatisfy(\.isNumber)) { return "An AWS account ID is 12 digits." }
        case .saml:
            if let problem = Self.addressProblem(draft.saml.loginURL, "the identity provider’s sign-in address", required: connecting) { return problem }
            if let problem = Self.durationProblem(draft.federationDuration) { return problem }
        case .webIdentity:
            if let problem = Self.addressProblem(draft.webIdentity.issuerURL, "the issuer", required: false) { return problem }
            if connecting, DynamoDBConnectionDraft.trimmed(draft.webIdentity.issuerURL).isEmpty,
               DynamoDBConnectionDraft.trimmed(draft.webIdentity.tokenURL).isEmpty {
                return "Type the identity provider’s issuer, like https://login.example.com."
            }
            if connecting, DynamoDBConnectionDraft.trimmed(draft.webIdentity.clientID).isEmpty { return "Type the client ID the identity provider gave PuggleDB." }
            if connecting, !Self.isRoleARN(draft.webIdentity.roleARN) {
                return "Type the ARN of the IAM role the identity provider’s users take on, like arn:aws:iam::123456789012:role/Analyst."
            }
            if let problem = Self.durationProblem(draft.federationDuration) { return problem }
        case .localPlaceholder:
            let id = DynamoDBConnectionDraft.trimmed(draft.localAccessKeyID)
            if !id.isEmpty, !id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                return "DynamoDB local takes a key ID of letters and digits only: it names its database file."
            }
        }
        if draft.keys.usesBrowser {
            if !draft.listenPort.isEmpty, !(1024...65_535).contains(Int(draft.listenPort) ?? 0) {
                return "The browser’s port is a number from 1024 to 65535. Leave it empty for \(AWSBrowserSignInDefaults.listenPort)."
            }
            if !draft.responseTimeout.isEmpty, (Int(draft.responseTimeout) ?? 0) < 10 {
                return "PuggleDB waits at least 10 seconds for the browser. Leave it empty for \(AWSBrowserSignInDefaults.responseTimeoutSeconds)."
            }
        }
        guard draft.takesRole, draft.profile.deployment != .local else { return nil }
        let role = draft.role
        if DynamoDBConnectionDraft.trimmed(role.roleARN).isEmpty { return connecting ? "Type the ARN of the IAM role to take on, or turn the role off." : nil }
        if !Self.isRoleARN(role.roleARN) { return "Type the ARN of the IAM role to take on, like arn:aws:iam::123456789012:role/Analyst." }
        let externalID = DynamoDBConnectionDraft.trimmed(role.externalID)
        if !externalID.isEmpty, !Self.isExternalID(externalID) {
            return "The external ID must be 2 to 1,224 letters, digits and the characters + = , . @ : / - with no spaces."
        }
        let session = DynamoDBConnectionDraft.trimmed(role.roleSessionName)
        if !session.isEmpty, !Self.isSessionName(session) {
            return "The role session name must be 2 to 64 letters, digits and the characters + = , . @ - with no spaces."
        }
        return Self.durationProblem(draft.roleDuration)
    }

    /// What's wrong with the Advanced tab's settings, or nil.
    private func advancedProblem() -> String? {
        if !draft.requestTimeout.isEmpty, (Int(draft.requestTimeout) ?? 0) < 1 {
            return "A request waits at least 1 second for its reply. Leave it empty for \(DynamoDBProfile.defaultRequestTimeoutSeconds)."
        }
        if !draft.maxAttempts.isEmpty, !(1...10).contains(Int(draft.maxAttempts) ?? 0) {
            return "A request is tried 1 to 10 times. Leave it empty for \(DynamoDBProfile.defaultMaxAttempts)."
        }
        return nil
    }

    /// An HTTPS address's problem, or nil (an empty one when it isn't required).
    private static func addressProblem(_ text: String, _ what: String, required: Bool) -> String? {
        let trimmed = DynamoDBConnectionDraft.trimmed(text)
        if trimmed.isEmpty { return required ? "Type \(what)." : nil }
        guard let url = URL(string: trimmed), url.host?.isEmpty == false, url.scheme?.lowercased() == "https" || isLoopback(url) else {
            return "Type \(what) as an https:// address: \(trimmed) isn’t one."
        }
        return nil
    }

    private static func isLoopback(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http" && ["localhost", "127.0.0.1", "::1"].contains(url.host?.lowercased() ?? "")
    }

    /// A role session's length's problem, or nil.
    private static func durationProblem(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        guard let seconds = Int(text), (900...43_200).contains(seconds) else {
            return "A role session lasts from 15 minutes to 12 hours (900 to 43,200 seconds). Leave it empty for an hour."
        }
        return nil
    }

    static func isRoleARN(_ text: String) -> Bool {
        let parts = DynamoDBConnectionDraft.trimmed(text).split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
        return parts.count == 6 && parts[0] == "arn" && parts[2] == "iam" && parts[5].hasPrefix("role/") && parts[5].count > 5
    }

    static func isExternalID(_ text: String) -> Bool {
        (2...1224).contains(text.count) && text.unicodeScalars.allSatisfy { isWord($0) || "+=,.@:/-".unicodeScalars.contains($0) }
    }

    static func isSessionName(_ text: String) -> Bool {
        (2...64).contains(text.count) && text.unicodeScalars.allSatisfy { isWord($0) || "+=,.@-".unicodeScalars.contains($0) }
    }

    private static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_")
    }

    /// Whether PuggleDB's environment has AWS keys now.
    var environmentHasKeys: Bool { AWSCredentials.fromEnvironment(environment) != nil }

    /// The AWS tab's choices: the environment's keys only when PuggleDB has them or they're chosen, DynamoDB local's
    /// placeholder key only for DynamoDB local, and the single sign-ons only for AWS.
    var awsKeyChoices: [DynamoDBConnectionAWSKeys] {
        DynamoDBConnectionAWSKeys.allCases.filter { choice in
            switch choice {
            case .environment: environmentHasKeys || draft.keys == .environment
            case .localPlaceholder: draft.profile.deployment == .local || draft.keys == .localPlaceholder
            case .identityCenter, .saml, .webIdentity: draft.profile.deployment != .local || draft.keys == choice
            case .accessKey, .profile: true
            }
        }
    }

    // MARK: The AWS folder

    /// Reads again whether PuggleDB may read the AWS folder, and when it may, its profiles and what's wrong with the one
    /// chosen.
    func refreshAWSFolderAccess() {
        awsFolderAccess = awsFolder.access
        profileNamesTask?.cancel()
        checkAWSProfile()
        guard case .given(let folder) = awsFolderAccess else {
            awsProfileNames = []
            awsProfileNamesProblem = nil
            return
        }
        let files = AWSProfileFolder(url: folder, isSecurityScoped: true)
        profileNamesTask = Task {
            let read: Result<[String], any Error>
            do {
                read = .success(try await DynamoDBSignIn.profileNames(in: files))
            } catch {
                read = .failure(error)
            }
            guard !Task.isCancelled else { return }
            switch read {
            case .success(let names):
                awsProfileNames = names
                awsProfileNamesProblem = nil
            case .failure(let error):
                awsProfileNames = []
                awsProfileNamesProblem = OpenConnection.message(error)
            }
        }
    }

    /// Checks the AWS profile chosen, reading the AWS folder's files without asking AWS.
    func checkAWSProfile() {
        profileCheckTask?.cancel()
        guard draft.keys == .profile, case .given(let folder) = awsFolderAccess else {
            awsProfileProblem = nil
            return
        }
        let name = draft.effectiveAWSProfileName
        let deployment = draft.profile.deployment
        let files = AWSProfileFolder(url: folder, isSecurityScoped: true)
        profileCheckTask = Task {
            let problem = await DynamoDBSignIn.profileProblem(named: name, in: files, deployment: deployment)
            guard !Task.isCancelled else { return }
            awsProfileProblem = problem
        }
    }

    /// Waits for the AWS folder's profiles to be read and the one chosen checked (the self-test).
    func awsFolderRead() async {
        await profileNamesTask?.value
        await profileCheckTask?.value
    }

    /// The profiles to choose from: the AWS folder's, and the one the settings name when the folder has none by that name.
    var awsProfileChoices: [String] {
        let chosen = draft.effectiveAWSProfileName
        return awsProfileNames.contains(chosen) || awsProfileNames.isEmpty ? awsProfileNames : awsProfileNames + [chosen]
    }

    /// Allow Access to the AWS Folder…: the open panel, then whether access was given.
    func allowAWSFolderAccess() {
        awsFolderProblem = awsFolder.ask()
        refreshAWSFolderAccess()
        if awsFolderProblem == nil, case .given = awsFolderAccess, problem?.contains("Allow Access to the AWS Folder…") == true { problem = nil }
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
        isTesting = true
        showsTest = true
        let profile = draft.makeProfile()
        let secrets = draft.secrets
        let connector = connector
        let interaction = interaction
        testGeneration += 1
        let generation = testGeneration
        let progress: @Sendable (ConnectionTestStep) -> Void = { [weak self] step in
            Task { @MainActor in
                guard let self, generation == self.testGeneration else { return }
                self.record(step)
            }
        }
        // A sign-in's sheets show over the editor, and their Cancel stops the test.
        DynamoDBSignInPrompter.testCancellers[profile.id] = { [weak self] in self?.stopTest() }
        testTask = Task {
            let outcome: Result<DynamoDBTestResult, any Error>
            do {
                outcome = .success(try await connector.test(profile: profile, secrets: secrets, interaction: interaction, progress: progress))
            } catch {
                outcome = .failure(error)
            }
            guard generation == testGeneration else { return }
            DynamoDBSignInPrompter.testCancellers[profile.id] = nil
            switch outcome {
            case .success(let result): testResult = result
            case .failure(let error): testFailure = error is CancellationError ? "Stopped." : OpenConnection.message(error)
            }
            isTesting = false
        }
    }

    private func record(_ step: ConnectionTestStep) {
        // A step that doesn't apply isn't listed.
        if step.outcome == .skipped, step.kind != .authenticating { return }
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
        DynamoDBSignInPrompter.testCancellers[draft.profile.id] = nil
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

    // MARK: Choose Cluster…

    /// Choose Cluster…: the region's DAX clusters, listed with the connection's AWS keys, signing in as it would (an MFA
    /// code, the browser), through its SSH tunnel and proxy.
    func chooseCluster() {
        guard !isReadingSecrets else {
            Task {
                await secretsTask?.value
                if !isClosed { chooseCluster() }
            }
            return
        }
        if draft.profile.region.isEmpty {
            problem = "Choose the AWS Region: Choose Cluster… lists the DAX clusters in it."
            return
        }
        if let problem = awsProblem(connecting: true) {
            self.problem = problem
            tab = .aws
            return
        }
        problem = nil
        // DAX's management API is the region's, signed with the keys the connection signs with.
        var regional = draft.makeProfile()
        regional.deployment = .aws
        regional.dax = nil
        let profile = regional
        let secrets = draft.secrets
        let connector = connector
        let interaction = interaction
        let current = DynamoDBConnectionDraft.trimmed(draft.dax.clusterName)
        clusterChooser = DynamoDBDAXClusterChooserModel(region: profile.region, current: current.isEmpty ? nil : current) {
            let session = try await connector.connect(profile: profile, secrets: secrets, interaction: interaction)
            do {
                let clusters = try await DAXManagement.clusters(session.client)
                await session.close()
                return clusters
            } catch {
                await session.close()
                throw error
            }
        }
    }

    /// Choose Cluster…'s answer: the cluster fills in the endpoint, TLS and its name, or nothing changes.
    func finishChoosingCluster(_ cluster: DAXClusterDescription?) {
        clusterChooser?.stop()
        clusterChooser = nil
        guard let settings = cluster?.connectionSettings else { return }
        draft.adopt(settings)
        problem = nil
    }

    /// DynamoDB's names for Test Connection's steps.
    func stepTitle(_ kind: ConnectionTestStep.Kind) -> String? {
        switch kind {
        case .awsCredentials:
            switch draft.keys {
            case .identityCenter: "Signing in with IAM Identity Center"
            case .saml, .webIdentity: "Signing in with your identity provider"
            case .localPlaceholder: "Using the placeholder key"
            case .accessKey, .environment, .profile: draft.takesRole && draft.profile.deployment != .local ? "Taking on the IAM role" : "Getting the AWS keys"
            }
        case .connecting:
            switch draft.profile.deployment {
            case .local: "Reaching DynamoDB local"
            case .customEndpoint: "Reaching the endpoint"
            case .aws, .dax: "Reaching Amazon DynamoDB"
            }
        case .authenticating: "AWS taking the keys"
        case .listingDatabases: "Listing tables"
        case .discovering: "Reaching the DAX cluster"
        default: nil
        }
    }

    /// What to check when the endpoint couldn't be reached, that the failure doesn't say.
    var testAdvice: String? {
        guard let testFailure, testSteps.contains(where: { $0.kind == .connecting && $0.outcome == .failed }) else { return nil }
        let profile = draft.makeProfile()
        if profile.deployment == .local, profile.transport != .ssh, profile.proxy == nil, testFailure.contains("couldn’t reach") {
            return "Check that DynamoDB local is running, and that the port is the one it listens on (8000 unless it was started with -port)."
        }
        return nil
    }

    // MARK: Bindings for the tabs

    /// The endpoint field: a connection string pasted there fills in the settings.
    var endpoint: Binding<String> {
        Binding(get: { self.draft.profile.endpointURL }, set: { self.draft.typeEndpoint($0) })
    }

    /// The access key ID field: the `export AWS_ACCESS_KEY_ID=…` lines AWS's tools print, pasted there, fill in the key,
    /// its secret and session token, leaving where requests go as it was.
    var accessKeyID: Binding<String> {
        Binding(get: { self.draft.accessKeyID }, set: { text in
            if text.contains("AWS_ACCESS_KEY_ID") || text.contains("\"AccessKeyId\""), self.draft.takePastedKeys(text) { return }
            self.draft.accessKeyID = text
        })
    }

    /// The DAX cluster's endpoint field.
    var clusterEndpoint: Binding<String> {
        Binding(get: { self.draft.dax.clusterEndpoint }, set: { self.draft.typeClusterEndpoint($0) })
    }

    /// The deployment. DynamoDB local takes the placeholder key in place of a single sign-on, which it can't use.
    var deployment: Binding<DynamoDBDeployment> {
        Binding(get: { self.draft.profile.deployment }, set: { deployment in
            self.draft.profile.deployment = deployment
            if deployment == .local, self.draft.keys.signsInToAWS { self.draft.keys = .localPlaceholder }
            if deployment != .local, self.draft.keys == .localPlaceholder { self.draft.keys = .accessKey }
            self.checkAWSProfile()
        })
    }

    /// A field of digits only.
    func digits(_ keyPath: WritableKeyPath<DynamoDBConnectionDraft, String>) -> Binding<String> {
        Binding(get: { self.draft[keyPath: keyPath] }, set: { self.draft[keyPath: keyPath] = $0.filter { $0.isASCII && $0.isNumber } })
    }
}

extension AppModel {
    /// The Kit connector the DynamoDB editor's Test Connection and Choose Cluster… use: the app's, or in the self-test the
    /// made-up account's.
    static func dynamoDBTestConnector(for app: AppModel, awsFolder: RedshiftConnectionAWSFolder) -> DynamoDBConnector {
        #if DEBUG
        if !(app.dynamoDBConnector is DynamoDBAppConnector) { return SampleDynamoDB.signInConnector(awsFolder: awsFolder) }
        #endif
        return DynamoDBAppConnector.kitConnector(awsFolder: awsFolder)
    }
}
