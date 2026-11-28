import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Manage Users: a database's users (or every database's), with their roles, and the commands to add, edit, drop
/// them and grant or revoke roles, several users at once.
@Observable
final class UsersTabModel {
    let database: String
    let connection: OpenConnection
    let session: any MongoSession
    private(set) var users: [DatabaseUser] = []
    /// Every database's users, not just this one's.
    var showsAllDatabases = false
    var selection: Set<String> = []
    private(set) var isLoading = false
    var notice: (text: String, isError: Bool)?
    var editor: UserEditorState?
    var grantingTo: RolePickerRequest?
    @ObservationIgnored weak var hostWindow: NSWindow?

    init(database: String, connection: OpenConnection, session: any MongoSession) {
        self.database = database
        self.connection = connection
        self.session = session
    }

    var isReadOnly: Bool { connection.isReadOnly }
    var selectedUsers: [DatabaseUser] { users.filter { selection.contains($0.id) } }

    func load() {
        isLoading = true
        let session = session
        let database = database
        let all = showsAllDatabases
        Task {
            defer { isLoading = false }
            do {
                users = all ? try await session.allUsers() : try await session.users(in: database)
                selection = selection.intersection(Set(users.map(\.id)))
            } catch {
                users = []
                notice = (Self.explain(error), true)
            }
        }
    }

    /// A readable reason, with what to do when the user may not do it.
    static func explain(_ error: any Error) -> String {
        let message = OpenConnection.message(error)
        if (error as? DatabaseError)?.serverCode == DatabaseError.unauthorizedCode {
            return message + " Managing users needs a role such as userAdmin on the database, or userAdminAnyDatabase."
        }
        return message
    }

    func add() {
        editor = UserEditorState(model: self, draft: UserDraft(roles: [RoleName(role: "readWrite", db: database)]), original: nil)
    }

    func edit(_ user: DatabaseUser) {
        editor = UserEditorState(model: self, draft: UserDraft(user), original: user)
    }

    func save(_ draft: UserDraft, original: DatabaseUser?) async -> String? {
        do {
            if let original {
                try await session.updateUser(draft, original: original)
                notice = ("“\(draft.user)” was saved.", false)
            } else {
                try await session.createUser(draft, in: database)
                notice = ("“\(draft.user)” was added to \(database).", false)
            }
            load()
            return nil
        } catch {
            return Self.explain(error)
        }
    }

    func dropSelected() {
        let chosen = selectedUsers
        guard !chosen.isEmpty, !isReadOnly else { return }
        Task {
            let title = chosen.count == 1 ? "Drop the user “\(chosen[0].user)”?" : "Drop \(chosen.count) users?"
            guard await ask(title, "They can no longer sign in. This can’t be undone.", action: chosen.count == 1 ? "Drop User" : "Drop Users",
                            destructive: true, over: hostWindow) else { return }
            var failures: [String] = []
            for user in chosen {
                do { try await session.dropUser(user.user, in: user.db) } catch { failures.append("\(user.user): \(Self.explain(error))") }
            }
            selection = []
            notice = failures.isEmpty ? (chosen.count == 1 ? "“\(chosen[0].user)” was dropped." : "\(chosen.count) users were dropped.", false)
                : (failures.joined(separator: "\n"), true)
            load()
        }
    }

    /// Grant Roles… for the selected users.
    func grantToSelected() {
        guard !selectedUsers.isEmpty else { return }
        grantingTo = RolePickerRequest(title: selectedUsers.count == 1 ? "Grant Roles to “\(selectedUsers[0].user)”" : "Grant Roles to \(selectedUsers.count) Users",
                                       database: database, excluded: selectedUsers.count == 1 ? Set(selectedUsers[0].roles) : []) { [weak self] roles in
            self?.grant(roles)
        }
    }

    private func grant(_ roles: [RoleName]) {
        let chosen = selectedUsers
        Task {
            var failures: [String] = []
            for user in chosen {
                do { try await session.grantRoles(roles, toUser: user.user, in: user.db) } catch { failures.append("\(user.user): \(Self.explain(error))") }
            }
            notice = failures.isEmpty ? ("Granted \(roles.map(\.role).joined(separator: ", ")).", false) : (failures.joined(separator: "\n"), true)
            load()
        }
    }

