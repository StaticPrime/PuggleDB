import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The account sheet's contents, for a new user or role (CREATE USER, CREATE ROLE) or a change to one (RENAME USER and
/// one ALTER USER with only what changed, role grants, SET DEFAULT ROLE): its name and host; how it signs in (a
/// caching SHA-2 or native password, or on Amazon Aurora an IAM token) and its password (made up here when asked,
/// kept as a second one while applications move over, or the old one discarded); its password rules (expiry,
/// history, reuse, the current password to change it, locking after failed sign-ins); its limits; the TLS it must
/// use; its roles and default roles. The SQL is shown under the form, its passwords hidden; Copy SQL copies it as it
/// runs. When the server refuses a change part way, the sheet goes on from what it took: a new account is edited from then
/// on. A new password for the account the connection signs in as is used by the window's next connections, and kept in the
/// connection unless that's turned off.
@MainActor
@Observable
final class MySQLAccountSheetState {
    enum Section: String, CaseIterable, Identifiable {
        case general = "General"
        case password = "Password Rules"
        case limits = "Limits"
        case tls = "TLS"
        case roles = "Roles"
        var id: Self { self }
    }

    /// When the password expires, as the form offers it.
    enum LifetimeChoice: String, CaseIterable, Identifiable {
        case serverDefault = "The server’s default"
        case never = "Never"
        case days = "After some days"
        var id: Self { self }
    }

    /// The TLS an account must sign in over, as the form offers it.
    enum TLSChoice: String, CaseIterable, Identifiable {
        case none = "Not required"
        case ssl = "Required"
        case x509 = "A valid client certificate"
        case specified = "A specific certificate or cipher"
        var id: Self { self }
    }

    /// The sheet being shown, for the self-tests.
    static weak var shown: MySQLAccountSheetState?

    /// The account as the server has it; nil for a new one.
    private(set) var existing: MySQLAccount?
    let connection: RelationalOpenConnection
    let settings: MySQLAccountSettings?
    let availableRoles: [MySQLAccount]
    var draft: MySQLAccountDraft
    var password = ""
    var confirmation = ""
    var showsPassword = false
    /// A new password for the connection's own account is kept in the connection, too.
    var keepsPassword = true
    var section: Section = .general
    let runner = MySQLServerChangeRunner()
    /// The account's privileges on routines, read when MySQL keeps them under another spelling of its name
    /// (`MySQLAccounts.leavesRoutinePrivilegesBehind`), for a rename to grant them again to the new name; nil until read.
    private(set) var routineGrants: [MySQLGrant]?
    /// The server's accounts as the tab lists them: a rename removes what MySQL leaves of the account in mysql.procs_priv
    /// only when no account has that spelling.
    @ObservationIgnored var accountNames: [MySQLAccountName]?
    @ObservationIgnored var onDone: ((MySQLAccountName, String) -> Void)?
    /// After a change the server took part of, before refusing the rest.
    @ObservationIgnored var onPartlyApplied: ((MySQLAccountName) -> Void)?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored weak var window: NSWindow?

    init(existing: MySQLAccount?, kind: MySQLAccountDraft.Kind, connection: RelationalOpenConnection, settings: MySQLAccountSettings?,
         roles: [MySQLAccount]) {
        self.existing = existing
        self.connection = connection
        self.settings = settings
        availableRoles = roles
        if let existing {
            draft = MySQLAccountDraft(existing)
        } else {
            let plugin = settings.map(\.defaultPlugin).flatMap { $0.usesPassword ? $0 : nil } ?? .cachingSHA2
            draft = MySQLAccountDraft(kind: kind, name: MySQLAccountName(user: "", host: "%"), authentication: kind == .role ? .none : .password(plugin))
        }
    }

    var isNew: Bool { existing == nil }

    var isRole: Bool { draft.kind == .role }

    var server: MySQLServerInfo? { connection.mySQLServerInfo }

