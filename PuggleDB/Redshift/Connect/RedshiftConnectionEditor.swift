import AppKit
import PuggleDBKit
import SwiftUI

/// An Amazon Redshift connection's editor: the provisioned cluster or Serverless workgroup (its endpoint, port, database,
/// name, AWS Region and account, typed or filled in by Choose Cluster… from what AWS lists for the AWS keys), the way it
/// signs in and each way's fields, the AWS keys (for IAM credentials, AWS Secrets Manager, Choose Cluster… and the
/// cluster's or workgroup's tools), TLS, SSH and a proxy (the shared forms), and Advanced (the
/// application name, query group, timeouts, keepalives, read-only and other settings). Test Connection signs in with the
/// connector, step by step. When nothing took the connection at the endpoint or answered there, the connector's sentence
/// gives AWS's word on the cluster or workgroup ("The cluster “examplecluster” is paused."), or else what can keep one
/// from taking connections; the editor adds what that doesn't cover: the port, the security group, the local stand-in.
@MainActor
@Observable
final class RedshiftConnectionEditorState {
    enum Tab: String, CaseIterable, Identifiable {
        case connection = "Connection", authentication = "Authentication", aws = "AWS", tls = "TLS", ssh = "SSH", proxy = "Proxy", advanced = "Advanced"
        var id: Self { self }
    }

    let app: AppModel
    var draft: RedshiftConnectionDraft
    let isNew: Bool
    var tab: Tab = .connection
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
    /// Whether PuggleDB may read the AWS folder, for an AWS profile's keys: read when the AWS tab shows the profile.
    private(set) var awsFolderAccess: RedshiftConnectionAWSFolder.Access = .notGiven
    /// Why the folder chosen with Allow Access to the AWS Folder… can't be used.
    var awsFolderProblem: String?
    /// The AWS folder's profiles, `default` first, once they're read: the AWS tab's choices.
    private(set) var awsProfileNames: [String] = []
    /// Why the AWS folder's profiles couldn't be read.
    private(set) var awsProfileNamesProblem: String?
    /// Why the AWS profile chosen can't give PuggleDB keys, in the words a sign-in with it would use; nil when it may
    /// work, or PuggleDB may not read the AWS folder.
    private(set) var awsProfileProblem: String?
    /// Choose Cluster…'s sheet, while it shows.
    var clusterChooser: RedshiftConnectionClusterChooserModel?
    /// How Choose Cluster… lists the region's clusters and workgroups: AWS's, unless a self-test gives its own.
    @ObservationIgnored var clusterLoader: RedshiftConnectionClusterChooserModel.Loader?
    @ObservationIgnored private var chooserTask: Task<Void, Never>?
    @ObservationIgnored let connector: (any RelationalConnecting)?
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
    private var openedDraft: RedshiftConnectionDraft

    init(app: AppModel, draft: RedshiftConnectionDraft, isNew: Bool, connector: (any RelationalConnecting)? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment, awsFolder: RedshiftConnectionAWSFolder = .shared) {
        var draft = draft
        if !isNew { draft.unseenSecrets = Set(SecretKind.allCases) }
        self.app = app
        self.draft = draft
        self.isNew = isNew
        self.connector = connector ?? app.relationalConnector(for: .redshift)
        self.environment = environment
        self.awsFolder = awsFolder
        openedDraft = draft
        if !isNew { readSecrets() }
    }

    /// Whether the settings were changed since they were opened.
    var hasChanges: Bool { draft != openedDraft }

    /// Whether a token was pasted for the connection this run.
    var hasPastedToken: Bool { RedshiftPastedTokens.hasPastedToken(for: draft.profile.id) }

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
        func fill<Value: Equatable>(_ kind: SecretKind, _ field: WritableKeyPath<RedshiftConnectionDraft, Value>, _ saved: Value) {
            if draft[keyPath: field] == openedDraft[keyPath: field] { draft[keyPath: field] = saved } else { typedOver.insert(kind) }
            openedDraft[keyPath: field] = saved
        }
        fill(.password, \.password, secrets.password ?? "")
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

    /// The name a connection gets when none is typed: its cluster's or workgroup's, else its host's.
    var suggestedName: String? {
        let profile = draft.makeProfile()
        let named = profile.deployment == .serverless ? profile.effectiveWorkgroupName : profile.effectiveClusterIdentifier
        return profile.host.isEmpty && named.isEmpty ? nil : app.library.library.unusedName(profile.suggestedName)
    }

