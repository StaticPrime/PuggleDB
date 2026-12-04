import AppKit
import CryptoKit
import Network
import PuggleDBKit
import Security
import SwiftUI
import UniformTypeIdentifiers

// The SQL Server connection editor's own tabs: Server, Authentication, Encryption and Advanced. SSH and Proxy are the
// shared forms (ConnectionEditorParts.swift).

// MARK: - Server

/// What the connection is to: SQL Server or Azure SQL Database, the server with its port or named instance, the
/// database it opens, what the explorer shows, and the connection string.
struct SQLServerServerTab: View {
    @Bindable var editor: SQLServerConnectionEditorState

    private var isAzure: Bool { editor.draft.profile.kind == .azureSQL }

    private var kind: Binding<DatabaseKind> {
        Binding(get: { editor.draft.profile.kind }, set: { editor.draft.profile.kind = $0 == .azureSQL ? .azureSQL : .sqlServer })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Connect to:") {
                Picker("Connect to", selection: kind) {
                    ForEach([DatabaseKind.sqlServer, .azureSQL], id: \.self) { kind in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(kind.displayName).frame(width: 150, alignment: .leading)
                            Text(Self.explanation(kind)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag(kind)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            FormRow(label: "Server:") {
                TextField(isAzure ? "pugshop.database.windows.net" : "localhost", text: editor.host)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 270)
                    .onSubmit { editor.draft.tidyServer() }
                    .accessibilityLabel("Server")
                Text("Port:").font(.db(12.5))
                TextField(String(SQLServerProfile.defaultPort), text: Binding(get: { editor.draft.port }, set: { editor.draft.port = $0.filter(\.isNumber) }))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                    .accessibilityLabel("Port")
            }
            if !isAzure {
                FormRow(label: "Instance:") {
                    TextField("The default instance", text: $editor.draft.instance)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                        .accessibilityLabel("Instance")
                }
                Note(text: "Leave the port empty for 1433. A named instance, such as SQLEXPRESS, is found through the SQL Server Browser on UDP port 1434, unless you type its port. You can also type host,port or host\\instance in the Server field, or paste a connection string there.")
                if editor.draft.hasAzureHost {
                    HStack(spacing: 8) {
                        Text("This is an Azure SQL Database server.").font(.db(11)).foregroundStyle(Theme.textSecondary)
                        Button("Make It an Azure SQL Database Connection") { editor.draft.profile.kind = .azureSQL }
                            .buttonStyle(.link)
                            .font(.db(11))
                    }
                    .padding(.leading, 170)
                }
            } else {
                Note(text: "The server’s full name, as the Azure portal shows it, ending in .database.windows.net. Azure SQL Database listens on port 1433; you can also paste a connection string in the Server field.")
            }
            FormRow(label: "Database:") {
                TextField(isAzure ? "master" : "The login’s default", text: editor.database)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 270)
                    .accessibilityLabel("Database")
            }
            Note(text: isAzure
                 ? "Azure SQL Database connects to one database at a time: name the one to open. A user that exists only in a database, as Microsoft Entra ID users often do, can’t sign in to master."
                 : "The database PuggleDB opens first. Leave it empty for the login’s default database.")
            FormRow(label: "") {
                Toggle("Show all databases", isOn: $editor.draft.profile.showsAllDatabases)
                    .toggleStyle(.checkbox)
            }
            Note(text: "The explorer lists every database the login can see, not just this one.")
            FormRow(label: "") {
                Toggle("Hide system databases and system objects", isOn: $editor.draft.profile.hidesSystemObjects)
                    .toggleStyle(.checkbox)
            }
            Note(text: "master, model, msdb, tempdb and the sys and INFORMATION_SCHEMA objects stay out of the explorer. SQL still reaches them.")
            Divider().padding(.vertical, 4)
            FormRow(label: "Connection string:") {
                Button("Paste or Copy…") { editor.showsConnectionString = true }
                    .help("Fill in the settings from a connection string, or copy the one they make")
            }
        }
        .padding(.top, 4)
    }

