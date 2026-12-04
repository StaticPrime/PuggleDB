import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Security tab of a SQL Server connection: its logins (with the login sheet), server roles, credentials and
/// audits (with their records). On Azure SQL Database the logins are `master`'s, and credentials and audits live
/// elsewhere (in each database, and in Azure), which the panes say.
@Observable
final class SQLServerSecurityModel: SQLServerAdminTool {
    enum Pane: String, CaseIterable, Identifiable {
        case logins = "Logins"
        case serverRoles = "Server Roles"
        case credentials = "Credentials"
        case audits = "Audits"
        var id: Self { self }
    }

    static let identity = "sqlserver.security"

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var pane: Pane = .logins
    var notice: (text: String, isError: Bool)?
    private(set) var isLoading = false
    private(set) var problems: [Pane: String] = [:]
    private(set) var loaded: Set<Pane> = []
    // Logins
    private(set) var logins: [SQLServerLogin] = []
    var showsSystemLogins = false
    var loginSearch = ""
    var selectedLogins: Set<String> = []
    /// The columns the lists are sorted by, the first first; none keeps the server's order.
    var loginOrder: [KeyPathComparator<SQLServerLogin>] = []
    var serverRoleOrder: [KeyPathComparator<SQLServerServerRole>] = []
    var credentialOrder: [KeyPathComparator<SQLServerCredential>] = []
    var auditOrder: [KeyPathComparator<SQLServerAudit>] = []
    var recordOrder: [KeyPathComparator<SQLServerAuditRecord>] = []
    // Server roles
    private(set) var serverRoles: [SQLServerServerRole] = []
    var selectedRole: String?
    // Credentials
    private(set) var credentials: [SQLServerCredential] = []
    var selectedCredential: String?
    // Audits
    private(set) var audits: [SQLServerAudit] = []
    private(set) var specifications: [SQLServerAuditSpecification] = []
    var selectedAudit: String? { didSet { if selectedAudit != oldValue { records = []; recordsProblem = nil } } }
    private(set) var records: [SQLServerAuditRecord] = []
    private(set) var recordsProblem: String?
    private(set) var isReadingRecords = false

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { "Security" }
    var tabSymbol: String { "person.badge.key" }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerSecurityView(model: self)) }

    func refresh() { load(pane) }

    func close() {}

    func show(_ pane: Pane) {
        self.pane = pane
        if !loaded.contains(pane) { load(pane) }
    }

    /// Why a pane has nothing to show on this server, or nil.
    func unavailableReason(_ pane: Pane) -> String? {
        guard let server else { return nil }
        switch pane {
        case .logins: return nil
        case .serverRoles: return nil
        case .credentials: return server.isAzureSQLDatabase ? "Azure SQL Database keeps credentials in each database, as database scoped credentials." : nil
        case .audits: return SQLServerSecurity.auditUnavailableReason(server: server)
        }
    }

    func load(_ pane: Pane) {
        guard let session else {
            problems[pane] = sqlServerNotConnected
            return
        }
        guard unavailableReason(pane) == nil else { return }
        isLoading = true
        Task {
            defer { isLoading = false }
            do {
                switch pane {
                case .logins:
                    logins = try await SQLServerSecurity.logins(session: session)
                    selectedLogins = selectedLogins.intersection(Set(logins.map(\.name)))
                    if serverRoles.isEmpty { serverRoles = (try? await SQLServerSecurity.serverRoles(session: session)) ?? [] }
                case .serverRoles:
                    serverRoles = try await SQLServerSecurity.serverRoles(session: session)
                    if logins.isEmpty { logins = (try? await SQLServerSecurity.logins(session: session)) ?? [] }
                case .credentials:
                    credentials = try await SQLServerSecurity.credentials(session: session)
                case .audits:
                    audits = try await SQLServerSecurity.audits(session: session)
                    specifications = (try? await SQLServerSecurity.serverAuditSpecifications(session: session)) ?? []
                }
                loaded.insert(pane)
                problems[pane] = nil
            } catch {
                if !connection.noteFailure(error) { problems[pane] = SQLServerAdminText.message(error) }
            }
        }
    }

    // MARK: Logins

    var shownLogins: [SQLServerLogin] {
        let text = loginSearch.trimmingCharacters(in: .whitespaces)
        return logins.filter { login in
            if !showsSystemLogins, login.isSystem { return false }
            guard !text.isEmpty else { return true }
            return login.name.localizedCaseInsensitiveContains(text) || login.kind.displayName.localizedCaseInsensitiveContains(text)
                || login.serverRoles.contains { $0.localizedCaseInsensitiveContains(text) }
        }
        .sorted(using: loginOrder)
    }

    var selectedLogin: SQLServerLogin? {
        guard selectedLogins.count == 1, let name = selectedLogins.first else { return nil }
        return logins.first { $0.name == name }
    }

    /// New Login… or a login's Edit…: the login sheet.
    func editLogin(_ login: SQLServerLogin?) {
        let editor = SQLServerLoginEditor(connection: connection, existing: login)
        editor.onDone = { [weak self] in
            self?.notice = (login == nil ? "The login was created." : "The login was changed.", false)
            self?.load(.logins)
            self?.noteCatalogChange(database: nil)
        }
        editor.present(over: hostWindow)
    }

    /// Drop Login…: DROP LOGIN, saying that its database users stay.
    func dropLogins() {
        let chosen = logins.filter { selectedLogins.contains($0.name) }
        guard !chosen.isEmpty else { return }
        let review = SQLServerChangeReview(title: chosen.count == 1 ? "Drop the login “\(chosen[0].name)”?" : "Drop \(chosen.count) logins?",
                                           message: "Their database users stay, without a login: map them to another login, or drop them, from Users and Roles.",
                                           actionTitle: chosen.count == 1 ? "Drop Login" : "Drop Logins", isDestructive: true,
                                           risk: chosen.count > 1 ? .bulk : .delete, connection: connection, changes: chosen.map(SQLServerSecurity.dropLogin))
        review.onDone = { [weak self] _ in
            self?.notice = (chosen.count == 1 ? "The login was dropped." : "The logins were dropped.", false)
            self?.load(.logins)
            self?.noteCatalogChange(database: nil)
        }
        review.present(over: hostWindow)
    }

    /// Enable or Disable: ALTER LOGIN … ENABLE or DISABLE.
    func setEnabled(_ login: SQLServerLogin, _ enabled: Bool) {
        guard let server else { return }
        var draft = SQLServerLoginDraft(login)
        draft.isEnabled = enabled
        let review = SQLServerChangeReview(title: enabled ? "Enable the login “\(login.name)”?" : "Disable the login “\(login.name)”?",
                                           message: enabled ? "It can sign in again." : "It can’t sign in until it’s enabled again; sessions it has open stay.",
                                           actionTitle: enabled ? "Enable" : "Disable", connection: connection,
                                           changes: [SQLServerSecurity.alterLogin(login, to: draft, server: server)])
        review.onDone = { [weak self] _ in self?.load(.logins) }
        review.present(over: hostWindow)
    }

    /// Unlock: a locked-out login may sign in again.
    func unlock(_ login: SQLServerLogin) {
        guard let server else { return }
        var draft = SQLServerLoginDraft(login)
        draft.unlocks = true
        let review = SQLServerChangeReview(title: "Unlock the login “\(login.name)”?",
                                           message: "SQL Server locked it out after too many wrong passwords. Unlocking it lets it sign in again.",
                                           actionTitle: "Unlock", connection: connection, changes: [SQLServerSecurity.alterLogin(login, to: draft, server: server)])
        review.onDone = { [weak self] _ in self?.load(.logins) }
        review.present(over: hostWindow)
    }

    // MARK: Server roles

    var selectedServerRole: SQLServerServerRole? { serverRoles.first { $0.name == selectedRole } }

    func editServerRole(_ role: SQLServerServerRole?) {
        let logins = logins.filter { !$0.isSystem }.map(\.name)
        let roles = serverRoles.filter { !$0.isFixed && $0.name != "public" }.map(\.name)
        SQLServerSheets.present(role == nil ? "New Server Role" : "Edit Server Role", over: hostWindow) { close in
            SQLServerServerRoleSheet(connection: connection, existing: role, logins: logins, roles: roles, window: hostWindow, close: close) { [weak self] in
                self?.notice = (role == nil ? "The server role was created." : "The server role was changed.", false)
                self?.load(.serverRoles)
                self?.noteCatalogChange(database: nil)
            }
        }
    }

    func dropServerRole(_ role: SQLServerServerRole) {
        let review = SQLServerChangeReview(title: "Drop the server role “\(role.name)”?",
                                           message: role.members.isEmpty ? "" : "Its \(SQLServerAdminText.plural(role.members.count, "member")) are taken out of it first.",
                                           actionTitle: "Drop Role", isDestructive: true, risk: .delete, connection: connection,
                                           changes: [SQLServerSecurity.dropServerRole(role)])
        review.onDone = { [weak self] _ in
            self?.load(.serverRoles)
            self?.noteCatalogChange(database: nil)
        }
        review.present(over: hostWindow)
    }

    // MARK: Credentials

    var selectedCredentialItem: SQLServerCredential? { credentials.first { $0.id == selectedCredential } }

    func editCredential(_ credential: SQLServerCredential?) {
        SQLServerSheets.present(credential == nil ? "New Credential" : "Edit Credential", over: hostWindow) { close in
            SQLServerCredentialSheet(connection: connection, existing: credential, database: nil, window: hostWindow, close: close) { [weak self] in
                self?.load(.credentials)
                self?.noteCatalogChange(database: nil)
            }
        }
    }

    func dropCredential(_ credential: SQLServerCredential) {
        let review = SQLServerChangeReview(title: "Drop the credential “\(credential.name)”?",
                                           message: "Logins, proxies and linked servers that use it stop working until they’re given another.",
                                           actionTitle: "Drop Credential", isDestructive: true, risk: .delete, connection: connection,
                                           changes: [SQLServerSecurity.dropCredential(named: credential.name)])
        review.onDone = { [weak self] _ in
            self?.load(.credentials)
            self?.noteCatalogChange(database: nil)
        }
        review.present(over: hostWindow)
    }

    // MARK: Audits

    var selectedAuditItem: SQLServerAudit? { audits.first { $0.name == selectedAudit } }

    func editAudit(_ audit: SQLServerAudit?) {
        SQLServerSheets.present(audit == nil ? "New Audit" : "Edit Audit", over: hostWindow) { close in
            SQLServerAuditSheet(connection: connection, existing: audit, window: hostWindow, close: close) { [weak self] in
                self?.load(.audits)
                self?.noteCatalogChange(database: nil)
            }
        }
    }

    /// Turns an audit on or off.
    func setEnabled(_ audit: SQLServerAudit, _ enabled: Bool) {
        var edited = audit
        edited.isEnabled = enabled
        let review = SQLServerChangeReview(title: enabled ? "Turn on the audit “\(audit.name)”?" : "Turn off the audit “\(audit.name)”?",
                                           message: enabled ? "It records the events its specifications name." : "It stops recording until it’s turned on again.",
                                           actionTitle: enabled ? "Turn On" : "Turn Off", connection: connection,
                                           changes: [SQLServerSecurity.alterAudit(audit, to: edited)])
        review.onDone = { [weak self] _ in self?.load(.audits) }
        review.present(over: hostWindow)
    }

    func dropAudit(_ audit: SQLServerAudit) {
        let review = SQLServerChangeReview(title: "Drop the audit “\(audit.name)”?", message: "The records it wrote stay where they are.",
                                           actionTitle: "Drop Audit", isDestructive: true, risk: .delete, connection: connection,
                                           changes: [SQLServerSecurity.dropAudit(audit)])
        review.onDone = { [weak self] _ in
            self?.load(.audits)
            self?.noteCatalogChange(database: nil)
        }
        review.present(over: hostWindow)
    }

    /// Reads the selected audit's latest records.
    func readRecords() {
        guard let audit = selectedAuditItem, let session else { return }
        isReadingRecords = true
        Task {
            defer { isReadingRecords = false }
            do {
                records = try await SQLServerSecurity.auditRecords(of: audit, query: SQLServerAuditLogQuery(limit: 500), session: session)
                recordsProblem = nil
            } catch {
                recordsProblem = SQLServerAdminText.message(error)
            }
        }
    }
}