    func revoke(_ role: RoleName, from user: DatabaseUser) {
        Task {
            do {
                try await session.revokeRoles([role], fromUser: user.user, in: user.db)
                load()
            } catch {
                notice = (Self.explain(error), true)
            }
        }
    }

    func showJSON(_ user: DatabaseUser) {
        JSONSheet.show(title: "User “\(user.user)”", document: user.document, over: hostWindow)
    }
}

/// A request for the role picker: whose roles, and what happens with the ones chosen.
struct RolePickerRequest: Identifiable {
    let id = UUID()
    let title: String
    /// The database whose roles are listed first.
    let database: String
    /// Roles already held, shown checked and disabled.
    let excluded: Set<RoleName>
    let choose: ([RoleName]) -> Void
}

/// The Add User and Edit User sheet's contents.
@Observable
final class UserEditorState: Identifiable {
    let id = UUID()
    @ObservationIgnored unowned let model: UsersTabModel
    var draft: UserDraft
    let original: DatabaseUser?
    var password = ""
    var confirmation = ""
    var changesPassword: Bool
    var customDataText: String
    var clientSources: String
    var serverAddresses: String
    var picking: RolePickerRequest?
    var showsCode = false
    var problem: String?
    var isSaving = false

    init(model: UsersTabModel, draft: UserDraft, original: DatabaseUser?) {
        self.model = model
        self.draft = draft
        self.original = original
        changesPassword = original == nil
        customDataText = draft.customData.map(ShellSyntax.formatPretty) ?? ""
        clientSources = draft.authenticationRestrictions.flatMap(\.clientSource).joined(separator: ", ")
        serverAddresses = draft.authenticationRestrictions.flatMap(\.serverAddress).joined(separator: ", ")
    }

    var isEditing: Bool { original != nil }

    /// The draft with the sheet's fields applied, or why they don't read.
    func built() -> Result<UserDraft, Problem> {
        var built = draft
        built.user = built.user.trimmingCharacters(in: .whitespaces)
        guard !built.user.isEmpty else { return .failure("Name the user.") }
        if changesPassword {
            guard !password.isEmpty else { return .failure("Give the user a password.") }
            guard password == confirmation else { return .failure("The passwords don’t match.") }
            built.password = password
        } else {
            built.password = nil
        }
        let trimmed = customDataText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            built.customData = nil
        } else {
            guard let document = try? ShellSyntax.parseDocument(trimmed) else { return .failure("The custom data isn’t a document in shell syntax.") }
            built.customData = document
        }
        let sources = Self.list(clientSources)
        let servers = Self.list(serverAddresses)
        built.authenticationRestrictions = sources.isEmpty && servers.isEmpty ? [] : [AuthenticationRestriction(clientSource: sources, serverAddress: servers)]
        return .success(built)
    }

    static func list(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    /// What the server would refuse, before anything is sent.
    var problems: [String] {
        switch built() {
        case .success(let built): built.problems(in: original?.db ?? model.database, updating: original)
        case .failure(let failure): [failure.message]
        }
    }

    var code: String {
        guard case .success(let built) = built() else { return "" }
        if let original {
            guard let command = CommandBuilder.updateUser(built, original: original) else { return "// Nothing has changed." }
            return CommandBuilder.shellCode(command, database: original.db)
        }
        return CommandBuilder.shellCode(CommandBuilder.createUser(built), database: model.database)
    }

    /// Ticks or unticks a way of signing in; the last one can't be unticked (a user needs one).
    func toggleMechanism(_ name: String, _ on: Bool) {
        if draft.mechanisms.isEmpty { draft.mechanisms = ["SCRAM-SHA-256", "SCRAM-SHA-1"] }
        if on {
            if !draft.mechanisms.contains(name) { draft.mechanisms.append(name) }
        } else if draft.mechanisms != [name] {
            draft.mechanisms.removeAll { $0 == name }
        }
    }

    func hasMechanism(_ name: String) -> Bool { draft.mechanisms.isEmpty || draft.mechanisms.contains(name) }

    func pickRoles() {
        picking = RolePickerRequest(title: "Grant Roles", database: original?.db ?? model.database, excluded: Set(draft.roles)) { [weak self] roles in
            guard let self else { return }
            for role in roles where !draft.roles.contains(role) { draft.roles.append(role) }
        }
    }

    func save() async -> Bool {
        problem = nil
        switch built() {
        case .failure(let failure):
            problem = failure.message
            return false
        case .success(let built):
            if let first = built.problems(in: original?.db ?? model.database, updating: original).first {
                problem = first
                return false
            }
            isSaving = true
            defer { isSaving = false }
            if let failure = await model.save(built, original: original) {
                problem = failure
                return false
            }
            return true
        }
    }
}

