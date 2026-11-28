import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Manage Roles: the roles defined in a database (and the built-in ones, when asked), each with its privileges, the
/// roles it inherits and the users it's granted to; and the commands to add, edit and drop roles.
@Observable
final class RolesTabModel {
    let database: String
    let connection: OpenConnection
    let session: any MongoSession
    private(set) var roles: [DatabaseRole] = []
    var showsBuiltin = false
    var selectedID: String?
    /// The users the selected role is granted to.
    private(set) var grantees: [DatabaseUser]?
    private(set) var granteesSearchedEverywhere = false
    private(set) var isLoading = false
    var notice: (text: String, isError: Bool)?
    var editor: RoleEditorState?
    @ObservationIgnored weak var hostWindow: NSWindow?

    init(database: String, connection: OpenConnection, session: any MongoSession) {
        self.database = database
        self.connection = connection
        self.session = session
    }

    var isReadOnly: Bool { connection.isReadOnly }
    var selected: DatabaseRole? { roles.first { $0.id == selectedID } }
    var customRoles: [DatabaseRole] { roles.filter { !$0.isBuiltin } }
    var builtinRoles: [DatabaseRole] { roles.filter(\.isBuiltin) }

    func load() {
        isLoading = true
        let session = session
        let database = database
        let builtin = showsBuiltin
        Task {
            defer { isLoading = false }
            do {
                roles = try await session.roles(in: database, includingBuiltin: builtin)
                if selected == nil { selectedID = customRoles.first?.id ?? roles.first?.id }
                loadGrantees()
            } catch {
                roles = []
                notice = (Self.explain(error), true)
            }
        }
    }

    static func explain(_ error: any Error) -> String {
        let message = OpenConnection.message(error)
        if (error as? DatabaseError)?.serverCode == DatabaseError.unauthorizedCode {
            return message + " Managing roles needs a role such as userAdmin on the database, or userAdminAnyDatabase."
        }
        return message
    }

    func loadGrantees(everywhere: Bool = false) {
        guard let role = selected else {
            grantees = nil
            return
        }
        grantees = nil
        granteesSearchedEverywhere = everywhere
        let session = session
        Task {
            grantees = try? await session.users(withRole: role.name, inAllDatabases: everywhere)
        }
    }

    func add() {
        editor = RoleEditorState(model: self, draft: RoleDraft(), original: nil)
    }

    func edit(_ role: DatabaseRole) {
        guard !role.isBuiltin else { return }
        editor = RoleEditorState(model: self, draft: RoleDraft(role), original: role)
    }

    func save(_ draft: RoleDraft, original: DatabaseRole?) async -> String? {
        do {
            if let original {
                try await session.updateRole(draft, original: original)
                notice = ("The role “\(draft.role)” was saved.", false)
            } else {
                try await session.createRole(draft, in: database)
                notice = ("The role “\(draft.role)” was added to \(database).", false)
                selectedID = RoleName(role: draft.role, db: database).id
            }
            load()
            return nil
        } catch {
            return Self.explain(error)
        }
    }

    func drop(_ role: DatabaseRole) {
        guard !role.isBuiltin, !isReadOnly else { return }
        Task {
            guard await ask("Drop the role “\(role.role)”?", "Users and roles that have it lose its privileges. This can’t be undone.",
                            action: "Drop Role", destructive: true, over: hostWindow) else { return }
            do {
                try await session.dropRole(role.role, in: role.db)
                selectedID = nil
                notice = ("The role “\(role.role)” was dropped.", false)
                load()
            } catch {
                notice = (Self.explain(error), true)
            }
        }
    }

    func showJSON(_ role: DatabaseRole) {
        JSONSheet.show(title: "Role “\(role.role)”", document: role.document, over: hostWindow)
    }
}

/// The Add Role and Edit Role sheet's contents.
@Observable
final class RoleEditorState: Identifiable {
    let id = UUID()
    @ObservationIgnored unowned let model: RolesTabModel
    var draft: RoleDraft
    let original: DatabaseRole?
    var clientSources: String
    var serverAddresses: String
    var editingPrivilege: PrivilegeEditorState?
    var picking: RolePickerRequest?
    var showsCode = false
    var problem: String?
    var isSaving = false

