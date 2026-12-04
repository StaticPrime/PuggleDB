import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Add Role and Edit Role sheet's contents: the role's name, whether it can log in and with what password, its
/// attributes, limits, groups and comment, and the statements that make it so.
@Observable
final class PostgresRoleEditorState: Identifiable {
    enum PasswordChange: Hashable {
        case keep, change, remove
    }

    let id = UUID()
    @ObservationIgnored unowned let model: PostgresRolesModel
    let original: PGRole?
    var draft: PGRole
    var limitsConnections: Bool
    var connectionLimit: Int
    var expires: Bool
    var validUntil: Date
    var comment: String
    var passwordChange: PasswordChange
    var password = ""
    var confirmation = ""
    var picking: PostgresRolePickerRequest?
    var showsStatements = true
    var problem: String?
    var isSaving = false

    init(model: PostgresRolesModel, original: PGRole?, canLogin: Bool = true) {
        self.model = model
        self.original = original
        draft = original ?? PGRole(name: "", canLogin: canLogin)
        limitsConnections = (original?.connectionLimit ?? -1) >= 0
        connectionLimit = max(original?.connectionLimit ?? 10, 0)
        expires = original?.validUntil != nil
        validUntil = original?.validUntil ?? Calendar.current.date(byAdding: .year, value: 1, to: Date()) ?? Date()
        comment = original?.comment ?? ""
        passwordChange = original == nil ? .change : .keep
    }

    var isEditing: Bool { original != nil }

    /// Renaming clears a password stored with MD5, which uses the name as its salt. Names are compared scalar by scalar,
    /// as PostgreSQL compares them: one that differs only in how an accent is written is a rename.
    var isRenaming: Bool {
        guard let original else { return false }
        return !ScalarName.same(original.name, draft.name.trimmingCharacters(in: .whitespaces))
    }

    /// The role as the sheet has it, with the password to set (nil to keep it, empty to remove it), or why it can't be.
    func built() -> Result<(role: PGRole, password: String?), Problem> {
        var role = draft
        role.name = role.name.trimmingCharacters(in: .whitespaces)
        guard !role.name.isEmpty else { return .failure("Name the role.") }
        guard !role.name.hasPrefix("pg_") else { return .failure("Names starting with pg_ are kept for the server’s own roles.") }
        // A name the role has already is one it can have; another role's, scalar by scalar, is taken.
        if original.map({ !ScalarName.same(role.name, $0.name) }) ?? true, model.role(named: role.name) != nil {
            return .failure("There’s already a role named “\(role.name)”.")
        }
        role.connectionLimit = limitsConnections ? max(connectionLimit, 0) : -1
        role.validUntil = expires ? validUntil : nil
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        role.comment = trimmed.isEmpty ? nil : trimmed
        let newPassword: String?
        switch passwordChange {
        case .keep:
            newPassword = nil
        case .remove:
            newPassword = ""
        case .change:
            if isEditing, password.isEmpty { return .failure("Type the new password, or keep the one it has.") }
            guard password == confirmation else { return .failure("The passwords don’t match.") }
            newPassword = isEditing || !password.isEmpty ? password : nil
        }
        return .success((role, newPassword))
    }

    /// The statements that make the role, or change it.
    func statements(for role: PGRole, password: String?) -> [String] {
        if let original { return PGRoles.alterSQL(from: original, to: role, password: password) }
        return PGRoles.createSQL(role, password: password)
    }

    /// The statements as the sheet shows them: the password's secret left out (it changes every time it's made, with a
    /// new salt), since only it, never the password, is sent.
    var preview: String {
        switch built() {
        case .failure(let failure):
            return "-- " + failure.message
        case .success(let built):
            // A stand-in password: the secret is hidden anyway.
            let password = built.password.map { $0.isEmpty ? "" : "password" }
            let statements = statements(for: built.role, password: password)
            guard !statements.isEmpty else { return "-- Nothing has changed." }
            var text = PostgresSQLColors.script(statements)
            if password?.isEmpty == false {
                text = Self.hidingSecrets(text)
                text += "\n-- The password is sent as its SCRAM-SHA-256 secret, never as it’s typed."
            }
            return text
        }
    }