struct UsersTabView: View {
    @Bindable var model: UsersTabModel

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(connection: model.connection, database: model.showsAllDatabases ? nil : model.database, tool: "Users") {
                Toggle("Every Database", isOn: $model.showsAllDatabases)
                    .toggleStyle(.checkbox)
                    .font(.db(12))
                    .onChange(of: model.showsAllDatabases) { _, _ in model.load() }
                BarDivider()
                BarButton(title: "Add User", symbol: "person.badge.plus", help: "Add a user to \(model.database)", isDisabled: model.isReadOnly) { model.add() }
                BarButton(symbol: "pencil", help: "Edit the selected user", isDisabled: model.selectedUsers.count != 1 || model.isReadOnly) {
                    if let user = model.selectedUsers.first { model.edit(user) }
                }
                BarButton(title: "Grant Roles", symbol: "key", help: "Grant roles to the selected users", isDisabled: model.selection.isEmpty || model.isReadOnly) {
                    model.grantToSelected()
                }
                BarButton(symbol: "trash", help: "Drop the selected users", isDisabled: model.selection.isEmpty || model.isReadOnly) { model.dropSelected() }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Refresh") { model.load() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            ZStack {
                Table(model.users, selection: $model.selection) {
                    TableColumn("User") { user in
                        HStack(spacing: 6) {
                            Image(systemName: "person.crop.circle").foregroundStyle(Theme.accent)
                            Text(user.user).font(.db(12.5, .medium))
                        }
                    }
                    .width(min: 120, ideal: 170)
                    TableColumn("Database") { user in Text(user.db).foregroundStyle(Theme.textSecondary) }
                        .width(min: 70, ideal: 100)
                    TableColumn("Roles") { user in
                        RoleChips(roles: user.roles, database: user.db) { role in
                            if !model.isReadOnly { model.revoke(role, from: user) }
                        }
                    }
                    .width(min: 200, ideal: 360)
                    TableColumn("Sign-in") { user in
                        Text(user.mechanisms.map { $0.replacingOccurrences(of: "SCRAM-", with: "") }.joined(separator: ", "))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .width(min: 80, ideal: 120)
                    TableColumn("Custom Data") { user in
                        Text(user.customData.map { ShellSyntax.format(.document($0)) } ?? "").font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                }
                .font(.db(12))
                .contextMenu(forSelectionType: String.self) { ids in
                    let chosen = model.users.filter { ids.contains($0.id) }
                    if chosen.count == 1, let user = chosen.first {
                        Button("Edit User…") { model.edit(user) }.disabled(model.isReadOnly)
                        Button("View Details") { model.showJSON(user) }
                        Divider()
                    }
                    if !chosen.isEmpty {
                        Button("Grant Roles…") { model.selection = ids; model.grantToSelected() }.disabled(model.isReadOnly)
                        Button("Drop…") { model.selection = ids; model.dropSelected() }.disabled(model.isReadOnly)
                    } else {
                        Button("Add User…") { model.add() }.disabled(model.isReadOnly)
                    }
                } primaryAction: { ids in
                    if ids.count == 1, let user = model.users.first(where: { ids.contains($0.id) }) {
                        if model.isReadOnly { model.showJSON(user) } else { model.edit(user) }
                    }
                }
                if model.users.isEmpty && !model.isLoading && model.notice?.isError != true {
                    EmptyStateView(symbol: "person.2", title: "No Users",
                                   message: model.showsAllDatabases ? "No database has users." : "\(model.database) has no users of its own.",
                                   buttonTitle: model.isReadOnly ? nil : "Add User…") { model.add() }
                }
            }
            Divider()
            HStack {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text("\(model.users.count) \(model.users.count == 1 ? "user" : "users")").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Text("Click × on a role to revoke it.").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Theme.bar)
        }
        .background(Theme.surface)
        .sheet(item: $model.editor) { editor in UserEditorView(state: editor) { model.editor = nil } }
        .sheet(item: $model.grantingTo) { request in
            RolePicker(request: request, session: model.session) { model.grantingTo = nil }
        }
        .onAppear { if model.users.isEmpty { model.load() } }
    }
}

