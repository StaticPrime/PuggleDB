import AppKit
import Observation
import PuggleDBKit
import SwiftUI

// MARK: New User and Edit User

/// New User… and Edit…: a user's name, password, options, groups and roles, then CREATE USER or the ALTER USER
/// statements for review. A password is typed twice and sent only as its hash, made here (`RedshiftPasswords`); the
/// review shows it as dots, and nothing keeps it.
@Observable
final class RedshiftAccessUserForm {
    enum PasswordChoice: String, CaseIterable, Identifiable {
        case keep = "Keep It"
        case set = "New Password"
        case disable = "No Password"
        var id: Self { self }
    }

    let original: RedshiftUser?
    let originalRoles: [RedshiftRoleMembership]
    var draft: RedshiftUserDraft
    var passwordChoice: PasswordChoice
    var password = ""
    var confirmation = ""
    var limitsConnections: Bool
    var limitText: String
    var timesOut: Bool
    var timeoutText: String
    var expires: Bool
    var expiry: Date
    /// When the user's password stops working now, as a date; nil when it doesn't or can't be read as one.
    private let originalExpiry: Date?
    let groupNames: [String]
    let roleNames: [String]
    let signedInAs: String?

    init(original: RedshiftUser?, roles: [RedshiftRoleMembership], groupNames: [String], roleNames: [String], signedInAs: String?) {
        self.original = original
        originalRoles = roles
        draft = original.map { RedshiftUserDraft(user: $0, roles: roles) } ?? RedshiftUserDraft()
        passwordChoice = original == nil ? .set : .keep
        limitsConnections = original?.connectionLimit != nil
        limitText = original?.connectionLimit.map(String.init) ?? ""
        timesOut = original?.sessionTimeout != nil
        timeoutText = original?.sessionTimeout.map(String.init) ?? ""
        let expiry = original.flatMap { Self.date($0.validUntil) }
        originalExpiry = expiry
        expires = !(original?.validUntil.isEmpty ?? true)
        self.expiry = expiry ?? Calendar.current.date(byAdding: .year, value: 1, to: Date()) ?? Date()
        self.groupNames = groupNames
        self.roleNames = roleNames
        self.signedInAs = signedInAs
    }

    var isNew: Bool { original == nil }

    var title: String { original.map { "Edit \($0.name)" } ?? "New User" }

    /// The draft as the form has it now: its password, expiry, limits and timeouts filled in.
    var filled: RedshiftUserDraft {
        var draft = draft
        draft.password = switch passwordChoice {
        case .keep: .keep
        case .set: .set(password)
        case .disable: .disable
        }
        if !expires {
            draft.validUntil = ""
        } else if let original, let originalExpiry, abs(originalExpiry.timeIntervalSince(expiry)) < 1 {
            draft.validUntil = original.validUntil
        } else {
            draft.validUntil = Self.text(expiry)
        }
        draft.connectionLimit = limitsConnections ? Int(limitText.trimmingCharacters(in: .whitespaces)) : nil
        draft.sessionTimeout = timesOut ? Int(timeoutText.trimmingCharacters(in: .whitespaces)) : nil
        if !isNew { draft.federation = nil }
        return draft
    }

    var problem: String? {
        if limitsConnections, Int(limitText.trimmingCharacters(in: .whitespaces)) == nil { return "Type the most connections it may have open at once." }
        if timesOut, Int(timeoutText.trimmingCharacters(in: .whitespaces)) == nil { return "Type how many seconds an idle session lasts." }
        if passwordChoice == .set, !password.isEmpty, password != confirmation { return "The two passwords aren’t the same." }
        if let problem = filled.problems(updating: original, signedInAs: signedInAs).first { return problem }
        if let original, RedshiftUserSQL.alter(original, to: filled, originalRoles: originalRoles).isEmpty { return "Nothing is changed yet." }
        return nil
    }

    /// Whether renaming the user, which clears its password.
    var renames: Bool {
        guard let original else { return false }
        let name = filled.keptName
        return !name.isEmpty && name != original.name
    }