    /// Whether the server is MariaDB: one password per account, no password history, reuse or current-password rules
    /// and no locking after failed sign-ins per account, no comments, one default role, and a statement time limit.
    var isMariaDB: Bool { connection.isMariaDB }

    /// An account's name as the form shows it: MariaDB's roles by their name alone.
    func shownName(_ name: MySQLAccountName) -> String { name.shown(on: server) }

    /// The sections the form has: a role has no password, limits or TLS of its own.
    var sections: [Section] { isRole ? [.general, .roles] : Section.allCases }

    /// The draft with the password typed.
    var effectiveDraft: MySQLAccountDraft {
        var draft = draft
        draft.password = password.isEmpty ? nil : password
        return draft
    }

    var change: MySQLServerAdminChange {
        guard let server else { return MySQLServerAdminChange() }
        guard let existing else { return MySQLAccounts.create(effectiveDraft, server: server, settings: settings) }
        var change = MySQLAccounts.alter(existing, to: effectiveDraft, server: server, settings: settings, routineGrants: routineGrants ?? [],
                                         accounts: accountNames)
        if let passwordWarning { change.warnings.append(passwordWarning) }
        return change
    }

    /// A rename waits for the account's privileges on routines while they're read (`readRoutineGrants`).
    private var awaitsRoutineGrants: Bool {
        guard let existing, draft.name != existing.name else { return false }
        return routineGrants == nil && MySQLAccounts.leavesRoutinePrivilegesBehind(existing.name)
    }

    /// Reads the account's grants when MySQL keeps its privileges on routines under another spelling of its name, which
    /// RENAME USER leaves behind; one that can't be read leaves the rename to go on without granting them again.
    func readRoutineGrants() async {
        guard let existing, MySQLAccounts.leavesRoutinePrivilegesBehind(existing.name), let session = connection.mySQLSession else { return }
        let name = existing.name
        let grants = (try? await MySQLAccounts.grants(for: name, session: session)) ?? []
        if self.existing?.name == name { routineGrants = grants }
    }

    /// What stops Apply: the Kit's problems with the draft (given the server's account settings, so a sign-in plug-in
    /// the server doesn't load is refused), and passwords that don't match.
    var problems: [String] {
        guard let server else { return [mySQLServerNotConnected] }
        var problems = MySQLAccounts.problems(effectiveDraft, existing: existing, server: server, settings: settings)
        if usesPassword, !password.isEmpty, !showsPassword, password != confirmation { problems.append("The two passwords don’t match.") }
        return problems
    }

    var areaRefusal: String? { MySQLServerAccess.of(connection).refusal(.accounts) }

    var canApply: Bool {
        let change = change
        return !runner.isRunning && problems.isEmpty && change.refusal == nil && !change.isEmpty && areaRefusal == nil
            && connection.mySQLSession != nil && !connection.isReadOnly && !awaitsRoutineGrants
    }

    var title: String {
        if let existing { return "Edit \(shownName(existing.name))" }
        return isRole ? "New Role" : "New User"
    }

    /// The button that runs the change.
    var actionTitle: String {
        guard isNew else { return "Apply" }
        return isRole ? "Create Role" : "Create User"
    }

    // MARK: Signing in

    /// The plug-ins the form offers (the account's own too, when it's another).
    var pluginChoices: [MySQLAuthenticationPlugin] {
        guard let server else { return [.cachingSHA2, .native] }
        var choices = MySQLAccounts.authenticationChoices(server: server, settings: settings)
        if let plugin = existing?.plugin, !choices.contains(plugin) { choices.append(plugin) }
        return choices
    }

    var plugin: MySQLAuthenticationPlugin {
        get {
            switch draft.authentication {
            case .password(let plugin): plugin
            case .awsIAM: .awsIAM
            case .none: existing?.plugin ?? .cachingSHA2
            }
        }
        set {
            if newValue == .awsIAM {
                draft.authentication = .awsIAM
            } else if newValue.usesPassword {
                draft.authentication = .password(newValue)
            } else {
                draft.authentication = .none
            }
        }
    }

