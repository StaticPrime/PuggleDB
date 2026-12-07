import AppKit
import PuggleDBKit
import SwiftUI

/// The Users and Roles tab: the list in front (users, roles, or a database's roles) on the left, the selected one's facts
/// and commands on the right.
struct SnowflakeUsersAndRolesView: View {
    @Bindable var model: SnowflakeUsersAndRolesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: model.tabTitle) { EmptyView() }
            Divider()
            filterBar
            Divider()
            if let refusal = model.changeRefusal {
                SnowflakeGrantProblemBox(text: refusal, symbol: "lock.fill").padding(.horizontal, 8).padding(.vertical, 4)
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            HSplitView {
                list
                    .frame(minWidth: 300, idealWidth: 400)
                detail
                    .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading || model.isLoadingDatabaseRoles { ProgressView().controlSize(.small) }
                Text(statusText)
                Spacer()
                Text("Read with SHOW and DESCRIBE: no warehouse").foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }

    private var statusText: String {
        switch model.pane {
        case .users, .roles:
            "\(SnowflakeGrantWords.plural(model.users.count, "user")), \(SnowflakeGrantWords.plural(model.roles.count, "role"))"
        case .databaseRoles:
            model.database.isEmpty ? "No database chosen" : "\(SnowflakeGrantWords.plural(model.databaseRoles.count, "database role")) in \(model.database)"
        }
    }

    private var filterBar: some View {
        RelationalToolFilterBar {
            Picker("Show", selection: $model.pane) {
                ForEach(SnowflakeUsersAndRolesModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityLabel("Which list")
            if model.pane == .databaseRoles {
                Picker("Database", selection: $model.database) {
                    if model.database.isEmpty { Text("Choose a Database").tag("") }
                    ForEach(model.databaseNames, id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Database")
            }
            RelationalSearchField(text: $model.search, placeholder: searchPlaceholder, width: 170)
            Spacer()
            BarButton(symbol: "arrow.clockwise", help: "Read the users and roles again") { model.refresh() }
            BarDivider()
            switch model.pane {
            case .users:
                BarButton(title: "New User…", symbol: "person.badge.plus", help: model.changeRefusal ?? "Make a user", isDisabled: model.changeRefusal != nil) {
                    model.newUser()
                }
            case .roles:
                BarButton(title: "New Role…", symbol: "person.2.badge.plus", help: model.changeRefusal ?? "Make a role", isDisabled: model.changeRefusal != nil) {
                    model.newRole()
                }
            case .databaseRoles:
                BarButton(title: "New Database Role…", symbol: "person.2.badge.plus", help: model.changeRefusal ?? "Make a role in \(model.database)",
                          isDisabled: model.changeRefusal != nil || model.database.isEmpty) { model.newDatabaseRole() }
            }
        }
    }

    private var searchPlaceholder: String {
        switch model.pane {
        case .users: "Search users"
        case .roles: "Search roles"
        case .databaseRoles: "Search database roles"
        }
    }

    @ViewBuilder private var list: some View {
        switch model.pane {
        case .users: SnowflakeUserList(model: model)
        case .roles: SnowflakeRoleList(model: model)
        case .databaseRoles: SnowflakeDatabaseRoleList(model: model)
        }
    }

    @ViewBuilder private var detail: some View {
        switch model.pane {
        case .users:
            if let user = model.selectedUser {
                SnowflakeUserDetailView(model: model, user: user)
            } else {
                EmptyStateView(symbol: "person", title: "Select a User", message: "How it signs in, its defaults and its roles show here.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.canvas)
            }
        case .roles, .databaseRoles:
            if let role = model.selectedGrantee {
                SnowflakeRoleDetailView(model: model, role: role)
            } else {
                EmptyStateView(symbol: "person.badge.key", title: "Select a Role", message: "Who has it, the roles it has and its privileges show here.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.canvas)
            }
        }
    }
}

// MARK: The lists

private struct SnowflakeUserList: View {
    @Bindable var model: SnowflakeUsersAndRolesModel

    var body: some View {
        Table(model.shownUsers, selection: $model.userSelection) {
            TableColumn("User") { user in
                HStack(spacing: 5) {
                    Image(systemName: user.isService ? "gearshape" : "person").font(.system(size: 11))
                        .foregroundStyle(user.isDisabled ? Theme.textTertiary : Theme.accent)
                        .accessibilityLabel(user.isService ? "Service user" : "User")
                    Text(user.name).font(.code(12)).lineLimit(1).foregroundStyle(user.isDisabled ? Theme.textSecondary : Theme.textPrimary)
                }
            }
            .width(min: 90, ideal: 140)
            TableColumn("Display Name") { user in Text(user.displayName).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 110)
            TableColumn("Default Role") { user in Text(user.defaultRole).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 90)
            TableColumn("Status") { user in SnowflakeUserBadges(user: user) }
                .width(min: 50, ideal: 90)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: SnowflakeUser.ID.self) { ids in
            if let id = ids.first, let user = model.users.first(where: { $0.id == id }) {
                let refusal = model.changeRefusal
                Button("Edit…") { model.userSelection = id; model.editUser() }.disabled(refusal != nil)
                if user.type != .service {
                    Button("Set Password…") { model.userSelection = id; model.setPassword() }.disabled(refusal != nil)
                }
                Button("Add Token…") { model.userSelection = id; model.addToken() }.disabled(refusal != nil)
                Button("Grant Role…") { model.userSelection = id; model.grantRoleToUser() }.disabled(refusal != nil)
                Divider()
                Button(user.isDisabled ? "Enable…" : "Disable…") { model.userSelection = id; model.toggleDisabled() }.disabled(refusal != nil)
                if user.isLocked {
                    Button("Unlock…") { model.userSelection = id; model.unlockUser() }.disabled(refusal != nil)
                }
                Divider()
                Button("Copy Name") { SnowflakeGrantWords.copy(SnowflakeDialect().quoteIdentifier(user.name)) }
                Divider()
                Button("Drop…") { model.userSelection = id; model.dropUser() }.disabled(refusal != nil)
            }
        } primaryAction: { ids in
            if let id = ids.first { model.userSelection = id; model.editUser() }
        }
        .overlay {
            SnowflakeGrantLoadOverlay(isLoading: model.isLoading, isEmpty: model.shownUsers.isEmpty, problem: model.usersProblem, emptySymbol: "person",
                                      emptyTitle: "No Users", emptyMessage: model.search.isEmpty ? "The role can’t see any users." : "No user matches the search.")
        }
    }
}

private struct SnowflakeRoleList: View {
    @Bindable var model: SnowflakeUsersAndRolesModel

    var body: some View {
        Table(model.shownRoles, selection: $model.roleSelection) {
            TableColumn("Role") { role in
                HStack(spacing: 5) {
                    Image(systemName: "person.badge.key").font(.system(size: 11)).foregroundStyle(role.isSystem ? Theme.textTertiary : Theme.accent)
                        .accessibilityLabel("Role")
                    Text(role.name).font(.code(12)).lineLimit(1)
                    if role.isCurrent { RelationalBadge(text: "Current", color: Theme.accentText).help("The session’s role") }
                }
            }
            .width(min: 100, ideal: 160)
            TableColumn("Users") { role in Text(role.assignedToUsers.map { $0.formatted() } ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 34, ideal: 44, max: 70)
            TableColumn("Roles") { role in Text(role.grantedToRoles.map { $0.formatted() } ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 34, ideal: 44, max: 70)
            TableColumn("Owner") { role in Text(role.owner).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 90)
            TableColumn("Comment") { role in Text(role.comment).foregroundStyle(Theme.textSecondary).lineLimit(1).help(role.comment) }
                .width(min: 50, ideal: 140)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: SnowflakeRole.ID.self) { ids in
            if let id = ids.first, let role = model.roles.first(where: { $0.id == id }) {
                let refusal = model.changeRefusal
                let ownRefusal = role.isSystem ? "Snowflake’s own" : refusal
                Button("Grant Role…") { model.roleSelection = id; model.grantSelectedRole() }.disabled(refusal != nil)
                Button("Privileges") { model.roleSelection = id; model.rolePane = .privileges }
                Divider()
                Button("Rename…") { model.roleSelection = id; model.renameSelectedRole() }.disabled(ownRefusal != nil)
                Button("Comment…") { model.roleSelection = id; model.commentSelectedRole() }.disabled(refusal != nil)
                Divider()
                Button("Copy Name") { SnowflakeGrantWords.copy(SnowflakeDialect().quoteIdentifier(role.name)) }
                Divider()
                Button("Drop…") { model.roleSelection = id; model.dropSelectedRole() }.disabled(ownRefusal != nil)
            }
        }
        .overlay {
            SnowflakeGrantLoadOverlay(isLoading: model.isLoading, isEmpty: model.shownRoles.isEmpty, problem: model.rolesProblem, emptySymbol: "person.badge.key",
                                      emptyTitle: "No Roles", emptyMessage: model.search.isEmpty ? "The role can’t see any roles." : "No role matches the search.")
        }
    }
}

private struct SnowflakeDatabaseRoleList: View {
    @Bindable var model: SnowflakeUsersAndRolesModel

    var body: some View {
        Table(model.shownDatabaseRoles, selection: $model.databaseRoleSelection) {
            TableColumn("Database Role") { role in
                HStack(spacing: 5) {
                    Image(systemName: "cylinder").font(.system(size: 11)).foregroundStyle(Theme.accent).accessibilityLabel("Database role")
                    Text(role.name).font(.code(12)).lineLimit(1)
                }
            }
            .width(min: 100, ideal: 160)
            TableColumn("Roles") { role in Text(role.grantedToRoles.map { $0.formatted() } ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 34, ideal: 44, max: 70)
            TableColumn("Owner") { role in Text(role.owner).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 90)
            TableColumn("Comment") { role in Text(role.comment).foregroundStyle(Theme.textSecondary).lineLimit(1).help(role.comment) }
                .width(min: 50, ideal: 140)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: SnowflakeDatabaseRole.ID.self) { ids in
            if let id = ids.first, let role = model.databaseRoles.first(where: { $0.id == id }) {
                let refusal = model.changeRefusal
                Button("Grant Role…") { model.databaseRoleSelection = id; model.grantSelectedRole() }.disabled(refusal != nil)
                Button("Privileges") { model.databaseRoleSelection = id; model.rolePane = .privileges }
                Divider()
                Button("Rename…") { model.databaseRoleSelection = id; model.renameSelectedRole() }.disabled(refusal != nil)
                Button("Comment…") { model.databaseRoleSelection = id; model.commentSelectedRole() }.disabled(refusal != nil)
                Divider()
                Button("Copy Name") { SnowflakeGrantWords.copy(role.grantee.sqlName) }
                Divider()
                Button("Drop…") { model.databaseRoleSelection = id; model.dropSelectedRole() }.disabled(refusal != nil)
            }
        }
        .overlay {
            if model.database.isEmpty {
                EmptyStateView(symbol: "cylinder", title: "Choose a Database", message: "A database’s roles are granted to roles, never to users.")
            } else {
                SnowflakeGrantLoadOverlay(isLoading: model.isLoadingDatabaseRoles, isEmpty: model.shownDatabaseRoles.isEmpty, problem: model.databaseRolesProblem,
                                          emptySymbol: "cylinder", emptyTitle: "No Database Roles",
                                          emptyMessage: model.search.isEmpty ? "\(model.database) has no roles of its own." : "No database role matches the search.")
            }
        }
    }
}

/// A user's marks: disabled, locked, expired, service.
struct SnowflakeUserBadges: View {
    let user: SnowflakeUser

    var body: some View {
        HStack(spacing: 3) {
            if user.isDisabled { RelationalBadge(text: "Disabled", color: Theme.textSecondary) }
            if user.isLocked { RelationalBadge(text: "Locked", color: Theme.warning, symbol: "lock.fill").help(lockHelp) }
            if user.isExpired { RelationalBadge(text: "Expired", color: Theme.danger).help("Its days to expiry ran out: it can’t sign in.") }
            if let type = user.type, type != .person { RelationalBadge(text: type.title, color: Theme.accentText) }
        }
    }

    private var lockHelp: String {
        user.isLockedBySnowflake ? "Snowflake locked it" : "Locked after failed sign-ins" + (user.lockedUntil.isEmpty ? "" : " until \(user.lockedUntil)")
    }
}
