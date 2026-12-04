import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The login sheet (New Login…, and a login's Edit…), page by page: General (name, how it signs in, password and its
/// policy, defaults, credential), Server Roles, User Mapping (each database's user, default schema and roles, read
/// when the database is chosen, since a server can have hundreds), Securables (the server permissions it's granted,
/// granted with the right to grant them on, or denied, and what it has in effect) and Status (permission to connect,
/// enabled, locked out). The T-SQL for every page shows under them as they're edited: CREATE or ALTER LOGIN first,
/// then each database's mapping in that database, then the server permissions.
@Observable
final class SQLServerLoginEditor: Identifiable {
    enum Page: String, CaseIterable, Identifiable {
        case general = "General"
        case serverRoles = "Server Roles"
        case userMapping = "User Mapping"
        case securables = "Securables"
        case status = "Status"
        var id: Self { self }
    }

    /// How a new login signs in, as the General page offers it.
    enum Kind: String, CaseIterable, Identifiable {
        case sqlLogin = "SQL Server authentication"
        case windows = "Windows"
        case entra = "Microsoft Entra ID"
        case certificate = "Mapped to a certificate"
        case asymmetricKey = "Mapped to an asymmetric key"
        var id: Self { self }
    }

    /// The editor being shown, for the self-tests.
    static weak var shown: SQLServerLoginEditor?

    let id = UUID()
    let connection: RelationalOpenConnection
    let existing: SQLServerLogin?
    var page: Page = .general
    var draft: SQLServerLoginDraft
    var confirmPassword = ""
    var kind: Kind
    var entraObjectID = ""
    var mappedName = ""
    // Lists the pages choose from
    private(set) var serverRoles: [SQLServerServerRole] = []
    private(set) var credentials: [String] = []
    private(set) var databases: [String] = []
    // User mapping, by database: by its name's scalars, as a binary collation keeps apart two databases whose names
    // differ only in how an accent is written.
    private(set) var mappings: [ScalarName: SQLServerLoginMapping] = [:]
    var editedMappings: [ScalarName: SQLServerLoginMapping] = [:]
    /// The database whose mapping is shown, kept by its scalars: choosing the other of two whose names differ only in
    /// how an accent is written is a change, which views see too (`String`'s `==` takes the two for one, so a change
    /// between them as text isn't one Observation passes on).
    var mappingDatabaseName: ScalarName? { didSet { if mappingDatabaseName != oldValue { loadMapping() } } }
    /// The database whose mapping is shown, as written.
    var mappingDatabase: String? {
        get { mappingDatabaseName?.text }
        set { mappingDatabaseName = newValue.map(ScalarName.init) }
    }
    private(set) var databaseRoles: [ScalarName: [String]] = [:]
    private(set) var mappingProblem: String?
    private(set) var loadingMapping = false
    // Server permissions
    private(set) var permissionRows: [SQLServerPermissionRow] = []
    private(set) var serverPermissions: [SQLServerPermission] = []
    var permissionCells = SQLServerPermissionCells()
    private(set) var effective: Set<String>?
    private(set) var securablesNote: String?
    var permissionSearch = ""
    @ObservationIgnored var onDone: (() -> Void)?
    @ObservationIgnored weak var window: NSWindow?

    init(connection: RelationalOpenConnection, existing: SQLServerLogin?) {
        self.connection = connection
        self.existing = existing
        if let existing {
            draft = SQLServerLoginDraft(existing)
            switch existing.kind {
            case .sqlLogin: kind = .sqlLogin
            case .windowsUser, .windowsGroup: kind = .windows
            case .entraUser, .entraGroup: kind = .entra
            case .certificate: kind = .certificate
            case .asymmetricKey: kind = .asymmetricKey
            }
            mappedName = existing.certificate ?? existing.asymmetricKey ?? ""
        } else {
            draft = SQLServerLoginDraft(name: "")
            kind = .sqlLogin
        }
    }

    var server: SQLServerServerInfo? { connection.sqlServerInfo }

    var isAzure: Bool { connection.isAzureSQLDatabase }

    var title: String { existing.map { "Login “\($0.name)”" } ?? "New Login" }

    // MARK: Reading what the pages need

    /// Reads the server roles, credentials, databases and server permissions the pages choose from.
    func load() {
        guard let session = connection.sqlServerSession else { return }
        let existing = existing
        let azure = isAzure
        Task {
            serverRoles = (try? await SQLServerSecurity.serverRoles(session: session)) ?? []
            if !azure { credentials = ((try? await SQLServerSecurity.credentials(session: session)) ?? []).map(\.name) }
            databases = (try? await SQLServerSecurity.mappableDatabases(session: session)) ?? []
            if azure {
                securablesNote = "Azure SQL Database has no server-level permissions: it grants server-wide rights through server roles and master’s database roles."
                return
            }
            do {
                permissionRows = try await SQLServerSecurity.builtinPermissions(for: .server, session: session).map(SQLServerPermissionRow.init)
                if let existing {
                    serverPermissions = try await SQLServerSecurity.permissions(of: existing.name, in: nil, session: session)
                        .filter { $0.securable == .server && $0.column == nil }
                    var cells = SQLServerPermissionCells()
                    for permission in serverPermissions { cells.states[permission.permission] = permission.state }
                    permissionCells = cells
                    if existing.kind.canConnect {
                        let list = try? await SQLServerSecurity.effectivePermissions(on: .server, for: .login(existing.name), session: session)
                        effective = list.map { Set($0.map(\.permission)) }
                    }
                }
            } catch {
                securablesNote = SQLServerAdminText.message(error)
            }
        }
    }

    /// Reads how the login is mapped into the chosen database, and that database's roles.
    private func loadMapping() {
        mappingProblem = nil
        guard let database = mappingDatabase, let session = connection.sqlServerSession else { return }
        let key = database.scalarName
        let existing = existing
        loadingMapping = true
        Task {
            defer { loadingMapping = false }
            do {
                if databaseRoles[key] == nil {
                    databaseRoles[key] = try await SQLServerSecurity.roles(in: database, session: session).map(\.name)
                }
                if mappings[key] == nil {
                    let mapping = if let existing { try await SQLServerSecurity.loginMapping(for: existing, in: database, session: session) }
                        else { SQLServerLoginMapping(database: database) }
                    mappings[key] = mapping
                    if editedMappings[key] == nil { editedMappings[key] = mapping }
                }
            } catch {
                guard mappingDatabase?.scalarName == key else { return }
                mappingProblem = SQLServerAdminText.message(error)
            }
        }
    }

    /// The chosen database's mapping as edited.
    var mapping: Binding<SQLServerLoginMapping>? {
        guard let database = mappingDatabase, editedMappings[database.scalarName] != nil else { return nil }
        return Binding(get: { [weak self] in self?.editedMappings[database.scalarName] ?? SQLServerLoginMapping(database: database) },
                       set: { [weak self] in self?.editedMappings[database.scalarName] = $0 })
    }

    /// Whether the login has a user in a database, as edited (or as read, for databases not opened yet).
    func isMapped(_ database: String) -> Bool {
        (editedMappings[database.scalarName] ?? mappings[database.scalarName])?.user != nil
    }

    /// Maps the login into the chosen database (a user named as the login, in `dbo`), or takes the mapping away.
    func setMapped(_ on: Bool) {
        guard let database = mappingDatabase, var mapping = editedMappings[database.scalarName] else { return }
        if on {
            mapping.user = mapping.user ?? (draft.name.isEmpty ? "new_user" : draft.name)
            mapping.defaultSchema = mapping.defaultSchema ?? "dbo"
        } else {
            mapping.user = nil
            mapping.roles = []
        }
        editedMappings[database.scalarName] = mapping
    }

    // MARK: The change

    /// The draft with the General page's kind and names folded in.
    var finalDraft: SQLServerLoginDraft {
        var draft = draft
        draft.name = draft.name.trimmingCharacters(in: .whitespaces)
        if existing == nil {
            switch kind {
            case .sqlLogin: draft.source = .sqlLogin
            case .windows: draft.source = .windows
            case .entra: draft.source = .entra(objectID: entraObjectID.trimmingCharacters(in: .whitespaces).isEmpty ? nil : entraObjectID)
            case .certificate: draft.source = .certificate(mappedName)
            case .asymmetricKey: draft.source = .asymmetricKey(mappedName)
            }
        }
        if draft.password?.isEmpty == true { draft.password = nil }
        if draft.oldPassword?.isEmpty == true { draft.oldPassword = nil }
        if draft.sid?.trimmingCharacters(in: .whitespaces).isEmpty == true { draft.sid = nil }
        if draft.defaultLanguage?.trimmingCharacters(in: .whitespaces).isEmpty == true { draft.defaultLanguage = nil }
        return draft
    }

    var problems: [String] {
        guard let server else { return [sqlServerNotConnected] }
        var list = SQLServerSecurity.loginProblems(finalDraft, existing: existing, server: server)
        if kind == .sqlLogin, (draft.password ?? "") != confirmPassword { list.append("The password and its confirmation don’t match.") }
        return list
    }

    /// Every statement the sheet runs, in order: the login, each changed mapping (in its database), the server
    /// permissions.
    var changes: [SQLServerAdminChange] {
        guard let server, !finalDraft.name.isEmpty else { return [] }
        let draft = finalDraft
        var list: [SQLServerAdminChange] = []
        if let existing {
            list.append(SQLServerSecurity.alterLogin(existing, to: draft, server: server))
        } else {
            list.append(SQLServerSecurity.createLogin(draft, server: server))
        }
        for database in editedMappings.keys.sorted(by: { $0.text < $1.text }) {
            guard let edited = editedMappings[database] else { continue }
            let old = mappings[database] ?? SQLServerLoginMapping(database: database.text)
            if old != edited { list.append(SQLServerSecurity.remapLogin(draft.name, from: old, to: edited)) }
        }
        if !isAzure {
            let old = serverPermissions.map { permission in
                var renamed = permission
                renamed.grantee = draft.name
                return renamed
            }
            let new = permissionCells.states.map { SQLServerPermission(securable: .server, grantee: draft.name, permission: $0.key, state: $0.value) }
            list.append(SQLServerSecurity.permissionChange(on: .server, from: old, to: new))
        }
        return list.filter { !$0.isEmpty }
    }

    /// Shows the sheet over a window.
    func present(over window: NSWindow?) {
        self.window = window
        SQLServerLoginEditor.shown = self
        load()
        SQLServerSheets.present(title, over: window) { close in
            SQLServerLoginSheet(editor: self) {
                close()
                if SQLServerLoginEditor.shown === self { SQLServerLoginEditor.shown = nil }
            }
        }
    }
}

/// The login sheet's view.
struct SQLServerLoginSheet: View {
    @Bindable var editor: SQLServerLoginEditor
    let close: () -> Void

    var body: some View {
        SQLServerFormSheet(title: editor.existing.map { "Login “\($0.name)”" } ?? "New Login",
                           actionTitle: editor.existing == nil ? "Create Login" : "Apply", connection: editor.connection, changes: editor.changes,
                           problems: editor.problems, width: 680, window: editor.window, close: close, onDone: { _ in editor.onDone?() }) {
            Picker("Page", selection: $editor.page) {
                ForEach(SQLServerLoginEditor.Page.allCases) { page in Text(page.rawValue).tag(page) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .accessibilityLabel("Login sheet page")
            Group {
                switch editor.page {
                case .general: general
                case .serverRoles: serverRoles
                case .userMapping: userMapping
                case .securables: securables
                case .status: status
                }
            }
            .frame(height: 300, alignment: .top)
        }
    }

    // MARK: General

    private var general: some View {
        VStack(alignment: .leading, spacing: 8) {
            SQLServerFormRow(label: "Login name") {
                TextField(editor.kind == .windows ? "DOMAIN\\name" : "Name", text: $editor.draft.name).textFieldStyle(.roundedBorder)
            }
            SQLServerFormRow(label: "Signs in with") {
                Picker("Signs in with", selection: $editor.kind) {
                    ForEach(kinds) { kind in Text(kind.rawValue).tag(kind) }
                }
                .labelsHidden().fixedSize()
                .disabled(editor.existing != nil)
            }
            switch editor.kind {
            case .sqlLogin:
                SQLServerFormRow(label: editor.existing == nil ? "Password" : "New password") {
                    SecureField(editor.existing == nil ? "Password" : "Leave empty to keep it", text: Binding(get: { editor.draft.password ?? "" },
                                                                                                         set: { editor.draft.password = $0 }))
                        .textFieldStyle(.roundedBorder)
                }
                SQLServerFormRow(label: "Confirm password") {
                    SecureField("Again", text: $editor.confirmPassword).textFieldStyle(.roundedBorder)
                }
                if editor.existing?.name == editor.server?.login, !(editor.draft.password ?? "").isEmpty {
                    SQLServerFormRow(label: "Old password") {
                        SecureField("Your current password", text: Binding(get: { editor.draft.oldPassword ?? "" }, set: { editor.draft.oldPassword = $0 }))
                            .textFieldStyle(.roundedBorder)
                    }
                }
                if !editor.isAzure {
                    SQLServerFormRow(label: "") {
                        VStack(alignment: .leading, spacing: 3) {
                            Toggle("Enforce the password policy", isOn: $editor.draft.checksPolicy)
                            Toggle("Enforce password expiration", isOn: $editor.draft.checksExpiration).disabled(!editor.draft.checksPolicy)
                            Toggle("Must change the password at the next sign-in", isOn: $editor.draft.mustChangePassword)
                                .disabled(!editor.draft.checksExpiration || (editor.draft.password ?? "").isEmpty)
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                if editor.existing == nil {
                    SQLServerFormRow(label: "SID") {
                        TextField("0x… (optional: to match a restored database’s users)", text: Binding(get: { editor.draft.sid ?? "" },
                                                                                                         set: { editor.draft.sid = $0 }))
                            .textFieldStyle(.roundedBorder).font(.code(12))
                    }
                }
            case .entra:
                if editor.existing == nil {
                    SQLServerFormRow(label: "Object ID") {
                        TextField("Optional: when two share a name", text: $editor.entraObjectID).textFieldStyle(.roundedBorder).font(.code(12))
                    }
                }
            case .certificate, .asymmetricKey:
                SQLServerFormRow(label: editor.kind == .certificate ? "Certificate" : "Asymmetric key") {
                    TextField("Its name in master", text: $editor.mappedName).textFieldStyle(.roundedBorder).disabled(editor.existing != nil)
                }
            case .windows:
                EmptyView()
            }
            if !editor.isAzure {
                SQLServerFormRow(label: "Default database") {
                    // By the names' scalars: of two that differ only in how an accent is written, each is a choice.
                    Picker("Default database", selection: $editor.draft.defaultDatabase.scalarName) {
                        ForEach(databaseChoices, id: \.scalarName) { name in Text(name).tag(name.scalarName) }
                    }
                    .labelsHidden().fixedSize()
                }
                SQLServerFormRow(label: "Default language") {
                    TextField("The server’s", text: Binding(get: { editor.draft.defaultLanguage ?? "" }, set: { editor.draft.defaultLanguage = $0 }))
                        .textFieldStyle(.roundedBorder).frame(width: 200)
                }
                SQLServerFormRow(label: "Credential") {
                    Picker("Credential", selection: Binding(get: { editor.draft.credential ?? "" }, set: { editor.draft.credential = $0.isEmpty ? nil : $0 })) {
                        Text("None").tag("")
                        ForEach(editor.credentials, id: \.self) { name in Text(name).tag(name) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
    }

    private var kinds: [SQLServerLoginEditor.Kind] {
        editor.isAzure ? [.sqlLogin, .entra] : SQLServerLoginEditor.Kind.allCases
    }

    /// The databases a login can start in, with its own among them (`databaseChoices`).
    private var databaseChoices: [String] {
        editor.connection.databaseChoices((editor.connection.databases ?? []).map(\.name), keeping: editor.draft.defaultDatabase)
    }

    // MARK: Server roles

    private var serverRoles: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("The server roles the login is a member of. Everyone is in public.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            SQLServerNameChecklist(names: editor.serverRoles.map(\.name), chosen: $editor.draft.serverRoles, locked: ["public"], height: 270,
                                   empty: "Reading the server roles…")
        }
    }

    // MARK: User mapping

    private var userMapping: some View {
        HStack(alignment: .top, spacing: 10) {
            // By the names' scalars: of two that differ only in how an accent is written, each is a row of its own.
            List(editor.databases, id: \.scalarName,
                 selection: $editor.mappingDatabaseName) { database in
                HStack(spacing: 6) {
                    Image(systemName: editor.isMapped(database) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(editor.isMapped(database) ? Theme.accent : Theme.textTertiary)
                        .accessibilityLabel(editor.isMapped(database) ? "Mapped" : "Not mapped")
                    Text(database).font(.db(12))
                }
                .tag(database.scalarName)
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(width: 200)
            VStack(alignment: .leading, spacing: 8) {
                if let mapping = editor.mapping {
                    Toggle("Map the login into \(mapping.wrappedValue.database)", isOn: Binding(get: { mapping.wrappedValue.user != nil },
                                                                                            set: { editor.setMapped($0) }))
                        .toggleStyle(.checkbox).font(.db(12, .medium))
                    if mapping.wrappedValue.user != nil {
                        SQLServerFormRow(label: "User", width: 100) {
                            TextField("User", text: Binding(get: { mapping.wrappedValue.user ?? "" }, set: { mapping.wrappedValue.user = $0 }))
                                .textFieldStyle(.roundedBorder)
                        }
                        SQLServerFormRow(label: "Default schema", width: 100) {
                            TextField("dbo", text: Binding(get: { mapping.wrappedValue.defaultSchema ?? "" },
                                                           set: { mapping.wrappedValue.defaultSchema = $0.isEmpty ? nil : $0 }))
                                .textFieldStyle(.roundedBorder)
                        }
                        Text("Roles in \(mapping.wrappedValue.database)").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                        SQLServerNameChecklist(names: editor.databaseRoles[mapping.wrappedValue.database.scalarName] ?? [],
                                               chosen: Binding(get: { mapping.wrappedValue.roles }, set: { mapping.wrappedValue.roles = $0 }),
                                               locked: ["public"], height: 130, empty: "Reading the database’s roles…")
                    }
                    if mapping.wrappedValue.guestEnabled {
                        Label("Guest may connect to \(mapping.wrappedValue.database), so the login can open it even without a user.", systemImage: "info.circle")
                            .font(.db(11)).foregroundStyle(Theme.textSecondary)
                    }
                } else if editor.loadingMapping {
                    ProgressView("Reading the database’s users…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let problem = editor.mappingProblem {
                    Text(problem).font(.db(12)).foregroundStyle(Theme.danger)
                } else {
                    EmptyStateView(symbol: "cylinder.split.1x2", title: "Choose a Database",
                                   message: "Its user for this login, the user’s default schema and roles show here. Each database is read when you choose it.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    // MARK: Securables

    private var securables: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let note = editor.securablesNote, editor.permissionRows.isEmpty {
                Text(note).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Text("Server permissions: granted, granted with the right to grant them on, or denied.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    RelationalSearchField(text: $editor.permissionSearch, placeholder: "Search", width: 150)
                }
                SQLServerPermissionGrid(rows: editor.permissionRows, cells: $editor.permissionCells, effective: editor.effective,
                                        grantors: Dictionary(editor.serverPermissions.compactMap { p in p.grantor.map { (p.permission, $0) } },
                                                             uniquingKeysWith: { first, _ in first }),
                                        isEditable: !editor.connection.isReadOnly, search: editor.permissionSearch)
            }
        }
    }

    // MARK: Status

    private var status: some View {
        VStack(alignment: .leading, spacing: 10) {
            SQLServerFormRow(label: "May connect") {
                Picker("May connect", selection: Binding(get: { editor.draft.connectPermission ?? .grant }, set: { editor.draft.connectPermission = $0 })) {
                    Text("Granted").tag(SQLServerPermissionState.grant)
                    Text("Denied").tag(SQLServerPermissionState.deny)
                }
                .labelsHidden().pickerStyle(.radioGroup).horizontalRadioGroupLayout()
                .disabled(editor.isAzure)
            }
            SQLServerFormRow(label: "Login") {
                Picker("Login", selection: $editor.draft.isEnabled) {
                    Text("Enabled").tag(true)
                    Text("Disabled").tag(false)
                }
                .labelsHidden().pickerStyle(.radioGroup).horizontalRadioGroupLayout()
            }
            if let existing = editor.existing, existing.kind == .sqlLogin, !editor.isAzure {
                SQLServerFormRow(label: "Locked out") {
                    Toggle("Locked out after too many wrong passwords", isOn: Binding(get: { existing.isLocked && !editor.draft.unlocks },
                                                                                     set: { editor.draft.unlocks = !$0 && existing.isLocked }))
                        .toggleStyle(.checkbox)
                        .disabled(!existing.isLocked)
                        .help(existing.isLocked ? "Clear it to unlock the login" : "SQL Server locks a login out; it can only be unlocked here")
                }
                facts(existing)
            }
        }
    }

    private func facts(_ login: SQLServerLogin) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let set = login.passwordLastSet { SQLServerFactRow(label: "Password last set", value: SQLServerAdminText.when(set)) }
            if let days = login.daysUntilExpiration, login.checksExpiration { SQLServerFactRow(label: "Expires in", value: "\(days) days") }
            if let count = login.badPasswordCount, count > 0 { SQLServerFactRow(label: "Wrong passwords", value: String(count)) }
            if login.isExpired { SQLServerFactRow(label: "Password", value: "Expired") }
            if let created = login.created { SQLServerFactRow(label: "Created", value: SQLServerAdminText.when(created)) }
        }
    }
}