    /// `PASSWORD 'SCRAM-SHA-256$4096:…'` with the secret itself left out.
    static func hidingSecrets(_ text: String) -> String {
        text.replacingOccurrences(of: #"PASSWORD 'SCRAM-SHA-256\$[^']*'"#, with: "PASSWORD 'SCRAM-SHA-256$…'", options: .regularExpression)
    }

    func pickGroups() {
        picking = PostgresRolePickerRequest(title: "Add to Groups", message: "The role gets the groups’ privileges.", roles: model.roles,
                                            chosen: Set(draft.memberOf.map(ScalarName.init)), excluded: [ScalarName(draft.name), ScalarName(original?.name ?? "")],
                                            action: "Add") { [weak self] groups in
            guard let self else { return }
            for group in groups where !draft.memberOf.containsByScalars(group) { draft.memberOf.append(group) }
        }
    }

    func save() async -> Bool {
        problem = nil
        switch built() {
        case .failure(let failure):
            problem = failure.message
            return false
        case .success(let built):
            let statements = statements(for: built.role, password: built.password)
            guard !statements.isEmpty else { return true }
            isSaving = true
            defer { isSaving = false }
            let done = isEditing ? "“\(built.role.name)” was saved." : "“\(built.role.name)” was added."
            if let failure = await model.run(statements, done: done) {
                problem = failure
                return false
            }
            model.selection = [built.role.id]
            return true
        }
    }
}

/// The Add Role and Edit Role sheet.
struct PostgresRoleEditorView: View {
    @Bindable var state: PostgresRoleEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(state.isEditing ? "Edit Role “\(state.original?.name ?? "")”" : "Add Role to \(state.model.connection.name)")
                .font(.db(15, .bold))
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    FieldRow("Role name", width: 110) {
                        TextField("reporting", text: $state.draft.name).textFieldStyle(.roundedBorder)
                    }
                    if state.isRenaming {
                        Text("A password stored with MD5 is cleared when its role is renamed: give it a new one if it had one.")
                            .font(.db(11)).foregroundStyle(Theme.warning).padding(.leading, 118).fixedSize(horizontal: false, vertical: true)
                    }
                    signIn
                    attributes
                    groups
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle("Comment")
                        TextField("What the role is for", text: $state.comment, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(1...3)
                    }
                    DisclosureGroup("Statements", isExpanded: $state.showsStatements) {
                        PostgresSQLPreview(text: state.preview, fontSize: 11.5)
                            .frame(height: 110)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                            .padding(.top, 4)
                    }
                    .font(.db(12, .semibold))
                }
                .font(.db(12))
                .padding(18)
            }
            Divider()
            HStack {
                if let problem = state.problem {
                    Label(problem, systemImage: "xmark.octagon.fill").font(.db(11.5)).foregroundStyle(Theme.danger).lineLimit(4)
                        .textSelection(.enabled)
                }
                Spacer()
                if state.isSaving { ProgressView().controlSize(.small) }
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button(state.isEditing ? "Save" : "Add Role") { Task { if await state.save() { close() } } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(state.isSaving)
            }
            .padding(14)
        }
        .frame(width: 580, height: 680)
        .sheet(item: $state.picking) { request in PostgresRolePicker(request: request) { state.picking = nil } }
    }

    private var signIn: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Signing In")
            Toggle("Can log in (a user; without it, a group whose privileges its members share)", isOn: $state.draft.canLogin)
                .toggleStyle(.checkbox)
            if state.isEditing {
                Picker("Password", selection: $state.passwordChange) {
                    Text("Keep its password").tag(PostgresRoleEditorState.PasswordChange.keep)
                    Text("Give it a new password").tag(PostgresRoleEditorState.PasswordChange.change)
                    Text("Remove its password").tag(PostgresRoleEditorState.PasswordChange.remove)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            if state.passwordChange == .change {
                FieldRow("Password", width: 110) {
                    SecureField(state.isEditing ? "New password" : "Leave empty for none", text: $state.password).textFieldStyle(.roundedBorder)
                }
                FieldRow("Again", width: 110) {
                    SecureField("Confirm the password", text: $state.confirmation).textFieldStyle(.roundedBorder)
                }
            }
            HStack(spacing: 8) {
                Toggle("Password expires on", isOn: $state.expires).toggleStyle(.checkbox)
                DatePicker("Expires", selection: $state.validUntil).labelsHidden().disabled(!state.expires)
            }
            HStack(spacing: 8) {
                Toggle("Limit its connections to", isOn: $state.limitsConnections).toggleStyle(.checkbox)
                TextField("10", value: $state.connectionLimit, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 60)
                    .disabled(!state.limitsConnections)
                Text("at a time").foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var attributes: some View {
        VStack(alignment: .leading, spacing: 5) {
            SectionTitle("What It May Do")
            Toggle("Superuser: anything at all, every check skipped", isOn: $state.draft.isSuperuser)
            Toggle("Create databases", isOn: $state.draft.canCreateDatabases)
            Toggle("Create and change roles", isOn: $state.draft.canCreateRoles)
            Toggle("Inherit its groups’ privileges", isOn: $state.draft.inherits)
            Toggle("Start replication and make backups", isOn: $state.draft.canReplicate)
            Toggle("Bypass row-level security", isOn: $state.draft.bypassesRowSecurity)
        }
        .toggleStyle(.checkbox)
    }

    private var groups: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionTitle("Member Of")
                Spacer()
                Button("Add to Groups…") { state.pickGroups() }
            }
            if state.draft.memberOf.isEmpty {
                Text("No groups.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            } else {
                PostgresRoleChips(names: state.draft.memberOf, isBuiltin: { $0.hasPrefix("pg_") }) { group in
                    state.draft.memberOf.removeAll { ScalarName.same($0, group) }
                }
            }
        }
    }
}

