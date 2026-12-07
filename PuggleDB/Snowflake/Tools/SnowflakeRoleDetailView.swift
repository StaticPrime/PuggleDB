import AppKit
import PuggleDBKit
import SwiftUI

/// The selected role's (or database role's) side of Users and Roles: its commands, then Overview (its facts, who has it
/// and the roles it has) or Privileges (what it may do to each object, from SHOW GRANTS TO ROLE).
struct SnowflakeRoleDetailView: View {
    @Bindable var model: SnowflakeUsersAndRolesModel
    let role: SnowflakeGrantee

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: role.kind == .databaseRole ? "cylinder.fill" : "person.badge.key.fill").foregroundStyle(Theme.accent)
                Text(role.displayName).font(.db(14, .semibold)).lineLimit(1).truncationMode(.middle).textSelection(.enabled).layoutPriority(1)
                if let account = model.selectedRole, model.pane == .roles {
                    if account.isSystem { RelationalBadge(text: "Snowflake’s own", color: Theme.textSecondary, symbol: "lock.shield") }
                    if account.isCurrent { RelationalBadge(text: "Current", color: Theme.accentText).help("The session’s role") }
                }
                Spacer(minLength: 0)
                if model.isLoadingDetail { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            Picker("Pane", selection: $model.rolePane) {
                ForEach(SnowflakeUsersAndRolesModel.RolePane.allCases) { pane in Text(pane.rawValue).tag(pane) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .accessibilityLabel("Role pane")
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            actions
            Divider()
            Group {
                switch model.rolePane {
                case .overview: SnowflakeRoleOverview(model: model, role: role)
                case .privileges: SnowflakeRolePrivileges(model: model, role: role)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.canvas)
    }

    private var actions: some View {
        HStack(spacing: 4) {
            let refusal = model.changeRefusal
            let ownRefusal = model.pane == .roles ? model.roleRefusal : refusal
            BarButton(title: "Grant Role…", symbol: "person.badge.plus", help: refusal ?? "Grant \(role.displayName) to a user or role", isDisabled: refusal != nil) {
                model.grantSelectedRole()
            }
            BarButton(title: "Rename…", symbol: "pencil", help: ownRefusal ?? "Rename \(role.displayName)", isDisabled: ownRefusal != nil) { model.renameSelectedRole() }
            BarButton(title: "Comment…", symbol: "text.bubble", help: refusal ?? "Change its comment", isDisabled: refusal != nil) { model.commentSelectedRole() }
            Spacer()
            BarButton(title: "Drop…", symbol: "trash", help: ownRefusal ?? "Drop \(role.displayName)", isDisabled: ownRefusal != nil) { model.dropSelectedRole() }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }
}

private struct SnowflakeRoleOverview: View {
    @Bindable var model: SnowflakeUsersAndRolesModel
    let role: SnowflakeGrantee

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let problem = model.roleProblem { SnowflakeGrantProblemBox(text: problem) }
                SnowflakeGrantSection(title: "Role") {
                    if let account = model.selectedRole, model.pane == .roles {
                        SnowflakeGrantFactRow(label: "Owner", value: account.owner, isCode: true)
                        SnowflakeGrantFactRow(label: "Comment", value: account.comment)
                        SnowflakeGrantFactRow(label: "Users with it", value: account.assignedToUsers.map { $0.formatted() } ?? "")
                        SnowflakeGrantFactRow(label: "Roles with it", value: account.grantedToRoles.map { $0.formatted() } ?? "")
                        SnowflakeGrantFactRow(label: "Made", value: SnowflakeGrantWords.when(account.createdOn), help: account.createdOn)
                    } else if let database = model.selectedDatabaseRole {
                        SnowflakeGrantFactRow(label: "Database", value: database.database, isCode: true)
                        SnowflakeGrantFactRow(label: "Owner", value: database.owner, isCode: true)
                        SnowflakeGrantFactRow(label: "Comment", value: database.comment)
                        SnowflakeGrantFactRow(label: "Made", value: SnowflakeGrantWords.when(database.createdOn), help: database.createdOn)
                    }
                }
                SnowflakeGrantSection(title: "Granted To", subtitle: role.kind == .databaseRole ? "roles and database roles" : "users and roles") {
                    Button("Grant Role…") { model.grantSelectedRole() }.buttonStyle(.borderless).font(.db(11.5)).disabled(model.changeRefusal != nil)
                } content: {
                    if model.roleMembers.isEmpty {
                        Text(model.isLoadingDetail ? "Reading…" : "No one has it.").font(.db(12)).foregroundStyle(Theme.textTertiary)
                    }
                    ForEach(model.roleMembers) { grant in
                        SnowflakeRoleGrantRow(model: model, grant: grant, shown: grant.grantee)
                    }
                }
                SnowflakeGrantSection(title: "Has Roles", subtitle: "what they may do, it may do") {
                    let granted = model.grantedRoles.compactMap { grant in grant.grantedRole.map { SnowflakeRoleGrant(role: $0, grantee: role, grantedBy: grant.grantedBy) } }
                    if granted.isEmpty {
                        Text(model.isLoadingDetail ? "Reading…" : "None.").font(.db(12)).foregroundStyle(Theme.textTertiary)
                    }
                    ForEach(granted) { grant in
                        SnowflakeRoleGrantRow(model: model, grant: grant, shown: grant.role)
                    }
                }
            }
            .padding(12)
        }
    }
}

