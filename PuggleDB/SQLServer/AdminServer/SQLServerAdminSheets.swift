import AppKit
import PuggleDBKit
import SwiftUI

// MARK: The form sheet

/// A sheet that edits something and shows the T-SQL the edit makes as it's typed: its fields, what's wrong with them
/// (each a sentence that blocks the action), the script with Copy SQL, then Apply. After applying, `onDone` re-reads
/// what the server has now; a failure stays on the sheet, saying what was applied before it.
struct SQLServerFormSheet<Fields: View>: View {
    let title: String
    var message: String?
    let actionTitle: String
    var risk: RelationalChangeRisk = .edit
    var isDestructive = false
    let connection: RelationalOpenConnection
    let changes: [SQLServerAdminChange]
    var problems: [String] = []
    var width: CGFloat = 600
    weak var window: NSWindow?
    let close: () -> Void
    var onDone: ([RelationalMessage]) -> Void = { _ in }
    @ViewBuilder var fields: () -> Fields
    @State private var runner = SQLServerChangeRunner()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.db(15, .bold)).fixedSize(horizontal: false, vertical: true)
                if let message {
                    Text(message).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                fields()
                ForEach(problems, id: \.self) { problem in
                    SQLServerProblemBox(text: problem, symbol: "exclamationmark.circle.fill", color: Theme.warning)
                }
                SQLServerScriptPreview(changes: changes, connection: connection)
                if let problem = runner.problem {
                    SQLServerProblemBox(text: problem)
                }
            }
            .padding(18)
            Divider()
            HStack {
                Spacer()
                if runner.isRunning { ProgressView().controlSize(.small) }
                if connection.isReadOnly {
                    Label("The connection is read-only.", systemImage: "lock.fill").font(.db(11)).foregroundStyle(Theme.textSecondary)
                }
                Button("Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                    .disabled(runner.isRunning)
                Button(actionTitle) {
                    Task {
                        if await runner.run(changes, on: connection, risk: risk, title: title, action: actionTitle, window: window) {
                            let messages = runner.messages
                            close()
                            onDone(messages)
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .tint(isDestructive ? Theme.danger : nil)
                .disabled(!problems.isEmpty || changes.allSatisfy(\.isEmpty) || runner.isRunning || connection.isReadOnly)
            }
            .padding(14)
        }
        .frame(width: width)
    }
}

/// A labeled row in a form sheet.
struct SQLServerFormRow<Content: View>: View {
    let label: String
    var width: CGFloat = 140
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: width, alignment: .trailing)
            content()
        }
    }
}

/// Checkboxes for names: a server role's members, a login's server roles, a user's roles.
struct SQLServerNameChecklist: View {
    let names: [String]
    @Binding var chosen: [String]
    /// Names shown ticked and locked (public, which everyone is in).
    var locked: Set<String> = []
    var height: CGFloat = 160
    var empty = "There’s nothing to choose."

    var body: some View {
        Group {
            if names.isEmpty {
                Text(empty).font(.db(11.5)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, minHeight: 40)
            } else {
                List(names, id: \.self) { name in
                    Toggle(name, isOn: Binding(get: { chosen.contains(name) || locked.contains(name) }, set: { on in
                        if on { if !chosen.contains(name) { chosen.append(name) } } else { chosen.removeAll { $0 == name } }
                    }))
                    .toggleStyle(.checkbox)
                    .font(.db(12))
                    .disabled(locked.contains(name))
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
            }
        }
        .frame(height: height)
    }
}

/// Presents the area's sheets over a window.
@MainActor
enum SQLServerSheets {
    static func present<Content: View>(_ title: String, over window: NSWindow?, content: (_ close: @escaping () -> Void) -> Content) {
        RelationalSheet.present(title, over: window) { closer in
            content { closer.close() }
        }
    }
}

// MARK: Server roles

/// New Server Role… and a server role's Edit…: its name, owner and members.
struct SQLServerServerRoleSheet: View {
    let connection: RelationalOpenConnection
    let existing: SQLServerServerRole?
    let logins: [String]
    let roles: [String]
    weak var window: NSWindow?
    let close: () -> Void
    let onDone: () -> Void
    @State private var name = ""
    @State private var owner = ""
    @State private var members: [String] = []
    @State private var started = false