/// A user's roles as small capsules ("readWrite", "read @ reports"), each with a button to take it away.
struct RoleChips: View {
    let roles: [RoleName]
    let database: String
    var remove: ((RoleName) -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            ForEach(roles) { role in
                HStack(spacing: 3) {
                    Image(systemName: BuiltinRoles.named(role.role) != nil ? "shield.fill" : "person.badge.key.fill")
                        .font(.system(size: 8))
                    Text(role.db == database ? role.role : "\(role.role) @ \(role.db)")
                    if let remove {
                        Button { remove(role) } label: { Image(systemName: "xmark").font(.system(size: 7, weight: .bold)) }
                            .buttonStyle(.plain)
                            .help("Revoke \(role.role)")
                    }
                }
                .font(.db(10.5, .medium))
                .foregroundStyle(BuiltinRoles.named(role.role) != nil ? Theme.onSelection : Theme.success)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(BuiltinRoles.named(role.role) != nil ? Theme.selection : Theme.success.opacity(0.14)))
            }
        }
    }
}

/// The Add User and Edit User sheet.
private struct UserEditorView: View {
    @Bindable var state: UserEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(state.isEditing ? "Edit User “\(state.original?.user ?? "")”" : "Add User to \(state.model.database)")
                .font(.db(15, .bold))
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    FieldRow("User name") {
                        TextField("ann", text: $state.draft.user).textFieldStyle(.roundedBorder).disabled(state.isEditing)
                    }
                    if state.isEditing {
                        Toggle("Change the password", isOn: $state.changesPassword).toggleStyle(.checkbox)
                    }
                    if state.changesPassword {
                        FieldRow("Password") { SecureField("Password", text: $state.password).textFieldStyle(.roundedBorder) }
                        FieldRow("Again") { SecureField("Confirm the password", text: $state.confirmation).textFieldStyle(.roundedBorder) }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            SectionTitle("Roles")
                            Spacer()
                            Button("Grant Roles…") { state.pickRoles() }
                        }
                        if state.draft.roles.isEmpty {
                            Text("No roles: the user can sign in but do nothing.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        } else {
                            RoleChips(roles: state.draft.roles, database: state.original?.db ?? state.model.database) { role in
                                state.draft.roles.removeAll { $0 == role }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle("Sign-in")
                        HStack(spacing: 18) {
                            Toggle("SCRAM-SHA-256", isOn: Binding(get: { state.hasMechanism("SCRAM-SHA-256") }, set: { state.toggleMechanism("SCRAM-SHA-256", $0) }))
                            Toggle("SCRAM-SHA-1", isOn: Binding(get: { state.hasMechanism("SCRAM-SHA-1") }, set: { state.toggleMechanism("SCRAM-SHA-1", $0) }))
                        }
                        .toggleStyle(.checkbox)
                        FieldRow("Only from") {
                            TextField("Addresses or ranges: 192.0.2.0/24", text: $state.clientSources).textFieldStyle(.roundedBorder)
                        }
                        FieldRow("Only to") {
                            TextField("Server addresses or ranges", text: $state.serverAddresses).textFieldStyle(.roundedBorder)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle("Custom Data")
                        CodeEditor(text: $state.customDataText)
                            .frame(height: 80)
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                    }
                    DisclosureGroup("Command", isExpanded: $state.showsCode) {
                        Text(state.code)
                            .font(.code(11.5))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                    }
                    .font(.db(12, .semibold))
                }
                .font(.db(12))
                .padding(18)
            }
            Divider()
            HStack {
                if let problem = state.problem {
                    Label(problem, systemImage: "xmark.octagon.fill").font(.db(11.5)).foregroundStyle(Theme.danger).lineLimit(3)
                }
                Spacer()
                if state.isSaving { ProgressView().controlSize(.small) }
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button(state.isEditing ? "Save" : "Add User") { Task { if await state.save() { close() } } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(state.isSaving)
            }
            .padding(14)
        }
        .frame(width: 560, height: 640)
        .sheet(item: $state.picking) { request in
            RolePicker(request: request, session: state.model.session) { state.picking = nil }
        }
    }
}

