import AppKit
import Observation
import PuggleDBKit
import SwiftUI

// MARK: New Group and Edit Group

/// New Group… and Edit… of a group: its name and its users, then CREATE GROUP, or ALTER GROUP's RENAME TO, ADD USER
/// and DROP USER, for review.
@Observable
final class RedshiftAccessGroupForm {
    let original: RedshiftGroup?
    var name: String
    var members: [String]
    let users: [String]

    init(original: RedshiftGroup?, users: [String]) {
        self.original = original
        name = original?.name ?? ""
        members = original?.members ?? []
        self.users = users
    }

    /// The name Redshift keeps: a typed one folded, the group's own when it isn't changed.
    var keptName: String {
        if let original, name.trimmingCharacters(in: .whitespaces) == original.name { return original.name }
        return RedshiftAccessNames.newName(name)
    }

    var statements: [String] {
        guard let original else { return [RedshiftGroupSQL.create(keptName, users: members)] }
        var statements: [String] = []
        if keptName != original.name { statements.append(RedshiftGroupSQL.rename(original.name, to: keptName)) }
        return statements + RedshiftGroupSQL.membershipChanges(of: keptName, from: original.members, to: members)
    }

    var problem: String? {
        if keptName.isEmpty { return "Type the group’s name." }
        if keptName.lowercased() == "public" { return "A group can’t be named PUBLIC." }
        if original != nil, statements.isEmpty { return "Nothing is changed yet." }
        return nil
    }

    static func present(original: RedshiftGroup?, model: RedshiftAccessModel) {
        let state = RedshiftAccessGroupForm(original: original, users: model.principals.users.map(\.name).filter { $0 != "rdsdb" })
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let runner = model.runner() else { return nil }
            let name = state.keptName
            let review = RelationalChangeState(
                title: original == nil ? "Make the group \(name)?" : "Change the group \(original?.name ?? name)?",
                message: "Its users have what’s granted to it, in every database.", actionTitle: original == nil ? "Make Group" : "Change Group",
                connection: runner, change: RedshiftAccessModel.change(state.statements, database: model.connection.initialDatabase))
            review.onDone = { [weak model] in model?.changed(select: (.groups, name), notice: original == nil ? "\(name) was made." : "\(name) was changed.") }
            review.onPartlyApplied = { [weak model] in model?.changed(select: (.groups, name), notice: nil) }
            return review
        }
        RelationalFormFlow.present(original == nil ? "New Group" : "Edit Group", over: model.hostWindow, flow: flow, form: state) {
            RedshiftAccessGroupFormView(state: state, flow: flow, syntax: model.connection.dialect ?? RedshiftDialect())
        }
    }
}

