import AppKit
import PuggleDBKit
import SwiftUI

/// A Redis connection being made or edited: its settings, plus what the form shows separately (the servers and the
/// logical database as typed, the tags, and the secrets).
struct RedisConnectionDraft: Equatable {
    var profile: RedisProfile
    var folderID: UUID?
    var tags: [ConnectionTag] = []
    /// The servers as typed: the server, a cluster's seed nodes, or the sentinels. An empty port is the deployment's own
    /// (6379, or 26379 for sentinels).
    var hosts: [HostRow]
    /// The logical database as typed; empty means 0.
    var database: String
    /// The server's password; for a Sentinel connection, the primary's.
    var password = ""
    /// The sentinels' own password, for a Sentinel connection.
    var sentinelPassword = ""
    var clientCertificate: Data?
    var clientCertificateName: String?
    var clientCertificatePassword = ""
    var sshPassword = ""
    var sshPrivateKey: Data?
    var sshPrivateKeyPassphrase = ""
    var proxyPassword = ""
    /// The kinds of secret the keychain may hold that the form hasn't shown: every one until they're read (or when they
    /// can't be), then those typed over meanwhile. Saving leaves them there unless they're typed, and a client certificate
    /// among them stays in use.
    var unseenSecrets: Set<SecretKind> = []

    /// A new connection, to Redis on this Mac.
    init() {
        self.init(profile: RedisProfile(id: RedisProfile.ID(UUID()), color: .default), folderID: nil)
    }

    init(saved: SavedConnection) {
        self.init(profile: saved.redis ?? RedisProfile(id: saved.id, name: saved.name), folderID: saved.folderID)
        tags = saved.tags
    }

    private init(profile: RedisProfile, folderID: UUID?) {
        self.profile = profile
        self.folderID = folderID
        hosts = Self.hostRows(profile.hosts, deployment: profile.deployment)
        database = profile.database == 0 ? "" : String(profile.database)
    }

    /// A new connection from a `redis://` or `rediss://` connection string (or a bare host and port), with the string's
    /// password.
    init(parsing text: String, library: LibraryModel) throws {
        let parsed = try RedisConnectionString.parse(text)
        var profile = parsed.profile
        profile.id = RedisProfile.ID(UUID())
        profile.color = .default
        profile.name = library.library.unusedName(parsed.profile.suggestedName)
        self.init(profile: profile, folderID: nil)
        password = parsed.password ?? ""
    }

    // MARK: The first server

    /// The first server's host: the Server tab's field when there's one server.
    var host: String {
        get { hosts.first?.host ?? "" }
        set {
            if hosts.isEmpty { hosts = [HostRow(host: newValue, port: "")] } else { hosts[0].host = newValue }
        }
    }

    /// The first server's port as typed; empty is the deployment's own.
    var port: String {
        get { hosts.first?.port ?? "" }
        set {
            if hosts.isEmpty { hosts = [HostRow(host: "", port: newValue)] } else { hosts[0].port = newValue }
        }
    }

    /// What's typed in the first server's host field: a `redis://` or `rediss://` connection string pasted there fills in
    /// the form instead, as From URI does.
    mutating func typeFirstHost(_ text: String) {
        if RedisConnectionString.looksLikeConnectionString(text), (try? apply(connectionString: text)) != nil { return }
        host = text
    }

    /// The port an empty port field stands for: 26379 for sentinels, else 6379.
    static func defaultPort(for deployment: RedisDeployment) -> Int {
        deployment == .sentinel ? RedisHost.defaultSentinelPort : RedisHost.defaultPort
    }

    /// The servers as rows, with the deployment's own port left for the field's placeholder to show.
    static func hostRows(_ hosts: [RedisHost], deployment: RedisDeployment) -> [HostRow] {
        let defaultPort = defaultPort(for: deployment)
        let rows = hosts.map { HostRow(host: $0.host, port: $0.port == defaultPort ? "" : String($0.port)) }
        return rows.isEmpty ? [HostRow(host: "localhost", port: "")] : rows
    }

    // MARK: Connection strings