    /// What each kind of connection is, in a line.
    static func explanation(_ kind: DatabaseKind) -> String {
        kind == .azureSQL ? "A database in Microsoft’s cloud." : "On a server, in a container or a virtual machine."
    }
}

// MARK: - Authentication

/// How the connection signs in, with each way's own settings: a SQL Server login, a Windows account through NTLM,
/// Kerberos, or Microsoft Entra ID in the browser, with a code, as a service principal or with an access token.
struct SQLServerAuthenticationTab: View {
    @Bindable var editor: SQLServerConnectionEditorState
    @State private var showsPassword = false
    @State private var showsSecret = false

    private var method: SQLServerSignInMethod { editor.draft.signIn }
    private var isSetUp: Bool { editor.entraClientID != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Sign in with:") {
                Picker("Sign in with", selection: $editor.draft.signIn) {
                    ForEach([SQLServerSignInMethod.sqlLogin], id: \.self) { method in Text(title(method)).tag(method) }
                    Divider()
                    ForEach([SQLServerSignInMethod.windows, .kerberos], id: \.self) { method in Text(title(method)).tag(method) }
                    Divider()
                    ForEach([SQLServerSignInMethod.entraInteractive, .entraDeviceCode, .entraServicePrincipal, .entraAccessToken], id: \.self) { method in
                        Text(title(method)).tag(method)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if editor.draft.profile.kind == .azureSQL, method.isWindows {
                Note(text: "Azure SQL Database doesn’t take Windows or Kerberos sign-ins. Sign in with a SQL Server login or Microsoft Entra ID.",
                     color: Theme.danger)
            }
            switch method {
            case .sqlLogin: sqlLogin
            case .windows: windows
            case .kerberos: kerberos
            case .entraInteractive: browser
            case .entraDeviceCode: deviceCode
            case .entraServicePrincipal: servicePrincipal
            case .entraAccessToken: SQLServerAccessTokenField(token: $editor.draft.accessToken)
            }
        }
        .padding(.top, 4)
    }

    private func title(_ method: SQLServerSignInMethod) -> String {
        Self.title(method, isSetUp: isSetUp)
    }

    /// A sign-in's name in the menu; the browser and device code ones say when this copy can't use them, having no
    /// application (client) ID.
    static func title(_ method: SQLServerSignInMethod, isSetUp: Bool) -> String {
        method.needsAppClientID && !isSetUp ? method.title + " — isn’t set up in this copy" : method.title
    }

    @ViewBuilder private var sqlLogin: some View {
        FormRow(label: "Login:") {
            TextField("sa", text: $editor.draft.user).textFieldStyle(.roundedBorder).frame(width: 300)
                .accessibilityLabel("Login")
        }
        passwordRow
        Note(text: "A login of SQL Server’s own, which needs a server that allows SQL Server sign-ins. The password is kept in your keychain, never in PuggleDB’s files.")
    }

    @ViewBuilder private var windows: some View {
        FormRow(label: "User name:") {
            TextField("alice, or CORP\\alice", text: $editor.draft.windowsUser).textFieldStyle(.roundedBorder).frame(width: 300)
                .accessibilityLabel("User name")
        }
        FormRow(label: "Domain:") {
            TextField("CORP", text: $editor.draft.windowsDomain).textFieldStyle(.roundedBorder).frame(width: 200)
                .accessibilityLabel("Domain")
        }
        passwordRow
        Note(text: "Signs in to a server on a Windows domain with the account’s password, through NTLM. Type the domain here or before the user name (CORP\\alice), or leave it empty for a user name written alice@corp.example.com. The password is kept in your keychain.")
        Note(text: "SQL Server on Linux signs Active Directory accounts in only with Kerberos, and a server whose Extended Protection is set to Required refuses NTLM from a Mac: use Kerberos for those.")
    }

    @ViewBuilder private var kerberos: some View {
        FormRow(label: "Principal:") {
            TextField("Your default ticket", text: $editor.draft.kerberosPrincipal).textFieldStyle(.roundedBorder).frame(width: 300)
                .accessibilityLabel("Principal")
        }
        Note(text: "Signs in with your Kerberos ticket: get one first, with Ticket Viewer or kinit. Leave the principal empty to use your default ticket, or type the one to use, such as alice@CORP.EXAMPLE.COM. PuggleDB keeps no password for it.")
        FormRow(label: "Service principal name:") {
            TextField(spnPlaceholder, text: $editor.draft.serverSPN)
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 300)
                .accessibilityLabel("Service principal name")
        }
        Note(text: "Kerberos finds the server by its full DNS name, such as sql01.corp.example.com, and asks for the service principal name registered for it, MSSQLSvc/ with that name and the port. Type another only when the server’s account registered a different one.")
        if Self.isAddress(editor.draft.serverParts().host) {
            Note(text: "The server is an address, which Kerberos can’t find a service principal name for. Type the server’s full DNS name on the Server tab.",
                 color: Theme.warning)
        }
    }