/// The Security tab's view.
struct SQLServerSecurityView: View {
    @Bindable var model: SQLServerSecurityModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), tool: "Security") {
                Picker("Show", selection: Binding(get: { model.pane }, set: { model.show($0) })) {
                    ForEach(SQLServerSecurityModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .accessibilityLabel("Security pane")
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let reason = model.unavailableReason(model.pane) {
                SQLServerUnavailableView(symbol: "lock.shield", title: "Not on This Server", reason: reason)
            } else {
                switch model.pane {
                case .logins: logins
                case .serverRoles: serverRoles
                case .credentials: credentials
                case .audits: audits
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.show(model.pane) }
    }

    private var readOnly: Bool { model.isReadOnly }

    // MARK: Logins

    private var logins: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Toggle("SQL Server’s own", isOn: $model.showsSystemLogins).help("Show the logins SQL Server makes for itself")
                RelationalSearchField(text: $model.loginSearch, placeholder: "Search logins", width: 170)
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the logins again") { model.load(.logins) }
                BarDivider()
                BarButton(title: "New Login…", symbol: "plus", help: "Make a login", isDisabled: readOnly) { model.editLogin(nil) }
                BarButton(title: "Edit…", symbol: "pencil", help: "Change the selected login", isDisabled: model.selectedLogin == nil) {
                    model.editLogin(model.selectedLogin)
                }
                BarButton(title: "Drop…", symbol: "trash", help: "Drop the selected logins", isDisabled: model.selectedLogins.isEmpty || readOnly) {
                    model.dropLogins()
                }
            }
            Divider()
            Table(model.shownLogins, selection: $model.selectedLogins, sortOrder: $model.loginOrder) {
                TableColumn("Name", value: \.name) { login in
                    HStack(spacing: 5) {
                        Image(systemName: symbol(login.kind)).foregroundStyle(Theme.accent).frame(width: 15)
                        Text(login.name).font(.db(12, .medium)).lineLimit(1)
                    }
                }
                .width(min: 120, ideal: 190)
                TableColumn("Signs In With", value: \.kindText) { login in Text(login.kind.displayName).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 80, ideal: 130)
                TableColumn("Status", value: \.statusText) { login in loginStatus(login) }
                    .width(min: 70, ideal: 110)
                TableColumn("Server Roles", value: \.serverRolesText) { login in
                    Text(login.serverRoles.joined(separator: ", ")).foregroundStyle(login.serverRoles.contains("sysadmin") ? Theme.warning : Theme.textSecondary)
                        .lineLimit(1).help(login.serverRoles.joined(separator: ", "))
                }
                .width(min: 80, ideal: 160)
                TableColumn("Default Database", value: \.defaultDatabaseText) { login in Text(login.defaultDatabase ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 70, ideal: 110)
                TableColumn("Policy", value: \.policyText) { login in
                    Text(login.policyText)
                        .foregroundStyle(Theme.textSecondary)
                }
                .width(min: 50, ideal: 90)
                TableColumn("Created", value: \.createdOrNever) { login in Text(SQLServerAdminText.when(login.created)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 60, ideal: 110)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: String.self) { names in
                if let login = model.logins.first(where: { names.contains($0.name) }) {
                    Button("Edit…") { model.editLogin(login) }
                    if login.isDisabled {
                        Button("Enable") { model.setEnabled(login, true) }.disabled(readOnly)
                    } else {
                        Button("Disable") { model.setEnabled(login, false) }.disabled(readOnly)
                    }
                    if login.isLocked { Button("Unlock…") { model.unlock(login) }.disabled(readOnly) }
                    Button("Privileges") { model.windowController?.openPrivileges(of: .login(login.name)) }.disabled(model.connection.isAzureSQLDatabase)
                    Divider()
                    Button(names.count == 1 ? "Drop Login…" : "Drop \(names.count) Logins…") {
                        model.selectedLogins = names
                        model.dropLogins()
                    }
                    .disabled(readOnly)
                }
            } primaryAction: { names in
                if let login = model.logins.first(where: { names.contains($0.name) }) { model.editLogin(login) }
            }
            .overlay {
                SQLServerLoadOverlay(isLoading: model.isLoading && !model.loaded.contains(.logins), isEmpty: model.shownLogins.isEmpty,
                                     problem: model.problems[.logins], emptySymbol: "person.crop.circle", emptyTitle: "No Logins",
                                     emptyMessage: "No login matches the search.")
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text("\(model.shownLogins.count) of \(SQLServerAdminText.plural(model.logins.count, "login"))")
                let disabled = model.logins.filter(\.isDisabled).count
                if disabled > 0 { Text("· \(disabled) disabled").foregroundStyle(Theme.textTertiary) }
                let locked = model.logins.filter(\.isLocked).count
                if locked > 0 { Label("\(locked) locked out", systemImage: "lock.fill").foregroundStyle(Theme.warning) }
                Spacer()
                Text("Double-click a login to edit it.").foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private func symbol(_ kind: SQLServerLoginKind) -> String {
        switch kind {
        case .sqlLogin: "person.crop.circle"
        case .windowsUser: "person.crop.square"
        case .windowsGroup, .entraGroup: "person.3"
        case .entraUser: "person.crop.circle.badge.checkmark"
        case .certificate: "checkmark.seal"
        case .asymmetricKey: "key"
        }
    }

    private func loginStatus(_ login: SQLServerLogin) -> some View {
        HStack(spacing: 4) {
            if login.isLocked {
                RelationalBadge(text: "Locked out", color: Theme.danger, symbol: "lock.fill")
            } else if login.isDisabled {
                RelationalBadge(text: "Disabled", color: Theme.textSecondary)
            } else if login.connectPermission == .deny {
                RelationalBadge(text: "Can’t connect", color: Theme.warning)
            } else if login.isExpired {
                RelationalBadge(text: "Expired", color: Theme.warning)
            } else if !login.kind.canConnect {
                Text("For signing code").foregroundStyle(Theme.textTertiary)
            } else {
                Text("Enabled").foregroundStyle(Theme.textSecondary)
            }
        }
    }

    // MARK: Server roles

    private var serverRoles: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the server roles again") { model.load(.serverRoles) }
                BarDivider()
                BarButton(title: "New Role…", symbol: "plus", help: "Make a server role",
                          isDisabled: readOnly || model.server.flatMap(SQLServerSecurity.serverRoleUnavailableReason(server:)) != nil) { model.editServerRole(nil) }
                BarButton(title: "Edit…", symbol: "pencil", help: "Change the selected role’s members", isDisabled: model.selectedServerRole == nil) {
                    model.editServerRole(model.selectedServerRole)
                }
                BarButton(title: "Drop…", symbol: "trash", help: "Drop the selected role",
                          isDisabled: model.selectedServerRole.map { $0.isFixed || readOnly } ?? true) {
                    if let role = model.selectedServerRole { model.dropServerRole(role) }
                }
            }
            Divider()
            Table(model.serverRoles.sorted(using: model.serverRoleOrder), selection: $model.selectedRole, sortOrder: $model.serverRoleOrder) {
                TableColumn("Role", value: \.name) { role in
                    HStack(spacing: 5) {
                        Image(systemName: role.isFixed ? "shield" : "person.2").foregroundStyle(Theme.accent).frame(width: 15)
                        Text(role.name).font(.db(12, .medium))
                        if role.isFixed { RelationalBadge(text: "SQL Server’s", color: Theme.textSecondary) }
                    }
                }
                .width(min: 150, ideal: 230)
                TableColumn("Members", value: \.membersText) { role in
                    Text(role.members.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1).help(role.members.joined(separator: "\n"))
                }
                TableColumn("Owner", value: \.ownerText) { role in Text(role.owner ?? "").foregroundStyle(Theme.textSecondary) }
                    .width(min: 60, ideal: 90)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: String.self) { names in
                if let role = model.serverRoles.first(where: { names.contains($0.name) }) {
                    Button("Edit…") { model.editServerRole(role) }
                    Button("Drop Role…") { model.dropServerRole(role) }.disabled(role.isFixed || readOnly)
                }
            } primaryAction: { names in
                if let role = model.serverRoles.first(where: { names.contains($0.name) }) { model.editServerRole(role) }
            }
            .overlay {
                SQLServerLoadOverlay(isLoading: model.isLoading && !model.loaded.contains(.serverRoles), isEmpty: model.serverRoles.isEmpty,
                                     problem: model.problems[.serverRoles], emptySymbol: "person.2", emptyTitle: "No Server Roles", emptyMessage: "")
            }
        }
    }

    // MARK: Credentials

    private var credentials: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Text("The secrets themselves are never readable.").foregroundStyle(Theme.textTertiary)
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the credentials again") { model.load(.credentials) }
                BarDivider()
                BarButton(title: "New Credential…", symbol: "plus", help: "Make a credential", isDisabled: readOnly) { model.editCredential(nil) }
                BarButton(title: "Edit…", symbol: "pencil", help: "Change the selected credential’s identity or secret",
                          isDisabled: model.selectedCredentialItem == nil || readOnly) { model.editCredential(model.selectedCredentialItem) }
                BarButton(title: "Drop…", symbol: "trash", help: "Drop the selected credential", isDisabled: model.selectedCredentialItem == nil || readOnly) {
                    if let credential = model.selectedCredentialItem { model.dropCredential(credential) }
                }
            }
            Divider()
            Table(model.credentials.sorted(using: model.credentialOrder), selection: $model.selectedCredential, sortOrder: $model.credentialOrder) {
                TableColumn("Name", value: \.name) { credential in Text(credential.name).font(.db(12, .medium)).lineLimit(1) }
                    .width(min: 150, ideal: 260)
                TableColumn("Identity", value: \.identity) { credential in Text(credential.identity).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                TableColumn("Provider", value: \.providerText) { credential in Text(credential.provider ?? "").foregroundStyle(Theme.textSecondary) }
                    .width(min: 60, ideal: 90)
                TableColumn("Changed", value: \.modifiedOrNever) { credential in Text(SQLServerAdminText.when(credential.modified)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 60, ideal: 110)
            }
            .font(.db(12))
            .overlay {
                SQLServerLoadOverlay(isLoading: model.isLoading && !model.loaded.contains(.credentials), isEmpty: model.credentials.isEmpty,
                                     problem: model.problems[.credentials], emptySymbol: "key", emptyTitle: "No Credentials",
                                     emptyMessage: "Credentials hold an identity and secret for backups to a URL, proxies and linked servers.")
            }
        }
    }

    // MARK: Audits

    private var audits: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the audits again") { model.load(.audits) }
                BarDivider()
                BarButton(title: "New Audit…", symbol: "plus", help: "Make an audit", isDisabled: readOnly) { model.editAudit(nil) }
                BarButton(title: "Edit…", symbol: "pencil", help: "Change the selected audit", isDisabled: model.selectedAuditItem == nil || readOnly) {
                    model.editAudit(model.selectedAuditItem)
                }
                if let audit = model.selectedAuditItem {
                    BarButton(title: audit.isEnabled ? "Turn Off" : "Turn On", symbol: audit.isEnabled ? "pause.circle" : "play.circle",
                              help: audit.isEnabled ? "Stop recording" : "Start recording", isDisabled: readOnly) { model.setEnabled(audit, !audit.isEnabled) }
                }
                BarButton(title: "Drop…", symbol: "trash", help: "Drop the selected audit", isDisabled: model.selectedAuditItem == nil || readOnly) {
                    if let audit = model.selectedAuditItem { model.dropAudit(audit) }
                }
            }
            Divider()
            VSplitView {
                Table(model.audits.sorted(using: model.auditOrder), selection: $model.selectedAudit, sortOrder: $model.auditOrder) {
                    TableColumn("Audit", value: \.name) { audit in Text(audit.name).font(.db(12, .medium)) }
                        .width(min: 120, ideal: 180)
                    TableColumn("State", value: \.stateText) { audit in
                        Label(audit.isEnabled ? "On" : "Off", systemImage: audit.isEnabled ? "record.circle" : "stop.circle")
                            .foregroundStyle(audit.isEnabled ? Theme.success : Theme.textSecondary)
                    }
                    .width(min: 50, ideal: 70)
                    TableColumn("Records Go To", value: \.destinationText) { audit in Text(audit.destination.displayName).foregroundStyle(Theme.textSecondary) }
                        .width(min: 80, ideal: 120)
                    TableColumn("Status", value: \.statusText) { audit in Text(audit.status ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                        .width(min: 60, ideal: 110)
                    TableColumn("File", value: \.fileText) { audit in
                        Text(audit.currentFile ?? "").font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                .font(.db(12))
                .frame(minHeight: 120, idealHeight: 200)
                .overlay {
                    SQLServerLoadOverlay(isLoading: model.isLoading && !model.loaded.contains(.audits), isEmpty: model.audits.isEmpty,
                                         problem: model.problems[.audits], emptySymbol: "list.bullet.clipboard", emptyTitle: "No Audits",
                                         emptyMessage: "An audit records who did what: sign-ins, permission changes, reads and writes of chosen objects.")
                }
                auditDetail.frame(minHeight: 140, idealHeight: 260)
            }
        }
    }

    @ViewBuilder private var auditDetail: some View {
        if let audit = model.selectedAuditItem {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("\(audit.name)’s records").font(.db(12.5, .semibold))
                    let specs = model.specifications.filter { $0.audit == audit.name }
                    if !specs.isEmpty {
                        Text("Server specifications: " + specs.map { "\($0.name) (\($0.actions.map(\.name).joined(separator: ", ")))" }.joined(separator: "; "))
                            .font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    Spacer()
                    if model.isReadingRecords { ProgressView().controlSize(.small) }
                    Button("Read Records") { model.readRecords() }
                }
                if let problem = model.recordsProblem {
                    Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger)
                }
                Table(model.records.sorted(using: model.recordOrder), sortOrder: $model.recordOrder) {
                    TableColumn("When", value: \.time) { record in Text(SQLServerAdminText.when(record.time)).monospacedDigit() }.width(min: 70, ideal: 120)
                    TableColumn("Action", value: \.actionText) { record in Text(record.action ?? record.actionID).lineLimit(1) }.width(min: 60, ideal: 120)
                    TableColumn("") { record in
                        Image(systemName: record.succeeded ? "checkmark" : "xmark").foregroundStyle(record.succeeded ? Theme.success : Theme.danger)
                            .accessibilityLabel(record.succeeded ? "Succeeded" : "Failed")
                    }
                    .width(20)
                    TableColumn("Who", value: \.whoText) { record in Text(record.serverPrincipal ?? "").lineLimit(1) }.width(min: 60, ideal: 100)
                    TableColumn("Object", value: \.objectText) { record in
                        Text([record.database, record.schema, record.object].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "."))
                            .font(.code(11)).lineLimit(1)
                    }
                    .width(min: 60, ideal: 130)
                    TableColumn("Statement", value: \.statementText) { record in
                        Text(SQLServerAdminText.oneLine(record.statement)).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                            .help(record.statement ?? "")
                    }
                }
                .font(.db(11.5))
            }
            .padding(10)
        } else {
            EmptyStateView(symbol: "list.bullet.clipboard", title: "Select an Audit", message: "Its specifications and latest records show here.")
        }
    }
}