// MARK: Dropping

/// The Drop Role sheet's contents: what happens to what the role owns, and its name typed to confirm.
@Observable
final class PostgresRoleDropState: Identifiable {
    /// What happens to the objects the role owns and the privileges it holds, in every database.
    enum Owned: Hashable {
        /// Nothing: dropping fails when the role owns anything or holds a privilege.
        case refuse
        /// REASSIGN OWNED to another role, then DROP OWNED for the privileges left.
        case reassign
        /// DROP OWNED: what it owns is dropped, its privileges revoked.
        case drop
    }

    let id = UUID()
    @ObservationIgnored unowned let model: PostgresRolesModel
    let role: PGRole
    var owned: Owned = .refuse
    /// The role that takes what it owns, as it's written. It's held by its scalars (`chosenHeir`), so choosing one whose
    /// name differs from the chosen one's only in how an accent is written is a change the sheet sees.
    var heir: String {
        get { chosenHeir.text }
        set { chosenHeir = ScalarName(newValue) }
    }
    /// The name typed to confirm, as it's typed. It's held by its scalars (`typed`), so retyping it only in how an accent
    /// is written is a change the Drop Role button sees at once.
    var typedName: String {
        get { typed.text }
        set { typed = ScalarName(newValue) }
    }
    /// The databases DROP OWNED and REASSIGN OWNED run in: every one that takes connections.
    private(set) var databases: [String] = []
    var problem: String?
    var isDropping = false
    private var chosenHeir = ScalarName("")
    private var typed = ScalarName("")

    init(model: PostgresRolesModel, role: PGRole) {
        self.model = model
        self.role = role
        let user = model.session.user
        heir = !ScalarName.same(user, role.name) ? user : model.roles.first { !$0.isPredefined && !ScalarName.same($0.name, role.name) }?.name ?? ""
    }

    /// The roles that can take what it owns: every other one, scalar by scalar (a role whose name differs only in how an
    /// accent is written is another role).
    var heirs: [String] {
        model.roles.filter { !$0.isPredefined && !ScalarName.same($0.name, role.name) }.map(\.name)
    }

    /// The role's own name is typed, scalar by scalar: typing the name of another role whose name differs from it only in
    /// how an accent is written doesn't confirm dropping this one.
    var canDrop: Bool {
        ScalarName.same(typedName, role.name) && !isDropping && (owned != .reassign || !heir.isEmpty)
    }

    func loadDatabases() async {
        let session = model.session
        let found = (try? await session.databases())?.filter(\.allowsConnections).map(\.name)
        databases = found ?? [session.profile.initialDatabase]
    }

    /// The statements run in each database before the role is dropped.
    var ownedStatements: [String] {
        let name = PostgresSQL.quoteIdentifier(role.name)
        switch owned {
        case .refuse: return []
        case .reassign: return ["REASSIGN OWNED BY \(name) TO \(PostgresSQL.quoteIdentifier(heir))", "DROP OWNED BY \(name)"]
        case .drop: return ["DROP OWNED BY \(name)"]
        }
    }