    /// Fills the form from a connection string (From URI): the servers, the user, the database, TLS (with the checks it
    /// turns off and the server name) and the string's options. The name, color, folder, tags, the deployment and the
    /// sentinels' settings, certificates, SSH and proxy, and PuggleDB's own settings (the environment, read-only, the
    /// key delimiters…) stay; so does the password, unless the string has one.
    mutating func apply(connectionString text: String) throws {
        let parsed = try RedisConnectionString.parse(text)
        let read = parsed.profile
        profile.hosts = read.hosts
        profile.username = read.username
        profile.database = read.database
        profile.tls.isEnabled = read.tls.isEnabled
        profile.tls.allowsInvalidCertificates = read.tls.allowsInvalidCertificates
        profile.tls.allowsInvalidHostnames = read.tls.allowsInvalidHostnames
        profile.tlsServerName = read.tlsServerName
        profile.protocolPreference = read.protocolPreference
        profile.connectTimeoutSeconds = read.connectTimeoutSeconds
        profile.commandTimeoutSeconds = read.commandTimeoutSeconds
        profile.clientName = read.clientName
        profile.extraParameters = read.extraParameters
        hosts = Self.hostRows(read.hosts, deployment: profile.deployment)
        database = read.database == 0 ? "" : String(read.database)
        if let newPassword = parsed.password { password = newPassword }
    }

    /// The connection string the settings make, without the password.
    var connectionString: String { RedisConnectionString.format(makeProfile()) }

    // MARK: Saving

    /// The settings as they'll be saved: the servers and the database as typed, made into the profile's. Only what the
    /// settings use is kept: the sentinels' settings for a Sentinel connection, the database outside a cluster (which
    /// has only database 0), and TLS's details when TLS is on.
    func makeProfile() -> RedisProfile {
        var result = profile
        result.name = result.name.trimmingCharacters(in: .whitespaces)
        let defaultPort = Self.defaultPort(for: profile.deployment)
        result.hosts = hosts.compactMap { row in
            var host = row.host.trimmingCharacters(in: .whitespaces)
            // An IPv6 address typed as a connection string writes it.
            if host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 { host = String(host.dropFirst().dropLast()) }
            return host.isEmpty ? nil : RedisHost(host: host, port: Int(row.port) ?? defaultPort)
        }
        result.database = profile.deployment == .cluster ? 0 : Int(database) ?? 0
        result.username = profile.username.trimmingCharacters(in: .whitespaces)
        if profile.deployment == .sentinel {
            let sentinel = profile.sentinel ?? RedisSentinelSettings()
            result.sentinel = RedisSentinelSettings(group: sentinel.group.trimmingCharacters(in: .whitespaces),
                                                    username: sentinel.username.trimmingCharacters(in: .whitespaces))
        } else {
            result.sentinel = nil
        }
        if result.usesTLS {
            result.tls.usesClientCertificate = clientCertificate != nil || (unseenSecrets.contains(.clientCertificate) && profile.tls.usesClientCertificate)
            if result.tls.allowsInvalidCertificates { result.tls.caCertificate = nil }
            let serverName = profile.tlsServerName?.trimmingCharacters(in: .whitespaces) ?? ""
            result.tlsServerName = serverName.isEmpty ? nil : serverName
        } else {
            result.tls = TLSSettings(isEnabled: false)
            result.tlsServerName = nil
        }
        let clientName = profile.clientName?.trimmingCharacters(in: .whitespaces) ?? ""
        result.clientName = clientName.isEmpty ? nil : clientName
        var seen: Set<String> = []
        let delimiters = profile.keyDelimiters.filter { !$0.isEmpty && seen.insert($0).inserted }
        result.keyDelimiters = delimiters.isEmpty ? [":"] : delimiters
        return result
    }

    /// The secrets the settings use, for the keychain: those a setting no longer uses are left out (and so removed).
    var secrets: ConnectionSecrets {
        let ssh = profile.transport == .ssh ? profile.ssh : nil
        let usesTLS = profile.usesTLS
        return ConnectionSecrets(
            password: password.isEmpty ? nil : password,
            clientCertificate: usesTLS ? clientCertificate : nil,
            clientCertificatePassword: usesTLS && clientCertificate != nil && !clientCertificatePassword.isEmpty ? clientCertificatePassword : nil,
            sshPassword: ssh?.authMethod == .password && !sshPassword.isEmpty ? sshPassword : nil,
            sshPrivateKey: ssh?.authMethod == .privateKey ? sshPrivateKey : nil,
            sshPrivateKeyPassphrase: ssh?.authMethod == .privateKey && sshPrivateKey != nil && !sshPrivateKeyPassphrase.isEmpty ? sshPrivateKeyPassphrase : nil,
            proxyPassword: profile.proxy != nil && !proxyPassword.isEmpty ? proxyPassword : nil,
            sentinelPassword: profile.deployment == .sentinel && !sentinelPassword.isEmpty ? sentinelPassword : nil
        )
    }
}