    /// Checks the settings, saves them (with the tags, and the secrets they use), and returns the saved connection. The
    /// saved secrets are read first, so that one not in the form yet is never taken for one removed; those the form never
    /// showed are left in the keychain as they are, unless they're typed.
    func save(connecting: Bool = false) async -> SavedConnection? {
        isSaving = true
        defer { isSaving = false }
        await secretsTask?.value
        // Cancel was pressed while the keychain kept it waiting.
        guard !isClosed, check(connecting: connecting) else { return nil }
        if draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty, let name = suggestedName { draft.profile.name = name }
        var saved = SavedConnection(redshift: draft.makeProfile(), folderID: draft.folderID)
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
    /// needs the chosen sign-in's password and the AWS keys IAM and AWS Secrets Manager sign with.
    func validation(connecting: Bool) -> (message: String, tab: Tab)? {
        if let problem = connectionProblem() { return (problem, .connection) }
        if let found = signInProblem(connecting: connecting) { return found }
        if let problem = awsProblem(connecting: connecting) { return (problem, .aws) }
        let profile = draft.makeProfile()
        // Redshift's connector refuses these when connecting; the person learns it here, in the same words.
        if let problem = profile.signInTLSProblem { return (problem, .tls) }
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

    /// What's wrong with the endpoint, the cluster's or workgroup's name, the Region or the account, or nil.
    private func connectionProblem() -> String? {
        let profile = draft.makeProfile()
        let host = profile.host
        let serverless = profile.deployment == .serverless
        if host.isEmpty {
            // Signing in through AWS finds the endpoint from the cluster's identifier or the workgroup's name, in its Region.
            let named = serverless ? profile.effectiveWorkgroupName : profile.effectiveClusterIdentifier
            if !draft.findsEndpointThroughAWS || named.isEmpty || (profile.effectiveRegion.isEmpty && !draft.regionMayComeFromAWSProfile) {
                let example = serverless
                    ? "Type the workgroup’s endpoint, such as default-workgroup.123456789012.us-east-1.redshift-serverless.amazonaws.com"
                    : "Type the cluster’s endpoint, such as examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com"
                guard draft.findsEndpointThroughAWS else { return example + "." }
                return example + (serverless ? ", or the workgroup’s name and its AWS Region." : ", or the cluster’s identifier and its AWS Region.")
            }
        } else {
            if host.contains(where: \.isWhitespace) { return "“\(host)” isn’t a host name: host names can’t hold spaces." }
            if host.contains(where: { "/@;=?".contains($0) }) {
                return "“\(host)” isn’t a host name. To fill in the settings from a connection string, use Paste or Copy… on the Connection tab."
            }
            if !MySQLConnectionString.isHost(host) {
                return "“\(host)” isn’t a host name or an IP address. Type just the endpoint’s host, and its port in the Port field."
            }
        }
        if !draft.port.isEmpty, Int(draft.port).map({ (1...65_535).contains($0) }) != true {
            return "The port is a number from 1 to 65,535. Leave it empty for 5439."
        }
        if !profile.clusterIdentifier.isEmpty, !Self.isName(profile.clusterIdentifier, longest: 63) {
            return "“\(profile.clusterIdentifier)” isn’t a cluster identifier: it starts with a letter, and holds only letters, digits and hyphens."
        }
        if !profile.workgroupName.isEmpty, !Self.isName(profile.workgroupName, longest: 64) || profile.workgroupName.count < 3 {
            return "“\(profile.workgroupName)” isn’t a workgroup’s name: it’s 3 to 64 letters, digits and hyphens, starting with a letter."
        }
        if !profile.region.isEmpty, !RedshiftEndpoint.isRegion(profile.region) {
            return "“\(profile.region)” isn’t an AWS Region: a Region’s code looks like us-west-2."
        }
        if !profile.accountID.isEmpty, !RedshiftEndpoint.isAccountID(profile.accountID) {
            return "An AWS account ID is 12 digits, such as 123456789012."
        }
        return nil
    }

    /// Whether text is a cluster identifier or workgroup name AWS takes: a letter first, then letters, digits and single
    /// hyphens, not ending in one.
    private static func isName(_ text: String, longest: Int) -> Bool {
        guard let first = text.unicodeScalars.first, ("a"..."z").contains(first), text.count <= longest, !text.hasSuffix("-"), !text.contains("--") else {
            return false
        }
        return text.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// What the chosen sign-in is missing, and the tab it's on, or nil. Its secrets are asked for only to sign in: a
    /// connection can be saved without them.
    private func signInProblem(connecting: Bool) -> (message: String, tab: Tab)? {
        let profile = draft.makeProfile()
        func here(_ message: String) -> (message: String, tab: Tab) { (message, .authentication) }
        switch profile.authentication {
        case .password:
            if profile.user.isEmpty { return here("Type the database user’s name.") }
            if connecting, draft.password.isEmpty, !draft.unseenSecrets.contains(.password) { return here("Type the password.") }
        case .secretsManager(let settings):
            if settings.secretID.isEmpty { return here("Type the secret’s name or ARN, as AWS Secrets Manager shows it.") }
            if profile.effectiveRegion.isEmpty, !settings.secretID.lowercased().hasPrefix("arn:"), !draft.regionMayComeFromAWSProfile {
                return ("Choose the AWS Region the secret is in: the host doesn’t say.", .connection)
            }
        case .iam(let settings):
            if !settings.usesIAMIdentity {
                if let problem = Self.databaseUserProblem(profile.user) { return here(problem) }
            }
            if let problem = Self.durationProblem(draft.duration) { return here(problem) }
            if let problem = targetProblem(profile, signingIn: "with IAM credentials") { return (problem, .connection) }
        case .browserSSO(let settings):
            if let problem = ssoProblem(settings) { return here(problem) }
            if settings.signsInThroughIAM {
                if let problem = Self.durationProblem(draft.duration) { return here(problem) }
                if let problem = targetProblem(profile, signingIn: "with single sign-on") { return (problem, .connection) }
            }
            if let problem = browserProblem() { return here(problem) }
        case .identityProviderToken(let settings):
            if let problem = tokenProblem(settings) { return here(problem) }
        }
        return nil
    }

    /// What's wrong with the database user IAM's credentials are for, as GetClusterCredentials takes one, or nil.
    private static func databaseUserProblem(_ user: String) -> String? {
        if user.isEmpty { return "Type the database user to sign in as, or sign in as the IAM identity itself." }
        if user.count > 64 { return "A database user’s name is at most 64 characters." }
        if user.first?.isLetter != true { return "A database user’s name starts with a letter." }
        if user.contains(":") || user.contains("/") { return "A database user’s name can’t hold “:” or “/”." }
        if user.lowercased() == "public" { return "PUBLIC can’t sign in: it’s the group every user belongs to." }
        return nil
    }

    /// What's wrong with how long temporary credentials last, or nil.
    private static func durationProblem(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        guard let seconds = Int(text), (900...3_600).contains(seconds) else {
            return "Temporary credentials last 900 to 3,600 seconds. Leave the field empty for 900."
        }
        return nil
    }

    /// What IAM needs to find the cluster or workgroup and isn't there, or nil: the Region, and its name when the host is
    /// an address rather than an endpoint or a custom domain.
    private func targetProblem(_ profile: RedshiftProfile, signingIn: String) -> String? {
        let place = profile.deployment == .serverless ? "workgroup" : "cluster"
        if profile.effectiveRegion.isEmpty, !draft.regionMayComeFromAWSProfile {
            return "Choose the \(place)’s AWS Region to sign in \(signingIn): the host doesn’t say."
        }
        let name = profile.deployment == .serverless ? profile.effectiveWorkgroupName : profile.effectiveClusterIdentifier
        if name.isEmpty, draft.hostIsAddress {
            return profile.deployment == .serverless
                ? "Type the workgroup’s name to sign in \(signingIn): it can’t be read from an IP address."
                : "Type the cluster’s identifier to sign in \(signingIn): it can’t be read from an IP address."
        }
        return nil
    }

    /// What a single sign-on is missing, or nil.
    private func ssoProblem(_ settings: RedshiftSSOSettings) -> String? {
        func https(_ url: String, _ what: String) -> String? {
            url.lowercased().hasPrefix("https://") ? nil : "“\(url)” isn’t an HTTPS address: \(what) starts with https://."
        }
        switch settings.kind {
        case .saml:
            if settings.loginURL.isEmpty { return "Type the sign-in URL of your identity provider’s app for AWS." }
            return https(settings.loginURL, "the identity provider’s sign-in URL")
        case .oidc:
            if settings.issuerURL.isEmpty { return "Type your identity provider’s issuer, such as https://login.example.com." }
            if let problem = https(settings.issuerURL, "an issuer") { return problem }
            for url in [settings.authorizationURL, settings.tokenURL] where !url.isEmpty {
                if let problem = https(url, "an OpenID Connect endpoint") { return problem }
            }
            if settings.clientID.isEmpty { return "Type the client ID your identity provider gave PuggleDB." }
            if settings.roleARN.isEmpty { return "Type the ARN of the IAM role to sign in with, such as arn:aws:iam::123456789012:role/RedshiftUsers." }
            if !settings.roleARN.hasPrefix("arn:") || !settings.roleARN.contains(":role/") {
                return "“\(settings.roleARN)” isn’t an IAM role’s ARN: one looks like arn:aws:iam::123456789012:role/RedshiftUsers."
            }
        case .identityCenter:
            if settings.issuerURL.isEmpty { return "Type IAM Identity Center’s issuer URL, from its settings: https://identitycenter.amazonaws.com/ssoins-…." }
            if let problem = https(settings.issuerURL, "an issuer URL") { return problem }
            if !settings.region.isEmpty, !RedshiftEndpoint.isRegion(settings.region) {
                return "“\(settings.region)” isn’t an AWS Region: a Region’s code looks like us-east-1."
            }
        }
        return nil
    }

    /// What a token from an identity provider is missing, or nil. A pasted token isn't needed here: without one, signing in
    /// asks for it.
    private func tokenProblem(_ settings: RedshiftTokenSettings) -> String? {
        switch settings.source {
        case .browser:
            if settings.tenantID.isEmpty { return "Type the directory (tenant) ID of your organization’s Microsoft Entra ID." }
            if settings.clientID.isEmpty { return "Type the application (client) ID of the app registered for Amazon Redshift." }
            if settings.scope.isEmpty { return "Type the scope Amazon Redshift’s identity provider expects, such as api://<client ID>/jwt_token." }
            if !settings.authority.lowercased().hasPrefix("https://") {
                return "“\(settings.authority)” isn’t an HTTPS address: Microsoft Entra ID’s sign-in address starts with https://."
            }
            if settings.providerName.isEmpty { return "Type the identity provider’s name in Amazon Redshift, as CREATE IDENTITY PROVIDER named it." }
            return browserProblem()
        case .pasted:
            if !settings.pastedKind.isIdentityCenter, settings.providerName.isEmpty {
                return "Type the identity provider’s name in Amazon Redshift, as CREATE IDENTITY PROVIDER named it."
            }
            return nil
        }
    }

    /// What's wrong with the browser's port or wait, or nil.
    private func browserProblem() -> String? {
        if !draft.listenPort.isEmpty, Int(draft.listenPort).map({ (1...65_535).contains($0) }) != true {
            return "The browser’s port is a number from 1 to 65,535. Leave it empty for \(RedshiftSSOSettings.defaultListenPort)."
        }
        if !draft.responseTimeout.isEmpty, (Int(draft.responseTimeout) ?? 0) < RedshiftSSOSettings.minimumResponseTimeoutSeconds {
            return "PuggleDB waits for the browser at least \(RedshiftSSOSettings.minimumResponseTimeoutSeconds) seconds. "
                + "Leave the field empty for \(RedshiftSSOSettings.defaultResponseTimeoutSeconds)."
        }
        return nil
    }

    /// What's missing from the AWS keys, or nil: IAM and AWS Secrets Manager sign in with them, so they're needed to
    /// connect; an access key's ID is needed to save it.
    private func awsProblem(connecting: Bool) -> String? {
        let needed = connecting && draft.signIn.usesAWSKeys
        switch draft.awsKeys {
        case .none:
            return needed ? "Choose where the AWS keys come from: \(draft.signIn.title) signs its requests to AWS with them." : nil
        case .accessKey:
            let id = RedshiftConnectionDraft.trimmed(draft.accessKeyID)
            if id.isEmpty, needed || !draft.awsSecretAccessKey.isEmpty { return "Type the access key ID." }
            if id.contains(where: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }) {
                return "“\(id)” isn’t an access key ID: it’s letters and digits, such as AKIAIOSFODNN7EXAMPLE."
            }
            if needed, draft.awsSecretAccessKey.isEmpty, !draft.unseenSecrets.contains(.awsSecretAccessKey) { return "Type the secret access key." }
        case .environment:
            if needed, !environmentHasKeys {
                return "PuggleDB wasn’t opened with AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY set, so it has no keys from its environment now."
            }
        case .profile:
            guard needed else { return nil }
            let name = draft.effectiveAWSProfileName
            switch awsFolder.access {
            case .given: return nil
            case .notGiven:
                return "To use the AWS profile “\(name)”, allow PuggleDB to read the AWS folder: choose Allow Access to the AWS Folder… in the connection’s AWS settings."
            case .lost:
                return "PuggleDB’s access to the AWS folder no longer works. To use the AWS profile “\(name)”, choose Allow Access to the AWS Folder… again."
            }
        }
        return nil
    }

    /// What's wrong with the Advanced tab's settings, or nil.
    private func advancedProblem() -> String? {
        if !draft.loginTimeout.isEmpty, (Int(draft.loginTimeout) ?? 0) < 1 {
            return "The sign-in timeout is a number of seconds, 1 or more. Leave it empty for \(RedshiftProfile.defaultLoginTimeoutSeconds)."
        }
        if !draft.statementTimeout.isEmpty, (Int(draft.statementTimeout) ?? .max) > 2_147_483 {
            return "The statement timeout is at most 2,147,483 seconds. Type 0, or leave it empty, for no limit."
        }
        if !draft.keepaliveIdle.isEmpty, (Int(draft.keepaliveIdle) ?? 0) < 1 {
            return "The time before the first keepalive is a number of seconds, 1 or more. Leave it empty for PuggleDB’s."
        }
        var seen: Set<String> = []
        for row in draft.parameters {
            let key = RedshiftConnectionDraft.trimmed(row.key)
            guard !key.isEmpty else {
                if !RedshiftConnectionDraft.trimmed(row.value).isEmpty { return "Name each of the other settings." }
                continue
            }
            guard !key.contains(where: { "&;=?".contains($0) || $0.isWhitespace }) else {
                return "“\(key)” isn’t a setting’s name: a name can’t hold spaces, “&”, “;”, “=” or “?”."
            }
            let normalized = key.lowercased().filter { $0 != "_" && $0 != "-" }
            guard seen.insert(normalized).inserted else { return "\(key) is listed twice in the other settings." }
            if Self.secretSettings.contains(normalized) {
                return "Remove \(key) from the other settings: it may hold a secret, and PuggleDB keeps secrets only in your keychain."
            }
            if let tab = Self.settingsWithFields[normalized] {
                return "\(key) has a setting of its own, on the \(tab.rawValue) tab: set it there instead."
            }
        }
        return nil
    }

    /// Settings whose values are secrets, by name in lower case without underscores.
    private static let secretSettings: Set<String> = [
        "password", "pwd", "secretaccesskey", "sessiontoken", "clientsecret", "token", "webidentitytoken", "proxypwd", "proxypassword",
        "sslpassword", "refreshtoken", "accesstoken",
    ]

    /// Settings the editor has a field for, by name in lower case without underscores, and the tab it's on.
    private static let settingsWithFields: [String: Tab] = [
        "host": .connection, "server": .connection, "port": .connection, "database": .connection, "dbname": .connection, "clusterid": .connection,
        "region": .connection, "user": .authentication, "uid": .authentication, "dbuser": .authentication, "dbgroups": .authentication,
        "autocreate": .authentication, "iam": .authentication, "pluginname": .authentication, "secretid": .authentication,
        "accesskeyid": .aws, "profile": .aws, "sslmode": .tls, "ssl": .tls, "applicationname": .advanced, "querygroup": .advanced,
        "readonly": .advanced, "logintimeout": .advanced, "tcpkeepalive": .advanced,
    ]

    // MARK: AWS keys

    /// Whether the `AWS_*` environment variables hold keys: PuggleDB was opened from Terminal with them set.
    var environmentHasKeys: Bool { AWSCredentials.fromEnvironment(environment) != nil }

    /// Whether the AWS tab offers the environment's keys: when they're there, or the settings already use them.
    var offersEnvironmentKeys: Bool { environmentHasKeys || draft.awsKeys == .environment }

    /// The choices the AWS tab offers for where the keys come from.
    var awsKeyChoices: [RedshiftConnectionAWSKeys] {
        RedshiftConnectionAWSKeys.allCases.filter { $0 != .environment || offersEnvironmentKeys }
    }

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
        let files = RedshiftAWSProfileFolder(url: folder, isSecurityScoped: true)
        profileNamesTask = Task {
            let read: Result<[String], any Error>
            do {
                read = .success(try await RedshiftAWSSettings.profileNames(in: files))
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

    /// Checks the AWS profile chosen, reading the AWS folder's files without asking AWS: why it can't give PuggleDB keys,
    /// or nothing. Whether an IAM Identity Center sign-in has expired is known only when connecting.
    func checkAWSProfile() {
        profileCheckTask?.cancel()
        guard draft.awsKeys == .profile, case .given(let folder) = awsFolderAccess else {
            awsProfileProblem = nil
            return
        }
        let name = draft.effectiveAWSProfileName
        let files = RedshiftAWSProfileFolder(url: folder, isSecurityScoped: true)
        profileCheckTask = Task {
            let problem = await RedshiftAWSSettings.profileProblem(named: name, in: files)
            guard !Task.isCancelled else { return }
            awsProfileProblem = problem
        }
    }

    /// Waits for the AWS folder's profiles to be read and the one chosen checked (the self-test).
    func awsFolderRead() async {
        await profileNamesTask?.value
        await profileCheckTask?.value
    }

    /// The AWS tab's choices of profile: the AWS folder's, and the one the settings name when the folder has none by
    /// that name (`awsProfileProblem` says so).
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

    // MARK: Choose Cluster…

    /// Choose Cluster…: the region's clusters and workgroups, listed with the AWS keys the settings give, found as an IAM
    /// sign-in finds them (the AWS folder's profiles included). The saved secret access key may still be on its way from
    /// a keychain that asks first: the sheet waits for it.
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
        let context = RedshiftSignInContext(profile: profile, secrets: draft.secrets, interaction: app.redshiftConnector?.interaction,
                                            environment: environment, awsProfileFiles: awsFolder)
        clusterChooser = RedshiftConnectionClusterChooserModel(context: context, refusal: chooserRefusal(profile), loader: clusterLoader)
    }

    /// Why Choose Cluster… can't ask AWS, said without asking: the settings have no AWS keys, or no Region to ask in (one
    /// an AWS profile may name is found when asking).
    private func chooserRefusal(_ profile: RedshiftProfile) -> String? {
        guard profile.aws != nil else { return RedshiftConnectionClusterChooserModel.noKeys }
        if profile.effectiveRegion.isEmpty, draft.awsKeys != .profile {
            return "Choose the AWS Region on the Connection tab: Choose Cluster… lists the clusters and workgroups in it."
        }
        return nil
    }

    /// Choose Cluster…'s answer: the cluster or workgroup fills in the settings, or nothing changes.
    func finishChoosingCluster(_ choice: RedshiftConnectionClusterChoice?) {
        clusterChooser = nil
        guard let choice else { return }
        draft.adopt(choice)
        problem = nil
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
            testFailure = "This version of PuggleDB can’t connect to Amazon Redshift."
            isTesting = false
            return
        }
        draft.keepPastedToken()
        let profile = draft.makeProfile()
        let saved = SavedConnection(redshift: profile, folderID: draft.folderID)
        let secrets = draft.secrets
        testGeneration += 1
        let generation = testGeneration
        let progress: @Sendable (ConnectionTestStep) -> Void = { [weak self] step in
            Task { @MainActor in
                guard let self, generation == self.testGeneration else { return }
                self.record(step)
            }
        }
        // A sign-in's waiting sheet shows over the editor, and its Cancel stops the test.
        RedshiftSignInPrompter.testCancellers[profile.id] = { [weak self] in self?.stopTest() }
        testTask = Task {
            let outcome: Result<RelationalTestResult, any Error>
            do {
                outcome = .success(try await connector.test(saved, secrets: secrets, progress: progress))
            } catch {
                outcome = .failure(error)
            }
            guard generation == testGeneration else { return }
            RedshiftSignInPrompter.testCancellers[profile.id] = nil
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

    /// What to check when nothing took the connection at the endpoint, or nothing answered there, that the failure doesn't
    /// say: the connector's sentence goes on with AWS's word on the cluster or workgroup (that it's paused, say), or else
    /// with what can keep one from taking connections (being paused, or taking them only from its VPC). Nil for any other
    /// failure, and through an SSH tunnel or a proxy.
    var testAdvice: String? {
        let profile = draft.makeProfile()
        guard profile.transport != .ssh, profile.proxy == nil, let testFailure, testFailure.hasPrefix("Couldn’t reach "),
              testSteps.contains(where: { $0.kind == .connecting && $0.outcome == .failed }) else { return nil }
        // The sentence names the endpoint (AWS's, for a connection without a host), then why: "Couldn’t reach
        // examplecluster.…:5439: connection refused.", "… within 30 seconds: the server didn’t answer."
        let refused = testFailure.contains(": connection refused.")
        guard refused || testFailure.contains(": the connection timed out.") || testFailure.contains(": the server didn’t answer.") else { return nil }
        if draft.isLoopbackHost {
            return "Nothing takes connections there. Check that the Redshift stand-in is running on this Mac, and that the port is the one it listens on."
        }
        let what = profile.deployment == .serverless ? "workgroup" : "cluster"
        if refused {
            return "Nothing takes connections there. Check the host and the port: a \(what) takes connections on port \(RedshiftProfile.defaultPort) "
                + "unless it was made with another."
        }
        return "Nothing answered there. Check that the \(what)’s security group lets this Mac in on port \(profile.port)."
    }

    func stopTest() {
        testTask?.cancel()
        testTask = nil
        testGeneration += 1
        RedshiftSignInPrompter.testCancellers[draft.profile.id] = nil
        if isTesting {
            isTesting = false
            testFailure = "Stopped."
        }
    }

    /// Stops what's running for the editor: it's closing.
    func close() {
        isClosed = true
        stopTest()
        chooserTask?.cancel()
        chooserTask = nil
        clusterChooser?.stop()
        clusterChooser = nil
    }

    /// Redshift's names for Test Connection's steps, where the shared ones don't fit. `resolving` is listed only for a
    /// connection without a host, whose endpoint is looked up in AWS (after `iamToken` for single sign-on through IAM
    /// without AWS keys); `iamToken` is the credential IAM, single sign-on or an identity provider's token sends, and
    /// `awsSecret` AWS Secrets Manager's, under the shared name.
    func stepTitle(_ kind: ConnectionTestStep.Kind) -> String? {
        switch kind {
        case .resolving: "Looking up the endpoint in AWS"
        case .connecting: draft.profile.deployment == .serverless ? "Reaching the workgroup" : "Reaching the cluster"
        case .serverVersion: "Reading Amazon Redshift’s version"
        case .iamToken:
            switch draft.signIn {
            case .iam: "Getting temporary credentials from IAM"
            case .browserSSO: "Signing in with your identity provider"
            case .identityProviderToken: "Getting the identity provider’s token"
            case .password, .secretsManager: nil
            }
        default: nil
        }
    }

    /// The databases Test Connection found, when the connection opens Redshift's `dev` because none is typed: another can
    /// be chosen.
    var databasesToOffer: [String] {
        guard !isTesting, draft.profile.database.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return (testResult?.databases ?? []).filter { $0 != RedshiftProfile.defaultDatabase && $0 != "padb_harvest" }
    }

    /// Start in This Database: the one chosen of those Test Connection found is the one connections open.
    func open(database: String) {
        draft.profile.database = database
        chosenDatabase = database
    }

    // MARK: Bindings for the tabs

    /// The Host field: a connection string, or an endpoint with its port and database, pasted there fills in the settings.
    var host: Binding<String> {
        Binding(get: { self.draft.profile.host }, set: { self.draft.typeHost($0) })
    }

    /// The way of signing in. IAM credentials and AWS Secrets Manager need AWS keys: choosing one when there are none
    /// starts an access key on the AWS tab.
    var signIn: Binding<RedshiftConnectionSignIn> {
        Binding(get: { self.draft.signIn }, set: { method in
            self.draft.signIn = method
            if method.usesAWSKeys, self.draft.awsKeys == .none { self.draft.awsKeys = .accessKey }
        })
    }

    /// A field of digits only: the port, the timeouts, the browser's port.
    func digits(_ keyPath: WritableKeyPath<RedshiftConnectionDraft, String>) -> Binding<String> {
        Binding(get: { self.draft[keyPath: keyPath] }, set: { self.draft[keyPath: keyPath] = $0.filter { $0.isASCII && $0.isNumber } })
    }

    /// One of a single sign-on's fields.
    func sso<Value>(_ keyPath: WritableKeyPath<RedshiftSSOSettings, Value>) -> Binding<Value> {
        Binding(get: { self.draft.sso[keyPath: keyPath] }, set: { self.draft.sso[keyPath: keyPath] = $0 })
    }

    /// One of an identity provider token's fields.
    func token<Value>(_ keyPath: WritableKeyPath<RedshiftTokenSettings, Value>) -> Binding<Value> {
        Binding(get: { self.draft.token[keyPath: keyPath] }, set: { self.draft.token[keyPath: keyPath] = $0 })
    }

    /// One of IAM's fields.
    func iam<Value>(_ keyPath: WritableKeyPath<RedshiftIAMSettings, Value>) -> Binding<Value> {
        Binding(get: { self.draft.iam[keyPath: keyPath] }, set: { self.draft.iam[keyPath: keyPath] = $0 })
    }
}

struct RedshiftConnectionEditorView: View {
    @Bindable var editor: RedshiftConnectionEditorState
    /// Called with the saved connection and whether to connect, or nil when cancelled.
    let finish: (SavedConnection?, Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ConnectionEditorHeader(title: editor.isNew ? "New Amazon Redshift Connection" : "Edit Amazon Redshift Connection",
                                   name: $editor.draft.profile.name, color: $editor.draft.profile.color, folderID: $editor.draft.folderID,
                                   folders: editor.app.library.folders, tags: $editor.draft.tags,
                                   tagSuggestions: ConnectionTagInput.suggestions(from: editor.app.library.connections, excluding: editor.draft.profile.id),
                                   namePlaceholder: editor.suggestedName ?? "Connection name")
            Divider()
            Picker("Settings", selection: $editor.tab) {
                ForEach(RedshiftConnectionEditorState.Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            ScrollView {
                Group {
                    switch editor.tab {
                    case .connection: RedshiftConnectionTab(editor: editor)
                    case .authentication: RedshiftAuthenticationTab(editor: editor)
                    case .aws: RedshiftAWSTab(editor: editor)
                    case .tls: RedshiftTLSTab(editor: editor)
                    case .ssh:
                        SSHTunnelForm(transport: $editor.draft.profile.transport, settings: $editor.draft.profile.ssh, password: $editor.draft.sshPassword,
                                      privateKey: $editor.draft.sshPrivateKey, passphrase: $editor.draft.sshPrivateKeyPassphrase,
                                      hostTab: RedshiftConnectionEditorState.Tab.connection.rawValue)
                    case .proxy:
                        ProxyForm(settings: $editor.draft.profile.proxy, password: $editor.draft.proxyPassword,
                                  throughSSH: editor.draft.profile.transport == .ssh)
                    case .advanced: RedshiftAdvancedTab(editor: editor)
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
        .sheet(isPresented: $editor.showsTest) { RedshiftTestConnectionView(editor: editor) }
        .sheet(item: $editor.clusterChooser) { chooser in
            RedshiftConnectionClusterChooserView(model: chooser) { choice in editor.finishChoosingCluster(choice) }
        }
        .sheet(isPresented: $editor.showsConnectionString) {
            ConnectionStringSheet(placeholder: "redshift://awsuser@examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com/dev",
                                  explanation: "Paste a connection string to fill in the settings: a redshift:// link, a jdbc:redshift:// or jdbc:redshift:iam:// URL, "
                                      + "ODBC settings, or the endpoint from the Amazon Redshift console. Or copy the one these settings make, which never holds a secret.",
                                  current: { editor.draft.connectionString },
                                  use: { try editor.draft.apply(connectionString: $0) },
                                  close: { editor.showsConnectionString = false })
        }
    }

    /// What Test Connection says it signed in to: "Amazon Redshift 1.0.77467, TLS 1.3", or "…, without TLS".
    static func summary(_ result: RelationalTestResult) -> String {
        result.serverDescription + ", " + (result.tlsVersion ?? "without TLS")
    }
}

// MARK: - Test Connection

struct RedshiftTestConnectionView: View {
    @Bindable var editor: RedshiftConnectionEditorState

    var body: some View {
        ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                            steps: editor.testSteps, connected: editor.testResult.map(RedshiftConnectionEditorView.summary),
                            failure: editor.testFailure, stop: { editor.stopTest() }, done: { editor.showsTest = false },
                            accessory: accessory, stepTitle: { editor.stepTitle($0) }, saysFailureOnce: true, advice: editor.testAdvice)
    }

    private var accessory: AnyView? {
        if let database = editor.chosenDatabase {
            return AnyView(Label("Connections open “\(database)” now. Save the connection to keep that.", systemImage: "checkmark.circle.fill")
                .font(.db(12.5))
                .foregroundStyle(Theme.success)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45))))
        }
        let databases = editor.databasesToOffer
        return databases.isEmpty ? nil : AnyView(RedshiftDatabaseOffer(editor: editor, databases: databases))
    }
}

/// The databases Test Connection found besides `dev`, to choose the one connections open.
private struct RedshiftDatabaseOffer: View {
    @Bindable var editor: RedshiftConnectionEditorState
    let databases: [String]
    @State private var chosen = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Connections open the \(RedshiftProfile.defaultDatabase) database. To open another, choose it.")
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Picker("Database", selection: Binding(get: { chosen.isEmpty ? (databases.first ?? "") : chosen }, set: { chosen = $0 })) {
                    ForEach(databases, id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
                .fixedSize()
                Button("Open This Database") { editor.open(database: chosen.isEmpty ? (databases.first ?? "") : chosen) }
                    .help("Make the chosen database the one connections open")
                Spacer()
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45)))
    }
}