// MARK: What the columns sort by

/// What the lists' columns show, which a click on their header sorts by.
fileprivate extension SQLServerLogin {
    var kindText: String { kind.displayName }
    var statusText: String {
        if isLocked { return "Locked out" }
        if isDisabled { return "Disabled" }
        if connectPermission == .deny { return "Can’t connect" }
        if isExpired { return "Expired" }
        return kind.canConnect ? "Enabled" : "For signing code"
    }
    var serverRolesText: String { serverRoles.joined(separator: ", ") }
    var defaultDatabaseText: String { defaultDatabase ?? "" }
    var policyText: String { kind == .sqlLogin ? (checksPolicy ? (checksExpiration ? "Policy, expiry" : "Policy") : "None") : "" }
    var createdOrNever: Date { created ?? .distantPast }
}

fileprivate extension SQLServerServerRole {
    var membersText: String { members.joined(separator: ", ") }
    var ownerText: String { owner ?? "" }
}

fileprivate extension SQLServerCredential {
    var providerText: String { provider ?? "" }
    var modifiedOrNever: Date { modified ?? .distantPast }
}

fileprivate extension SQLServerAudit {
    var stateText: String { isEnabled ? "On" : "Off" }
    var destinationText: String { destination.displayName }
    var statusText: String { status ?? "" }
    var fileText: String { currentFile ?? "" }
}

fileprivate extension SQLServerAuditRecord {
    var actionText: String { action ?? actionID }
    var whoText: String { serverPrincipal ?? "" }
    var objectText: String { [database, schema, object].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ".") }
    var statementText: String { SQLServerAdminText.oneLine(statement) }
}
