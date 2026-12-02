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
/// runs.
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

    let existing: MySQLAccount?
    let connection: RelationalOpenConnection
    let settings: MySQLAccountSettings?
    let availableRoles: [MySQLAccount]
    var draft: MySQLAccountDraft
    var password = ""
    var confirmation = ""
    var showsPassword = false
    var section: Section = .general
    let runner = MySQLServerChangeRunner()
    @ObservationIgnored var onDone: ((MySQLAccountName, String) -> Void)?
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
        if let existing { return MySQLAccounts.alter(existing, to: effectiveDraft, server: server) }
        return MySQLAccounts.create(effectiveDraft, server: server)
    }

    var problems: [String] {
        guard let server else { return [mySQLServerNotConnected] }
        var problems = MySQLAccounts.problems(effectiveDraft, existing: existing, server: server)
        if usesPassword, !password.isEmpty, !showsPassword, password != confirmation { problems.append("The two passwords don’t match.") }
        return problems
    }

    var areaRefusal: String? { MySQLServerAccess.of(connection).refusal(.accounts) }

    var canApply: Bool {
        let change = change
        return !runner.isRunning && problems.isEmpty && change.refusal == nil && !change.isEmpty && areaRefusal == nil
            && connection.mySQLSession != nil && !connection.isReadOnly
    }

    var title: String {
        if let existing { return "Edit \(existing.name)" }
        return isRole ? "New Role" : "New User"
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
    var offersRetainedPassword: Bool { !isNew && (server?.isAtLeast(8, 0, 14) ?? false) }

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
        set { draft.passwordOptions.lifetime = .days(min(max(newValue, 1), 65_535)) }
    }

    var followsHistoryDefault: Bool {
        get { draft.passwordOptions.history == nil }
        set { draft.passwordOptions.history = newValue ? nil : (settings?.passwordHistory ?? 0) }
    }

    var history: Int {
        get { draft.passwordOptions.history ?? settings?.passwordHistory ?? 0 }
        set { draft.passwordOptions.history = max(newValue, 0) }
    }

    var followsReuseDefault: Bool {
        get { draft.passwordOptions.reuseIntervalDays == nil }
        set { draft.passwordOptions.reuseIntervalDays = newValue ? nil : (settings?.passwordReuseInterval ?? 0) }
    }

    var reuseDays: Int {
        get { draft.passwordOptions.reuseIntervalDays ?? settings?.passwordReuseInterval ?? 0 }
        set { draft.passwordOptions.reuseIntervalDays = max(newValue, 0) }
    }

    var locksUntilUnlocked: Bool {
        get { draft.passwordOptions.lockTime == .unbounded }
        set { draft.passwordOptions.lockTime = newValue ? .unbounded : .days(max(lockDays, 1)) }
    }

    var lockDays: Int {
        get { if case .days(let days) = draft.passwordOptions.lockTime { days } else { 1 } }
        set { draft.passwordOptions.lockTime = .days(min(max(newValue, 0), 32_767)) }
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
        if on {
            setRole(role, true)
            if !draft.defaultRoles.contains(role) { draft.defaultRoles.append(role) }
        } else {
            draft.defaultRoles.removeAll { $0 == role }
        }
    }

    // MARK: Applying

    func apply() async -> Bool {
        guard canApply else { return false }
        let name = draft.name
        guard await runner.run(change, on: connection, area: .accounts, risk: .edit, title: isNew ? "Make \(name)?" : "Change \(name)?",
                               action: "Apply", window: window) else { return false }
        close()
        onDone?(name, isNew ? "\(name) was made." : "\(name) was changed.")
        return true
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
                .frame(height: 250)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bar))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
                MySQLServerScriptPreview(change: change, connection: state.connection, height: 70)
                MySQLServerChangeStatus(change: change, problems: problems, runner: state.runner, areaRefusal: state.areaRefusal)
            }
            .padding(18)
            Divider()
            MySQLServerChangeButtons(change: change, problems: problems, runner: state.runner, connection: state.connection,
                                     actionTitle: state.isNew ? "Make" : "Apply", canApply: state.canApply, cancel: { state.close() },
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
                .frame(width: 260)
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
                if state.existing?.hasSecondaryPassword == true {
                    row("") { Toggle("Stop the previous password working", isOn: $state.draft.discardsOldPassword).toggleStyle(.checkbox).help("DISCARD OLD PASSWORD") }
                }
                row("") {
                    Toggle("Expire the password now: it must be changed at the next sign-in", isOn: $state.draft.expiresPasswordNow).toggleStyle(.checkbox)
                }
            }
            row("") { Toggle("Locked: it can’t sign in", isOn: $state.draft.isLocked).toggleStyle(.checkbox) }
            row("Comment") { TextField("", text: $state.comment).textFieldStyle(.roundedBorder).frame(width: 360).accessibilityLabel("Comment") }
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
                .frame(width: 190)
                if state.lifetimeChoice == .days {
                    Stepper(MySQLServerText.plural(state.lifetimeDays, "day"), value: $state.lifetimeDays, in: 1...65_535).monospacedDigit()
                }
            }
        }
        heading("Reuse")
        row("Can’t reuse the last") {
            HStack(spacing: 8) {
                Toggle("The server’s default", isOn: $state.followsHistoryDefault).toggleStyle(.checkbox)
                if !state.followsHistoryDefault {
                    Stepper(MySQLServerText.plural(state.history, "password"), value: $state.history, in: 0...4_294_967_295).monospacedDigit()
                }
            }
        }
        row("Can’t reuse for") {
            HStack(spacing: 8) {
                Toggle("The server’s default", isOn: $state.followsReuseDefault).toggleStyle(.checkbox)
                if !state.followsReuseDefault {
                    Stepper(MySQLServerText.plural(state.reuseDays, "day"), value: $state.reuseDays, in: 0...4_294_967_295).monospacedDigit()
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
            .frame(width: 190)
        }
        heading("Failed Sign-Ins")
        row("Lock after") {
            Stepper(state.draft.passwordOptions.failedLoginAttempts == 0 ? "Never"
                        : "\(MySQLServerText.plural(state.draft.passwordOptions.failedLoginAttempts, "failure")) in a row",
                    value: $state.draft.passwordOptions.failedLoginAttempts, in: 0...32_767)
                .monospacedDigit()
        }
        if state.draft.passwordOptions.failedLoginAttempts > 0 {
            row("For") {
                HStack(spacing: 8) {
                    Toggle("Until it’s unlocked", isOn: $state.locksUntilUnlocked).toggleStyle(.checkbox)
                    if !state.locksUntilUnlocked {
                        Stepper(MySQLServerText.plural(state.lockDays, "day"), value: $state.lockDays, in: 1...32_767).monospacedDigit()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var limits: some View {
        row("Queries an hour") { limitField($state.draft.limits.queriesPerHour, "Queries an hour") }
        row("Updates an hour") { limitField($state.draft.limits.updatesPerHour, "Updates an hour") }
        row("Connections an hour") { limitField($state.draft.limits.connectionsPerHour, "Connections an hour") }
        row("Connections at once") { limitField($state.draft.limits.userConnections, "Connections at once") }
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
        row("It must sign in with") {
            Picker("TLS", selection: $state.tlsChoice) {
                ForEach(MySQLAccountSheetState.TLSChoice.allCases) { choice in Text(choice.rawValue).tag(choice) }
            }
            .labelsHidden()
            .frame(width: 260)
        }
        if state.tlsChoice == .specified {
            row("Issuer") { TextField("", text: $state.tlsIssuer, prompt: Text("/C=US/O=Example/CN=CA")).textFieldStyle(.roundedBorder).frame(width: 360) }
            row("Subject") { TextField("", text: $state.tlsSubject, prompt: Text("/C=US/O=Example/CN=client")).textFieldStyle(.roundedBorder).frame(width: 360) }
            row("Cipher") { TextField("", text: $state.tlsCipher, prompt: Text("ECDHE-RSA-AES256-GCM-SHA384")).textFieldStyle(.roundedBorder).frame(width: 360) }
        }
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
                     : "Default roles are on as soon as it signs in; the others need SET ROLE.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary).gridCellColumns(2)
            }
            ForEach(state.availableRoles) { role in
                GridRow {
                    Toggle(role.name.description, isOn: Binding(get: { state.hasRole(role.name) }, set: { state.setRole(role.name, $0) }))
                        .font(.code(12))
                    HStack(spacing: 14) {
                        Toggle("Can grant", isOn: Binding(get: { state.hasAdminOption(role.name) }, set: { state.setAdminOption(role.name, $0) }))
                            .disabled(!state.hasRole(role.name))
                            .help("WITH ADMIN OPTION: it may give the role to others")
                        if !state.isRole {
                            Toggle("On at sign-in", isOn: Binding(get: { state.isDefault(role.name) }, set: { state.setDefault(role.name, $0) }))
                                .help("A default role")
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
        }
    }
}
