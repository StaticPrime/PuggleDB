import AppKit
import PuggleDBKit
import SwiftUI

// The Redis connection editor's own tabs: Server, Authentication, TLS and Advanced. SSH and Proxy are the shared
// forms (ConnectionEditorParts.swift).

// MARK: - Server

/// How the connection finds its servers and which ones, the Sentinel group, the logical database, and how carefully
/// PuggleDB treats the connection (its environment, read-only).
struct RedisServerTab: View {
    @Bindable var editor: RedisConnectionEditorState
    let showURI: () -> Void

    private var deployment: RedisDeployment { editor.draft.profile.deployment }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Deployment:") {
                Picker("Deployment", selection: Binding(get: { deployment }, set: { editor.setDeployment($0) })) {
                    ForEach(RedisDeployment.allCases, id: \.self) { deployment in
                        HStack(spacing: 10) {
                            Text(deployment.displayName).frame(width: 82, alignment: .leading)
                            Text(Self.explanation(deployment)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag(deployment)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            RedisHostRows(editor: editor)
            if deployment == .sentinel {
                RedisSentinelSettingsForm(editor: editor)
            }
            if deployment != .cluster {
                FormRow(label: "Database:") {
                    TextField("0", text: Binding(get: { editor.draft.database }, set: { editor.draft.database = $0.filter(\.isNumber) }))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 80)
                        .accessibilityLabel("Database")
                }
                Note(text: "The logical database the Browser opens with. The others are a click away.")
            }
            Divider().padding(.vertical, 4)
            FormRow(label: "Environment:") {
                Picker("Environment", selection: $editor.draft.profile.environment) {
                    ForEach(RedisEnvironment.allCases, id: \.self) { environment in
                        HStack(spacing: 10) {
                            Text(environment.displayName).frame(width: 82, alignment: .leading)
                            Text(Self.explanation(environment)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag(environment)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            Note(text: "A production connection is marked in the window’s toolbar, and its key list doesn’t fetch key sizes, which cost the server work.")
            FormRow(label: "") {
                Toggle("Read-only", isOn: $editor.draft.profile.isReadOnly)
                    .toggleStyle(.checkbox)
            }
            Note(text: "PuggleDB won’t change anything on this connection: commands that write are refused before they’re sent. The server’s own permissions aren’t changed.")
            Divider().padding(.vertical, 4)
            FormRow(label: "Connection string:") {
                Button("From URI / To URI…", action: showURI)
            }
        }
        .padding(.top, 4)
    }

    /// What a deployment does, in a line.
    static func explanation(_ deployment: RedisDeployment) -> String {
        switch deployment {
        case .automatic: "Works with what it finds: a cluster’s nodes, or the server alone."
        case .standalone: "The server alone, even in a cluster: for a proxy in front of one."
        case .cluster: "A cluster, found from any of its nodes."
        case .sentinel: "A primary found through sentinels, followed when it fails over."
        }
    }

    /// How carefully PuggleDB treats a connection, in a line.
    static func explanation(_ environment: RedisEnvironment) -> String {
        switch environment {
        case .unspecified: "Asks before deleting keys, as PuggleDB’s settings say."
        case .development: "Asks less: deleting a key needs no confirmation."
        case .production: "Asks before every change; bulk deletes are typed to confirm."
        }
    }
}

/// The servers: one row for a single server (more when it has fallbacks), a cluster's seed nodes, or the sentinels.
private struct RedisHostRows: View {
    @Bindable var editor: RedisConnectionEditorState

    private var deployment: RedisDeployment { editor.draft.profile.deployment }
    private var lists: Bool { deployment == .cluster || deployment == .sentinel || editor.draft.hosts.count > 1 }
    private var defaultPort: String { String(RedisConnectionDraft.defaultPort(for: deployment)) }

    var body: some View {
        FormRow(label: label) {
            VStack(alignment: .leading, spacing: 6) {
                if lists {
                    ForEach(Array(editor.draft.hosts.enumerated()), id: \.element.id) { index, _ in
                        HStack(spacing: 6) {
                            TextField(index == 0 ? "localhost" : "host", text: hostBinding(index))
                                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240)
                                .accessibilityLabel("\(itemName) \(index + 1), its host")
                            Text(":").foregroundStyle(Theme.textSecondary)
                            TextField(defaultPort, text: portBinding(index))
                                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                                .accessibilityLabel("\(itemName) \(index + 1), its port")
                            Button {
                                editor.draft.hosts.remove(at: index)
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .disabled(editor.draft.hosts.count == 1)
                            .help(removeHelp)
                            .accessibilityLabel("Remove \(itemName.lowercased()) \(index + 1)")
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        TextField("localhost", text: hostBinding(0))
                            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260)
                            .accessibilityLabel("Server")
                        Text("Port:").font(.db(12.5))
                        TextField(defaultPort, text: portBinding(0))
                            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 80)
                            .accessibilityLabel("Port")
                    }
                }
                Button {
                    editor.draft.hosts.append(HostRow(host: "", port: ""))
                } label: {
                    Label(addTitle, systemImage: "plus")
                }
                .buttonStyle(.link)
                .help(addHelp)
            }
        }
        Note(text: note)
    }

    private var label: String {
        switch deployment {
        case .cluster: "Seed nodes:"
        case .sentinel: "Sentinels:"
        case .automatic, .standalone: editor.draft.hosts.count > 1 ? "Servers:" : "Server:"
        }
    }

    /// What VoiceOver calls each of the servers in the list, with its number.
    private var itemName: String {
        switch deployment {
        case .cluster: "Node"
        case .sentinel: "Sentinel"
        case .automatic, .standalone: "Server"
        }
    }

    private var addTitle: String {
        switch deployment {
        case .cluster: "Add Node"
        case .sentinel: "Add Sentinel"
        case .automatic, .standalone: "Add Server"
        }
    }

    private var addHelp: String {
        switch deployment {
        case .cluster: "Add another node to find the cluster from, for when this one doesn’t answer"
        case .sentinel: "Add another sentinel to ask, for when this one doesn’t answer"
        case .automatic, .standalone: "Add a server to try when the one before it doesn’t answer"
        }
    }

    private var removeHelp: String {
        switch deployment {
        case .cluster: "Remove this node"
        case .sentinel: "Remove this sentinel"
        case .automatic, .standalone: "Remove this server"
        }
    }

    private var note: String {
        switch deployment {
        case .cluster: "Any node will do: PuggleDB finds the others from the first that answers. Leave a port empty for Redis’s own, 6379."
        case .sentinel: "PuggleDB asks the first sentinel that answers which server is the group’s primary. Leave a port empty for Sentinel’s own, 26379."
        case .automatic, .standalone:
            "Leave the port empty for Redis’s own, 6379. Paste a redis:// connection string in the host field to fill in the settings from it."
        }
    }

    private func hostBinding(_ index: Int) -> Binding<String> {
        Binding(get: { editor.draft.hosts.indices.contains(index) ? editor.draft.hosts[index].host : "" }, set: { text in
            guard editor.draft.hosts.indices.contains(index) else { return }
            if index == 0 { editor.draft.typeFirstHost(text) } else { editor.draft.hosts[index].host = text }
        })
    }

    private func portBinding(_ index: Int) -> Binding<String> {
        Binding(get: { editor.draft.hosts.indices.contains(index) ? editor.draft.hosts[index].port : "" },
                set: { if editor.draft.hosts.indices.contains(index) { editor.draft.hosts[index].port = $0.filter(\.isNumber) } })
    }
}

/// A Sentinel connection's group (typed, or chosen from those Find Groups lists) and the sentinels' own user and password.
private struct RedisSentinelSettingsForm: View {
    @Bindable var editor: RedisConnectionEditorState
    @State private var showsPassword = false

    var body: some View {
        FormRow(label: "Group:") {
            TextField("mymaster", text: editor.groupText)
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                .accessibilityLabel("Group")
            Button("Find Groups") { editor.findSentinelGroups() }
                .disabled(editor.isFindingGroups)
                .help("Ask the sentinels which groups they watch")
            if editor.isFindingGroups {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Looking for groups")
            }
        }
        Note(text: "The primary group to connect to, which Sentinel calls the master name. Find Groups asks the sentinels which groups they watch.")
        if let problem = editor.groupsProblem {
            Note(text: problem, color: Theme.danger)
        }
        if let groups = editor.sentinelGroups, !groups.isEmpty {
            RedisSentinelGroupList(groups: groups, chosen: editor.draft.profile.sentinel?.group ?? "") { editor.chooseGroup($0) }
                .frame(maxWidth: 470)
                .padding(.leading, 170)
        }
        FormRow(label: "Sentinel user name:") {
            TextField("None", text: editor.sentinelUsername)
                .textFieldStyle(.roundedBorder).frame(width: 240)
                .accessibilityLabel("Sentinel user name")
        }
        FormRow(label: "Sentinel password:") {
            Group {
                if showsPassword {
                    TextField("", text: $editor.draft.sentinelPassword)
                } else {
                    SecureField("", text: $editor.draft.sentinelPassword)
                }
            }
            .textFieldStyle(.roundedBorder)
            .frame(width: 240)
            .accessibilityLabel("Sentinel password")
            Button {
                showsPassword.toggle()
            } label: {
                Image(systemName: showsPassword ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .help(showsPassword ? "Hide the password" : "Show the password")
            .accessibilityLabel(showsPassword ? "Hide the sentinels’ password" : "Show the sentinels’ password")
        }
        Note(text: "The sentinels’ own user and password, when they ask for one; the primary’s are on the Authentication tab. The password is kept in your keychain.")
    }
}

// MARK: - Authentication

/// The user and password the connection signs in with (to the primary and its replicas, for Sentinel).
struct RedisAuthenticationTab: View {
    @Bindable var editor: RedisConnectionEditorState
    @State private var showsPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "User name:") {
                TextField("default", text: $editor.draft.profile.username)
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
            Note(text: "Redis 6 and later sign in with a user and its password (ACL). Leave the user name empty to sign in as the default user with the password alone, as earlier versions do, and leave both empty for a server without a password.")
            Note(text: "The password is kept in your keychain, never in PuggleDB’s files.")
            if editor.draft.profile.deployment == .sentinel {
                Note(text: "These sign in to the group’s primary and its replicas. The sentinels’ own user and password are on the Server tab.")
            }
        }
        .padding(.top, 4)
    }
}

// MARK: - TLS

/// TLS (`rediss://`): how the server's certificate is checked, the name it's checked against, and a client certificate.
struct RedisTLSTab: View {
    @Bindable var editor: RedisConnectionEditorState

    private enum Trust: Hashable {
        case system, ownAuthority, any
    }

    private var trust: Binding<Trust> {
        Binding(get: {
            if editor.draft.profile.tls.allowsInvalidCertificates { return .any }
            return editor.draft.profile.tls.caCertificate != nil ? .ownAuthority : .system
        }, set: { trust in
            editor.draft.profile.tls.allowsInvalidCertificates = trust == .any
            if trust != .ownAuthority { editor.draft.profile.tls.caCertificate = nil }
            if trust == .ownAuthority, editor.draft.profile.tls.caCertificate == nil { chooseCA() }
        })
    }

    private var usesTLS: Binding<Bool> {
        Binding(get: { editor.draft.profile.usesTLS }, set: { editor.draft.profile.tls.isEnabled = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "") {
                Toggle("Use TLS (rediss://)", isOn: usesTLS)
                    .toggleStyle(.checkbox)
            }
            Note(text: "Hosted Redis servers usually need TLS; one on your Mac or your own network usually doesn’t.")
            if editor.draft.profile.usesTLS {
                FormRow(label: "Server certificate:") {
                    Picker("Server certificate", selection: trust) {
                        Text("Trusted by macOS").tag(Trust.system)
                        Text("Signed by my own certificate authority").tag(Trust.ownAuthority)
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
                    Note(text: "The server’s certificate must be signed by this authority: the certificates macOS trusts aren’t used for this connection.")
                }
                if editor.draft.profile.tls.allowsInvalidCertificates {
                    Note(text: "Any certificate is accepted, so someone between you and the server could pose as it and read your data, passwords included. Use this only for development servers.",
                         color: Theme.danger)
                } else {
                    FormRow(label: "") {
                        Toggle("Accept a certificate for another host name", isOn: $editor.draft.profile.tls.allowsInvalidHostnames)
                            .toggleStyle(.checkbox)
                    }
                    if editor.draft.profile.tls.allowsInvalidHostnames {
                        Note(text: "A trusted certificate issued for any name is accepted, so a server with a certificate of its own could pose as this one. Type the name the certificate has as the TLS server name instead, when you know it.",
                             color: Theme.warning)
                    }
                }
                FormRow(label: "TLS server name:") {
                    TextField(editor.draft.host.isEmpty ? "The host name" : editor.draft.host, text: editor.text(\.tlsServerName))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260)
                        .accessibilityLabel("TLS server name")
                }
                Note(text: "The name sent to the server (SNI) and checked against its certificate, when it isn’t the host’s: for a server reached through an SSH tunnel or by its IP address, say.")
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
                Note(text: "A .p12 file holding your certificate and its private key, for servers that ask for one (tls-auth-clients). PuggleDB keeps it in your keychain.")
            }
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

/// The protocol, timeouts and client name, how the Browser reads keys and values (delimiters, compression, key names),
/// and the connection string's other options.
struct RedisAdvancedTab: View {
    @Bindable var editor: RedisConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Protocol:") {
                Picker("Protocol", selection: $editor.draft.profile.protocolPreference) {
                    ForEach(RedisProtocolPreference.allCases, id: \.self) { preference in
                        HStack(spacing: 10) {
                            Text(Self.title(preference)).frame(width: 82, alignment: .leading)
                            Text(Self.explanation(preference)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag(preference)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            FormRow(label: "Connect timeout (s):") { number(\.connectTimeoutSeconds, placeholder: "15").accessibilityLabel("Connect timeout in seconds") }
            FormRow(label: "Command timeout (s):") { number(\.commandTimeoutSeconds, placeholder: "30").accessibilityLabel("Command timeout in seconds") }
            Note(text: "Leave a field empty to use the default shown in gray. The command timeout is how long PuggleDB waits for a reply before giving the connection up; 0 waits as long as it takes.")
            FormRow(label: "Client name:") {
                TextField("PuggleDB", text: editor.text(\.clientName))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                    .accessibilityLabel("Client name")
            }
            Note(text: "How the server’s client list names PuggleDB’s connections (CLIENT SETNAME).")
            Divider().padding(.vertical, 4)
            FormRow(label: "Key delimiters:") {
                RedisDelimitersEditor(delimiters: $editor.draft.profile.keyDelimiters)
            }
            Note(text: "What separates the parts of key names, for the Browser’s tree: with “:”, user:1001:cart is in the user folder, then in 1001. Add another when the app uses more than one.")
            FormRow(label: "Values compressed with:") {
                Picker("Values compressed with", selection: $editor.draft.profile.compression) {
                    ForEach(RedisCompression.allCases, id: \.self) { compression in Text(compression.displayName).tag(compression) }
                }
                .labelsHidden()
                .fixedSize()
            }
            Note(text: "How the app that wrote the values compressed them, so the Browser shows them decompressed. PuggleDB only reads compressed values: it never compresses what it writes.")
            FormRow(label: "Key names:") {
                Picker("Key names", selection: $editor.draft.profile.keyNameFormat) {
                    Text("As text").tag(RedisKeyNameFormat.unicode)
                    Text("In hex").tag(RedisKeyNameFormat.hex)
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
                .labelsHidden()
            }
            Note(text: #"As text writes bytes that aren’t text as \xHH; in hex writes every byte, for keys that are binary."#)
            if !editor.draft.profile.extraParameters.isEmpty {
                Divider().padding(.vertical, 4)
                FormRow(label: "Other options:") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(editor.draft.profile.extraParameters.keys.sorted(), id: \.self) { key in
                            HStack(spacing: 6) {
                                Text("\(key)=\(editor.draft.profile.extraParameters[key] ?? "")")
                                    .font(.code(11))
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Theme.hover))
                                Button {
                                    editor.draft.profile.extraParameters[key] = nil
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .help("Remove this option")
                                .accessibilityLabel("Remove the option \(key)")
                            }
                        }
                    }
                }
                Note(text: "Connection string options PuggleDB has no setting for, kept as they were written and written back into the connection string. PuggleDB doesn’t use them.")
            }
        }
        .padding(.top, 4)
    }

    private func number(_ keyPath: WritableKeyPath<RedisProfile, Int?>, placeholder: String) -> some View {
        TextField(placeholder, text: editor.number(keyPath))
            .textFieldStyle(.roundedBorder)
            .font(.code(12))
            .frame(width: 110)
    }

    static func title(_ preference: RedisProtocolPreference) -> String {
        switch preference {
        case .automatic: "Automatic"
        case .resp2: "RESP2"
        case .resp3: "RESP3"
        }
    }

    static func explanation(_ preference: RedisProtocolPreference) -> String {
        switch preference {
        case .automatic: "RESP3 when the server has it (Redis 6 and later), else RESP2."
        case .resp2: "The protocol every Redis server speaks."
        case .resp3: "Redis 6 and later: richer replies, such as maps and doubles."
        }
    }
}

/// The key delimiters as capsules, each with a button that removes it (the last one stays), and a field to add one.
private struct RedisDelimitersEditor: View {
    @Binding var delimiters: [String]
    @State private var text = ""

    var body: some View {
        FlowLayout(spacing: 5, lineSpacing: 5) {
            ForEach(delimiters, id: \.self) { delimiter in
                HStack(spacing: 4) {
                    Text(Self.shown(delimiter)).font(.code(12, .semibold)).foregroundStyle(Theme.onFieldChip)
                    Button {
                        delimiters.removeAll { $0 == delimiter }
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 7, weight: .bold)).foregroundStyle(Theme.onFieldChip.opacity(0.8))
                            .frame(width: 12, height: 12).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(delimiters.count == 1)
                    .help(delimiters.count == 1 ? "The tree needs a delimiter" : "Remove this delimiter")
                    .accessibilityLabel("Remove the delimiter \(Self.shown(delimiter))")
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .padding(.vertical, 2)
                .background(Capsule().fill(Theme.fieldChip))
            }
            InlineEntryField(text: $text, placeholder: "Add", accessibilityName: "Add a key delimiter", lowercases: false, submit: add)
                .frame(width: 60)
                .help("Type a delimiter, then press Return")
        }
    }

    private func add() {
        let delimiter = text
        guard !delimiter.isEmpty, !delimiters.contains(delimiter) else {
            text = ""
            return
        }
        delimiters.append(delimiter)
        text = ""
    }

    /// A delimiter as the capsule shows it: a space by name.
    static func shown(_ delimiter: String) -> String {
        delimiter == " " ? "space" : delimiter
    }
}