    /// What to know before it runs, a sentence each.
    var notes: [String] {
        let draft = filled
        var notes: [String] = []
        if case .set = draft.password {
            notes.append(draft.passwordHash == .md5
                ? "The password is sent as its MD5 hash with the user’s name, made on this Mac: Redshift never sees it. Renaming the user later clears it."
                : "The password is sent as its SHA-256 hash with a random salt, made on this Mac: Redshift never sees it. Clients sign in with Redshift’s SHA-256 exchange.")
        }
        if draft.isSuperuser, original?.isSuperuser != true {
            notes.append("\(draft.keptName) becomes a superuser: every privilege on every object in every database, no connection limit, and every system table’s rows.")
        }
        if renames { notes.append("Renaming a user clears its password, as its MD5 hash is made with its name: the new password goes with the rename.") }
        return notes
    }

    /// VALID UNTIL's text for a date: "2027-06-30 00:00:00", in UTC.
    static func text(_ date: Date) -> String {
        formatter("yyyy-MM-dd HH:mm:ss").string(from: date)
    }

    /// A date as PG_USER writes VALID UNTIL; nil when it isn't one.
    static func date(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for format in ["yyyy-MM-dd HH:mm:ssXXXXX", "yyyy-MM-dd HH:mm:ssX", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
            if let date = formatter(format).date(from: trimmed) { return date }
        }
        return nil
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter
    }

    func toggleRole(_ role: String, on: Bool) {
        if on, !draft.roles.contains(where: { $0.role == role }) {
            draft.roles.append(RedshiftRoleMembership(role: role))
        } else if !on {
            draft.roles.removeAll { $0.role == role }
        }
    }

    func setAdminOption(_ role: String, _ on: Bool) {
        guard let index = draft.roles.firstIndex(where: { $0.role == role }) else { return }
        draft.roles[index].adminOption = on
    }

    func toggleGroup(_ group: String, on: Bool) {
        if on, !draft.groups.contains(group) { draft.groups.append(group) } else if !on { draft.groups.removeAll { $0 == group } }
    }

    static func present(original: RedshiftUser?, model: RedshiftAccessModel) {
        let roles = original.map { model.memberships(of: $0.grantee) } ?? []
        let state = RedshiftAccessUserForm(original: original, roles: roles, groupNames: model.principals.groups.map(\.name),
                                           roleNames: model.principals.roles.map(\.name), signedInAs: model.signedInAs)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil else { return nil }
            let draft = state.filled
            let change = state.original.map { RedshiftUserSQL.alter($0, to: draft, originalRoles: state.originalRoles) } ?? RedshiftUserSQL.create(draft)
            guard let runner = model.runner(hiding: change) else { return nil }
            let name = draft.keptName
            let review = RelationalChangeState(
                title: state.original.map { "Change \($0.name)?" } ?? "Make the user \(name)?",
                message: state.isNew ? "\(name) can sign in as soon as it’s made, with what PUBLIC\(draft.groups.isEmpty ? "" : ", its groups") and its roles may do."
                    : "\(name) is changed as the statements say.",
                actionTitle: state.isNew ? "Make User" : "Change User", connection: runner,
                change: RedshiftAccessModel.change(change.statements, hiding: change, database: model.connection.initialDatabase), notes: state.notes)
            review.onDone = { [weak model] in
                model?.changed(select: (.users, name), notice: state.isNew ? "\(name) was made." : "\(name) was changed.")
            }
            review.onPartlyApplied = { [weak model] in model?.changed(select: (.users, name), notice: nil) }
            return review
        }
        RelationalFormFlow.present(state.title, over: model.hostWindow, flow: flow, form: state, resizable: true) {
            RedshiftAccessUserFormView(state: state, flow: flow, syntax: model.connection.dialect ?? RedshiftDialect())
        }
    }
}