    var preview: String {
        var lines: [String] = []
        if !ownedStatements.isEmpty {
            lines.append(Self.note(databases: databases))
            lines += ownedStatements.map { $0 + ";" }
            lines.append("-- Then:")
        }
        lines.append(PGRoles.dropSQL(role.name) + ";")
        return lines.joined(separator: "\n")
    }

    /// The comment that names the databases, each on its one line whatever breaks its name holds.
    static func note(databases: [String]) -> String {
        "-- In each database: " + (databases.isEmpty ? "…" : databases.map { String($0.map { $0.isNewline ? " " : $0 }) }.joined(separator: ", "))
    }

    func drop() async -> Bool {
        guard canDrop else { return false }
        problem = nil
        isDropping = true
        defer { isDropping = false }
        let session = model.session
        let statements = ownedStatements
        if !statements.isEmpty {
            for database in databases {
                do {
                    try await PostgresAdmin.run(statements, in: database, session: session,
                                                ownConnection: !ScalarName.same(database, session.profile.initialDatabase))
                } catch {
                    problem = "In \(database): " + PostgresAdmin.message(error, needs: PostgresRolesModel.needs)
                    return false
                }
            }
        }
        do {
            try await PostgresAdmin.run([PGRoles.dropSQL(role.name)], in: session.profile.initialDatabase, session: session, transaction: false)
        } catch let error as PGError where error.code == "2BP01" {
            // Objects that depend on it: what it owns, or privileges it holds, in some database.
            problem = PostgresAdmin.message(error) + "\nChoose what happens to what it owns and the privileges it holds, then drop it again."
            if owned == .refuse { owned = .reassign }
            return false
        } catch {
            problem = PostgresAdmin.message(error, needs: PostgresRolesModel.needs)
            return false
        }
        model.selection.remove(role.id)
        model.notice = ("“\(role.name)” was dropped.", false)
        model.load()
        return true
    }
}

/// The Drop Role sheet: a typed name to confirm, and help for a role that owns objects.
struct PostgresRoleDropView: View {
    @Bindable var state: PostgresRoleDropState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 26)).foregroundStyle(Theme.warning)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Drop the role “\(state.role.name)”?").font(.db(15, .bold))
                    Text(state.role.canLogin
                         ? "It can no longer log in, and its members lose what it gave them. This can’t be undone."
                         : "Its members lose the privileges it gave them. This can’t be undone.")
                        .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionTitle("What It Owns")
                Text("A role that owns tables or other objects, or holds privileges on them, can’t be dropped until they’re given away or dropped, in every database.")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                Picker("Owned", selection: $state.owned) {
                    Text("Leave it: drop the role only if it owns nothing").tag(PostgresRoleDropState.Owned.refuse)
                    Text("Give what it owns to another role, and revoke its privileges").tag(PostgresRoleDropState.Owned.reassign)
                    Text("Drop what it owns, and revoke its privileges").tag(PostgresRoleDropState.Owned.drop)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                if state.owned == .reassign {
                    Picker("Give it to", selection: $state.heir.scalarName) {
                        ForEach(state.heirs, id: \.scalarName) { name in Text(name).tag(name.scalarName) }
                    }
                    .fixedSize()
                    .padding(.leading, 20)
                }
                if state.owned == .drop {
                    Label("Tables, views and everything else it owns are dropped, with their rows.", systemImage: "exclamationmark.triangle.fill")
                        .font(.db(11.5)).foregroundStyle(Theme.danger).padding(.leading, 20)
                }
            }
            PostgresSQLPreview(text: state.preview, fontSize: 11.5)
                .frame(height: 86)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            VStack(alignment: .leading, spacing: 4) {
                Text("Type the role’s name to drop it.").font(.db(12))
                TextField(state.role.name, text: $state.typedName).textFieldStyle(.roundedBorder)
                    .onSubmit { Task { if await state.drop() { close() } } }
            }
            if let problem = state.problem {
                ScrollView {
                    Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 90)
            }
            HStack {
                Spacer()
                if state.isDropping { ProgressView().controlSize(.small) }
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Drop Role", role: .destructive) { Task { if await state.drop() { close() } } }
                    .disabled(!state.canDrop)
            }
        }
        .font(.db(12))
        .padding(18)
        .frame(width: 540)
        .task { await state.loadDatabases() }
    }
}
