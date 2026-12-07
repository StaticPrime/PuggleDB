import AppKit
import Observation
import PuggleDBKit
import SwiftUI

// MARK: New Role, New Database Role, Rename and Comment

/// New Role…, New Database Role…, Rename… and Comment… of a role or database role: a name, a comment or both, then the
/// statement for review.
@Observable
final class SnowflakeRoleNameFormState {
    enum Purpose {
        case newRole
        /// A role of this database.
        case newDatabaseRole(String)
        case rename(SnowflakeGrantee, comment: String)
        case comment(SnowflakeGrantee, comment: String)
    }

    let purpose: Purpose
    var name = ""
    var comment = ""

    init(_ purpose: Purpose) {
        self.purpose = purpose
        switch purpose {
        case .newRole, .newDatabaseRole: break
        case .rename(let role, let comment):
            name = role.name
            self.comment = comment
        case .comment(_, let comment):
            self.comment = comment
        }
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    var asksName: Bool { if case .comment = purpose { false } else { true } }

    var asksComment: Bool { if case .rename = purpose { false } else { true } }

    var title: String {
        switch purpose {
        case .newRole: "New Role"
        case .newDatabaseRole(let database): "New Role in \(database)"
        case .rename(let role, _): "Rename \(role.displayName)"
        case .comment(let role, _): "Comment on \(role.displayName)"
        }
    }

    var subtitle: String {
        switch purpose {
        case .newRole: "An account role: granted to users and other roles, it holds privileges anywhere in the account."
        case .newDatabaseRole: "A database role holds privileges in its database only, and is granted to roles (never to users)."
        case .rename: "Users and roles that have it keep it under its new name."
        case .comment: "An empty comment removes it."
        }
    }

    var problem: String? {
        if asksName, trimmedName.isEmpty { return "Type the role’s name." }
        if asksName, trimmedName.contains("\"") { return "A role’s name can’t have a double quote in it." }
        if case .rename(let role, _) = purpose, trimmedName == role.name { return "Type its new name." }
        if case .comment(_, let old) = purpose, comment == old { return "The comment is as it was." }
        return nil
    }

    /// The statement, what the review says, what to select after, and what the notice says.
    var plan: (statement: String, title: String, message: String, select: (SnowflakeUsersAndRolesModel.Pane, String), notice: String) {
        let name = trimmedName
        switch purpose {
        case .newRole:
            return (SnowflakeRoleSQL.create(name, comment: comment), "Make the role \(name)?", "It has no privileges and no one has it until they’re granted.",
                    (.roles, name), "\(name) was made.")
        case .newDatabaseRole(let database):
            return (SnowflakeRoleSQL.createDatabaseRole(database, name, comment: comment), "Make the database role \(database).\(name)?",
                    "It has no privileges and no role has it until they’re granted.", (.databaseRoles, name), "\(database).\(name) was made.")
        case .rename(let role, _):
            let statement = role.kind == .databaseRole ? SnowflakeRoleSQL.renameDatabaseRole(role.database ?? "", role.name, to: name)
                : SnowflakeRoleSQL.rename(role.name, to: name)
            return (statement, "Rename \(role.displayName) to \(name)?", "SQL saved elsewhere that names it the old way must be changed.",
                    (role.kind == .databaseRole ? .databaseRoles : .roles, name), "\(role.displayName) is now \(name).")
        case .comment(let role, _):
            let statement = role.kind == .databaseRole ? SnowflakeRoleSQL.setDatabaseRoleComment(role.database ?? "", role.name, comment)
                : SnowflakeRoleSQL.setComment(role.name, comment)
            return (statement, "Change \(role.displayName)’s comment?", comment.isEmpty ? "Its comment is removed." : "",
                    (role.kind == .databaseRole ? .databaseRoles : .roles, role.name), "\(role.displayName)’s comment was changed.")
        }
    }

    static func present(_ purpose: Purpose, model: SnowflakeUsersAndRolesModel) {
        let state = SnowflakeRoleNameFormState(purpose)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let runner = model.runner() else { return nil }
            let plan = state.plan
            let notes = state.asksName ? [SnowflakeGrantWords.caseNote(state.trimmedName, what: "role")].compactMap { $0 } : []
            let review = RelationalChangeState(title: plan.title, message: plan.message, actionTitle: state.asksName ? (state.title.hasPrefix("Rename") ? "Rename" : "Make Role")
                                               : "Change Comment", connection: runner,
                                               change: RelationalChange(statements: [plan.statement], mode: .eachOnItsOwn, database: ""), notes: notes)
            review.onDone = { [weak model] in model?.changed(select: plan.select, notice: plan.notice) }
            return review
        }
        RelationalFormFlow.present(state.title, over: model.hostWindow, flow: flow, form: state) {
            SnowflakeRoleNameView(state: state, flow: flow, syntax: model.connection.dialect ?? SnowflakeDialect())
        }
    }
}