private struct RedshiftAccessGroupFormView: View {
    @Bindable var state: RedshiftAccessGroupForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: state.original.map { "Edit \($0.name)" } ?? "New Group",
                            subtitle: "A group gathers users, the older way: what’s granted to it, its users have. Roles can do more.", flow: flow,
                            syntax: syntax, problem: state.problem, width: 500) {
            FieldRow("Name", width: 80) {
                VStack(alignment: .leading, spacing: 3) {
                    TextField("readers", text: $state.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Group name")
                    if let note = RedshiftAccessWords.nameNote(state.name, kept: state.keptName, what: "name") {
                        Text(note).font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            FieldRow("Users", width: 80) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(state.users, id: \.self) { user in
                            Toggle(user, isOn: Binding(get: { state.members.contains(user) }, set: { on in
                                if on, !state.members.contains(user) { state.members.append(user) } else if !on { state.members.removeAll { $0 == user } }
                            }))
                            .font(.code(12))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 80, idealHeight: 160, maxHeight: 260)
            }
        }
        .font(.db(12))
    }
}

// MARK: New Role and Edit Role

/// New Role… and Edit… of a role: its name and identity provider ID (and owner, for one that exists), then CREATE ROLE,
/// or ALTER ROLE's RENAME TO, EXTERNALID TO and OWNER TO, for review.
@Observable
final class RedshiftAccessRoleForm {
    let original: RedshiftRole?
    var name: String
    var externalID: String
    var owner: String
    let users: [String]

    init(original: RedshiftRole?, users: [String]) {
        self.original = original
        name = original?.name ?? ""
        externalID = original?.externalID ?? ""
        owner = original?.owner ?? ""
        self.users = users
    }

    var keptName: String {
        if let original, name.trimmingCharacters(in: .whitespaces) == original.name { return original.name }
        return RedshiftAccessNames.newName(name)
    }

    var statements: [String] {
        let id = externalID.trimmingCharacters(in: .whitespaces)
        guard let original else { return [RedshiftRoleSQL.create(keptName, externalID: id)] }
        var statements: [String] = []
        if keptName != original.name { statements.append(RedshiftRoleSQL.rename(original.name, to: keptName)) }
        if id != original.externalID, !id.isEmpty { statements.append(RedshiftRoleSQL.setExternalID(keptName, id)) }
        if !owner.isEmpty, owner != original.owner { statements.append(RedshiftRoleSQL.setOwner(keptName, to: owner)) }
        return statements
    }

    var problem: String? {
        if keptName.isEmpty { return "Type the role’s name." }
        if keptName.lowercased().hasPrefix("sys:") || keptName.lowercased().hasPrefix("ds:") { return "Names starting sys: and ds: are Redshift’s own." }
        if keptName.lowercased() == "public" { return "A role can’t be named PUBLIC." }
        if let original, !original.externalID.isEmpty, externalID.trimmingCharacters(in: .whitespaces).isEmpty {
            return "An identity provider ID can be changed, but not taken away."
        }
        if original != nil, statements.isEmpty { return "Nothing is changed yet." }
        return nil
    }

    static func present(original: RedshiftRole?, model: RedshiftAccessModel) {
        let state = RedshiftAccessRoleForm(original: original, users: model.principals.users.map(\.name).filter { $0 != "rdsdb" })
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let runner = model.runner() else { return nil }
            let name = state.keptName
            let review = RelationalChangeState(
                title: original == nil ? "Make the role \(name)?" : "Change the role \(original?.name ?? name)?",
                message: original == nil ? "It holds nothing, and no one has it, until something is granted." : "Users and roles that have it keep it.",
                actionTitle: original == nil ? "Make Role" : "Change Role", connection: runner,
                change: RedshiftAccessModel.change(state.statements, database: model.connection.initialDatabase))
            review.onDone = { [weak model] in model?.changed(select: (.roles, name), notice: original == nil ? "\(name) was made." : "\(name) was changed.") }
            review.onPartlyApplied = { [weak model] in model?.changed(select: (.roles, name), notice: nil) }
            return review
        }
        RelationalFormFlow.present(original == nil ? "New Role" : "Edit Role", over: model.hostWindow, flow: flow, form: state) {
            RedshiftAccessRoleFormView(state: state, flow: flow, syntax: model.connection.dialect ?? RedshiftDialect())
        }
    }
}