    @ViewBuilder private var browser: some View {
        FormRow(label: "Account:") {
            TextField("Optional: you@example.com", text: $editor.draft.loginHint).textFieldStyle(.roundedBorder).frame(width: 300)
                .accessibilityLabel("Account")
        }
        if isSetUp {
            Note(text: "PuggleDB asks before it opens Microsoft’s sign-in page in your browser, where you sign in (with multifactor authentication, if your organization asks for it). PuggleDB never sees your password, and the sign-in lasts while PuggleDB is open.")
            Note(text: "Type your account to skip choosing it on the sign-in page.")
            signOut
        } else {
            Note(text: SQLServerEntraSignIn.notSetUpMessage, color: Theme.warning)
        }
    }

    @ViewBuilder private var deviceCode: some View {
        if isSetUp {
            Note(text: "PuggleDB shows a code to enter on Microsoft’s sign-in page, on this Mac or on any other device, such as your phone; you sign in there. The connection goes on by itself once you have, and the sign-in lasts while PuggleDB is open.")
            signOut
        } else {
            Note(text: SQLServerEntraSignIn.notSetUpMessage, color: Theme.warning)
        }
    }

    @ViewBuilder private var servicePrincipal: some View {
        FormRow(label: "Application (client) ID:") {
            TextField("00000000-0000-0000-0000-000000000000", text: $editor.draft.clientID)
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 300)
                .accessibilityLabel("Application (client) ID")
        }
        FormRow(label: "Directory (tenant) ID:") {
            TextField("A GUID, or pugshop.onmicrosoft.com", text: $editor.draft.tenantID)
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 300)
                .accessibilityLabel("Directory (tenant) ID")
        }
        FormRow(label: "Client secret:") {
            Group {
                if showsSecret {
                    TextField("", text: $editor.draft.clientSecret)
                } else {
                    SecureField("", text: $editor.draft.clientSecret)
                }
            }
            .textFieldStyle(.roundedBorder)
            .frame(width: 300)
            .accessibilityLabel("Client secret")
            Button {
                showsSecret.toggle()
            } label: {
                Image(systemName: showsSecret ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .help(showsSecret ? "Hide the client secret" : "Show the client secret")
            .accessibilityLabel(showsSecret ? "Hide the client secret" : "Show the client secret")
        }
        Note(text: "Signs in as an application registered in Microsoft Entra ID, with one of its client secrets (the secret’s value, not its ID). The IDs are on the app registration’s overview. The secret is kept in your keychain.")
        Note(text: "The database needs a user for the application: CREATE USER [the application’s name] FROM EXTERNAL PROVIDER.")
        signOut
    }

    /// Sign Out, for the Microsoft Entra ID sign-ins PuggleDB keeps while it's open.
    @ViewBuilder private var signOut: some View {
        FormRow(label: "") {
            Button("Sign Out of Microsoft Entra ID") { editor.signOutOfEntra() }
                .help("Forget this connection’s Microsoft Entra ID sign-in, so it signs in afresh next time")
        }
        Note(text: "PuggleDB keeps the sign-in for this server while it’s open, renewing it by itself. Sign Out forgets it; connections already open stay open.")
    }

    /// The service principal name PuggleDB makes for the server: MSSQLSvc/host:port.
    private var spnPlaceholder: String {
        let server = editor.draft.serverParts()
        let host = server.host.isEmpty ? "sql01.corp.example.com" : server.host
        return "MSSQLSvc/\(host):\(server.port.isEmpty ? String(SQLServerProfile.defaultPort) : server.port)"
    }

    private var passwordRow: some View {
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
    }

    /// Whether a host is an IP address rather than a name.
    static func isAddress(_ host: String) -> Bool {
        IPv4Address(host) != nil || IPv6Address(host) != nil
    }
}

