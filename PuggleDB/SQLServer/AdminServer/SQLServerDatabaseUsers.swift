import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Users and Roles tab of a database: its users (with their logins, orphaned ones marked), database roles,
/// application roles and schemas, each with sheets to make, change and drop them that show their T-SQL.
@Observable
final class SQLServerDatabaseUsersModel: SQLServerAdminTool {
    enum Pane: String, CaseIterable, Identifiable {
        case users = "Users"
        case roles = "Roles"
        case applicationRoles = "Application Roles"
        case schemas = "Schemas"
        var id: Self { self }
    }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var pane: Pane = .users
    private(set) var users: [SQLServerDatabaseUser] = []
    private(set) var roles: [SQLServerDatabaseRole] = []
    private(set) var applicationRoles: [SQLServerApplicationRole] = []
    private(set) var schemas: [SQLServerSecuritySchema] = []
    /// The server's logins, for mapping users (none on Azure SQL Database, whose logins are in master).
    private(set) var logins: [String] = []
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var problem: String?
    var notice: (text: String, isError: Bool)?
    var showsSystem = false
    var search = ""
    var selectedUser: String?
    var selectedRole: String?
    var selectedApplicationRole: String?
    var selectedSchema: String?
    /// The columns the lists are sorted by, the first first; none keeps the server's order.
    var userOrder: [KeyPathComparator<SQLServerDatabaseUser>] = []
    var roleOrder: [KeyPathComparator<SQLServerDatabaseRole>] = []
    var applicationRoleOrder: [KeyPathComparator<SQLServerApplicationRole>] = []
    var schemaOrder: [KeyPathComparator<SQLServerSecuritySchema>] = []

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    static func identity(_ database: String) -> String { "sqlserver.users:" + database }