private struct RedshiftAccessRoleFormView: View {
    @Bindable var state: RedshiftAccessRoleForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: state.original.map { "Edit \($0.name)" } ?? "New Role",
                            subtitle: "A role holds privileges, other roles and system privileges, and is granted to users and roles.", flow: flow,
                            syntax: syntax, problem: state.problem, width: 520) {
            FieldRow("Name", width: 130) {
                VStack(alignment: .leading, spacing: 3) {
                    TextField("reporting", text: $state.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Role name")
                    if let note = RedshiftAccessWords.nameNote(state.name, kept: state.keptName, what: "name") {
                        Text(note).font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            FieldRow("Identity provider ID", width: 130) {
                TextField("None", text: $state.externalID).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Identity provider ID")
            }
            if state.original != nil {
                FieldRow("Owner", width: 130) {
                    Picker("Owner", selection: $state.owner) {
                        if !state.users.contains(state.owner) { Text(state.owner.isEmpty ? "None" : state.owner).tag(state.owner) }
                        ForEach(state.users, id: \.self) { user in Text(user).tag(user) }
                    }
                    .labelsHidden()
                    .frame(minWidth: 180)
                    .accessibilityLabel("Owner")
                }
            }
        }
        .font(.db(12))
    }
}

// MARK: Grant Role

/// Grant Role…: a role to a user (with the right to grant it on, if wanted) or to another role, which makes a hierarchy.
/// Either side can be fixed: the role (from the role's side) or the user or role that gets it (from theirs). A grant
/// that would make a loop is refused before it's sent.
@Observable
final class RedshiftAccessRoleGrantForm {
    let fixedRole: String?
    let fixedGrantee: RedshiftGrantee?
    var roleName = ""
    var granteeKind = RedshiftGrantee.Kind.user
    var granteeName = ""
    var adminOption = false
    let users: [String]
    let roles: [String]
    let grants: [RedshiftRoleGrant]

    init(role: String?, grantee: RedshiftGrantee?, users: [String], roles: [String], grants: [RedshiftRoleGrant]) {
        fixedRole = role
        fixedGrantee = grantee
        self.users = users
        self.roles = roles
        self.grants = grants
    }

    var role: String? { fixedRole ?? (roleName.isEmpty ? nil : roleName) }

    var grantee: RedshiftGrantee? {
        if let fixedGrantee { return fixedGrantee }
        return granteeName.isEmpty ? nil : RedshiftGrantee(kind: granteeKind, name: granteeName)
    }

    /// The names a grantee of the chosen kind can have: not the role itself.
    func names(_ kind: RedshiftGrantee.Kind) -> [String] {
        kind == .user ? users : roles.filter { $0 != fixedRole }
    }

    /// The roles the fixed grantee can be given: those it doesn't have yet.
    var offeredRoles: [String] {
        guard let fixedGrantee else { return roles }
        let held = Set(grants.filter { $0.grantee == fixedGrantee }.map(\.role))
        return roles.filter { !held.contains($0) && !(fixedGrantee.kind == .role && $0 == fixedGrantee.name) }
    }

    var problem: String? {
        guard let role else { return "Choose the role." }
        guard let grantee else { return "Choose who gets it." }
        if grants.contains(where: { $0.role == role && $0.grantee == grantee }), !adminOption { return "\(grantee.displayName) has \(role) already." }
        return RedshiftRoleSQL.grantRefusal(role, to: grantee, grants: grants)
    }

    static func present(role: String?, grantee: RedshiftGrantee?, model: RedshiftAccessModel) {
        let state = RedshiftAccessRoleGrantForm(role: role, grantee: grantee, users: model.principals.users.map(\.name).filter { $0 != "rdsdb" },
                                                roles: model.principals.roles.map(\.name), grants: model.principals.roleGrants)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let role = state.role, let grantee = state.grantee, let runner = model.runner() else { return nil }
            let admin = state.adminOption && grantee.kind == .user
            let review = RelationalChangeState(
                title: "Grant \(role) to \(grantee.displayName)?",
                message: "\(grantee.kind.title) \(grantee.displayName) may do what \(role) may" + (admin ? ", and grant \(role) to others." : "."),
                actionTitle: "Grant", connection: runner,
                change: RedshiftAccessModel.change([RedshiftRoleSQL.grant([role], to: grantee, withAdminOption: admin)], database: model.connection.initialDatabase))
            let select: (RedshiftAccessModel.Pane, String) = state.fixedRole != nil ? (.roles, role) : (grantee.kind == .role ? .roles : .users, grantee.name)
            review.onDone = { [weak model] in model?.changed(select: select, notice: "\(role) was granted to \(grantee.displayName).") }
            return review
        }
        RelationalFormFlow.present("Grant Role", over: model.hostWindow, flow: flow, form: state) {
            RedshiftAccessRoleGrantFormView(state: state, flow: flow, syntax: model.connection.dialect ?? RedshiftDialect())
        }
    }
}

private struct RedshiftAccessRoleGrantFormView: View {
    @Bindable var state: RedshiftAccessRoleGrantForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: state.fixedRole.map { "Grant \($0)" } ?? "Grant a Role to \(state.fixedGrantee?.displayName ?? "")",
                            subtitle: "A role granted to another role gives it everything the first may do: roles make hierarchies.", flow: flow,
                            syntax: syntax, problem: state.problem, width: 520) {
            if state.fixedRole == nil {
                FieldRow("Role", width: 80) {
                    Picker("Role", selection: $state.roleName) {
                        Text("Choose…").tag("")
                        ForEach(state.offeredRoles, id: \.self) { role in Text(role).tag(role) }
                    }
                    .labelsHidden()
                    .frame(minWidth: 200)
                    .accessibilityLabel("Role")
                }
            }
            if state.fixedGrantee == nil {
                FieldRow("To", width: 80) {
                    RedshiftAccessGranteePicker(kind: $state.granteeKind, name: $state.granteeName, kinds: [.user, .role], names: state.names)
                }
            }
            if state.grantee?.kind == .user {
                FieldRow("", width: 80) {
                    Toggle("It may grant the role to others (WITH ADMIN OPTION)", isOn: $state.adminOption)
                }
            }
        }
        .font(.db(12))
        .onChange(of: state.granteeKind) { state.granteeName = "" }
    }
}

