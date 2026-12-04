import AppKit
import Network
import PuggleDBKit
import SwiftUI

/// How a SQL Server connection signs in, as the editor's Sign In menu chooses it: one for each `SQLServerAuthentication`
/// case, without the case's settings, which the draft keeps in fields of their own so that switching back keeps what was
/// typed.
enum SQLServerSignInMethod: String, CaseIterable, Identifiable {
    case sqlLogin, windows, kerberos, entraInteractive, entraDeviceCode, entraServicePrincipal, entraAccessToken

    var id: Self { self }

    init(_ authentication: SQLServerAuthentication) {
        switch authentication {
        case .sqlLogin: self = .sqlLogin
        case .windows: self = .windows
        case .kerberos: self = .kerberos
        case .entraInteractive: self = .entraInteractive
        case .entraDeviceCode: self = .entraDeviceCode
        case .entraServicePrincipal: self = .entraServicePrincipal
        case .entraAccessToken: self = .entraAccessToken
        }
    }

    /// What the menu calls it, as the Kit names the sign-in: "SQL Server Login", "Microsoft Entra ID (Browser)".
    var title: String {
        switch self {
        case .sqlLogin: SQLServerAuthentication.sqlLogin(user: "").displayName
        case .windows: SQLServerAuthentication.windows(user: "", domain: "").displayName
        case .kerberos: SQLServerAuthentication.kerberos(principal: nil).displayName
        case .entraInteractive: SQLServerAuthentication.entraInteractive(loginHint: nil).displayName
        case .entraDeviceCode: SQLServerAuthentication.entraDeviceCode.displayName
        case .entraServicePrincipal: SQLServerAuthentication.entraServicePrincipal(clientID: "", tenantID: "").displayName
        case .entraAccessToken: SQLServerAuthentication.entraAccessToken.displayName
        }
    }

    /// Whether it signs in with the password secret: a SQL Server login's, or a Windows account's.
    var usesPassword: Bool { self == .sqlLogin || self == .windows }

    /// Whether it needs PuggleDB's own application (client) ID: the browser and device code sign-ins do, a service
    /// principal or a pasted token doesn't.
    var needsAppClientID: Bool { self == .entraInteractive || self == .entraDeviceCode }

    /// Whether it's one of Windows' sign-ins, which Azure SQL Database doesn't take.
    var isWindows: Bool { self == .windows || self == .kerberos }
}

/// A SQL Server or Azure SQL Database connection being made or edited: its settings, plus what the form shows
/// separately (the port, the instance and each sign-in's settings as typed, the other connection string keywords, the
/// tags, and the secrets).
struct SQLServerConnectionDraft: Equatable {
    var profile: SQLServerProfile
    var folderID: UUID?
    var tags: [ConnectionTag] = []
    /// The port as typed; empty means 1433 (or, for a named instance, the one the SQL Server Browser gives).
    var port: String
    /// The named instance as typed (SQLEXPRESS); empty for the server's default instance.
    var instance: String
    /// How the connection signs in; each way's settings are the fields below.
    var signIn: SQLServerSignInMethod
    /// The SQL Server login's name, for a connection that signs in with one.
    var user = ""
    /// The Windows account's user name (`alice`, `CORP\alice` or `alice@corp.example.com`) and its domain, for NTLM.
    var windowsUser = ""
    var windowsDomain = ""
    /// The Kerberos principal whose ticket signs in; empty for the Mac's default ticket.
    var kerberosPrincipal = ""
    /// The Microsoft Entra ID account the browser sign-in starts with; empty to choose it there.
    var loginHint = ""
    /// A service principal's application (client) ID and its directory (tenant) ID.
    var clientID = ""
    var tenantID = ""
    /// The password of the SQL Server login or the Windows account (a keychain item).
    var password = ""
    /// The service principal's client secret (a keychain item).
    var clientSecret = ""
    /// A pasted Microsoft Entra ID access token: kept only in memory while PuggleDB is open (`SQLServerAccessTokens`).
    var accessToken = ""
    var sshPassword = ""
    var sshPrivateKey: Data?
    var sshPrivateKeyPassphrase = ""
    var proxyPassword = ""
    /// The kinds of secret the keychain may hold that the form hasn't shown: every one until they're read (or when they
    /// can't be), then those typed over meanwhile. Saving leaves them there unless they're typed.
    var unseenSecrets: Set<SecretKind> = []
    /// The service principal name Windows and Kerberos sign-ins ask for, when it isn't the one PuggleDB makes
    /// (`MSSQLSvc/host:port`): the `ServerSPN` keyword. Empty for PuggleDB's own.
    var serverSPN = ""
    /// The connection string keywords PuggleDB has no setting for, as rows.
    var parameters: [ParameterRow]

    /// A new connection of a kind (SQL Server, or Azure SQL Database), to a server on this Mac.
    init(kind: DatabaseKind = .sqlServer) {
        var profile = SQLServerProfile(id: SQLServerProfile.ID(UUID()), color: .default, kind: kind == .azureSQL ? .azureSQL : .sqlServer)
        if kind == .azureSQL { profile.host = "" }
        self.init(profile: profile, folderID: nil)
    }