// MARK: - The editor's state

/// The Redis connection editor: how the connection finds its servers (one server, a cluster, or a primary through
/// sentinels), signing in, TLS, SSH, a proxy and the advanced settings, with Test Connection, Find Groups for
/// sentinels, Save and Save & Connect.
@MainActor
@Observable
final class RedisConnectionEditorState {
    enum Tab: String, CaseIterable, Identifiable {
        case server = "Server", authentication = "Authentication", tls = "TLS", ssh = "SSH", proxy = "Proxy", advanced = "Advanced"
        var id: Self { self }
    }

    let app: AppModel
    var draft: RedisConnectionDraft
    let isNew: Bool
    var tab: Tab = .server
    /// What's missing or wrong with the settings, in a sentence.
    var problem: String?
    var isSaving = false
    /// Whether the saved connection's secrets are being read from the keychain, which Test Connection and Save wait for.
    private(set) var isReadingSecrets = false
    /// Why the saved secrets couldn't be read, in a sentence; nil when they were. Saving then leaves them in the keychain
    /// as they are, but for those typed over.
    private(set) var secretsProblem: String?
    /// Test Connection's steps while it runs (or how it went).
    var testSteps: [ConnectionTestStep] = []
    var testResult: RedisTestResult?
    var testFailure: String?
    var isTesting = false
    var showsTest = false
    /// The groups the sentinels watch, once Find Groups (or a test that found a sentinel) has listed them.
    var sentinelGroups: [RedisSentinelGroup]?
    var isFindingGroups = false
    /// Why the groups couldn't be listed.
    var groupsProblem: String?
    /// The connector tests and Find Groups go through: the app's, unless another is given (the self-test's).
    @ObservationIgnored let connector: any RedisConnector
    @ObservationIgnored private var testTask: Task<Void, Never>?
    @ObservationIgnored private var secretsTask: Task<Void, Never>?
    @ObservationIgnored private var groupsTask: Task<Void, Never>?
    @ObservationIgnored private var groupsLookup = 0
    @ObservationIgnored private var isClosed = false

    /// The settings as they were opened (with the saved secrets once they're read), to tell whether anything changed.
    private var openedDraft: RedisConnectionDraft

