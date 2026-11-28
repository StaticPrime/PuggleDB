import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

// What every connection editor is made of, whatever the kind of database: the header and the footer, the form's rows
// and notes, From URI / To URI, the SSH and Proxy tabs, and Test Connection's sheet.

// MARK: - Header and footer

/// The top of a connection editor: its title, the connection's name and color, and the folder it's in.
struct ConnectionEditorHeader: View {
    let title: String
    @Binding var name: String
    @Binding var color: ConnectionColor
    @Binding var folderID: UUID?
    let folders: [ConnectionFolder]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.db(15, .bold))
            HStack(spacing: 10) {
                Text("Name:").font(.db(12.5)).frame(width: 60, alignment: .trailing)
                TextField("Connection name", text: $name)
                    .textFieldStyle(.roundedBorder)
                ColorSwatches(color: $color)
            }
            HStack(spacing: 10) {
                Text("Folder:").font(.db(12.5)).frame(width: 60, alignment: .trailing)
                Picker("Folder", selection: $folderID) {
                    Text("Top Level").tag(UUID?.none)
                    ForEach(folders) { folder in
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
}

/// What's missing or wrong with the settings, in red, above the editor's footer.
struct ConnectionEditorProblem: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
            Text(text).font(.db(12)).foregroundStyle(Theme.danger)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }
}

/// The bottom of a connection editor: Test Connection, then Cancel, Save and Save & Connect.
struct ConnectionEditorFooter: View {
    let canSave: Bool
    let test: () -> Void
    let cancel: () -> Void
    /// Saves the settings, then connects when `connect` is set.
    let save: (_ connect: Bool) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: test) {
                Label("Test Connection", systemImage: "bolt.horizontal")
            }
            Spacer()
            Button("Cancel", action: cancel)
                .keyboardShortcut(.cancelAction)
            Button("Save") { save(false) }
                .disabled(!canSave)
            Button("Save & Connect") { save(true) }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
    }
}

/// The connection's color: a row of swatches, the chosen one ringed.
struct ColorSwatches: View {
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

// MARK: - The tabs' rows

/// A host and port row in the editor.
struct HostRow: Identifiable, Equatable {
    let id = UUID()
    var host: String
    var port: String
}

/// A label and its control, lined up in the editor's tabs.
struct FormRow<Content: View>: View {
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

/// A sentence under a row, lined up with the controls.
struct Note: View {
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

// MARK: - From URI / To URI

/// The connection string the settings make (never with the password), to copy, and a string pasted over it to fill in
/// the settings.
struct ConnectionStringSheet: View {
    /// Shown in the field when it's empty: the string's scheme.
    let placeholder: String
    let explanation: String
    /// The string the settings make now.
    let current: () -> String
    /// Fills in the settings from a string, or throws why it can't.
    let use: (String) throws -> Void
    let close: () -> Void
    @State private var text = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connection String").font(.db(14, .bold))
            Text(explanation)
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            TextField(placeholder, text: $text, axis: .vertical)
                .font(.code(12))
                .lineLimit(3...8)
                .textFieldStyle(.roundedBorder)
            if let problem { Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger) }
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Spacer()
                Button("Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Use This String") {
                    do {
                        try use(text)
                        close()
                    } catch {
                        problem = (error as? LocalizedError)?.errorDescription ?? "That isn’t a connection string PuggleDB can read."
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            text = current()
            problem = nil
        }
    }
}

// MARK: - Certificates

/// The open panels for a connection's certificates, as the TLS tabs choose them.
enum CertificateChooser {
    /// A certificate authority's certificate (PEM), copied into the settings so the file is never needed again.
    static func certificateAuthority() -> CACertificate? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "pem"), UTType(filenameExtension: "crt"), UTType(filenameExtension: "cer"), .x509Certificate]
            .compactMap { $0 }
        panel.message = "Choose the certificate authority’s certificate (PEM)."
        guard panel.runModal() == .OK, let url = panel.url, let text = try? String(contentsOf: url, encoding: .utf8),
              text.contains("-----BEGIN CERTIFICATE-----") else {
            return nil
        }
        return CACertificate(fileName: url.lastPathComponent, pem: text)
    }

    /// A client certificate and its private key: a .p12 file's bytes (a secret, for the keychain) and its name.
    static func clientCertificate() -> (data: Data, fileName: String)? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "p12"), UTType(filenameExtension: "pfx"), .pkcs12].compactMap { $0 }
        panel.message = "Choose your client certificate (.p12)."
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return nil }
        return (data, url.lastPathComponent)
    }
}

// MARK: - SSH