    init(model: RolesTabModel, draft: RoleDraft, original: DatabaseRole?) {
        self.model = model
        self.draft = draft
        self.original = original
        clientSources = draft.authenticationRestrictions.flatMap(\.clientSource).joined(separator: ", ")
        serverAddresses = draft.authenticationRestrictions.flatMap(\.serverAddress).joined(separator: ", ")
    }

    var isEditing: Bool { original != nil }

    func built() -> Result<RoleDraft, Problem> {
        var built = draft
        built.role = built.role.trimmingCharacters(in: .whitespaces)
        guard !built.role.isEmpty else { return .failure("Name the role.") }
        let sources = UserEditorState.list(clientSources)
        let servers = UserEditorState.list(serverAddresses)
        built.authenticationRestrictions = sources.isEmpty && servers.isEmpty ? [] : [AuthenticationRestriction(clientSource: sources, serverAddress: servers)]
        return .success(built)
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
            guard let command = CommandBuilder.updateRole(built, original: original) else { return "// Nothing has changed." }
            return CommandBuilder.shellCode(command, database: original.db)
        }
        return CommandBuilder.shellCode(CommandBuilder.createRole(built), database: model.database)
    }

    func addPrivilege() {
        editingPrivilege = PrivilegeEditorState(database: model.database, privilege: nil) { [weak self] privilege in
            self?.draft.privileges.append(privilege)
        }
    }

    func editPrivilege(at index: Int) {
        guard draft.privileges.indices.contains(index) else { return }
        editingPrivilege = PrivilegeEditorState(database: model.database, privilege: draft.privileges[index]) { [weak self] privilege in
            self?.draft.privileges[index] = privilege
        }
    }

    func pickRoles() {
        picking = RolePickerRequest(title: "Inherit Roles", database: model.database, excluded: Set(draft.roles)) { [weak self] roles in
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

/// One privilege being added or edited: its resource and actions.
@Observable
final class PrivilegeEditorState: Identifiable {
    enum ResourceKind: String, CaseIterable, Identifiable {
        case collection = "A database or collection"
        case cluster = "The cluster"
        case anyResource = "Any resource"
        var id: Self { self }
    }

    let id = UUID()
    var kind: ResourceKind
    var database: String
    var collection: String
    var actions: Set<String>
    var search = ""
    let done: (Privilege) -> Void

    init(database: String, privilege: Privilege?, done: @escaping (Privilege) -> Void) {
        self.done = done
        actions = Set(privilege?.actions ?? [])
        switch privilege?.resource {
        case .cluster?:
            kind = .cluster
            self.database = database
            collection = ""
        case .anyResource?:
            kind = .anyResource
            self.database = database
            collection = ""
        case .collection(let db, let coll)?:
            kind = .collection
            self.database = db
            collection = coll
        case .other?, nil:
            kind = .collection
            self.database = database
            collection = ""
        }
    }

    var resource: PrivilegeResource {
        switch kind {
        case .collection: .collection(database: database.trimmingCharacters(in: .whitespaces), collection: collection.trimmingCharacters(in: .whitespaces))
        case .cluster: .cluster
        case .anyResource: .anyResource
        }
    }

    /// The actions that fit the resource, grouped, filtered by the search.
    var groups: [PrivilegeActions.Group] {
        let text = search.trimmingCharacters(in: .whitespaces).lowercased()
        return PrivilegeActions.groups.compactMap { group in
            let actions = group.actions.filter { action in
                let fits = switch kind {
                case .collection: action.scope != .cluster
                case .cluster: action.scope != .collection
                case .anyResource: true
                }
                return fits && (text.isEmpty || action.name.lowercased().contains(text) || action.summary.lowercased().contains(text))
            }
            return actions.isEmpty ? nil : PrivilegeActions.Group(name: group.name, actions: actions)
        }
    }
}

struct RolesTabView: View {
    @Bindable var model: RolesTabModel

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(connection: model.connection, database: model.database, tool: "Roles") {
                Toggle("Built-in Roles", isOn: $model.showsBuiltin)
                    .toggleStyle(.checkbox)
                    .font(.db(12))
                    .onChange(of: model.showsBuiltin) { _, _ in model.load() }
                BarDivider()
                BarButton(title: "Add Role", symbol: "plus", help: "Add a role to \(model.database)", isDisabled: model.isReadOnly) { model.add() }
                BarButton(symbol: "pencil", help: "Edit the selected role", isDisabled: model.selected.map { $0.isBuiltin || model.isReadOnly } ?? true) {
                    if let role = model.selected { model.edit(role) }
                }
                BarButton(symbol: "trash", help: "Drop the selected role", isDisabled: model.selected.map { $0.isBuiltin || model.isReadOnly } ?? true) {
                    if let role = model.selected { model.drop(role) }
                }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Refresh") { model.load() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            HSplitView {
                roleList
                    .frame(minWidth: 200, idealWidth: 250, maxWidth: 360)
                detail
                    .frame(minWidth: 360, maxWidth: .infinity)
            }
        }
        .background(Theme.surface)
        .sheet(item: $model.editor) { editor in RoleEditorView(state: editor) { model.editor = nil } }
        .onAppear { if model.roles.isEmpty { model.load() } }
    }

    private var roleList: some View {
        List(selection: $model.selectedID) {
            Section("Defined in \(model.database)") {
                if model.customRoles.isEmpty {
                    Text(model.isLoading ? "Loading…" : "None yet").font(.db(12)).foregroundStyle(Theme.textTertiary)
                }
                ForEach(model.customRoles) { role in
                    Label(role.role, systemImage: "person.badge.key.fill").tag(role.id)
                        .contextMenu {
                            Button("Edit Role…") { model.edit(role) }.disabled(model.isReadOnly)
                            Button("View Details") { model.showJSON(role) }
                            Divider()
                            Button("Drop Role…") { model.drop(role) }.disabled(model.isReadOnly)
                        }
                }
            }
            if model.showsBuiltin {
                Section("Built-in") {
                    ForEach(model.builtinRoles) { role in
                        Label(role.role, systemImage: "shield.fill").tag(role.id)
                            .contextMenu { Button("View Details") { model.showJSON(role) } }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: model.selectedID) { _, _ in model.loadGrantees() }
    }

    @ViewBuilder private var detail: some View {
        if let role = model.selected {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(role.role).font(.db(18, .bold))
                        Text(role.isBuiltin ? "Built-in" : "in \(role.db)").font(.db(12)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        if !role.isBuiltin && !model.isReadOnly {
                            Button("Edit…") { model.edit(role) }
                        }
                    }
                    if let summary = BuiltinRoles.named(role.role)?.summary, role.isBuiltin {
                        Text(summary).font(.db(12.5)).foregroundStyle(Theme.textSecondary)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle("Privileges")
                        PrivilegeList(privileges: role.privileges)
                    }
                    if !role.roles.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            SectionTitle("Inherits from")
                            RoleChips(roles: role.roles, database: role.db)
                        }
                    }
                    if role.inheritedPrivileges != role.privileges, !role.inheritedPrivileges.isEmpty {
                        DisclosureGroup("Every privilege it has, inherited ones included (\(role.inheritedPrivileges.count))") {
                            PrivilegeList(privileges: role.inheritedPrivileges).padding(.top, 4)
                        }
                        .font(.db(12, .semibold))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            SectionTitle("Granted to")
                            Spacer()
                            if !model.granteesSearchedEverywhere {
                                Button("Search Every Database") { model.loadGrantees(everywhere: true) }.buttonStyle(.link).font(.db(11.5))
                            }
                        }
                        if let grantees = model.grantees {
                            if grantees.isEmpty {
                                Text(model.granteesSearchedEverywhere ? "No user in any database has this role." : "No user in \(role.db) has this role.")
                                    .font(.db(12)).foregroundStyle(Theme.textSecondary)
                            }
                            ForEach(grantees) { user in
                                Label("\(user.user) @ \(user.db)", systemImage: "person.crop.circle").font(.db(12))
                            }
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            EmptyStateView(symbol: "person.badge.key", title: model.roles.isEmpty ? "No Roles" : "Select a Role",
                           message: model.roles.isEmpty ? "\(model.database) has no roles of its own. Built-in roles show when you tick Built-in Roles." : nil,
                           buttonTitle: model.isReadOnly ? nil : "Add Role…") { model.add() }
        }
    }
}

/// A role's privileges: each resource with its actions.
struct PrivilegeList: View {
    let privileges: [Privilege]
    var edit: ((Int) -> Void)?
    var remove: ((Int) -> Void)?

    var body: some View {
        if privileges.isEmpty {
            Text("None of its own.").font(.db(12)).foregroundStyle(Theme.textSecondary)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(privileges.enumerated()), id: \.offset) { index, privilege in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Label(privilege.resource.description, systemImage: icon(privilege.resource)).font(.db(12, .medium))
                            Text(privilege.actions.joined(separator: ", ")).font(.code(11)).foregroundStyle(Theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if let edit, isEditable(privilege.resource) { IconButton(symbol: "pencil", help: "Edit", size: 22) { edit(index) } }
                        if let remove { IconButton(symbol: "minus.circle", help: "Remove", size: 22) { remove(index) } }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                }
            }
        }
    }

    private func icon(_ resource: PrivilegeResource) -> String {
        switch resource {
        case .collection(_, let collection): collection.isEmpty ? "cylinder" : "tablecells"
        case .cluster: "server.rack"
        case .anyResource: "asterisk"
        case .other: "square.dashed"
        }
    }

    /// Resources of a kind PuggleDB doesn't edit (a built-in role's time-series buckets, say) can only be removed.
    private func isEditable(_ resource: PrivilegeResource) -> Bool {
        if case .other = resource { false } else { true }
    }
}

private struct RoleEditorView: View {
    @Bindable var state: RoleEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(state.isEditing ? "Edit Role “\(state.original?.role ?? "")”" : "Add Role to \(state.model.database)")
                .font(.db(15, .bold))
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    FieldRow("Role name") {
                        TextField("reportReader", text: $state.draft.role).textFieldStyle(.roundedBorder).disabled(state.isEditing)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            SectionTitle("Privileges")
                            Spacer()
                            Button("Add Privilege…") { state.addPrivilege() }
                        }
                        PrivilegeList(privileges: state.draft.privileges, edit: { state.editPrivilege(at: $0) },
                                      remove: { state.draft.privileges.remove(at: $0) })
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            SectionTitle("Inherits from")
                            Spacer()
                            Button("Add Roles…") { state.pickRoles() }
                        }
                        if state.draft.roles.isEmpty {
                            Text("No roles.").font(.db(12)).foregroundStyle(Theme.textSecondary)
                        } else {
                            RoleChips(roles: state.draft.roles, database: state.model.database) { role in state.draft.roles.removeAll { $0 == role } }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle("Restrictions")
                        FieldRow("Only from") {
                            TextField("Addresses or ranges: 192.0.2.0/24", text: $state.clientSources).textFieldStyle(.roundedBorder)
                        }
                        FieldRow("Only to") {
                            TextField("Server addresses or ranges", text: $state.serverAddresses).textFieldStyle(.roundedBorder)
                        }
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
                Button(state.isEditing ? "Save" : "Add Role") { Task { if await state.save() { close() } } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(state.isSaving)
            }
            .padding(14)
        }
        .frame(width: 580, height: 620)
        .sheet(item: $state.editingPrivilege) { editor in PrivilegeEditorView(state: editor) { state.editingPrivilege = nil } }
        .sheet(item: $state.picking) { request in RolePicker(request: request, session: state.model.session) { state.picking = nil } }
    }
}

