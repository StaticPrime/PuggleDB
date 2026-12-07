import AppKit
import PuggleDBKit
import SwiftUI

/// The Users, Groups and Roles tab: the list in front (users, groups, roles, or who may use which IAM role) on the left,
/// the selected one's facts, or what it holds, on the right.
struct RedshiftAccessView: View {
    @Bindable var model: RedshiftAccessModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: model.tabTitle) { EmptyView() }
            Divider()
            filterBar
            Divider()
            if let refusal = model.changeRefusal {
                RedshiftAccessProblemBox(text: refusal, symbol: "lock.fill").padding(.horizontal, 8).padding(.vertical, 4)
                Divider()
            }
            if let note = model.unreadNote {
                RedshiftAccessProblemBox(text: note, symbol: "eye.slash", color: Theme.accent).padding(.horizontal, 8).padding(.vertical, 4)
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if model.pane == .iamRoles {
                RedshiftAccessAssumeRoleList(model: model)
            } else {
                HSplitView {
                    list
                        .frame(minWidth: 280, idealWidth: 360)
                    detail
                        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading || model.isLoadingAssumeRoles { ProgressView().controlSize(.small) }
                Text(statusText)
                Spacer()
                if let me = model.signedInAs { Text("Signed in as \(me)").foregroundStyle(Theme.textTertiary).lineLimit(1) }
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }

    private var statusText: String {
        let principals = model.principals
        switch model.pane {
        case .iamRoles:
            return RedshiftAccessWords.plural(model.assumeRoleGrants.count, "use of an IAM role", "uses of IAM roles") + " granted"
        default:
            return RedshiftAccessWords.list([RedshiftAccessWords.plural(principals.users.count, "user"), RedshiftAccessWords.plural(principals.groups.count, "group"),
                                             RedshiftAccessWords.plural(principals.roles.count, "role")])
        }
    }

    private var filterBar: some View {
        RelationalToolFilterBar {
            Picker("Show", selection: $model.pane) {
                ForEach(RedshiftAccessModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityLabel("Which list")
            RelationalSearchField(text: $model.search, placeholder: "Search " + model.pane.rawValue.lowercased(), width: 170)
            Spacer()
            BarButton(symbol: "arrow.clockwise", help: "Read the users, groups and roles again") { model.refresh() }
            BarDivider()
            let refusal = model.changeRefusal
            switch model.pane {
            case .users:
                BarButton(title: "New User…", symbol: "person.badge.plus", help: refusal ?? "Make a user", isDisabled: refusal != nil) { model.newUser() }
            case .groups:
                BarButton(title: "New Group…", symbol: "person.3", help: refusal ?? "Make a group of users", isDisabled: refusal != nil) { model.newGroup() }
            case .roles:
                BarButton(title: "New Role…", symbol: "person.2.badge.plus", help: refusal ?? "Make a role", isDisabled: refusal != nil) { model.newRole() }
            case .iamRoles:
                BarButton(title: "Grant…", symbol: "plus.circle", help: refusal ?? "Let users, roles or groups use an IAM role", isDisabled: refusal != nil) {
                    model.grantAssumeRole()
                }
                BarButton(title: "Revoke…", symbol: "minus.circle", help: refusal ?? "Revoke the selected uses", isDisabled: refusal != nil || model.assumeRoleSelection.isEmpty) {
                    model.revokeAssumeRoles(model.selectedAssumeRoleGrants)
                }
                BarButton(title: "Limit IAM Roles…", symbol: "lock.shield", help: refusal ?? "Only the uses granted here, and superusers, may use IAM roles",
                          isDisabled: refusal != nil) { model.limitAssumeRoles() }
            }
        }
    }

    @ViewBuilder private var list: some View {
        switch model.pane {
        case .users: RedshiftAccessUserList(model: model)
        case .groups: RedshiftAccessGroupList(model: model)
        case .roles, .iamRoles: RedshiftAccessRoleList(model: model)
        }
    }

    @ViewBuilder private var detail: some View {
        if let grantee = model.selectedGrantee {
            VStack(spacing: 0) {
                HStack {
                    Picker("Show", selection: $model.detailPane) {
                        ForEach(RedshiftAccessModel.DetailPane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .accessibilityLabel("What to show of \(grantee.displayName)")
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Theme.bar)
                Divider()
                switch model.detailPane {
                case .overview:
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            switch model.pane {
                            case .users: if let user = model.selectedUser { RedshiftAccessUserDetail(model: model, user: user) }
                            case .groups: if let group = model.selectedGroup { RedshiftAccessGroupDetail(model: model, group: group) }
                            case .roles, .iamRoles: if let role = model.selectedRole { RedshiftAccessRoleDetail(model: model, role: role) }
                            }
                        }
                        .padding(14)
                    }
                    .background(Theme.canvas)
                case .privileges:
                    RedshiftAccessHeldView(model: model, grantee: grantee)
                }
            }
        } else {
            EmptyStateView(symbol: model.pane == .groups ? "person.3" : model.pane == .roles ? "person.badge.key" : "person",
                           title: "Select a \(model.pane == .groups ? "Group" : model.pane == .roles ? "Role" : "User")",
                           message: "Its settings, who it’s with and what it holds show here.")
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.canvas)
        }
    }
}

// MARK: The lists

private struct RedshiftAccessUserList: View {
    @Bindable var model: RedshiftAccessModel

    var body: some View {
        Table(model.shownUsers, selection: $model.userSelection) {
            TableColumn("User") { user in
                HStack(spacing: 5) {
                    Image(systemName: user.isSuperuser ? "person.fill.checkmark" : "person").font(.system(size: 11))
                        .foregroundStyle(user.isRedshiftInternal ? Theme.textTertiary : Theme.accent)
                        .accessibilityLabel(user.isSuperuser ? "Superuser" : "User")
                    Text(user.name).font(.code(12)).lineLimit(1)
                    if user.isSuperuser { RelationalBadge(text: "Superuser", color: Theme.warning).help("CREATEUSER: every privilege on every object") }
                    if user.name == model.signedInAs { RelationalBadge(text: "You", color: Theme.accentText).help("The user this connection signs in as") }
                }
            }
            .width(min: 110, ideal: 180)
            TableColumn("Groups") { user in Text(user.groups.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 100)
            TableColumn("Password Expires") { user in
                Text(user.validUntil.isEmpty ? "" : String(user.validUntil.prefix(16))).foregroundStyle(Theme.textSecondary).lineLimit(1).help(user.validUntil)
            }
            .width(min: 60, ideal: 110)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: RedshiftUser.ID.self) { ids in
            if let id = ids.first, let user = model.principals.users.first(where: { $0.id == id }) {
                let refusal = model.changeRefusal ?? (user.isRedshiftInternal ? "rdsdb" : nil)
                Button("Edit…") { model.userSelection = id; model.editUser() }.disabled(refusal != nil)
                Button("Set Password…") { model.userSelection = id; model.setPassword() }.disabled(refusal != nil)
                Button("Grant Role…") { model.userSelection = id; model.grantRole() }.disabled(model.changeRefusal != nil)
                Divider()
                Button("Lock…") { model.userSelection = id; model.lockUser() }.disabled(refusal != nil)
                Button("Unlock…") { model.userSelection = id; model.setPassword(unlocking: true) }.disabled(refusal != nil)
                Button("Give Objects To…") { model.userSelection = id; model.giveObjects() }.disabled(refusal != nil)
                Divider()
                Button("Copy Name") { RedshiftAccessWords.copy(RedshiftAccessNames.quoted(user.name)) }
                Divider()
                Button("Drop…") { model.userSelection = id; model.dropUser() }.disabled(refusal != nil)
            }
        } primaryAction: { ids in
            if let id = ids.first { model.userSelection = id; model.editUser() }
        }
        .overlay {
            RedshiftAccessLoadOverlay(isLoading: model.isLoading, isEmpty: model.shownUsers.isEmpty, problem: model.problem, emptySymbol: "person",
                                      emptyTitle: "No Users", emptyMessage: model.search.isEmpty ? "No user can be seen." : "No user matches the search.")
        }
    }
}

private struct RedshiftAccessGroupList: View {
    @Bindable var model: RedshiftAccessModel

    var body: some View {
        Table(model.shownGroups, selection: $model.groupSelection) {
            TableColumn("Group") { group in
                HStack(spacing: 5) {
                    Image(systemName: "person.3").font(.system(size: 11)).foregroundStyle(Theme.accent).accessibilityLabel("Group")
                    Text(group.name).font(.code(12)).lineLimit(1)
                }
            }
            .width(min: 100, ideal: 160)
            TableColumn("Users") { group in Text(group.members.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 80, ideal: 180)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: RedshiftGroup.ID.self) { ids in
            if let id = ids.first, let group = model.principals.groups.first(where: { $0.id == id }) {
                Button("Edit…") { model.groupSelection = id; model.editGroup() }.disabled(model.changeRefusal != nil)
                Divider()
                Button("Copy Name") { RedshiftAccessWords.copy(RedshiftAccessNames.quoted(group.name)) }
                Divider()
                Button("Drop…") { model.groupSelection = id; model.dropGroup() }.disabled(model.changeRefusal != nil)
            }
        } primaryAction: { ids in
            if let id = ids.first { model.groupSelection = id; model.editGroup() }
        }
        .overlay {
            RedshiftAccessLoadOverlay(isLoading: model.isLoading, isEmpty: model.shownGroups.isEmpty, problem: model.problem, emptySymbol: "person.3",
                                      emptyTitle: "No Groups", emptyMessage: model.search.isEmpty ? "Groups gather users, the older way: roles do it now." : "No group matches the search.")
        }
    }
}

private struct RedshiftAccessRoleList: View {
    @Bindable var model: RedshiftAccessModel

    var body: some View {
        Table(model.shownRoles, selection: $model.roleSelection) {
            TableColumn("Role") { role in
                HStack(spacing: 5) {
                    Image(systemName: "person.badge.key").font(.system(size: 11)).foregroundStyle(role.isSystem ? Theme.textTertiary : Theme.accent)
                        .accessibilityLabel("Role")
                    Text(role.name).font(.code(12)).lineLimit(1)
                    if role.isSystem { RelationalBadge(text: "Redshift’s", color: Theme.textSecondary).help(role.systemDescription ?? "One of Redshift’s own roles") }
                }
            }
            .width(min: 110, ideal: 180)
            TableColumn("Users") { role in
                Text(model.principals.holders(of: role.name).filter { $0.grantee.kind == .user }.count.formatted()).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 34, ideal: 44, max: 70)
            TableColumn("Owner") { role in Text(role.owner).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 90)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: RedshiftRole.ID.self) { ids in
            if let id = ids.first, let role = model.principals.roles.first(where: { $0.id == id }) {
                let refusal = model.changeRefusal ?? (role.isSystem ? "system" : nil)
                Button("Grant Role…") { model.roleSelection = id; model.grantRole() }.disabled(model.changeRefusal != nil)
                Button("System Privileges…") { model.roleSelection = id; model.editSystemPrivileges() }.disabled(refusal != nil)
                Button("Edit…") { model.roleSelection = id; model.editRole() }.disabled(refusal != nil)
                Divider()
                Button("Copy Name") { RedshiftAccessWords.copy(RedshiftAccessNames.quoted(role.name)) }
                Divider()
                Button("Drop…") { model.roleSelection = id; model.dropRole() }.disabled(refusal != nil)
            }
        } primaryAction: { ids in
            if let id = ids.first { model.roleSelection = id; model.detailPane = .overview }
        }
        .overlay {
            RedshiftAccessLoadOverlay(isLoading: model.isLoading, isEmpty: model.shownRoles.isEmpty, problem: model.problem, emptySymbol: "person.badge.key",
                                      emptyTitle: "No Roles", emptyMessage: model.search.isEmpty ? "No role can be seen." : "No role matches the search.")
        }
    }
}

private struct RedshiftAccessAssumeRoleList: View {
    @Bindable var model: RedshiftAccessModel

    var body: some View {
        Table(model.shownAssumeRoleGrants, selection: $model.assumeRoleSelection) {
            TableColumn("IAM Role") { grant in
                Text(grant.role == "default" ? "The default IAM role" : grant.role).font(.code(11.5)).lineLimit(1).truncationMode(.middle).help(grant.role)
            }
            .width(min: 160, ideal: 340)
            TableColumn("For") { grant in Text(grant.command.title).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 70, ideal: 120)
            TableColumn("Grantee") { grant in RedshiftAccessGranteeLabel(grantee: grant.grantee) }
                .width(min: 90, ideal: 160)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: RedshiftAssumeRoleGrant.ID.self) { ids in
            let grants = model.assumeRoleGrants.filter { ids.contains($0.id) }
            Button(grants.count > 1 ? "Revoke \(grants.count) Uses…" : "Revoke…") { model.revokeAssumeRoles(grants) }
                .disabled(model.changeRefusal != nil || grants.isEmpty)
            if let grant = grants.first, grants.count == 1 {
                Button("Copy GRANT Statement") {
                    RedshiftAccessWords.copy(RedshiftAssumeRoleSQL.grant([grant.role], to: grant.grantee, for: [grant.command]) + ";")
                }
            }
        }
        .overlay {
            RedshiftAccessLoadOverlay(isLoading: model.isLoadingAssumeRoles, isEmpty: model.shownAssumeRoleGrants.isEmpty, problem: model.assumeRoleProblem,
                                      emptySymbol: "key.icloud", emptyTitle: "No IAM Roles Granted",
                                      emptyMessage: "Until Limit IAM Roles… is run once, every user may use every IAM role the cluster or workgroup has. Superusers always may.")
        }
    }
}

// MARK: The selected one's facts

private struct RedshiftAccessUserDetail: View {
    @Bindable var model: RedshiftAccessModel
    let user: RedshiftUser

    var body: some View {
        let refusal = model.userRefusal
        let unknown = user.detailsKnown ? nil : "Only a superuser sees this of another user."
        RedshiftAccessSection(title: user.name, subtitle: user.userID.map { "ID \($0)" }) {
            HStack(spacing: 6) {
                BarButton(title: "Edit…", symbol: "pencil", help: refusal ?? "Change its options, groups and roles", isDisabled: refusal != nil) { model.editUser() }
                BarButton(title: "Set Password…", symbol: "key", help: refusal ?? "Give it a new password", isDisabled: refusal != nil) { model.setPassword() }
            }
        } content: {
            VStack(alignment: .leading, spacing: 5) {
                RedshiftAccessFactRow(label: "Superuser", value: user.isSuperuser ? "Yes: every privilege on every object, with no connection limit" : "No")
                RedshiftAccessFactRow(label: "Can create databases", value: user.canCreateDatabases ? "Yes" : "No")
                RedshiftAccessFactRow(label: "Password expires", value: user.validUntil.isEmpty ? "Never" : user.validUntil)
                RedshiftAccessFactRow(label: "Connection limit", value: user.detailsKnown ? (user.connectionLimit.map { $0.formatted() } ?? "Unlimited") : "",
                                      help: unknown)
                RedshiftAccessFactRow(label: "Idle session timeout", value: user.detailsKnown ? (user.sessionTimeout.map { "\($0.formatted()) seconds" } ?? "The cluster’s") : "",
                                      help: unknown)
                RedshiftAccessFactRow(label: "System tables", value: user.detailsKnown ? user.syslogAccess.title : "", help: unknown)
                RedshiftAccessFactRow(label: "Identity provider ID", value: user.externalID, isCode: true)
                RedshiftAccessFactRow(label: "Last CREATE", value: user.lastDDL)
                RedshiftAccessFactRow(label: "Groups", value: user.groups.joined(separator: ", "), isCode: true)
            }
        }
        RedshiftAccessSection(title: "Roles", subtitle: "granted to \(user.name)") {
            BarButton(title: "Grant Role…", symbol: "plus.circle", help: model.changeRefusal ?? "Give it a role", isDisabled: model.changeRefusal != nil) {
                model.grantRole()
            }
        } content: {
            RedshiftAccessRoleGrantRows(model: model, grants: model.memberships(of: user.grantee).map { RedshiftRoleGrant(role: $0.role, grantee: user.grantee, adminOption: $0.adminOption) },
                                        showsRole: true, empty: "No roles. A user also has what PUBLIC and its groups have.")
        }
        RedshiftAccessSection(title: "Sign-In") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Lock… keeps \(user.name) from signing in (NOLOGIN) until Unlock… gives it a new password.")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    BarButton(title: "Lock…", symbol: "lock", help: refusal ?? "Keep it from signing in", isDisabled: refusal != nil) { model.lockUser() }
                    BarButton(title: "Unlock…", symbol: "lock.open", help: refusal ?? "Let it sign in again, with a new password", isDisabled: refusal != nil) {
                        model.setPassword(unlocking: true)
                    }
                    BarButton(title: "Give Objects To…", symbol: "arrow.left.arrow.right", help: refusal ?? "Give what it owns to another user", isDisabled: refusal != nil) {
                        model.giveObjects()
                    }
                    Spacer()
                    BarButton(title: "Drop…", symbol: "trash", help: refusal ?? "Drop the user", isDisabled: refusal != nil) { model.dropUser() }
                }
            }
        }
    }
}

private struct RedshiftAccessGroupDetail: View {
    @Bindable var model: RedshiftAccessModel
    let group: RedshiftGroup

    var body: some View {
        let refusal = model.changeRefusal
        RedshiftAccessSection(title: group.name, subtitle: group.groupID.map { "ID \($0)" }) {
            HStack(spacing: 6) {
                BarButton(title: "Edit…", symbol: "pencil", help: refusal ?? "Rename it, or add and remove users", isDisabled: refusal != nil) { model.editGroup() }
                BarButton(title: "Drop…", symbol: "trash", help: refusal ?? "Drop the group", isDisabled: refusal != nil) { model.dropGroup() }
            }
        } content: {
            VStack(alignment: .leading, spacing: 5) {
                if group.members.isEmpty {
                    Text("No users are in it.").font(.db(12)).foregroundStyle(Theme.textTertiary)
                }
                ForEach(group.members, id: \.self) { member in
                    HStack(spacing: 6) {
                        RedshiftAccessGranteeLabel(grantee: .user(member))
                        Spacer()
                        Button("Show") { model.select(.users, member) }.buttonStyle(.link).font(.db(11.5))
                    }
                }
            }
        }
        Text("Its users have what’s granted to it, in every database. Privileges granted to a group can’t carry the grant option, and system privileges go only to roles.")
            .font(.db(11.5)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct RedshiftAccessRoleDetail: View {
    @Bindable var model: RedshiftAccessModel
    let role: RedshiftRole

    var body: some View {
        let refusal = model.roleRefusal
        RedshiftAccessSection(title: role.name, subtitle: role.roleID.map { "ID \($0)" }) {
            HStack(spacing: 6) {
                BarButton(title: "Edit…", symbol: "pencil", help: refusal ?? "Rename it, or change its owner or identity provider ID", isDisabled: refusal != nil) {
                    model.editRole()
                }
                BarButton(title: "Drop…", symbol: "trash", help: refusal ?? "Drop the role", isDisabled: refusal != nil) { model.dropRole() }
            }
        } content: {
            VStack(alignment: .leading, spacing: 5) {
                if let summary = role.systemDescription { RedshiftAccessFactRow(label: "What it may do", value: summary) }
                RedshiftAccessFactRow(label: "Owner", value: role.owner, isCode: true)
                RedshiftAccessFactRow(label: "Identity provider ID", value: role.externalID, isCode: true)
            }
        }
        RedshiftAccessSection(title: "Granted To", subtitle: "users and roles that have \(role.name)") {
            BarButton(title: "Grant Role…", symbol: "plus.circle", help: model.changeRefusal ?? "Grant it to a user or another role", isDisabled: model.changeRefusal != nil) {
                model.grantRole()
            }
        } content: {
            RedshiftAccessRoleGrantRows(model: model, grants: model.principals.holders(of: role.name), showsRole: false, empty: "No user or role has it.")
        }
        RedshiftAccessSection(title: "Roles It Has", subtitle: "what \(role.name) may do too") {
            RedshiftAccessRoleGrantRows(model: model, grants: model.memberships(of: role.grantee).map { RedshiftRoleGrant(role: $0.role, grantee: role.grantee) },
                                        showsRole: true, empty: "None.")
        }
        RedshiftAccessSection(title: "System Privileges") {
            BarButton(title: "Change…", symbol: "slider.horizontal.3", help: model.changeRefusal ?? "Grant or revoke system privileges", isDisabled: model.changeRefusal != nil) {
                model.editSystemPrivileges()
            }
        } content: {
            let privileges = model.principals.systemPrivileges(of: role.name)
            Text(privileges.isEmpty ? "None." : privileges.joined(separator: ", "))
                .font(privileges.isEmpty ? .db(12) : .code(11.5)).foregroundStyle(privileges.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Roles granted, a row each, with Revoke….
private struct RedshiftAccessRoleGrantRows: View {
    @Bindable var model: RedshiftAccessModel
    let grants: [RedshiftRoleGrant]
    /// Each row names the role (a user's or role's roles) rather than who has it (a role's holders).
    let showsRole: Bool
    let empty: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if grants.isEmpty { Text(empty).font(.db(12)).foregroundStyle(Theme.textTertiary) }
            ForEach(grants) { grant in
                HStack(spacing: 6) {
                    RedshiftAccessGranteeLabel(grantee: showsRole ? .role(grant.role) : grant.grantee)
                    if grant.adminOption { RelationalBadge(text: "Can grant", color: Theme.accentText).help("WITH ADMIN OPTION") }
                    Spacer()
                    Button("Show") {
                        if showsRole { model.select(.roles, grant.role) } else { model.select(grant.grantee.kind == .role ? .roles : .users, grant.grantee.name) }
                    }
                    .buttonStyle(.link).font(.db(11.5))
                    Button("Revoke…") { model.revoke(grant) }.buttonStyle(.link).font(.db(11.5)).disabled(model.changeRefusal != nil)
                }
            }
        }
    }
}

// MARK: What it holds

/// The Privileges side: what the selected user, group or role holds in a database, read when it's shown.
private struct RedshiftAccessHeldView: View {
    @Bindable var model: RedshiftAccessModel
    let grantee: RedshiftGrantee

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("In").font(.db(12)).foregroundStyle(Theme.textSecondary)
                Picker("Database", selection: $model.heldDatabase) {
                    ForEach(model.databaseNames, id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Database")
                if model.isLoadingHeld { ProgressView().controlSize(.small) }
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read what it holds again") { model.readHeldIfShown() }
                BarButton(title: "Revoke…", symbol: "minus.circle", help: model.changeRefusal ?? "Revoke the selected privileges",
                          isDisabled: model.changeRefusal != nil || model.heldSelection.isEmpty) { model.revokeHeld(model.selectedHeldGrants) }
                BarButton(title: "Revoke All…", symbol: "xmark.circle", help: model.changeRefusal ?? "Revoke everything it holds in this database itself",
                          isDisabled: model.changeRefusal != nil || (model.held?.own.isEmpty ?? true)) { model.revokeAllHeld() }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            if let unread = model.held?.unread, !unread.isEmpty {
                RedshiftAccessProblemBox(text: "Redshift didn’t give " + RedshiftAccessWords.list(unread.map { $0.list.lowercased() }) + ": " + unread[0].message,
                                         symbol: "eye.slash", color: Theme.accent)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                Divider()
            }
            Table(model.held?.grants ?? [], selection: $model.heldSelection) {
                TableColumn("Object") { grant in
                    HStack(spacing: 5) {
                        Image(systemName: RedshiftAccessWords.symbol(of: grant.object.type)).font(.system(size: 11)).foregroundStyle(Theme.accent)
                            .accessibilityLabel(grant.object.type.title)
                        Text(grant.object.displayName + (grant.column.map { " (" + $0 + ")" } ?? "")).font(.code(11.5)).lineLimit(1).truncationMode(.middle)
                    }
                    .help(grant.object.type.title + " " + grant.object.displayName)
                }
                .width(min: 140, ideal: 260)
                TableColumn("Privilege") { grant in
                    HStack(spacing: 4) {
                        Text(grant.scope.map { grant.privilege + " on every " + $0.title.lowercased() } ?? grant.privilege).font(.code(11.5)).lineLimit(1)
                        if grant.grantOption { RelationalBadge(text: "Can grant", color: Theme.accentText).help("WITH GRANT OPTION") }
                    }
                }
                .width(min: 80, ideal: 160)
                TableColumn("Through") { grant in
                    Text(grant.grantee == grantee ? "" : grant.grantee.kind == .public ? "PUBLIC" : grant.grantee.kind.title + " " + grant.grantee.displayName)
                        .foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                .width(min: 50, ideal: 110)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: RedshiftGrant.ID.self) { ids in
                let grants = (model.held?.grants ?? []).filter { ids.contains($0.id) }
                Button(grants.count > 1 ? "Revoke \(grants.count) Privileges…" : "Revoke…") { model.revokeHeld(grants) }
                    .disabled(model.changeRefusal != nil || grants.isEmpty)
                if let grant = grants.first, grants.count == 1 {
                    Button("Open Privileges of \(grant.object.displayName)") { model.openObject(of: grant) }
                }
            }
            .overlay {
                RedshiftAccessLoadOverlay(isLoading: model.isLoadingHeld, isEmpty: (model.held?.grants ?? []).isEmpty, problem: model.heldProblem,
                                          emptySymbol: "key", emptyTitle: "No Privileges",
                                          emptyMessage: "It holds nothing in \(model.heldDatabase) that \(model.signedInAs ?? "this user") can see.")
            }
        }
    }
}