// MARK: System Privileges

/// System Privileges…: the system privileges a role holds (CREATE USER, ACCESS SYSTEM TABLE…), on and off, then a GRANT
/// or REVOKE for each that changes. System privileges go only to roles.
@Observable
final class RedshiftAccessSystemPrivilegesForm {
    let role: String
    let original: [String]
    var chosen: Set<String>
    var search = ""

    init(role: String, held: [String]) {
        self.role = role
        original = held
        chosen = Set(held)
    }

    var privileges: [String] { RedshiftSystemPrivilege.all + original.filter { !RedshiftSystemPrivilege.all.contains($0) } }

    var shown: [String] { privileges.filter { RedshiftAccessWords.matches(search, $0) } }

    var statements: [String] {
        RedshiftRoleSQL.systemPrivilegeChanges(of: role, from: original, to: privileges.filter(chosen.contains))
    }

    var problem: String? { statements.isEmpty ? "Nothing is changed yet." : nil }

    static func present(role: String, held: [String], model: RedshiftAccessModel) {
        let state = RedshiftAccessSystemPrivilegesForm(role: role, held: held)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let runner = model.runner() else { return nil }
            let review = RelationalChangeState(
                title: "Change \(role)’s system privileges?", message: "Users and roles that have \(role) may do what its system privileges allow, in every database.",
                actionTitle: "Change", connection: runner, change: RedshiftAccessModel.change(state.statements, database: model.connection.initialDatabase))
            review.onDone = { [weak model] in model?.changed(select: (.roles, role), notice: "\(role)’s system privileges were changed.") }
            return review
        }
        RelationalFormFlow.present("System Privileges", over: model.hostWindow, flow: flow, form: state, resizable: true) {
            RedshiftAccessSystemPrivilegesView(state: state, flow: flow, syntax: model.connection.dialect ?? RedshiftDialect())
        }
    }
}

private struct RedshiftAccessSystemPrivilegesView: View {
    @Bindable var state: RedshiftAccessSystemPrivilegesForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "System Privileges of \(state.role)", subtitle: "What users and roles that have it may do beyond objects’ privileges.",
                            flow: flow, syntax: syntax, problem: state.problem, width: 520) {
            RelationalSearchField(text: $state.search, placeholder: "Search system privileges", width: 220)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(state.shown, id: \.self) { privilege in
                        Toggle(privilege, isOn: Binding(get: { state.chosen.contains(privilege) }, set: { on in
                            if on { state.chosen.insert(privilege) } else { state.chosen.remove(privilege) }
                        }))
                        .font(.code(12))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 200, idealHeight: 340, maxHeight: 480)
        }
        .font(.db(12))
    }
}

// MARK: IAM roles

/// Grant… of IAM roles: which IAM roles (their ARNs, the default IAM role, or every one) a user, role, group or PUBLIC
/// may have Redshift use, and for what (COPY, UNLOAD, external functions, CREATE MODEL, or all of them).
@Observable
final class RedshiftAccessAssumeRoleForm {
    enum Which: String, CaseIterable, Identifiable {
        case named = "These IAM roles"
        case defaultRole = "The default IAM role"
        case every = "Every IAM role"
        var id: Self { self }
    }

    var which = Which.named
    var arns = ""
    var granteeKind = RedshiftGrantee.Kind.user
    var granteeName = ""
    var commands: Set<RedshiftAssumeRoleCommand> = [.copy, .unload]
    let principals: RedshiftAccessPrincipals

    init(principals: RedshiftAccessPrincipals) {
        self.principals = principals
    }

