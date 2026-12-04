import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Accounts and Roles tab of a MySQL connection: the server's users and roles, with the selected one's facts (how
/// it signs in, its password rules, limits and TLS requirement, its roles and default roles, a role's members), its own
/// privileges at every level with its partial revokes (what it has on the whole server, but not in some databases), and
/// what SHOW GRANTS says it can do with its roles. New User…, New Role…, Edit…, Privileges…, Lock or Unlock…, Expire
/// Password… and Drop… each show their SQL before they run.
///
/// Accounts the server keeps for itself (MySQL's `mysql.sys`…, and on Amazon Aurora `rdsadmin`, `rds_superuser_role`,
/// the `AWS_…_ACCESS` roles) are marked and can't be changed. Once the server refuses a change for want of a
/// privilege, the tab turns read-only and says what's needed.
@Observable
final class MySQLAccountsModel: MySQLServerTool {
    enum Pane: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case privileges = "Privileges"
        case grants = "SHOW GRANTS"
        var id: Self { self }
    }

    /// Which accounts the list shows.
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case users = "Users"
        case roles = "Roles"
        var id: Self { self }
    }

    static let identity = MySQLToolKind.accounts.identity()

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var accounts: [MySQLAccount] = []
    /// The server's account settings, as last read.
    private(set) var settings: MySQLAccountSettings?
    /// Why the settings couldn't be read this time; nil when they were.
    private(set) var settingsProblem: String?
    let reading = MySQLServerReading()
    var notice: (text: String, isError: Bool)?
    var search = ""
    /// The columns the list is sorted by, from clicks on their headers; empty for users, then roles, by name.
    var sortOrder: [KeyPathComparator<MySQLAccount>] = []
    var filter: Filter = .all
    var showsReserved = true
    var pane: Pane = .overview { didSet { if pane != oldValue { loadSelected() } } }
    var selection: MySQLAccount.ID? { didSet { if selection != oldValue { loadSelected() } } }
    private(set) var grants: [MySQLGrant] = []
    private(set) var grantsText: [String] = []
    private(set) var grantsProblem: String?
    private(set) var isLoadingGrants = false
    /// The account a launch option or the explorer asked to select before the list was read.
    @ObservationIgnored var pendingSelection: MySQLAccountName?
    @ObservationIgnored private var grantsTask: Task<Void, Never>?

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { MySQLToolKind.accounts.title }
    var tabSymbol: String { MySQLToolKind.accounts.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLAccountsView(model: self)) }

    func close() {
        grantsTask?.cancel()
    }

    func refresh() {
        Task { await load() }
    }

    var hasLoaded: Bool { reading.hasFinished }
    var isLoading: Bool { reading.isReading }
    var problem: String? { reading.problem }

    /// Reads the accounts and the server's account settings again.
    func load() async {
        guard let (accounts, settings) = await reading.read(on: connection, { session in
            (try await MySQLAccounts.accounts(session: session), try await Self.settings(session: session))
        }) else { return }
        self.accounts = accounts
        switch settings {
        case .success(let read):
            self.settings = read
            settingsProblem = nil
        case .failure(let error):
            settingsProblem = "The server’s account settings couldn’t be read, so New User… goes by "
                + (self.settings == nil ? "\(connection.mySQLServerName)’s usual ones. " : "those read before. ") + MySQLServerText.message(error)
        }
        let before = selection
        if let pending = pendingSelection {
            pendingSelection = nil
            select(pending)
        } else if let selection, !accounts.contains(where: { $0.id == selection }) {
            self.selection = nil
        }
        // The same account selected again still has its privileges read again: they may have changed.
        if selection == before { loadSelected() }
    }

    /// The server's account settings, or why it wouldn't say; a lost connection is thrown.
    private static func settings(session: any MySQLSession) async throws -> Result<MySQLAccountSettings, any Error> {
        do {
            return .success(try await MySQLAccounts.settings(session: session))
        } catch {
            if error is CancellationError || (error as? DatabaseError)?.isConnectionFailure == true { throw error }
            return .failure(error)
        }
    }

    /// Selects an account by name (the explorer's, a launch option's), once the list has it.
    func select(_ name: MySQLAccountName) {
        guard hasLoaded else {
            pendingSelection = name
            return
        }
        if let account = accounts.first(where: { $0.name == name }) {
            if !showsReserved, account.isReserved { showsReserved = true }
            if filter == .users && account.isRole || filter == .roles && !account.isRole { filter = .all }
            selection = account.id
        }
    }

    /// The accounts the filter, the search and Show Reserved let through: users first, then roles, by name, unless a
    /// header's click sorts them otherwise.
    var shown: [MySQLAccount] {
        let shown = accounts.filter { account in
            (showsReserved || !account.isReserved) && (filter == .all || (filter == .roles) == account.isRole)
                && MySQLServerText.matches(search, account.name.user, account.name.host, account.plugin.displayName, account.comment)
        }
        guard sortOrder.isEmpty else { return shown.sorted(using: sortOrder) }
        return shown.sorted { ($0.isRole ? 1 : 0, $0.name) < ($1.isRole ? 1 : 0, $1.name) }
    }

    /// The title of the checkbox that shows the accounts the server keeps for itself.
    var reservedTitle: String {
        if isAurora { return "Aurora’s and MySQL’s own" }
        let serverName = connection.mySQLServerName
        return accounts.contains { $0.reservation == .amazonRDS } ? "Amazon RDS’s and \(serverName)’s own" : "\(serverName)’s own"
    }

    var selected: MySQLAccount? { accounts.first { $0.id == selection } }

    /// The partial revokes among SHOW GRANTS' statements (its REVOKE lines): the selected account's with its roles on.
    var shownPartialRevokes: [MySQLPartialRevoke] {
        if let server, server.isMariaDB { return MySQLAccounts.parseGrants(grantsText, server: server).partialRevokes }
        return MySQLAccounts.parseGrants(grantsText).partialRevokes
    }

    /// The roles an account can be given.
    var roles: [MySQLAccount] { accounts.filter(\.isRole) }

    /// What the status bar says of the server's account settings: how new accounts sign in, when passwords expire, and
    /// partial revokes when they're on.
    var settingsSummary: String? {
        guard let settings else { return nil }
        var parts = ["New accounts: \(settings.defaultPlugin.displayName)"]
        parts.append(settings.defaultPasswordLifetime == 0 ? "passwords don’t expire" : "passwords expire after \(MySQLServerText.plural(settings.defaultPasswordLifetime, "day"))")
        if settings.partialRevokes { parts.append("partial revokes on") }
        return parts.joined(separator: " · ")
    }

    /// Why accounts can't be changed here (a read-only connection, or a privilege the account lacks); nil when they can.
    var tabRefusal: String? { editRefusal(.accounts) }

    /// Why the selected account can't be changed: none selected, one the server keeps for itself, or the tab's refusal.
    var selectedRefusal: String? {
        guard let account = selected else { return "Select an account." }
        if let reservation = account.reservation { return reservation.explanation(for: account.name) }
        return tabRefusal
    }

    /// Reads the selected account's privileges, or what SHOW GRANTS says, for the pane in front.
    private func loadSelected() {
        grantsTask?.cancel()
        grants = []
        grantsText = []
        grantsProblem = nil
        guard let account = selected, let session, pane != .overview else { return }
        let pane = pane
        isLoadingGrants = true
        grantsTask = Task {
            defer { if selected?.id == account.id { isLoadingGrants = false } }
            do {
                if pane == .privileges {
                    let read = try await MySQLAccounts.grants(for: account.name, session: session)
                    guard selected?.id == account.id else { return }
                    grants = read
                } else {
                    let read = try await MySQLAccounts.showGrants(for: account.name, using: account.roles.map(\.role), session: session)
                    guard selected?.id == account.id else { return }
                    grantsText = read
                }
            } catch {
                if error is CancellationError { return }
                guard selected?.id == account.id else { return }
                grantsProblem = MySQLServerText.message(error)
            }
        }
    }

    // MARK: Changing

    /// New User… or New Role…: the account sheet, empty.
    func newAccount(role: Bool) {
        guard tabRefusal == nil else { return }
        let state = MySQLAccountSheetState(existing: nil, kind: role ? .role : .user, connection: connection, settings: settings, roles: roles)
        state.onDone = { [weak self] name, text in self?.changed(select: name, notice: text) }
        state.onPartlyApplied = { [weak self] name in self?.changed(select: name, notice: nil) }
        state.present(over: hostWindow)
    }

    /// Edit…: the selected account's sheet.
    func editSelected() {
        guard let account = selected, selectedRefusal == nil else { return }
        let state = MySQLAccountSheetState(existing: account, kind: account.isRole ? .role : .user, connection: connection, settings: settings,
                                           roles: roles.filter { $0.name != account.name })
        state.accountNames = accounts.map(\.name)
        state.onDone = { [weak self] name, text in self?.changed(select: name, notice: text) }
        state.onPartlyApplied = { [weak self] name in self?.changed(select: name, notice: nil) }
        state.present(over: hostWindow)
        Task { await state.readRoutineGrants() }
    }

    /// Privileges…: the selected account's privileges at every level.
    func editPrivileges(focus level: MySQLPrivilegeLevel? = nil) {
        guard let account = selected, selectedRefusal == nil else { return }
        MySQLGrantEditorState.open(for: account.name, isRole: account.isRole, focus: level, connection: connection, over: hostWindow,
                                   partlyApplied: { [weak self] in self?.changed(select: account.name, notice: nil) }, done: { [weak self] in
            self?.changed(select: account.name, notice: "\(account.name.shown(on: self?.server))’s privileges were changed.")
            self?.pane = .privileges
        })
    }

    /// Lock… or Unlock…: the selected account, after showing ALTER USER … ACCOUNT LOCK or UNLOCK.
    func toggleLock() {
        guard let account = selected, let server, selectedRefusal == nil, !account.isRole else { return }
        let locking = !account.isLocked
        let review = MySQLServerChangeReview(
            title: locking ? "Lock \(account.name)?" : "Unlock \(account.name)?",
            message: locking ? "\(account.name) can’t sign in until it’s unlocked; connections it has open stay open."
                : "\(account.name) can sign in again.",
            actionTitle: locking ? "Lock" : "Unlock", risk: .edit, connection: connection, area: .accounts,
            change: locking ? MySQLAccounts.lock(account.name, server: server) : MySQLAccounts.unlock(account.name, server: server))
        review.onDone = { [weak self] _ in self?.changed(select: account.name, notice: locking ? "\(account.name) is locked." : "\(account.name) is unlocked.") }
        review.present(over: hostWindow)
    }

    /// Expire Password…: the selected account must change its password the next time it signs in.
    func expirePassword() {
        guard let account = selected, let server, selectedRefusal == nil, !account.isRole else { return }
        let review = MySQLServerChangeReview(
            title: "Expire \(account.name)’s password?",
            message: "The next time \(account.name) signs in, it must set a new password before it can do anything else.",
            actionTitle: "Expire Password", risk: .edit, connection: connection, area: .accounts,
            change: MySQLAccounts.expirePassword(account.name, server: server))
        review.onDone = { [weak self] _ in self?.changed(select: account.name, notice: "\(account.name)’s password has expired.") }
        review.present(over: hostWindow)
    }

    /// Drop…: the selected account, after showing DROP USER or DROP ROLE.
    func dropSelected() {
        guard let account = selected, let server, selectedRefusal == nil else { return }
        let members = account.members.isEmpty ? "" : " \(MySQLServerText.plural(account.members.count, "account")) that have it lose its privileges."
        let review = MySQLServerChangeReview(
            title: account.isRole ? "Drop the role \(account.name.shown(on: server))?" : "Drop \(account.name)?",
            message: (account.isRole ? "The role and its privileges are dropped." : "The account and its privileges are dropped; connections it has open stay open until they close.")
                + members,
            actionTitle: "Drop", isDestructive: true, risk: .delete, connection: connection, area: .accounts,
            change: MySQLAccounts.drop(account, server: server, accounts: accounts.map(\.name)))
        review.onDone = { [weak self] _ in self?.changed(select: nil, notice: "\(account.name.shown(on: server)) was dropped.") }
        review.onPartlyApplied = { [weak self] in self?.changed(select: nil, notice: nil) }
        review.present(over: hostWindow)
    }

    /// After a change: reads the accounts again (so the tab shows what the server has now), selects the account, and
    /// tells the explorer its Users and Roles changed. A change made only in part has no notice: its sheet is still up.
    func changed(select name: MySQLAccountName?, notice text: String?) {
        notice = text.map { ($0, false) }
        windowController?.noteAccountsChanged(on: connection)
        Task {
            if let name { pendingSelection = name } else { selection = nil }
            reading.forget()
            await load()
        }
    }
}