/// A role granted to someone: who (or which role), who granted it, and Revoke….
private struct SnowflakeRoleGrantRow: View {
    @Bindable var model: SnowflakeUsersAndRolesModel
    let grant: SnowflakeRoleGrant
    /// The side of the grant the row names: the grantee in Granted To, the role in Has Roles.
    let shown: SnowflakeGrantee

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            SnowflakeGranteeLabel(grantee: shown)
            if !grant.grantedBy.isEmpty {
                Text("granted by \(grant.grantedBy)").font(.db(11.5)).foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("Revoke…") { model.revoke(grant) }.buttonStyle(.borderless).font(.db(11.5)).disabled(model.changeRefusal != nil)
        }
        .contextMenu {
            Button("Revoke…") { model.revoke(grant) }.disabled(model.changeRefusal != nil)
            if shown.kind == .user {
                Button("Show User") { model.select(user: shown.name) }
            } else if shown.kind == .role {
                Button("Show Role") { model.select(role: shown.name) }
            }
        }
    }
}

/// What a role may do to each object: SHOW GRANTS TO ROLE's privileges, several selected at once to revoke together.
private struct SnowflakeRolePrivileges: View {
    @Bindable var model: SnowflakeUsersAndRolesModel
    let role: SnowflakeGrantee
    @State private var selection = Set<SnowflakeGrant.ID>()

    var body: some View {
        VStack(spacing: 0) {
            if let problem = model.roleProblem { NoticeBar(text: problem) }
            HStack(spacing: 4) {
                Text("What \(role.displayName) may do; the roles it has add theirs.").font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                Spacer()
                BarButton(title: "Revoke…", symbol: "minus.circle", help: model.changeRefusal ?? "Revoke the selected privileges",
                          isDisabled: model.changeRefusal != nil || selected.isEmpty) { model.revokePrivileges(selected) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            Divider()
            Table(model.privileges, selection: $selection) {
                TableColumn("Privilege") { grant in
                    HStack(spacing: 4) {
                        Text(grant.privilege).font(.code(11.5)).lineLimit(1)
                        if grant.grantOption { RelationalBadge(text: "Can grant", color: Theme.accentText).help("WITH GRANT OPTION") }
                    }
                }
                .width(min: 80, ideal: 150)
                TableColumn("On") { grant in Text(grant.objectKindTitle).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 50, ideal: 90)
                TableColumn("Object") { grant in Text(grant.objectName).font(.code(11.5)).lineLimit(1).truncationMode(.middle).help(grant.objectName) }
                    .width(min: 80, ideal: 220)
                TableColumn("Granted By") { grant in Text(grant.grantedBy).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 50, ideal: 90)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: SnowflakeGrant.ID.self) { ids in
                let grants = model.privileges.filter { ids.contains($0.id) }
                Button(grants.count > 1 ? "Revoke \(grants.count) Privileges…" : "Revoke…") { model.revokePrivileges(grants) }
                    .disabled(model.changeRefusal != nil || grants.allSatisfy(\.isOwnership))
                if grants.count == 1, let grant = grants.first, grant.object != nil {
                    Button("Privileges of \(grant.objectName)") { model.openObject(of: grant) }
                }
            }
            .overlay {
                SnowflakeGrantLoadOverlay(isLoading: model.isLoadingDetail, isEmpty: model.privileges.isEmpty, problem: model.roleProblem, emptySymbol: "key",
                                          emptyTitle: "No Privileges", emptyMessage: "\(role.displayName) has no privileges of its own.")
            }
        }
    }

    private var selected: [SnowflakeGrant] { model.privileges.filter { selection.contains($0.id) } }
}