    var roles: [String] {
        switch which {
        case .named:
            arns.split(whereSeparator: { $0.isNewline || $0 == "," }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        case .defaultRole: ["default"]
        case .every: ["ALL"]
        }
    }

    var grantee: RedshiftGrantee? {
        granteeKind == .public ? .everyone : granteeName.isEmpty ? nil : RedshiftGrantee(kind: granteeKind, name: granteeName)
    }

    /// The commands GRANT names: ALL alone when it's chosen.
    var chosenCommands: [RedshiftAssumeRoleCommand] {
        commands.contains(.all) ? [.all] : RedshiftAssumeRoleCommand.allCases.filter(commands.contains)
    }

    func names(_ kind: RedshiftGrantee.Kind) -> [String] {
        switch kind {
        case .user: principals.users.map(\.name).filter { $0 != "rdsdb" }
        case .group: principals.groups.map(\.name)
        case .role: principals.roles.map(\.name)
        default: []
        }
    }

    var problem: String? {
        if roles.isEmpty { return "Type the IAM roles’ ARNs, one a line." }
        if which == .named, let wrong = roles.first(where: { !$0.hasPrefix("arn:") }) { return "“\(wrong)” isn’t an IAM role’s ARN (arn:aws:iam::…:role/…)." }
        if grantee == nil { return "Choose who may use them." }
        if chosenCommands.isEmpty { return "Choose what they may be used for." }
        return nil
    }

    static func present(model: RedshiftAccessModel) {
        let state = RedshiftAccessAssumeRoleForm(principals: model.principals)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let grantee = state.grantee, let runner = model.runner() else { return nil }
            let review = RelationalChangeState(
                title: "Let \(grantee.kind == .public ? "every user" : grantee.displayName) use \(state.roles.count == 1 ? "an IAM role" : "IAM roles")?",
                message: "Redshift takes on those IAM roles for its COPY, UNLOAD, external functions or CREATE MODEL, as chosen. Only a superuser may grant this.",
                actionTitle: "Grant", connection: runner,
                change: RedshiftAccessModel.change([RedshiftAssumeRoleSQL.grant(state.roles, to: grantee, for: state.chosenCommands)],
                                                   database: model.connection.initialDatabase))
            review.onDone = { [weak model] in model?.changed(select: nil, notice: "The IAM roles were granted to \(grantee.kind == .public ? "PUBLIC" : grantee.displayName).") }
            return review
        }
        RelationalFormFlow.present("Grant IAM Roles", over: model.hostWindow, flow: flow, form: state) {
            RedshiftAccessAssumeRoleFormView(state: state, flow: flow, syntax: model.connection.dialect ?? RedshiftDialect())
        }
    }
}

private struct RedshiftAccessAssumeRoleFormView: View {
    @Bindable var state: RedshiftAccessAssumeRoleForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Grant IAM Roles", subtitle: "GRANT ASSUMEROLE: who may have Redshift use which IAM roles.", flow: flow, syntax: syntax,
                            problem: state.problem, width: 560) {
            FieldRow("IAM roles", width: 90) {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Which", selection: $state.which) {
                        ForEach(RedshiftAccessAssumeRoleForm.Which.allCases) { which in Text(which.rawValue).tag(which) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .accessibilityLabel("Which IAM roles")
                    if state.which == .named {
                        TextEditor(text: $state.arns).font(.code(11.5)).frame(height: 60)
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.fieldBorder))
                            .accessibilityLabel("IAM role ARNs, one a line")
                        Text("One ARN a line: arn:aws:iam::123456789012:role/Loader").font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            FieldRow("To", width: 90) {
                RedshiftAccessGranteePicker(kind: $state.granteeKind, name: $state.granteeName, kinds: [.user, .role, .group, .public], names: state.names)
            }
            FieldRow("For", width: 90) {
                HStack(spacing: 10) {
                    ForEach(RedshiftAssumeRoleCommand.allCases) { command in
                        Toggle(command.title, isOn: Binding(get: { state.commands.contains(command) }, set: { on in
                            if on { state.commands.insert(command) } else { state.commands.remove(command) }
                        }))
                    }
                }
            }
        }
        .font(.db(12))
        .onChange(of: state.granteeKind) { state.granteeName = "" }
    }
}