/// The access token field: a token pasted for this run of PuggleDB, never shown, with what it says about itself (who
/// it's for, the resource, when it expires) underneath.
private struct SQLServerAccessTokenField: View {
    @Binding var token: String

    var body: some View {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = SQLServerAccessTokenSummary(token: trimmed)
        FormRow(label: "Access token:") {
            SecureField("Paste the token", text: $token)
                .textFieldStyle(.roundedBorder)
                .frame(width: 300)
                .accessibilityLabel("Access token")
            if !trimmed.isEmpty {
                Button("Clear") { token = "" }
                    .help("Forget the pasted token")
                    .accessibilityLabel("Clear the access token")
            }
        }
        if !trimmed.isEmpty {
            if let summary {
                Note(text: summary.description(at: Date()), color: summary.problem(at: Date()) == nil ? Theme.textSecondary : Theme.warning)
                if let problem = summary.problem(at: Date()) {
                    Note(text: problem, color: Theme.warning)
                }
            } else {
                Note(text: "That isn’t an access token: a Microsoft Entra ID access token is three parts separated by dots, starting with eyJ.",
                     color: Theme.danger)
            }
        }
        Note(text: "Paste a Microsoft Entra ID access token for Azure SQL Database: one whose resource (audience) is https://database.windows.net/, from wherever your organization issues them. PuggleDB keeps it only while it’s open, never in your keychain or its files, so paste it again next time. Tokens usually expire after an hour.")
    }
}

// MARK: - Encryption

/// How the connection encrypts its traffic (Optional, Mandatory or Strict) and how it checks the server's certificate:
/// macOS's authorities, a certificate authority of its own, one pinned certificate, or none at all; and the name the
/// certificate must carry.
struct SQLServerEncryptionTab: View {
    @Bindable var editor: SQLServerConnectionEditorState

    private enum Trust: Hashable {
        case system, ownAuthority, pinned, any
    }

    private var profile: SQLServerProfile { editor.draft.profile }

    private var trust: Binding<Trust> {
        Binding(get: {
            if profile.serverCertificate != nil { return .pinned }
            if profile.trustServerCertificate, profile.encryption != .strict { return .any }
            return profile.tls.caCertificate != nil ? .ownAuthority : .system
        }, set: { trust in
            editor.draft.profile.trustServerCertificate = trust == .any
            if trust != .ownAuthority { editor.draft.profile.tls.caCertificate = nil }
            if trust != .pinned { editor.draft.profile.serverCertificate = nil }
            if trust == .ownAuthority, profile.tls.caCertificate == nil { chooseAuthority() }
            if trust == .pinned, profile.serverCertificate == nil { choosePinned() }
        })
    }