    var body: some View {
        SQLServerFormSheet(title: existing.map { "Edit the Server Role “\($0.name)”" } ?? "New Server Role",
                           message: existing?.isFixed == true ? "SQL Server’s own roles can’t be renamed or given away; their members can change." : nil,
                           actionTitle: existing == nil ? "Create Role" : "Apply", connection: connection, changes: changes, problems: problems,
                           window: window, close: close, onDone: { _ in onDone() }) {
            SQLServerFormRow(label: "Name") {
                TextField("Name", text: $name).textFieldStyle(.roundedBorder).disabled(existing?.isFixed == true)
            }
            SQLServerFormRow(label: "Owner") {
                TextField("The signed-in login", text: $owner).textFieldStyle(.roundedBorder).disabled(existing?.isFixed == true)
            }
            SQLServerFormRow(label: "Members") {
                SQLServerNameChecklist(names: (logins + roles.filter { $0 != name }).sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                                       chosen: $members, empty: "No logins to add.")
            }
        }
        .onAppear {
            guard !started else { return }
            started = true
            name = existing?.name ?? ""
            owner = existing?.owner ?? ""
            members = existing?.members ?? []
        }
    }

    private var problems: [String] {
        var list: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { list.append("Enter the role’s name.") }
        if existing == nil, let server = connection.sqlServerInfo, let reason = SQLServerSecurity.serverRoleUnavailableReason(server: server) { list.append(reason) }
        return list
    }

    private var changes: [SQLServerAdminChange] {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return [] }
        let owner = owner.trimmingCharacters(in: .whitespaces).isEmpty ? nil : owner.trimmingCharacters(in: .whitespaces)
        if let existing {
            return [SQLServerSecurity.alterServerRole(existing, name: name, owner: owner, members: members)]
        }
        return [SQLServerSecurity.createServerRole(named: name, owner: owner, members: members)]
    }
}

// MARK: Credentials

/// New Credential… and a credential's Edit…: its name, identity and secret (which SQL Server never shows again).
struct SQLServerCredentialSheet: View {
    let connection: RelationalOpenConnection
    let existing: SQLServerCredential?
    /// The database for a database scoped credential; nil for the server's.
    let database: String?
    weak var window: NSWindow?
    let close: () -> Void
    let onDone: () -> Void
    @State private var name = ""
    @State private var identity = ""
    @State private var secret = ""
    @State private var started = false

    var body: some View {
        SQLServerFormSheet(title: existing.map { "Edit the Credential “\($0.name)”" } ?? (database == nil ? "New Credential" : "New Database Scoped Credential"),
                           message: "A credential holds an identity and its secret for SQL Server to use elsewhere: a proxy, a linked server, backups to a URL. Its secret can be set but never read back.",
                           actionTitle: existing == nil ? "Create Credential" : "Apply", connection: connection, changes: changes, problems: problems,
                           window: window, close: close, onDone: { _ in onDone() }) {
            SQLServerFormRow(label: "Name") {
                TextField("https://account.blob.core.windows.net/container", text: $name).textFieldStyle(.roundedBorder).disabled(existing != nil)
            }
            SQLServerFormRow(label: "Identity") {
                TextField("SHARED ACCESS SIGNATURE, or DOMAIN\\account", text: $identity).textFieldStyle(.roundedBorder)
            }
            SQLServerFormRow(label: existing == nil ? "Secret" : "New secret") {
                SecureField(existing == nil ? "The secret" : "Leave empty to clear it", text: $secret).textFieldStyle(.roundedBorder)
            }
        }
        .onAppear {
            guard !started else { return }
            started = true
            name = existing?.name ?? ""
            identity = existing?.identity ?? ""
        }
    }

    private var problems: [String] {
        var list: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { list.append("Enter the credential’s name.") }
        if identity.trimmingCharacters(in: .whitespaces).isEmpty { list.append("Enter the identity it signs in as.") }
        list += SQLServerSecurity.credentialProblems(identity: identity.trimmingCharacters(in: .whitespaces), secret: secret.isEmpty ? nil : secret)
        return list
    }

    private var changes: [SQLServerAdminChange] {
        let name = name.trimmingCharacters(in: .whitespaces)
        let identity = identity.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !identity.isEmpty else { return [] }
        let secret = secret.isEmpty ? nil : secret
        if existing != nil { return [SQLServerSecurity.alterCredential(named: name, identity: identity, secret: secret, database: database)] }
        return [SQLServerSecurity.createCredential(named: name, identity: identity, secret: secret, database: database)]
    }
}

// MARK: Audits

/// New Audit… and an audit's Edit…: where its records go, how long they may wait, what happens when they can't be
/// written, and which events it keeps.
struct SQLServerAuditSheet: View {
    enum Place: String, CaseIterable, Identifiable {
        case file = "A folder on the server"
        case applicationLog = "The application log"
        case securityLog = "The security log"
        case url = "Azure Blob storage"
        var id: Self { self }
    }

    let connection: RelationalOpenConnection
    let existing: SQLServerAudit?
    weak var window: NSWindow?
    let close: () -> Void
    let onDone: () -> Void
    @State private var name = ""
    @State private var place: Place = .file
    @State private var folder = "/var/opt/mssql/audit/"
    @State private var maxSizeMB = ""
    @State private var maxFiles = ""
    @State private var url = ""
    @State private var queueDelay = "1000"
    @State private var onFailure: SQLServerAuditFailureAction = .continue
    @State private var predicate = ""
    @State private var started = false