    /// Whether the account signs in with a password, so the form asks for one.
    var usesPassword: Bool { !isRole && plugin.usesPassword }

    /// Whether the server can keep the current password as a second one (MySQL 8.0.14 and later).
    var offersRetainedPassword: Bool { !isNew && !isMariaDB && (server?.isAtLeast(8, 0, 14) ?? false) }

    /// Whether the account is the one PuggleDB is signed in as.
    private var isSignedIn: Bool {
        guard let existing, let server else { return false }
        return MySQLAccounts.isSignedIn(as: existing.name, server: server)
    }

    /// Whether a new password was typed for the account the connection itself signs in as, with a password of its own.
    private var setsConnectionsPassword: Bool {
        guard isSignedIn, usesPassword, !password.isEmpty, case .password(let user)? = connection.mySQLProfile?.authentication else { return false }
        return user.trimmingCharacters(in: .whitespaces) == existing?.name.user
    }

    /// Whether the new password can be kept in the connection: it's the connection's own account's, as saved now too.
    var offersToKeepPassword: Bool {
        setsConnectionsPassword && MySQLExpiredPassword.isSameAccount(connection.workspace?.app?.library[connection.id]?.mySQL, connection.mySQLProfile)
    }

    /// What a new password for the account PuggleDB is signed in as means for the connection when it isn't kept there.
    private var passwordWarning: String? {
        guard isSignedIn, usesPassword, !password.isEmpty, !draft.retainsCurrentPassword, let existing, let profile = connection.mySQLProfile else { return nil }
        switch profile.authentication {
        case .password:
            if offersToKeepPassword, keepsPassword { return nil }
            return "You’re signed in as \(existing.name): connecting again is refused until the connection’s settings have the new password."
        case .secretsManager:
            return "You’re signed in as \(existing.name): the connection reads its password from AWS Secrets Manager, so give the secret the new one too."
        case .awsIAM:
            return nil
        }
    }

    /// Makes up a password and shows it, so it can be read and copied.
    func generatePassword() {
        password = MySQLAccounts.generatePassword()
        confirmation = password
        showsPassword = true
    }

    // MARK: Password rules

    var lifetimeChoice: LifetimeChoice {
        get {
            switch draft.passwordOptions.lifetime {
            case .serverDefault: .serverDefault
            case .never: .never
            case .days: .days
            }
        }
        set {
            switch newValue {
            case .serverDefault: draft.passwordOptions.lifetime = .serverDefault
            case .never: draft.passwordOptions.lifetime = .never
            case .days: draft.passwordOptions.lifetime = .days(lifetimeDays)
            }
        }
    }

    var lifetimeDays: Int {
        get { if case .days(let days) = draft.passwordOptions.lifetime { days } else { 90 } }
        set { draft.passwordOptions.lifetime = .days(newValue) }
    }

    var followsHistoryDefault: Bool {
        get { draft.passwordOptions.history == nil }
        set { draft.passwordOptions.history = newValue ? nil : (settings?.passwordHistory ?? 0) }
    }

    var history: Int {
        get { draft.passwordOptions.history ?? settings?.passwordHistory ?? 0 }
        set { draft.passwordOptions.history = newValue }
    }

    var followsReuseDefault: Bool {
        get { draft.passwordOptions.reuseIntervalDays == nil }
        set { draft.passwordOptions.reuseIntervalDays = newValue ? nil : (settings?.passwordReuseInterval ?? 0) }
    }

    var reuseDays: Int {
        get { draft.passwordOptions.reuseIntervalDays ?? settings?.passwordReuseInterval ?? 0 }
        set { draft.passwordOptions.reuseIntervalDays = newValue }
    }

    var locksUntilUnlocked: Bool {
        get { draft.passwordOptions.lockTime == .unbounded }
        set { draft.passwordOptions.lockTime = newValue ? .unbounded : .days(max(lockDays, 1)) }
    }

