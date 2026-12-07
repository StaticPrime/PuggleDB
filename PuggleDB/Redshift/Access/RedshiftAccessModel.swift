import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Users, Groups and Roles tab of a Redshift connection (Connection ▸ Users, Groups and Roles): the cluster's or
/// workgroup's users, groups and roles, each list with the selected one's facts beside it, and the IAM roles each may
/// use (ASSUMEROLE). A user shows its options (superuser, CREATEDB, its password's expiry, connection limit, idle
/// session timeout, SYSLOG ACCESS, identity provider ID), its groups and roles; a group its users; a role who has it,
/// the roles it has and its system privileges. Its Privileges side shows what the selected one holds in a database,
/// read only when it's shown (on Serverless every query is billed).
///
/// Every change shows its SQL first (`RedshiftAccessRunner`), passwords as dots: New User…, Edit…, Set Password…,
/// Lock…, Unlock…, Give Objects To…, Drop…, New Group…, Members…, Rename…, New Role…, Grant Role…, Revoke…, System
/// Privileges…, Revoke All… and the IAM roles' Grant… and Revoke…. A read-only connection shows everything and changes
/// nothing; Redshift's own user (rdsdb) and roles (sys:…) can't be changed. A user who isn't a superuser sees only part
/// of some lists, and the tab says which.
@Observable
final class RedshiftAccessModel: RelationalTabModel {
    enum Pane: String, CaseIterable, Identifiable {
        case users = "Users"
        case groups = "Groups"
        case roles = "Roles"
        case iamRoles = "IAM Roles"
        var id: Self { self }
    }