    /// A saved connection, with the access token pasted for it earlier in this run of PuggleDB, if any.
    init(saved: SavedConnection) {
        self.init(profile: saved.sqlServer ?? SQLServerProfile(id: saved.id, name: saved.name), folderID: saved.folderID)
        tags = saved.tags
        accessToken = SQLServerAccessTokens.token(for: saved.id) ?? ""
    }

    private init(profile: SQLServerProfile, folderID: UUID?) {
        self.profile = profile
        self.folderID = folderID
        port = profile.port.map(String.init) ?? ""
        instance = profile.instanceName ?? ""
        signIn = SQLServerSignInMethod(profile.authentication)
        let keywords = Self.splitSPN(profile.extraParameters)
        serverSPN = keywords.spn
        parameters = Self.parameterRows(keywords.rest)
        adopt(profile.authentication)
    }

    /// A new connection from a connection string (`Server=…;Database=…`, a `Driver=` one, `jdbc:sqlserver://…`,
    /// `sqlserver://…`, `mssql://…`), with the string's password (a service principal's client secret). Throws why the
    /// string can't be read.
    init(parsing text: String, library: LibraryModel) throws {
        let parsed = try SQLServerConnectionString.parse(text)
        var profile = parsed.profile
        profile.id = SQLServerProfile.ID(UUID())
        profile.color = .default
        profile.name = library.library.unusedName(parsed.profile.suggestedName)
        self.init(profile: profile, folderID: nil)
        if let secret = parsed.password { adoptPassword(secret) }
    }

    /// Fills in each sign-in's fields from the settings, and chooses the sign-in.
    private mutating func adopt(_ authentication: SQLServerAuthentication) {
        signIn = SQLServerSignInMethod(authentication)
        switch authentication {
        case .sqlLogin(let user): self.user = user
        case .windows(let user, let domain):
            windowsUser = user
            windowsDomain = domain
        case .kerberos(let principal): kerberosPrincipal = principal ?? ""
        case .entraInteractive(let hint): loginHint = hint ?? ""
        case .entraServicePrincipal(let clientID, let tenantID):
            self.clientID = clientID
            self.tenantID = tenantID
        case .entraDeviceCode, .entraAccessToken: break
        }
    }

    /// A connection string's password: a service principal's client secret, else the password.
    private mutating func adoptPassword(_ secret: String) {
        if signIn == .entraServicePrincipal { clientSecret = secret } else { password = secret }
    }

    // MARK: Connection strings

