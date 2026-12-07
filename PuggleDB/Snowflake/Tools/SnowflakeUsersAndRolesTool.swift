import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Users and Roles tab of a Snowflake connection (Connection ▸ Users and Roles): the account's users, its roles and a
/// database's roles, each list with the selected one's facts beside it, all read with SHOW and DESCRIBE, which wake no
/// warehouse. A user shows how it signs in (its password, its public keys with their fingerprints, its programmatic
/// access tokens), its defaults and its roles; a role or database role shows who has it, the roles it has and its
/// privileges. Every change shows its SQL first (`SnowflakeGrantRunner`), passwords hidden: New User…, Edit…, Set
/// Password…, Disable…, Unlock…, Public Key…, Add Token…, Grant Role…, Revoke…, New Role…, Rename…, Comment… and Drop….
///
/// A read-only connection shows everything and changes nothing; Snowflake's own roles (ACCOUNTADMIN, SYSADMIN…) can't
/// be renamed or dropped. When Snowflake refuses a change for want of a privilege, the review says which role has it.
@Observable
final class SnowflakeUsersAndRolesModel: RelationalTabModel {
    enum Pane: String, CaseIterable, Identifiable {
        case users = "Users"
        case roles = "Roles"
        case databaseRoles = "Database Roles"
        var id: Self { self }
    }