    var lockDays: Int {
        get { if case .days(let days) = draft.passwordOptions.lockTime { days } else { 1 } }
        set { draft.passwordOptions.lockTime = .days(newValue) }
    }

    // MARK: TLS

    var tlsChoice: TLSChoice {
        get {
            switch draft.tls {
            case .none: .none
            case .ssl: .ssl
            case .x509: .x509
            case .specified: .specified
            }
        }
        set {
            switch newValue {
            case .none: draft.tls = .none
            case .ssl: draft.tls = .ssl
            case .x509: draft.tls = .x509
            case .specified: draft.tls = .specified(issuer: tlsIssuer.nilIfEmpty, subject: tlsSubject.nilIfEmpty, cipher: tlsCipher.nilIfEmpty)
            }
        }
    }

    var tlsIssuer: String {
        get { if case .specified(let issuer, _, _) = draft.tls { issuer ?? "" } else { "" } }
        set { draft.tls = .specified(issuer: newValue.nilIfEmpty, subject: tlsSubject.nilIfEmpty, cipher: tlsCipher.nilIfEmpty) }
    }

    var tlsSubject: String {
        get { if case .specified(_, let subject, _) = draft.tls { subject ?? "" } else { "" } }
        set { draft.tls = .specified(issuer: tlsIssuer.nilIfEmpty, subject: newValue.nilIfEmpty, cipher: tlsCipher.nilIfEmpty) }
    }

    var tlsCipher: String {
        get { if case .specified(_, _, let cipher) = draft.tls { cipher ?? "" } else { "" } }
        set { draft.tls = .specified(issuer: tlsIssuer.nilIfEmpty, subject: tlsSubject.nilIfEmpty, cipher: newValue.nilIfEmpty) }
    }

    var comment: String {
        get { draft.comment ?? "" }
        set { draft.comment = newValue.isEmpty ? nil : newValue }
    }

    // MARK: Roles

    func hasRole(_ role: MySQLAccountName) -> Bool { draft.roles.contains { $0.role == role } }

    func setRole(_ role: MySQLAccountName, _ on: Bool) {
        if on {
            if !hasRole(role) { draft.roles.append(MySQLRoleGrant(role: role)) }
        } else {
            draft.roles.removeAll { $0.role == role }
            draft.defaultRoles.removeAll { $0 == role }
        }
    }

    func hasAdminOption(_ role: MySQLAccountName) -> Bool { draft.roles.first { $0.role == role }?.withAdminOption ?? false }

    func setAdminOption(_ role: MySQLAccountName, _ on: Bool) {
        guard let index = draft.roles.firstIndex(where: { $0.role == role }) else { return }
        draft.roles[index].withAdminOption = on
    }

    func isDefault(_ role: MySQLAccountName) -> Bool { draft.defaultRoles.contains(role) }

    func setDefault(_ role: MySQLAccountName, _ on: Bool) {
        if on, isMariaDB {
            // MariaDB turns on one default role at sign-in: choosing one replaces the other.
            setRole(role, true)
            draft.defaultRoles = [role]
        } else if on {
            setRole(role, true)
            if !draft.defaultRoles.contains(role) { draft.defaultRoles.append(role) }
        } else {
            draft.defaultRoles.removeAll { $0 == role }
        }
    }

    // MARK: Applying

    func apply() async -> Bool {
        guard canApply else { return false }
        let change = change, name = draft.name
        let newPassword = setsConnectionsPassword ? password : nil, keeps = offersToKeepPassword && keepsPassword
        // What's said after it is about this try, not one before.
        runner.problem = nil
        guard await runner.run(change, on: connection, area: .accounts, risk: .edit, title: isNew ? "Create \(shownName(name))?" : "Change \(shownName(name))?",
                               action: actionTitle, window: window) else {
            await goOn(after: change, newPassword: newPassword, keeps: keeps)
            return false
        }
        close()
        var text = isNew ? "\(shownName(name)) was made." : "\(shownName(name)) was changed."
        if let newPassword {
            let problem = await use(newPassword, keeps: keeps)
            if let problem {
                tell("The new password isn’t in your keychain", problem, over: window)
            } else if keeps {
                text += " Its new password is in your keychain for “\(connection.name)”."
            }
        }
        onDone?(name, text)
        return true
    }