    /// Whether text looks like a SQL Server connection string, so a link or a paste goes to this editor: a
    /// `sqlserver://`, `mssql://` or `jdbc:sqlserver://` one, or settings naming a server (`Server=`, `Data Source=`…)
    /// or a driver, as the Kit reads them (`SQLServerConnectionString.looksLikeConnectionString`). A string for another
    /// database's driver isn't one, and nor are settings with a `Host` (PostgreSQL's).
    static func looksLikeConnectionString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SQLServerConnectionString.looksLikeConnectionString(trimmed) else { return false }
        return !namesOtherDriver(trimmed)
    }

    /// Whether a `Driver=` setting names the driver of another kind of database PuggleDB knows.
    private static func namesOtherDriver(_ text: String) -> Bool {
        let lowered = text.lowercased()
        guard let range = lowered.range(of: "driver=") else { return false }
        let value = lowered[range.upperBound...].prefix { $0 != ";" }
        return ["postgres", "mysql", "sqlite", "mongo", "redis"].contains { value.contains($0) }
    }

    /// Fills the form from a connection string (Connection String…, or one pasted in the Server field): the server,
    /// the database, the sign-in and its account, encryption, and the string's other settings and keywords. The name,
    /// color, folder, tags, SSH and proxy, the certificates, and PuggleDB's own settings (the environment, read-only,
    /// what the explorer shows) stay. So does the sign-in when the string names none, and the password unless the
    /// string has one. A string for an Azure SQL Database server makes the connection an Azure SQL Database one.
    mutating func apply(connectionString text: String) throws {
        let parsed = try SQLServerConnectionString.parse(text)
        let read = parsed.profile
        profile.host = read.host
        profile.database = read.database
        profile.encryption = read.encryption
        profile.trustServerCertificate = read.trustServerCertificate
        profile.hostNameInCertificate = read.hostNameInCertificate
        profile.applicationName = read.applicationName
        profile.applicationIntent = read.applicationIntent
        profile.multiSubnetFailover = read.multiSubnetFailover
        profile.failoverPartner = read.failoverPartner
        profile.connectTimeoutSeconds = read.connectTimeoutSeconds
        profile.commandTimeoutSeconds = read.commandTimeoutSeconds
        profile.packetSize = read.packetSize
        if read.kind == .azureSQL { profile.kind = .azureSQL }
        port = read.port.map(String.init) ?? ""
        instance = read.instanceName ?? ""
        let keywords = Self.splitSPN(read.extraParameters)
        serverSPN = keywords.spn
        parameters = Self.parameterRows(keywords.rest)
        // A string with no account and no sign-in of its own says nothing about signing in.
        if read.authentication != .sqlLogin(user: "") || parsed.password != nil { adopt(read.authentication) }
        if let secret = parsed.password { adoptPassword(secret) }
    }

    /// What's typed in the Server field: a connection string pasted there (several characters at once) fills in the
    /// form instead, as Connection String… does.
    mutating func typeHost(_ text: String) {
        if text.count > profile.host.count + 1, Self.looksLikeConnectionString(text), (try? apply(connectionString: text)) != nil { return }
        profile.host = text
    }

    /// The connection string the settings make, without the password.
    var connectionString: String { SQLServerConnectionString.format(makeProfile()) }

    // MARK: The server

    /// The server as typed, in its parts: `tcp:` dropped, brackets around an IPv6 address dropped, and a `,port` or
    /// `\instance` typed after the host taken as the port or instance when that field is empty. The port is as typed,
    /// for checking.
    func serverParts() -> (host: String, port: String, instance: String) {
        var host = profile.host.trimmingCharacters(in: .whitespaces)
        if host.lowercased().hasPrefix("tcp:") { host = String(host.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
        var port = port.trimmingCharacters(in: .whitespaces)
        var instance = instance.trimmingCharacters(in: .whitespaces)
        // By scalars, so a mark typed after the comma or backslash doesn't hide it.
        if port.isEmpty, let comma = host.unicodeScalars.lastIndex(of: ",") {
            port = String(host.unicodeScalars[host.unicodeScalars.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
            host = String(host.unicodeScalars[..<comma]).trimmingCharacters(in: .whitespaces)
        }
        if instance.isEmpty, let backslash = host.unicodeScalars.firstIndex(of: "\\") {
            instance = String(host.unicodeScalars[host.unicodeScalars.index(after: backslash)...]).trimmingCharacters(in: .whitespaces)
            host = String(host.unicodeScalars[..<backslash]).trimmingCharacters(in: .whitespaces)
        }
        if host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 { host = String(host.dropFirst().dropLast()) }
        return (host, port, profile.kind == .azureSQL ? "" : instance)
    }

    /// Puts a `,port` or `\instance` typed in the Server field into its own field (when the Server field is done with).
    mutating func tidyServer() {
        let parts = serverParts()
        profile.host = parts.host
        port = parts.port
        instance = parts.instance
    }

    /// Whether the server's name is one of Azure SQL Database's (`….database.windows.net`).
    var hasAzureHost: Bool {
        let host = serverParts().host.lowercased()
        return [".database.windows.net", ".database.usgovcloudapi.net", ".database.chinacloudapi.cn"].contains { host.hasSuffix($0) }
    }

    // MARK: Saving

    /// The sign-in as the settings keep it, from the chosen way's fields. `CORP\alice` typed as a Windows user name, with
    /// the domain empty, is the domain CORP and the user alice.
    var authentication: SQLServerAuthentication {
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces) }
        switch signIn {
        case .sqlLogin:
            return .sqlLogin(user: trimmed(user))
        case .windows:
            var user = trimmed(windowsUser)
            var domain = trimmed(windowsDomain)
            if domain.isEmpty, let backslash = user.unicodeScalars.firstIndex(of: "\\") {
                domain = String(user.unicodeScalars[..<backslash])
                user = String(user.unicodeScalars[user.unicodeScalars.index(after: backslash)...])
            }
            return .windows(user: user, domain: domain)
        case .kerberos:
            let principal = trimmed(kerberosPrincipal)
            return .kerberos(principal: principal.isEmpty ? nil : principal)
        case .entraInteractive:
            let hint = trimmed(loginHint)
            return .entraInteractive(loginHint: hint.isEmpty ? nil : hint)
        case .entraDeviceCode:
            return .entraDeviceCode
        case .entraServicePrincipal:
            return .entraServicePrincipal(clientID: trimmed(clientID), tenantID: trimmed(tenantID))
        case .entraAccessToken:
            return .entraAccessToken
        }
    }

    /// The settings to save: the server, port and instance as typed, the sign-in from its fields, and the other
    /// keywords from their rows. Empty optional fields are nil, an empty application name is PuggleDB's, Strict
    /// encryption always checks the certificate, and Azure SQL Database has no named instances.
    func makeProfile() -> SQLServerProfile {
        var made = profile
        made.name = profile.name.trimmingCharacters(in: .whitespaces)
        let server = serverParts()
        made.host = server.host
        made.port = Int(server.port)
        made.instanceName = server.instance.isEmpty ? nil : server.instance
        made.database = profile.database.trimmingCharacters(in: .whitespaces)
        made.authentication = authentication
        made.hostNameInCertificate = Self.trimmedOrNil(profile.hostNameInCertificate)
        made.failoverPartner = Self.trimmedOrNil(profile.failoverPartner)
        let application = profile.applicationName.trimmingCharacters(in: .whitespaces)
        made.applicationName = application.isEmpty ? "PuggleDB" : application
        if made.encryption == .strict { made.trustServerCertificate = false }
        var keywords = Dictionary(namedParameters.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        let spn = serverSPN.trimmingCharacters(in: .whitespaces)
        if !spn.isEmpty { keywords["ServerSPN"] = spn }
        made.extraParameters = keywords
        return made
    }

    /// Whether it signs in with a SQL Server login.
    var signsInWithLogin: Bool { signIn == .sqlLogin }

    /// The secrets the settings use, for the keychain: those a setting no longer uses are left out (and so removed). A
    /// pasted access token is never one of them.
    var secrets: ConnectionSecrets {
        let ssh = profile.transport == .ssh ? profile.ssh : nil
        return ConnectionSecrets(
            password: signIn.usesPassword && !password.isEmpty ? password : nil,
            sshPassword: ssh?.authMethod == .password && !sshPassword.isEmpty ? sshPassword : nil,
            sshPrivateKey: ssh?.authMethod == .privateKey ? sshPrivateKey : nil,
            sshPrivateKeyPassphrase: ssh?.authMethod == .privateKey && sshPrivateKey != nil && !sshPrivateKeyPassphrase.isEmpty ? sshPrivateKeyPassphrase : nil,
            proxyPassword: profile.proxy != nil && !proxyPassword.isEmpty ? proxyPassword : nil,
            clientSecret: signIn == .entraServicePrincipal && !clientSecret.isEmpty ? clientSecret : nil
        )
    }

    /// The other keywords that have a name, trimmed, in the editor's order.
    var namedParameters: [(key: String, value: String)] {
        parameters.compactMap { row in
            let key = row.key.trimmingCharacters(in: .whitespaces)
            return key.isEmpty ? nil : (key, row.value.trimmingCharacters(in: .whitespaces))
        }
    }

    /// The `ServerSPN` (or `Server SPN`) keyword's value, which has a field of its own, and the other keywords.
    static func splitSPN(_ parameters: [String: String]) -> (spn: String, rest: [String: String]) {
        var rest = parameters
        var spn = ""
        for key in parameters.keys where key.replacingOccurrences(of: " ", with: "").lowercased() == "serverspn" {
            spn = parameters[key] ?? ""
            rest[key] = nil
        }
        return (spn, rest)
    }

    /// The keywords as rows, in name order.
    private static func parameterRows(_ parameters: [String: String]) -> [ParameterRow] {
        parameters.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { ParameterRow(key: $0.key, value: $0.value) }
    }

    private static func trimmedOrNil(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespaces) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - The editor's state

/// The SQL Server connection editor: the server (SQL Server or Azure SQL Database, a port or a named instance, the
/// database), every way of signing in, encryption and certificates, SSH, a proxy and the advanced settings, with
/// Test Connection, the connection string, Save and Save & Connect.
@MainActor
@Observable
final class SQLServerConnectionEditorState {
    enum Tab: String, CaseIterable, Identifiable {
        case server = "Server", authentication = "Authentication", encryption = "Encryption", ssh = "SSH", proxy = "Proxy", advanced = "Advanced"
        var id: Self { self }
    }

    let app: AppModel
    var draft: SQLServerConnectionDraft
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
    var testResult: RelationalTestResult?
    var testFailure: String?
    var isTesting = false
    var showsTest = false
    /// The connection string sheet (Connection String…).
    var showsConnectionString = false
    /// What SQL Server said when Test Connection found the login's password expired (or to be changed before its first
    /// use): Change Password… is offered.
    var passwordChange: SQLServerPasswordChangeRequired?
    /// The connector tests go through: the app's, unless another is given (a self-test's).
    @ObservationIgnored let connector: (any RelationalConnecting)?
    /// PuggleDB's application (client) ID, which the browser and device code sign-ins need; nil in a copy without one.
    @ObservationIgnored let entraClientID: String?
    @ObservationIgnored private var testTask: Task<Void, Never>?
    @ObservationIgnored private var secretsTask: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false
    /// Counts tests, so that a test that was stopped doesn't change what a newer one shows.
    @ObservationIgnored private var testGeneration = 0
    /// The settings as they were opened (with the saved secrets once they're read), to tell whether anything changed.
    private var openedDraft: SQLServerConnectionDraft

    init(app: AppModel, draft: SQLServerConnectionDraft, isNew: Bool, connector: (any RelationalConnecting)? = nil,
         entraClientID: String? = SQLServerEntraSignIn.clientID()) {
        var draft = draft
        if !isNew { draft.unseenSecrets = Set(SecretKind.allCases) }
        self.app = app
        self.draft = draft
        self.isNew = isNew
        self.connector = connector ?? app.relationalConnector(for: .sqlServer)
        self.entraClientID = entraClientID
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
        func fill<Value: Equatable>(_ kind: SecretKind, _ field: WritableKeyPath<SQLServerConnectionDraft, Value>, _ saved: Value) {
            if draft[keyPath: field] == openedDraft[keyPath: field] { draft[keyPath: field] = saved } else { typedOver.insert(kind) }
            openedDraft[keyPath: field] = saved
        }
        fill(.password, \.password, secrets.password ?? "")
        fill(.clientSecret, \.clientSecret, secrets.clientSecret ?? "")
        fill(.sshPassword, \.sshPassword, secrets.sshPassword ?? "")
        fill(.sshPrivateKey, \.sshPrivateKey, secrets.sshPrivateKey)
        fill(.sshPrivateKeyPassphrase, \.sshPrivateKeyPassphrase, secrets.sshPrivateKeyPassphrase ?? "")
        fill(.proxyPassword, \.proxyPassword, secrets.proxyPassword ?? "")
        // A key's passphrase goes with it.
        if typedOver.contains(.sshPrivateKey) { typedOver.insert(.sshPrivateKeyPassphrase) }
        draft.unseenSecrets = typedOver
        openedDraft.unseenSecrets = typedOver
    }

    var canSave: Bool { !isSaving }

    /// The name a connection saved without one gets: its server's, with the database, that no other connection has; nil
    /// while it has no host.
    var suggestedName: String? {
        let profile = draft.makeProfile()
        return profile.host.isEmpty ? nil : app.library.library.unusedName(profile.suggestedName)
    }

    /// Checks the settings, saves them (with the tags, and the secrets they use), and returns the saved connection. A
    /// pasted access token is kept in memory for this run of PuggleDB, never saved. To connect next, the settings must
    /// have all a sign-in needs (the client secret, the access token). The saved secrets are read first, so that one that
    /// isn't in the form yet is never taken for one removed; when they couldn't be, only those typed are saved.
    func save(connecting: Bool = false) async -> SavedConnection? {
        isSaving = true
        defer { isSaving = false }
        await secretsTask?.value
        // Cancel was pressed while the keychain kept it waiting.
        guard !isClosed, check(connecting: connecting) else { return nil }
        if draft.profile.name.trimmingCharacters(in: .whitespaces).isEmpty, let name = suggestedName { draft.profile.name = name }
        var saved = SavedConnection(sqlServer: draft.makeProfile(), folderID: draft.folderID)
        saved.tags = draft.tags
        do {
            try await app.library.save(saved, secrets: draft.secrets, keeping: draft.unseenSecrets)
            SQLServerAccessTokens.set(draft.signIn == .entraAccessToken ? draft.accessToken : nil, for: saved.id)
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
    /// Save & Connect) also needs what a sign-in can't do without: a client secret, an access token that hasn't
    /// expired, PuggleDB's application ID for the browser and device code sign-ins.
    func validation(connecting: Bool) -> (message: String, tab: Tab)? {
        let draft = draft
        let isAzure = draft.profile.kind == .azureSQL
        let server = draft.serverParts()
        if server.host.isEmpty {
            return (isAzure ? "Type the server’s name, such as pugshop.database.windows.net." : "Type the server’s host name or address.", .server)
        }
        if server.host.contains(where: \.isWhitespace) {
            return ("“\(server.host)” isn’t a host name: host names can’t hold spaces.", .server)
        }
        if server.host.contains(where: { "/@;=?".contains($0) }) {
            return ("“\(server.host)” isn’t a host name. To fill in the settings from a connection string, paste it in the Server field or use Connection String….", .server)
        }
        if !server.port.isEmpty, Int(server.port).map({ (1...65_535).contains($0) }) != true {
            return ("The port is a number from 1 to 65,535. Leave it empty for 1433.", .server)
        }
        if server.instance.contains(where: { $0.isWhitespace || $0 == "\\" }) {
            return ("An instance’s name has no spaces or backslashes: type just its name, such as SQLEXPRESS.", .server)
        }
        if !server.instance.isEmpty, server.port.isEmpty, draft.profile.transport == .ssh || draft.profile.proxy != nil {
            return ("A named instance is found through the SQL Server Browser, which PuggleDB can’t reach through an SSH tunnel or a proxy. Type the instance’s port.", .server)
        }
        if let problem = signInProblem(connecting: connecting, isAzure: isAzure) { return (problem, .authentication) }
        if let name = draft.profile.hostNameInCertificate, name.trimmingCharacters(in: .whitespaces).contains(where: \.isWhitespace) {
            return ("The host name in the certificate is a host name, so it can’t hold spaces.", .encryption)
        }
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
        if let problem = advancedProblem(isAzure: isAzure) { return (problem, .advanced) }
        return nil
    }

    /// What's wrong with the sign-in's settings, or nil.
    private func signInProblem(connecting: Bool, isAzure: Bool) -> String? {
        func isEmpty(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespaces).isEmpty }
        switch draft.signIn {
        case .sqlLogin:
            if isEmpty(draft.user) { return "Type the SQL Server login’s name." }
        case .windows, .kerberos:
            if isAzure {
                return "Azure SQL Database doesn’t take Windows or Kerberos sign-ins. Sign in with a SQL Server login or Microsoft Entra ID."
            }
            if draft.signIn == .windows, case .windows(let user, _) = draft.authentication, user.isEmpty {
                return "Type the Windows account’s user name."
            }
        case .entraInteractive, .entraDeviceCode:
            if connecting, entraClientID == nil {
                return "Signing in with Microsoft Entra ID in the browser or with a code isn’t set up in this copy of PuggleDB. Sign in with a service principal, an access token or a SQL Server login instead."
            }
        case .entraServicePrincipal:
            if case .entraServicePrincipal(let clientID, let tenantID) = draft.authentication {
                if clientID.isEmpty { return "Type the service principal’s application (client) ID." }
                if UUID(uuidString: clientID) == nil {
                    return "The application (client) ID is a GUID, as the app registration’s overview shows it: 8-4-4-4-12 hexadecimal digits."
                }
                if tenantID.isEmpty { return "Type the directory (tenant) ID, or the directory’s domain, such as pugshop.onmicrosoft.com." }
                if tenantID.contains(where: { $0.isWhitespace || "/\\@".contains($0) }) {
                    return "The directory (tenant) ID is a GUID or a domain, such as pugshop.onmicrosoft.com."
                }
            }
            if connecting, draft.clientSecret.isEmpty { return "Type the service principal’s client secret." }
        case .entraAccessToken:
            guard connecting else { break }
            let token = draft.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty { return "Paste an access token for Azure SQL Database." }
            guard let summary = SQLServerAccessTokenSummary(token: token) else {
                return "That isn’t an access token: a Microsoft Entra ID access token is three parts separated by dots, starting with eyJ."
            }
            if let expires = summary.expires, expires <= Date() {
                return "The access token expired \(SQLServerAccessTokenSummary.describe(expires)). Paste a new one."
            }
        }
        return nil
    }

    /// What's wrong with the Advanced tab's settings, or nil.
    private func advancedProblem(isAzure: Bool) -> String? {
        let profile = draft.profile
        if let size = profile.packetSize, !(512...32_767).contains(size) {
            return "The packet size is from 512 to 32,767 bytes. Leave it empty for 8,000."
        }
        if let seconds = profile.connectTimeoutSeconds, seconds > 65_535 {
            return "The connect timeout is at most 65,535 seconds. Type 0 to wait as long as it takes."
        }
        if let seconds = profile.commandTimeoutSeconds, seconds > 2_147_483 {
            return "The command timeout is at most 2,147,483 seconds. Type 0, or leave it empty, for no limit."
        }
        let partner = profile.failoverPartner?.trimmingCharacters(in: .whitespaces) ?? ""
        if !partner.isEmpty {
            if isAzure { return "Azure SQL Database fails over by itself: leave the failover partner empty." }
            if profile.multiSubnetFailover {
                return "A failover partner doesn’t work with multi-subnet failover: they’re two ways of reaching a server that fails over. Choose one."
            }
            if profile.applicationIntent == .readOnly { return "A failover partner doesn’t work with a read-only intent. Choose one." }
            if profile.database.trimmingCharacters(in: .whitespaces).isEmpty {
                return "A failover partner needs the database on the Server tab: mirroring works one database at a time."
            }
        }
        return parameterProblem()
    }

    /// Keywords PuggleDB has a setting of its own for, by the tab it's on (lower case, single spaces).
    static let keywordsWithSettings: [String: Tab] = [
        "data source": .server, "server": .server, "address": .server, "addr": .server, "network address": .server, "servername": .server,
        "initial catalog": .server, "database": .server, "databasename": .server, "port": .server, "portnumber": .server,
        "instance": .server, "instancename": .server,
        "user id": .authentication, "uid": .authentication, "user": .authentication, "username": .authentication, "userid": .authentication,
        "authentication": .authentication, "integrated security": .authentication, "trusted_connection": .authentication,
        "integratedsecurity": .authentication, "authenticationscheme": .authentication, "domain": .authentication, "tenant id": .authentication,
        "tenantid": .authentication, "server spn": .authentication, "serverspn": .authentication,
        "encrypt": .encryption, "trust server certificate": .encryption, "trustservercertificate": .encryption,
        "host name in certificate": .encryption, "hostnameincertificate": .encryption,
        "application name": .advanced, "app": .advanced, "applicationname": .advanced, "application intent": .advanced,
        "applicationintent": .advanced, "multi subnet failover": .advanced, "multisubnetfailover": .advanced, "failover partner": .advanced,
        "failoverpartner": .advanced, "failover_partner": .advanced, "connect timeout": .advanced, "connection timeout": .advanced,
        "connecttimeout": .advanced, "timeout": .advanced, "logintimeout": .advanced, "command timeout": .advanced, "commandtimeout": .advanced,
        "packet size": .advanced, "packetsize": .advanced,
    ]

    /// The keywords naming the server's certificate file, which a pasted string may hold until the file is chosen.
    static let certificateFileKeywords: Set<String> = ["server certificate", "servercertificate"]

    /// A keyword as `keywordsWithSettings` writes it.
    static func normalizedKeyword(_ key: String) -> String {
        key.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }

    /// What's wrong with the other keywords, or nil.
    private func parameterProblem() -> String? {
        var seen: Set<String> = []
        for row in draft.parameters {
            let key = row.key.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                if !row.value.trimmingCharacters(in: .whitespaces).isEmpty { return "Name each of the other keywords." }
                continue
            }
            guard !key.contains(where: { $0 == ";" || $0 == "=" }) else {
                return "“\(key)” isn’t a keyword: a keyword can’t hold “;” or “=”."
            }
            let normalized = Self.normalizedKeyword(key)
            guard seen.insert(normalized).inserted else { return "\(key) is listed twice in the other keywords." }
            if normalized == "password" || normalized == "pwd" {
                return "Type the password on the Authentication tab: other keywords aren’t kept in your keychain."
            }
            if let tab = Self.keywordsWithSettings[normalized] {
                return "\(key) has a setting of its own, on the \(tab.rawValue) tab: set it there instead."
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
        guard check(connecting: true) else { return }
        testSteps = []
        testResult = nil
        testFailure = nil
        passwordChange = nil
        isTesting = true
        showsTest = true
        guard let connector else {
            testFailure = "This version of PuggleDB can’t connect to SQL Server."
            isTesting = false
            return
        }
        let saved = SavedConnection(sqlServer: draft.makeProfile(), folderID: draft.folderID)
        let secrets = draft.secrets
        if draft.signIn == .entraAccessToken { SQLServerAccessTokens.set(draft.accessToken, for: saved.id) }
        testGeneration += 1
        let generation = testGeneration
        let progress: @Sendable (ConnectionTestStep) -> Void = { [weak self] step in
            Task { @MainActor in
                guard let self, generation == self.testGeneration else { return }
                self.record(step)
            }
        }
        SQLServerSignInScreens.testsRunning += 1
        testTask = Task {
            defer { SQLServerSignInScreens.testsRunning -= 1 }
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
                testFailure = error is CancellationError ? "Stopped." : SQLServerEntraErrorText.message(error)
                passwordChange = error as? SQLServerPasswordChangeRequired
            }
            isTesting = false
        }
    }

    // MARK: Changing the password

    /// Asks for the login's new password, after Test Connection found it expired, then changes it.
    func askForNewPassword() {
        guard let required = passwordChange else { return }
        let name = draft.profile.name.trimmingCharacters(in: .whitespaces)
        Task {
            guard let newPassword = await SQLServerPasswordChange.ask(required, connectionName: name.isEmpty ? draft.profile.suggestedName : name) else { return }
            await changePassword(to: newPassword)
        }
    }

    /// Signs in once with the new password, which the server takes in place of the old one; then the form has it, and a
    /// saved connection's keychain item too, at once (the server's password has changed, whatever becomes of the form),
    /// when the form still signs in as the login it's saved with; an alert says when the keychain won't take it. Then it
    /// tests again. The server's refusal (its password policy) is said as Test Connection's failure.
    func changePassword(to newPassword: String) async {
        guard let changer = connector as? any SQLServerPasswordChanging else {
            testFailure = "PuggleDB can’t change this login’s password here."
            return
        }
        isTesting = true
        testFailure = nil
        let profile = draft.makeProfile()
        let secrets = draft.secrets
        do {
            let session = try await changer.connect(profile, secrets: secrets, changingPasswordTo: newPassword)
            await session.disconnect()
        } catch {
            isTesting = false
            testFailure = SQLServerEntraErrorText.message(error)
            return
        }
        draft.password = newPassword
        passwordChange = nil
        if !isNew, SQLServerPasswordChange.isSameAccount(app.library[profile.id]?.sqlServer, profile) {
            if let problem = await SQLServerPasswordChange.keep(newPassword, for: profile, in: app.library) {
                tell("The new password isn’t in your keychain", problem, over: DatabaseWindowController.frontmost?.presentingWindow)
            } else {
                openedDraft.password = newPassword
            }
        }
        isTesting = false
        test()
    }

    // MARK: Microsoft Entra ID

    /// Signs the connection out of Microsoft Entra ID: its pasted token and the sign-in PuggleDB keeps for it are
    /// forgotten, so it signs in afresh next time.
    func signOutOfEntra() {
        SQLServerAccessTokens.signOut(draft.profile.id)
        draft.accessToken = ""
        openedDraft.accessToken = ""
    }

    private func record(_ step: ConnectionTestStep) {
        // A step that doesn't apply (finding a named instance when the connection names none) isn't listed.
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
        let place = HostAddress(host: profile.host, port: profile.port ?? SQLServerProfile.defaultPort).displayString
        guard profile.transport != .ssh, profile.proxy == nil, testFailure == "Couldn’t reach \(place): connection refused." else { return nil }
        return profile.kind == .azureSQL ? "Nothing takes connections there. Check the server’s name, and that the port is 1433, the one Azure SQL Database listens on."
            : "Nothing takes connections there. Check that SQL Server is running and takes TCP/IP connections on that port (1433 unless it’s set to another), "
                + "and, on another machine, that no firewall is in the way."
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
    }

    /// SQL Server's own names for Test Connection's steps, where the shared ones don't fit: a named instance is found
    /// through the SQL Server Browser, not through DNS records.
    static func stepTitle(_ kind: ConnectionTestStep.Kind) -> String? {
        kind == .resolving ? "Finding the named instance" : nil
    }

    /// The databases Test Connection found, when the connection opens none of its own yet: one can be chosen.
    var databasesToOffer: [String] {
        guard !isTesting, draft.profile.database.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return testResult?.databases ?? []
    }

    // MARK: Bindings for the tabs

    /// The database field: empty for the login's default database.
    var database: Binding<String> {
        Binding(get: { self.draft.profile.database }, set: { self.draft.profile.database = $0 })
    }

    /// The Server field: a connection string pasted there fills in the form.
    var host: Binding<String> {
        Binding(get: { self.draft.profile.host }, set: { self.draft.typeHost($0) })
    }

    /// A text field's binding to an optional setting: an empty field is nil.
    func text(_ keyPath: WritableKeyPath<SQLServerProfile, String?>) -> Binding<String> {
        Binding(get: { self.draft.profile[keyPath: keyPath] ?? "" },
                set: { self.draft.profile[keyPath: keyPath] = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 })
    }

    /// A text field's binding to an optional number: only digits are kept, and an empty field is nil.
    func number(_ keyPath: WritableKeyPath<SQLServerProfile, Int?>) -> Binding<String> {
        Binding(get: { self.draft.profile[keyPath: keyPath].map(String.init) ?? "" },
                set: { self.draft.profile[keyPath: keyPath] = Int($0.filter(\.isNumber).prefix(10)) })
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
                                   tagSuggestions: ConnectionTagInput.suggestions(from: editor.app.library.connections, excluding: editor.draft.profile.id),
                                   namePlaceholder: editor.suggestedName ?? "Connection name")
            Divider()
            Picker("Settings", selection: $editor.tab) {
                ForEach(SQLServerConnectionEditorState.Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            ScrollView {
                Group {
                    switch editor.tab {
                    case .server: SQLServerServerTab(editor: editor)
                    case .authentication: SQLServerAuthenticationTab(editor: editor)
                    case .encryption: SQLServerEncryptionTab(editor: editor)
                    case .ssh:
                        SSHTunnelForm(transport: $editor.draft.profile.transport, settings: $editor.draft.profile.ssh, password: $editor.draft.sshPassword,
                                      privateKey: $editor.draft.sshPrivateKey, passphrase: $editor.draft.sshPrivateKeyPassphrase)
                    case .proxy:
                        ProxyForm(settings: $editor.draft.profile.proxy, password: $editor.draft.proxyPassword,
                                  throughSSH: editor.draft.profile.transport == .ssh)
                    case .advanced: SQLServerAdvancedTab(editor: editor)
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
                    if let saved = await editor.save(connecting: connect) {
                        editor.close()
                        finish(saved, connect)
                    }
                }
            }
        }
        .frame(width: 700)
        .sheet(isPresented: $editor.showsTest) { SQLServerTestConnectionView(editor: editor) }
        .sheet(isPresented: $editor.showsConnectionString) {
            ConnectionStringSheet(placeholder: "Server=tcp:db.example.com,1433;Database=shop;User ID=pug",
                                  explanation: "Paste a connection string to fill in the settings: Server=… settings, an ODBC string with Driver=…, a jdbc:sqlserver:// string, or a sqlserver:// or mssql:// URL. Or copy the one these settings make, which never holds a password or a secret.",
                                  current: { editor.draft.connectionString },
                                  use: { try editor.draft.apply(connectionString: $0) },
                                  close: { editor.showsConnectionString = false })
        }
    }

    /// "SQL Server 2022 (16.0.4135.4), Developer Edition (64-bit), TLS 1.2".
    static func summary(_ result: RelationalTestResult) -> String {
        result.serverDescription + ", " + (result.tlsVersion ?? "without TLS")
    }
}

// MARK: - Test Connection

/// Test Connection's sheet for a SQL Server connection: its steps (a named instance is found through the SQL Server
/// Browser), then the server's version and TLS, and when the connection names no database, the databases found, to
/// choose the one it opens.
struct SQLServerTestConnectionView: View {
    @Bindable var editor: SQLServerConnectionEditorState

    var body: some View {
        ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                            steps: editor.testSteps, connected: editor.testResult.map(SQLServerConnectionEditorView.summary),
                            failure: editor.testFailure, stop: { editor.stopTest() }, done: { editor.showsTest = false },
                            accessory: accessory, stepTitle: SQLServerConnectionEditorState.stepTitle,
                            saysFailureOnce: true, advice: editor.testAdvice)
    }

    /// Change Password… when the login's password has expired, else the databases to choose from.
    private var accessory: AnyView? {
        if !editor.isTesting, editor.passwordChange != nil { return AnyView(SQLServerPasswordChangeOffer(editor: editor)) }
        let databases = editor.databasesToOffer
        return databases.isEmpty ? nil : AnyView(SQLServerDatabaseOffer(editor: editor, databases: databases))
    }
}

/// Under Test Connection's steps when SQL Server says the login's password has expired or must be changed: Change
/// Password…, which asks for the new one and signs in with it.
private struct SQLServerPasswordChangeOffer: View {
    @Bindable var editor: SQLServerConnectionEditorState

    var body: some View {
        HStack(spacing: 8) {
            Label(editor.passwordChange?.hasExpired == false ? "The login’s password must be changed" : "The login’s password has expired",
                  systemImage: "key.fill")
                .font(.db(12.5, .semibold))
                .foregroundStyle(Theme.accentText)
            Spacer()
            Button("Change Password…") { editor.askForNewPassword() }
                .help("Choose a new password for the login, and sign in with it")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45)))
    }
}

/// Under Test Connection's steps when the connection names no database: the databases the login can see, and Open
/// This Database, which makes the chosen one the connection's own (Azure SQL Database connects to one at a time).
private struct SQLServerDatabaseOffer: View {
    @Bindable var editor: SQLServerConnectionEditorState
    let databases: [String]
    /// By the name's scalars: of two names that differ only in how an accent is written, each is a choice.
    @State private var chosen = ScalarName("")

    private var userDatabases: [String] {
        let system: Set<String> = ["master", "model", "msdb", "tempdb"]
        let own = databases.filter { !system.contains($0.lowercased()) }
        return own.isEmpty ? databases : own
    }

    var body: some View {
        let choices = userDatabases
        VStack(alignment: .leading, spacing: 8) {
            Text(editor.draft.profile.kind == .azureSQL
                 ? "Azure SQL Database connects to one database at a time. Choose the one this connection opens."
                 : "The connection opens the login’s default database. To open another one first, choose it.")
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Picker("Database", selection: Binding(get: { chosen.text.isEmpty ? (choices.first ?? "").scalarName : chosen }, set: { chosen = $0 })) {
                    ForEach(choices, id: \.scalarName) { name in Text(name).tag(name.scalarName) }
                }
                .labelsHidden()
                .fixedSize()
                Button("Open This Database") {
                    editor.draft.profile.database = chosen.text.isEmpty ? (choices.first ?? "") : chosen.text
                }
                .help("Make the chosen database the one the connection opens")
                Spacer()
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45)))
    }
}
