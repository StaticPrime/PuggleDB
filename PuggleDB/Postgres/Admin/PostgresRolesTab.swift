import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Roles tab: every role on the server, those that can log in (users) and the groups, with their attributes and
/// memberships, the server's built-in `pg_` roles kept apart; and the commands to add, change and drop roles and to put
/// them in groups. What changes runs as the statements the editor shows, in one transaction.
@Observable
final class PostgresRolesModel: PostgresAdminModel {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case login = "Can Log In"
        case groups = "Groups"
        var id: Self { self }
    }

    let connection: PostgresOpenConnection
    let session: any PostgresSession
    private(set) var roles: [PGRole] = []
    var filter: Filter = .all
    var showsBuiltin = false
    var search = ""
    /// The roles selected, by their names' scalars (`PGRole.id`): of two whose names differ only in how an accent is
    /// written, each is selected on its own.
    var selection: Set<ScalarName> = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var notice: (text: String, isError: Bool)?
    var editor: PostgresRoleEditorState?
    var dropping: PostgresRoleDropState?
    var picking: PostgresRolePickerRequest?
    @ObservationIgnored weak var hostWindow: NSWindow?

    /// What changing roles takes, said when the server refuses it.
    static let needs = "Changing roles takes the CREATEROLE attribute (and the right to grant a group, to change who’s in it), or a superuser."

    init(connection: PostgresOpenConnection, session: any PostgresSession) {
        self.connection = connection
        self.session = session
    }

    var isReadOnly: Bool { connection.isReadOnly }

    /// The server's own roles that the filter and the search let through.
    var shownRoles: [PGRole] {
        roles.filter { role in
            guard !role.isPredefined, matchesSearch(role) else { return false }
            switch filter {
            case .all: return true
            case .login: return role.canLogin
            case .groups: return !role.canLogin
            }
        }
    }

    /// The built-in roles, when they're shown.
    var shownBuiltinRoles: [PGRole] {
        showsBuiltin && filter != .login ? roles.filter { $0.isPredefined && matchesSearch($0) } : []
    }

    var selectedRoles: [PGRole] { roles.filter { selection.contains($0.id) } }

    /// The one role selected, when it can be changed.
    var editableSelection: PGRole? {
        guard selectedRoles.count == 1, let role = selectedRoles.first, !role.isPredefined else { return nil }
        return role
    }

    private func matchesSearch(_ role: PGRole) -> Bool {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return true }
        return role.name.localizedCaseInsensitiveContains(text) || (role.comment ?? "").localizedCaseInsensitiveContains(text)
            || role.memberOf.contains { $0.localizedCaseInsensitiveContains(text) }
    }

    /// The roles that are members of `name` (scalar by scalar, as PostgreSQL tells roles apart).
    func members(of name: String) -> [String] {
        roles.filter { $0.memberOf.containsByScalars(name) }.map(\.name)
    }

    func role(named name: String) -> PGRole? {
        roles.first { ScalarName.same($0.name, name) }
    }

    // MARK: Loading

    func load() {
        isLoading = true
        let session = session
        Task {
            defer {
                isLoading = false
                hasLoaded = true
            }
            do {
                roles = try await PGRoles.roles(session: session)
                selection = selection.intersection(Set(roles.map(\.id)))
            } catch {
                notice = (PostgresAdmin.message(error), true)
            }
        }
    }

    /// Runs statements that change roles, in one transaction, then lists the roles again. Returns why they couldn't
    /// run, or nil when they did (and says `done`).
    func run(_ statements: [String], done: String) async -> String? {
        guard !isReadOnly else { return "“\(connection.name)” is read-only: PuggleDB never changes a read-only connection." }
        do {
            try await PostgresAdmin.run(statements, in: session.profile.initialDatabase, session: session)
            notice = (done, false)
            load()
            return nil
        } catch {
            return PostgresAdmin.message(error, needs: Self.needs)
        }
    }

    // MARK: Commands

    func add() {
        guard !isReadOnly else { return }
        editor = PostgresRoleEditorState(model: self, original: nil, canLogin: filter != .groups)
    }

    func edit(_ role: PGRole) {
        guard !role.isPredefined, !isReadOnly else { return }
        editor = PostgresRoleEditorState(model: self, original: role)
    }

    func drop(_ role: PGRole) {
        guard !role.isPredefined, !isReadOnly else { return }
        dropping = PostgresRoleDropState(model: self, role: role)
    }

    /// Add to Groups…: the selected roles become members of the groups chosen.
    func addSelectedToGroups() {
        let chosen = selectedRoles.filter { !$0.isPredefined }
        guard !chosen.isEmpty, !isReadOnly else { return }
        let held = chosen.count == 1 ? Set(chosen[0].memberOf.map(ScalarName.init)) : []
        let title = chosen.count == 1 ? "Add “\(chosen[0].name)” to Groups" : "Add \(chosen.count) Roles to Groups"
        picking = PostgresRolePickerRequest(title: title, message: "Members have the groups’ privileges, and can take on their identity.",
                                            roles: roles, chosen: held, excluded: Set(chosen.map { ScalarName($0.name) }), action: "Add") { [weak self] groups in
            self?.add(chosen.map(\.name), to: groups)
        }
    }

    private func add(_ names: [String], to groups: [String]) {
        var statements: [String] = []
        for name in names {
            guard let role = role(named: name) else { continue }
            var changed = role
            changed.memberOf = role.memberOf + groups.filter { !role.memberOf.containsByScalars($0) }
            statements += PGRoles.alterSQL(from: role, to: changed, password: nil)
        }
        let done = groups.count == 1 ? "Added to “\(groups[0])”." : "Added to \(groups.count) groups."
        Task {
            if let failure = await run(statements, done: done) { notice = (failure, true) }
        }
    }

    /// Takes a role out of a group (a membership chip's ×).
    func revoke(_ group: String, from role: PGRole) {
        guard !isReadOnly, !role.isPredefined else { return }
        var changed = role
        changed.memberOf.removeAll { ScalarName.same($0, group) }
        let statements = PGRoles.alterSQL(from: role, to: changed, password: nil)
        Task {
            if let failure = await run(statements, done: "“\(role.name)” is no longer in “\(group)”.") { notice = (failure, true) }
        }
    }

    /// The statement that makes the role as it is now, in a console (without its password, which the server never shows).
    func openDefinition(_ role: PGRole) {
        guard let workspace = connection.workspace else { return }
        let session = session
        let database = session.profile.initialDatabase
        let connection = connection
        Task {
            do {
                let sql = try await PostgresDDL.definition(of: .role(role.name), session: session)
                workspace.openConsole(in: connection, database: database, script: sql)
            } catch {
                notice = (PostgresAdmin.message(error), true)
            }
        }
    }

    func copyNames(_ names: [String]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(names.map(PostgresSQL.quoteIdentifier).joined(separator: ", "), forType: .string)
    }

    func close() {}
}