    /// The connection's account has a new password on the server: the window's next connections sign in with it, and it's
    /// kept in the keychain when that was asked for. Why it couldn't be, in a sentence.
    private func use(_ newPassword: String, keeps: Bool) async -> String? {
        connection.mySQLSession?.usePassword(newPassword)
        guard keeps, let library = connection.workspace?.app?.library else { return nil }
        return await MySQLExpiredPassword.keep(newPassword, for: connection.saved, in: library)
    }

    /// After a change that failed or was stopped part way: reads the account as the server has it now, so that the sheet
    /// applies only what's left. An account that was made is edited from here on; a password that was set isn't set again.
    private func goOn(after change: MySQLServerAdminChange, newPassword: String?, keeps: Bool) async {
        let applied = runner.applied.count
        // What a stopped change had applied isn't known: a new account is taken for made only when the server has it.
        guard runner.problem != nil, applied > 0 || runner.wasStopped || (existing != nil && change.statements.count > 1),
              let session = connection.mySQLSession else { return }
        // A statement that holds a password shows hidden.
        if zip(change.statements, change.redactedStatements).prefix(applied).contains(where: { $0 != $1 }) {
            password = ""
            confirmation = ""
            draft.retainsCurrentPassword = false
            if let newPassword, let problem = await use(newPassword, keeps: keeps) { runner.problem = [runner.problem, problem].compactMap { $0 }.joined(separator: " ") }
        }
        // Made or renamed, it has the draft's name; MySQL keeps hosts in lower case.
        guard let accounts = try? await MySQLAccounts.accounts(session: session),
              let account = accounts.first(where: { $0.name == existing?.name })
                ?? accounts.first(where: { $0.name.user == draft.name.user && $0.name.host == draft.name.host.lowercased() }) else { return }
        if account.name != existing?.name { draft.name = account.name }
        if let existing { draft.follow(account, from: existing) }
        if !account.hasSecondaryPassword { draft.discardsOldPassword = false }
        // Made by a stopped CREATE USER, it has the password it was made with.
        if existing == nil, runner.wasStopped {
            password = ""
            confirmation = ""
        }
        let renamed = account.name != existing?.name
        existing = account
        if renamed {
            routineGrants = nil
            await readRoutineGrants()
        }
        onPartlyApplied?(account.name)
    }