    /// What the selected user's, group's or role's side shows.
    enum DetailPane: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case privileges = "Privileges"
        var id: Self { self }
    }

    static let identity = "redshift:access"

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var controller: RedshiftWindowController?
    var pane: Pane = .users { didSet { if pane != oldValue { paneChanged() } } }
    var detailPane: DetailPane = .overview { didSet { if detailPane != oldValue { readHeldIfShown() } } }
    var search = ""
    var notice: (text: String, isError: Bool)?

    private(set) var principals = RedshiftAccessPrincipals()
    private(set) var problem: String?
    private(set) var isLoading = false
    private(set) var hasLoaded = false

    var userSelection: RedshiftUser.ID? { didSet { if userSelection != oldValue { selectionChanged() } } }
    var groupSelection: RedshiftGroup.ID? { didSet { if groupSelection != oldValue { selectionChanged() } } }
    var roleSelection: RedshiftRole.ID? { didSet { if roleSelection != oldValue { selectionChanged() } } }

    /// The database whose privileges the Privileges side shows (privileges belong to a database's objects).
    var heldDatabase = "" { didSet { if heldDatabase != oldValue { readHeldIfShown() } } }
    private(set) var held: RedshiftHeldGrants?
    private(set) var heldProblem: String?
    private(set) var isLoadingHeld = false
    var heldSelection = Set<RedshiftGrant.ID>()

    private(set) var assumeRoleGrants: [RedshiftAssumeRoleGrant] = []
    private(set) var assumeRoleProblem: String?
    private(set) var isLoadingAssumeRoles = false
    private(set) var hasLoadedAssumeRoles = false
    var assumeRoleSelection = Set<RedshiftAssumeRoleGrant.ID>()

    /// What a command asked to select before the lists were read, and what to do then.
    @ObservationIgnored private var pendingSelection: (pane: Pane, name: String, then: (() -> Void)?)?
    @ObservationIgnored private var heldTask: Task<Void, Never>?

    init(connection: RelationalOpenConnection) {
        self.connection = connection
        heldDatabase = connection.initialDatabase
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { MenuBuilder.title("Security", in: .redshift) }
    var tabSymbol: String { "person.2.badge.key" }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftAccessView(model: self)) }

    func close() {
        heldTask?.cancel()
    }

    func refresh() {
        Task {
            await load()
            if pane == .iamRoles { await loadAssumeRoles() }
        }
    }

    // MARK: Reading

    /// Reads the users, groups and roles again, and what the selected one holds when that's shown.
    func load() async {
        guard let session = connection.session else {
            problem = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            principals = try await RedshiftAccessCatalog.principals(session: session)
            problem = nil
        } catch {
            if connection.noteFailure(error) { return }
            problem = RedshiftAccessWords.message(error)
        }
        hasLoaded = true
        if userSelection.map({ name in !principals.users.contains { $0.id == name } }) == true { userSelection = nil }
        if groupSelection.map({ name in !principals.groups.contains { $0.id == name } }) == true { groupSelection = nil }
        if roleSelection.map({ name in !principals.roles.contains { $0.id == name } }) == true { roleSelection = nil }
        if let pending = pendingSelection {
            pendingSelection = nil
            select(pending.pane, pending.name, then: pending.then)
        } else {
            readHeldIfShown()
        }
    }

    /// Reads who may use which IAM role (SVV_IAM_PRIVILEGES), when the IAM Roles list is shown.
    func loadAssumeRoles() async {
        guard let session = connection.session else { return }
        isLoadingAssumeRoles = true
        defer { isLoadingAssumeRoles = false }
        do {
            assumeRoleGrants = try await RedshiftGrantCatalog.assumeRoleGrants(session: session)
            assumeRoleProblem = nil
        } catch {
            if connection.noteFailure(error) { return }
            assumeRoleProblem = RedshiftAccessWords.message(error)
        }
        hasLoadedAssumeRoles = true
        assumeRoleSelection = assumeRoleSelection.filter { id in assumeRoleGrants.contains { $0.id == id } }
    }

    private func paneChanged() {
        if pane == .iamRoles, !hasLoadedAssumeRoles { Task { await loadAssumeRoles() } }
        selectionChanged()
    }

    private func selectionChanged() {
        heldTask?.cancel()
        held = nil
        heldProblem = nil
        heldSelection = []
        isLoadingHeld = false
        readHeldIfShown()
    }

    /// Reads what the selected user, group or role holds in `heldDatabase`, when its Privileges side is shown.
    func readHeldIfShown() {
        heldTask?.cancel()
        guard detailPane == .privileges, pane != .iamRoles, let grantee = selectedGrantee, let session = connection.session, !heldDatabase.isEmpty else {
            return
        }
        let database = heldDatabase
        isLoadingHeld = true
        heldTask = Task {
            do {
                let read = try await RedshiftGrantCatalog.grants(heldBy: grantee, in: database, session: session)
                guard !Task.isCancelled, selectedGrantee == grantee, heldDatabase == database else { return }
                held = read
                heldProblem = nil
                heldSelection = heldSelection.filter { id in read.grants.contains { $0.id == id } }
            } catch {
                guard !(error is CancellationError), !Task.isCancelled, selectedGrantee == grantee else { return }
                if connection.noteFailure(error) { return }
                held = nil
                heldProblem = RedshiftAccessWords.message(error)
            }
            if selectedGrantee == grantee { isLoadingHeld = false }
        }
    }

    // MARK: What's shown

    /// The databases whose privileges the Privileges side can show.
    var databaseNames: [String] {
        let names = (connection.databases ?? []).filter { !$0.isSystem }.map(\.name)
        return names.isEmpty ? [connection.initialDatabase].filter { !$0.isEmpty } : names
    }

    /// The user the session signed in as.
    var signedInAs: String? { connection.session?.user }

    var shownUsers: [RedshiftUser] {
        principals.users.filter { RedshiftAccessWords.matches(search, $0.name, $0.groups.joined(separator: " "), $0.externalID) }
    }

    var shownGroups: [RedshiftGroup] {
        principals.groups.filter { RedshiftAccessWords.matches(search, $0.name, $0.members.joined(separator: " ")) }
    }

    var shownRoles: [RedshiftRole] {
        principals.roles.filter { RedshiftAccessWords.matches(search, $0.name, $0.owner, $0.externalID) }
    }

    var shownAssumeRoleGrants: [RedshiftAssumeRoleGrant] {
        assumeRoleGrants.filter { RedshiftAccessWords.matches(search, $0.role, $0.grantee.name, $0.command.title) }
    }

    var selectedUser: RedshiftUser? { principals.users.first { $0.id == userSelection } }
    var selectedGroup: RedshiftGroup? { principals.groups.first { $0.id == groupSelection } }
    var selectedRole: RedshiftRole? { principals.roles.first { $0.id == roleSelection } }

    /// The user, group or role selected in the list in front.
    var selectedGrantee: RedshiftGrantee? {
        switch pane {
        case .users: selectedUser?.grantee
        case .groups: selectedGroup?.grantee
        case .roles: selectedRole?.grantee
        case .iamRoles: nil
        }
    }

    /// The roles the selected user or role has, and who has the selected role.
    func memberships(of grantee: RedshiftGrantee) -> [RedshiftRoleMembership] { principals.memberships(of: grantee) }

    var selectedHeldGrants: [RedshiftGrant] { held?.grants.filter { heldSelection.contains($0.id) } ?? [] }

    var selectedAssumeRoleGrants: [RedshiftAssumeRoleGrant] { assumeRoleGrants.filter { assumeRoleSelection.contains($0.id) } }

    /// The list Redshift wouldn't give that the pane in front needs, and why.
    var unreadNote: String? {
        let lists: [String] = switch pane {
        case .users: ["Users’ limits and settings", "Roles granted to users", "Groups"]
        case .groups: ["Groups"]
        case .roles: ["Roles", "Roles granted to users", "Roles granted to roles", "System privileges"]
        case .iamRoles: []
        }
        let unread = principals.unread.filter { lists.contains($0.list) }
        guard !unread.isEmpty else { return nil }
        let names = RedshiftAccessWords.list(unread.map { $0.list.lowercased() })
        return "Redshift didn’t give \(names) to \(signedInAs ?? "this user"), so what’s shown may be only part of it: \(unread[0].message)"
    }

    /// Selects a user, group or role by name once the lists have it, then does `then` (opens its sheet).
    func select(_ pane: Pane, _ name: String, then: (() -> Void)? = nil) {
        self.pane = pane
        guard hasLoaded else {
            pendingSelection = (pane, name, then)
            return
        }
        switch pane {
        case .users:
            guard let user = principals.users.first(where: { $0.name == name }) else { return }
            if !shownUsers.contains(user) { search = "" }
            userSelection = user.id
        case .groups:
            guard let group = principals.groups.first(where: { $0.name == name }) else { return }
            if !shownGroups.contains(group) { search = "" }
            groupSelection = group.id
        case .roles:
            guard let role = principals.roles.first(where: { $0.name == name }) else { return }
            if !shownRoles.contains(role) { search = "" }
            roleSelection = role.id
        case .iamRoles:
            break
        }
        then?()
    }

    // MARK: Changing

    /// Why nothing can be changed here: a read-only connection; nil when changes can be made.
    var changeRefusal: String? {
        connection.isReadOnly ? "“\(connection.name)” is read-only, so its users, groups and roles are shown but can’t be changed here." : nil
    }

    /// Why the selected user can't be changed: Redshift's own (rdsdb), or the tab's refusal.
    var userRefusal: String? {
        if let changeRefusal { return changeRefusal }
        if let user = selectedUser, user.isRedshiftInternal { return "rdsdb is Redshift’s own user: it can’t be changed or dropped." }
        return nil
    }

    /// Why the selected role can't be changed: one of Redshift's own, or the tab's refusal.
    var roleRefusal: String? {
        if let changeRefusal { return changeRefusal }
        if let role = selectedRole, role.isSystem { return "\(role.name) is one of Redshift’s own roles: it can be granted, but not changed or dropped." }
        return nil
    }

    /// A runner for the tab's changes; nil (with a notice) when the connection isn't signed in.
    func runner(hiding change: RedshiftAccessChange? = nil) -> RedshiftAccessRunner? {
        let runner = change.flatMap { RedshiftAccessRunner(connection, hiding: $0) } ?? RedshiftAccessRunner(connection)
        if runner == nil { notice = ("“\(connection.name)” isn’t connected.", true) }
        return runner
    }

    /// A change as the review runs it: in one transaction, unless a statement must run outside one (CREATE USER with
    /// FEDERATION, and ALTER USER, which a federated user needs); then each runs on its own, and the review says why.
    static func change(_ statements: [String], hiding: RedshiftAccessChange? = nil, database: String) -> RelationalChange {
        let shown = hiding?.redactedStatements ?? statements
        let alone = hiding.map { !$0.runsInOneTransaction } ?? false
        var change = RelationalChange(statements: shown, mode: alone ? .eachOnItsOwn : .together, database: database)
        if alone, let reason = hiding?.standaloneReason {
            change.runNote = shown.count > 1
                ? "Each statement runs on its own, outside a transaction: \(reason) If one fails, the ones before it stay done."
                : "It runs on its own, outside a transaction: \(reason)"
        }
        return change
    }

    /// Shows a review of statements, then reads the lists again and selects `select`.
    func review(_ title: String, _ message: String, action: String, isDestructive: Bool = false, statements: [String], hiding: RedshiftAccessChange? = nil,
                database: String? = nil, dropping: RedshiftGrantee? = nil, confirmName: String? = nil, warning: String? = nil, notes: [String] = [],
                select: (Pane, String)?, notice text: String) {
        guard changeRefusal == nil, !statements.isEmpty, let runner = runner(hiding: hiding) else { return }
        runner.dropping = dropping
        let state = RelationalChangeState(title: title, message: message, actionTitle: action, isDestructive: isDestructive, connection: runner,
                                          change: Self.change(statements, hiding: hiding, database: database ?? connection.initialDatabase),
                                          confirmName: confirmName, warning: warning, notes: notes)
        state.onDone = { [weak self] in self?.changed(select: select, notice: text) }
        state.onPartlyApplied = { [weak self] in self?.changed(select: select, notice: nil) }
        state.present(over: hostWindow)
    }

    /// After a change: reads the lists again (so the tab shows what Redshift has now) and selects what was changed. A
    /// change made only in part has no notice: its sheet is still up.
    func changed(select: (Pane, String)?, notice text: String?) {
        if let text { notice = (text, false) }
        if let select { pendingSelection = (select.0, select.1, nil) }
        Task {
            await load()
            if hasLoadedAssumeRoles { await loadAssumeRoles() }
        }
    }

    // Users

    func newUser() {
        guard changeRefusal == nil else { return }
        RedshiftAccessUserForm.present(original: nil, model: self)
    }

    func editUser() {
        guard userRefusal == nil, let user = selectedUser else { return }
        RedshiftAccessUserForm.present(original: user, model: self)
    }

    /// Set Password… of the selected user; `unlocking` also lets a locked-out user sign in again (LOGIN).
    func setPassword(unlocking: Bool = false) {
        guard userRefusal == nil, let user = selectedUser else { return }
        RedshiftAccessPasswordForm.present(user: user, unlocking: unlocking, model: self)
    }

    func lockUser() {
        guard userRefusal == nil, let user = selectedUser else { return }
        review("Lock \(user.name) out?", "\(user.name) can’t sign in until Unlock… gives it a new password.", action: "Lock", isDestructive: true,
               statements: [RedshiftUserSQL.lock(user.name)], select: (.users, user.name), notice: "\(user.name) is locked out.")
    }

    func dropUser() {
        guard userRefusal == nil, let user = selectedUser else { return }
        if let me = signedInAs, me == user.name {
            notice = ("You can’t drop the user you’re signed in as.", true)
            return
        }
        let database = connection.initialDatabase
        review("Drop the user \(user.name)?",
               "\(user.name) can’t sign in any more. Redshift refuses while it owns objects or holds privileges in \(database), the database it checks; "
                   + "objects it owns in other databases are left with no owner Redshift can name.",
               action: "Drop", isDestructive: true, statements: [RedshiftUserSQL.drop(user.name)], database: database, dropping: user.grantee,
               select: nil, notice: "\(user.name) was dropped.")
    }

    /// Give Objects To…: what the selected user owns in a database, given to another user.
    func giveObjects() {
        guard userRefusal == nil, let user = selectedUser else { return }
        RedshiftAccessOwnerForm.present(user: user, database: heldDatabase.isEmpty ? connection.initialDatabase : heldDatabase, model: self)
    }

    // Groups

    func newGroup() {
        guard changeRefusal == nil else { return }
        RedshiftAccessGroupForm.present(original: nil, model: self)
    }

    func editGroup() {
        guard changeRefusal == nil, let group = selectedGroup else { return }
        RedshiftAccessGroupForm.present(original: group, model: self)
    }

    func dropGroup() {
        guard changeRefusal == nil, let group = selectedGroup else { return }
        let database = connection.initialDatabase
        review("Drop the group \(group.name)?",
               "Its users lose what the group was granted, unless they hold it otherwise. Redshift refuses while the group holds privileges in \(database).",
               action: "Drop", isDestructive: true, statements: [RedshiftGroupSQL.drop(group.name)], database: database, dropping: group.grantee,
               select: nil, notice: "\(group.name) was dropped.")
    }

    // Roles

    func newRole() {
        guard changeRefusal == nil else { return }
        RedshiftAccessRoleForm.present(original: nil, model: self)
    }

    func editRole() {
        guard roleRefusal == nil, let role = selectedRole else { return }
        RedshiftAccessRoleForm.present(original: role, model: self)
    }

    /// Grant Role…: from a user's side, a role for it; from a role's, the role to a user or another role.
    func grantRole() {
        guard changeRefusal == nil else { return }
        switch pane {
        case .users:
            guard let user = selectedUser else { return }
            RedshiftAccessRoleGrantForm.present(role: nil, grantee: user.grantee, model: self)
        case .roles:
            guard let role = selectedRole else { return }
            RedshiftAccessRoleGrantForm.present(role: role.name, grantee: nil, model: self)
        default:
            break
        }
    }

    /// Revoke…: a role from whoever has it.
    func revoke(_ grant: RedshiftRoleGrant) {
        let select: (Pane, String)? = switch pane {
        case .users: selectedUser.map { (.users, $0.name) }
        case .roles: selectedRole.map { (.roles, $0.name) }
        default: nil
        }
        review("Revoke \(grant.role) from \(grant.grantee.displayName)?",
               "\(grant.grantee.kind.title) \(grant.grantee.displayName) loses what \(grant.role) may do, unless it holds that otherwise.",
               action: "Revoke", isDestructive: true, statements: [RedshiftRoleSQL.revoke([grant.role], from: grant.grantee)], select: select,
               notice: "\(grant.role) was revoked from \(grant.grantee.displayName).")
    }

    func editSystemPrivileges() {
        guard changeRefusal == nil, let role = selectedRole else { return }
        RedshiftAccessSystemPrivilegesForm.present(role: role.name, held: principals.systemPrivileges(of: role.name), model: self)
    }

    func dropRole() {
        guard roleRefusal == nil, let role = selectedRole, let runner = runner() else { return }
        runner.dropping = role.grantee
        let holders = principals.holders(of: role.name).count + principals.memberships(of: role.grantee).count
        let database = connection.initialDatabase
        let state = RelationalChangeState(
            title: "Drop the role \(role.name)?",
            message: "Users and roles that have it lose what it may do. Redshift refuses while it’s granted to users or roles, or has roles of its own, unless FORCE takes it from them first.",
            actionTitle: "Drop", isDestructive: true, connection: runner,
            options: [RelationalChangeOption(id: "force", title: "Take it from the users and roles that have it first (FORCE)",
                                             help: "DROP ROLE … FORCE revokes it from every user and role, and its roles from it, then drops it.", isOn: holders > 0)]
        ) { chosen in
            RelationalChange(statements: [RedshiftRoleSQL.drop(role.name, force: chosen["force"] ?? false)], mode: .together, database: database)
        }
        state.onDone = { [weak self] in self?.changed(select: nil, notice: "\(role.name) was dropped.") }
        state.present(over: hostWindow)
    }

    // Privileges held

    /// Revoke…: the selected privileges the user, group or role holds.
    func revokeHeld(_ grants: [RedshiftGrant]) {
        guard changeRefusal == nil, let held, let grantee = selectedGrantee else { return }
        let own = grants.filter { $0.grantee == grantee }
        guard !own.isEmpty else {
            notice = ("Those privileges come from PUBLIC or a group or role \(grantee.displayName) is in: revoke them there.", true)
            return
        }
        review(own.count == 1 ? "Revoke \(own[0].privilege) on \(own[0].object.displayName) from \(grantee.displayName)?"
                   : "Revoke \(own.count) privileges from \(grantee.displayName)?",
               "\(grantee.displayName) can’t do those things any more, unless it holds them otherwise. Nothing is revoked with CASCADE: privileges it granted on stay.",
               action: "Revoke", isDestructive: true, statements: RedshiftGrantSQL.revokes(of: own), database: held.database,
               select: (pane, grantee.name), notice: "The privileges were revoked from \(grantee.displayName).")
    }

    /// Revoke All…: everything the selected one holds in the database shown, itself (not through PUBLIC, a group or a role).
    func revokeAllHeld() {
        guard let held else { return }
        revokeHeld(held.own)
    }

    /// Opens the Privileges tab of a grant's object.
    func openObject(of grant: RedshiftGrant) {
        controller?.openRedshiftPrivileges(of: grant.object, on: connection)
    }

    // IAM roles

    func grantAssumeRole() {
        guard changeRefusal == nil else { return }
        RedshiftAccessAssumeRoleForm.present(model: self)
    }

    func revokeAssumeRoles(_ grants: [RedshiftAssumeRoleGrant]) {
        guard !grants.isEmpty else { return }
        review(grants.count == 1 ? "Revoke the use of \(grants[0].role) for \(grants[0].command.title) from \(grants[0].grantee.displayName)?"
                   : "Revoke \(grants.count) uses of IAM roles?",
               "Their COPY, UNLOAD, external functions or CREATE MODEL can’t use those IAM roles any more. Superusers keep every IAM role.",
               action: "Revoke", isDestructive: true, statements: grants.map { RedshiftAssumeRoleSQL.revoke([$0.role], from: $0.grantee, for: $0.command) },
               select: nil, notice: "The IAM roles were revoked.")
    }

    /// Limit IAM Roles…: REVOKE ASSUMEROLE ON ALL FROM PUBLIC, after which only what's granted here is allowed.
    func limitAssumeRoles() {
        review("Limit IAM roles to the ones granted?",
               "Until a superuser runs this once, every user may use every IAM role the cluster or workgroup has for COPY, UNLOAD, external functions and CREATE MODEL. After it, only superusers and the grants listed here may.",
               action: "Limit", isDestructive: true, statements: [RedshiftAssumeRoleSQL.firstUse], select: nil,
               notice: "IAM roles are limited to the ones granted.")
    }
}