/// Adds or edits one privilege: the resource, then its actions, grouped and searchable.
private struct PrivilegeEditorView: View {
    @Bindable var state: PrivilegeEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Privilege").font(.db(14, .bold))
            Picker("Resource", selection: $state.kind) {
                ForEach(PrivilegeEditorState.ResourceKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if state.kind == .collection {
                HStack {
                    TextField("Database (empty: every database)", text: $state.database).textFieldStyle(.roundedBorder)
                    Text(".").foregroundStyle(Theme.textTertiary)
                    TextField("Collection (empty: every collection)", text: $state.collection).textFieldStyle(.roundedBorder)
                }
                Text(state.resource.description).font(.db(11)).foregroundStyle(Theme.textSecondary)
            }
            TextField("Search actions", text: $state.search).textFieldStyle(.roundedBorder)
            List {
                ForEach(state.groups) { group in
                    Section(group.name) {
                        ForEach(group.actions) { action in
                            Toggle(isOn: Binding(get: { state.actions.contains(action.name) },
                                                 set: { if $0 { state.actions.insert(action.name) } else { state.actions.remove(action.name) } })) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(action.name).font(.code(11.5, .medium))
                                    Text(action.summary).font(.db(10.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            HStack {
                Text("\(state.actions.count) \(state.actions.count == 1 ? "action" : "actions")").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("OK") {
                    state.done(Privilege(resource: state.resource, actions: state.actions.sorted()))
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(state.actions.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 520, height: 600)
    }
}