    var body: some View {
        SQLServerFormSheet(title: existing.map { "Edit the Audit “\($0.name)”" } ?? "New Audit",
                           message: existing?.isEnabled == true ? "SQL Server turns the audit off while it changes, and back on afterwards." : nil,
                           actionTitle: existing == nil ? "Create Audit" : "Apply", connection: connection, changes: changes, problems: problems,
                           window: window, close: close, onDone: { _ in onDone() }) {
            SQLServerFormRow(label: "Name") { TextField("Name", text: $name).textFieldStyle(.roundedBorder).disabled(existing != nil) }
            SQLServerFormRow(label: "Records go to") {
                Picker("Records go to", selection: $place) { ForEach(Place.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden().fixedSize()
            }
            switch place {
            case .file:
                SQLServerFormRow(label: "Folder") { TextField("/var/opt/mssql/audit/", text: $folder).textFieldStyle(.roundedBorder).font(.code(12)) }
                SQLServerFormRow(label: "Largest file") {
                    TextField("Unlimited", text: $maxSizeMB).textFieldStyle(.roundedBorder).frame(width: 90)
                    Text("MB").foregroundStyle(Theme.textSecondary)
                    Text("Files kept").foregroundStyle(Theme.textSecondary)
                    TextField("Unlimited", text: $maxFiles).textFieldStyle(.roundedBorder).frame(width: 90)
                }
            case .url:
                SQLServerFormRow(label: "Container URL") { TextField("https://account.blob.core.windows.net/audits", text: $url).textFieldStyle(.roundedBorder) }
            case .applicationLog, .securityLog:
                EmptyView()
            }
            SQLServerFormRow(label: "Queue delay") {
                TextField("1000", text: $queueDelay).textFieldStyle(.roundedBorder).frame(width: 90)
                Text("ms (0 writes each record before the action goes on)").font(.db(11)).foregroundStyle(Theme.textSecondary)
            }
            SQLServerFormRow(label: "When it can’t write") {
                Picker("When it can’t write", selection: $onFailure) {
                    Text("Carry on without the record").tag(SQLServerAuditFailureAction.continue)
                    Text("Fail the action").tag(SQLServerAuditFailureAction.failOperation)
                    Text("Shut SQL Server down").tag(SQLServerAuditFailureAction.shutdown)
                }
                .labelsHidden().fixedSize()
            }
            SQLServerFormRow(label: "Only events where") {
                TextField("server_principal_name <> N'svc' (optional)", text: $predicate).textFieldStyle(.roundedBorder).font(.code(12))
            }
        }
        .onAppear(perform: start)
    }

    private func start() {
        guard !started else { return }
        started = true
        guard let existing else { return }
        name = existing.name
        queueDelay = String(existing.queueDelay)
        onFailure = existing.onFailure
        predicate = existing.predicate ?? ""
        switch existing.destination {
        case .file(let path, let size, let rollover, _, _):
            place = .file
            folder = path
            maxSizeMB = size.map(String.init) ?? ""
            maxFiles = rollover.map(String.init) ?? ""
        case .applicationLog: place = .applicationLog
        case .securityLog: place = .securityLog
        case .url(let address, _):
            place = .url
            url = address
        case .externalMonitor: place = .url
        }
    }

    private var audit: SQLServerAudit {
        let destination: SQLServerAuditDestination
        switch place {
        case .file: destination = .file(folder: folder, maxSizeMB: Int(maxSizeMB), maxRolloverFiles: Int(maxFiles), maxFiles: nil, reservesDiskSpace: false)
        case .applicationLog: destination = .applicationLog
        case .securityLog: destination = .securityLog
        case .url: destination = .url(url, retentionDays: nil)
        }
        return SQLServerAudit(name: name.trimmingCharacters(in: .whitespaces), auditID: existing?.auditID ?? 0, guid: existing?.guid, destination: destination,
                              queueDelay: Int(queueDelay) ?? 1000, onFailure: onFailure,
                              predicate: predicate.trimmingCharacters(in: .whitespaces).isEmpty ? nil : predicate, isEnabled: existing?.isEnabled ?? false)
    }

    private var problems: [String] {
        guard let server = connection.sqlServerInfo else { return [sqlServerNotConnected] }
        if let reason = SQLServerSecurity.auditUnavailableReason(server: server) { return [reason] }
        return SQLServerSecurity.auditProblems(audit, server: server)
    }

    private var changes: [SQLServerAdminChange] {
        guard problems.isEmpty else { return [] }
        if let existing { return [SQLServerSecurity.alterAudit(existing, to: audit)] }
        return [SQLServerSecurity.createAudit(audit)]
    }
}