    init(app: AppModel, draft: RedisConnectionDraft, isNew: Bool, connector: (any RedisConnector)? = nil) {
        var draft = draft
        if !isNew { draft.unseenSecrets = Set(SecretKind.allCases) }
        self.app = app
        self.draft = draft
        self.isNew = isNew
        self.connector = connector ?? app.redisConnector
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
        func fill<Value: Equatable>(_ kind: SecretKind, _ field: WritableKeyPath<RedisConnectionDraft, Value>, _ saved: Value) {
            if draft[keyPath: field] == openedDraft[keyPath: field] { draft[keyPath: field] = saved } else { typedOver.insert(kind) }
            openedDraft[keyPath: field] = saved
        }
        fill(.password, \.password, secrets.password ?? "")
        fill(.sentinelPassword, \.sentinelPassword, secrets.sentinelPassword ?? "")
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

    var canSave: Bool { !isSaving }

    /// The name a connection saved without one gets: its first server's (a Sentinel connection's group's), with the
    /// database, that no other connection has; nil while it has no host.
    var suggestedName: String? {
        let profile = draft.makeProfile()
        return profile.hosts.isEmpty ? nil : app.library.library.unusedName(profile.suggestedName)
    }

    /// Checks the settings, saves them (with the tags, and the secrets they use), and returns the saved connection. The
    /// saved secrets are read first, so that one that isn't in the form yet is never taken for one removed; when they
    /// couldn't be, only those typed are saved.
    func save() async -> SavedConnection? {
        isSaving = true
        defer { isSaving = false }
        await secretsTask?.value
        // Cancel was pressed while the keychain kept it waiting.
        guard !isClosed else { return nil }
        problem = validate()
        guard problem == nil else { return nil }
        if draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty, let name = suggestedName { draft.profile.name = name }
        var saved = SavedConnection(redis: draft.makeProfile(), folderID: draft.folderID)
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

    // MARK: Deployment

    /// Changes how the connection finds its servers. Ports left empty follow the new deployment's own (26379 for
    /// sentinels); the groups found for sentinels are forgotten when it isn't Sentinel any more.
    func setDeployment(_ deployment: RedisDeployment) {
        guard deployment != draft.profile.deployment else { return }
        draft.profile.deployment = deployment
        if deployment == .sentinel {
            if draft.profile.sentinel == nil { draft.profile.sentinel = RedisSentinelSettings() }
        } else {
            stopFindingGroups()
            sentinelGroups = nil
            groupsProblem = nil
        }
    }

    /// The group a Sentinel connection connects to.
    func chooseGroup(_ name: String) {
        var sentinel = draft.profile.sentinel ?? RedisSentinelSettings()
        sentinel.group = name
        draft.profile.sentinel = sentinel
    }

    /// Lists the groups the sentinels watch (`SENTINEL MASTERS` on the first one that answers, signing in with the
    /// sentinels' user and password). When there's only one and none is chosen, it's chosen. The sentinels' saved
    /// password may still be on its way from the keychain: the lookup waits for it.
    func findSentinelGroups() {
        stopFindingGroups()
        if let problem = hostsProblem() {
            groupsProblem = problem
            return
        }
        groupsProblem = nil
        isFindingGroups = true
        groupsLookup += 1
        let lookup = groupsLookup
        let connector = connector
        groupsTask = Task {
            while isReadingSecrets, let reading = secretsTask { await reading.value }
            guard lookup == groupsLookup else { return }
            let request = RedisConnectionRequest(profile: draft.makeProfile(), secrets: draft.secrets)
            let outcome: Result<[RedisSentinelGroup], any Error>
            do {
                outcome = .success(try await connector.sentinelGroups(request))
            } catch {
                outcome = .failure(error)
            }
            guard lookup == groupsLookup else { return }
            isFindingGroups = false
            switch outcome {
            case .success(let groups):
                sentinelGroups = groups.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                if groups.isEmpty {
                    groupsProblem = "The sentinels watch no groups yet."
                } else if groups.count == 1, draft.profile.sentinel?.group.trimmingCharacters(in: .whitespaces).isEmpty ?? true {
                    chooseGroup(groups[0].name)
                }
            case .failure(let error):
                if !(error is CancellationError) { groupsProblem = Self.groupsMessage(error) }
            }
        }
    }

    func stopFindingGroups() {
        groupsTask?.cancel()
        groupsTask = nil
        groupsLookup += 1
        isFindingGroups = false
    }

    /// Why the groups couldn't be listed, in a sentence: a server that doesn't know SENTINEL isn't a sentinel.
    static func groupsMessage(_ error: any Error) -> String {
        if let reply = error as? RedisError, reply.message.lowercased().contains("unknown command") {
            return "That server isn’t a sentinel: it doesn’t know SENTINEL MASTERS. Check the host and port (sentinels usually listen on 26379)."
        }
        return OpenConnection.message(error)
    }

    /// The groups Test Connection found when the server turned out to be a sentinel, and the connection isn't a Sentinel
    /// one yet.
    var foundSentinelGroups: [RedisSentinelGroup] {
        guard draft.profile.deployment != .sentinel else { return [] }
        return testResult?.sentinelGroups ?? []
    }

    /// Test Connection found a sentinel: the connection becomes a Sentinel one that reaches the sentinels tested (at
    /// the ports tested), signs in to them as the test did, and connects to `group` (the only one, when it watches one).
    func switchToSentinel(group: String?) {
        let groups = testResult?.sentinelGroups ?? []
        let testedDefault = RedisConnectionDraft.defaultPort(for: draft.profile.deployment)
        for index in draft.hosts.indices {
            let port = Int(draft.hosts[index].port) ?? testedDefault
            draft.hosts[index].port = port == RedisHost.defaultSentinelPort ? "" : String(port)
        }
        draft.profile.deployment = .sentinel
        var sentinel = draft.profile.sentinel ?? RedisSentinelSettings()
        sentinel.username = draft.profile.username
        if let group { sentinel.group = group } else if groups.count == 1 { sentinel.group = groups[0].name }
        draft.profile.sentinel = sentinel
        draft.sentinelPassword = draft.password
        sentinelGroups = groups.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        groupsProblem = nil
        showsTest = false
        tab = .server
    }

    // MARK: Checking the settings

    /// What's missing or wrong, in a sentence, or nil.
    func validate() -> String? {
        if let problem = hostsProblem() { return problem }
        let profile = draft.makeProfile()
        if profile.deployment == .sentinel, (profile.sentinel?.group ?? "").isEmpty {
            return "Type the name of the group to connect to on the Server tab, or find the groups the sentinels watch."
        }
        if profile.usesTLS, let name = profile.tlsServerName, name.contains(where: \.isWhitespace) {
            return "The TLS server name is a host name, so it can’t hold spaces."
        }
        if let name = profile.clientName, name.unicodeScalars.contains(where: { !(0x21...0x7E).contains($0.value) }) {
            let suggestion = String(name.unicodeScalars.map { (0x21...0x7E).contains($0.value) ? Character($0) : "-" })
            return "Redis takes a client name without spaces or special characters: try “\(suggestion)” on the Advanced tab."
        }
        if profile.transport == .ssh {
            let ssh = profile.ssh ?? SSHSettings()
            if ssh.host.trimmingCharacters(in: .whitespaces).isEmpty { return "Type the SSH server’s host name on the SSH tab." }
            if !(1...65535).contains(ssh.port) { return "The SSH server’s port, \(ssh.port), isn’t a port number (1 to 65535)." }
            if ssh.username.trimmingCharacters(in: .whitespaces).isEmpty { return "Type your user name on the SSH server, on the SSH tab." }
            if ssh.authMethod == .privateKey, draft.sshPrivateKey == nil, !draft.unseenSecrets.contains(.sshPrivateKey) { return "Choose your SSH private key on the SSH tab." }
        }
        if let proxy = profile.proxy {
            if proxy.host.trimmingCharacters(in: .whitespaces).isEmpty { return "Type the proxy server’s host name on the Proxy tab." }
            if !(1...65535).contains(proxy.port) { return "The proxy server’s port, \(proxy.port), isn’t a port number (1 to 65535)." }
        }
        return nil
    }

    /// What's wrong with the servers as typed, or nil.
    func hostsProblem() -> String? {
        let typed = draft.hosts.filter { !$0.host.trimmingCharacters(in: .whitespaces).isEmpty }
        if typed.isEmpty {
            switch draft.profile.deployment {
            case .cluster: return "Type the host name of one of the cluster’s nodes on the Server tab."
            case .sentinel: return "Type a sentinel’s host name on the Server tab."
            case .automatic, .standalone: return "Type the server’s host name on the Server tab."
            }
        }
        for row in draft.hosts where !row.port.isEmpty && (Int(row.port).map { !(1...65535).contains($0) } ?? true) {
            return "Port \(row.port) isn’t a port number (1 to 65535)."
        }
        for row in typed {
            let host = row.host.trimmingCharacters(in: .whitespaces)
            if host.contains(where: \.isWhitespace) {
                return "“\(host)” isn’t a host name: host names can’t hold spaces."
            }
            if host.contains("/") || host.contains("@") || host.contains("?") {
                return "“\(host)” isn’t a host name. To fill in the settings from a connection string, use From URI on the Server tab."
            }
            let parts = host.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, parts[1].allSatisfy(\.isNumber) {
                return "Type the port in the Port field: “\(host)” has it after the host name."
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
        let request = RedisConnectionRequest(profile: draft.makeProfile(), secrets: draft.secrets)
        let connector = connector
        let progress: @Sendable (ConnectionTestStep) -> Void = { [weak self] step in
            Task { @MainActor in self?.record(step) }
        }
        testTask = Task {
            do {
                testResult = try await connector.test(request, progress: progress)
            } catch is CancellationError {
                testFailure = "Stopped."
            } catch {
                testFailure = OpenConnection.message(error)
            }
            isTesting = false
        }
    }

    private func record(_ step: ConnectionTestStep) {
        // Steps that don't apply to this connection (resolving a DNS seed list, finding a cluster's nodes for a single
        // server) aren't listed.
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
        return "Nothing takes connections there. Check that the \(profile.deployment == .sentinel ? "sentinel" : "Redis server") is running, that the port is "
            + "the one it listens on (its port setting), and, on another machine, that it listens on the network (bind) and no firewall is in the way."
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
        stopFindingGroups()
    }

    // MARK: Bindings for the tabs

    /// A text field's binding to an optional setting: an empty field is nil.
    func text(_ keyPath: WritableKeyPath<RedisProfile, String?>) -> Binding<String> {
        Binding(get: { self.draft.profile[keyPath: keyPath] ?? "" },
                set: { self.draft.profile[keyPath: keyPath] = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 })
    }

    /// A text field's binding to an optional number: only digits are kept, and an empty field is nil.
    func number(_ keyPath: WritableKeyPath<RedisProfile, Int?>) -> Binding<String> {
        Binding(get: { self.draft.profile[keyPath: keyPath].map(String.init) ?? "" },
                set: { self.draft.profile[keyPath: keyPath] = Int($0.filter(\.isNumber)) })
    }

    /// The Sentinel group's field.
    var groupText: Binding<String> {
        Binding(get: { self.draft.profile.sentinel?.group ?? "" }, set: { self.chooseGroup($0) })
    }

    /// The sentinels' user name field.
    var sentinelUsername: Binding<String> {
        Binding(get: { self.draft.profile.sentinel?.username ?? "" }, set: { name in
            var sentinel = self.draft.profile.sentinel ?? RedisSentinelSettings()
            sentinel.username = name
            self.draft.profile.sentinel = sentinel
        })
    }
}

// MARK: - The editor

struct RedisConnectionEditorView: View {
    @Bindable var editor: RedisConnectionEditorState
    /// Called with the saved connection (nil when cancelled), and whether to connect to it.
    let finish: (SavedConnection?, Bool) -> Void
    @State private var showsURISheet = false

    var body: some View {
        VStack(spacing: 0) {
            ConnectionEditorHeader(title: editor.isNew ? "New Redis Connection" : "Edit Redis Connection", name: $editor.draft.profile.name,
                                   color: $editor.draft.profile.color, folderID: $editor.draft.folderID, folders: editor.app.library.folders,
                                   tags: $editor.draft.tags,
                                   tagSuggestions: ConnectionTagInput.suggestions(from: editor.app.library.connections, excluding: editor.draft.profile.id),
                                   namePlaceholder: editor.suggestedName ?? "Connection name")
            Divider()
            Picker("Settings", selection: $editor.tab) {
                ForEach(RedisConnectionEditorState.Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            ScrollView {
                Group {
                    switch editor.tab {
                    case .server: RedisServerTab(editor: editor, showURI: { showsURISheet = true })
                    case .authentication: RedisAuthenticationTab(editor: editor)
                    case .tls: RedisTLSTab(editor: editor)
                    case .ssh:
                        SSHTunnelForm(transport: $editor.draft.profile.transport, settings: $editor.draft.profile.ssh, password: $editor.draft.sshPassword,
                                      privateKey: $editor.draft.sshPrivateKey, passphrase: $editor.draft.sshPrivateKeyPassphrase)
                    case .proxy:
                        ProxyForm(settings: $editor.draft.profile.proxy, password: $editor.draft.proxyPassword,
                                  throughSSH: editor.draft.profile.transport == .ssh)
                    case .advanced: RedisAdvancedTab(editor: editor)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            // The Server tab's settings scroll rather than making the sheet taller than its window, or than a small display.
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
        .sheet(isPresented: $editor.showsTest) { RedisTestConnectionView(editor: editor) }
        .sheet(isPresented: $showsURISheet) {
            ConnectionStringSheet(placeholder: "redis://",
                                  explanation: "Paste a redis:// or rediss:// connection string to fill in the settings, or copy the one these settings make. The password is never shown here.",
                                  current: { editor.draft.connectionString },
                                  use: { try editor.draft.apply(connectionString: $0) },
                                  close: { showsURISheet = false })
        }
    }
}

// MARK: - Test Connection

/// Test Connection's sheet for a Redis connection: Connected says the server's version, how it's deployed and whether
/// TLS is on. When the server turns out to be a sentinel, it offers to make the connection a Sentinel one, with the
/// groups the sentinel watches to choose from.
struct RedisTestConnectionView: View {
    @Bindable var editor: RedisConnectionEditorState

    var body: some View {
        let groups = editor.isTesting ? [] : editor.foundSentinelGroups
        ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                            steps: editor.testSteps, connected: editor.testResult.map(Self.summary),
                            failure: editor.testFailure, stop: { editor.stopTest() }, done: { editor.showsTest = false },
                            accessory: groups.isEmpty ? nil : AnyView(RedisSentinelOffer(editor: editor, groups: groups)),
                            saysFailureOnce: true, advice: editor.testAdvice)
    }

    /// "Redis 8.2.1, TLS 1.3", "Redis 7.2.4 cluster of 6 nodes, without TLS", "Redis 7.2.4 sentinel watching 2 groups…".
    static func summary(_ result: RedisTestResult) -> String {
        let version = "Redis \(result.server.version)"
        let tls = result.tlsVersion ?? "without TLS"
        if !result.sentinelGroups.isEmpty {
            let count = result.sentinelGroups.count
            return "\(version) sentinel watching \(count == 1 ? "1 group" : "\(count) groups"), \(tls)"
        }
        switch result.topology {
        case .standalone:
            return "\(version), \(tls)"
        case .cluster(let nodes):
            return "\(version) cluster of \(nodes.count == 1 ? "1 node" : "\(nodes.count) nodes"), \(tls)"
        case .sentinel(let group, let primary, _, _):
            return "\(version), the primary of \(group) at \(primary.address) through sentinels, \(tls)"
        }
    }
}

/// Under Test Connection's steps when the server is a sentinel: what that means, the groups it watches, and Use
/// Sentinel.
private struct RedisSentinelOffer: View {
    @Bindable var editor: RedisConnectionEditorState
    let groups: [RedisSentinelGroup]
    @State private var chosen: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("This server is a Redis Sentinel", systemImage: "info.circle.fill")
                .font(.db(12.5, .semibold))
                .foregroundStyle(Theme.accentText)
            Text("A sentinel holds no keys: it watches the primary of each group below and tells PuggleDB which server that is, even after a failover. Make this a Sentinel connection, and choose the group to connect to.")
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            RedisSentinelGroupList(groups: groups, chosen: chosen ?? groups.first?.name ?? "") { chosen = $0 }
            HStack {
                Spacer()
                Button("Use Sentinel") { editor.switchToSentinel(group: chosen ?? groups.first?.name) }
                    .help("Make this a Sentinel connection to the chosen group")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45)))
    }
}

/// The groups sentinels watch, one row each: its name, its primary, its replicas and sentinels, and whether the
/// sentinels think its primary is down. Clicking a row chooses the group.
struct RedisSentinelGroupList: View {
    let groups: [RedisSentinelGroup]
    /// The chosen group's name.
    let chosen: String
    let choose: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                if index > 0 { Divider() }
                Button {
                    choose(group.name)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: group.name == chosen ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(group.name == chosen ? Theme.accent : Theme.textTertiary)
                        Text(group.name).font(.code(12, .semibold)).foregroundStyle(Theme.textPrimary)
                        Text(Self.details(group)).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        Spacer(minLength: 4)
                        if Self.isDown(group) {
                            Text("Down").font(.db(10.5, .semibold)).foregroundStyle(Theme.danger)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Capsule().fill(Theme.danger.opacity(0.12)))
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(group.name), \(Self.details(group))\(Self.isDown(group) ? ", down" : "")")
                .accessibilityAddTraits(group.name == chosen ? .isSelected : [])
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
    }

    /// "primary 10.0.0.5:6379 · 2 replicas · 3 sentinels".
    static func details(_ group: RedisSentinelGroup) -> String {
        let replicas = group.replicaCount == 1 ? "1 replica" : "\(group.replicaCount) replicas"
        let sentinels = group.sentinelCount == 1 ? "1 sentinel" : "\(group.sentinelCount) sentinels"
        return "primary \(group.primary.address) · \(replicas) · \(sentinels)"
    }

    /// Whether the sentinels think the group's primary is down (Sentinel's s_down and o_down flags).
    static func isDown(_ group: RedisSentinelGroup) -> Bool {
        group.flags.contains { $0 == "s_down" || $0 == "o_down" || $0 == "disconnected" }
    }
}