    /// A certificate file a pasted connection string named, which PuggleDB can't open by its path.
    private var namedCertificateFile: (key: String, value: String)? {
        editor.draft.namedParameters.first { SQLServerConnectionEditorState.certificateFileKeywords.contains(SQLServerConnectionEditorState.normalizedKeyword($0.key)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Encryption:") {
                Picker("Encryption", selection: $editor.draft.profile.encryption) {
                    ForEach([SQLServerEncryption.optional, .mandatory, .strict], id: \.self) { encryption in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(Self.title(encryption)).frame(width: 76, alignment: .leading)
                            Text(Self.explanation(encryption)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag(encryption)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            if profile.encryption == .optional {
                Note(text: "With Optional, someone between you and the server could read the connection when the server has no encryption, and the certificate is checked only when the server insists on encryption.",
                     color: Theme.warning)
            }
            FormRow(label: "Server certificate:") {
                Picker("Server certificate", selection: trust) {
                    Text("Trusted by macOS").tag(Trust.system)
                    Text("Signed by my own certificate authority").tag(Trust.ownAuthority)
                    Text("This certificate only (pinned)").tag(Trust.pinned)
                    Text(profile.encryption == .strict ? "Accept any certificate (not with Strict)" : "Accept any certificate (not secure)").tag(Trust.any)
                        .disabled(profile.encryption == .strict)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            if let ca = profile.tls.caCertificate {
                FormRow(label: "Certificate authority:") {
                    Text(ca.fileName).font(.code(12))
                    Button("Choose…", action: chooseAuthority)
                        .accessibilityLabel("Choose the certificate authority’s certificate")
                }
            }
            if let pinned = profile.serverCertificate {
                FormRow(label: "Pinned certificate:") {
                    Text(pinned.fileName).font(.code(12))
                    Button("Choose…", action: choosePinned)
                        .accessibilityLabel("Choose the server’s certificate to pin")
                }
                if let facts = SQLServerCertificateFile.facts(of: pinned) {
                    Note(text: "Issued to \(facts.subject). SHA-256 fingerprint \(facts.fingerprint).")
                }
                Note(text: "PuggleDB accepts this certificate and no other, without checking who issued it or its name: for a server with a certificate of its own making. When the server gets a new certificate, pin that one.")
            }
            if trust.wrappedValue == .any {
                Note(text: "PuggleDB won’t check that it’s the real server: use this only for a test server on your own Mac or network. For a server with a certificate of its own making, pinning it is safer.",
                     color: Theme.warning)
            }
            if let file = namedCertificateFile {
                Note(text: "The connection string names the server’s certificate file, \(file.value), which PuggleDB can’t open by its path. Choose the file to pin the certificate.",
                     color: Theme.warning)
                    .padding(.trailing, 20)
                FormRow(label: "") {
                    Button("Choose the Certificate…", action: choosePinned)
                }
            }
            FormRow(label: "Host name in certificate:") {
                TextField(editor.draft.serverParts().host.isEmpty ? "The server’s name" : editor.draft.serverParts().host,
                          text: editor.text(\.hostNameInCertificate))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 270)
                    .accessibilityLabel("Host name in certificate")
            }
            Note(text: "The name the server’s certificate is checked against, when it isn’t the server’s name on the Server tab: for a server reached by its address, through an alias or through an SSH tunnel.")
            Note(text: "SQL Server makes a certificate of its own when it’s given none, which macOS never trusts. Strict encryption needs a server with a real certificate: SQL Server 2022 or later, or Azure.")
        }
        .padding(.top, 4)
    }

    func chooseAuthority() {
        guard let ca = CertificateChooser.certificateAuthority(refuse: { editor.problem = $0 }) else { return }
        editor.draft.profile.tls.caCertificate = ca
        editor.problem = nil
    }

    private func choosePinned() {
        guard let certificate = SQLServerCertificateFile.choose() else { return }
        editor.draft.profile.serverCertificate = certificate
        editor.draft.profile.trustServerCertificate = false
        editor.draft.profile.tls.caCertificate = nil
        // The file is in the settings now: the string's path to it is done with.
        editor.draft.parameters.removeAll {
            SQLServerConnectionEditorState.certificateFileKeywords.contains(SQLServerConnectionEditorState.normalizedKeyword($0.key))
        }
    }

    static func title(_ encryption: SQLServerEncryption) -> String {
        switch encryption {
        case .optional: "Optional"
        case .mandatory: "Mandatory"
        case .strict: "Strict"
        }
    }

    /// What each encryption setting does, in a line.
    static func explanation(_ encryption: SQLServerEncryption) -> String {
        switch encryption {
        case .optional: "Encrypts when the server can, else connects without encryption."
        case .mandatory: "Always encrypts. Every SQL Server and Azure SQL Database can."
        case .strict: "Encrypts from the first byte (TDS 8.0), checking the certificate."
        }
    }
}

/// The server certificate a connection pins: a PEM, DER or CER file, kept in the settings as PEM so the file is never
/// needed again.
enum SQLServerCertificateFile {
    /// Asks for the server's certificate file; nil when cancelled, or when the file holds no certificate.
    static func choose() -> CACertificate? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "pem"), UTType(filenameExtension: "crt"), UTType(filenameExtension: "cer"),
                                     UTType(filenameExtension: "der"), .x509Certificate].compactMap { $0 }
        panel.message = "Choose the server’s certificate (PEM, DER or CER)."
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return nil }
        guard let certificate = read(data, fileName: url.lastPathComponent) else {
            tell("That file holds no certificate", "Choose the server’s certificate: a PEM file (-----BEGIN CERTIFICATE-----), or a DER or CER file.",
                 over: DatabaseWindowController.frontmost?.presentingWindow)
            return nil
        }
        return certificate
    }

    /// A certificate file's contents as the settings keep them: PEM text as it is, DER bytes made into PEM; nil for a
    /// file that isn't a certificate.
    nonisolated static func read(_ data: Data, fileName: String) -> CACertificate? {
        if let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN CERTIFICATE-----") {
            return CACertificate(fileName: fileName, pem: text)
        }
        guard SecCertificateCreateWithData(nil, data as CFData) != nil else { return nil }
        let body = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return CACertificate(fileName: fileName, pem: "-----BEGIN CERTIFICATE-----\n" + body + "\n-----END CERTIFICATE-----\n")
    }