private struct SnowflakeRoleNameView: View {
    @Bindable var state: SnowflakeRoleNameFormState
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: state.title, subtitle: state.subtitle, flow: flow, syntax: syntax, problem: state.problem, width: 500) {
            if state.asksName {
                FieldRow("Name", width: 80) {
                    VStack(alignment: .leading, spacing: 3) {
                        TextField("ANALYST", text: $state.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Role name")
                        if let note = SnowflakeGrantWords.caseNote(state.name, what: "role") {
                            Text(note).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if state.asksComment {
                FieldRow("Comment", width: 80) {
                    TextField("None", text: $state.comment).textFieldStyle(.roundedBorder).accessibilityLabel("Comment")
                }
            }
        }
        .font(.db(12))
    }
}

// MARK: Grant Role

/// Grant Role…: a role to a user or another role (`GRANT ROLE … TO …`), or a database role to a role or another of its
/// database's roles. Either side can be fixed: the role (from the role's side) or the user (from the user's).
@Observable
final class SnowflakeRoleGrantFormState {
    /// The role granted, when it's fixed.
    let fixedRole: SnowflakeGrantee?
    /// Who it's granted to, when that's fixed (a user).
    let fixedGrantee: SnowflakeGrantee?
    var roleName = ""
    var granteeKind: SnowflakeGrantee.Kind
    var granteeName = ""
    let users: [String]
    let roles: [String]
    /// The roles of the fixed database role's database.
    let databaseRoles: [String]

    init(role: SnowflakeGrantee?, grantee: SnowflakeGrantee?, users: [String], roles: [String], databaseRoles: [String]) {
        fixedRole = role
        fixedGrantee = grantee
        granteeKind = role?.kind == .databaseRole ? .role : .user
        self.users = users
        self.roles = roles
        self.databaseRoles = databaseRoles
    }

    /// The kinds of grantee the role can go to.
    var granteeKinds: [SnowflakeGrantee.Kind] {
        fixedRole?.kind == .databaseRole ? [.role, .databaseRole] : [.user, .role]
    }

    /// The names a grantee of the chosen kind can have: not the role itself.
    var granteeNames: [String] {
        switch granteeKind {
        case .user: users
        case .databaseRole: databaseRoles.filter { $0 != fixedRole?.name }
        default: roles.filter { fixedRole?.kind != .role || $0 != fixedRole?.name }
        }
    }

    var role: SnowflakeGrantee? {
        if let fixedRole { return fixedRole }
        return roleName.isEmpty ? nil : .role(roleName)
    }

    var grantee: SnowflakeGrantee? {
        if let fixedGrantee { return fixedGrantee }
        guard !granteeName.isEmpty else { return nil }
        if granteeKind == .databaseRole { return .databaseRole(fixedRole?.database ?? "", granteeName) }
        return SnowflakeGrantee(kind: granteeKind, name: granteeName)
    }

    var problem: String? {
        guard let role else { return "Choose the role." }
        guard let grantee else { return "Choose who gets it." }
        return SnowflakeRoleSQL.grantRefusal(role, to: grantee)
    }

    static func present(role: SnowflakeGrantee?, grantee: SnowflakeGrantee?, model: SnowflakeUsersAndRolesModel) {
        let databaseRoles = role?.kind == .databaseRole ? model.databaseRoles.filter { $0.database == role?.database }.map(\.name) : []
        let state = SnowflakeRoleGrantFormState(role: role, grantee: grantee, users: model.users.map(\.name),
                                                roles: model.roles.map(\.name).filter { $0 != "PUBLIC" || role != nil }, databaseRoles: databaseRoles)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let role = state.role, let grantee = state.grantee, let runner = model.runner() else { return nil }
            let review = RelationalChangeState(
                title: "Grant \(role.displayName) to \(grantee.displayName)?",
                message: "\(grantee.kind.title) \(grantee.displayName) may do what \(role.displayName) may do"
                    + (grantee.kind == .user ? ", using it as its role or among its secondary roles." : "."),
                actionTitle: "Grant", connection: runner,
                change: RelationalChange(statements: [SnowflakeRoleSQL.grant(role, to: grantee)], mode: .eachOnItsOwn, database: ""))
            let select: (SnowflakeUsersAndRolesModel.Pane, String) = state.fixedGrantee != nil ? (.users, grantee.name)
                : (role.kind == .databaseRole ? .databaseRoles : .roles, role.name)
            review.onDone = { [weak model] in model?.changed(select: select, notice: "\(role.displayName) was granted to \(grantee.displayName).") }
            return review
        }
        RelationalFormFlow.present("Grant Role", over: model.hostWindow, flow: flow, form: state) {
            SnowflakeRoleGrantView(state: state, flow: flow, syntax: model.connection.dialect ?? SnowflakeDialect())
        }
    }
}

private struct SnowflakeRoleGrantView: View {
    @Bindable var state: SnowflakeRoleGrantFormState
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: state.fixedRole.map { "Grant \($0.displayName)" } ?? "Grant a Role to \(state.fixedGrantee?.displayName ?? "")",
                            subtitle: "What the role may do, the user or role it’s granted to may do too.", flow: flow, syntax: syntax,
                            problem: state.problem, width: 500) {
            if state.fixedRole == nil {
                FieldRow("Role", width: 80) {
                    Picker("Role", selection: $state.roleName) {
                        Text("Choose a Role").tag("")
                        ForEach(state.roles, id: \.self) { role in Text(role).tag(role) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Role")
                }
            }
            if state.fixedGrantee == nil {
                FieldRow("To", width: 80) {
                    Picker("Kind", selection: $state.granteeKind) {
                        ForEach(state.granteeKinds, id: \.self) { kind in Text(kind.title).tag(kind) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .accessibilityLabel("Grant to a")
                    .onChange(of: state.granteeKind) { state.granteeName = "" }
                }
                FieldRow("", width: 80) {
                    Picker("Name", selection: $state.granteeName) {
                        Text("Choose One").tag("")
                        ForEach(state.granteeNames, id: \.self) { name in Text(name).tag(name) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Grantee")
                }
            }
        }
        .font(.db(12))
    }
}