/// Chooses roles to grant: the built-in roles and those defined in a database, searchable.
struct RolePicker: View {
    let request: RolePickerRequest
    let session: any MongoSession
    let close: () -> Void
    @State private var database = ""
    @State private var roles: [DatabaseRole] = []
    @State private var chosen: Set<RoleName> = []
    @State private var search = ""
    @State private var problem: String?
    @State private var isLoading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.title).font(.db(14, .bold))
            HStack {
                Text("Roles of").font(.db(12))
                TextField("Database", text: $database).textFieldStyle(.roundedBorder).frame(width: 160).onSubmit { load() }
                Button("Show") { load() }
                Button("admin") { database = "admin"; load() }.help("Roles across every database, such as readAnyDatabase, live in admin")
                Spacer()
                if isLoading { ProgressView().controlSize(.small) }
            }
            TextField("Search", text: $search).textFieldStyle(.roundedBorder)
            List(shown) { role in
                let name = role.name
                Toggle(isOn: Binding(get: { chosen.contains(name) || request.excluded.contains(name) },
                                     set: { if $0 { chosen.insert(name) } else { chosen.remove(name) } })) {
                    HStack(spacing: 6) {
                        Image(systemName: role.isBuiltin ? "shield.fill" : "person.badge.key.fill")
                            .foregroundStyle(role.isBuiltin ? Theme.accent : Theme.success)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(role.role).font(.db(12.5, .medium))
                            Text(BuiltinRoles.named(role.role)?.summary ?? (role.isBuiltin ? "Built-in role" : "Defined in \(role.db)"))
                                .font(.db(10.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(request.excluded.contains(name))
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            if let problem { Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger) }
            HStack {
                Text(chosen.isEmpty ? "" : "\(chosen.count) chosen").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Grant") {
                    request.choose(chosen.sorted())
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 480, height: 560)
        .onAppear {
            database = request.database
            load()
        }
    }

    private var shown: [DatabaseRole] {
        let text = search.trimmingCharacters(in: .whitespaces).lowercased()
        let sorted = roles.sorted { ($0.isBuiltin ? 1 : 0, $0.role) < ($1.isBuiltin ? 1 : 0, $1.role) }
        return text.isEmpty ? sorted : sorted.filter { $0.role.lowercased().contains(text) }
    }

    private func load() {
        let database = database.trimmingCharacters(in: .whitespaces)
        guard !database.isEmpty else { return }
        isLoading = true
        problem = nil
        Task {
            defer { isLoading = false }
            do {
                roles = try await session.roles(in: database, includingBuiltin: true)
            } catch {
                roles = BuiltinRoles.all.filter { !$0.isAdminOnly || database == "admin" }.compactMap { builtin in
                    DatabaseRole(document: ["role": .string(builtin.name), "db": .string(database), "isBuiltin": .bool(true),
                                            "roles": .array([]), "inheritedRoles": .array([]), "privileges": .array([]),
                                            "inheritedPrivileges": .array([])])
                }
                problem = "The roles couldn’t be listed (\(OpenConnection.message(error))), so only the built-in ones are shown."
            }
        }
    }
}