// MARK: The view

/// The Accounts and Roles tab: the accounts on the left, the selected one's panes on the right.
struct MySQLAccountsView: View {
    @Bindable var model: MySQLAccountsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: "Accounts and Roles") { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                Picker("Show", selection: $model.filter) {
                    ForEach(MySQLAccountsModel.Filter.allCases) { filter in Text(filter.rawValue).tag(filter) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Which accounts")
                RelationalSearchField(text: $model.search, placeholder: "Search accounts", width: 170)
                Toggle(model.reservedTitle, isOn: $model.showsReserved)
                    .help("Show the accounts the server keeps for itself")
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the accounts again") { model.refresh() }
                BarDivider()
                BarButton(title: "New User…", symbol: "person.badge.plus", help: model.tabRefusal ?? "Make a user", isDisabled: model.tabRefusal != nil) {
                    model.newAccount(role: false)
                }
                BarButton(title: "New Role…", symbol: "person.2.badge.plus", help: model.tabRefusal ?? "Make a role", isDisabled: model.tabRefusal != nil) {
                    model.newAccount(role: true)
                }
            }
            Divider()
            if let refusal = model.tabRefusal {
                MySQLServerReadOnlyBar(text: refusal)
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.problem.flatMap({ model.accounts.isEmpty ? nil : $0 }) ?? model.settingsProblem {
                MySQLServerRetryBar(text: problem) { model.refresh() }
                Divider()
            }
            HSplitView {
                table
                    .frame(minWidth: 320, idealWidth: 430)
                MySQLAccountDetailView(model: model)
                    .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text("\(MySQLServerText.plural(model.accounts.filter { !$0.isRole }.count, "user")), \(MySQLServerText.plural(model.accounts.filter(\.isRole).count, "role"))")
                Spacer()
                if let summary = model.settingsSummary {
                    Text(summary).foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }

    private var table: some View {
        Table(model.shown, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Account", value: \.name) { account in
                HStack(spacing: 5) {
                    Image(systemName: account.isRole ? "person.2" : "person").font(.system(size: 11))
                        .foregroundStyle(account.isReserved ? Theme.textTertiary : Theme.accent)
                        .accessibilityLabel(account.isRole ? "Role" : "User")
                    Text(account.name.user.isEmpty ? "(anonymous)" : account.name.user).lineLimit(1)
                        .foregroundStyle(account.isReserved ? Theme.textSecondary : Theme.textPrimary)
                }
            }
            .width(min: 70, ideal: 80)
            TableColumn("Host", value: \.name.host) { account in Text(account.name.host).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 36, ideal: 40, max: 110)
            TableColumn("Signs In With", value: \.signInText) { account in
                Text(account.isRole ? "" : account.plugin.displayName).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    .help(account.isRole ? "" : account.plugin.displayName)
            }
            .width(min: 50, ideal: 60, max: 190)
            TableColumn("Status", value: \.statusText) { account in MySQLAccountBadges(account: account) }
                .width(min: 44, ideal: 54, max: 140)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: MySQLAccount.ID.self) { ids in
            if let id = ids.first, let account = model.accounts.first(where: { $0.id == id }) {
                let refusal = account.reservation.map { $0.explanation(for: account.name) } ?? model.tabRefusal
                Button("Edit…") { model.selection = id; model.editSelected() }.disabled(refusal != nil)
                Button("Privileges…") { model.selection = id; model.editPrivileges() }.disabled(refusal != nil)
                Divider()
                if !account.isRole {
                    Button(account.isLocked ? "Unlock…" : "Lock…") { model.selection = id; model.toggleLock() }.disabled(refusal != nil)
                    Button("Expire Password…") { model.selection = id; model.expirePassword() }.disabled(refusal != nil)
                }
                Divider()
                Button("Copy Name") { MySQLServerText.copy(model.server.map { account.name.sqlName(on: $0) } ?? account.name.sqlName) }
                Divider()
                Button("Drop…") { model.selection = id; model.dropSelected() }.disabled(refusal != nil)
            }
        } primaryAction: { ids in
            if let id = ids.first { model.selection = id; model.editSelected() }
        }
        .overlay {
            MySQLServerLoadOverlay(isLoading: model.reading.isPending, isEmpty: model.shown.isEmpty, problem: model.problem, emptySymbol: "person.2",
                                   emptyTitle: "No Accounts", emptyMessage: "No account matches the search and filters.")
        }
    }
}

extension MySQLPartialRevoke {
    /// Partial revokes in a few words: "without INSERT, UPDATE in mysql; without SELECT in pugshop".
    static func words(_ revokes: [MySQLPartialRevoke]) -> String {
        revokes.map { "without \($0.privileges.joined(separator: ", ")) in \($0.database)" }.joined(separator: "; ")
    }
}

/// What the Accounts list's columns sort by: how a user signs in, and its marks as `MySQLAccountBadges` shows them.
extension MySQLAccount {
    var signInText: String { isRole ? "" : plugin.displayName }
    var statusText: String {
        [reservation.map { $0 == .aurora ? "Aurora’s" : "Reserved" }, usesIAM ? "IAM" : nil, isLocked && !isRole ? "Locked" : nil,
         isPasswordExpired && !isRole ? "Expired" : nil].compactMap { $0 }.joined(separator: " ")
    }
}

/// An account's marks: reserved, IAM, locked, expired.
struct MySQLAccountBadges: View {
    let account: MySQLAccount

    var body: some View {
        HStack(spacing: 3) {
            if let reservation = account.reservation {
                RelationalBadge(text: reservation == .aurora ? "Aurora’s" : "Reserved", color: Theme.textSecondary, symbol: "lock.shield")
                    .help(reservation.explanation(for: account.name))
            }
            if account.usesIAM { RelationalBadge(text: "IAM", color: Theme.accentText).help("Signs in with an IAM token") }
            // A role is always locked (it can't sign in), so only a user's lock is worth a mark.
            if account.isLocked && !account.isRole { RelationalBadge(text: "Locked", color: Theme.warning, symbol: "lock.fill") }
            if account.isPasswordExpired && !account.isRole { RelationalBadge(text: "Expired", color: Theme.danger) }
        }
    }
}

/// The selected account's panes: its facts, its privileges, and SHOW GRANTS; with its commands.
private struct MySQLAccountDetailView: View {
    @Bindable var model: MySQLAccountsModel

    var body: some View {
        if let account = model.selected {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: account.isRole ? "person.2.fill" : "person.fill").foregroundStyle(Theme.accent)
                    Text(account.name.shown(on: model.server)).font(.db(14, .semibold)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .layoutPriority(1)
                    MySQLAccountBadges(account: account)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                Picker("Pane", selection: $model.pane) {
                    ForEach(MySQLAccountsModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .accessibilityLabel("Account pane")
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                HStack(spacing: 4) {
                    let refusal = model.selectedRefusal
                    BarButton(title: "Edit…", symbol: "pencil", help: refusal ?? "Change the account", isDisabled: refusal != nil) { model.editSelected() }
                    BarButton(title: "Privileges…", symbol: "key", help: refusal ?? "Change what the account may do", isDisabled: refusal != nil) {
                        model.editPrivileges()
                    }
                    if !account.isRole {
                        BarButton(title: account.isLocked ? "Unlock…" : "Lock…", symbol: account.isLocked ? "lock.open" : "lock",
                                  help: refusal ?? (account.isLocked ? "Let the account sign in again" : "Stop the account signing in"),
                                  isDisabled: refusal != nil) {
                            model.toggleLock()
                        }
                        BarButton(title: "Expire Password…", symbol: "clock.badge.exclamationmark", help: refusal ?? "Make the account set a new password",
                                  isDisabled: refusal != nil) { model.expirePassword() }
                    }
                    Spacer()
                    BarButton(title: "Drop…", symbol: "trash", help: refusal ?? "Drop the account", isDisabled: refusal != nil) { model.dropSelected() }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
                Divider()
                Group {
                    switch model.pane {
                    case .overview: MySQLAccountOverview(account: account, settings: model.settings, isAurora: model.isAurora, server: model.server)
                    case .privileges: privileges(account)
                    case .grants: showGrants
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Theme.canvas)
        } else {
            EmptyStateView(symbol: "person", title: "Select an Account", message: "How it signs in and what it may do show here.")
                .background(Theme.canvas)
        }
    }

    private func privileges(_ account: MySQLAccount) -> some View {
        VStack(spacing: 0) {
            if let problem = model.grantsProblem { NoticeBar(text: problem) }
            List {
                ForEach(model.grants) { grant in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: Self.symbol(of: grant.level)).font(.system(size: 11)).foregroundStyle(Theme.accent).frame(width: 16)
                            .accessibilityLabel(grant.level.kind.rawValue)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(grant.level.displayName).font(.db(12, .semibold))
                                if grant.level.isPattern { RelationalBadge(text: "Pattern", color: Theme.textSecondary).help("_ and % in the name match any characters") }
                                if grant.withGrantOption { RelationalBadge(text: "Can grant", color: Theme.accentText).help("WITH GRANT OPTION") }
                                if grant.level == .global, !account.partialRevokes.isEmpty, !grant.privileges.contains(where: MySQLPrivileges.isDynamic) {
                                    RelationalBadge(text: "Not everywhere", color: Theme.warning)
                                        .help("Partial revokes: " + MySQLPartialRevoke.words(account.partialRevokes))
                                }
                            }
                            Text(grant.privileges.isEmpty ? "Only the grant option" : grant.privileges.joined(separator: ", "))
                                .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
                if !account.partialRevokes.isEmpty {
                    Section("Taken back in some databases (partial revokes)") {
                        ForEach(account.partialRevokes) { revoke in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: "minus.circle").font(.system(size: 11)).foregroundStyle(Theme.warning).frame(width: 16)
                                    .accessibilityLabel("Partial revoke")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(revoke.database).font(.db(12, .semibold))
                                    Text("Without \(revoke.privileges.joined(separator: ", "))")
                                        .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                if !account.roles.isEmpty {
                    Section("Through its roles") {
                        Text("It also has what \(MySQLServerText.list(account.roles.map { $0.role.shown(on: model.server) })) may do; SHOW GRANTS shows it all.")
                            .font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .listStyle(.inset)
            .overlay {
                MySQLServerLoadOverlay(isLoading: model.isLoadingGrants, isEmpty: model.grants.isEmpty, problem: model.grantsProblem, emptySymbol: "key",
                                       emptyTitle: "No Privileges", emptyMessage: "The account has no privileges of its own beyond signing in.")
            }
        }
    }

    private var showGrants: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("What SHOW GRANTS says, with the account’s roles").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button { MySQLServerText.copy(model.grantsText.map { $0 + ";" }.joined(separator: "\n")) } label: {
                    Label("Copy", systemImage: "doc.on.doc").font(.db(11))
                }
                .buttonStyle(.borderless)
                .disabled(model.grantsText.isEmpty)
                .help("Copy the statements")
            }
            if let problem = model.grantsProblem {
                MySQLServerProblemBox(text: problem)
            }
            let revokes = model.shownPartialRevokes
            if !revokes.isEmpty {
                Label("Partial revokes (the REVOKE statements): \(MySQLPartialRevoke.words(revokes)).", systemImage: "minus.circle")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            MySQLServerCodeBox(text: model.grantsText.map { $0 + ";" }.joined(separator: "\n"),
                               placeholder: model.isLoadingGrants ? "Asking the server…" : "Nothing to show.", accessibilityLabel: "SHOW GRANTS")
        }
        .padding(12)
    }

    static func symbol(of level: MySQLPrivilegeLevel) -> String {
        switch level.kind {
        case .global: "server.rack"
        case .database: "cylinder"
        case .table: "tablecells"
        case .column: "list.bullet.indent"
        case .routine: "function"
        }
    }
}

/// An account's facts: how it signs in, its password and its rules, its limits, TLS, roles, members, comment.
struct MySQLAccountOverview: View {
    let account: MySQLAccount
    let settings: MySQLAccountSettings?
    let isAurora: Bool
    /// The server, so MariaDB's roles show by their name alone and its own rules show.
    var server: MySQLServerInfo?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let reservation = account.reservation {
                    MySQLServerProblemBox(text: reservation.explanation(for: account.name), symbol: "lock.shield.fill", color: Theme.textSecondary)
                }
                if !account.isRole {
                    MySQLServerSection(title: "Signing In") {
                        MySQLServerFactRow(label: "Signs in with", value: account.plugin.displayName, help: account.plugin.pluginName)
                        if account.usesIAM {
                            Text("It signs in with an IAM token, so it has no password here: the IAM identity that connects needs rds-db:connect for this account in its IAM policy.")
                                .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                        } else if account.plugin.usesPassword {
                            MySQLServerFactRow(label: "Password", value: passwordText)
                            MySQLServerFactRow(label: "Changed", value: MySQLServerText.when(account.passwordLastChanged),
                                               help: MySQLServerText.full(account.passwordLastChanged))
                        }
                        MySQLServerFactRow(label: "TLS", value: tlsText)
                        MySQLServerFactRow(label: "Locked", value: account.isLocked ? "Yes: it can’t sign in" : "No")
                    }
                    if account.plugin.usesPassword {
                        MySQLServerSection(title: "Password Rules") {
                            MySQLServerFactRow(label: "Expires", value: lifetimeText)
                            // MariaDB has no history, reuse, current-password or failed-sign-in rules per account.
                            if server?.isMariaDB != true {
                                MySQLServerFactRow(label: "Can’t reuse the last",
                                                   value: Self.reuseRule(account.passwordOptions.history, serverDefault: settings?.passwordHistory, "password"))
                                MySQLServerFactRow(label: "Can’t reuse for",
                                                   value: Self.reuseRule(account.passwordOptions.reuseIntervalDays, serverDefault: settings?.passwordReuseInterval, "day"))
                                MySQLServerFactRow(label: "Changing it needs", value: requireCurrentText)
                                MySQLServerFactRow(label: "Failed sign-ins", value: lockText)
                            }
                        }
                    }
                    MySQLServerSection(title: "Limits", subtitle: account.limits.isUnlimited ? "none" : nil) {
                        if !account.limits.isUnlimited {
                            MySQLServerFactRow(label: "Queries an hour", value: limit(account.limits.queriesPerHour))
                            MySQLServerFactRow(label: "Updates an hour", value: limit(account.limits.updatesPerHour))
                            MySQLServerFactRow(label: "Connections an hour", value: limit(account.limits.connectionsPerHour))
                            MySQLServerFactRow(label: "Connections at once", value: limit(account.limits.userConnections))
                            if server?.isMariaDB == true {
                                MySQLServerFactRow(label: "Statement time",
                                                   value: account.limits.statementSeconds == 0 ? "No limit" : "\(account.limits.statementSeconds.formatted()) s")
                            }
                        }
                    }
                }
                MySQLServerSection(title: account.isRole ? "Role" : "Roles") {
                    if !account.isRole || !account.roles.isEmpty {
                        MySQLServerFactRow(label: account.isRole ? "Has the roles" : "Granted roles",
                                           value: account.roles.map { $0.role.shown(on: server) + ($0.withAdminOption ? " (can grant)" : "") }.joined(separator: ", "))
                    }
                    if !account.isRole {
                        MySQLServerFactRow(label: "On at sign-in", value: account.defaultRoles.map { $0.shown(on: server) }.joined(separator: ", "))
                    }
                    if account.isRole {
                        MySQLServerFactRow(label: "Members", value: account.members.map { $0.shown(on: server) }.joined(separator: ", "))
                        Text("Give the role to an account in that account’s sheet (Edit…), under Roles.")
                            .font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                }
                if !account.partialRevokes.isEmpty {
                    MySQLServerSection(title: "Partial Revokes", subtitle: "what it has on the whole server, but not in these databases") {
                        ForEach(account.partialRevokes) { revoke in
                            MySQLServerFactRow(label: revoke.database, value: revoke.privileges.joined(separator: ", "))
                        }
                    }
                }
                if account.comment?.isEmpty == false || account.attributes?.isEmpty == false {
                    MySQLServerSection(title: "Notes") {
                        if let comment = account.comment, !comment.isEmpty { MySQLServerFactRow(label: "Comment", value: comment) }
                        if let attributes = account.attributes, !attributes.isEmpty { MySQLServerFactRow(label: "Attributes", value: attributes, isCode: true) }
                    }
                }
            }
            .padding(12)
        }
    }

    private var passwordText: String {
        var parts = [account.hasPassword ? "Set" : "Empty"]
        if account.isPasswordExpired { parts.append("expired: it must set a new one at sign-in") }
        if account.hasSecondaryPassword { parts.append("the previous one still works too") }
        return parts.joined(separator: "; ")
    }

    /// A rule on reusing passwords, in words: "5 passwords", "No limit" for 0, or the server's default and what it is.
    static func reuseRule(_ count: Int?, serverDefault: Int?, _ unit: String) -> String {
        guard let count else {
            return serverDefault.map { "Server default (\($0 == 0 ? "no limit" : MySQLServerText.plural($0, unit)))" } ?? "Server default"
        }
        return count == 0 ? "No limit" : MySQLServerText.plural(count, unit)
    }

    private var lifetimeText: String {
        switch account.passwordOptions.lifetime {
        case .serverDefault:
            guard let settings else { return "Server default" }
            return settings.defaultPasswordLifetime == 0 ? "Server default (never)" : "Server default (after \(MySQLServerText.plural(settings.defaultPasswordLifetime, "day")))"
        case .never: return "Never"
        case .days(let days): return "After \(MySQLServerText.plural(days, "day"))"
        }
    }

    private var requireCurrentText: String {
        switch account.passwordOptions.requiresCurrent {
        case .serverDefault: settings?.passwordRequireCurrent == true ? "Server default (the current password)" : "Server default (nothing more)"
        case .required: "The current password"
        case .optional: "Nothing more"
        }
    }

    private var lockText: String {
        let options = account.passwordOptions
        guard options.locksAfterFailedSignIns else { return "Don’t lock the account" }
        let time = switch options.lockTime {
        case .days(let days): "for \(MySQLServerText.plural(days, "day"))"
        case .unbounded: "until it’s unlocked"
        }
        return "\(options.failedLoginAttempts) in a row lock it \(time)"
    }

    private var tlsText: String {
        switch account.tls {
        case .none: "Not required"
        case .ssl: "Required"
        case .x509: "A valid client certificate"
        case .specified(let issuer, let subject, let cipher):
            ["A certificate", issuer.map { "issued by \($0)" }, subject.map { "for \($0)" }, cipher.map { "with the cipher \($0)" }]
                .compactMap { $0 }.joined(separator: " ")
        }
    }

    private func limit(_ value: Int) -> String { value == 0 ? "No limit" : value.formatted() }
}

extension MySQLAccountName {
    /// The name as the tools show it on this server: MariaDB's roles by their name alone (`description(on:)`), every
    /// other name as `description`.
    func shown(on server: MySQLServerInfo?) -> String { server.map { description(on: $0) } ?? description }
}