/// The SSH tab: whether the connection goes through an SSH tunnel, the SSH server, and how to sign in to it. The
/// password, the private key and its passphrase are secrets, kept in the keychain.
struct SSHTunnelForm: View {
    @Binding var transport: Transport
    @Binding var settings: SSHSettings?
    @Binding var password: String
    @Binding var privateKey: Data?
    @Binding var passphrase: String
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
        Binding(get: { settings ?? SSHSettings() }, set: { settings = $0 })
    }

    private var usesSSH: Binding<Bool> {
        Binding(get: { transport == .ssh }, set: { on in
            transport = on ? .ssh : .direct
            if on, settings == nil { settings = SSHSettings() }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "") {
                Toggle("Connect through an SSH tunnel", isOn: usesSSH).toggleStyle(.checkbox)
            }
            if transport == .ssh {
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
                if settings?.authMethod == .privateKey {
                    FormRow(label: "Private key:") {
                        if privateKey != nil {
                            Text(settings?.privateKeyFileName ?? "Saved key").font(.code(12))
                            Button("Remove") {
                                privateKey = nil
                                settings?.privateKeyFileName = nil
                                passphrase = ""
                            }
                        }
                        Button("Choose…", action: chooseKey)
                    }
                    if privateKey != nil, keyStatus?.needsPassphrase != false {
                        FormRow(label: "Passphrase:") {
                            SecureField("The key’s passphrase", text: $passphrase).textFieldStyle(.roundedBorder).frame(width: 240)
                        }
                    }
                    if let keyStatus, privateKey != nil {
                        Note(text: keyStatus.text, color: keyStatus.isError ? Theme.danger : Theme.textSecondary)
                    }
                    Note(text: "Ed25519, ECDSA and RSA keys, in the OpenSSH format, PEM or PKCS #8. PuggleDB keeps a copy of the key and its passphrase in your keychain.")
                } else {
                    FormRow(label: "Password:") {
                        SecureField("", text: $password).textFieldStyle(.roundedBorder).frame(width: 240)
                    }
                    Note(text: "The password is kept in your keychain, never in PuggleDB’s files.")
                }
                Note(text: "The servers are reached from the SSH server, by the names and ports on the Server tab. The first time PuggleDB connects to an SSH server, it shows the server’s key to check, and remembers it.")
            } else {
                Note(text: "Use an SSH tunnel to reach servers that are only open to a bastion or jump host.")
            }
        }
        .padding(.top, 4)
        .task(id: KeyCheck(key: privateKey, passphrase: passphrase)) {
            guard let key = privateKey else {
                keyStatus = nil
                return
            }
            // Waits for typing to pause before deriving a key from the passphrase.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let typed = passphrase
            let status = await Task.detached { Self.check(key, passphrase: typed) }.value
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
        privateKey = data
        settings?.privateKeyFileName = url.lastPathComponent
    }
}

// MARK: - Proxy

/// The Proxy tab: connect directly, or through a SOCKS5 or HTTP proxy (its password is a secret, kept in the keychain).
struct ProxyForm: View {
    @Binding var settings: ProxySettings?
    @Binding var password: String
    /// Whether the connection goes through an SSH tunnel: the proxy then carries the connection to the SSH server.
    let throughSSH: Bool

    private enum Choice: String, CaseIterable, Identifiable {
        case none = "Connect directly"
        case socks5 = "SOCKS5 proxy"
        case httpConnect = "HTTP proxy (CONNECT)"
        var id: Self { self }
    }

    private var choice: Binding<Choice> {
        Binding(get: {
            switch settings?.kind {
            case nil: .none
            case .socks5?: .socks5
            case .httpConnect?: .httpConnect
            }
        }, set: { choice in
            switch choice {
            case .none: settings = nil
            case .socks5:
                var proxy = settings ?? ProxySettings(kind: .socks5, port: Self.socksPort)
                if proxy.kind == .httpConnect, proxy.port == Self.httpPort { proxy.port = Self.socksPort }
                proxy.kind = .socks5
                settings = proxy
            case .httpConnect:
                var proxy = settings ?? ProxySettings(kind: .httpConnect, port: Self.httpPort)
                if proxy.kind == .socks5, proxy.port == Self.socksPort { proxy.port = Self.httpPort }
                proxy.kind = .httpConnect
                settings = proxy
            }
        })
    }

    /// The ports the two kinds of proxy usually listen on.
    private static let socksPort = 1080
    private static let httpPort = 3128

    private var proxy: Binding<ProxySettings> {
        Binding(get: { settings ?? ProxySettings() }, set: { settings = $0 })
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
            if settings != nil {
                FormRow(label: "Proxy server:") {
                    TextField("proxy.example.com", text: proxy.host).textFieldStyle(.roundedBorder).frame(width: 240)
                    Text("Port:")
                    TextField(String(settings?.kind == .httpConnect ? Self.httpPort : Self.socksPort), value: proxy.port,
                              format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 60)
                }
                FormRow(label: "User name:") {
                    TextField("If the proxy asks", text: proxy.username).textFieldStyle(.roundedBorder).frame(width: 240)
                }
                FormRow(label: "Password:") {
                    SecureField("", text: $password).textFieldStyle(.roundedBorder).frame(width: 240)
                }
                Note(text: throughSSH
                     ? "The connection to the SSH server goes through the proxy."
                     : "Every connection to the servers goes through the proxy. Its password is kept in your keychain.")
            }
        }
        .padding(.top, 4)
    }
}

// MARK: - Test Connection

/// Test Connection's sheet: each step as it happens, then Connected (with what the server is) or what failed.
struct ConnectionTestSheet: View {
    /// The connection's name as typed (may be empty).
    let connectionName: String
    let color: ConnectionColor
    let isTesting: Bool
    let steps: [ConnectionTestStep]
    /// What the test found once connected ("MongoDB 8.0.4, standalone server"), nil until then or when it failed.
    let connected: String?
    let failure: String?
    let stop: () -> Void
    let done: () -> Void
    @State private var showsDetails = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ColorDot(color: Theme.connectionColor(color), size: 10)
                Text(isTesting ? "Testing connection to \(name)…" : (connected != nil ? "Connected to \(name)" : "Couldn’t connect to \(name)"))
                    .font(.db(14, .semibold))
            }
            if isTesting {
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
                    ForEach(steps) { step in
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
                    if let connected {
                        HStack {
                            Text("Connected: \(connected)").font(.db(12.5, .semibold))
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
            if let failure {
                Text(failure).font(.db(12)).foregroundStyle(Theme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(showsDetails ? "Hide Details" : "Show Details") { showsDetails.toggle() }
                Spacer()
                if isTesting {
                    Button("Stop", action: stop)
                        .keyboardShortcut(".", modifiers: .command)
                }
                Button("OK", action: done)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isTesting)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private var name: String {
        let name = connectionName.trimmingCharacters(in: .whitespaces)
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
}