    var tabTitle: String { "Users and Roles" }
    var tabSymbol: String { "person.2.badge.key" }
    var tabIdentity: String? { Self.identity(database) }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerDatabaseUsersView(model: self)) }

    func refresh() { load() }

    func close() {}

    func show(_ pane: Pane) { self.pane = pane }

    func load() {
        guard let session else {
            problem = sqlServerNotConnected
            return
        }
        isLoading = true
        let database = database
        let azure = connection.isAzureSQLDatabase
        Task {
            defer { isLoading = false }
            do {
                async let users = SQLServerSecurity.users(in: database, session: session)
                async let roles = SQLServerSecurity.roles(in: database, session: session)
                async let applicationRoles = SQLServerSecurity.applicationRoles(in: database, session: session)
                async let schemas = SQLServerSecurity.schemas(in: database, session: session)
                (self.users, self.roles, self.applicationRoles, self.schemas) = try await (users, roles, applicationRoles, schemas)
                if !azure, logins.isEmpty {
                    logins = ((try? await SQLServerSecurity.logins(session: session)) ?? []).filter { !$0.isSystem }.map(\.name)
                }
                hasLoaded = true
                problem = nil
            } catch {
                if !connection.noteFailure(error) { problem = SQLServerAdminText.message(error) }
            }
        }
    }

    private func matches(_ texts: [String?]) -> Bool {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || texts.contains { $0?.localizedCaseInsensitiveContains(text) == true }
    }

    var shownUsers: [SQLServerDatabaseUser] {
        users.filter { (showsSystem || !$0.isSystem) && matches([$0.name, $0.login, $0.displayKind] + $0.roles) }.sorted(using: userOrder)
    }

    var shownRoles: [SQLServerDatabaseRole] {
        roles.filter { (showsSystem || !$0.isFixed) && matches([$0.name, $0.owner] + $0.members) }.sorted(using: roleOrder)
    }

    var shownApplicationRoles: [SQLServerApplicationRole] {
        applicationRoles.filter { matches([$0.name, $0.defaultSchema]) }.sorted(using: applicationRoleOrder)
    }

    var shownSchemas: [SQLServerSecuritySchema] {
        schemas.filter { (showsSystem || !$0.isBuiltIn) && matches([$0.name, $0.owner]) }.sorted(using: schemaOrder)
    }

    var orphanedCount: Int { users.filter(\.isOrphaned).count }

    var schemaNames: [String] { schemas.map(\.name) }

    var roleNames: [String] { roles.map(\.name) }

    /// Users and roles that can be a role's members.
    var principalNames: [String] { users.filter { !$0.isSystem || $0.name == "guest" }.map(\.name) + roles.filter { $0.name != "public" }.map(\.name) }

    private func done(_ text: String) -> () -> Void {
        { [weak self] in
            guard let self else { return }
            notice = (text, false)
            load()
            noteCatalogChange(database: database)
        }
    }

    // MARK: Users

    func editUser(_ user: SQLServerDatabaseUser?) {
        SQLServerSheets.present(user == nil ? "New User" : "Edit User", over: hostWindow) { close in
            SQLServerUserSheet(model: self, existing: user, close: close, onDone: done(user == nil ? "The user was created." : "The user was changed."))
        }
    }

    func dropUser(_ user: SQLServerDatabaseUser) {
        let review = SQLServerChangeReview(title: "Drop the user “\(user.name)” from \(database)?",
                                           message: user.ownedSchemas.isEmpty ? "Its login stays; it can no longer open \(database) through this user."
                                               : "The schemas it owns (\(user.ownedSchemas.joined(separator: ", "))) are given to dbo first.",
                                           actionTitle: "Drop User", isDestructive: true, risk: .delete, connection: connection,
                                           changes: [SQLServerSecurity.dropUser(user, in: database)])
        review.onDone = { [weak self] _ in self?.done("The user was dropped.")() }
        review.present(over: hostWindow)
    }

    // MARK: Roles

    func editRole(_ role: SQLServerDatabaseRole?) {
        SQLServerSheets.present(role == nil ? "New Role" : "Edit Role", over: hostWindow) { close in
            SQLServerRoleSheet(model: self, existing: role, close: close, onDone: done(role == nil ? "The role was created." : "The role was changed."))
        }
    }

    func dropRole(_ role: SQLServerDatabaseRole) {
        let review = SQLServerChangeReview(title: "Drop the role “\(role.name)” from \(database)?",
                                           message: "Its members are taken out of it and the schemas it owns are given to dbo first.", actionTitle: "Drop Role",
                                           isDestructive: true, risk: .delete, connection: connection, changes: [SQLServerSecurity.dropRole(role, in: database)])
        review.onDone = { [weak self] _ in self?.done("The role was dropped.")() }
        review.present(over: hostWindow)
    }

    // MARK: Application roles

    func editApplicationRole(_ role: SQLServerApplicationRole?) {
        SQLServerSheets.present(role == nil ? "New Application Role" : "Edit Application Role", over: hostWindow) { close in
            SQLServerApplicationRoleSheet(model: self, existing: role, close: close,
                                          onDone: done(role == nil ? "The application role was created." : "The application role was changed."))
        }
    }

    func dropApplicationRole(_ role: SQLServerApplicationRole) {
        let review = SQLServerChangeReview(title: "Drop the application role “\(role.name)”?", message: "Applications that turn it on can no longer.",
                                           actionTitle: "Drop Role", isDestructive: true, risk: .delete, connection: connection,
                                           changes: [SQLServerSecurity.dropApplicationRole(role, in: database)])
        review.onDone = { [weak self] _ in self?.done("The application role was dropped.")() }
        review.present(over: hostWindow)
    }

    // MARK: Schemas

    func editSchema(_ schema: SQLServerSecuritySchema?) {
        SQLServerSheets.present(schema == nil ? "New Schema" : "Change Owner", over: hostWindow) { close in
            SQLServerSchemaSheet(model: self, existing: schema, close: close,
                                 onDone: done(schema == nil ? "The schema was created." : "The schema’s owner was changed."))
        }
    }

    func dropSchema(_ schema: SQLServerSecuritySchema) {
        let review = SQLServerChangeReview(title: "Drop the schema “\(schema.name)”?",
                                           message: schema.objectCount > 0 ? "It holds \(SQLServerAdminText.plural(schema.objectCount, "object")): a schema must be empty to drop."
                                               : "It’s empty.",
                                           actionTitle: "Drop Schema", isDestructive: true, risk: .delete, connection: connection,
                                           changes: [SQLServerSecurity.dropSchema(named: schema.name, in: database)])
        review.onDone = { [weak self] _ in self?.done("The schema was dropped.")() }
        review.present(over: hostWindow)
    }
}