#if DEBUG
extension PostgresRolesModel {
    /// Lists `roles` as if they were read, for the self-test's checks, which have no server to read them from.
    func show(_ roles: [PGRole]) {
        self.roles = roles
    }
}
#endif

// MARK: The tab

struct PostgresRolesView: View {
    @Bindable var model: PostgresRolesModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresToolHeader(connection: model.connection, tool: "Roles") {
                BarButton(title: "Add Role", symbol: "person.badge.plus", help: "Add a role to \(model.connection.name)", isDisabled: model.isReadOnly) {
                    model.add()
                }
                BarButton(symbol: "pencil", help: "Edit the selected role", isDisabled: model.editableSelection == nil || model.isReadOnly) {
                    if let role = model.editableSelection { model.edit(role) }
                }
                BarButton(title: "Add to Groups", symbol: "person.2.badge.plus", help: "Make the selected roles members of groups",
                          isDisabled: model.selectedRoles.allSatisfy(\.isPredefined) || model.isReadOnly) {
                    model.addSelectedToGroups()
                }
                BarButton(symbol: "trash", help: "Drop the selected role", isDisabled: model.editableSelection == nil || model.isReadOnly) {
                    if let role = model.editableSelection { model.drop(role) }
                }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Refresh") { model.load() }
            }
            Divider()
            PostgresToolFilterBar {
                Picker("Show", selection: $model.filter) {
                    ForEach(PostgresRolesModel.Filter.allCases) { filter in Text(filter.rawValue).tag(filter) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                Toggle("Built-in Roles", isOn: $model.showsBuiltin)
                    .help("Show the server’s own pg_ roles, which grant ready-made sets of privileges")
                Spacer()
                PostgresSearchField(text: $model.search, placeholder: "Search roles")
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            ZStack {
                table
                if model.shownRoles.isEmpty && model.shownBuiltinRoles.isEmpty && model.hasLoaded && model.notice?.isError != true {
                    EmptyStateView(symbol: "person.2", title: model.search.isEmpty ? "No Roles" : "No Matches",
                                   message: model.search.isEmpty ? emptyMessage : "No role’s name or comment has “\(model.search)” in it.",
                                   buttonTitle: model.isReadOnly || !model.search.isEmpty ? nil : "Add Role…") { model.add() }
                }
            }
            Divider()
            PostgresStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(summary)
                Spacer()
                if !model.isReadOnly {
                    Text("Click × on a group to take the role out of it.").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .background(Theme.surface)
        .sheet(item: $model.editor) { editor in PostgresRoleEditorView(state: editor) { model.editor = nil } }
        .sheet(item: $model.dropping) { state in PostgresRoleDropView(state: state) { model.dropping = nil } }
        .sheet(item: $model.picking) { request in PostgresRolePicker(request: request) { model.picking = nil } }
        .onAppear { if !model.hasLoaded && !model.isLoading { model.load() } }
    }

    private var emptyMessage: String {
        switch model.filter {
        case .all: "The server has no roles of its own yet."
        case .login: "No role can log in."
        case .groups: "No group roles yet: a group is a role that can’t log in, whose privileges its members share."
        }
    }

    private var summary: String {
        let own = model.roles.filter { !$0.isPredefined }
        let login = own.filter(\.canLogin).count
        let groups = own.count - login
        return "\(own.count) \(own.count == 1 ? "role" : "roles"): \(login) can log in, \(groups) \(groups == 1 ? "group" : "groups")"
    }

    private var table: some View {
        Table(of: PGRole.self, selection: $model.selection) {
            TableColumn("Role") { role in
                HStack(spacing: 6) {
                    Image(systemName: symbol(role)).foregroundStyle(role.isPredefined ? Theme.textTertiary : Theme.accent).frame(width: 16)
                    Text(role.name).font(.db(12.5, .medium)).foregroundStyle(role.isPredefined ? Theme.textSecondary : Theme.textPrimary)
                    if ScalarName.same(role.name, model.session.user) {
                        PostgresBadge(text: "You", color: Theme.success)
                            .help("The role this connection signed in as")
                    }
                }
                .help(role.isPredefined ? PostgresRoleText.builtinSummary(role.name) : role.canLogin ? "Can log in" : "A group: can’t log in")
            }
            .width(min: 100, ideal: 130)
            TableColumn("Attributes") { role in
                HStack(spacing: 4) {
                    if role.isPredefined {
                        Text(PostgresRoleText.builtinSummary(role.name)).foregroundStyle(Theme.textTertiary).lineLimit(1)
                    } else {
                        if role.canLogin { PostgresBadge(text: "Login", color: Theme.success) }
                        ForEach(PostgresRoleText.attributes(role), id: \.self) { attribute in
                            PostgresBadge(text: attribute, color: attribute == "Superuser" ? Theme.danger : Theme.accentText)
                        }
                    }
                }
            }
            .width(min: 100, ideal: 170)
            TableColumn("Member Of") { role in
                PostgresRoleChips(names: role.memberOf, isBuiltin: { $0.hasPrefix("pg_") },
                                  remove: model.isReadOnly || role.isPredefined ? nil : { group in model.revoke(group, from: role) })
            }
            .width(min: 90, ideal: 160)
            TableColumn("Members") { role in
                Text(model.members(of: role.name).joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .width(min: 60, ideal: 100)
            TableColumn("Connections") { role in
                Text(role.isPredefined ? "" : role.connectionLimit < 0 ? "No limit" : "Up to \(role.connectionLimit)")
                    .foregroundStyle(Theme.textSecondary)
            }
            .width(min: 60, ideal: 75)
            TableColumn("Password Expires") { role in
                if let date = role.validUntil {
                    Text(date.formatted(date: .abbreviated, time: .omitted))
                        .foregroundStyle(date < Date() ? Theme.danger : Theme.textSecondary)
                        .help(date < Date() ? "The password has expired: the role can’t log in with it." : "")
                } else {
                    Text(role.isPredefined || !role.canLogin ? "" : "Never").foregroundStyle(Theme.textTertiary)
                }
            }
            .width(min: 80, ideal: 105)
            TableColumn("Comment") { role in
                Text(role.comment ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1).help(role.comment ?? "")
            }
            .width(min: 80, ideal: 120)
        } rows: {
            Section("Roles") {
                ForEach(model.shownRoles) { role in TableRow(role) }
            }
            if !model.shownBuiltinRoles.isEmpty {
                Section("Built-in Roles") {
                    ForEach(model.shownBuiltinRoles) { role in TableRow(role) }
                }
            }
        }
        .font(.db(12))
        .contextMenu(forSelectionType: ScalarName.self) { names in
            contextMenu(names)
        } primaryAction: { names in
            if names.count == 1, let role = names.first.flatMap({ model.role(named: $0.text) }), !role.isPredefined, !model.isReadOnly {
                model.edit(role)
            }
        }
    }

    @ViewBuilder private func contextMenu(_ names: Set<ScalarName>) -> some View {
        let chosen = model.roles.filter { names.contains($0.id) }
        if chosen.count == 1, let role = chosen.first {
            if !role.isPredefined {
                Button("Edit Role…") { model.edit(role) }.disabled(model.isReadOnly)
            }
            Button("Open CREATE ROLE in a Console") { model.openDefinition(role) }
                .disabled(role.isPredefined)
        }
        if !chosen.isEmpty {
            Button(chosen.count == 1 ? "Add to Groups…" : "Add \(chosen.count) Roles to Groups…") {
                model.selection = names
                model.addSelectedToGroups()
            }
            .disabled(model.isReadOnly || chosen.allSatisfy(\.isPredefined))
            Button(chosen.count == 1 ? "Copy Name" : "Copy Names") { model.copyNames(chosen.map(\.name)) }
            if chosen.count == 1, let role = chosen.first, !role.isPredefined {
                Divider()
                Button("Drop Role…") { model.drop(role) }.disabled(model.isReadOnly)
            }
        } else {
            Button("Add Role…") { model.add() }.disabled(model.isReadOnly)
        }
    }

    private func symbol(_ role: PGRole) -> String {
        if role.isPredefined { return "shield" }
        if role.isSuperuser { return "person.crop.circle.badge.exclamationmark" }
        return role.canLogin ? "person.crop.circle" : "person.2.circle"
    }
}

/// A role's groups as small capsules, each with a button to take the role out of it.
struct PostgresRoleChips: View {
    let names: [String]
    var isBuiltin: (String) -> Bool = { _ in false }
    var remove: ((String) -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            ForEach(names, id: \.scalarName) { name in
                HStack(spacing: 3) {
                    Image(systemName: isBuiltin(name) ? "shield.fill" : "person.2.fill").font(.system(size: 8))
                    Text(name)
                    if let remove {
                        Button { remove(name) } label: { Image(systemName: "xmark").font(.system(size: 7, weight: .bold)) }
                            .buttonStyle(.plain)
                            .help("Take it out of \(name)")
                    }
                }
                .font(.db(10.5, .medium))
                .foregroundStyle(isBuiltin(name) ? Theme.onSelection : Theme.success)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(isBuiltin(name) ? Theme.selection : Theme.success.opacity(0.14)))
                .fixedSize()
            }
        }
    }
}