    /// Who a pinned certificate was issued to, and its SHA-256 fingerprint ("AB:CD:…"), for the editor to show; nil when
    /// its PEM can't be read.
    nonisolated static func facts(of certificate: CACertificate) -> (subject: String, fingerprint: String)? {
        guard let der = firstDER(in: certificate.pem), let parsed = SecCertificateCreateWithData(nil, der as CFData) else { return nil }
        let subject = SecCertificateCopySubjectSummary(parsed).map { $0 as String } ?? "an unnamed subject"
        let fingerprint = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
        return (subject, fingerprint)
    }

    /// The first certificate's bytes in PEM text.
    nonisolated private static func firstDER(in pem: String) -> Data? {
        guard let begin = pem.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = pem.range(of: "-----END CERTIFICATE-----", range: begin.upperBound..<pem.endIndex) else { return nil }
        let body = pem[begin.upperBound..<end.lowerBound].filter { !$0.isWhitespace }
        return Data(base64Encoded: String(body))
    }
}

// MARK: - Advanced

/// What the server is told about the connection (its name, a read-only intent), how it finds a server that fails over,
/// timeouts and the packet size, how carefully PuggleDB treats it (environment, color, read-only), and the connection
/// string keywords PuggleDB has no setting for.
struct SQLServerAdvancedTab: View {
    @Bindable var editor: SQLServerConnectionEditorState

    private var readOnlyIntent: Binding<Bool> {
        Binding(get: { editor.draft.profile.applicationIntent == .readOnly }, set: { editor.draft.profile.applicationIntent = $0 ? .readOnly : .readWrite })
    }