    func present(over window: NSWindow?) {
        self.window = window
        Self.shown = self
        RelationalSheet.present(title, over: window) { closer in
            self.close = { [weak self] in
                closer.close()
                if Self.shown === self { Self.shown = nil }
            }
            return MySQLAccountSheet(state: self)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: The sheet

/// The account sheet: its title, the form's sections (one at a time, in a scroll view), then the SQL and Apply.
struct MySQLAccountSheet: View {
    @Bindable var state: MySQLAccountSheetState

    var body: some View {
        let change = state.change
        let problems = state.problems
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: state.isRole ? "person.2.fill" : "person.fill").foregroundStyle(Theme.accent)
                    Text(state.title).font(.db(15, .bold)).lineLimit(1).truncationMode(.middle)
                }
                Picker("Section", selection: $state.section) {
                    ForEach(state.sections) { section in Text(section.rawValue).tag(section) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .accessibilityLabel("Account sheet section")
                ScrollView {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                        switch state.section {
                        case .general: general
                        case .password: passwordRules
                        case .limits: limits
                        case .tls: tls
                        case .roles: roles
                        }
                    }
                    .font(.db(12))
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Tall enough for all of New User's General section.
                .frame(height: 320)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bar))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
                MySQLServerScriptPreview(change: change, connection: state.connection, height: 70)
                MySQLServerChangeStatus(change: change, problems: problems, runner: state.runner, areaRefusal: state.areaRefusal)
            }
            .padding(18)
            Divider()
            MySQLServerChangeButtons(change: change, problems: problems, runner: state.runner, connection: state.connection,
                                     actionTitle: state.actionTitle, canApply: state.canApply, cancel: { state.close() },
                                     apply: { Task { await state.apply() } })
                .padding(14)
        }
        .frame(width: 640)
    }

    /// A row of the form: its label on the right of the first column, its control after it.
    private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        GridRow {
            Text(label).foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
            content()
        }
    }

    /// A heading across both columns.
    private func heading(_ title: String) -> some View {
        GridRow {
            Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary).padding(.top, 6).gridCellColumns(2)
        }
    }

    @ViewBuilder
    private var general: some View {
        row(state.isRole ? "Role name" : "User name") {
            TextField("", text: $state.draft.name.user, prompt: Text(state.isRole ? "app_reader" : "jane"))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260)
                .accessibilityLabel(state.isRole ? "Role name" : "User name")
        }
        row("Host") {
            HStack(spacing: 8) {
                TextField("", text: $state.draft.name.host, prompt: Text("%"))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 160)
                    .accessibilityLabel("Host")
                Text("% for anywhere; _ and % match any characters").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
        if !state.isRole {
            heading("Signing In")
            row("Signs in with") {
                Picker("Signs in with", selection: $state.plugin) {
                    ForEach(state.pluginChoices, id: \.self) { plugin in Text(plugin.displayName).tag(plugin) }
                }
                .labelsHidden()
                .frame(width: 260, alignment: .leading)
            }
            if state.plugin == .awsIAM {
                row("") {
                    Text("Amazon Aurora checks an IAM token instead of a password. The IAM identity that connects needs rds-db:connect for this account in its IAM policy.")
                        .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 420, alignment: .leading)
                }
            } else if state.usesPassword {
                row(state.isNew ? "Password" : "New password") {
                    HStack(spacing: 6) {
                        Group {
                            if state.showsPassword {
                                TextField("", text: $state.password, prompt: Text(state.isNew ? "" : "Leave empty to keep it")).font(.code(12))
                            } else {
                                SecureField("", text: $state.password, prompt: Text(state.isNew ? "" : "Leave empty to keep it"))
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                        .accessibilityLabel(state.isNew ? "Password" : "New password")
                        Button("Generate") { state.generatePassword() }
                            .help("Make up a strong password, and show it so you can copy it")
                    }
                }
                if !state.showsPassword {
                    row("Confirm") {
                        SecureField("", text: $state.confirmation).textFieldStyle(.roundedBorder).frame(width: 260).accessibilityLabel("Confirm the password")
                    }
                }
                row("") { Toggle("Show the password", isOn: $state.showsPassword).toggleStyle(.checkbox) }
                if state.offersRetainedPassword, !state.password.isEmpty {
                    row("") {
                        Toggle("Keep the current password working too, until it’s discarded", isOn: $state.draft.retainsCurrentPassword).toggleStyle(.checkbox)
                            .help("RETAIN CURRENT PASSWORD: applications can move to the new password one by one")
                    }
                }
                if state.offersToKeepPassword {
                    row("") {
                        Toggle("Save the new password in this connection", isOn: $state.keepsPassword).toggleStyle(.checkbox)
                            .help("“\(state.connection.name)” signs in as this account: its password in your keychain is replaced once the server has the new one")
                    }
                }
                if state.existing?.hasSecondaryPassword == true {
                    row("") { Toggle("Stop the previous password working", isOn: $state.draft.discardsOldPassword).toggleStyle(.checkbox).help("DISCARD OLD PASSWORD") }
                }
                row("") {
                    Toggle("Expire the password now: it must be changed at the next sign-in", isOn: $state.draft.expiresPasswordNow).toggleStyle(.checkbox)
                }
            }
            row("") { Toggle("Locked: it can’t sign in", isOn: $state.draft.isLocked).toggleStyle(.checkbox) }
            if !state.isMariaDB {
                row("Comment") { TextField("", text: $state.comment).textFieldStyle(.roundedBorder).frame(width: 360).accessibilityLabel("Comment") }
            }
        }
    }

    @ViewBuilder
    private var passwordRules: some View {
        heading("Expiry")
        row("The password expires") {
            HStack(spacing: 8) {
                Picker("The password expires", selection: $state.lifetimeChoice) {
                    ForEach(MySQLAccountSheetState.LifetimeChoice.allCases) { choice in Text(choice.rawValue).tag(choice) }
                }
                .labelsHidden()
                .frame(width: 190, alignment: .leading)
                if state.lifetimeChoice == .days {
                    number($state.lifetimeDays, in: 1...65_535, "Days until the password expires", unit: state.lifetimeDays == 1 ? "day" : "days")
                }
            }
        }
        if state.isMariaDB {
            row("") {
                Text("MariaDB has no password history, reuse or current-password rules per account, and doesn’t lock one account after failed sign-ins: its password_reuse_check plug-in and max_password_errors setting apply to every account.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 420, alignment: .leading)
            }
        } else {
            heading("Reuse")
            row("Can’t reuse the last") {
                HStack(spacing: 8) {
                    Toggle("The server’s default", isOn: $state.followsHistoryDefault).toggleStyle(.checkbox)
                        .accessibilityLabel("Can’t reuse the last: the server’s default")
                    if !state.followsHistoryDefault {
                        number($state.history, in: 0...65_535, "Passwords that can’t be reused",
                               unit: state.history == 0 ? "(no limit)" : state.history == 1 ? "password" : "passwords")
                    }
                }
            }
            row("Can’t reuse for") {
                HStack(spacing: 8) {
                    Toggle("The server’s default", isOn: $state.followsReuseDefault).toggleStyle(.checkbox)
                        .accessibilityLabel("Can’t reuse for: the server’s default")
                    if !state.followsReuseDefault {
                        number($state.reuseDays, in: 0...65_535, "Days before a password can be reused",
                               unit: state.reuseDays == 0 ? "(no limit)" : state.reuseDays == 1 ? "day" : "days")
                    }
                }
            }
            row("Changing it needs the current one") {
                Picker("Changing it needs the current one", selection: $state.draft.passwordOptions.requiresCurrent) {
                    Text("The server’s default").tag(MySQLPasswordRequireCurrent.serverDefault)
                    Text("Yes").tag(MySQLPasswordRequireCurrent.required)
                    Text("No").tag(MySQLPasswordRequireCurrent.optional)
                }
                .labelsHidden()
                .frame(width: 190, alignment: .leading)
            }
            heading("Failed Sign-Ins")
            row("Lock after") {
                let attempts = state.draft.passwordOptions.failedLoginAttempts
                number($state.draft.passwordOptions.failedLoginAttempts, in: 0...32_767, "Failed sign-ins in a row that lock the account",
                       unit: attempts == 0 ? "(never)" : attempts == 1 ? "failure" : "failures in a row")
            }
            if state.draft.passwordOptions.failedLoginAttempts > 0 {
                row("For") {
                    HStack(spacing: 8) {
                        Toggle("Until it’s unlocked", isOn: $state.locksUntilUnlocked).toggleStyle(.checkbox)
                        if !state.locksUntilUnlocked {
                            number($state.lockDays, in: 1...32_767, "Days it stays locked", unit: state.lockDays == 1 ? "day" : "days")
                        }
                    }
                }
            }
        }
    }

    /// A whole number to type, with arrows that step it, and what it counts. One the server wouldn't take stays as typed,
    /// and the sheet's problems say so.
    private func number(_ value: Binding<Int>, in range: ClosedRange<Int>, _ label: String, unit: String) -> some View {
        HStack(spacing: 4) {
            TextField(label, value: value, format: .number).labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
                .multilineTextAlignment(.trailing).frame(width: 70).accessibilityLabel(label)
            Stepper(label, value: value, in: range).labelsHidden()
            Text(unit).fixedSize()
        }
    }

    @ViewBuilder
    private var limits: some View {
        row("Queries an hour") { limitField($state.draft.limits.queriesPerHour, "Queries an hour") }
        row("Updates an hour") { limitField($state.draft.limits.updatesPerHour, "Updates an hour") }
        row("Connections an hour") { limitField($state.draft.limits.connectionsPerHour, "Connections an hour") }
        row("Connections at once") { limitField($state.draft.limits.userConnections, "Connections at once") }
        if state.isMariaDB {
            row("Statement time") {
                HStack(spacing: 4) {
                    TextField("", value: $state.draft.limits.statementSeconds, format: .number).textFieldStyle(.roundedBorder).monospacedDigit()
                        .frame(width: 120).accessibilityLabel("Seconds a statement may run")
                    Text("seconds a statement may run (MAX_STATEMENT_TIME)").fixedSize()
                }
            }
        }
        row("") {
            Text("0 means no limit; connections at once then follow the server’s max_user_connections.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func limitField(_ value: Binding<Int>, _ label: String) -> some View {
        TextField("", value: value, format: .number).textFieldStyle(.roundedBorder).monospacedDigit().frame(width: 120).accessibilityLabel(label)
    }

    @ViewBuilder
    private var tls: some View {
        row("TLS") {
            Picker("TLS", selection: $state.tlsChoice) {
                ForEach(MySQLAccountSheetState.TLSChoice.allCases) { choice in Text(choice.rawValue).tag(choice) }
            }
            .labelsHidden()
            .frame(width: 260, alignment: .leading)
        }
        if state.tlsChoice == .specified {
            row("Issuer") { tlsField("Issuer", $state.tlsIssuer, prompt: "/C=US/O=Example/CN=CA") }
            row("Subject") { tlsField("Subject", $state.tlsSubject, prompt: "/C=US/O=Example/CN=client") }
            row("Cipher") { tlsField("Cipher", $state.tlsCipher, prompt: "ECDHE-RSA-AES256-GCM-SHA384") }
        }
    }

    private func tlsField(_ label: String, _ text: Binding<String>, prompt: String) -> some View {
        TextField("", text: text, prompt: Text(prompt)).textFieldStyle(.roundedBorder).frame(width: 360).accessibilityLabel(label)
    }

    @ViewBuilder
    private var roles: some View {
        if state.availableRoles.isEmpty {
            GridRow {
                Text("The server has no roles to give. Make one with New Role… first.").foregroundStyle(Theme.textSecondary).gridCellColumns(2)
            }
        } else {
            GridRow {
                Text(state.isRole ? "A role can be given other roles; their privileges add up."
                     : state.isMariaDB ? "MariaDB turns on one default role as soon as it signs in; the others need SET ROLE."
                     : "Default roles are on as soon as it signs in; the others need SET ROLE.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary).gridCellColumns(2)
            }
            ForEach(state.availableRoles) { role in
                GridRow {
                    Toggle(state.shownName(role.name), isOn: Binding(get: { state.hasRole(role.name) }, set: { state.setRole(role.name, $0) }))
                        .font(.code(12))
                    HStack(spacing: 14) {
                        Toggle("Can grant", isOn: Binding(get: { state.hasAdminOption(role.name) }, set: { state.setAdminOption(role.name, $0) }))
                            .disabled(!state.hasRole(role.name))
                            .help("WITH ADMIN OPTION: it may give the role to others")
                            .accessibilityLabel("Can grant \(state.shownName(role.name))")
                        if !state.isRole {
                            Toggle("On at sign-in", isOn: Binding(get: { state.isDefault(role.name) }, set: { state.setDefault(role.name, $0) }))
                                .help(state.isMariaDB ? "The default role: MariaDB turns on one" : "A default role")
                                .accessibilityLabel("\(state.shownName(role.name)) on at sign-in")
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
        }
    }
}