    /// What a role's or database role's side shows.
    enum RolePane: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case privileges = "Privileges"
        var id: Self { self }
    }

    static let identity = "snowflake:usersAndRoles"

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var controller: SnowflakeWindowController?
    var pane: Pane = .users { didSet { if pane != oldValue { paneChanged() } } }
    var rolePane: RolePane = .overview
    var search = ""
    var notice: (text: String, isError: Bool)?

    private(set) var users: [SnowflakeUser] = []
    private(set) var roles: [SnowflakeRole] = []
    private(set) var databaseRoles: [SnowflakeDatabaseRole] = []
    /// The database whose roles the Database Roles list shows.
    var database = "" { didSet { if database != oldValue { databaseChanged() } } }
    private(set) var usersProblem: String?
    private(set) var rolesProblem: String?
    private(set) var databaseRolesProblem: String?
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var isLoadingDatabaseRoles = false

    var userSelection: SnowflakeUser.ID? { didSet { if userSelection != oldValue { loadDetail() } } }
    var roleSelection: SnowflakeRole.ID? { didSet { if roleSelection != oldValue { loadDetail() } } }
    var databaseRoleSelection: SnowflakeDatabaseRole.ID? { didSet { if databaseRoleSelection != oldValue { loadDetail() } } }

    // The selected user's facts beyond SHOW USERS'.
    private(set) var userDescription: SnowflakeUserDescription?
    private(set) var userNetworkPolicy: String?
    private(set) var userRoles: [SnowflakeRoleGrant] = []
    private(set) var userTokens: [SnowflakeUserToken] = []
    /// Why DESCRIBE USER or SHOW GRANTS TO USER failed (the role may not see the user).
    private(set) var userProblem: String?
    /// Why the tokens couldn't be listed.
    private(set) var tokensProblem: String?

    // The selected role's or database role's.
    private(set) var roleMembers: [SnowflakeRoleGrant] = []
    private(set) var roleGrants: [SnowflakeGrant] = []
    private(set) var roleProblem: String?
    private(set) var isLoadingDetail = false

    /// What a launch option, the explorer or a command asked to select before the lists were read, and what to do then.
    @ObservationIgnored private var pendingSelection: (pane: Pane, name: String, then: (() -> Void)?)?
    @ObservationIgnored private var detailTask: Task<Void, Never>?

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { MenuBuilder.title("Security", in: .snowflake) }
    var tabSymbol: String { "person.2.badge.key" }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(SnowflakeUsersAndRolesView(model: self)) }

    func close() {
        detailTask?.cancel()
    }

    func refresh() {
        Task { await load() }
    }

    // MARK: Reading

    /// Reads the users and roles (and the database's roles, on that list) again, and the selected one's facts.
    func load() async {
        guard let session = connection.session else {
            usersProblem = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            users = try await SnowflakeUserCatalog.users(session: session)
            usersProblem = nil
        } catch {
            if connection.noteFailure(error) { return }
            usersProblem = Self.message(error)
        }
        do {
            roles = try await SnowflakeRoleCatalog.roles(session: session)
            rolesProblem = nil
        } catch {
            if connection.noteFailure(error) { return }
            rolesProblem = Self.message(error)
        }
        if database.isEmpty { database = defaultDatabase } else if pane == .databaseRoles { await loadDatabaseRoles() }
        hasLoaded = true
        if userSelection.map({ name in !users.contains { $0.id == name } }) == true { userSelection = nil }
        if roleSelection.map({ name in !roles.contains { $0.id == name } }) == true { roleSelection = nil }
        if let pending = pendingSelection, pending.pane != .databaseRoles {
            pendingSelection = nil
            select(pending.pane, pending.name, then: pending.then)
        } else {
            loadDetail()
        }
    }

    /// The database the Database Roles list starts on: the connection's own, else the first that isn't Snowflake's.
    private var defaultDatabase: String {
        let names = (connection.databases ?? []).filter { !$0.isSystem }.map(\.name)
        let own = connection.initialDatabase
        return names.contains(own) ? own : names.first ?? ""
    }

    /// The databases the Database Roles list can show.
    var databaseNames: [String] {
        (connection.databases ?? []).filter { !$0.isSystem }.map(\.name)
    }

    func loadDatabaseRoles() async {
        guard let session = connection.session, !database.isEmpty else { return }
        let database = database
        isLoadingDatabaseRoles = true
        defer { isLoadingDatabaseRoles = false }
        do {
            let read = try await SnowflakeRoleCatalog.databaseRoles(in: database, session: session)
            guard database == self.database else { return }
            databaseRoles = read
            databaseRolesProblem = nil
        } catch {
            if connection.noteFailure(error) { return }
            guard database == self.database else { return }
            databaseRolesProblem = Self.message(error)
        }
        if databaseRoleSelection.map({ id in !databaseRoles.contains { $0.id == id } }) == true { databaseRoleSelection = nil }
        if let pending = pendingSelection, pending.pane == .databaseRoles {
            pendingSelection = nil
            select(.databaseRoles, pending.name, then: pending.then)
        }
    }

    private func databaseChanged() {
        databaseRoles = []
        databaseRolesProblem = nil
        databaseRoleSelection = nil
        if pane == .databaseRoles { Task { await loadDatabaseRoles() } }
    }

    private func paneChanged() {
        if pane == .databaseRoles, databaseRoles.isEmpty, hasLoaded { Task { await loadDatabaseRoles() } }
        loadDetail()
    }

    /// Reads the facts of what's selected in the list in front.
    private func loadDetail() {
        detailTask?.cancel()
        isLoadingDetail = false
        userDescription = nil
        userNetworkPolicy = nil
        userRoles = []
        userTokens = []
        userProblem = nil
        tokensProblem = nil
        roleMembers = []
        roleGrants = []
        roleProblem = nil
        guard let session = connection.session else { return }
        switch pane {
        case .users:
            guard let user = selectedUser else { return }
            isLoadingDetail = true
            detailTask = Task { await readUser(user, session: session) }
        case .roles:
            guard let role = selectedRole else { return }
            isLoadingDetail = true
            detailTask = Task { await readRole(role.grantee, session: session) }
        case .databaseRoles:
            guard let role = selectedDatabaseRole else { return }
            isLoadingDetail = true
            detailTask = Task { await readRole(role.grantee, session: session) }
        }
    }

    /// Reads what DESCRIBE USER, its network policy, its roles and its tokens say, each on its own: a role that can't
    /// describe the user may still see its roles.
    private func readUser(_ user: SnowflakeUser, session: any RelationalSession) async {
        func current() -> Bool { !Task.isCancelled && selectedUser?.id == user.id }
        defer { if selectedUser?.id == user.id { isLoadingDetail = false } }
        var problems: [String] = []
        do {
            let description = try await SnowflakeUserCatalog.describe(user.name, session: session)
            if current() { userDescription = description }
            let policy = try await SnowflakeUserCatalog.networkPolicy(of: user.name, session: session)
            if current() { userNetworkPolicy = policy }
        } catch {
            if error is CancellationError || connection.noteFailure(error) { return }
            problems.append(Self.message(error))
        }
        do {
            let roles = try await SnowflakeRoleCatalog.roles(ofUser: user.name, session: session)
            if current() { userRoles = roles }
        } catch {
            if error is CancellationError || connection.noteFailure(error) { return }
            if problems.isEmpty { problems.append(Self.message(error)) }
        }
        if current(), !problems.isEmpty { userProblem = problems.joined(separator: " ") }
        do {
            let tokens = try await SnowflakeUserCatalog.tokens(of: user.name, session: session)
            if current() { userTokens = tokens }
        } catch {
            if error is CancellationError || connection.noteFailure(error) { return }
            if current() { tokensProblem = Self.message(error) }
        }
    }

    private func readRole(_ role: SnowflakeGrantee, session: any RelationalSession) async {
        let selected = { [weak self] in self?.selectedGrantee == role }
        defer { if selected() { isLoadingDetail = false } }
        do {
            let members = try await SnowflakeRoleCatalog.grants(of: role, session: session)
            let grants = try await SnowflakeGrantCatalog.grants(to: role, session: session)
            guard !Task.isCancelled, selected() else { return }
            roleMembers = members
            roleGrants = grants
        } catch {
            guard !(error is CancellationError), selected() else { return }
            if connection.noteFailure(error) { return }
            roleProblem = Self.message(error)
        }
    }

    static func message(_ error: any Error) -> String {
        let text = OpenConnection.message(error)
        guard let advice = SnowflakeGrantWords.privilegeAdvice(for: error) else { return text }
        return text + (text.hasSuffix(".") ? " " : ". ") + advice
    }

    // MARK: What's shown

    var shownUsers: [SnowflakeUser] {
        users.filter { SnowflakeGrantWords.matches(search, $0.name, $0.loginName, $0.displayName, $0.email, $0.comment, $0.defaultRole) }
    }

    var shownRoles: [SnowflakeRole] {
        roles.filter { SnowflakeGrantWords.matches(search, $0.name, $0.comment, $0.owner) }
    }

    var shownDatabaseRoles: [SnowflakeDatabaseRole] {
        databaseRoles.filter { SnowflakeGrantWords.matches(search, $0.name, $0.comment, $0.owner) }
    }

    var selectedUser: SnowflakeUser? { users.first { $0.id == userSelection } }
    var selectedRole: SnowflakeRole? { roles.first { $0.id == roleSelection } }
    var selectedDatabaseRole: SnowflakeDatabaseRole? { databaseRoles.first { $0.id == databaseRoleSelection } }

    /// The role or database role selected in the list in front.
    var selectedGrantee: SnowflakeGrantee? {
        switch pane {
        case .users: selectedUser?.grantee
        case .roles: selectedRole?.grantee
        case .databaseRoles: selectedDatabaseRole?.grantee
        }
    }

    /// The roles a role has (`GRANT ROLE … TO ROLE` it), from SHOW GRANTS TO ROLE.
    var grantedRoles: [SnowflakeGrant] { roleGrants.filter { $0.grantedRole != nil } }

    /// Its privileges on objects, without the roles it has.
    var privileges: [SnowflakeGrant] { roleGrants.filter { $0.grantedRole == nil } }

    /// Selects a user, role or database role by name once the lists have it, then does `then` (open its sheet).
    func select(_ pane: Pane, _ name: String, then: (() -> Void)? = nil) {
        self.pane = pane
        let ready = pane == .databaseRoles ? !isLoadingDatabaseRoles && !databaseRoles.isEmpty : hasLoaded
        guard ready else {
            pendingSelection = (pane, name, then)
            return
        }
        switch pane {
        case .users:
            guard let user = users.first(where: { $0.name == name }) else { return }
            if !shownUsers.contains(user) { search = "" }
            userSelection = user.id
        case .roles:
            guard let role = roles.first(where: { $0.name == name }) else { return }
            if !shownRoles.contains(role) { search = "" }
            roleSelection = role.id
        case .databaseRoles:
            guard let role = databaseRoles.first(where: { $0.name == name }) else { return }
            if !shownDatabaseRoles.contains(role) { search = "" }
            databaseRoleSelection = role.id
        }
        then?()
    }

    func select(user name: String, then: (() -> Void)? = nil) { select(.users, name, then: then) }

    func select(role name: String, then: (() -> Void)? = nil) { select(.roles, name, then: then) }

    // MARK: Changing

    /// Why nothing can be changed here: a read-only connection; nil when changes can be made.
    var changeRefusal: String? {
        connection.isReadOnly ? "“\(connection.name)” is read-only, so its users and roles are shown but can’t be changed here." : nil
    }

    /// Why the selected role can't be renamed or dropped: one of Snowflake's own, or the tab's refusal.
    var roleRefusal: String? {
        if let changeRefusal { return changeRefusal }
        if let role = selectedRole, role.isSystem { return "\(role.name) is one of Snowflake’s own roles: it can’t be renamed or dropped." }
        return nil
    }

    /// A runner for the tab's changes; nil (with a notice) when the connection isn't connected.
    func runner(hiding change: SnowflakeUserChange? = nil) -> SnowflakeGrantRunner? {
        let runner = change.flatMap { SnowflakeGrantRunner(connection, hiding: $0) } ?? SnowflakeGrantRunner(connection)
        if runner == nil { notice = ("“\(connection.name)” isn’t connected.", true) }
        return runner
    }

    /// Shows a review of statements that run one at a time, then reads the lists again and selects `select`.
    func review(_ title: String, _ message: String, action: String, isDestructive: Bool = false, statements: [String], runner: SnowflakeGrantRunner? = nil,
                confirmName: String? = nil, select: (Pane, String)?, notice text: String) {
        guard changeRefusal == nil, let runner = runner ?? self.runner() else { return }
        let state = RelationalChangeState(title: title, message: message, actionTitle: action, isDestructive: isDestructive, connection: runner,
                                          change: RelationalChange(statements: statements, mode: .eachOnItsOwn, database: ""), confirmName: confirmName)
        state.onDone = { [weak self] in self?.changed(select: select, notice: text) }
        state.onPartlyApplied = { [weak self] in self?.changed(select: select, notice: nil) }
        state.present(over: hostWindow)
    }

    /// After a change: reads the lists again (so the tab shows what Snowflake has now), selects what was changed, and
    /// tells the explorer its Users and Roles changed. A change made only in part has no notice: its sheet is still up.
    func changed(select: (Pane, String)?, notice text: String?) {
        if let text { notice = (text, false) }
        controller?.noteSnowflakeAccessChanged(on: connection)
        if let select { pendingSelection = (select.0, select.1, nil) }
        Task { await load() }
    }

    // Users

    func newUser() {
        guard changeRefusal == nil else { return }
        SnowflakeUserFormState.present(original: nil, model: self)
    }

    func editUser() {
        guard changeRefusal == nil, let user = selectedUser else { return }
        let draft = SnowflakeUserDraft(user: user, description: userDescription, networkPolicy: userNetworkPolicy)
        SnowflakeUserFormState.present(original: draft, model: self)
    }

    func setPassword() {
        guard changeRefusal == nil, let user = selectedUser, user.type != .service else { return }
        SnowflakeUserPasswordFormState.present(user: user, model: self)
    }

    func setPublicKey(_ slot: SnowflakeUserKeySlot) {
        guard changeRefusal == nil, let user = selectedUser else { return }
        SnowflakeUserKeyFormState.present(user: user, slot: slot, model: self)
    }

    func removePublicKey(_ slot: SnowflakeUserKeySlot) {
        guard let user = selectedUser else { return }
        review("Remove \(user.name)’s \(slot.title.lowercased())?", "Clients signing in with its private key can’t sign in any more.",
               action: "Remove Key", isDestructive: true, statements: [SnowflakeUserSQL.setPublicKey(user.name, slot: slot, key: nil)],
               select: (.users, user.name), notice: "\(user.name)’s \(slot.title.lowercased()) was removed.")
    }

    func toggleDisabled() {
        guard let user = selectedUser else { return }
        let disabling = !user.isDisabled
        review(disabling ? "Disable \(user.name)?" : "Enable \(user.name)?",
               disabling ? "\(user.name) can’t sign in, and its sessions and queries running now are stopped." : "\(user.name) can sign in again.",
               action: disabling ? "Disable" : "Enable", isDestructive: disabling, statements: [SnowflakeUserSQL.setDisabled(user.name, disabling)],
               select: (.users, user.name), notice: disabling ? "\(user.name) is disabled." : "\(user.name) is enabled.")
    }

    func unlockUser() {
        guard let user = selectedUser, user.isLocked else { return }
        review("Unlock \(user.name)?", "Snowflake locked \(user.name) after failed sign-ins; unlocked, it can sign in again now.", action: "Unlock",
               statements: [SnowflakeUserSQL.unlock(user.name)], select: (.users, user.name), notice: "\(user.name) is unlocked.")
    }

    func dropUser() {
        guard let user = selectedUser else { return }
        let isSelf = connection.snowflakeProfile.map { $0.user.uppercased() == user.loginName.uppercased() || $0.user.uppercased() == user.name.uppercased() } ?? false
        review("Drop the user \(user.name)?", "The user can’t sign in any more; what it owns stays, owned by its roles."
               + (isSelf ? " It’s the user this connection signs in as." : ""), action: "Drop", isDestructive: true,
               statements: [SnowflakeUserSQL.drop(user.name)], confirmName: isSelf ? user.name : nil, select: nil, notice: "\(user.name) was dropped.")
    }

    func addToken() {
        guard changeRefusal == nil, let user = selectedUser else { return }
        SnowflakeUserTokenFormState.present(user: user, model: self)
    }

    func removeToken(_ token: SnowflakeUserToken) {
        guard let user = selectedUser else { return }
        review("Remove the token \(token.name)?", "Whatever signs in with it can’t any more.", action: "Remove Token", isDestructive: true,
               statements: [SnowflakeUserSQL.removeToken(user: user.name, name: token.name)], select: (.users, user.name),
               notice: "The token \(token.name) was removed.")
    }

    /// Grant Role…: a role for the selected user.
    func grantRoleToUser() {
        guard changeRefusal == nil, let user = selectedUser else { return }
        SnowflakeRoleGrantFormState.present(role: nil, grantee: user.grantee, model: self)
    }

    /// Revoke…: a role from whoever has it.
    func revoke(_ grant: SnowflakeRoleGrant) {
        let select: (Pane, String)? = switch pane {
        case .users: selectedUser.map { (.users, $0.name) }
        case .roles: selectedRole.map { (.roles, $0.name) }
        case .databaseRoles: selectedDatabaseRole.map { (.databaseRoles, $0.name) }
        }
        review("Revoke \(grant.role.displayName) from \(grant.grantee.displayName)?",
               "\(grant.grantee.kind.title) \(grant.grantee.displayName) loses what \(grant.role.displayName) may do, unless another of its roles has it too.",
               action: "Revoke", isDestructive: true, statements: [SnowflakeRoleSQL.revoke(grant.role, from: grant.grantee)], select: select,
               notice: "\(grant.role.displayName) was revoked from \(grant.grantee.displayName).")
    }

    // Roles and database roles

    func newRole() {
        guard changeRefusal == nil else { return }
        SnowflakeRoleNameFormState.present(.newRole, model: self)
    }

    func newDatabaseRole() {
        guard changeRefusal == nil, !database.isEmpty else { return }
        SnowflakeRoleNameFormState.present(.newDatabaseRole(database), model: self)
    }

    /// Rename… of the selected role or database role.
    func renameSelectedRole() {
        switch pane {
        case .roles:
            guard roleRefusal == nil, let role = selectedRole else { return }
            SnowflakeRoleNameFormState.present(.rename(role.grantee, comment: role.comment), model: self)
        case .databaseRoles:
            guard changeRefusal == nil, let role = selectedDatabaseRole else { return }
            SnowflakeRoleNameFormState.present(.rename(role.grantee, comment: role.comment), model: self)
        case .users:
            break
        }
    }

    /// Comment… of the selected role or database role.
    func commentSelectedRole() {
        guard changeRefusal == nil else { return }
        switch pane {
        case .roles: if let role = selectedRole { SnowflakeRoleNameFormState.present(.comment(role.grantee, comment: role.comment), model: self) }
        case .databaseRoles: if let role = selectedDatabaseRole { SnowflakeRoleNameFormState.present(.comment(role.grantee, comment: role.comment), model: self) }
        case .users: break
        }
    }

    /// Grant Role…: the selected role (or database role) to a user or another role.
    func grantSelectedRole() {
        guard changeRefusal == nil, let role = selectedGrantee, role.isRole else { return }
        SnowflakeRoleGrantFormState.present(role: role, grantee: nil, model: self)
    }

    func dropSelectedRole() {
        switch pane {
        case .roles:
            guard roleRefusal == nil, let role = selectedRole else { return }
            review("Drop the role \(role.name)?", "Users and roles that have it lose what it may do; what it owns passes to the role that drops it.",
                   action: "Drop", isDestructive: true, statements: [SnowflakeRoleSQL.drop(role.name)], select: nil, notice: "\(role.name) was dropped.")
        case .databaseRoles:
            guard let role = selectedDatabaseRole else { return }
            review("Drop the database role \(role.id)?", "Roles that have it lose what it may do in \(role.database).", action: "Drop", isDestructive: true,
                   statements: [SnowflakeRoleSQL.dropDatabaseRole(role.database, role.name)], select: nil, notice: "\(role.id) was dropped.")
        case .users:
            break
        }
    }

    /// Revoke…: privileges of the selected role, a REVOKE for each object.
    func revokePrivileges(_ grants: [SnowflakeGrant]) {
        guard changeRefusal == nil, let grantee = selectedGrantee, let runner = runner() else { return }
        let revocable = grants.filter { !$0.isOwnership && $0.object != nil }
        guard !revocable.isEmpty else {
            notice = ("Ownership is transferred, never revoked: use Transfer Ownership… in the object’s Privileges.", true)
            return
        }
        let select: (Pane, String)? = pane == .databaseRoles ? selectedDatabaseRole.map { (.databaseRoles, $0.name) } : (.roles, grantee.name)
        let state = SnowflakeGrantRevoking.review(revocable, connection: runner)
        state.onDone = { [weak self] in self?.changed(select: select, notice: "The privileges were revoked from \(grantee.displayName).") }
        state.onPartlyApplied = { [weak self] in self?.changed(select: select, notice: nil) }
        state.present(over: hostWindow)
    }

    /// Opens the Privileges tab of a grant's object.
    func openObject(of grant: SnowflakeGrant) {
        guard let object = grant.object else { return }
        controller?.openSnowflakePrivileges(of: object, on: connection)
    }
}