    private var applicationName: Binding<String> {
        Binding(get: { editor.draft.profile.applicationName == "PuggleDB" ? "" : editor.draft.profile.applicationName },
                set: { editor.draft.profile.applicationName = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Application name:") {
                TextField("PuggleDB", text: applicationName)
                    .textFieldStyle(.roundedBorder).frame(width: 220)
                    .accessibilityLabel("Application name")
            }
            Note(text: "How the server names this connection: in its activity lists, and in APP_NAME().")
            FormRow(label: "") {
                Toggle("Read-only intent", isOn: readOnlyIntent).toggleStyle(.checkbox)
            }
            Note(text: "Tells an availability group’s listener that the connection only reads, so it’s sent to a readable secondary. It doesn’t stop the connection from writing: Read-only, below, does.")
            FormRow(label: "") {
                Toggle("Multi-subnet failover", isOn: $editor.draft.profile.multiSubnetFailover).toggleStyle(.checkbox)
            }
            Note(text: "Tries all of the server’s addresses at once and keeps the first that answers: for an availability group’s listener or a failover cluster instance, so a failover is found quickly.")
            if editor.draft.profile.kind != .azureSQL {
                FormRow(label: "Failover partner:") {
                    TextField("None", text: editor.text(\.failoverPartner))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                        .accessibilityLabel("Failover partner")
                }
                Note(text: "A database mirroring partner to try when the server doesn’t answer. Mirroring is being retired: an availability group’s listener with multi-subnet failover replaces it.")
            }
            FormRow(label: "Connect timeout (s):") { number(\.connectTimeoutSeconds, placeholder: "15").accessibilityLabel("Connect timeout in seconds") }
            FormRow(label: "Command timeout (s):") { number(\.commandTimeoutSeconds, placeholder: "No limit").accessibilityLabel("Command timeout in seconds") }
            FormRow(label: "Packet size (bytes):") { number(\.packetSize, placeholder: "8000").accessibilityLabel("Packet size in bytes") }
            Note(text: "Leave a field empty for the default shown in gray. A connect timeout of 0 waits as long as it takes; a statement still running when the command timeout is up is stopped. Azure may take a minute to wake a paused database: give it a longer connect timeout.")
            Divider().padding(.vertical, 4)
            FormRow(label: "Environment:") {
                Picker("Environment", selection: $editor.draft.profile.environment) {
                    ForEach(SQLServerEnvironment.allCases, id: \.self) { environment in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(environment.displayName).frame(width: 82, alignment: .leading)
                            Text(Self.explanation(environment)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag(environment)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            FormRow(label: "Color:") {
                ColorSwatches(color: $editor.draft.profile.color)
            }
            Note(text: "Shown beside the connection in the explorer and on its tabs: red for production, say.")
            FormRow(label: "") {
                Toggle("Read-only", isOn: $editor.draft.profile.isReadOnly).toggleStyle(.checkbox)
            }
            Note(text: "PuggleDB won’t change anything on this connection: statements that write are refused before they’re sent, and editing is off. The server’s own permissions aren’t changed.")
            Divider().padding(.vertical, 4)
            parameters
        }
        .padding(.top, 4)
    }

    @ViewBuilder private var parameters: some View {
        FormRow(label: "Other keywords:") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(editor.draft.parameters.enumerated()), id: \.element.id) { index, _ in
                    HStack(spacing: 6) {
                        TextField("keyword", text: keyBinding(index))
                            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 170)
                            .accessibilityLabel("Other keyword \(index + 1), its name")
                        Text("=").foregroundStyle(Theme.textSecondary)
                        TextField("value", text: valueBinding(index))
                            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 210)
                            .accessibilityLabel("Other keyword \(index + 1), its value")
                        Button {
                            editor.draft.parameters.remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove this keyword")
                        .accessibilityLabel("Remove other keyword \(index + 1)")
                    }
                }
                Button {
                    editor.draft.parameters.append(ParameterRow(key: "", value: ""))
                } label: {
                    Label("Add Keyword", systemImage: "plus")
                }
                .buttonStyle(.link)
            }
        }
        Note(text: "Connection string keywords PuggleDB has no setting for, such as Workstation ID or Current Language, kept as you write them and written back into the connection string. PuggleDB doesn’t use them.")
    }

    private func number(_ keyPath: WritableKeyPath<SQLServerProfile, Int?>, placeholder: String) -> some View {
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

    /// How carefully PuggleDB treats a connection, in a line.
    static func explanation(_ environment: SQLServerEnvironment) -> String {
        switch environment {
        case .unspecified: "Asks before changes, as PuggleDB’s settings say."
        case .development: "Asks less: only bulk changes need a confirmation."
        case .production: "Confirms every change; bulk or destructive ones by typing."
        }
    }
}