/// The Users and Roles tab's view.
struct SQLServerDatabaseUsersView: View {
    @Bindable var model: SQLServerDatabaseUsersModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), database: model.database, tool: "Users and Roles") {
                Picker("Show", selection: Binding(get: { model.pane }, set: { model.show($0) })) {
                    ForEach(SQLServerDatabaseUsersModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .accessibilityLabel("Users and Roles pane")
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            RelationalToolFilterBar {
                Toggle(model.pane == .schemas ? "Built-in schemas" : "SQL Server’s own", isOn: $model.showsSystem)
                RelationalSearchField(text: $model.search, placeholder: "Search", width: 170)
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read them again") { model.load() }
                BarDivider()
                actions
            }
            Divider()
            Group {
                switch model.pane {
                case .users: users
                case .roles: roles
                case .applicationRoles: applicationRoles
                case .schemas: schemas
                }
            }
            .overlay {
                SQLServerLoadOverlay(isLoading: model.isLoading && !model.hasLoaded, isEmpty: !model.hasLoaded, problem: model.problem,
                                     emptySymbol: "person.2", emptyTitle: "Nothing Read Yet", emptyMessage: "")
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(SQLServerAdminText.plural(model.users.filter { !$0.isSystem }.count, "user") + ", "
                     + SQLServerAdminText.plural(model.roles.filter { !$0.isFixed }.count, "role of its own", "roles of its own"))
                if model.orphanedCount > 0 {
                    Label("\(model.orphanedCount) without a login", systemImage: "person.crop.circle.badge.questionmark").foregroundStyle(Theme.warning)
                        .help("Orphaned users: their login was dropped, or the database came from another server. Edit one to map it to a login.")
                }
                Spacer()
            }
        }
        .background(Theme.surface)
        .onAppear { if !model.hasLoaded && !model.isLoading { model.load() } }
    }

    private var readOnly: Bool { model.isReadOnly }

    @ViewBuilder private var actions: some View {
        switch model.pane {
        case .users:
            let user = model.users.first { $0.name == model.selectedUser }
            BarButton(title: "New User…", symbol: "plus", help: "Make a user in \(model.database)", isDisabled: readOnly) { model.editUser(nil) }
            BarButton(title: "Edit…", symbol: "pencil", help: "Change the selected user", isDisabled: user == nil || user?.isSystem == true) { model.editUser(user) }
            BarButton(title: "Drop…", symbol: "trash", help: "Drop the selected user", isDisabled: user == nil || user?.isSystem == true || readOnly) {
                if let user { model.dropUser(user) }
            }
        case .roles:
            let role = model.roles.first { $0.name == model.selectedRole }
            BarButton(title: "New Role…", symbol: "plus", help: "Make a database role", isDisabled: readOnly) { model.editRole(nil) }
            BarButton(title: "Edit…", symbol: "pencil", help: "Change the selected role", isDisabled: role == nil) { model.editRole(role) }
            BarButton(title: "Drop…", symbol: "trash", help: "Drop the selected role", isDisabled: role == nil || role?.isFixed == true || readOnly) {
                if let role { model.dropRole(role) }
            }
        case .applicationRoles:
            let role = model.applicationRoles.first { $0.name == model.selectedApplicationRole }
            BarButton(title: "New Application Role…", symbol: "plus", help: "Make an application role", isDisabled: readOnly) { model.editApplicationRole(nil) }
            BarButton(title: "Edit…", symbol: "pencil", help: "Change the selected application role", isDisabled: role == nil) { model.editApplicationRole(role) }
            BarButton(title: "Drop…", symbol: "trash", help: "Drop the selected application role", isDisabled: role == nil || readOnly) {
                if let role { model.dropApplicationRole(role) }
            }
        case .schemas:
            let schema = model.schemas.first { $0.name == model.selectedSchema }
            BarButton(title: "New Schema…", symbol: "plus", help: "Make a schema", isDisabled: readOnly) { model.editSchema(nil) }
            BarButton(title: "Change Owner…", symbol: "person.crop.circle.badge.checkmark", help: "Give the selected schema to another user or role",
                      isDisabled: schema == nil || schema?.isBuiltIn == true || readOnly) { model.editSchema(schema) }
            BarButton(title: "Drop…", symbol: "trash", help: "Drop the selected schema", isDisabled: schema == nil || schema?.isBuiltIn == true || readOnly) {
                if let schema { model.dropSchema(schema) }
            }
        }
    }

    private var users: some View {
        Table(model.shownUsers, selection: $model.selectedUser, sortOrder: $model.userOrder) {
            TableColumn("User", value: \.name) { user in
                HStack(spacing: 5) {
                    Image(systemName: user.isOrphaned ? "person.crop.circle.badge.questionmark" : "person").foregroundStyle(user.isOrphaned ? Theme.warning : Theme.accent)
                        .frame(width: 15)
                    Text(user.name).font(.db(12, .medium)).lineLimit(1)
                    if user.isOrphaned { RelationalBadge(text: "No login", color: Theme.warning) }
                }
            }
            .width(min: 120, ideal: 170)
            TableColumn("Kind", value: \.displayKind) { user in Text(user.displayKind).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 90, ideal: 150)
            TableColumn("Login", value: \.loginText) { user in Text(user.login ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 110)
            TableColumn("Default Schema", value: \.defaultSchemaText) { user in Text(user.defaultSchema ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 100)
            TableColumn("Roles", value: \.rolesText) { user in
                Text(user.roles.joined(separator: ", ")).foregroundStyle(user.roles.contains("db_owner") ? Theme.warning : Theme.textSecondary).lineLimit(1)
                    .help(user.roles.joined(separator: ", "))
            }
            TableColumn("Owns", value: \.ownsText) { user in Text(user.ownedSchemas.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 90)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { names in
            if let user = model.users.first(where: { names.contains($0.name) }) {
                Button("Edit…") { model.editUser(user) }.disabled(user.isSystem)
                Button("Privileges") { model.windowController?.openPrivileges(of: .user(database: model.database, name: user.name)) }
                Divider()
                Button("Drop User…") { model.dropUser(user) }.disabled(user.isSystem || readOnly)
            }
        } primaryAction: { names in
            if let user = model.users.first(where: { names.contains($0.name) }), !user.isSystem { model.editUser(user) }
        }
    }

    private var roles: some View {
        Table(model.shownRoles, selection: $model.selectedRole, sortOrder: $model.roleOrder) {
            TableColumn("Role", value: \.name) { role in
                HStack(spacing: 5) {
                    Image(systemName: role.isFixed ? "shield" : "person.2").foregroundStyle(Theme.accent).frame(width: 15)
                    Text(role.name).font(.db(12, .medium))
                    if role.isFixed { RelationalBadge(text: "SQL Server’s", color: Theme.textSecondary) }
                }
            }
            .width(min: 140, ideal: 220)
            TableColumn("Members", value: \.membersText) { role in
                Text(role.members.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1).help(role.members.joined(separator: "\n"))
            }
            TableColumn("Owner", value: \.ownerText) { role in Text(role.owner ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 80)
            TableColumn("Owns", value: \.ownsText) { role in Text(role.ownedSchemas.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 90)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { names in
            if let role = model.roles.first(where: { names.contains($0.name) }) {
                Button("Edit…") { model.editRole(role) }
                Button("Privileges") { model.windowController?.openPrivileges(of: .role(database: model.database, name: role.name)) }
                Divider()
                Button("Drop Role…") { model.dropRole(role) }.disabled(role.isFixed || readOnly)
            }
        } primaryAction: { names in
            if let role = model.roles.first(where: { names.contains($0.name) }) { model.editRole(role) }
        }
    }

    private var applicationRoles: some View {
        Table(model.shownApplicationRoles, selection: $model.selectedApplicationRole, sortOrder: $model.applicationRoleOrder) {
            TableColumn("Application Role", value: \.name) { role in Text(role.name).font(.db(12, .medium)) }
                .width(min: 140, ideal: 220)
            TableColumn("Default Schema", value: \.defaultSchemaText) { role in Text(role.defaultSchema ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 70, ideal: 110)
            TableColumn("Owns", value: \.ownsText) { role in Text(role.ownedSchemas.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1) }
            TableColumn("Created", value: \.createdOrNever) { role in Text(SQLServerAdminText.when(role.created)).foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 110)
        }
        .font(.db(12))
        .overlay {
            if model.hasLoaded && model.shownApplicationRoles.isEmpty {
                EmptyStateView(symbol: "app.badge", title: "No Application Roles",
                               message: "An application role gives an application its own permissions, whoever signs in, once it turns the role on with its password.")
            }
        }
    }

    private var schemas: some View {
        Table(model.shownSchemas, selection: $model.selectedSchema, sortOrder: $model.schemaOrder) {
            TableColumn("Schema", value: \.name) { schema in
                HStack(spacing: 5) {
                    Image(systemName: "folder").foregroundStyle(Theme.accent).frame(width: 15)
                    Text(schema.name).font(.db(12, .medium))
                }
            }
            .width(min: 140, ideal: 220)
            TableColumn("Owner", value: \.ownerText) { schema in Text(schema.owner ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 70, ideal: 120)
            TableColumn("Objects", value: \.objectCount) { schema in Text(schema.objectCount.formatted()).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 70)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { names in
            if let schema = model.schemas.first(where: { names.contains($0.name) }) {
                Button("Change Owner…") { model.editSchema(schema) }.disabled(schema.isBuiltIn || readOnly)
                Button("Privileges") { model.windowController?.openPrivileges(of: .schema(database: model.database, name: schema.name)) }
                Divider()
                Button("Drop Schema…") { model.dropSchema(schema) }.disabled(schema.isBuiltIn || readOnly)
            }
        }
    }
}

// MARK: Sheets

/// New User… and a user's Edit…: how it signs in, its default schema, its roles and the schemas it owns.
struct SQLServerUserSheet: View {
    enum Kind: String, CaseIterable, Identifiable {
        case login = "With a login"
        case password = "With a password (contained)"
        case withoutLogin = "Without a login"
        case windows = "Windows user or group"
        case entra = "Microsoft Entra ID"
        case certificate = "Mapped to a certificate"
        case asymmetricKey = "Mapped to an asymmetric key"
        var id: Self { self }
    }

    let model: SQLServerDatabaseUsersModel
    let existing: SQLServerDatabaseUser?
    let close: () -> Void
    let onDone: () -> Void
    @State private var name = ""
    @State private var kind: Kind = .login
    @State private var login = ""
    @State private var password = ""
    @State private var confirm = ""
    @State private var oldPassword = ""
    @State private var mapped = ""
    @State private var objectID = ""
    @State private var defaultSchema = "dbo"
    @State private var language = ""
    @State private var roles: [String] = []
    @State private var owned: [String] = []
    @State private var started = false

    var body: some View {
        SQLServerFormSheet(title: existing.map { "User “\($0.name)” in \(model.database)" } ?? "New User in \(model.database)",
                           message: existing?.isOrphaned == true ? "This user has no login: choose one to map it to." : nil,
                           actionTitle: existing == nil ? "Create User" : "Apply", connection: model.connection, changes: changes, problems: problems,
                           width: 640, window: model.hostWindow, close: close, onDone: { _ in onDone() }) {
            SQLServerFormRow(label: "User name") { TextField("Name", text: $name).textFieldStyle(.roundedBorder) }
            SQLServerFormRow(label: "Signs in") {
                Picker("Signs in", selection: $kind) { ForEach(kinds) { Text($0.rawValue).tag($0) } }
                    .labelsHidden().fixedSize().disabled(existing != nil && existing?.isOrphaned != true)
            }
            switch kind {
            case .login, .windows:
                SQLServerFormRow(label: "Login") {
                    if model.logins.isEmpty {
                        TextField(kind == .windows ? "DOMAIN\\name (optional)" : "The login’s name", text: $login).textFieldStyle(.roundedBorder)
                    } else {
                        Picker("Login", selection: $login) {
                            if kind == .windows { Text("None (contained)").tag("") }
                            ForEach(model.logins, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                }
            case .password:
                SQLServerFormRow(label: existing == nil ? "Password" : "New password") {
                    SecureField(existing == nil ? "Password" : "Leave empty to keep it", text: $password).textFieldStyle(.roundedBorder)
                }
                SQLServerFormRow(label: "Confirm password") { SecureField("Again", text: $confirm).textFieldStyle(.roundedBorder) }
                if existing != nil, !password.isEmpty, existing?.name == model.server?.login {
                    SQLServerFormRow(label: "Old password") { SecureField("Your current password", text: $oldPassword).textFieldStyle(.roundedBorder) }
                }
                if !model.connection.isAzureSQLDatabase {
                    SQLServerFormRow(label: "Default language") { TextField("The database’s", text: $language).textFieldStyle(.roundedBorder).frame(width: 200) }
                }
            case .entra:
                SQLServerFormRow(label: "Object ID") {
                    TextField("Optional: when two share a name", text: $objectID).textFieldStyle(.roundedBorder).font(.code(12)).disabled(existing != nil)
                }
            case .certificate, .asymmetricKey:
                SQLServerFormRow(label: kind == .certificate ? "Certificate" : "Asymmetric key") {
                    TextField("Its name in \(model.database)", text: $mapped).textFieldStyle(.roundedBorder).disabled(existing != nil)
                }
            case .withoutLogin:
                EmptyView()
            }
            if kind != .certificate && kind != .asymmetricKey {
                SQLServerFormRow(label: "Default schema") {
                    Picker("Default schema", selection: $defaultSchema) { ForEach(schemaChoices, id: \.self) { Text($0).tag($0) } }
                        .labelsHidden().fixedSize()
                }
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Member of").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    SQLServerNameChecklist(names: model.roleNames, chosen: $roles, locked: ["public"], height: 130)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Owns the schemas").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    SQLServerNameChecklist(names: model.schemas.filter { !$0.isBuiltIn }.map(\.name), chosen: $owned, height: 130, empty: "No schemas of its own.")
                }
            }
        }
        .onAppear(perform: start)
    }

    private var kinds: [Kind] {
        model.connection.isAzureSQLDatabase ? [.login, .password, .withoutLogin, .entra] : Kind.allCases
    }

    private var schemaChoices: [String] {
        model.schemaNames.contains(defaultSchema) ? model.schemaNames : [defaultSchema] + model.schemaNames
    }

    private func start() {
        guard !started else { return }
        started = true
        login = model.logins.first ?? ""
        guard let existing else { return }
        name = existing.name
        defaultSchema = existing.defaultSchema ?? "dbo"
        language = existing.defaultLanguage ?? ""
        roles = existing.roles
        owned = existing.ownedSchemas
        login = existing.login ?? (existing.isOrphaned ? (model.logins.first { $0 == existing.name } ?? model.logins.first ?? "") : "")
        switch SQLServerUserDraft(existing).source {
        case .login: kind = .login
        case .password: kind = .password
        case .withoutLogin: kind = .withoutLogin
        case .windows: kind = .windows
        case .entra: kind = .entra
        case .certificate: kind = .certificate
        case .asymmetricKey: kind = .asymmetricKey
        }
    }

    private var draft: SQLServerUserDraft {
        let source: SQLServerUserDraft.Source
        switch kind {
        case .login: source = .login(login)
        case .password: source = .password(password)
        case .withoutLogin: source = .withoutLogin
        case .windows: source = .windows(login: login.isEmpty ? nil : login)
        case .entra: source = .entra(objectID: objectID.trimmingCharacters(in: .whitespaces).isEmpty ? nil : objectID)
        case .certificate: source = .certificate(mapped)
        case .asymmetricKey: source = .asymmetricKey(mapped)
        }
        let schema: String? = kind == .certificate || kind == .asymmetricKey ? nil : defaultSchema
        return SQLServerUserDraft(name: name.trimmingCharacters(in: .whitespaces), source: source, defaultSchema: schema,
                                  defaultLanguage: language.trimmingCharacters(in: .whitespaces).isEmpty ? nil : language, roles: roles, ownedSchemas: owned)
    }

    private var problems: [String] {
        guard let server = model.server else { return [sqlServerNotConnected] }
        var list = SQLServerSecurity.userProblems(draft, existing: existing, server: server)
        if kind == .password, password != confirm { list.append("The password and its confirmation don’t match.") }
        if kind == .password, let problem = SQLServerSecurity.passwordProblem(oldPassword, named: "The old password") { list.append(problem) }
        return list
    }

    private var changes: [SQLServerAdminChange] {
        guard let server = model.server, !draft.name.isEmpty else { return [] }
        if let existing {
            return [SQLServerSecurity.alterUser(existing, to: draft, newPassword: password.isEmpty ? nil : password,
                                                oldPassword: oldPassword.isEmpty ? nil : oldPassword, in: model.database, server: server)]
        }
        return [SQLServerSecurity.createUser(draft, in: model.database, server: server)]
    }
}

/// New Role… and a role's Edit…: its name, owner, members and the schemas it owns.
struct SQLServerRoleSheet: View {
    let model: SQLServerDatabaseUsersModel
    let existing: SQLServerDatabaseRole?
    let close: () -> Void
    let onDone: () -> Void
    @State private var name = ""
    @State private var owner = ""
    @State private var members: [String] = []
    @State private var owned: [String] = []
    @State private var started = false

    var body: some View {
        SQLServerFormSheet(title: existing.map { "Role “\($0.name)” in \(model.database)" } ?? "New Role in \(model.database)",
                           message: existing?.isFixed == true ? "SQL Server’s own roles keep their names and owners; their members can change." : nil,
                           actionTitle: existing == nil ? "Create Role" : "Apply", connection: model.connection, changes: changes, problems: problems,
                           window: model.hostWindow, close: close, onDone: { _ in onDone() }) {
            SQLServerFormRow(label: "Role name") { TextField("Name", text: $name).textFieldStyle(.roundedBorder).disabled(existing?.isFixed == true) }
            SQLServerFormRow(label: "Owner") { TextField("dbo", text: $owner).textFieldStyle(.roundedBorder).disabled(existing?.isFixed == true) }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Members").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    SQLServerNameChecklist(names: model.principalNames.filter { $0 != name }, chosen: $members, height: 150)
                }
                if existing?.isFixed != true {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Owns the schemas").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                        SQLServerNameChecklist(names: model.schemas.filter { !$0.isBuiltIn }.map(\.name), chosen: $owned, height: 150,
                                               empty: "No schemas of its own.")
                    }
                }
            }
        }
        .onAppear {
            guard !started else { return }
            started = true
            name = existing?.name ?? ""
            owner = existing?.owner ?? ""
            members = existing?.members ?? []
            owned = existing?.ownedSchemas ?? []
        }
    }

    private var problems: [String] {
        name.trimmingCharacters(in: .whitespaces).isEmpty ? ["Enter the role’s name."] : []
    }

    private var changes: [SQLServerAdminChange] {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return [] }
        let owner = owner.trimmingCharacters(in: .whitespaces).isEmpty ? nil : owner.trimmingCharacters(in: .whitespaces)
        if let existing {
            return [SQLServerSecurity.alterRole(existing, name: name, owner: owner, members: members, ownedSchemas: owned, in: model.database)]
        }
        return [SQLServerSecurity.createRole(named: name, owner: owner, members: members, ownedSchemas: owned, in: model.database)]
    }
}

/// New Application Role… and its Edit…: its name, password, default schema and owned schemas.
struct SQLServerApplicationRoleSheet: View {
    let model: SQLServerDatabaseUsersModel
    let existing: SQLServerApplicationRole?
    let close: () -> Void
    let onDone: () -> Void
    @State private var name = ""
    @State private var password = ""
    @State private var confirm = ""
    @State private var defaultSchema = "dbo"
    @State private var owned: [String] = []
    @State private var started = false

    var body: some View {
        SQLServerFormSheet(title: existing.map { "Application Role “\($0.name)”" } ?? "New Application Role in \(model.database)",
                           message: "An application turns the role on with its password (sp_setapprole); its permissions then replace the user’s.",
                           actionTitle: existing == nil ? "Create Role" : "Apply", connection: model.connection, changes: changes, problems: problems,
                           window: model.hostWindow, close: close, onDone: { _ in onDone() }) {
            SQLServerFormRow(label: "Role name") { TextField("Name", text: $name).textFieldStyle(.roundedBorder) }
            SQLServerFormRow(label: existing == nil ? "Password" : "New password") {
                SecureField(existing == nil ? "Password" : "Leave empty to keep it", text: $password).textFieldStyle(.roundedBorder)
            }
            SQLServerFormRow(label: "Confirm password") { SecureField("Again", text: $confirm).textFieldStyle(.roundedBorder) }
            SQLServerFormRow(label: "Default schema") {
                Picker("Default schema", selection: $defaultSchema) {
                    ForEach(model.schemaNames.contains(defaultSchema) ? model.schemaNames : [defaultSchema] + model.schemaNames, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            SQLServerFormRow(label: "Owns the schemas") {
                SQLServerNameChecklist(names: model.schemas.filter { !$0.isBuiltIn }.map(\.name), chosen: $owned, height: 100, empty: "No schemas of its own.")
            }
        }
        .onAppear {
            guard !started else { return }
            started = true
            name = existing?.name ?? ""
            defaultSchema = existing?.defaultSchema ?? "dbo"
            owned = existing?.ownedSchemas ?? []
        }
    }

    private var problems: [String] {
        var list: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { list.append("Enter the role’s name.") }
        if existing == nil, password.isEmpty { list.append("Enter a password for the role.") }
        if password != confirm { list.append("The password and its confirmation don’t match.") }
        if let problem = SQLServerSecurity.passwordProblem(password) { list.append(problem) }
        return list
    }

    private var changes: [SQLServerAdminChange] {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return [] }
        if let existing {
            return [SQLServerSecurity.alterApplicationRole(existing, name: name, password: password.isEmpty ? nil : password, defaultSchema: defaultSchema,
                                                           ownedSchemas: owned, in: model.database)]
        }
        guard !password.isEmpty else { return [] }
        return [SQLServerSecurity.createApplicationRole(named: name, password: password, defaultSchema: defaultSchema, ownedSchemas: owned,
                                                        in: model.database)]
    }
}

/// New Schema… and Change Owner…: a schema's name and owner.
struct SQLServerSchemaSheet: View {
    let model: SQLServerDatabaseUsersModel
    let existing: SQLServerSecuritySchema?
    let close: () -> Void
    let onDone: () -> Void
    @State private var name = ""
    @State private var owner = "dbo"
    @State private var started = false

    var body: some View {
        SQLServerFormSheet(title: existing.map { "Change the Owner of “\($0.name)”" } ?? "New Schema in \(model.database)",
                           actionTitle: existing == nil ? "Create Schema" : "Change Owner", connection: model.connection, changes: changes,
                           problems: problems, window: model.hostWindow, close: close, onDone: { _ in onDone() }) {
            SQLServerFormRow(label: "Schema name") { TextField("Name", text: $name).textFieldStyle(.roundedBorder).disabled(existing != nil) }
            SQLServerFormRow(label: "Owner") {
                Picker("Owner", selection: $owner) {
                    ForEach(owners, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
        }
        .onAppear {
            guard !started else { return }
            started = true
            name = existing?.name ?? ""
            owner = existing?.owner ?? "dbo"
        }
    }

    private var owners: [String] {
        let names = ["dbo"] + model.principalNames.filter { $0 != "dbo" }
        return names.contains(owner) ? names : [owner] + names
    }

    private var problems: [String] {
        name.trimmingCharacters(in: .whitespaces).isEmpty ? ["Enter the schema’s name."] : []
    }

    private var changes: [SQLServerAdminChange] {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return [] }
        if existing != nil { return [SQLServerSecurity.alterSchemaOwner(named: name, to: owner, in: model.database)] }
        return [SQLServerSecurity.createSchema(named: name, owner: owner, in: model.database)]
    }
}

// MARK: What the columns sort by

/// What the lists' columns show, which a click on their header sorts by.
fileprivate extension SQLServerDatabaseUser {
    var loginText: String { login ?? "" }
    var defaultSchemaText: String { defaultSchema ?? "" }
    var rolesText: String { roles.joined(separator: ", ") }
    var ownsText: String { ownedSchemas.joined(separator: ", ") }
}

fileprivate extension SQLServerDatabaseRole {
    var membersText: String { members.joined(separator: ", ") }
    var ownerText: String { owner ?? "" }
    var ownsText: String { ownedSchemas.joined(separator: ", ") }
}

fileprivate extension SQLServerApplicationRole {
    var defaultSchemaText: String { defaultSchema ?? "" }
    var ownsText: String { ownedSchemas.joined(separator: ", ") }
    var createdOrNever: Date { created ?? .distantPast }
}

fileprivate extension SQLServerSecuritySchema {
    var ownerText: String { owner ?? "" }
}