private struct RedshiftAccessUserFormView: View {
    @Bindable var state: RedshiftAccessUserForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: state.title, subtitle: state.isNew ? "A database user, for the whole cluster or workgroup." : nil, flow: flow, syntax: syntax,
                            problem: state.problem, width: 600) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    nameRow
                    passwordRows
                    optionRows
                    membershipRows
                }
                .padding(.trailing, 6)
            }
            .frame(minHeight: 360, idealHeight: 520, maxHeight: 640)
        }
        .font(.db(12))
    }

    private var nameRow: some View {
        FieldRow("Name", width: 130) {
            VStack(alignment: .leading, spacing: 3) {
                TextField("jane", text: $state.draft.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("User name")
                if let note = RedshiftAccessWords.nameNote(state.draft.name, kept: state.filled.keptName, what: "name") {
                    Text(note).font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
                if state.renames {
                    Text("Renaming clears its password: give it a new one below, or choose No Password.").font(.db(11)).foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private var passwordRows: some View {
        FieldRow("Password", width: 130) {
            Picker("Password", selection: $state.passwordChoice) {
                ForEach(RedshiftAccessUserForm.PasswordChoice.allCases.filter { !state.isNew || $0 != .keep }) { choice in Text(choice.rawValue).tag(choice) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityLabel("Password")
        }
        switch state.passwordChoice {
        case .set:
            FieldRow("", width: 130) {
                VStack(alignment: .leading, spacing: 6) {
                    SecureField("New password", text: $state.password).textFieldStyle(.roundedBorder).accessibilityLabel("New password")
                    SecureField("Type it again", text: $state.confirmation).textFieldStyle(.roundedBorder).accessibilityLabel("New password again")
                    Picker("Kept as", selection: $state.draft.passwordHash) {
                        ForEach(RedshiftPasswordHash.allCases) { hash in Text(hash.title).tag(hash) }
                    }
                    .fixedSize()
                    .accessibilityLabel("How the password is kept")
                    Text("8 to 64 characters with an upper-case letter, a lower-case letter and a digit, without ' \" \\ / or @. Only its hash is sent.")
                        .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
            }
        case .disable:
            FieldRow("", width: 130) {
                Text("It signs in only with IAM’s temporary credentials or an identity provider.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .keep:
            EmptyView()
        }
        FieldRow("Password expires", width: 130) {
            HStack(spacing: 8) {
                Toggle("Expires", isOn: $state.expires).labelsHidden().accessibilityLabel("Password expires")
                if state.expires {
                    DatePicker("Expires", selection: $state.expiry, displayedComponents: [.date, .hourAndMinute]).labelsHidden()
                        .environment(\.timeZone, TimeZone(identifier: "UTC") ?? .current)
                    Text("UTC").font(.db(11)).foregroundStyle(Theme.textTertiary)
                } else {
                    Text("Never").foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    @ViewBuilder private var optionRows: some View {
        FieldRow("Privileges", width: 130) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Can create databases (CREATEDB)", isOn: $state.draft.canCreateDatabases)
                Toggle("Superuser (CREATEUSER)", isOn: $state.draft.isSuperuser)
                if state.draft.isSuperuser {
                    Text("A superuser has every privilege on every object in every database, and no connection limit.")
                        .font(.db(11)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        FieldRow("Connections", width: 130) {
            HStack(spacing: 8) {
                Toggle("Limit", isOn: $state.limitsConnections).accessibilityLabel("Limit connections")
                if state.limitsConnections {
                    TextField("10", text: $state.limitText).textFieldStyle(.roundedBorder).frame(width: 70).accessibilityLabel("Connection limit")
                    Text("at once").foregroundStyle(Theme.textSecondary)
                } else {
                    Text("Unlimited").foregroundStyle(Theme.textSecondary)
                }
            }
        }
        FieldRow("Idle sessions", width: 130) {
            HStack(spacing: 8) {
                Toggle("End after", isOn: $state.timesOut).accessibilityLabel("End idle sessions")
                if state.timesOut {
                    TextField("3600", text: $state.timeoutText).textFieldStyle(.roundedBorder).frame(width: 80).accessibilityLabel("Idle session timeout in seconds")
                    Text("seconds (60 to 1,728,000)").foregroundStyle(Theme.textSecondary)
                } else {
                    Text("The cluster’s or workgroup’s timeout").foregroundStyle(Theme.textSecondary)
                }
            }
        }
        FieldRow("System tables", width: 130) {
            Picker("System tables", selection: $state.draft.syslogAccess) {
                ForEach(RedshiftSyslogAccess.allCases) { access in Text(access.title).tag(access) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("What it sees in the system tables")
        }
        FieldRow("Identity provider ID", width: 130) {
            TextField("None", text: $state.draft.externalID).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Identity provider ID")
        }
        if state.isNew {
            FieldRow("Federation", width: 130) {
                Picker("Federation", selection: $state.draft.federation) {
                    Text("None").tag(RedshiftUserFederation?.none)
                    ForEach(RedshiftUserFederation.allCases) { federation in Text(federation.rawValue).tag(Optional(federation)) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("IAM Identity Center federation")
            }
        }
    }

    @ViewBuilder private var membershipRows: some View {
        if !state.groupNames.isEmpty {
            FieldRow("Groups", width: 130) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(state.groupNames, id: \.self) { group in
                        Toggle(group, isOn: Binding(get: { state.draft.groups.contains(group) }, set: { state.toggleGroup(group, on: $0) }))
                            .font(.code(12))
                    }
                }
            }
        }
        if !state.roleNames.isEmpty {
            FieldRow("Roles", width: 130) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(state.roleNames, id: \.self) { role in
                        let held = state.draft.roles.first { $0.role == role }
                        HStack(spacing: 10) {
                            Toggle(role, isOn: Binding(get: { held != nil }, set: { state.toggleRole(role, on: $0) })).font(.code(12))
                            if held != nil {
                                Toggle("Can grant it", isOn: Binding(get: { held?.adminOption ?? false }, set: { state.setAdminOption(role, $0) }))
                                    .font(.db(11)).help("WITH ADMIN OPTION")
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: Set Password and Unlock

/// Set Password… and Unlock…: a new password, typed twice, sent as its hash; Unlock… also lets a locked-out user sign
/// in again (`ALTER USER … LOGIN PASSWORD …`).
@Observable
final class RedshiftAccessPasswordForm {
    let user: RedshiftUser
    let unlocking: Bool
    var password = ""
    var confirmation = ""
    var hash = RedshiftPasswordHash.sha256

    init(user: RedshiftUser, unlocking: Bool) {
        self.user = user
        self.unlocking = unlocking
    }

    var problem: String? {
        if let problem = RedshiftPasswords.problem(password) { return problem }
        if password != confirmation { return "The two passwords aren’t the same." }
        return nil
    }

    var change: RedshiftAccessChange {
        unlocking ? RedshiftUserSQL.unlock(user.name, password: password, as: hash) : RedshiftUserSQL.setPassword(user.name, password, as: hash)
    }

    static func present(user: RedshiftUser, unlocking: Bool, model: RedshiftAccessModel) {
        let state = RedshiftAccessPasswordForm(user: user, unlocking: unlocking)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil else { return nil }
            let change = state.change
            guard let runner = model.runner(hiding: change) else { return nil }
            let review = RelationalChangeState(
                title: unlocking ? "Unlock \(user.name)?" : "Give \(user.name) a new password?",
                message: unlocking ? "\(user.name) can sign in again, with the new password." : "\(user.name) signs in with the new password from now on.",
                actionTitle: unlocking ? "Unlock" : "Set Password", connection: runner,
                change: RedshiftAccessModel.change(change.statements, hiding: change, database: model.connection.initialDatabase),
                notes: ["The password is sent as its hash, made on this Mac: Redshift never sees it."])
            review.onDone = { [weak model] in
                model?.changed(select: (.users, user.name), notice: unlocking ? "\(user.name) is unlocked." : "\(user.name) has a new password.")
            }
            return review
        }
        RelationalFormFlow.present(unlocking ? "Unlock \(user.name)" : "Set Password", over: model.hostWindow, flow: flow, form: state) {
            RedshiftAccessPasswordFormView(state: state, flow: flow, syntax: model.connection.dialect ?? RedshiftDialect())
        }
    }
}

private struct RedshiftAccessPasswordFormView: View {
    @Bindable var state: RedshiftAccessPasswordForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: state.unlocking ? "Unlock \(state.user.name)" : "New Password for \(state.user.name)",
                            subtitle: state.unlocking ? "A locked-out user signs in again with a new password." : nil, flow: flow, syntax: syntax,
                            problem: state.problem, width: 480) {
            FieldRow("Password", width: 90) {
                SecureField("New password", text: $state.password).textFieldStyle(.roundedBorder).accessibilityLabel("New password")
            }
            FieldRow("Again", width: 90) {
                SecureField("Type it again", text: $state.confirmation).textFieldStyle(.roundedBorder).accessibilityLabel("New password again")
            }
            FieldRow("Kept as", width: 90) {
                Picker("Kept as", selection: $state.hash) {
                    ForEach(RedshiftPasswordHash.allCases) { hash in Text(hash.title).tag(hash) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("How the password is kept")
            }
        }
        .font(.db(12))
    }
}

// MARK: Give Objects To

/// Give Objects To…: what a user owns in a database (and the databases it owns), each given to another user with its
/// own ALTER … OWNER TO, since Redshift has no statement that hands everything over at once. A user who owns objects
/// can't be dropped.
@Observable
final class RedshiftAccessOwnerForm {
    let user: RedshiftUser
    var database: String
    let databases: [String]
    let users: [String]
    var newOwner = ""
    private(set) var objects: [RedshiftOwnedObject] = []
    var chosen = Set<RedshiftOwnedObject.ID>()
    private(set) var isLoading = false
    private(set) var problem: String?

    init(user: RedshiftUser, database: String, databases: [String], users: [String]) {
        self.user = user
        self.database = database
        self.databases = databases
        self.users = users
    }

    func load(session: (any RelationalSession)?) async {
        guard let session else { return }
        let database = database
        isLoading = true
        defer { isLoading = false }
        do {
            let read = try await RedshiftGrantCatalog.objects(ownedBy: user.name, in: database, session: session)
            guard database == self.database else { return }
            objects = read
            chosen = Set(read.filter { $0.ownerChange(to: user.name) != nil }.map(\.id))
            problem = nil
        } catch {
            guard database == self.database else { return }
            objects = []
            chosen = []
            problem = RedshiftAccessWords.message(error)
        }
    }

    var statements: [String] {
        objects.filter { chosen.contains($0.id) }.compactMap { $0.ownerChange(to: newOwner) }
    }

    var formProblem: String? {
        if isLoading { return "Reading what \(user.name) owns…" }
        if let problem { return problem }
        if objects.isEmpty { return "\(user.name) owns nothing in \(database)." }
        if newOwner.isEmpty { return "Choose the user who gets them." }
        if statements.isEmpty { return "Choose what to give." }
        return nil
    }

    static func present(user: RedshiftUser, database: String, model: RedshiftAccessModel) {
        let state = RedshiftAccessOwnerForm(user: user, database: database, databases: model.databaseNames,
                                            users: model.principals.users.map(\.name).filter { $0 != user.name && $0 != "rdsdb" })
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.formProblem == nil, let runner = model.runner() else { return nil }
            let owner = state.newOwner
            let review = RelationalChangeState(
                title: "Give \(user.name)’s objects in \(state.database) to \(owner)?",
                message: "\(owner) owns them from now on, and may grant and revoke their privileges. Privileges others hold on them stay.",
                actionTitle: "Give Objects", connection: runner,
                change: RelationalChange(statements: state.statements, mode: .together, database: state.database))
            review.onDone = { [weak model] in model?.changed(select: (.users, user.name), notice: "\(user.name)’s objects in \(state.database) now belong to \(owner).") }
            return review
        }
        RelationalFormFlow.present("Give Objects To", over: model.hostWindow, flow: flow, form: state, resizable: true) {
            RedshiftAccessOwnerFormView(state: state, flow: flow, syntax: model.connection.dialect ?? RedshiftDialect(), session: model.connection.session)
        }
    }
}

private struct RedshiftAccessOwnerFormView: View {
    @Bindable var state: RedshiftAccessOwnerForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    let session: (any RelationalSession)?

    var body: some View {
        RelationalFormSheet(title: "Give \(state.user.name)’s Objects To…",
                            subtitle: "Each object changes owner with its own ALTER … OWNER TO. A user who owns objects can’t be dropped.", flow: flow,
                            syntax: syntax, problem: state.formProblem, width: 560) {
            FieldRow("In", width: 80) {
                Picker("Database", selection: $state.database) {
                    ForEach(state.databases, id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Database")
            }
            FieldRow("Give to", width: 80) {
                Picker("New owner", selection: $state.newOwner) {
                    Text("Choose…").tag("")
                    ForEach(state.users, id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
                .frame(minWidth: 200)
                .accessibilityLabel("New owner")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    if state.isLoading { ProgressView().controlSize(.small) }
                    ForEach(state.objects) { object in
                        let nameable = object.ownerChange(to: state.user.name) != nil
                        Toggle(isOn: Binding(get: { state.chosen.contains(object.id) }, set: { on in
                            if on { state.chosen.insert(object.id) } else { state.chosen.remove(object.id) }
                        })) {
                            HStack(spacing: 6) {
                                Text(object.kind.title).foregroundStyle(Theme.textSecondary).frame(width: 70, alignment: .leading)
                                Text(object.displayName).font(.code(11.5)).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .disabled(!nameable)
                        .help(nameable ? object.displayName : "Redshift didn’t give its argument types, so it can’t be named here: change its owner in a console.")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, idealHeight: 220, maxHeight: 320)
        }
        .font(.db(12))
        .task(id: state.database) { await state.load(session: session) }
    }
}
